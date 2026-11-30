"""Speech synthesisers used as stand-in speakers.

* ``edge``   — Microsoft's online neural voices (92 English/Spanish voices, word timings from the service).
* ``say``    — the voices macOS ships (local; held out from training: an unseen synthesiser family for testing).
* ``kokoro`` — Kokoro-82M (local, sherpa-onnx), the model Friday vendors.
* ``piper``  — Piper VITS voices (local, sherpa-onnx), several of them multi-speaker (LibriTTS-R: 904 speakers,
  VCTK: 109 British-Isles accents, sharvard: 2 Spanish speakers).

Each returns 16 kHz mono float32 audio and, when it knows it, where the wake word ends.
"""

from __future__ import annotations

import asyncio
import io
import os
import re
import subprocess
import tempfile
import unicodedata
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import soundfile as sf

from . import audio

ROOT = Path(__file__).resolve().parents[1]
REPO = ROOT.parents[1]
VENDOR_SPEECH = REPO / "Vendor" / "Speech"
DOWNLOADS = ROOT / "data" / "downloads"


def fold(text: str) -> str:
    text = unicodedata.normalize("NFD", text.lower())
    return "".join(c for c in text if c.isalpha() or c == " ")


WAKE_STEMS = ("arvis", "arbis", "jarvis")


def _is_wake_token(token: str) -> bool:
    folded = fold(token).strip()
    return any(stem in folded for stem in WAKE_STEMS)


@dataclass
class Synthesis:
    samples: np.ndarray
    wake_start: float | None = None
    wake_end: float | None = None


# --- Edge (online) -------------------------------------------------------------------------------------------------

async def edge_voices() -> list[dict]:
    import edge_tts

    voices = await edge_tts.list_voices()
    return [v for v in voices if v["Locale"].startswith(("es-", "en-"))]


async def edge_synthesize(text: str, voice: str, rate: int = 0, pitch: int = 0) -> Synthesis:
    import edge_tts

    communicate = edge_tts.Communicate(text, voice, rate=f"{rate:+d}%", pitch=f"{pitch:+d}Hz", boundary="WordBoundary")
    mp3 = bytearray()
    words: list[tuple[float, float, str]] = []
    async for chunk in communicate.stream():
        if chunk["type"] == "audio":
            mp3 += chunk["data"]
        elif chunk["type"] == "WordBoundary":
            start = chunk["offset"] / 1e7
            words.append((start, start + chunk["duration"] / 1e7, chunk["text"]))
    data, rate_hz = sf.read(io.BytesIO(bytes(mp3)), dtype="float32", always_2d=True)
    samples = audio.resample(data.mean(axis=1), rate_hz)
    wake = [(s, e) for s, e, w in words if _is_wake_token(w)]
    if wake:
        # "Hey Jarvis": the wake phrase starts at "hey" when it comes right before the name.
        start, end = wake[0]
        index = next(i for i, (_, _, w) in enumerate(words) if _is_wake_token(w))
        if index > 0 and fold(words[index - 1][2]).strip() in {"hey", "oye", "ey", "okay", "ok"}:
            start = words[index - 1][0]
        return Synthesis(samples, start, end)
    return Synthesis(samples)


# --- macOS say (local) ---------------------------------------------------------------------------------------------

def say_voices() -> list[tuple[str, str]]:
    """(name, locale) of the installed English and Spanish voices, without duplicates."""
    out = subprocess.run(["say", "-v", "?"], capture_output=True, text=True, check=True).stdout
    seen: set[str] = set()
    voices = []
    for line in out.splitlines():
        match = re.match(r"^(.+?)\s+([a-z]{2}_[A-Z]{2})\s+#", line)
        if not match:
            continue
        name, locale = match.group(1).strip(), match.group(2)
        if not locale.startswith(("en_", "es_")) or name in seen:
            continue
        seen.add(name)
        voices.append((name, locale))
    return voices


def say_synthesize(text: str, voice: str, rate_wpm: int = 185) -> Synthesis:
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "out.wav"
        subprocess.run(
            ["say", "-v", voice, "-r", str(rate_wpm), "--file-format=WAVE", "--data-format=LEI16@16000", "-o", str(path), text],
            check=True, capture_output=True, timeout=60,
        )
        samples = audio.load(path)
    return Synthesis(samples)


# --- sherpa-onnx (Kokoro, Piper) -----------------------------------------------------------------------------------

_TTS_CACHE: dict[str, object] = {}


def _kokoro():
    import sherpa_onnx

    if "kokoro" not in _TTS_CACHE:
        d = VENDOR_SPEECH / "kokoro-multi-lang-v1_0"
        config = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                kokoro=sherpa_onnx.OfflineTtsKokoroModelConfig(
                    model=str(d / "model.int8.onnx"), voices=str(d / "voices.bin"), tokens=str(d / "tokens.txt"),
                    data_dir=str(d / "espeak-ng-data"), lexicon=f"{d / 'lexicon-us-en.txt'}",
                ),
                num_threads=2,
            ),
        )
        _TTS_CACHE["kokoro"] = sherpa_onnx.OfflineTts(config)
    return _TTS_CACHE["kokoro"]


