"""Trains a "Jarvis" / "Hey Jarvis" classifier over openWakeWord's speech embeddings, Spanish pronunciations included.

    uv run python -m lab.train features            # augment the training clips, embed them (cached in data/train/)
    uv run python -m lab.train fit --arch dnn       # train, export runs/models/<name>.onnx (+ .json)

Training data (all from the *train* split: no test or validation voice is ever used):
* positives — every pronunciation family ("Jarvis" in English, with the Spanish jota, "Yarvis", "Jarbis", …), alone, after
  "hey/oye", and followed by a command in the same breath; each clip augmented `--copies` times (level −42…−4 dBFS,
  speed 0.82–1.22×, reverb, whisper, microphone colouring, music / babble / noise beds at 0–30 dB SNR);
* hard negatives — look-alike words and sentences ("Javier", "ya había", "Travis", "Harvey", …) and ordinary talk in both
  languages, augmented the same way and over-weighted;
* real speech — Multilingual LibriSpeech Spanish (dev) and LibriSpeech English (dev-clean), Apple Loops (training half)
  and synthetic noise.

Labels follow the synthesiser's word timing: a window whose end lies in [end of the word − 50 ms, end + 0.5 s] is
positive, a window ending before the word has begun is negative, windows in between are not used.
"""

from __future__ import annotations

import argparse
import json
import math
import random
import time
from pathlib import Path

import numpy as np

from . import audio, features
from .render import CORPUS, apple_loops, load_manifest, music_bed, scale_rms, seed_of
from .synth import ROOT

TRAIN = ROOT / "data" / "train"
# Pronunciation families of the positive clips (0: not a positive). "Core" = 1–4; the y/ll-initial family = 5–9.
FAMILY_CODES = {"Jarvis": 1, "Járvis": 2, "Jarbis": 3, "Yarvis": 5, "Yárvis": 6, "Yarbis": 7, "Llarvis": 8, "Dyarvis": 9}
MODELS = ROOT / "runs" / "models"
LEAD, TAIL = 2.3, 1.2
POS_FROM, POS_TO = -0.05, 0.5     # positive window ends, relative to the end of the wake word
IGNORE_UNTIL = 1.3                # after the word: unlabelled until the window no longer holds the whole word


# --- Augmentation --------------------------------------------------------------------------------------------------

class Pools:
    def __init__(self, records: list[dict]) -> None:
        rng = random.Random(11)
        talk = [r for r in records if r["kind"] == "negative" and r["category"] == "conversation" and r["split"] == "train"]
        self.babble = [audio.to_peak(audio.load(CORPUS / r["path"]), -20) for r in rng.sample(talk, min(300, len(talk)))]
        self.music = music_bed(1800, np.random.default_rng(5), split="train")
        print(f"  pools: {len(self.babble)} babble clips, {self.music.size / audio.RATE / 60:.0f} min of music (training loops)")

    def babble_piece(self, n: int, rng: np.random.Generator) -> np.ndarray:
        out = np.zeros(n, np.float32)
        for _ in range(int(rng.integers(2, 5))):
            layer = np.concatenate([self.babble[int(rng.integers(len(self.babble)))] for _ in range(int(n / audio.RATE / 1.5) + 3)])
            out += layer[:n]
        return out

    def music_piece(self, n: int, rng: np.random.Generator) -> np.ndarray:
        start = int(rng.integers(0, self.music.size - n - 1))
        return self.music[start:start + n]


def augment(clip: np.ndarray, rng: np.random.Generator, pools: Pools) -> tuple[np.ndarray, float]:
    """A clip as some microphone in some room might hear it; returns (audio, time scale factor)."""
    x = clip
    factor = 1.0
    if rng.random() < 0.5:
        factor = float(rng.uniform(0.82, 1.22))
        x = audio.speed(x, factor)
    if rng.random() < 0.06:
        x = audio.whisperize(x, rng)
    if rng.random() < 0.35:
        x = audio.reverberate(x, float(rng.uniform(0.2, 0.9)), rng, direct_ratio_db=float(rng.uniform(-8, 4)))
    x = audio.microphone(x, str(rng.choice(["laptop", "laptop", "headset", "phone", "none"], p=[0.35, 0.15, 0.2, 0.1, 0.2])))
    return audio.to_peak(x, float(rng.uniform(-42, -4))), 1.0 / factor


