"""microWakeWord's pre-trained "hey jarvis" (pymicro-wakeword: TFLite micro model, 10 ms features) over the same streams.

    uv run python -m lab.micro [--sets pos-test-clean,…]

Writes detections for two cut-offs (its own 0.97, and 0.8) to runs/detections/micro-hey-jarvis-<cutoff>/, so the report
treats it like any other detection engine. Probabilities are averaged over its sliding window as in its own code.
"""

from __future__ import annotations

import argparse
import json
import time

import numpy as np

from .engines import RUNS
from .evaluate import debounce, load_stream

CUTOFFS = (0.97, 0.8)
DEFAULT_SETS = "pos-test-clean,pos-test-quiet,pos-test-far,pos-test-music,pos-ood-clean,neg-test+ood-clean,self-test+ood-loud,stream-speech-es,stream-speech-en,stream-tv-es,stream-music,stream-noise,pos-val-clean,pos-val-quiet,pos-val-music,pos-val-far,neg-val-clean,neg-val-quiet,neg-val-loud"


def run_set(name: str) -> dict[float, list[float]]:
    from pymicro_wakeword import MicroWakeWord, MicroWakeWordFeatures, Model

    model = MicroWakeWord.from_builtin(Model.HEY_JARVIS)
    features = MicroWakeWordFeatures()
    stream = load_stream(name)
    pcm = (np.clip(stream, -1, 1) * 32767).astype(np.int16)
    hits: dict[float, list[float]] = {c: [] for c in CUTOFFS}
    chunk = 1600   # 100 ms of audio per call; time is tracked in 10 ms feature steps
    feature_index = 0
    for start in range(0, pcm.size - chunk + 1, chunk):
        for f in features.process_streaming(pcm[start:start + chunk].tobytes()):
            feature_index += 1
            p = model.process_streaming_prob(f)
            if p is None:
                continue
            for c in CUTOFFS:
                if p > c:
                    hits[c].append(feature_index * 0.01 + 0.02)
    return {c: debounce(v) for c, v in hits.items()}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--sets", default=DEFAULT_SETS)
    args = parser.parse_args()
    for name in args.sets.split(","):
        started = time.time()
        hits = run_set(name)
        for cutoff, times in hits.items():
            out = RUNS / "detections" / f"micro-hey-jarvis-{cutoff}" / f"{name}.json"
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(json.dumps({"detections": times, "timing": {}}))
        print(f"  {name}: {len(hits[CUTOFFS[0]])} detections at {CUTOFFS[0]} ({time.time() - started:.0f}s)", flush=True)


if __name__ == "__main__":
    main()
