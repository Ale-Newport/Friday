"""Text-to-speech comparison for Friday's replies: speed, cost and intelligibility, plus samples to listen to.

    uv run python -m lab.tts_bench            # writes runs/tts/results.json and runs/tts/samples/*.wav

For each candidate voice and each test sentence (Spain Spanish, English, and the two mixed, as Friday's replies are):
* first audio — time from the request to the first playable audio (online voice: first MP3 bytes, streamed; local
  voices: they synthesise a sentence at once, so first audio = synthesis time);
* real-time factor — synthesis time / audio duration;
* intelligibility — an independent recogniser (faster-whisper `medium`, CPU) transcribes the audio; word error rate
  against the text (numbers normalised). A lower WER means clearer articulation and correct pronunciation, not
  naturalness, which only listening can judge (the samples are for that);
* CPU time and memory of the local engines.
"""

from __future__ import annotations

import asyncio
import io
import json
import re
import resource
import time
import unicodedata

import numpy as np
import soundfile as sf

from . import audio, synth

OUT = synth.ROOT / "runs" / "tts"

SENTENCES = {
    "es": [
        "Mañana en Madrid, máxima de dieciocho grados y cielo despejado.",
        "Tienes una reunión a las nueve y media con el equipo de diseño.",
        "He encontrado tres vuelos a Londres; el más barato sale a las siete y diez.",
        "Cuatrocientos ocho.",
        "Chrome abierto.",
        "No he podido enviar el correo porque no hay conexión a internet.",
    ],
    "en": [
        "Tomorrow in Madrid, a high of eighteen degrees and clear skies.",
        "You have a meeting at half past nine with the design team.",
        "I found three flights to London; the cheapest leaves at ten past seven.",
    ],
    "mixed": [
        "He abierto Spotify y está sonando la playlist Deep Focus.",
        "Tu vuelo con British Airways sale de Heathrow a las siete.",
        "Abro Google Chrome y busco el último episodio de The Office.",
    ],
}

VOICES = [
    # (engine, voice, languages it is asked to speak)
    ("edge", "es-ES-AlvaroNeural", ["es", "mixed"]), ("edge", "es-ES-ElviraNeural", ["es", "mixed"]),
    ("edge", "es-ES-XimenaNeural", ["es", "mixed"]), ("edge", "en-US-AndrewMultilingualNeural", ["es", "en", "mixed"]),
    ("edge", "en-US-AvaMultilingualNeural", ["es", "en", "mixed"]), ("edge", "en-GB-RyanNeural", ["en"]),
    ("edge", "en-US-AndrewNeural", ["en"]),
    ("piper", "es_ES-miro-high#0", ["es", "mixed"]), ("piper", "es_ES-davefx-medium#0", ["es", "mixed"]),
    ("piper", "es_ES-sharvard-medium#0", ["es", "mixed"]), ("piper", "es_ES-sharvard-medium#1", ["es", "mixed"]),
    ("kokoro", "em_alex", ["es", "mixed"]), ("kokoro", "ef_dora", ["es", "mixed"]), ("kokoro", "af_heart", ["en"]),
    ("kokoro", "bm_george", ["en"]),
    ("say", "Mónica", ["es", "mixed"]), ("say", "Daniel", ["en"]),
]

NUMBERS = {"18": "dieciocho", "408": "cuatrocientos ocho", "9": "nueve", "7": "siete", "10": "diez"}


def normalise(text: str) -> list[str]:
    text = unicodedata.normalize("NFD", text.lower())
    text = "".join(c for c in text if not unicodedata.combining(c))
    for digits, words in NUMBERS.items():
        text = re.sub(rf"\b{digits}\b", words, text)
    text = re.sub(r"[^a-z0-9ñ ]+", " ", text)
    return text.split()


async def edge_first_audio(text: str, voice: str) -> tuple[float, float, np.ndarray]:
    """(first bytes, whole phrase, audio) through a fresh connection's stream, like the sidecar's warm pool minus TLS."""
    import edge_tts

    started = time.perf_counter()
    first = None
    mp3 = bytearray()
    async for chunk in edge_tts.Communicate(text, voice).stream():
        if chunk["type"] == "audio":
            if first is None:
                first = time.perf_counter() - started
            mp3 += chunk["data"]
    total = time.perf_counter() - started
    data, rate = sf.read(io.BytesIO(bytes(mp3)), dtype="float32", always_2d=True)
    return first or total, total, audio.resample(data.mean(axis=1), rate)