def place(speech: np.ndarray, rng: np.random.Generator, pools: Pools) -> tuple[np.ndarray, int]:
    """Puts a clip in a room: lead-in, tail, room noise and maybe a background. Returns (audio, speech start sample)."""
    lead, tail = int(LEAD * audio.RATE), int(TAIL * audio.RATE)
    n = lead + speech.size + tail
    out = np.zeros(n, np.float32)
    out[lead:lead + speech.size] = speech
    out += audio.room_noise(n, rng, float(rng.uniform(-75, -55)))
    voiced = speech[np.abs(speech) > 0.05 * (np.max(np.abs(speech)) + 1e-9)]
    speech_db = 20 * math.log10(float(np.sqrt(np.mean(voiced ** 2))) + 1e-9) if voiced.size else -40.0
    r = rng.random()
    if r < 0.22:
        out += scale_rms(pools.music_piece(n, rng), speech_db - float(rng.uniform(0, 20)))
    elif r < 0.42:
        out += scale_rms(pools.babble_piece(n, rng), speech_db - float(rng.uniform(3, 20)))
    elif r < 0.6:
        out += scale_rms(audio.colored_noise(n, rng, float(rng.choice([0.0, 1.0, 2.0]))), speech_db - float(rng.uniform(5, 30)))
    return out, lead


# --- Feature building ------------------------------------------------------------------------------------------------

def stream_windows(stream: np.ndarray, fx: features.FeatureExtractor) -> np.ndarray:
    """Embeddings of a long stream, in 60 s segments with enough left context."""
    steps = stream.size // features.STEP
    out = np.full((steps, features.EMBED_DIM), np.nan, np.float32)
    segment, context = 750, 12
    for a in range(0, steps, segment):
        b = min(steps, a + segment)
        start = max(0, a - context)
        emb = fx.embeddings(stream[start * features.STEP: b * features.STEP])
        out[a:b] = emb[a - start: b - start]
    return out


def label_clip(ends_t: np.ndarray, wake_start: float | None, wake_end: float | None, positive: bool) -> np.ndarray:
    """-1 = unused, 0 = negative, 1 = positive, for windows ending at `ends_t` (seconds, clip-relative)."""
    labels = np.zeros(ends_t.size, np.int8)
    if not positive:
        return labels
    labels[:] = -1
    labels[ends_t < wake_start + 0.15] = 0
    labels[(ends_t >= wake_end + POS_FROM) & (ends_t <= wake_end + POS_TO)] = 1
    labels[ends_t > wake_end + IGNORE_UNTIL + 0.2] = 0
    return labels


def build_clip_set(records: list[dict], copies: int, seed: str, fx: features.FeatureExtractor, pools: Pools) -> dict:
    """Augments every record `copies` times, concatenates, embeds once, and cuts out labelled windows."""
    rng_master = np.random.default_rng(seed_of("build", seed))
    pieces, spans = [], []
    position = 0
    for record in records:
        clip = audio.load(CORPUS / record["path"])
        for copy in range(copies):
            rng = np.random.default_rng(seed_of(seed, record["id"], str(copy)))
            speech, factor = augment(clip, rng, pools)
            placed, lead = place(speech, rng, pools)
            # Align every clip to the 80 ms grid so window times are exact.
            pad = (-placed.size) % features.STEP
            placed = np.concatenate([placed, np.zeros(pad, np.float32) + audio.room_noise(pad, rng, -70)]) if pad else placed
            ws = None if record.get("wake_start") is None else lead / audio.RATE + record["wake_start"] * factor
            we = None if record.get("wake_end") is None else lead / audio.RATE + record["wake_end"] * factor
            spans.append((position, placed.size, ws, we, record))
            pieces.append(placed)
            position += placed.size
    _ = rng_master
    stream = np.concatenate(pieces) if pieces else np.zeros(0, np.float32)
    emb = stream_windows(stream, fx)
    xs, ys, weights, cats, families = [], [], [], [], []
    for start, size, ws, we, record in spans:
        first, last = start // features.STEP, (start + size) // features.STEP
        clip_emb = emb[first:last]
        w, ends = features.windows(clip_emb, 16)
        if w.shape[0] == 0:
            continue
        ends_t = np.array([features.step_time(int(e)) for e in ends])
        labels = label_clip(ends_t, ws, we, record["kind"] == "positive")
        keep = labels >= 0
        if record["kind"] != "positive":
            keep &= np.arange(labels.size) % 2 == 0     # neighbouring negative windows are nearly identical
        xs.append(w[keep].astype(np.float16))
        ys.append(labels[keep])
        hard = record.get("category", "").startswith("lookalike")
        weights.append(np.full(int(keep.sum()), 3.0 if hard else 1.0, np.float32))
        cats.append(np.full(int(keep.sum()), record["lang"] == "es", bool))
        families.append(np.full(int(keep.sum()), FAMILY_CODES.get(record.get("family") or "", 0), np.int8))
    return {"x": np.concatenate(xs), "y": np.concatenate(ys), "w": np.concatenate(weights), "es": np.concatenate(cats), "family": np.concatenate(families)}


