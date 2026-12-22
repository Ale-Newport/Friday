"""Second stage of the wake word: an acoustic verifier for the moments the first stage accepts.

The first stage (the shipped classifier over 80 ms speech embeddings, `Models/WakeWord/jarvis.onnx`) is cheap and runs
whenever there is sound. Its remaining false activations in real Spanish speech are words built like the Spanish
"Yarvis" — *hallarlo*, *llevarlos*, *gallardo*, *ya los* — which it scores as high as the wake word itself, so no
threshold separates them. The verifier looks again, only at those moments, at the sound itself: 150 log-mel frames
(10 ms, 32 bands; the frames the first stage's front end has already computed), a finer view than 80 ms embeddings, with
a small residual network of temporal convolutions (TC-ResNet style) trained on exactly the moments the first stage gets
right and wrong — mined from ≈ 140 h of real Spanish read speech by other speakers than any test set, plus the corpus's
look-alike words.

    uv run python -m lab.stage2 mine                        # candidates → data/stage2/*.npz (resumable per part)
    uv run python -m lab.stage2 fit --name verifier-r1       # → runs/models/verifier-r1.onnx
    uv run python -m lab.stage2 bench --name verifier-r1     # cascade on every evaluation set → runs/results/cascade-verifier-r1.json
    uv run python -m lab.stage2 export --name verifier-r1    # → Models/WakeWord/verifier.onnx, the card, the Swift parity fixture

The cascade is simulated exactly as `NeuralWakeWordEngine` runs it: at a step where the first stage has reached its
threshold for `patience` steps outside the refractory period, the verifier reads the mel frames that end with the first
stage's window; below its threshold, nothing happens and the next step is checked again.
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import time
from pathlib import Path

import numpy as np
import onnxruntime as ort

from . import audio, features
from .evaluate import debounce, load_index, score_set
from .render import CORPUS, DOWNLOADS, EVAL, libri_utterances, load_manifest, music_bed, scale_rms, seed_of
from .synth import REPO, ROOT
from .train import Pools, augment, place

STAGE2 = ROOT / "data" / "stage2"
MODELS = ROOT / "runs" / "models"
RESULTS = ROOT / "runs" / "results"
STAGE1 = MODELS / "jarvis-ens-r3.onnx"                        # the shipped first stage (same bytes as Models/WakeWord/jarvis.onnx)
STAGE1_SCORES = ROOT / "runs" / "scores" / "ens-mean-r3-core"  # its cached traces on the evaluation sets
TARGET = REPO / "Models" / "WakeWord"
FIXTURES = REPO / "Tests" / "NeuralWakeWordBackendTests" / "Fixtures"
STEP, RATE = features.STEP, audio.RATE
FRAMES = 150          # frames the verifier reads (1.5 s)
STORE = 158           # frames kept per candidate: crops of FRAMES ending up to one step earlier (training jitter)
BANDS = 32
CAND_MIN = 0.05       # first-stage score from which a training window counts as a candidate
PATIENCE = 3
REFRACTORY_STEPS = 13
POS_FROM, POS_TO = -0.05, 0.8   # positive windows end within this of the wake word's end
NEG_AFTER = 1.6                 # windows ending this long after the word no longer hold it
SOURCES = {"pos": 0, "neg": 1, "extra": 2, "speech-es": 3, "speech-en": 4, "tv": 5, "music": 6, "noise": 7}
TRAIN_SHARDS = ["00", "01", "10", "19"]
VAL_SHARDS = ["02", "28"]
HOURS_PER_SPEAKER = 6.0


def end_frame(step: int) -> int:
    """The mel frame (exclusive) at which the first stage's newest embedding ends after `step` (frames from the same origin)."""
    return (step + 1) * STEP // 160 - 3


