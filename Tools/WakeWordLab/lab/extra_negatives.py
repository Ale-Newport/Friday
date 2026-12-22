"""More hard negatives: the look-alikes the first corpus lacked («ya ves», «ya verás») and the words the shipped model
woke on in real Spanish speech (*hallarlo*, *llevarlos*, *gallardo*, *ya los*, *allí*), spoken by local voices only.

    uv run python -m lab.extra_negatives synth     # → data/corpus/raw/… + data/corpus/extra.jsonl (resumable)
    uv run python -m lab.extra_negatives render    # → data/eval/neg-extra-test+ood-{clean,quiet,loud}

Voices keep the corpus's split rule (`build_corpus.split_for`: by voice; every macOS voice is "ood"), so the training
of the second stage sees train voices only and the benchmark sees the others. Nothing here uses the network.
"""

from __future__ import annotations

import argparse
import json
import random

import numpy as np

from . import audio, synth
from .build_corpus import DATA, Job, slug, split_for, stable_hash
from .render import CORPUS, Placed, assemble, done, load_manifest, seed_of, transform

MANIFEST = DATA / "extra.jsonl"

WORDS_ES = [
    "ya ves", "ya verás", "¿ya lo ves?", "ya vas", "hallarlo", "llevarlos", "gallardo", "ya los", "allí", "allí vi",
    "Charles", "Javi", "Harvey", "ya había", "llévalos", "ya van", "allá vas", "a ver, Javi",
]
SENTENCES_ES = [
    "Ya ves, al final no vino nadie a la reunión.",
    "Ya verás como mañana hace mejor tiempo.",
    "¿Ya lo ves? Te dije que funcionaba.",
    "Tenemos que hallarlo antes de que cierre la tienda.",
    "Voy a llevarlos al colegio y ahora vuelvo.",
    "El caballero era alto y muy gallardo.",
    "Ya los vi ayer por la tarde en el parque.",
    "Allí vive mi tía desde hace muchos años.",
    "Javi, ¿vienes a cenar esta noche o no?",
    "Charles dice que ya había llegado a casa.",
    "Harvey ya había salido cuando llamaste.",
    "Ya vas tarde otra vez, date prisa.",
    "Llévalos tú, que yo no tengo coche.",
    "A ver, Javi, ¿dónde has puesto las llaves?",
]
WORDS_EN = ["Charlie", "Harvard", "jar of", "Marvis", "Harvest", "Charles", "Harvey", "Davis"]
SENTENCES_EN = [
    "Charles and Harvey are late again.",
    "Harvard is just across the river.",
    "Hand me that jar of olives, Charlie.",
    "Davis said the harvest was early this year.",
]
SPEEDS = (0.9, 1.0, 1.15)


def voices() -> list[tuple[str, str, str]]:
    """(source, voice, language) of every local voice that speaks English or Spanish."""
    out = []
    for name in synth.KOKORO_SPEAKERS:
        out.append(("kokoro", name, "es" if name[0] == "e" else "en"))
    for model, (_, _, speakers, lang) in synth.piper_available().items():
        if speakers > 100:
            rng = random.Random(stable_hash("extra-speakers", model))
            chosen = sorted(rng.sample(range(speakers), 24))
        else:
            chosen = list(range(speakers))
        out += [("piper", f"{model}#{sid}", lang) for sid in chosen]
    out += [("say", name, locale[:2]) for name, locale in synth.say_voices()]
    return out


def plan() -> list[Job]:
    jobs = []
    for source, voice, lang in voices():
        split = split_for(source, voice)
        texts = [(t, "lookalike_word") for t in (WORDS_ES if lang == "es" else WORDS_EN)]
        texts += [(t, "lookalike_sentence") for t in (SENTENCES_ES if lang == "es" else SENTENCES_EN)]
        for n, (text, category) in enumerate(texts):
            speed = SPEEDS[stable_hash("speed", source, voice, text) % len(SPEEDS)]
            prosody = {"rate": int(185 * speed)} if source == "say" else {"speed": speed}
            jobs.append(Job(id=f"x-{source}-{slug(voice)}-{n:02d}", source=source, voice=voice, lang=lang, split=split, kind="negative",
                            text=text, prosody=prosody, category=f"extra_{category}"))
    return jobs


def cmd_synth(_: argparse.Namespace) -> None:
    from .build_corpus import run_local

    seen = {json.loads(line)["id"] for line in MANIFEST.open()} if MANIFEST.exists() else set()
    jobs = [j for j in plan() if j.id not in seen]
    print(f"{len(jobs)} clips to synthesise ({len(seen)} already done)", flush=True)
    with MANIFEST.open("a") as handle:
        for i, job in enumerate(jobs):
            record = run_local(job)
            if record is not None:
                handle.write(json.dumps(record, ensure_ascii=False) + "\n")
                handle.flush()
            if (i + 1) % 100 == 0:
                print(f"  {i + 1}/{len(jobs)}", flush=True)


def load_extra() -> list[dict]:
    return [json.loads(line) for line in MANIFEST.open() if line.strip()] if MANIFEST.exists() else []


def cmd_render(_: argparse.Namespace) -> None:
    records = [r for r in load_extra() if r["split"] in ("test", "ood")]
    main = load_manifest()
    rng = random.Random(7)
    talk = [r for r in main if r["kind"] == "negative" and r["category"] == "conversation" and r["split"] == "train"]
    babble = [audio.to_peak(audio.load(CORPUS / r["path"]), -20) for r in rng.sample(talk, min(200, len(talk)))]
    cache = {r["id"]: audio.load(CORPUS / r["path"]) for r in records}
    for condition in ("clean", "quiet", "loud"):
        name = f"neg-extra-test+ood-{condition}"
        if done(name):
            continue
        placed = []
        for r in records:
            x, _ = transform(cache[r["id"]], r, condition, np.random.default_rng(seed_of(r["id"], condition)))
            placed.append(Placed({k: r[k] for k in ("id", "source", "voice", "lang", "split", "kind", "category", "text")}, x, None, None))
        assemble(name, placed, condition, {"kind": "negative"}, babble)


def main() -> None:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    sub.add_parser("synth").set_defaults(run=cmd_synth)
    sub.add_parser("render").set_defaults(run=cmd_render)
    args = parser.parse_args()
    args.run(args)


if __name__ == "__main__":
    main()
