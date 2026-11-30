"""Personalisation experiments: does learning one person's "Jarvis" from a short calibration help, and which way?

    uv run python -m lab.personal generate          # pseudo-users (held-out voices, one pronunciation each)
    uv run python -m lab.personal evaluate --model jarvis-dnn
    uv run python -m lab.personal user DIR --model jarvis-dnn   # the same evaluation on real calibration recordings

A *pseudo-user* is a test-split voice (never heard in training) with one consistent way of saying the name — the
Spanish jota, "Yarvis", or the English word — as a real person has. Each gets 40 clips with varied speed, pitch and
intonation: 15 are the "calibration" (as Friday's calibration records them: close, quiet room), 25 are kept for testing
under four conditions (clean, quiet, far, music), plus ordinary talk and look-alike words in the same voice.

Methods compared, all on the same clips:
* base       — the general model at its operating threshold;
* threshold  — the general model with a per-user threshold (lowered until the user's own talk would trigger);
* templates  — the general model + PersonalVerifier (embedding templates, as in the app), parameter grid;
* finetune   — the classifier's last layer retrained on the calibration clips + generic negatives.
False activations are measured on the real-speech streams (other speakers) and on the user's own talk.

Synthetic pseudo-users are not real people: these numbers choose a method; only real calibration recordings
(`user` command) say how much it helps *you*.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import random
from pathlib import Path

import numpy as np

from . import audio, features, synth
from .engines import RUNS, ScoreEngine, stream_embeddings
from .evaluate import load_index
from .render import EVAL, seed_of
from .train import MODELS

PERSONAL = synth.ROOT / "data" / "personal"
LENGTH_DEFAULT = 10

USERS = [
    # (voice, family spelling, language) — all test-split voices (never in training), several Spanish accents, two
    # English speakers. Friday's own voice (Álvaro) is not used.
    ("es-CO-GonzaloNeural", "Jarvis", "es"), ("es-MX-DaliaNeural", "Yarvis", "es"), ("es-CL-LorenzoNeural", "Jarvis", "es"),
    ("es-AR-ElenaNeural", "Yarvis", "es"), ("es-DO-RamonaNeural", "Jarbis", "es"), ("es-PE-AlexNeural", "Jarvis", "es"),
    ("es-VE-PaolaNeural", "Yarbis", "es"), ("es-SV-RodrigoNeural", "Jarvis", "es"), ("es-US-AlonsoNeural", "Yarvis", "es"),
    ("es-UY-ValentinaNeural", "Jarvis", "es"), ("en-IE-EmilyNeural", "Jarvis", "en"), ("en-US-RogerNeural", "Jarvis", "en"),
]


async def generate_user(voice: str, spelling: str, lang: str) -> None:
    out = PERSONAL / f"{voice}-{spelling}"
    if (out / "done").exists():
        return
    rng = random.Random(seed_of("personal", voice, spelling))
    forms_es = ["{w}", "{w}.", "¿{w}?", "¡{w}!", "{w}...", "Hey {w}", "Oye {w}"]
    forms_en = ["{w}", "{w}.", "{w}?", "{w}!", "{w}...", "Hey {w}"]
    jobs = []
    for i in range(40):
        form = rng.choice(forms_es if lang == "es" else forms_en)
        jobs.append(("pos", i, form.format(w=spelling), rng.choice([-20, -10, 0, 0, 10, 20, 35]), rng.choice([-12, -6, 0, 0, 6, 12])))
    from .corpus import CONVERSATION_EN, CONVERSATION_ES, LOOKALIKES_EN, LOOKALIKES_ES
    talk = rng.sample(CONVERSATION_ES if lang == "es" else CONVERSATION_EN, 8)
    lookalikes = rng.sample(LOOKALIKES_ES if lang == "es" else LOOKALIKES_EN, 10)
    jobs += [("talk", i, t, 0, 0) for i, t in enumerate(talk)] + [("look", i, w, 0, 0) for i, w in enumerate(lookalikes)]
    semaphore = asyncio.Semaphore(4)

    async def one(kind, i, text, rate, pitch):
        async with semaphore:
            for attempt in range(3):
                try:
                    r = await synth.edge_synthesize(text, voice, rate, pitch)
                    trimmed, _ = audio.trim_silence(r.samples)
                    audio.save(out / f"{kind}-{i:02d}.flac", audio.to_peak(trimmed, -3))
                    return
                except Exception:  # noqa: BLE001
                    await asyncio.sleep(1 + attempt)

    await asyncio.gather(*(one(*job) for job in jobs))
    (out / "done").write_text("ok")


# --- Analysis (the Python twin of the app's NeuralVoiceTrainer.Analyser) ---------------------------------------------------

class Analyser:
    def __init__(self, model: Path) -> None:
        self.fx = features.FeatureExtractor(backend="mps")
        self.engine = ScoreEngine(model.stem, model)

    def analyse(self, samples: np.ndarray, rng: np.random.Generator) -> dict:
        lead = audio.room_noise(features.STEP * 26, rng, -68)
        tail = audio.room_noise(features.STEP * 6, rng, -68)
        x = np.concatenate([lead, samples + audio.room_noise(samples.size, rng, -68), tail])
        x = x[: x.size // features.STEP * features.STEP]
        emb = self.fx.embeddings(x)
        w, ends = features.windows(emb, 16)
        scores = self.engine.predict(w)
        steps = emb[ends]
        return {"emb": steps.astype(np.float32), "scores": scores.astype(np.float32), "windows": w.astype(np.float32)}


def condition(x: np.ndarray, name: str, rng: np.random.Generator, music: np.ndarray) -> np.ndarray:
    x = audio.microphone(x, "laptop")
    if name == "calibration":
        return audio.to_peak(x, float(rng.uniform(-24, -12)))
    if name == "clean":
        return audio.to_peak(x, float(rng.uniform(-25, -19)))
    if name == "quiet":
        return audio.to_peak(x, float(rng.uniform(-39, -33)))
    if name == "far":
        return audio.to_peak(audio.reverberate(x, 0.6, rng, -4.0), -30)
    if name == "music":
        y = audio.to_peak(x, -22)
        start = int(rng.integers(0, music.size - y.size - 1))
        return y + scale_rms(music[start:start + y.size], audio.rms_db(y) - 5)
    raise ValueError(name)


def scale_rms(x: np.ndarray, db: float) -> np.ndarray:
    rms = float(np.sqrt(np.mean(x.astype(np.float64) ** 2))) + 1e-12
    return (x * (10 ** (db / 20) / rms)).astype(np.float32)


# --- Methods ----------------------------------------------------------------------------------------------------------

def template(a: dict, length: int) -> np.ndarray | None:
    best = int(np.argmax(a["scores"]))
    if best + 1 < length:
        return None
    t = a["emb"][best + 1 - length: best + 1]
    return t / (np.linalg.norm(t, axis=1, keepdims=True) + 1e-9)


def similarity(seq: np.ndarray, templates: np.ndarray, length: int) -> np.ndarray:
    """For every step of `seq` [n, 96]: the best mean cosine with any template over the last `length` steps (shift 0 or 1)."""
    n = seq.shape[0]
    out = np.zeros(n, np.float32)
    if n < length + 1 or templates.size == 0:
        return out
    unit = seq / (np.linalg.norm(seq, axis=1, keepdims=True) + 1e-9)
    # cos[i, t, k] = unit[i] · templates[t, k]
    cos = np.einsum("id,tkd->itk", unit, templates)
    best = np.zeros(n, np.float32)
    for shift in (0, 1):
        for end in range(length + shift, n + 1):
            start = end - shift - length
            if start < 0:
                continue
            idx = np.arange(length)
            vals = cos[start + idx, :, idx].mean(axis=0)   # [templates]
            best[end - 1] = max(best[end - 1], float(vals.max()))
    return np.maximum(best, 0)


PATIENCE = 3


def heard(trace: np.ndarray, threshold: float, patience: int = PATIENCE) -> bool:
    run = 0
    for value in trace:
        run = run + 1 if value >= threshold else 0
        if run >= patience:
            return True
    return False


def effective(scores: np.ndarray, sim: np.ndarray, sim_threshold: float, weight: float, floor: float) -> np.ndarray:
    excess = np.clip((sim - sim_threshold) / max(1e-3, 1 - sim_threshold), 0, 1)
    boost = np.where((scores >= floor) & (sim > sim_threshold), weight * excess, 0)
    return np.minimum(1, scores + boost)


def cmd_generate(_: argparse.Namespace) -> None:
    for voice, spelling, lang in USERS:
        asyncio.run(generate_user(voice, spelling, lang))
        print(f"  {voice} {spelling}: {len(list((PERSONAL / f'{voice}-{spelling}').glob('*.flac')))} clips", flush=True)


def evaluate_users(model: Path, users: list[tuple[str, Path]], threshold: float, grid: list[dict], streams: list[str]) -> dict:
    analyser = Analyser(model)
    music = __import__("lab.render", fromlist=["music_bed"]).music_bed(600, np.random.default_rng(3), split="test")
    results = {"threshold": threshold, "users": {}, "grid": {}}
    per_method: dict[str, list] = {}
    stream_data = {}
    for name in streams:
        emb = stream_embeddings(name).astype(np.float32)
        trace = analyser.engine.scores(name) if False else ScoreEngine(model.stem, model).scores(name)
        stream_data[name] = (emb, trace, load_index(name)["seconds"] / 3600)
    for label, folder in users:
        rng = np.random.default_rng(seed_of("personal-eval", label))
        pos = sorted(folder.glob("pos-*.flac"))
        talk = sorted(folder.glob("talk-*.flac"))
        look = sorted(folder.glob("look-*.flac"))
        if len(pos) < 30:
            continue
        calib = [analyser.analyse(condition(audio.load(p), "calibration", rng, music), rng) for p in pos[:15]]
        tests = {c: [analyser.analyse(condition(audio.load(p), c, rng, music), rng) for p in pos[15:]] for c in ("clean", "quiet", "far", "music")}
        own_talk = [analyser.analyse(condition(audio.load(p), "clean", rng, music), rng) for p in talk + look]
        user = {"calibration_heard": int(sum(heard(a["scores"], threshold) for a in calib))}
        for params in grid:
            length = params["length"]
            templates = np.stack([t for a in calib if (t := template(a, length)) is not None])
            neg_sim = max([float(similarity(a["emb"], templates, length)[a["scores"] >= params["floor"]].max(initial=0)) for a in own_talk] + [0])
            sim_thr = float(np.clip(neg_sim + params["margin"], 0.6, 0.97))
            key = json.dumps(params, sort_keys=True)
            heard_rate = {}
            for c, analyses in tests.items():
                n = 0
                for a in analyses:
                    sim = similarity(a["emb"], templates, length)
                    n += int(heard(effective(a["scores"], sim, sim_thr, params["weight"], params["floor"]), threshold))
                heard_rate[c] = n / len(analyses)
            own_fa = sum(int(heard(effective(a["scores"], similarity(a["emb"], templates, length), sim_thr, params["weight"], params["floor"]), threshold)) for a in own_talk)
            base_own_fa = sum(int(heard(a["scores"], threshold)) for a in own_talk)
            stream_fa, hours = 0, 0.0
            for name, (emb, trace, h) in stream_data.items():
                candidates = np.flatnonzero((trace >= params["floor"]) & (trace < threshold))   # only these can be promoted
                eff = trace.copy()
                if candidates.size:
                    # Similarity only where the general score could be promoted (the app computes it every step; same result).
                    for i in candidates:
                        lo = max(0, i - length - 1)
                        s = similarity(emb[lo:i + 1], templates, length)[-1]
                        eff[i] = effective(np.array([trace[i]]), np.array([s]), sim_thr, params["weight"], params["floor"])[0]
                events = __import__("lab.evaluate", fromlist=["events_from_scores"]).events_from_scores(eff, threshold, PATIENCE)
                stream_fa += len(events)
                hours += h
            per_method.setdefault(key, []).append({"heard": heard_rate, "own_fa": own_fa, "base_own_fa": base_own_fa, "stream_fa": stream_fa, "hours": hours, "sim_thr": sim_thr})
        base = {c: float(sum(heard(a["scores"], threshold) for a in analyses) / len(analyses)) for c, analyses in tests.items()}
        user["base"] = base
        results["users"][label] = user
        print(f"  {label}: base {base}", flush=True)
    for key, rows in per_method.items():
        results["grid"][key] = {
            "heard": {c: float(np.mean([r["heard"][c] for r in rows])) for c in ("clean", "quiet", "far", "music")},
            "own_fa_total": int(sum(r["own_fa"] for r in rows)),
            "base_own_fa_total": int(sum(r["base_own_fa"] for r in rows)),
            "stream_fa_per_hour_mean": float(np.mean([r["stream_fa"] / max(1e-9, r["hours"]) for r in rows])),
            "sim_thr_mean": float(np.mean([r["sim_thr"] for r in rows])),
        }
    base_rows = [u["base"] for u in results["users"].values()]
    results["base_mean"] = {c: float(np.mean([b[c] for b in base_rows])) for c in ("clean", "quiet", "far", "music")}
    return results


def cmd_evaluate(args: argparse.Namespace) -> None:
    model = MODELS / f"{args.model}.onnx"
    card = json.loads(model.with_suffix(".json").read_text())
    threshold = args.threshold or card.get("thresholds", {}).get("balanced", 0.5)
    grid = [{"length": l, "weight": w, "floor": f, "margin": m} for l in (8, 10, 12) for w in (0.4, 0.7) for f in (0.1, 0.3) for m in (0.03,)]
    if args.quick:
        grid = [{"length": 10, "weight": 0.6, "floor": 0.02, "margin": 0.03}]
    users = [(f"{v}-{s}", PERSONAL / f"{v}-{s}") for v, s, _ in USERS]
    results = evaluate_users(model, users, threshold, grid, ["stream-speech-es", "stream-speech-en"])
    out = RUNS / "results" / f"personal-{args.model}.json"
    out.write_text(json.dumps(results, indent=1, default=float))
    print("base mean recall:", results["base_mean"])
    ranked = sorted(results["grid"].items(), key=lambda kv: (-(kv[1]["own_fa_total"] == 0), -sum(kv[1]["heard"].values())))
    for key, row in ranked[:8]:
        print(f"  {key}: {row}")


def cmd_user(args: argparse.Namespace) -> None:
    """Real recordings: a folder with pos-*.wav (the name, as the calibration records it; ≥ 20) and talk-*.wav (ordinary
    speech, look-alikes). The first 60 % of the name recordings are the calibration, the rest are tested as recorded."""
    folder = Path(args.folder)
    model = MODELS / f"{args.model}.onnx"
    card = json.loads(model.with_suffix(".json").read_text())
    threshold = args.threshold or card.get("thresholds", {}).get("balanced", 0.5)
    pos = sorted(folder.glob("pos-*.wav")) + sorted(folder.glob("pos-*.flac"))
    talk = sorted(folder.glob("talk-*.wav")) + sorted(folder.glob("talk-*.flac"))
    if len(pos) < 10:
        raise SystemExit("need at least 10 pos-*.wav recordings")
    analyser = Analyser(model)
    rng = np.random.default_rng(1)
    split = int(len(pos) * 0.6)
    calib = [analyser.analyse(audio.load(p), rng) for p in pos[:split]]
    tests = [analyser.analyse(audio.load(p), rng) for p in pos[split:]]
    own = [analyser.analyse(audio.load(p), rng) for p in talk]
    length, weight, floor, margin = 12, 0.7, 0.1, 0.03
    templates = np.stack([t for a in calib if (t := template(a, length)) is not None])
    neg_sim = max([float(similarity(a["emb"], templates, length)[a["scores"] >= floor].max(initial=0)) for a in own] + [0])
    sim_thr = float(np.clip(neg_sim + margin, 0.6, 0.97))
    before = sum(heard(a["scores"], threshold) for a in tests)
    after = sum(heard(effective(a["scores"], similarity(a["emb"], templates, length), sim_thr, weight, floor), threshold) for a in tests)
    fa_before = sum(heard(a["scores"], threshold) for a in own)
    fa_after = sum(heard(effective(a["scores"], similarity(a["emb"], templates, length), sim_thr, weight, floor), threshold) for a in own)
    print(json.dumps({"threshold": threshold, "held_out": len(tests), "heard_before": int(before), "heard_after": int(after),
                      "talk_clips": len(own), "false_alarms_before": int(fa_before), "false_alarms_after": int(fa_after),
                      "similarity_threshold": round(sim_thr, 3)}, indent=1))


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("generate")
    u = sub.add_parser("user")
    u.add_argument("folder")
    u.add_argument("--model", default="jarvis-ens-r3")
    u.add_argument("--threshold", type=float, default=None)
    e = sub.add_parser("evaluate")
    e.add_argument("--model", default="jarvis-dnn")
    e.add_argument("--threshold", type=float, default=None)
    e.add_argument("--quick", action="store_true")
    args = parser.parse_args()
    {"generate": cmd_generate, "evaluate": cmd_evaluate, "user": cmd_user}[args.command](args)


if __name__ == "__main__":
    main()
