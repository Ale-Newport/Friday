"""Runs every engine over every rendered set and writes the comparison.

    uv run python -m lab.bench [--engines sherpa-shipped,oww-hey-jarvis,…] [--refresh]

Score-trace engines are swept over thresholds; their operating point is chosen on the *validation* sets (other voices
than the test sets) as the lowest threshold whose false activations on validation speech stay under the target, then
reported on the test sets — never tuned on what is reported.
"""

from __future__ import annotations

import argparse
import json
import time
from pathlib import Path

import numpy as np

from . import evaluate, features
from .engines import RUNS, ScoreEngine, SherpaEngine
from .evaluate import events_from_scores, load_index, score_set
from .render import EVAL

THRESHOLDS = [round(x, 6) for x in (0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.75, 0.8, 0.85, 0.88, 0.9, 0.92, 0.93, 0.94, 0.95, 0.96, 0.97, 0.98, 0.99, 0.995, 0.998, 0.999, 0.9995, 0.9998, 0.9999, 0.99995, 0.99999)]
TARGET_FA_PER_HOUR = 0.5   # on validation speech and look-alikes, for choosing a threshold

# Pronunciations: the shipped four, and Spanish-aware families in the same phone alphabet (CMU-style ARPAbet).
SHIPPED_KEYWORDS = ["JH AA1 R V AH0 S", "JH AA1 R V IH0 S", "JH AA1 V IH0 S", "JH AA1 R B IH0 S"]
SPANISH_KEYWORDS = SHIPPED_KEYWORDS + [
    "HH AA1 R B IH0 S",     # Spanish jota: [ˈxaɾβis]
    "HH AA1 R V IH0 S",
    "Y AA1 R B IH0 S",      # "Yarvis" with b
    "Y AA1 R V IH0 S",      # "Yarvis"
    "JH AA1 R B IY0 S",     # Spanish [i]
    "Y AA1 R B IY0 S",
]


def engine_catalog() -> dict:
    models = RUNS / "models"
    oww = features.OWW
    catalog = {
        "sherpa-shipped": SherpaEngine("sherpa-shipped", 0.5),
        "sherpa-user": SherpaEngine("sherpa-user", 1.0),     # the user's current slider position (maximum)
        "sherpa-es": SherpaEngine("sherpa-es", 0.5, SPANISH_KEYWORDS),
        "sherpa-es-max": SherpaEngine("sherpa-es-max", 1.0, SPANISH_KEYWORDS),
        "oww-hey-jarvis": ScoreEngine("oww-hey-jarvis", oww / "hey_jarvis_v0.1.onnx"),
    }
    for path in sorted(models.glob("*.onnx")):
        if path.name.endswith(".dyn.onnx") or path.stem.startswith("hey_jarvis"):
            continue
        meta = path.with_suffix(".json")
        length = json.loads(meta.read_text()).get("window", 16) if meta.exists() else 16
        catalog[path.stem] = ScoreEngine(path.stem, path, length)
    return catalog


def set_names(prefixes: tuple[str, ...] = ("pos-", "neg-", "self-", "stream-")) -> list[str]:
    return sorted(p.stem for p in EVAL.glob("*.json") if p.stem.startswith(prefixes))


def summarize(outcomes: dict[str, evaluate.Outcome]) -> dict:
    return {name: o.as_dict() for name, o in outcomes.items()}


def run_detection_engine(engine: SherpaEngine, names: list[str], refresh: bool) -> dict:
    results, timing = {}, {}
    for name in names:
        started = time.time()
        detections, t = engine.detections(name, refresh=refresh)
        results[name] = score_set(load_index(name), evaluate.debounce(detections)).as_dict()
        timing[name] = t
        print(f"    {engine.name} {name}: {time.time() - started:.1f}s", flush=True)
    frames = sum(t["frames"] for t in timing.values())
    mean = sum(t["frame_ms_mean"] * t["frames"] for t in timing.values()) / max(1, frames)
    return {"kind": "detections", "sets": results, "inference": {"frame_ms_mean": mean, "frame_seconds": 0.1,
            "p99_frame_ms": max((t["frame_ms_p99"] for t in timing.values()), default=0)}}


def run_score_engine(engine: ScoreEngine, names: list[str], refresh: bool, patience: int = 1) -> dict:
    traces = {}
    for name in names:
        traces[name] = engine.scores(name, refresh=refresh)
    per_threshold = {}
    for threshold in THRESHOLDS:
        per_threshold[str(threshold)] = {
            name: score_set(load_index(name), events_from_scores(trace, threshold, patience)).as_dict() for name, trace in traces.items()
        }
    chosen = choose_threshold(per_threshold)
    return {"kind": "scores", "patience": patience, "chosen_threshold": chosen, "sets": per_threshold[str(chosen)], "sweep": per_threshold}


def choose_threshold(per_threshold: dict) -> float:
    """The lowest threshold whose validation false activations stay under the target (hits are maximised by going low)."""
    for threshold in THRESHOLDS:
        sets = per_threshold[str(threshold)]
        val_neg = [v for k, v in sets.items() if k.startswith(("neg-val", "self-val"))]
        hours = sum(v["hours"] for v in val_neg)
        events = sum(v["events"] for v in val_neg)
        if hours == 0:
            continue
        if events / hours <= TARGET_FA_PER_HOUR * 4 and events <= 1:
            return threshold
    return THRESHOLDS[-1]


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--engines", default="all")
    parser.add_argument("--sets", default="")
    parser.add_argument("--refresh", action="store_true")
    parser.add_argument("--patience", type=int, default=1)
    args = parser.parse_args()
    catalog = engine_catalog()
    chosen = list(catalog) if args.engines == "all" else args.engines.split(",")
    names = set_names() if not args.sets else [n for n in set_names() if any(n.startswith(p) for p in args.sets.split(","))]
    out_dir = RUNS / "results"
    for name in chosen:
        engine = catalog[name]
        print(f"== {name}", flush=True)
        if isinstance(engine, SherpaEngine):
            result = run_detection_engine(engine, names, args.refresh)
        else:
            result = run_score_engine(engine, names, args.refresh, args.patience)
        path = out_dir / f"{name}.json"
        if path.exists() and args.sets:
            old = json.loads(path.read_text())
            old_sets = old.get("sets", {})
            old_sets.update(result["sets"])
            result["sets"] = old_sets
        evaluate.save(path, result)
        print_summary(name, result)


def print_summary(name: str, result: dict) -> None:
    sets = result["sets"]
    pos = {k: v for k, v in sets.items() if k.startswith("pos-test") or k.startswith("pos-ood")}
    line = []
    for k in sorted(pos):
        line.append(f"{k.replace('pos-', '')} {100 * (pos[k]['recall'] or 0):.1f}%")
    print(f"  {name}" + (f" @ {result.get('chosen_threshold')}" if result.get("kind") == "scores" else ""))
    print("   recall: " + ", ".join(line))
    for k, v in sets.items():
        if k.startswith(("stream-", "neg-test", "self-test")):
            print(f"   {k}: {v['events']} activations in {v['hours']:.2f} h" + (f" ({v['clip_false_accepts']}/{v['clips']} clips)" if v.get("clips") else ""))
    lat = [v["latency_ms"]["median"] for k, v in pos.items() if v.get("latency_ms")]
    if lat:
        print(f"   latency median (per set): {np.median(lat):.0f} ms")


if __name__ == "__main__":
    main()