class Frontend:
    """Mel frames, embeddings and first-stage scores of long audio, in segments, on the app's frame grid."""

    SEGMENT = 750
    CONTEXT = 32   # steps of audio before a segment: 16 embeddings × 76 mel frames, and the verifier's 158 frames

    def __init__(self) -> None:
        self.fx = features.FeatureExtractor(backend="mps")
        options = ort.SessionOptions()
        options.intra_op_num_threads = 8
        self.stage1 = ort.InferenceSession(str(STAGE1), sess_options=options, providers=["CPUExecutionProvider"])

    def segments(self, stream: np.ndarray):
        """Yields (a, b, scores[b − a], mel, offset): first-stage scores of steps a…b−1 and the mel frames of the
        segment, whose row r is frame `offset + r` of the stream."""
        steps = stream.size // STEP
        for a in range(0, steps, self.SEGMENT):
            b = min(steps, a + self.SEGMENT)
            s0 = max(0, a - self.CONTEXT)
            mel = self.fx.melspectrogram(stream[s0 * STEP: b * STEP])
            n = b - s0
            emb = np.full((n, features.EMBED_DIM), np.nan, np.float32)
            ready = [(jj, end_frame(jj)) for jj in range(n) if features.MEL_WINDOW <= end_frame(jj) <= mel.shape[0]]
            if ready:
                windows = np.stack([mel[e - features.MEL_WINDOW:e] for _, e in ready])[:, :, :, None]
                for start in range(0, len(ready), 4096):
                    chunk = ready[start:start + 4096]
                    out = self.fx._embed(windows[start:start + len(chunk)].astype(np.float32))
                    for (jj, _), row in zip(chunk, out, strict=True):
                        emb[jj] = row
            scores = np.zeros(b - a, np.float32)
            idx = np.arange(a - s0, n)
            valid = idx >= 15
            if valid.any():
                rows = idx[valid]
                w = emb[rows[:, None] - np.arange(15, -1, -1)[None, :]]
                ok = ~np.isnan(w).any(axis=(1, 2))
                if ok.any():
                    x = w[ok].astype(np.float32)
                    s = np.concatenate([self.stage1.run(None, {"x": x[i:i + 8192]})[0].reshape(-1) for i in range(0, x.shape[0], 8192)])
                    out = np.zeros(rows.size, np.float32)
                    out[ok] = s
                    scores[valid] = out
            yield a, b, scores, mel, s0 * 8


def mel_window(mel: np.ndarray, offset: int, step: int, frames: int) -> np.ndarray | None:
    end = end_frame(step) - offset
    return mel[end - frames:end] if end - frames >= 0 and end <= mel.shape[0] else None


# --- Mining ------------------------------------------------------------------------------------------------------------

class Collector:
    def __init__(self) -> None:
        self.x: list[np.ndarray] = []
        self.y: list[int] = []
        self.s1: list[float] = []
        self.src: list[int] = []
        self.es: list[bool] = []

    def add(self, window: np.ndarray, label: int, score: float, source: str, spanish: bool) -> None:
        self.x.append(window.astype(np.float16))
        self.y.append(label)
        self.s1.append(score)
        self.src.append(SOURCES[source])
        self.es.append(spanish)

    def save(self, path: Path) -> dict:
        data = {"x": np.stack(self.x) if self.x else np.zeros((0, STORE, BANDS), np.float16),
                "y": np.array(self.y, np.int8), "s1": np.array(self.s1, np.float16),
                "src": np.array(self.src, np.int8), "es": np.array(self.es, bool)}
        path.parent.mkdir(parents=True, exist_ok=True)
        np.savez(path, **data)
        return data