def build_speech_set(fx: features.FeatureExtractor, hours: float, seed: str) -> dict:
    from .render import libri_utterances, mls_utterances

    rng = np.random.default_rng(seed_of("speech-train", seed))
    xs = []
    for utterances in (mls_utterances("dev", hours), libri_utterances("dev-clean", hours * 0.6)):
        pieces = []
        for _, x in utterances:
            y = audio.to_peak(audio.microphone(x, "laptop"), float(rng.uniform(-36, -6)))
            pieces += [y, np.zeros(int(rng.uniform(0.2, 1.2) * audio.RATE), np.float32)]
        stream = np.concatenate(pieces)
        stream += audio.room_noise(stream.size, rng, -65)
        if rng.random() < 1.0:
            stream += 0.0
        emb = stream_windows(stream, fx)
        w, _ = features.windows(emb, 16)
        xs.append(w[::2].astype(np.float16))
    # Music (training loops) and noise, no speech.
    bed = music_bed(1800, np.random.default_rng(seed_of("music-train", seed)), split="train")
    envelope = np.repeat(10 ** (rng.uniform(-16, 4, int(bed.size / audio.RATE / 10) + 1) / 20), 10 * audio.RATE)[: bed.size]
    emb = stream_windows(audio.microphone(bed * envelope.astype(np.float32), "laptop") + audio.room_noise(bed.size, rng, -65), fx)
    w, _ = features.windows(emb, 16)
    xs.append(w[::2].astype(np.float16))
    noise = np.concatenate([scale_rms(audio.colored_noise(audio.RATE * 20, rng, float(e)), float(rng.uniform(-50, -15))) for e in rng.choice([0.0, 1.0, 2.0], 45)])
    emb = stream_windows(noise + audio.room_noise(noise.size, rng, -65), fx)
    w, _ = features.windows(emb, 16)
    xs.append(w[::2].astype(np.float16))
    x = np.concatenate(xs)
    return {"x": x, "y": np.zeros(x.shape[0], np.int8), "w": np.ones(x.shape[0], np.float32), "es": np.zeros(x.shape[0], bool)}


def build_extra_speech(fx: features.FeatureExtractor, seed: str) -> dict:
    """More real speech, Spanish above all (what people near the Mac say): the MLS 9-hour subset (other speakers than
    dev/test), the rest of MLS dev and LibriSpeech dev-clean, part of it under music like a TV."""
    import io

    import pyarrow.parquet as pq
    import soundfile as sf

    from .render import libri_utterances, mls_utterances

    rng = np.random.default_rng(seed_of("speech-extra", seed))

    def stream_of(utterances, music: bool) -> np.ndarray:
        pieces = []
        for _, x in utterances:
            pieces += [audio.to_peak(audio.microphone(x, "laptop"), float(rng.uniform(-38, -6))), np.zeros(int(rng.uniform(0.1, 1.0) * audio.RATE), np.float32)]
        stream = np.concatenate(pieces)
        stream += audio.room_noise(stream.size, rng, -65)
        if music:
            stream += scale_rms(music_bed(stream.size / audio.RATE, rng, split="train"), float(rng.uniform(-42, -34)))
        return stream

    table = pq.read_table(ROOT / "data" / "downloads" / "realspeech" / "mls_spanish_9h.parquet", columns=["audio", "id"])
    nine = []
    for row in table.to_pylist():
        data, rate = sf.read(io.BytesIO(row["audio"]["bytes"]), dtype="float32")
        nine.append((row["id"], audio.resample(data if data.ndim == 1 else data.mean(axis=1), rate)))
    dev_es = mls_utterances("dev", 20.0)
    dev_en = libri_utterances("dev-clean", 20.0)
    # The halves not used by `build_speech_set` (it took the first 6 h of MLS dev and 3.6 h of LibriSpeech dev).
    def after(utterances, hours):
        total, out = 0.0, []
        for item in utterances:
            if total >= hours * 3600:
                out.append(item)
            total += item[1].size / audio.RATE
        return out
    xs = []
    for utterances, music, stride in ((nine, False, 1), (after(dev_es, 6.0), True, 1), (after(dev_en, 3.6), False, 2)):
        emb = stream_windows(stream_of(utterances, music), fx)
        w, _ = features.windows(emb, 16)
        xs.append(w[::stride].astype(np.float16))
    x = np.concatenate(xs)
    return {"x": x, "y": np.zeros(x.shape[0], np.int8), "w": np.ones(x.shape[0], np.float32), "es": np.ones(x.shape[0], bool)}