# Kokoro v1.0 multi-lang speaker ids: the order of the model's `speaker_names` (as in Sources/SherpaOnnxSpeech/KokoroVoices.swift).
_KOKORO_NAMES = [
    "af_alloy", "af_aoede", "af_bella", "af_heart", "af_jessica", "af_kore", "af_nicole", "af_nova", "af_river", "af_sarah", "af_sky",
    "am_adam", "am_echo", "am_eric", "am_fenrir", "am_liam", "am_michael", "am_onyx", "am_puck", "am_santa",
    "bf_alice", "bf_emma", "bf_isabella", "bf_lily", "bm_daniel", "bm_fable", "bm_george", "bm_lewis",
    "ef_dora", "em_alex", "ff_siwis", "hf_alpha", "hf_beta", "hm_omega", "hm_psi", "if_sara", "im_nicola",
    "jf_alpha", "jf_gongitsune", "jf_nezumi", "jf_tebukuro", "jm_kumo", "pf_dora", "pm_alex", "pm_santa",
    "zf_xiaobei", "zf_xiaoni", "zf_xiaoxiao", "zf_xiaoyi", "zm_yunjian", "zm_yunxi", "zm_yunxia", "zm_yunyang", "em_santa",
]
KOKORO_SPEAKERS = {name: index for index, name in enumerate(_KOKORO_NAMES) if name[0] in "abe"}


def kokoro_synthesize(text: str, voice: str, speed: float = 1.0) -> Synthesis:


    import sherpa_onnx

    tts = _kokoro()
    config = sherpa_onnx.GenerationConfig()
    config.sid = KOKORO_SPEAKERS[voice]
    config.speed = speed
    if voice[0] == "e":
        config.extra = {"lang": "es"}
    elif voice[0] == "b":
        config.extra = {"lang": "en-gb-x-rp"}
    generated = tts.generate(text, config)
    samples = audio.resample(np.asarray(generated.samples, dtype=np.float32), generated.sample_rate)
    return Synthesis(samples)


PIPER_MODELS = {
    # name: (directory, model file, speakers, language)
    "es_ES-miro-high": (VENDOR_SPEECH / "piper-es_ES-miro-high", "model.onnx", 1, "es"),
    "es_ES-sharvard-medium": (DOWNLOADS / "piper" / "vits-piper-es_ES-sharvard-medium", "es_ES-sharvard-medium.onnx", 2, "es"),
    "es_ES-davefx-medium": (DOWNLOADS / "piper" / "vits-piper-es_ES-davefx-medium", "es_ES-davefx-medium.onnx", 1, "es"),
    "es_ES-carlfm-x_low": (DOWNLOADS / "piper" / "vits-piper-es_ES-carlfm-x_low", "es_ES-carlfm-x_low.onnx", 1, "es"),
    "es_MX-ald-medium": (DOWNLOADS / "piper" / "vits-piper-es_MX-ald-medium", "es_MX-ald-medium.onnx", 1, "es"),
    "es_AR-daniela-high": (DOWNLOADS / "piper" / "vits-piper-es_AR-daniela-high", "es_AR-daniela-high.onnx", 1, "es"),
    "en_US-libritts_r-medium": (DOWNLOADS / "piper" / "vits-piper-en_US-libritts_r-medium", "en_US-libritts_r-medium.onnx", 904, "en"),
    "en_GB-vctk-medium": (DOWNLOADS / "piper" / "vits-piper-en_GB-vctk-medium", "en_GB-vctk-medium.onnx", 109, "en"),
}


def piper_available() -> dict[str, tuple]:
    return {k: v for k, v in PIPER_MODELS.items() if (v[0] / v[1]).exists()}


def _piper(name: str):
    import sherpa_onnx

    if name not in _TTS_CACHE:
        directory, model, _, _ = PIPER_MODELS[name]
        data_dir = directory / "espeak-ng-data"
        if not data_dir.exists():
            data_dir = VENDOR_SPEECH / "kokoro-multi-lang-v1_0" / "espeak-ng-data"
        config = sherpa_onnx.OfflineTtsConfig(
            model=sherpa_onnx.OfflineTtsModelConfig(
                vits=sherpa_onnx.OfflineTtsVitsModelConfig(
                    model=str(directory / model), tokens=str(directory / "tokens.txt"), data_dir=str(data_dir),
                ),
                num_threads=2,
            ),
        )
        _TTS_CACHE[name] = sherpa_onnx.OfflineTts(config)
    return _TTS_CACHE[name]


def piper_synthesize(text: str, model: str, speaker: int = 0, speed: float = 1.0) -> Synthesis:
    tts = _piper(model)
    generated = tts.generate(text, sid=speaker, speed=speed)
    samples = audio.resample(np.asarray(generated.samples, dtype=np.float32), generated.sample_rate)
    return Synthesis(samples)


def splice(wake: np.ndarray, command: np.ndarray | None, gap: float) -> Synthesis:
    """The wake phrase followed by the command after `gap` seconds (0 = one breath). Silence around each is trimmed."""
    wake, _ = audio.trim_silence(wake)
    if command is None:
        return Synthesis(wake.astype(np.float32), 0.0, wake.size / audio.RATE)
    command, _ = audio.trim_silence(command)
    joined = np.concatenate([wake, np.zeros(int(gap * audio.RATE), np.float32), command]).astype(np.float32)
    return Synthesis(joined, 0.0, wake.size / audio.RATE)


def env_threads() -> int:
    return max(1, (os.cpu_count() or 4) - 2)
