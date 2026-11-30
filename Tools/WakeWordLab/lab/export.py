"""Ships a trained model to the app.

    uv run python -m lab.export --model jarvis-dnn-r2 --balanced 0.99 --strict 0.999 --sensitive 0.95 --patience 2

Writes, in the repository:
* Models/WakeWord/jarvis.onnx          the classifier (input x [batch, 16, 96], output score [batch, 1])
* Models/WakeWord/jarvis.json          its card: operating thresholds (slider 0 / 0.5 / 1), patience, personalisation
                                       parameters, provenance, and the benchmark numbers it was chosen on
* Models/WakeWord/hard-negatives.f32   look-alike windows (16 × 96 float32 each) for the calibration's safety check
* Tests/NeuralWakeWordBackendTests/Fixtures/parity.json
                                       a short clip (Kokoro, Apache-2.0) with the scores this Python pipeline gives,
                                       so the Swift engine is checked against it step for step
"""

from __future__ import annotations

import argparse
import base64
import json
import shutil
from pathlib import Path

import numpy as np
import onnxruntime as ort

from . import audio, features, synth
from .engines import RUNS, stream_embeddings
from .evaluate import load_index
from .train import MODELS, TRAIN, load_sets

REPO = synth.REPO
TARGET = REPO / "Models" / "WakeWord"
FIXTURES = REPO / "Tests" / "NeuralWakeWordBackendTests" / "Fixtures"


def hard_negative_bank(model: Path, count: int = 400) -> np.ndarray:
    """The look-alike-word windows (training voices) the model scores highest: what a personal profile must not accept."""
    data = load_sets(["train-negative"])
    session = ort.InferenceSession(str(model), providers=["CPUExecutionProvider"])
    hard = np.flatnonzero(data["w"] > 1)
    x = data["x"][hard].astype(np.float32)
    scores = np.concatenate([session.run(None, {"x": x[i:i + 8192]})[0].reshape(-1) for i in range(0, x.shape[0], 8192)])
    top = np.argsort(-scores)[:count]
    return x[top]


def parity_fixture(model: Path) -> dict:
    rng = np.random.default_rng(42)
    speech = synth.kokoro_synthesize("Hey Jarvis, what time is it?", "af_heart").samples
    clip = audio.to_peak(audio.trim_silence(speech)[0], -12)
    x = np.concatenate([audio.room_noise(features.STEP * 30, rng, -60), clip + audio.room_noise(clip.size, rng, -60), audio.room_noise(features.STEP * 12, rng, -60)])
    x = x[: x.size // features.STEP * features.STEP]
    pcm = np.round(np.clip(x, -1, 1) * 32767).astype(np.int16)
    x16 = pcm.astype(np.float32) / 32767
    fx = features.FeatureExtractor(backend="ort", threads=1)
    emb = fx.embeddings(x16)
    windows, ends = features.windows(emb, 16)
    session = ort.InferenceSession(str(model), providers=["CPUExecutionProvider"])
    scores = session.run(None, {"x": windows.astype(np.float32)})[0].reshape(-1)
    return {
        "source": "Kokoro af_heart, 'Hey Jarvis, what time is it?', room noise −60 dBFS, 16-bit",
        "pcm16_base64": base64.b64encode(pcm.tobytes()).decode(),
        "first_scored_step": int(ends[0]),
        "scores": [round(float(v), 6) for v in scores],
        "embedding_first8_at_max": [round(float(v), 6) for v in emb[ends[int(np.argmax(scores))]][:8]],
        "max_step": int(ends[int(np.argmax(scores))]),
    }


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--strict", type=float, required=True)
    parser.add_argument("--balanced", type=float, required=True)
    parser.add_argument("--sensitive", type=float, required=True)
    parser.add_argument("--patience", type=int, default=1)
    parser.add_argument("--personal", default="{}", help="JSON of NeuralVoiceTrainer.Parameters overrides")
    args = parser.parse_args()
    model = MODELS / f"{args.model}.onnx"
    card = json.loads(model.with_suffix(".json").read_text())
    TARGET.mkdir(parents=True, exist_ok=True)
    FIXTURES.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(model, TARGET / "jarvis.onnx")
    results = RUNS / "results" / f"{args.model}.json"
    summary = {}
    if results.exists():
        sets = json.loads(results.read_text())["sets"]
        summary = {k: {kk: v.get(kk) for kk in ("recall", "events", "hours", "clip_false_accepts", "clips")} for k, v in sets.items()}
    personal = {"length": 10, "weight": 0.6, "scoreFloor": 0.02, "margin": 0.03, "minimumThreshold": 0.6, "maximumThreshold": 0.97, "minimumUtterances": 6}
    personal.update(json.loads(args.personal))
    (TARGET / "jarvis.json").write_text(json.dumps({
        "name": args.model, "trained": card.get("trained"), "arch": card.get("arch"), "params": card.get("params"),
        "input": "openWakeWord v0.5.1 front end: 16 speech embeddings (1.28 s) × 96",
        "thresholds": {"strict": args.strict, "balanced": args.balanced, "sensitive": args.sensitive},
        "patience": args.patience, "personalization": personal,
        "training": "Tools/WakeWordLab (lab.build_corpus, lab.train); voices of the test sets never used",
        "benchmark": summary,
    }, indent=1, ensure_ascii=False))
    bank = hard_negative_bank(model)
    bank.astype("<f4").tofile(TARGET / "hard-negatives.f32")
    (FIXTURES / "parity.json").write_text(json.dumps(parity_fixture(model)))
    print(f"exported {args.model} → {TARGET} ({bank.shape[0]} look-alike windows) and the parity fixture")
    _ = (stream_embeddings, load_index, TRAIN)


if __name__ == "__main__":
    main()