def mine_clips(front: Frontend, records: list[dict], copies: int, seed: str, pools: Pools, out: Collector,
               source_of, easy: float) -> None:
    """Augments every record `copies` times (fresh seeds: not the first stage's own training copies) and keeps the
    windows the first stage would hand on, labelled by the word's timing, plus a sample of easy negatives."""
    rng_pick = np.random.default_rng(seed_of("pick", seed))
    for first in range(0, len(records), 200):
        pieces, spans, position = [], [], 0
        for record in records[first:first + 200]:
            clip = audio.load(CORPUS / record["path"])
            for copy in range(copies):
                rng = np.random.default_rng(seed_of("stage2", seed, record["id"], str(copy)))
                speech, factor = augment(clip, rng, pools)
                placed, lead = place(speech, rng, pools)
                pad = (-placed.size) % STEP
                if pad:
                    placed = np.concatenate([placed, audio.room_noise(pad, rng, -70)])
                ws = None if record.get("wake_start") is None else lead / RATE + record["wake_start"] * factor
                we = None if record.get("wake_end") is None else lead / RATE + record["wake_end"] * factor
                spans.append((position // STEP, placed.size // STEP, ws, we, record))
                pieces.append(placed)
                position += placed.size
        stream = np.concatenate(pieces)
        scores = np.zeros(stream.size // STEP, np.float32)
        mels = []
        for a, b, s, mel, offset in front.segments(stream):
            scores[a:b] = s
            mels.append((a, b, mel, offset))
        for start, n, ws, we, record in spans:
            positive = record["kind"] == "positive" and we is not None
            for k in range(n):
                j = start + k
                t = (k + 1) * STEP / RATE
                if positive:
                    if we + POS_FROM <= t <= we + POS_TO:
                        label = 1
                    elif t < (ws or 0) + 0.15 or t > we + NEG_AFTER:
                        label = 0
                    else:
                        continue
                else:
                    label = 0
                score = float(scores[j])
                keep = score >= CAND_MIN or (rng_pick.random() < (0.1 if label == 1 else easy))
                if not keep:
                    continue
                _, _, mel, offset = mels[j // Frontend.SEGMENT]
                w = mel_window(mel, offset, j, STORE)
                if w is not None:
                    out.add(w, label, score, source_of(record), record.get("lang") == "es")
        print(f"    {min(first + 200, len(records))}/{len(records)} clips, {len(out.y)} windows", flush=True)


def mine_stream(front: Frontend, stream: np.ndarray, source: str, spanish: bool, out: Collector, easy: float, seed: str) -> None:
    rng = np.random.default_rng(seed_of("pick", seed))
    for a, b, s, mel, offset in front.segments(stream):
        for k in np.flatnonzero((s >= CAND_MIN) | (rng.random(b - a) < easy)):
            w = mel_window(mel, offset, a + int(k), STORE)
            if w is not None:
                out.add(w, 0, float(s[k]), source, spanish)


def mls_rows(shards: list[str], exclude: set[int], hours_per_speaker: float):
    """(speaker, audio) of MLS Spanish train shards, at most `hours_per_speaker` per speaker, speakers in `exclude` left out."""
    import pyarrow.parquet as pq
    import soundfile as sf

    seconds: dict[int, float] = {}
    for shard in shards:
        path = DOWNLOADS / "realspeech" / f"mls_spanish_train-{shard}.parquet"
        table = pq.ParquetFile(path)
        for batch in table.iter_batches(columns=["audio", "speaker_id", "audio_duration"], batch_size=256):
            d = batch.to_pydict()
            for item, speaker, duration in zip(d["audio"], d["speaker_id"], d["audio_duration"], strict=True):
                if speaker in exclude or seconds.get(speaker, 0.0) >= hours_per_speaker * 3600:
                    continue
                data, rate = sf.read(io.BytesIO(item["bytes"]), dtype="float32")
                seconds[speaker] = seconds.get(speaker, 0.0) + float(duration)
                yield speaker, audio.resample(data if data.ndim == 1 else data.mean(axis=1), rate)


def shard_speakers(shards: list[str]) -> set[int]:
    import pyarrow.parquet as pq

    out: set[int] = set()
    for shard in shards:
        out |= set(pq.read_table(DOWNLOADS / "realspeech" / f"mls_spanish_train-{shard}.parquet", columns=["speaker_id"]).column(0).to_pylist())
    return out


def speech_chunks(rows, rng: np.random.Generator, hours: float = 1.5):
    """Concatenates utterances into ≈`hours` streams as a laptop in a room hears people talk; every fourth under music."""
    pieces, total, count = [], 0, 0
    for _, x in rows:
        y = audio.to_peak(audio.microphone(x, "laptop"), float(rng.uniform(-36, -6)))
        pieces += [y, np.zeros(int(rng.uniform(0.15, 1.2) * RATE), np.float32)]
        total += y.size
        if total >= hours * 3600 * RATE:
            yield finish_chunk(pieces, rng, count % 4 == 3)
            pieces, total, count = [], 0, count + 1
    if pieces:
        yield finish_chunk(pieces, rng, count % 4 == 3)


def finish_chunk(pieces: list[np.ndarray], rng: np.random.Generator, music: bool) -> tuple[np.ndarray, bool]:
    stream = np.concatenate(pieces)
    stream = stream[: stream.size // STEP * STEP]
    stream += audio.room_noise(stream.size, rng, -65)
    if music:
        stream += scale_rms(music_bed(stream.size / RATE, rng, split="train"), float(rng.uniform(-42, -32)))
    return stream, music


def cmd_mine(args: argparse.Namespace) -> None:
    from .extra_negatives import load_extra

    front = Frontend()
    records = load_manifest()
    extra = load_extra()
    pools = Pools(records)

    def source_of(record: dict) -> str:
        if record["id"].startswith("x-"):
            return "extra"
        return "pos" if record["kind"] == "positive" else "neg"

    parts = {
        "train-clips": lambda out: (
            mine_clips(front, [r for r in records if r["split"] == "train" and r["kind"] == "positive"], 3, "train-pos", pools, out, source_of, 0.02),
            mine_clips(front, [r for r in records if r["split"] == "train" and r["kind"] == "negative"], 2, "train-neg", pools, out, source_of, 0.02),
            mine_clips(front, [r for r in extra if r["split"] == "train"], 4, "train-extra", pools, out, source_of, 0.05)),
        "val-clips": lambda out: (
            mine_clips(front, [r for r in records if r["split"] == "val" and r["kind"] == "positive"], 2, "val-pos", pools, out, source_of, 0.02),
            mine_clips(front, [r for r in records if r["split"] == "val" and r["kind"] != "positive"], 1, "val-neg", pools, out, source_of, 0.02),
            mine_clips(front, [r for r in extra if r["split"] == "val"], 2, "val-extra", pools, out, source_of, 0.05)),
    }
    for shard in TRAIN_SHARDS:
        parts[f"train-mls-{shard}"] = lambda out, shard=shard: mine_mls(front, [shard], set(), out, f"train-{shard}", HOURS_PER_SPEAKER)
    train_speakers = shard_speakers(TRAIN_SHARDS) if all((DOWNLOADS / "realspeech" / f"mls_spanish_train-{s}.parquet").exists() for s in TRAIN_SHARDS) else set()
    parts["val-mls"] = lambda out: mine_mls(front, VAL_SHARDS, train_speakers, out, "val", 4.0)
    parts["train-english"] = lambda out: mine_english(front, out)
    parts["train-music-noise"] = lambda out: mine_music_noise(front, out)
    wanted = args.parts.split(",") if args.parts else list(parts)
    for name in wanted:
        path = STAGE2 / f"{name}.npz"
        if path.exists() and not args.refresh:
            print(f"  {name}: cached", flush=True)
            continue
        started = time.time()
        out = Collector()
        parts[name](out)
        data = out.save(path)
        print(f"  {name}: {data['y'].size} windows ({int((data['y'] == 1).sum())} positive, "
              f"{int(((data['y'] == 0) & (data['s1'].astype(np.float32) >= CAND_MIN)).sum())} hard negatives) in {time.time() - started:.0f} s", flush=True)


def mine_mls(front: Frontend, shards: list[str], exclude: set[int], out: Collector, seed: str, hours_per_speaker: float) -> None:
    rng = np.random.default_rng(seed_of("mls", seed))
    for i, (stream, music) in enumerate(speech_chunks(mls_rows(shards, exclude, hours_per_speaker), rng)):
        mine_stream(front, stream, "tv" if music else "speech-es", True, out, 0.003, f"{seed}-{i}")
        print(f"    {seed} chunk {i + 1}: {stream.size / RATE / 3600:.2f} h, {len(out.y)} windows", flush=True)


def mine_english(front: Frontend, out: Collector) -> None:
    rng = np.random.default_rng(seed_of("english", "dev-clean"))
    for i, (stream, _) in enumerate(speech_chunks(((None, x) for _, x in libri_utterances("dev-clean", 20.0)), rng)):
        mine_stream(front, stream, "speech-en", False, out, 0.003, f"en-{i}")


def mine_music_noise(front: Frontend, out: Collector) -> None:
    rng = np.random.default_rng(seed_of("music-noise", "stage2"))
    bed = music_bed(3600, rng, split="train")
    envelope = np.repeat(10 ** (rng.uniform(-16, 4, int(bed.size / RATE / 10) + 1) / 20), 10 * RATE)[: bed.size]
    music = audio.microphone(bed * envelope.astype(np.float32), "laptop") + audio.room_noise(bed.size, rng, -65)
    mine_stream(front, music[: music.size // STEP * STEP], "music", False, out, 0.005, "music")
    noise = np.concatenate([scale_rms(audio.colored_noise(RATE * 20, rng, float(e)), float(rng.uniform(-50, -15))) for e in rng.choice([0.0, 1.0, 2.0], 90)])
    noise += audio.room_noise(noise.size, rng, -65)
    mine_stream(front, noise[: noise.size // STEP * STEP], "noise", False, out, 0.005, "noise")


# --- The verifier ------------------------------------------------------------------------------------------------------

def make_verifier(widths: tuple[int, ...] = (32, 48, 64, 96)):
    import torch
    from torch import nn

    class Block(nn.Module):
        def __init__(self, cin: int, cout: int, stride: int) -> None:
            super().__init__()
            self.a = nn.Conv1d(cin, cout, 9, stride, 4, bias=False)
            self.na = nn.BatchNorm1d(cout)
            self.b = nn.Conv1d(cout, cout, 9, 1, 4, bias=False)
            self.nb = nn.BatchNorm1d(cout)
            self.skip = nn.Sequential(nn.Conv1d(cin, cout, 1, stride, bias=False), nn.BatchNorm1d(cout))

        def forward(self, x):
            y = torch.relu(self.na(self.a(x)))
            return torch.relu(self.nb(self.b(y)) + self.skip(x))

    class Verifier(nn.Module):
        """[batch, 150, 32] log-mel frames (the front end's values) → logit. The window's mean is removed first, so the
        level of the voice does not matter; frequency bands are the channels, time is convolved (TC-ResNet)."""

        def __init__(self) -> None:
            super().__init__()
            self.norm = nn.BatchNorm1d(BANDS)
            self.stem = nn.Sequential(nn.Conv1d(BANDS, widths[0], 3, 1, 1, bias=False), nn.BatchNorm1d(widths[0]), nn.ReLU())
            self.blocks = nn.Sequential(*[Block(widths[i], widths[i + 1], 2) for i in range(len(widths) - 1)])
            self.head = nn.Linear(widths[-1] * 2, 1)

        def forward(self, x):
            x = x - x.mean(dim=(1, 2), keepdim=True)
            x = self.norm(x.transpose(1, 2))
            x = self.blocks(self.stem(x))
            return self.head(torch.cat([x.mean(-1), x.amax(-1)], 1))

    return Verifier()


def load_parts(prefix: str) -> dict:
    files = sorted(STAGE2.glob(f"{prefix}-*.npz"))
    parts = [np.load(f) for f in files]
    out = {k: np.concatenate([p[k] for p in parts]) for k in ("x", "y", "s1", "src", "es")}
    print(f"  {prefix}: {', '.join(f.stem for f in files)} → {out['y'].size} windows", flush=True)
    return out


def crop(x, offsets):
    """Windows of FRAMES ending `offset` frames before the stored end (0…8)."""
    import torch

    idx = (STORE - FRAMES - offsets)[:, None] + torch.arange(FRAMES, device=x.device)[None, :]
    return torch.gather(x, 1, idx[:, :, None].expand(-1, -1, BANDS))


def cmd_fit(args: argparse.Namespace) -> None:
    import torch
    from torch import nn

    torch.manual_seed(args.seed)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    train, val = load_parts("train"), load_parts("val")
    y = train["y"]
    hard = (y == 0) & (train["s1"].astype(np.float32) >= CAND_MIN)
    pos_idx, hard_idx, easy_idx = np.flatnonzero(y == 1), np.flatnonzero(hard), np.flatnonzero((y == 0) & ~hard)
    spanish_hard = np.flatnonzero(hard & np.isin(train["src"], [SOURCES["speech-es"], SOURCES["tv"], SOURCES["extra"]]))
    print(f"train: {pos_idx.size} positive, {hard_idx.size} hard negative ({spanish_hard.size} Spanish speech/extra), {easy_idx.size} easy", flush=True)
    x_all = torch.from_numpy(train["x"])
    model = make_verifier().to(device)
    params = sum(p.numel() for p in model.parameters())
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-3)
    steps = args.epochs * args.steps
    scheduler = torch.optim.lr_scheduler.OneCycleLR(optimizer, max_lr=args.lr, total_steps=steps, pct_start=0.1)
    loss_fn = nn.BCEWithLogitsLoss()
    rng = np.random.default_rng(args.seed)
    vsel = val["s1"].astype(np.float32) >= 0.5
    xv = torch.from_numpy(val["x"][vsel][:, STORE - FRAMES:].astype(np.float32))
    yv = val["y"][vsel]
    print(f"val (first stage ≥ 0.5): {int((yv == 1).sum())} positive, {int((yv == 0).sum())} negative windows; {params} parameters", flush=True)
    best = (-1.0, None, None)
    for epoch in range(args.epochs):
        model.train()
        started = time.time()
        for _ in range(args.steps):
            n = args.batch
            idx = np.concatenate([rng.choice(pos_idx, n * 3 // 8), rng.choice(hard_idx, n // 4), rng.choice(spanish_hard, n // 8),
                                  rng.choice(easy_idx, n - n * 3 // 8 - n // 4 - n // 8)])
            xb = x_all[idx].to(device).float()
            xb = crop(xb, torch.from_numpy(rng.integers(0, 9, idx.size)).to(device))
            # SpecAugment: one time mask, one band mask, half of the time.
            if rng.random() < 0.5:
                t0, tw = int(rng.integers(0, FRAMES - 12)), int(rng.integers(1, 12))
                xb[:, t0:t0 + tw, :] = xb.mean()
                f0, fw = int(rng.integers(0, BANDS - 4)), int(rng.integers(1, 4))
                xb[:, :, f0:f0 + fw] = xb.mean()
            yb = torch.from_numpy(y[idx].astype(np.float32)).to(device)
            loss = loss_fn(model(xb).squeeze(1), yb)
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
            scheduler.step()
        model.eval()
        with torch.no_grad():
            pv = torch.cat([torch.sigmoid(model(xv[i:i + 4096].to(device)).squeeze(1)).cpu() for i in range(0, xv.shape[0], 4096)]).numpy()
        thr = float(np.quantile(pv[yv == 1], 0.01))
        rejected = float((pv[yv == 0] < thr).mean())
        print(f"  epoch {epoch + 1}/{args.epochs}: loss {loss.item():.4f}; at 99 % of positive windows kept (thr {thr:.3f}) "
              f"{100 * rejected:.1f} % of the first stage's negative candidates are rejected; {time.time() - started:.0f} s", flush=True)
        if rejected > best[0]:
            best = (rejected, {k: v.detach().cpu().clone() for k, v in model.state_dict().items()}, thr)
    model.load_state_dict(best[1])
    model = model.cpu().eval()
    MODELS.mkdir(parents=True, exist_ok=True)
    path = MODELS / f"{args.name}.onnx"

    class Scored(torch.nn.Module):
        def __init__(self, inner) -> None:
            super().__init__()
            self.inner = inner

        def forward(self, x):
            return torch.sigmoid(self.inner(x))

    torch.onnx.export(Scored(model).eval(), torch.zeros(1, FRAMES, BANDS), str(path), input_names=["x"], output_names=["score"],
                      dynamic_axes={"x": {0: "batch"}, "score": {0: "batch"}}, opset_version=17, dynamo=False)
    path.with_suffix(".json").write_text(json.dumps({
        "frames": FRAMES, "bands": BANDS, "params": params, "seed": args.seed, "epochs": args.epochs,
        "val_rejected_at_99": best[0], "val_threshold_at_99": best[2], "trained": time.strftime("%Y-%m-%d %H:%M"),
    }, indent=1))
    print(f"exported {path} ({params} parameters; val: {100 * best[0]:.1f} % of negative candidates rejected at 99 % positives kept)")


# --- The cascade on the evaluation sets ----------------------------------------------------------------------------------

def stage1_trace(name: str, front: Frontend | None) -> np.ndarray:
    cache = STAGE1_SCORES / f"{name}.npy"
    if cache.exists():
        return np.load(cache)
    front = front or Frontend()
    stream = np.fromfile(EVAL / f"{name}.f32", dtype="<f4")
    trace = np.zeros(stream.size // STEP, np.float32)
    for a, b, s, _, _ in front.segments(stream):
        trace[a:b] = s
    cache.parent.mkdir(parents=True, exist_ok=True)
    np.save(cache, trace)
    return trace


def runs(scores: np.ndarray, threshold: float) -> np.ndarray:
    above = scores >= threshold
    out = np.zeros(scores.size, np.int32)
    count = 0
    for i, a in enumerate(above):
        count = count + 1 if a else 0
        out[i] = count
    return out


def verifier_scores(name: str, steps: np.ndarray, session: ort.InferenceSession, fx: features.FeatureExtractor) -> np.ndarray:
    """The verifier's score at each step, from the stream's own samples (mel frames recomputed per window)."""
    stream = np.memmap(EVAL / f"{name}.f32", dtype="<f4", mode="r")
    windows = []
    for j in steps:
        end = end_frame(int(j))
        lo = 160 * (end - FRAMES)
        hi = 160 * (end - 1) + 512
        if lo < 0 or hi > stream.size:
            windows.append(np.zeros((FRAMES, BANDS), np.float32))
            continue
        mel = fx.melspectrogram(np.asarray(stream[lo:hi]))
        windows.append(mel[:FRAMES])
    if not windows:
        return np.zeros(0, np.float32)
    x = np.stack(windows).astype(np.float32)
    return np.concatenate([session.run(None, {"x": x[i:i + 2048]})[0].reshape(-1) for i in range(0, x.shape[0], 2048)])


def cascade_events(scores: np.ndarray, run: np.ndarray, verified: dict[int, float], thr2: float | None) -> list[float]:
    """Activation times as the engine produces them (patience, refractory, the verifier's veto), debounced as the app does."""
    triggers = np.flatnonzero(run >= PATIENCE)
    last = -10 ** 9
    out = []
    for j in triggers:
        if j - last < REFRACTORY_STEPS:
            continue
        if thr2 is not None and verified.get(int(j), 0.0) < thr2:
            continue
        last = int(j)
        out.append(features.step_time(int(j)))
    return debounce(out)


THR1 = [0.8, 0.9, 0.95, 0.98, 0.99, 0.995, 0.999, 0.9995]
THR2 = [None, 0.02, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95]


def cmd_bench(args: argparse.Namespace) -> None:
    fx = features.FeatureExtractor(backend="ort", threads=8)
    options = ort.SessionOptions()
    options.intra_op_num_threads = 8
    session = ort.InferenceSession(str(MODELS / f"{args.name}.onnx"), sess_options=options, providers=["CPUExecutionProvider"])
    names = sorted(p.stem for p in EVAL.glob("*.json"))
    front = None
    table: dict[str, dict] = {}
    for name in names:
        index = load_index(name)
        trace = stage1_trace(name, front)
        candidate = np.flatnonzero(runs(trace, min(THR1)) >= PATIENCE)
        started = time.time()
        v = verifier_scores(name, candidate, session, fx)
        verified = dict(zip(candidate.tolist(), v.tolist(), strict=True))
        entry = {}
        for thr1 in THR1:
            run = runs(trace, thr1)
            for thr2 in THR2:
                outcome = score_set(index, cascade_events(trace, run, verified, thr2)).as_dict()
                outcome.pop("groups", None) if not args.groups else None
                entry[f"{thr1}|{thr2}"] = outcome
        table[name] = entry
        print(f"  {name}: {candidate.size} candidate steps verified in {time.time() - started:.1f} s", flush=True)
    RESULTS.mkdir(parents=True, exist_ok=True)
    out = RESULTS / f"cascade-{args.name}.json"
    out.write_text(json.dumps({"model": args.name, "thr1": THR1, "thr2": [t for t in THR2], "sets": table}, indent=0))
    print(f"→ {out}")


# --- Export --------------------------------------------------------------------------------------------------------------

def parity_fixture(model: Path) -> dict:
    """A clip with the verifier's score at every step, so the Swift engine is checked against this pipeline."""
    from . import synth

    rng = np.random.default_rng(42)
    speech = synth.kokoro_synthesize("Hey Jarvis, what time is it?", "af_heart").samples
    clip = audio.to_peak(audio.trim_silence(speech)[0], -12)
    x = np.concatenate([audio.room_noise(STEP * 30, rng, -60), clip + audio.room_noise(clip.size, rng, -60), audio.room_noise(STEP * 12, rng, -60)])
    x = x[: x.size // STEP * STEP]
    pcm = np.round(np.clip(x, -1, 1) * 32767).astype(np.int16)
    x16 = pcm.astype(np.float32) / 32767
    fx = features.FeatureExtractor(backend="ort", threads=1)
    mel = fx.melspectrogram(x16)
    session = ort.InferenceSession(str(model), providers=["CPUExecutionProvider"])
    steps = [j for j in range(x16.size // STEP) if FRAMES <= end_frame(j) <= mel.shape[0]]
    windows = np.stack([mel[end_frame(j) - FRAMES:end_frame(j)] for j in steps]).astype(np.float32)
    scores = session.run(None, {"x": windows})[0].reshape(-1)
    return {"source": "Kokoro af_heart, 'Hey Jarvis, what time is it?', room noise −60 dBFS, 16-bit",
            "pcm16_base64": base64.b64encode(pcm.tobytes()).decode(), "first_step": steps[0],
            "scores": [round(float(s), 6) for s in scores]}


def cmd_export(args: argparse.Namespace) -> None:
    import shutil

    model = MODELS / f"{args.name}.onnx"
    shutil.copyfile(model, TARGET / "verifier.onnx")
    card_path = TARGET / "jarvis.json"
    card = json.loads(card_path.read_text())
    meta = json.loads(model.with_suffix(".json").read_text())
    card["verifier"] = {"file": "verifier.onnx", "name": args.name, "frames": FRAMES, "threshold": args.threshold,
                        "params": meta.get("params"), "trained": meta.get("trained"),
                        "input": "the first stage's own log-mel frames (openWakeWord v0.5.1 melspectrogram, /10 + 2): 150 × 32, ending with its window"}
    card_path.write_text(json.dumps(card, indent=1, ensure_ascii=False))
    FIXTURES.mkdir(parents=True, exist_ok=True)
    (FIXTURES / "verifier-parity.json").write_text(json.dumps(parity_fixture(model)))
    print(f"exported {args.name} → {TARGET / 'verifier.onnx'} (threshold {args.threshold}) and the parity fixture")


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("mine")
    p.add_argument("--parts", default="")
    p.add_argument("--refresh", action="store_true")
    p.set_defaults(run=cmd_mine)
    p = sub.add_parser("fit")
    p.add_argument("--name", default="verifier-r1")
    p.add_argument("--epochs", type=int, default=14)
    p.add_argument("--steps", type=int, default=600)
    p.add_argument("--batch", type=int, default=512)
    p.add_argument("--lr", type=float, default=3e-3)
    p.add_argument("--seed", type=int, default=1)
    p.set_defaults(run=cmd_fit)
    p = sub.add_parser("bench")
    p.add_argument("--name", default="verifier-r1")
    p.add_argument("--groups", action="store_true")
    p.set_defaults(run=cmd_bench)
    p = sub.add_parser("export")
    p.add_argument("--name", default="verifier-r1")
    p.add_argument("--threshold", type=float, required=True)
    p.set_defaults(run=cmd_export)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
