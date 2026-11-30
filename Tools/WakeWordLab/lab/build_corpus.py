"""Builds the raw synthetic corpus: positives (every pronunciation family of "Jarvis" / "Hey Jarvis", alone and with a
command in the same breath), hard negatives (look-alike words and sentences), ordinary talk, and Friday's own replies.

    uv run python -m lab.build_corpus [--sources edge,say,kokoro,piper] [--scale 1.0]

Splits are by *voice*: no voice that speaks a test clip is ever heard in training. All macOS `say` voices are kept
out of training altogether ("ood"), so the test set also contains a synthesiser family no model was trained on.
Resumable: clips already in the manifest are not synthesised again.
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import json
import random
import re
import sys
import threading
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from dataclasses import asdict, dataclass, field
from pathlib import Path

from . import audio, corpus, synth

DATA = synth.ROOT / "data" / "corpus"
MANIFEST = DATA / "raw.jsonl"
# Friday's own default voices: their clips are "self" speech (what the speakers play next to the microphone).
FRIDAY_VOICES = {("edge", "es-ES-AlvaroNeural"), ("edge", "en-GB-RyanNeural"), ("piper", "es_ES-miro-high#0"),
                 ("kokoro", "ef_dora"), ("kokoro", "af_bella")}


@dataclass
class Job:
    id: str
    source: str
    voice: str
    lang: str
    split: str
    kind: str                 # positive | negative | self
    text: str
    family: str | None = None  # spelling that elicits the pronunciation family
    form: str | None = None    # wake form ("Hey {w}")
    command: str | None = None
    gap: float | None = None   # pause between wake phrase and command (spliced sources)
    prosody: dict = field(default_factory=dict)
    category: str = ""         # lookalike_word | lookalike_sentence | conversation | reply | wake | wake_command


def stable_hash(*parts: str) -> int:
    return int(hashlib.sha1("|".join(parts).encode()).hexdigest()[:8], 16)


def split_for(source: str, voice: str) -> str:
    if source == "say":
        return "ood"
    if (source, voice) in FRIDAY_VOICES:
        return "test"
    h = stable_hash("split-v1", source, voice) % 100
    return "train" if h < 65 else ("val" if h < 75 else "test")


def slug(text: str) -> str:
    return re.sub(r"[^A-Za-z0-9_-]+", "_", text)[:40]


# --- Job planning ---------------------------------------------------------------------------------------------------

def _weighted(rng: random.Random, items: list[tuple[str, float]]) -> str:
    total = sum(w for _, w in items)
    r = rng.random() * total
    for item, w in items:
        r -= w
        if r <= 0:
            return item
    return items[-1][0]


ES_SPELLING_WEIGHTS = [("Jarvis", 0.30), ("Yarvis", 0.20), ("Yárvis", 0.08), ("Jarbis", 0.10), ("Yarbis", 0.10),
                       ("Llarvis", 0.08), ("Járvis", 0.06), ("Dyarvis", 0.08)]
EN_SPELLING_WEIGHTS = [("Jarvis", 0.80), ("Yarvis", 0.10), ("Jarbis", 0.10)]


def plan_voice(source: str, voice: str, lang: str, n_pos: int, n_neg: int, prosodies: list[dict], self_voice: bool) -> list[Job]:
    rng = random.Random(stable_hash("plan-v1", source, voice))
    split = split_for(source, voice)
    jobs: list[Job] = []
    one_breath = source == "edge"   # the service gives word timings; local voices are spliced instead

    for i in range(n_pos):
        spelling = _weighted(rng, ES_SPELLING_WEIGHTS if lang == "es" else EN_SPELLING_WEIGHTS)
        form = rng.choice(corpus.WAKE_FORMS_ES if lang == "es" else corpus.WAKE_FORMS_EN)
        # Spanish speakers often say "Hey" as in English; English voices never say "Oye".
        wake_text = form.format(w=spelling)
        command = None
        if rng.random() < 0.5:
            other = rng.random() < 0.15
            pool = (corpus.COMMANDS_EN if lang == "es" else corpus.COMMANDS_ES) if other else (corpus.COMMANDS_ES if lang == "es" else corpus.COMMANDS_EN)
            command = rng.choice(pool)
        prosody = rng.choice(prosodies)
        if command and one_breath:
            # "Jarvis, abre Chrome" (a short pause) or "Jarvis abre Chrome" (none).
            sep = rng.choice([", ", " "])
            text = wake_text.rstrip(".!?") + sep + command
            gap = None
        else:
            text = wake_text
            gap = rng.choice([0.0, 0.05, 0.15, 0.4]) if command else None
        jobs.append(Job(
            id=f"{source}-{slug(voice)}-p{i:02d}", source=source, voice=voice, lang=lang, split=split, kind="positive",
            text=text, family=spelling, form=form, command=command, gap=gap, prosody=prosody,
            category="wake_command" if command else "wake",
        ))

    lookalike_words = corpus.LOOKALIKES_ES if lang == "es" else corpus.LOOKALIKES_EN
    lookalike_sentences = corpus.LOOKALIKE_SENTENCES_ES if lang == "es" else corpus.LOOKALIKE_SENTENCES_EN
    conversation = corpus.CONVERSATION_ES if lang == "es" else corpus.CONVERSATION_EN
    for i in range(n_neg):
        r = rng.random()
        if r < 0.45:
            word = rng.choice(lookalike_words)
            text = rng.choice(["{w}", "{w}.", "¿{w}?" if lang == "es" else "{w}?", "Hey {w}", "Oye {w}" if lang == "es" else "Okay {w}"]).format(w=word)
            category = "lookalike_word"
        elif r < 0.65:
            text, category = rng.choice(lookalike_sentences), "lookalike_sentence"
        else:
            text, category = rng.choice(conversation), "conversation"
        jobs.append(Job(id=f"{source}-{slug(voice)}-n{i:02d}", source=source, voice=voice, lang=lang, split=split,
                        kind="negative", text=text, prosody=rng.choice(prosodies), category=category))

    if self_voice:
        replies = corpus.FRIDAY_REPLIES_ES if lang == "es" else corpus.FRIDAY_REPLIES_EN
        for i, text in enumerate(replies):
            jobs.append(Job(id=f"{source}-{slug(voice)}-s{i:02d}", source=source, voice=voice, lang=lang, split="test",
                            kind="self", text=text, prosody={}, category="reply"))
    return jobs


EDGE_PROSODY = [{"rate": r, "pitch": p} for r in (-15, 0, 0, 15, 30) for p in (-10, 0, 10)]
SAY_PROSODY = [{"rate": r} for r in (150, 175, 185, 210, 250)]
LOCAL_PROSODY = [{"speed": s} for s in (0.85, 1.0, 1.0, 1.15, 1.3)]


def plan(sources: set[str], scale: float) -> list[Job]:
    jobs: list[Job] = []
    s = lambda n: max(1, int(round(n * scale)))  # noqa: E731
    if "edge" in sources:
        voices = asyncio.run(synth.edge_voices())
        for v in voices:
            lang = v["Locale"][:2]
            jobs += plan_voice("edge", v["ShortName"], lang, s(26), s(14), EDGE_PROSODY, ("edge", v["ShortName"]) in FRIDAY_VOICES)
    if "say" in sources:
        for name, locale in synth.say_voices():
            jobs += plan_voice("say", name, locale[:2], s(14), s(10), SAY_PROSODY, False)
    if "kokoro" in sources:
        for name in synth.KOKORO_SPEAKERS:
            lang = "es" if name[0] == "e" else "en"
            jobs += plan_voice("kokoro", name, lang, s(30 if lang == "es" else 16), s(20 if lang == "es" else 10), LOCAL_PROSODY, ("kokoro", name) in FRIDAY_VOICES)
    if "piper" in sources:
        for model, (_, _, speakers, lang) in synth.piper_available().items():
            if speakers > 100:
                rng = random.Random(stable_hash("speakers", model))
                chosen = sorted(rng.sample(range(speakers), min(speakers, 360 if "libritts" in model else 109)))
                per_pos, per_neg = (3, 1) if "libritts" in model else (5, 3)
            else:
                chosen, per_pos, per_neg = list(range(speakers)), (40 if speakers == 1 else 25), (24 if speakers == 1 else 15)
            for sid in chosen:
                voice = f"{model}#{sid}"
                jobs += plan_voice("piper", voice, lang, s(per_pos), s(per_neg), LOCAL_PROSODY, ("piper", voice) in FRIDAY_VOICES)
    return jobs


# --- Synthesis ------------------------------------------------------------------------------------------------------

def _local_synthesize(job: Job, text: str) -> synth.Synthesis:
    if job.source == "say":
        return synth.say_synthesize(text, job.voice, job.prosody.get("rate", 185))
    if job.source == "kokoro":
        return synth.kokoro_synthesize(text, job.voice, job.prosody.get("speed", 1.0))
    if job.source == "piper":
        model, sid = job.voice.split("#")
        return synth.piper_synthesize(text, model, int(sid), job.prosody.get("speed", 1.0))
    raise ValueError(job.source)


def run_local(job: Job) -> dict | None:
    try:
        main = _local_synthesize(job, job.text)
        if job.kind == "positive":
            command = _local_synthesize(job, job.command).samples if job.command else None
            result = synth.splice(main.samples, command, job.gap or 0.0)
        else:
            trimmed, _ = audio.trim_silence(main.samples)
            result = synth.Synthesis(trimmed)
        return finish(job, result)
    except Exception as error:  # noqa: BLE001 - a voice that cannot say a text is skipped, not fatal
        print(f"  skip {job.id}: {type(error).__name__}: {error}", file=sys.stderr)
        return None


async def run_edge(job: Job) -> dict | None:
    for attempt in range(3):
        try:
            result = await synth.edge_synthesize(job.text, job.voice, job.prosody.get("rate", 0), job.prosody.get("pitch", 0))
            if job.kind == "positive" and job.command and job.gap is not None:
                command = await synth.edge_synthesize(job.command, job.voice, job.prosody.get("rate", 0), job.prosody.get("pitch", 0))
                result = synth.splice(audio.trim_silence(result.samples)[0], command.samples, job.gap)
            elif result.wake_end is not None or job.kind != "positive":
                trimmed, cut = audio.trim_silence(result.samples)
                shift = cut / audio.RATE
                result = synth.Synthesis(trimmed, None if result.wake_start is None else max(0.0, result.wake_start - shift),
                                         None if result.wake_end is None else result.wake_end - shift)
            if job.kind == "positive" and result.wake_end is None:
                # The service gave no timing for the name (rare): the clip is the wake phrase alone or useless.
                if job.command is None:
                    trimmed, _ = audio.trim_silence(result.samples)
                    result = synth.Synthesis(trimmed, 0.0, trimmed.size / audio.RATE)
                else:
                    print(f"  skip {job.id}: no word timing", file=sys.stderr)
                    return None
            return finish(job, result)
        except Exception as error:  # noqa: BLE001
            if attempt == 2:
                print(f"  skip {job.id}: {type(error).__name__}: {error}", file=sys.stderr)
                return None
            await asyncio.sleep(1.5 * (attempt + 1))
    return None


def finish(job: Job, result: synth.Synthesis) -> dict | None:
    samples = result.samples
    if samples.size < int(0.2 * audio.RATE) or audio.peak_db(samples) < -50:
        print(f"  skip {job.id}: silent or too short", file=sys.stderr)
        return None
    path = DATA / "raw" / job.source / slug(job.voice) / f"{job.id}.flac"
    audio.save(path, audio.to_peak(samples, -3.0))
    record = asdict(job)
    record.update(path=str(path.relative_to(DATA)), duration=round(samples.size / audio.RATE, 3),
                  wake_start=None if result.wake_start is None else round(result.wake_start, 3),
                  wake_end=None if result.wake_end is None else round(result.wake_end, 3))
    return record


_lock = threading.Lock()


def append(record: dict | None) -> None:
    if record is None:
        return
    with _lock, MANIFEST.open("a") as handle:
        handle.write(json.dumps(record, ensure_ascii=False) + "\n")


async def run_edge_jobs(jobs: list[Job], concurrency: int) -> None:
    semaphore = asyncio.Semaphore(concurrency)
    done = 0

    async def one(job: Job) -> None:
        nonlocal done
        async with semaphore:
            append(await run_edge(job))
            done += 1
            if done % 200 == 0:
                print(f"  edge {done}/{len(jobs)}", flush=True)

    await asyncio.gather(*(one(job) for job in jobs))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--sources", default="edge,say,kokoro,piper")
    parser.add_argument("--scale", type=float, default=1.0)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--edge-concurrency", type=int, default=6)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args()
    sources = set(args.sources.split(","))
    DATA.mkdir(parents=True, exist_ok=True)
    jobs = plan(sources, args.scale)
    done = set()
    if MANIFEST.exists():
        done = {json.loads(line)["id"] for line in MANIFEST.open() if line.strip()}
    todo = [job for job in jobs if job.id not in done]
    by_source: dict[str, int] = {}
    for job in jobs:
        by_source[f"{job.source}/{job.kind}/{job.split}"] = by_source.get(f"{job.source}/{job.kind}/{job.split}", 0) + 1
    print(f"{len(jobs)} clips planned, {len(todo)} to synthesise")
    for key in sorted(by_source):
        print(f"  {key}: {by_source[key]}")
    if args.dry_run:
        return
    edge_jobs = [job for job in todo if job.source == "edge"]
    local_jobs = [job for job in todo if job.source != "edge"]
    say_jobs = [job for job in local_jobs if job.source == "say"]
    model_jobs = [job for job in local_jobs if job.source != "say"]

    def local_runner() -> None:
        # `say` is its own process per clip (threads are enough); the ONNX voices run in worker processes.
        with ThreadPoolExecutor(args.workers) as pool:
            for record in pool.map(run_local, say_jobs):
                append(record)
        # Group by model so each worker loads few models.
        model_jobs.sort(key=lambda j: (j.source, j.voice.split("#")[0]))
        with ProcessPoolExecutor(args.workers) as pool:
            for n, record in enumerate(pool.map(run_local, model_jobs, chunksize=16)):
                append(record)
                if n % 500 == 0:
                    print(f"  local {n}/{len(model_jobs)}", flush=True)

    worker = threading.Thread(target=local_runner)
    worker.start()
    if edge_jobs:
        asyncio.run(run_edge_jobs(edge_jobs, args.edge_concurrency))
    worker.join()
    total = sum(1 for _ in MANIFEST.open())
    print(f"done: {total} clips in {MANIFEST}")


if __name__ == "__main__":
    main()
