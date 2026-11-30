"""openWakeWord-family features, computed for whole clips with exactly the timing of the streaming detector.

The streaming detector (openWakeWord, and Friday's Swift port of it) works in 80 ms steps (1280 samples at 16 kHz). After
T samples have arrived (T a multiple of 1280) it has the log-mel frames that *start* at or before T − 640 (frame f covers
samples [160·f, 160·f + 512)), i.e. T/160 − 3 frames; it embeds the last 76 of them (Google's speech_embedding, 96
values), and the wake-word classifier reads the last 16 embeddings (1.28 s). Computing the mel spectrogram of the whole
clip once gives the same frames on the same grid, so this module produces, for every 80 ms step, the embedding the
streaming detector would have produced — and therefore the same classifier scores, without the per-chunk overhead.
"""

from __future__ import annotations

from pathlib import Path

import numpy as np
import onnxruntime as ort

from .synth import ROOT

OWW = ROOT / "data" / "downloads" / "openwakeword"
STEP = 1280            # samples per detector step (80 ms)
MEL_WINDOW = 76        # mel frames per embedding
EMBED_DIM = 96


def _session(path: Path, threads: int) -> ort.InferenceSession:
    options = ort.SessionOptions()
    options.intra_op_num_threads = threads
    options.inter_op_num_threads = 1
    return ort.InferenceSession(str(path), sess_options=options, providers=["CPUExecutionProvider"])


class FeatureExtractor:
    """`backend="mps"` runs the embedding network on the Mac's GPU through PyTorch (≈10× the CPU's throughput, within
    4e-5 of ONNX Runtime); "ort" uses ONNX Runtime on the CPU exactly as the app does."""

    def __init__(self, threads: int = 8, backend: str = "mps") -> None:
        self.mel = _session(OWW / "melspectrogram.onnx", threads)
        self.backend = backend
        if backend == "mps":
            import onnx
            import torch
            from onnx2torch import convert

            self._torch = torch
            self._device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
            self._net = convert(onnx.load(str(OWW / "embedding_model.onnx"))).eval().to(self._device)
        else:
            self.embed = _session(OWW / "embedding_model.onnx", threads)

    def _embed(self, windows: np.ndarray) -> np.ndarray:
        if self.backend == "mps":
            with self._torch.no_grad():
                out = self._net(self._torch.from_numpy(windows).to(self._device))
                return out.reshape(windows.shape[0], EMBED_DIM).float().cpu().numpy()
        return self.embed.run(None, {"input_1": windows})[0].reshape(windows.shape[0], EMBED_DIM)

    def melspectrogram(self, samples: np.ndarray) -> np.ndarray:
        """[frames, 32] log-mel frames of float audio in [-1, 1] (scaled to 16-bit range as the model expects)."""
        x = np.clip(samples, -1, 1) * 32767.0
        x = np.round(x).astype(np.float32)[None, :]   # the streaming detector hands the model int16 values
        spec = self.mel.run(None, {"input": x})[0]
        spec = np.squeeze(spec, axis=(0, 1)) if spec.ndim == 4 else np.squeeze(spec)
        return (spec / 10.0 + 2.0).astype(np.float32)

    def embeddings(self, samples: np.ndarray, batch: int = 4096) -> np.ndarray:
        """[steps, 96]: the embedding available after each 80 ms step (rows before enough audio has arrived are NaN)."""
        mel = self.melspectrogram(samples)
        steps = samples.size // STEP
        out = np.full((steps, EMBED_DIM), np.nan, dtype=np.float32)
        ends = [(j, (j + 1) * STEP // 160 - 3) for j in range(steps)]
        ready = [(j, end) for j, end in ends if end >= MEL_WINDOW and end <= mel.shape[0]]
        for start in range(0, len(ready), batch):
            chunk = ready[start:start + batch]
            windows = np.stack([mel[end - MEL_WINDOW:end] for _, end in chunk])[:, :, :, None]
            emb = self._embed(windows.astype(np.float32))
            for (j, _), row in zip(chunk, emb):
                out[j] = row
        return out


def windows(embeddings: np.ndarray, length: int = 16) -> tuple[np.ndarray, np.ndarray]:
    """All classifier inputs [n, length, 96] of a clip and the step index each one ends at (only complete windows)."""
    valid = ~np.isnan(embeddings[:, 0])
    first = int(np.argmax(valid)) if valid.any() else embeddings.shape[0]
    ends = np.arange(first + length - 1, embeddings.shape[0])
    if ends.size == 0:
        return np.zeros((0, length, EMBED_DIM), np.float32), ends
    idx = ends[:, None] - np.arange(length - 1, -1, -1)[None, :]
    return embeddings[idx], ends


def step_time(step: int) -> float:
    """Seconds from the clip start at which the detector has the result of step `step` (the end of that 80 ms)."""
    return (step + 1) * STEP / 16_000