def cmd_features(args: argparse.Namespace) -> None:
    TRAIN.mkdir(parents=True, exist_ok=True)
    records = load_manifest()
    fx = features.FeatureExtractor(backend="mps")
    pools = Pools(records)
    for split, copies in (("train", args.copies), ("val", 2)):
        for kind in ("positive", "negative"):
            path = TRAIN / f"{split}-{kind}.npz"
            if path.exists() and not args.refresh:
                continue
            chosen = [r for r in records if r["split"] == split and r["kind"] == kind]
            started = time.time()
            data = build_clip_set(chosen, copies if kind == "positive" else max(2, copies // 2), f"{split}-{kind}", fx, pools)
            np.savez(path, **data)
            print(f"  {path.name}: {data['x'].shape[0]} windows ({int((data['y'] == 1).sum())} positive) from {len(chosen)} clips in {time.time() - started:.0f}s", flush=True)
    path = TRAIN / "train-speech.npz"
    if not path.exists() or args.refresh:
        started = time.time()
        data = build_speech_set(fx, args.speech_hours, "v1")
        np.savez(path, **data)
        print(f"  {path.name}: {data['x'].shape[0]} windows in {time.time() - started:.0f}s", flush=True)
    path = TRAIN / "train-speech-extra.npz"
    if not path.exists() or args.refresh:
        started = time.time()
        data = build_extra_speech(fx, "v1")
        np.savez(path, **data)
        print(f"  {path.name}: {data['x'].shape[0]} windows in {time.time() - started:.0f}s", flush=True)


# --- Models ----------------------------------------------------------------------------------------------------------

def make_model(arch: str, window: int = 16):
    import torch
    from torch import nn

    class DNN(nn.Module):
        """openWakeWord's classifier shape: flatten → 2 × (dense, layer norm, ReLU) → score."""

        def __init__(self, hidden: int = 128) -> None:
            super().__init__()
            self.net = nn.Sequential(
                nn.Flatten(), nn.Linear(window * 96, hidden), nn.LayerNorm(hidden), nn.ReLU(),
                nn.Linear(hidden, hidden), nn.LayerNorm(hidden), nn.ReLU(), nn.Linear(hidden, 1),
            )

        def forward(self, x):
            return self.net(x)

    class TCN(nn.Module):
        """Temporal convolutions over the embedding sequence, max-pooled over time: the word may sit anywhere in the window."""

        def __init__(self, channels: int = 96) -> None:
            super().__init__()
            self.conv = nn.Sequential(
                nn.Conv1d(96, channels, 3, padding=1), nn.BatchNorm1d(channels), nn.ReLU(),
                nn.Conv1d(channels, channels, 3, padding=2, dilation=2), nn.BatchNorm1d(channels), nn.ReLU(),
                nn.Conv1d(channels, channels, 3, padding=4, dilation=4), nn.BatchNorm1d(channels), nn.ReLU(),
            )
            self.head = nn.Sequential(nn.Linear(channels * 2, 64), nn.ReLU(), nn.Linear(64, 1))

        def forward(self, x):
            h = self.conv(x.transpose(1, 2))
            # The recent end of the window matters most (a word that has just ended), plus the best evidence anywhere.
            pooled = torch.cat([h[:, :, -4:].mean(dim=2), h.amax(dim=2)], dim=1)
            return self.head(pooled)

    if arch == "dnn":
        return DNN()
    if arch == "dnn256":
        return DNN(256)
    if arch == "tcn":
        return TCN()
    raise ValueError(arch)


class Scored:
    """Wraps a model so the exported graph outputs a probability."""

    def __new__(cls, model):
        import torch
        from torch import nn

        class _S(nn.Module):
            def __init__(self, inner):
                super().__init__()
                self.inner = inner

            def forward(self, x):
                return torch.sigmoid(self.inner(x))

        return _S(model)


def load_sets(names: list[str]) -> dict:
    parts = [np.load(TRAIN / f"{n}.npz") for n in names]
    out = {k: np.concatenate([p[k] for p in parts]) for k in ("x", "y", "w", "es")}
    out["family"] = np.concatenate([p["family"] if "family" in p.files else np.zeros(p["y"].shape[0], np.int8) for p in parts])
    return out


def cmd_fit(args: argparse.Namespace) -> None:
    import torch
    from torch import nn

    torch.manual_seed(args.seed)
    np.random.seed(args.seed)
    device = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    names = ["train-positive", "train-negative", "train-speech"] + (["train-speech-extra"] if (TRAIN / "train-speech-extra.npz").exists() else [])
    train = load_sets(names)
    if args.core:
        # The y/ll-initial family ("Yarvis", "Llarvis"…) is left to the person's calibration: its windows are not used.
        drop = (train["y"] == 1) & (train["family"] >= 5)
        train["y"] = np.where(drop, -1, train["y"]).astype(np.int8)
        print(f"  core model: {int(drop.sum())} y/ll-family positive windows left out")
    val = load_sets(["val-positive", "val-negative"])
    print(f"train: {train['x'].shape[0]} windows, {int((train['y'] == 1).sum())} positive; val {val['x'].shape[0]}")
    x_all = torch.from_numpy(train["x"])           # float16, moved per batch
    y_all = torch.from_numpy(train["y"].astype(np.float32))
    w_all = torch.from_numpy(train["w"])
    pos_idx = np.flatnonzero(train["y"] == 1)
    neg_idx = np.flatnonzero(train["y"] == 0)
    hard = train["w"] > 1
    if args.hard:
        mined = np.load(args.hard)
        hard[mined] = True
        print(f"  {mined.size} mined hard negatives")
    neg_hard = np.flatnonzero((train["y"] == 0) & hard)
    model = make_model(args.arch).to(device)
    optimizer = torch.optim.AdamW(model.parameters(), lr=args.lr, weight_decay=1e-4)
    steps_per_epoch = max(1, len(neg_idx) // (args.batch * 3 // 4))
    total = steps_per_epoch * args.epochs
    scheduler = torch.optim.lr_scheduler.OneCycleLR(optimizer, max_lr=args.lr, total_steps=total, pct_start=0.1)
    loss_fn = nn.BCEWithLogitsLoss(reduction="none")
    rng = np.random.default_rng(args.seed)
    xv = torch.from_numpy(val["x"].astype(np.float32)).to(device)
    yv = val["y"]
    best = (-1.0, None)
    step = 0
    for epoch in range(args.epochs):
        model.train()
        started = time.time()
        perm_neg = rng.permutation(neg_idx)
        for b in range(steps_per_epoch):
            n_pos = args.batch // 4
            n_hard = args.batch // 4 if args.hard else args.batch // 8
            n_neg = args.batch - n_pos - n_hard
            idx = np.concatenate([
                rng.choice(pos_idx, n_pos), rng.choice(neg_hard, n_hard) if neg_hard.size else rng.choice(neg_idx, n_hard),
                perm_neg[(b * n_neg) % len(perm_neg):(b * n_neg) % len(perm_neg) + n_neg],
            ])
            xb = x_all[idx].float().to(device)
            # Small embedding-level noise and random level offsets: the classifier must not depend on exact values.
            xb = xb + 0.03 * torch.randn_like(xb)
            yb = y_all[idx].to(device)
            wb = w_all[idx].to(device)
            # Negatives are weighted up as training goes on (openWakeWord's schedule): early epochs learn the word,
            # late ones learn what is not the word.
            neg_weight = 1.0 + args.neg_weight * min(1.0, step / (0.6 * total))
            wb = torch.where(yb > 0.5, torch.ones_like(wb), wb * neg_weight)
            logits = model(xb).squeeze(1)
            # A little label smoothing on positives keeps the scores from saturating at 1.0, so thresholds stay meaningful.
            target = yb * (1 - args.smoothing)
            loss = (loss_fn(logits, target) * wb).mean()
            optimizer.zero_grad()
            loss.backward()
            optimizer.step()
            scheduler.step()
            step += 1
        model.eval()
        with torch.no_grad():
            pv = torch.cat([torch.sigmoid(model(xv[i:i + 8192]).squeeze(1)) for i in range(0, xv.shape[0], 8192)]).cpu().numpy()
        # Validation: recall of positive windows at the threshold that accepts 0.1 % of negative windows.
        neg_scores = np.sort(pv[yv == 0])
        thr = float(neg_scores[int(len(neg_scores) * 0.999)]) if neg_scores.size else 0.5
        recall = float((pv[yv == 1] >= thr).mean())
        print(f"  epoch {epoch + 1}/{args.epochs}: loss {loss.item():.4f}, val recall {recall:.3f} @ 0.1% negatives (thr {thr:.3f}), {time.time() - started:.0f}s", flush=True)
        if recall > best[0]:
            best = (recall, {k: v.detach().cpu().clone() for k, v in model.state_dict().items()})
    model.load_state_dict(best[1])
    export(model.cpu().eval(), args)


def cmd_mine(args: argparse.Namespace) -> None:
    """Scores every training negative window with a trained model; saves the indices it wrongly scores ≥ `--min`
    (into the concatenated training set, in the order `fit` loads it), for the next round to over-sample."""
    import onnxruntime as ort

    names = ["train-positive", "train-negative", "train-speech"] + (["train-speech-extra"] if (TRAIN / "train-speech-extra.npz").exists() else [])
    train = load_sets(names)
    session = ort.InferenceSession(str(MODELS / f"{args.model}.onnx"), providers=["CPUExecutionProvider"])
    neg = np.flatnonzero(train["y"] == 0)
    scores = np.zeros(neg.size, np.float32)
    for i in range(0, neg.size, 8192):
        scores[i:i + 8192] = session.run(None, {"x": train["x"][neg[i:i + 8192]].astype(np.float32)})[0].reshape(-1)
    mined = neg[scores >= args.min]
    if args.merge and Path(args.merge).exists():
        mined = np.union1d(mined, np.load(args.merge))
    out = TRAIN / f"hard-{args.model}.npy"
    np.save(out, mined)
    print(f"{mined.size} hard negatives (score ≥ {args.min}) of {neg.size} → {out}")


def export(model, args: argparse.Namespace) -> None:
    import torch

    MODELS.mkdir(parents=True, exist_ok=True)
    path = MODELS / f"{args.name}.onnx"
    scored = Scored(model).eval()
    example = torch.zeros(1, 16, 96)
    torch.onnx.export(scored, example, str(path), input_names=["x"], output_names=["score"],
                      dynamic_axes={"x": {0: "batch"}, "score": {0: "batch"}}, opset_version=17, dynamo=False)
    params = sum(p.numel() for p in model.parameters())
    path.with_suffix(".json").write_text(json.dumps({
        "window": 16, "arch": args.arch, "epochs": args.epochs, "params": params, "seed": args.seed,
        "neg_weight": args.neg_weight, "smoothing": args.smoothing, "hard": args.hard, "trained": time.strftime("%Y-%m-%d %H:%M"),
    }, indent=1))
    print(f"exported {path} ({params} parameters)")


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    f = sub.add_parser("features")
    f.add_argument("--copies", type=int, default=6)
    f.add_argument("--speech-hours", type=float, default=6.0)
    f.add_argument("--refresh", action="store_true")
    t = sub.add_parser("fit")
    t.add_argument("--arch", default="dnn")
    t.add_argument("--name", default=None)
    t.add_argument("--epochs", type=int, default=10)
    t.add_argument("--batch", type=int, default=2048)
    t.add_argument("--lr", type=float, default=2e-3)
    t.add_argument("--neg-weight", type=float, default=4.0)
    t.add_argument("--seed", type=int, default=1)
    t.add_argument("--hard", default=None)
    t.add_argument("--smoothing", type=float, default=0.0)
    t.add_argument("--core", action="store_true")
    m = sub.add_parser("mine")
    m.add_argument("--model", required=True)
    m.add_argument("--min", type=float, default=0.3)
    m.add_argument("--merge", default=None)
    args = parser.parse_args()
    if args.command == "features":
        cmd_features(args)
    elif args.command == "mine":
        cmd_mine(args)
    else:
        args.name = args.name or f"jarvis-{args.arch}"
        cmd_fit(args)


if __name__ == "__main__":
    main()
