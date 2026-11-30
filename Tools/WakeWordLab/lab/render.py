"""Renders the evaluation sets every engine is measured on, as continuous audio streams.

Each set is one long 16 kHz stream — clips one after another with room noise between them, as a microphone would hear a
room — plus an index of where every clip sits and where its wake word ends. Engines run over the stream as they would
in the app (state carries on, the activity gate opens and closes), and detections are attributed to clips afterwards.

    uv run python -m lab.render [--sets all|pos,neg,self,streams] [--splits test,ood]

Conditions (what is done to every clip of a set; the levels are those of a MacBook microphone):
    clean    speech peak −22 dBFS (arm's length) in a −65 dBFS room
    quiet    −36 dBFS (soft voice / across the room)          loud     −6 dBFS (close, raised voice)
    far      reverberant room (RT60 0.6 s), −30 dBFS         whisper  pitchless (LPC-noise) speech, −34 dBFS
    fast     1.25× speed                                     slow     0.8× speed
    music    Apple Loops playing under the speech (SNR ≈ 5 dB)
    babble   other people talking under it (SNR ≈ 8 dB)      noise    pink noise (SNR ≈ 10 dB)
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import random
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from . import audio
from .synth import ROOT

CORPUS = ROOT / "data" / "corpus"
EVAL = ROOT / "data" / "eval"
DOWNLOADS = ROOT / "data" / "downloads"
APPLE_LOOPS = Path("/Library/Audio/Apple Loops")
MUSIC = ROOT / "data" / "music"   # the loops converted to 16 kHz WAV by `afconvert` (libsndfile cannot read AAC-in-CAF)
SYSTEM_SOUNDS = Path("/System/Library/Sounds")
GAP = 2.5                 # seconds of room between clips
ROOM_DB = -65.0           # RMS of the room bed

CONDITIONS = {
    "clean": dict(peak=-22.0),
    "quiet": dict(peak=-36.0),
    "loud": dict(peak=-6.0),
    "far": dict(peak=-30.0, rt60=0.6),
    "whisper": dict(peak=-34.0, whisper=True),
    "fast": dict(peak=-22.0, speed=1.25),
    "slow": dict(peak=-22.0, speed=0.8),
    "music": dict(peak=-22.0, bed="music", bed_db=-40.0),
    "babble": dict(peak=-22.0, bed="babble", bed_db=-43.0),
    "noise": dict(peak=-22.0, bed="pink", bed_db=-45.0),
}
POSITIVE_CONDITIONS = {
    "test": list(CONDITIONS),
    "ood": ["clean", "quiet", "far", "music", "noise", "fast"],
    "val": ["clean", "quiet", "music", "far"],
}


def seed_of(*parts: str) -> int:
    return int(hashlib.sha1("|".join(parts).encode()).hexdigest()[:12], 16)


def load_manifest() -> list[dict]:
    return [json.loads(line) for line in (CORPUS / "raw.jsonl").open() if line.strip()]


# --- Backgrounds -----------------------------------------------------------------------------------------------------

def apple_loops(split: str) -> list[Path]:
    """The converted loops of one half: 70 % for training, 30 % for testing (by file name)."""
    files = sorted(MUSIC.glob("*.wav"))
    if not files:
        raise SystemExit("data/music is empty: convert the Apple Loops first (see README)")
    return [p for p in files if (seed_of("loops", p.name) % 100 < 70) == (split == "train")]


def music_bed(seconds: float, rng: np.random.Generator, split: str = "test") -> np.ndarray:
    loops = apple_loops(split)
    out: list[np.ndarray] = []
    total = 0
    order = rng.permutation(len(loops))
    i = 0
    while total < seconds * audio.RATE and loops and i < 20 * len(loops) + 100:
        path = loops[int(order[i % len(order)])]
        i += 1
        try:
            x = audio.load(path)
        except Exception:  # noqa: BLE001 - an unreadable loop is skipped
            continue
        if x.size < audio.RATE or audio.peak_db(x) < -50:
            continue
        x = x[: int(rng.uniform(4, 12) * audio.RATE)]
        reps = max(1, int(rng.integers(1, 3)))
        x = np.tile(audio.to_peak(x, float(rng.uniform(-12, -4))), reps)
        out.append(x)
        total += x.size
    bed = np.concatenate(out)[: int(seconds * audio.RATE)] if out else np.zeros(int(seconds * audio.RATE), np.float32)
    return bed.astype(np.float32)


def babble_bed(seconds: float, rng: np.random.Generator, pool: list[np.ndarray]) -> np.ndarray:
    n = int(seconds * audio.RATE)
    bed = np.zeros(n, np.float32)
    for _ in range(4):
        layer = np.concatenate([pool[int(rng.integers(len(pool)))] for _ in range(int(seconds / 2) + 4)])
        start = int(rng.integers(0, max(1, layer.size - n)))
        piece = layer[start:start + n]
        bed[: piece.size] += piece
    return bed


def scale_rms(x: np.ndarray, db: float) -> np.ndarray:
    rms = np.sqrt(np.mean(x.astype(np.float64) ** 2)) + 1e-12
    return (x * (10 ** (db / 20) / rms)).astype(np.float32)


# --- Stream assembly ---------------------------------------------------------------------------------------------------

@dataclass
class Placed:
    meta: dict
    samples: np.ndarray
    wake_start: float | None
    wake_end: float | None


def transform(clip: np.ndarray, record: dict, condition: str, rng: np.random.Generator) -> tuple[np.ndarray, float]:
    """The clip as the condition makes it, and the factor its timeline was scaled by."""
    c = CONDITIONS[condition]
    x = clip
    factor = c.get("speed", 1.0)
    if factor != 1.0:
        x = audio.speed(x, factor)
    if c.get("whisper"):
        x = audio.whisperize(x, rng)
    if "rt60" in c:
        x = audio.reverberate(x, c["rt60"], rng, direct_ratio_db=-4.0)
    x = audio.microphone(x, "laptop")
    return audio.to_peak(x, c["peak"] + float(rng.uniform(-3, 3))), 1.0 / factor


def assemble(name: str, placed: list[Placed], condition: str | None, extra_meta: dict, babble_pool: list[np.ndarray] | None = None) -> None:
    rng = np.random.default_rng(seed_of("stream", name))
    gap = int(GAP * audio.RATE)
    total = gap + sum(p.samples.size + gap for p in placed)
    stream = np.zeros(total, np.float32)
    index = []
    position = gap
    for p in placed:
        stream[position:position + p.samples.size] += p.samples
        entry = dict(p.meta)
        entry.update(offset=round(position / audio.RATE, 4), duration=round(p.samples.size / audio.RATE, 4),
                     wake_start=None if p.wake_start is None else round(position / audio.RATE + p.wake_start, 4),
                     wake_end=None if p.wake_end is None else round(position / audio.RATE + p.wake_end, 4))
        index.append(entry)
        position += p.samples.size + gap
    seconds = total / audio.RATE
    stream += audio.room_noise(total, rng, ROOM_DB)
    c = CONDITIONS.get(condition or "", {})
    if c.get("bed") == "music":
        stream += scale_rms(music_bed(seconds, rng), c["bed_db"])
    elif c.get("bed") == "babble" and babble_pool:
        stream += scale_rms(babble_bed(seconds, rng, babble_pool), c["bed_db"])
    elif c.get("bed") == "pink":
        stream += scale_rms(audio.colored_noise(total, rng, 1.0), c["bed_db"])
    write(name, stream, index, dict(extra_meta, condition=condition, seconds=round(seconds, 2)))


def done(name: str) -> bool:
    return (EVAL / f"{name}.json").exists() and (EVAL / f"{name}.f32").exists()


def write(name: str, stream: np.ndarray, index: list[dict], meta: dict) -> None:
    EVAL.mkdir(parents=True, exist_ok=True)
    stream = np.clip(stream, -1, 1).astype("<f4")
    stream.tofile(EVAL / f"{name}.f32")
    (EVAL / f"{name}.json").write_text(json.dumps({"name": name, **meta, "clips": index}, ensure_ascii=False))
    print(f"  {name}: {len(index)} clips, {stream.size / audio.RATE / 3600:.2f} h")


def clip_audio(record: dict) -> np.ndarray:
    return audio.load(CORPUS / record["path"])


def render_positives(records: list[dict], split: str, babble_pool: list[np.ndarray]) -> None:
    chosen = [r for r in records if r["kind"] == "positive" and r["split"] == split]
    cache = {r["id"]: clip_audio(r) for r in chosen}
    for condition in POSITIVE_CONDITIONS[split]:
        if done(f"pos-{split}-{condition}"):
            continue
        placed = []
        for r in chosen:
            rng = np.random.default_rng(seed_of(r["id"], condition))
            x, factor = transform(cache[r["id"]], r, condition, rng)
            meta = {k: r[k] for k in ("id", "source", "voice", "lang", "split", "kind", "family", "form", "category", "text")}
            placed.append(Placed(meta, x, None if r["wake_start"] is None else r["wake_start"] * factor,
                                 None if r["wake_end"] is None else r["wake_end"] * factor))
        assemble(f"pos-{split}-{condition}", placed, condition, {"kind": "positive", "split": split}, babble_pool)


def render_negatives(records: list[dict], splits: list[str], babble_pool: list[np.ndarray]) -> None:
    for kind, conditions in (("negative", ["clean", "quiet", "loud"]), ("self", ["clean", "loud"])):
        chosen = [r for r in records if r["kind"] == kind and r["split"] in splits]
        cache = {r["id"]: clip_audio(r) for r in chosen}
        for condition in conditions:
            if done(f"{'neg' if kind == 'negative' else 'self'}-{'+'.join(splits)}-{condition}"):
                continue
            placed = []
            for r in chosen:
                rng = np.random.default_rng(seed_of(r["id"], condition))
                x, _ = transform(cache[r["id"]], r, condition, rng)
                meta = {k: r[k] for k in ("id", "source", "voice", "lang", "split", "kind", "category", "text")}
                placed.append(Placed(meta, x, None, None))
            tag = "neg" if kind == "negative" else "self"
            assemble(f"{tag}-{'+'.join(splits)}-{condition}", placed, condition, {"kind": kind}, babble_pool)


# --- Real speech, music and noise streams ----------------------------------------------------------------------------

def mls_utterances(split: str, limit_hours: float) -> list[tuple[str, np.ndarray]]:
    import pyarrow.parquet as pq
    import soundfile as sf

    table = pq.read_table(DOWNLOADS / "realspeech" / f"mls_spanish_{split}.parquet", columns=["audio", "id"])
    out, total = [], 0.0
    for row in table.to_pylist():
        data, rate = sf.read(io.BytesIO(row["audio"]["bytes"]), dtype="float32")
        x = audio.resample(data if data.ndim == 1 else data.mean(axis=1), rate)
        out.append((row["id"], x))
        total += x.size / audio.RATE
        if total >= limit_hours * 3600:
            break
    return out


def libri_utterances(split: str, limit_hours: float) -> list[tuple[str, np.ndarray]]:
    root = DOWNLOADS / "realspeech" / "LibriSpeech" / split
    out, total = [], 0.0
    for path in sorted(root.rglob("*.flac")):
        x = audio.load(path)
        out.append((path.stem, x))
        total += x.size / audio.RATE
        if total >= limit_hours * 3600:
            break
    return out


def speech_stream(name: str, utterances: list[tuple[str, np.ndarray]], lang: str, music: bool = False) -> None:
    rng = np.random.default_rng(seed_of("speech", name))
    pieces, index, position = [], [], 0
    for uid, x in utterances:
        level = float(rng.uniform(-32, -10))            # people near and far, TV quiet and loud
        y = audio.to_peak(audio.microphone(x, "laptop"), level)
        gap = np.zeros(int(rng.uniform(0.2, 1.5) * audio.RATE), np.float32)
        pieces += [y, gap]
        index.append({"id": uid, "offset": round(position / audio.RATE, 3), "duration": round(y.size / audio.RATE, 3), "lang": lang})
        position += y.size + gap.size
    stream = np.concatenate(pieces)
    stream += audio.room_noise(stream.size, rng, ROOM_DB)
    if music:
        stream += scale_rms(music_bed(stream.size / audio.RATE, rng), -38.0)
    write(name, stream, index, {"kind": "stream", "lang": lang, "music": music, "seconds": round(stream.size / audio.RATE, 1)})


def music_stream(name: str, hours: float) -> None:
    rng = np.random.default_rng(seed_of("music", name))
    bed = music_bed(hours * 3600, rng)
    # Quiet and loud passages, as someone listening to music would play them.
    envelope = np.repeat(10 ** (rng.uniform(-14, 4, int(bed.size / audio.RATE / 20) + 1) / 20), 20 * audio.RATE)[: bed.size]
    stream = audio.microphone(bed * envelope.astype(np.float32), "laptop") + audio.room_noise(bed.size, rng, ROOM_DB)
    write(name, stream, [{"id": "music", "offset": 0.0, "duration": round(bed.size / audio.RATE, 1)}], {"kind": "stream", "seconds": round(bed.size / audio.RATE, 1)})


def noise_stream(name: str, minutes: float) -> None:
    rng = np.random.default_rng(seed_of("noise", name))
    sounds = [audio.load(p) for p in sorted(SYSTEM_SOUNDS.glob("*.aiff"))]
    pieces = []
    total = 0
    while total < minutes * 60 * audio.RATE:
        r = rng.random()
        if r < 0.3 and sounds:
            x = audio.to_peak(sounds[int(rng.integers(len(sounds)))], float(rng.uniform(-30, -6)))
        elif r < 0.55:   # a key, a cup, a door: a click or a thump
            n = int(rng.uniform(0.005, 0.08) * audio.RATE)
            x = audio.to_peak(rng.standard_normal(n).astype(np.float32) * np.exp(-np.arange(n) / (n / 4)).astype(np.float32), float(rng.uniform(-30, -3)))
        elif r < 0.8:    # a fan, a hair dryer, traffic
            n = int(rng.uniform(2, 10) * audio.RATE)
            x = scale_rms(audio.colored_noise(n, rng, float(rng.choice([0.0, 1.0, 2.0]))), float(rng.uniform(-45, -20)))
        else:            # typing: a run of clicks
            n = int(rng.uniform(2, 6) * audio.RATE)
            x = np.zeros(n, np.float32)
            for t in rng.uniform(0, n - 400, int(rng.uniform(8, 30))):
                click = rng.standard_normal(200).astype(np.float32) * np.exp(-np.arange(200) / 30).astype(np.float32)
                x[int(t):int(t) + 200] += click * 10 ** (rng.uniform(-35, -15) / 20)
        pieces += [x, np.zeros(int(rng.uniform(0.2, 2) * audio.RATE), np.float32)]
        total += x.size
    stream = np.concatenate(pieces)
    stream = audio.microphone(stream, "laptop") + audio.room_noise(stream.size, rng, ROOM_DB)
    write(name, stream, [{"id": "noise", "offset": 0.0, "duration": round(stream.size / audio.RATE, 1)}], {"kind": "stream", "seconds": round(stream.size / audio.RATE, 1)})


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--sets", default="all")
    parser.add_argument("--splits", default="test,ood,val")
    parser.add_argument("--speech-hours", type=float, default=6.0)
    args = parser.parse_args()
    sets = {"pos", "neg", "self", "streams"} if args.sets == "all" else set(args.sets.split(","))
    records = load_manifest()
    # Babble is made of ordinary talk from *training* voices only.
    rng = random.Random(7)
    talk = [r for r in records if r["kind"] == "negative" and r["category"] == "conversation" and r["split"] == "train"]
    babble_pool = [audio.to_peak(clip_audio(r), -20) for r in rng.sample(talk, min(200, len(talk)))]
    if "pos" in sets:
        for split in args.splits.split(","):
            render_positives(records, split, babble_pool)
    if "neg" in sets or "self" in sets:
        render_negatives(records, ["test", "ood"], babble_pool)
        render_negatives(records, ["val"], babble_pool)
    if "streams" in sets:
        if not done("stream-speech-es"):
            speech_stream("stream-speech-es", mls_utterances("test", args.speech_hours), "es")
        if not done("stream-speech-en"):
            speech_stream("stream-speech-en", libri_utterances("test-clean", args.speech_hours), "en")
        if not done("stream-tv-es"):
            # The *last* hour of the MLS test set: other speakers than the first six hours.
            import pyarrow.parquet as pq
            total = pq.read_metadata(DOWNLOADS / "realspeech" / "mls_spanish_test.parquet").num_rows
            utterances = mls_utterances("test", 20.0)
            tail, seconds = [], 0.0
            for item in reversed(utterances):
                tail.append(item)
                seconds += item[1].size / audio.RATE
                if seconds >= 3600:
                    break
            _ = total
            speech_stream("stream-tv-es", tail, "es", music=True)
        if not done("stream-music"):
            music_stream("stream-music", 1.0)
        if not done("stream-noise"):
            noise_stream("stream-noise", 30)


if __name__ == "__main__":
    main()