def local(engine: str, voice: str, text: str) -> tuple[float, np.ndarray, float]:
    cpu0 = time.process_time()
    started = time.perf_counter()
    if engine == "kokoro":
        x = synth.kokoro_synthesize(text, voice).samples
    elif engine == "piper":
        model, sid = voice.split("#")
        x = synth.piper_synthesize(text, model, int(sid)).samples
    else:
        x = synth.say_synthesize(text, voice).samples
    return time.perf_counter() - started, x, time.process_time() - cpu0


def main() -> None:
    import os

    from faster_whisper import WhisperModel

    only = os.environ.get("TTS_ONLY")
    global VOICES
    if only:
        VOICES = [v for v in VOICES if f"{v[0]}/{v[1]}" in only.split(",")]

    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "samples").mkdir(exist_ok=True)
    asr = WhisperModel("medium", device="cpu", compute_type="int8", cpu_threads=8)
    results = []
    # Warm the local models once (load time reported separately).
    loads = {}
    for engine, voice, _ in VOICES:
        if engine in ("kokoro", "piper") and voice.split("#")[0] not in loads:
            rss0 = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
            started = time.perf_counter()
            local(engine, voice, "Hola.")
            loads[voice.split("#")[0]] = {"load_s": round(time.perf_counter() - started, 2),
                                          "peak_rss_growth_mb": round((resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - rss0) / 1e6, 1)}
    for engine, voice, langs in VOICES:
        for lang in langs:
            for i, text in enumerate(SENTENCES[lang]):
                try:
                    if engine == "edge":
                        first, total, x = asyncio.run(edge_first_audio(text, voice))
                        cpu = None
                    else:
                        total, x, cpu = local(engine, voice, text)
                        first = total
                except Exception as error:  # noqa: BLE001
                    print(f"  {engine}/{voice} failed: {error}")
                    continue
                duration = x.size / audio.RATE
                name = f"{engine}-{voice.replace('#', '_')}-{lang}{i}.wav"
                sf.write(str(OUT / "samples" / name), np.clip(audio.to_peak(x, -3), -1, 1), audio.RATE, subtype="PCM_16")
                asr_lang = "en" if lang == "en" else "es"
                segments, _ = asr.transcribe(x, language=asr_lang, beam_size=5)
                heard = " ".join(s.text for s in segments).strip()
                ref, hyp = normalise(text), normalise(heard)
                import jiwer

                wer = jiwer.wer(" ".join(ref), " ".join(hyp)) if ref else 0.0
                results.append({
                    "engine": engine, "voice": voice, "lang": lang, "text": text, "heard": heard,
                    "first_audio_s": round(first, 3), "synthesis_s": round(total, 3), "duration_s": round(duration, 2),
                    "rtf": round(total / max(0.01, duration), 3), "cpu_s": None if cpu is None else round(cpu, 3),
                    "wer": round(wer, 3), "sample": name,
                })
                print(f"  {engine:6s} {voice:32s} {lang:5s} first {first:.2f}s rtf {total / max(.01, duration):.2f} wer {wer:.2f}  “{heard[:60]}”", flush=True)
    out_name = os.environ.get("TTS_OUT", "results.json")
    (OUT / out_name).write_text(json.dumps({"loads": loads, "results": results}, indent=1, ensure_ascii=False))
    summary: dict[str, dict] = {}
    for r in results:
        key = f"{r['engine']}/{r['voice']}"
        s = summary.setdefault(key, {"first": [], "rtf": [], "wer": {}})
        s["first"].append(r["first_audio_s"])
        s["rtf"].append(r["rtf"])
        s["wer"].setdefault(r["lang"], []).append(r["wer"])
    print("\nvoice                                     first audio (median)  RTF   WER es / en / mixed")
    for key, s in summary.items():
        wer = " / ".join(f"{np.mean(s['wer'][k]):.2f}" if k in s["wer"] else "  – " for k in ("es", "en", "mixed"))
        print(f"{key:42s} {np.median(s['first']):6.2f} s            {np.median(s['rtf']):.2f}  {wer}")


if __name__ == "__main__":
    main()
