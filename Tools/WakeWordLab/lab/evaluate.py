"""Scoring of engine outputs on the rendered sets: hits, misses, latency, false activations.

An engine produces either *detections* (times, in seconds from the start of the stream — sherpa-onnx decides inside the
library) or a *score trace* (one score per 80 ms step — the openWakeWord family; any threshold can then be applied
afterwards, so a sweep costs nothing).

Rules, identical for every engine:
* a positive clip is detected when a detection falls in [wake start − 0.3 s, wake end + 1.2 s];
* latency is the detection time minus the wake word's end (end of its last sound, from the synthesiser's word timing);
* detections closer than 2 s to the previous one are one activation (the app's cooldown);
* a detection outside every positive window of a positive stream is a false activation (e.g. on the command).
"""

from __future__ import annotations

import json
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

from .features import step_time
from .render import EVAL

REFRACTORY = 2.0
WINDOW_BEFORE = 0.3
WINDOW_AFTER = 1.2


def load_index(name: str) -> dict:
    return json.loads((EVAL / f"{name}.json").read_text())


def load_stream(name: str) -> np.ndarray:
    return np.fromfile(EVAL / f"{name}.f32", dtype="<f4")


def debounce(times: list[float] | np.ndarray, refractory: float = REFRACTORY) -> list[float]:
    out: list[float] = []
    for t in sorted(times):
        if not out or t - out[-1] >= refractory:
            out.append(float(t))
    return out


def events_from_scores(scores: np.ndarray, threshold: float, patience: int = 1, refractory: float = REFRACTORY) -> list[float]:
    """Activation times: the step at which `patience` consecutive scores have reached `threshold`, with the cooldown."""
    above = scores >= threshold
    if patience > 1:
        run = np.zeros_like(scores, dtype=np.int32)
        count = 0
        for i, a in enumerate(above):
            count = count + 1 if a else 0
            run[i] = count
        trigger = run >= patience
    else:
        trigger = above
    idx = np.flatnonzero(trigger)
    return debounce([step_time(int(i)) for i in idx], refractory)


@dataclass
class Outcome:
    clips: int = 0
    hits: int = 0
    spurious: int = 0
    latencies: list[float] = field(default_factory=list)
    seconds: float = 0.0
    events: int = 0
    clip_false_accepts: int = 0
    per_group: dict = field(default_factory=dict)

    def as_dict(self) -> dict:
        lat = np.array(self.latencies) if self.latencies else np.array([np.nan])
        hours = self.seconds / 3600
        d = {
            "clips": self.clips, "hits": self.hits, "recall": self.hits / self.clips if self.clips else None,
            "spurious": self.spurious, "events": self.events, "hours": round(hours, 3),
            "fa_per_hour": self.events / hours if hours > 0 else None,
            "clip_false_accepts": self.clip_false_accepts,
            "latency_ms": {
                "median": float(np.nanmedian(lat) * 1000), "p95": float(np.nanpercentile(lat, 95) * 1000),
                "p99": float(np.nanpercentile(lat, 99) * 1000), "max": float(np.nanmax(lat) * 1000),
            } if self.latencies else None,
        }
        if self.per_group:
            d["groups"] = {k: {"clips": v[0], "hits": v[1], "recall": v[1] / v[0] if v[0] else None} for k, v in sorted(self.per_group.items())}
        return d


def group_key(clip: dict) -> list[str]:
    keys = [f"lang:{clip.get('lang')}", f"source:{clip.get('source')}", f"category:{clip.get('category')}"]
    if clip.get("family"):
        family = clip["family"]
        keys.append(f"family:{'english-J' if family == 'Jarvis' and clip.get('lang') == 'en' else ('spanish-J' if family in ('Jarvis', 'Járvis') else family)}")
        keys.append(f"hey:{'yes' if clip.get('form', '').lower().startswith(('hey', 'oye', 'ey', 'okay')) else 'no'}")
    return keys


def score_set(index: dict, detections: list[float]) -> Outcome:
    """Scores activation times (already debounced) against a rendered set."""
    detections = sorted(detections)
    outcome = Outcome(seconds=float(index["seconds"]))
    kind = index.get("kind")
    clips = index["clips"]
    if kind == "positive":
        used = np.zeros(len(detections), bool)
        times = np.array(detections) if detections else np.zeros(0)
        for clip in clips:
            outcome.clips += 1
            lo = clip["wake_start"] - WINDOW_BEFORE if clip["wake_start"] is not None else clip["offset"]
            hi = clip["wake_end"] + WINDOW_AFTER
            inside = np.flatnonzero((times >= lo) & (times <= hi))
            hit = inside.size > 0
            for key in group_key(clip):
                n, h = outcome.per_group.get(key, (0, 0))
                outcome.per_group[key] = (n + 1, h + int(hit))
            if hit:
                outcome.hits += 1
                used[inside] = True
                outcome.latencies.append(float(times[inside[0]] - clip["wake_end"]))
        outcome.spurious = int((~used).sum())
        outcome.events = outcome.spurious
    else:
        outcome.events = len(detections)
        if kind in ("negative", "self"):
            times = np.array(detections) if detections else np.zeros(0)
            for clip in clips:
                outcome.clips += 1
                hit = bool(np.any((times >= clip["offset"]) & (times <= clip["offset"] + clip["duration"] + 0.6)))
                outcome.clip_false_accepts += int(hit)
                for key in group_key(clip):
                    n, h = outcome.per_group.get(key, (0, 0))
                    outcome.per_group[key] = (n + 1, h + int(hit))
    return outcome


def save(path: Path, data: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=1, ensure_ascii=False))
