"""The engines under comparison, each run over the rendered evaluation streams.

* ``sherpa``  — the engine Friday ships (sherpa-onnx open-vocabulary keyword spotter, phone-based zh/en model) driven by
  `friday-bench kws-batch`, i.e. with the app's own activity gate, level stage and tuning. Detections come from the
  library; a sweep means re-running with another boost.
* ``oww``     — openWakeWord-family classifiers over Google's speech embeddings (the pre-trained "hey jarvis" model and the
  models trained here). Their score traces are cached, so thresholds are swept for free.
"""

from __future__ import annotations

import json
import subprocess
import tempfile
from pathlib import Path

import numpy as np
import onnx
import onnxruntime as ort

from . import features
from .evaluate import load_index, load_stream
from .render import EVAL
from .synth import REPO, ROOT

RUNS = ROOT / "runs"
BENCH = REPO / ".build" / "release" / "friday-bench"


class SherpaEngine:
    def __init__(self, name: str, sensitivity: float = 0.5, keywords: list[str] | None = None, extra: list[str] | None = None) -> None:
        self.name = name
        self.sensitivity = sensitivity
        self.keywords = keywords
        self.extra = extra or []

    def detections(self, set_name: str, refresh: bool = False) -> tuple[list[float], dict]:
        cache = RUNS / "detections" / self.name / f"{set_name}.json"
        if cache.exists() and not refresh:
            data = json.loads(cache.read_text())
            return data["detections"], data["timing"]
        samples = (EVAL / f"{set_name}.f32").stat().st_size // 4
        with tempfile.TemporaryDirectory() as tmp:
            index = Path(tmp) / "index.json"
            index.write_text(json.dumps([{"id": set_name, "offset": 0, "count": samples}]))
            command = [str(BENCH), "kws-batch", str(EVAL / f"{set_name}.f32"), str(index), "--sensitivity", str(self.sensitivity)]
            if self.keywords:
                kw = Path(tmp) / "keywords.txt"
                kw.write_text("\n".join(self.keywords) + "\n")
                command += ["--keywords-file", str(kw)]
            command += self.extra
            result = subprocess.run(command, capture_output=True, text=True, cwd=REPO, check=True)
        line = json.loads(result.stdout.strip().splitlines()[-1])
        timing = json.loads([l for l in result.stderr.strip().splitlines() if l.startswith("{")][-1])
        cache.parent.mkdir(parents=True, exist_ok=True)
        cache.write_text(json.dumps({"detections": line["detections"], "timing": timing}))
        return line["detections"], timing


# --- openWakeWord family ---------------------------------------------------------------------------------------------

_EXTRACTOR: features.FeatureExtractor | None = None


def extractor() -> features.FeatureExtractor:
    global _EXTRACTOR
    if _EXTRACTOR is None:
        _EXTRACTOR = features.FeatureExtractor(threads=8)
    return _EXTRACTOR


def stream_embeddings(set_name: str) -> np.ndarray:
    """[steps, 96] float16 embeddings of a whole rendered stream (cached next to it)."""
    cache = EVAL / f"{set_name}.emb.npy"
    if cache.exists():
        return np.load(cache)
    stream = load_stream(set_name)
    steps = stream.size // features.STEP
    out = np.full((steps, features.EMBED_DIM), np.nan, np.float32)
    segment = 750   # steps per segment (60 s)
    context = 12    # steps of audio before a segment (≥ 76 mel frames)
    for a in range(0, steps, segment):
        b = min(steps, a + segment)
        start = max(0, a - context)
        piece = stream[start * features.STEP: b * features.STEP]
        emb = extractor().embeddings(piece)
        rows = emb[a - start: b - start]
        out[a:b] = rows
    np.save(cache, out.astype(np.float16))
    return out.astype(np.float16)


def dynamic_batch(path: Path) -> Path:
    """A copy of a fixed-batch classifier (openWakeWord's are [1, 16, 96]) whose batch dimension is free."""
    target = RUNS / "models" / (path.stem + ".dyn.onnx")
    if target.exists():
        return target
    model = onnx.load(str(path))
    for value in list(model.graph.input) + list(model.graph.output):
        value.type.tensor_type.shape.dim[0].dim_param = "batch"
    target.parent.mkdir(parents=True, exist_ok=True)
    onnx.save(model, str(target))
    return target


class ScoreEngine:
    """A classifier over windows of `length` embeddings; `scores()` gives one score per 80 ms step of a stream."""

    def __init__(self, name: str, model: Path, length: int = 16) -> None:
        self.name = name
        self.length = length
        self.path = model
        options = ort.SessionOptions()
        options.intra_op_num_threads = 8
        try:
            self.session = ort.InferenceSession(str(dynamic_batch(model)), sess_options=options, providers=["CPUExecutionProvider"])
            self.batched = True
        except Exception:  # noqa: BLE001 - a model whose graph pins the batch size runs one window at a time
            self.session = ort.InferenceSession(str(model), sess_options=options, providers=["CPUExecutionProvider"])
            self.batched = False
        self.input = self.session.get_inputs()[0].name

    def predict(self, windows: np.ndarray) -> np.ndarray:
        if windows.shape[0] == 0:
            return np.zeros(0, np.float32)
        windows = windows.astype(np.float32)
        if self.batched:
            try:
                out = []
                for i in range(0, windows.shape[0], 4096):
                    out.append(self.session.run(None, {self.input: windows[i:i + 4096]})[0].reshape(-1))
                return np.concatenate(out)
            except Exception:  # noqa: BLE001 - graphs with control flow on the batch size (openWakeWord's) run one by one
                options = ort.SessionOptions()
                options.intra_op_num_threads = 1
                self.session = ort.InferenceSession(str(self.path), sess_options=options, providers=["CPUExecutionProvider"])
                self.input = self.session.get_inputs()[0].name
                self.batched = False
        return np.array([self.session.run(None, {self.input: w[None]})[0].reshape(-1)[0] for w in windows], np.float32)

    def scores(self, set_name: str, refresh: bool = False) -> np.ndarray:
        cache = RUNS / "scores" / self.name / f"{set_name}.npy"
        if cache.exists() and not refresh:
            return np.load(cache)
        emb = stream_embeddings(set_name).astype(np.float32)
        windows, ends = features.windows(emb, self.length)
        trace = np.zeros(emb.shape[0], np.float32)
        trace[ends] = self.predict(windows)
        cache.parent.mkdir(parents=True, exist_ok=True)
        np.save(cache, trace)
        return trace
