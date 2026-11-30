"""Chooses each score engine's operating point without looking at what is reported, and writes the comparison tables.

    uv run python -m lab.report [--engines …]   → runs/report.json and runs/report.md

Selection uses only: the validation clips (pos-val-*, neg-val-*: voices of their own, never in training or testing) and
the FIRST HALF (by time) of each real-speech stream. Reported: every test and out-of-distribution positive set, the test
negatives, Friday's own voice, the SECOND HALF of the real-speech streams, music and noise.

Rule: among (threshold, patience), the highest mean validation recall whose false activations on the first halves stay
within the budget: ≤ 1 per hour of Spanish speech, ≤ 0.3 per hour of English speech, ≤ 2 per hour of TV-like Spanish
over music, and ≤ 5 % of validation look-alike clips.
"""

from __future__ import annotations

import argparse
import json

import numpy as np

from .bench import THRESHOLDS
from .engines import RUNS
from .evaluate import debounce, events_from_scores, load_index, score_set

BUDGET = {"stream-speech-es": 1.0, "stream-speech-en": 0.3, "stream-tv-es": 2.0}
NEG_VAL_BUDGET = 0.05
POS_VAL = ["pos-val-clean", "pos-val-quiet", "pos-val-music", "pos-val-far"]
REPORT_POS = ["pos-test-clean", "pos-test-quiet", "pos-test-loud", "pos-test-far", "pos-test-whisper", "pos-test-fast", "pos-test-slow",
              "pos-test-music", "pos-test-babble", "pos-test-noise", "pos-ood-clean", "pos-ood-quiet", "pos-ood-far", "pos-ood-fast", "pos-ood-music", "pos-ood-noise"]
REPORT_NEG = ["neg-test+ood-clean", "neg-test+ood-quiet", "neg-test+ood-loud", "self-test+ood-clean", "self-test+ood-loud"]
STREAMS = ["stream-speech-es", "stream-speech-en", "stream-tv-es", "stream-music", "stream-noise"]


def halves(events: list[float], seconds: float) -> tuple[float, float]:
    """Activations per hour in the first and the second half of a stream."""
    half = seconds / 2
    first = sum(1 for t in events if t < half)
    second = len(events) - first
    return first / (half / 3600), second / (half / 3600)


def detections_for(engine: str, name: str, threshold: float | None, patience: int) -> list[float]:
    if threshold is None:
        data = json.loads((RUNS / "detections" / engine / f"{name}.json").read_text())
        return debounce(data["detections"])
    trace = np.load(RUNS / "scores" / engine / f"{name}.npy")
    return events_from_scores(trace, threshold, patience)


def available(engine: str, name: str, scored: bool) -> bool:
    return (RUNS / ("scores" if scored else "detections") / engine / f"{name}.{'npy' if scored else 'json'}").exists()


def select(engine: str) -> tuple[float, int, dict]:
    best = None
    for patience in (1, 2, 3):
        for threshold in THRESHOLDS:
            ok = True
            fa = {}
            for name, budget in BUDGET.items():
                first, _ = halves(detections_for(engine, name, threshold, patience), load_index(name)["seconds"])
                fa[name] = first
                ok &= first <= budget
            neg = [score_set(load_index(n), detections_for(engine, n, threshold, patience)) for n in ("neg-val-clean", "neg-val-quiet", "neg-val-loud")]
            neg_rate = sum(o.clip_false_accepts for o in neg) / max(1, sum(o.clips for o in neg))
            ok &= neg_rate <= NEG_VAL_BUDGET
            if not ok:
                continue
            recalls = [score_set(load_index(n), detections_for(engine, n, threshold, patience)) for n in POS_VAL]
            recall = sum(o.hits for o in recalls) / sum(o.clips for o in recalls)
            if best is None or recall > best[2]["val_recall"] + 1e-9:
                best = (threshold, patience, {"val_recall": recall, "neg_val_rate": neg_rate, "first_half_fa": fa})
    if best is None:
        return THRESHOLDS[-1], 3, {"val_recall": None, "note": "no setting met the budget"}
    return best


def evaluate_engine(engine: str, threshold: float | None, patience: int) -> dict:
    out = {"threshold": threshold, "patience": patience, "positives": {}, "negatives": {}, "streams": {}}
    lat_all = []
    for name in REPORT_POS:
        if not available(engine, name, threshold is not None):
            continue
        o = score_set(load_index(name), detections_for(engine, name, threshold, patience))
        d = o.as_dict()
        out["positives"][name] = {"recall": d["recall"], "latency_ms": d["latency_ms"], "spurious": d["spurious"],
                                  "groups": {k: v["recall"] for k, v in d.get("groups", {}).items()}}
        if name in ("pos-test-clean", "pos-ood-clean"):
            lat_all += o.latencies
    for name in REPORT_NEG:
        if not available(engine, name, threshold is not None):
            continue
        o = score_set(load_index(name), detections_for(engine, name, threshold, patience))
        d = o.as_dict()
        out["negatives"][name] = {"clip_false_accepts": d["clip_false_accepts"], "clips": d["clips"], "events": d["events"], "hours": d["hours"],
                                  "groups": {k: v["recall"] for k, v in d.get("groups", {}).items() if k.startswith(("category", "lang"))}}
    for name in STREAMS:
        if not available(engine, name, threshold is not None):
            continue
        events = detections_for(engine, name, threshold, patience)
        seconds = load_index(name)["seconds"]
        first, second = halves(events, seconds)
        out["streams"][name] = {"events": len(events), "hours": round(seconds / 3600, 2), "per_hour": len(events) / (seconds / 3600),
                                "first_half_per_hour": first, "second_half_per_hour": second}
    if lat_all:
        arr = np.array(lat_all) * 1000
        out["latency_ms"] = {"median": float(np.median(arr)), "p95": float(np.percentile(arr, 95)), "p99": float(np.percentile(arr, 99)), "max": float(arr.max())}
    return out


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--engines", default="sherpa-shipped,sherpa-user,sherpa-es,sherpa-es-max,oww-hey-jarvis,jarvis-dnn,jarvis-dnn-r2,jarvis-tcn-r2,jarvis-dnn-r3,jarvis-core-r3")
    args = parser.parse_args()
    report = {}
    for engine in args.engines.split(","):
        scored = (RUNS / "scores" / engine).exists()
        if not scored and not (RUNS / "detections" / engine).exists():
            continue
        if scored:
            threshold, patience, info = select(engine)
        else:
            threshold, patience, info = None, 1, {}
        report[engine] = {"selection": info, **evaluate_engine(engine, threshold, patience)}
        r = report[engine]
        pos = r["positives"]
        print(f"{engine:16s} thr {threshold} p{patience} | test clean {pos.get('pos-test-clean', {}).get('recall', float('nan')):.3f} "
              f"far {pos.get('pos-test-far', {}).get('recall', float('nan')):.3f} ood {pos.get('pos-ood-clean', {}).get('recall', float('nan')):.3f} | "
              + " ".join(f"{k.split('-', 1)[1]} {v['second_half_per_hour']:.2f}/h" for k, v in r["streams"].items()), flush=True)
    (RUNS / "report.json").write_text(json.dumps(report, indent=1, default=float))


if __name__ == "__main__":
    main()
