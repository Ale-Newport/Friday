"""Audio helpers: reading and writing 16 kHz mono clips, levels, and the augmentations the corpus uses.

Every augmentation is deterministic given its `rng`, so a test condition is the same audio on every run.
"""

from __future__ import annotations

import math
from fractions import Fraction
from pathlib import Path

import numpy as np
import soundfile as sf
from scipy import signal

RATE = 16_000


def load(path: str | Path, rate: int = RATE) -> np.ndarray:
    data, source_rate = sf.read(str(path), dtype="float32", always_2d=True)
    mono = data.mean(axis=1)
    return resample(mono, source_rate, rate)


def resample(x: np.ndarray, source: int, target: int = RATE) -> np.ndarray:
    if source == target:
        return x.astype(np.float32, copy=False)
    ratio = Fraction(target, source).limit_denominator(1000)
    return signal.resample_poly(x, ratio.numerator, ratio.denominator).astype(np.float32)


def save(path: str | Path, x: np.ndarray, rate: int = RATE) -> None:
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    sf.write(str(path), np.clip(x, -1, 1), rate, subtype="PCM_16", format="FLAC")


def peak_db(x: np.ndarray) -> float:
    peak = float(np.max(np.abs(x))) if x.size else 0.0
    return 20 * math.log10(peak) if peak > 0 else -120.0


def rms_db(x: np.ndarray) -> float:
    rms = float(np.sqrt(np.mean(np.square(x, dtype=np.float64)))) if x.size else 0.0
    return 20 * math.log10(rms) if rms > 0 else -120.0


def to_peak(x: np.ndarray, db: float) -> np.ndarray:
    peak = float(np.max(np.abs(x))) if x.size else 0.0
    if peak <= 0:
        return x
    return (x * (10 ** (db / 20) / peak)).astype(np.float32)


def trim_silence(x: np.ndarray, threshold_db: float = -45.0, pad: float = 0.03) -> tuple[np.ndarray, int]:
    """Cuts leading/trailing digital silence (relative to the peak). Returns the clip and the samples cut in front."""
    if x.size == 0:
        return x, 0
    peak = float(np.max(np.abs(x)))
    if peak <= 0:
        return x[:0], 0
    loud = np.flatnonzero(np.abs(x) > peak * 10 ** (threshold_db / 20))
    start = max(0, int(loud[0]) - int(pad * RATE))
    end = min(x.size, int(loud[-1]) + int(pad * RATE))
    return x[start:end], start


def speech_end(x: np.ndarray, fraction: float = 0.03) -> float:
    """Seconds at which the voiced part ends (last sample above 3 % of the peak)."""
    peak = float(np.max(np.abs(x))) if x.size else 0.0
    if peak <= 0:
        return 0.0
    loud = np.flatnonzero(np.abs(x) > fraction * peak)
    return float(loud[-1]) / RATE


# --- Noise ---------------------------------------------------------------------------------------------------------

def colored_noise(n: int, rng: np.random.Generator, exponent: float = 1.0, block: int = 1 << 20) -> np.ndarray:
    """1/f^exponent noise (0 white, 1 pink, 2 brown), unit RMS. Long noise is made in ~65 s blocks (one FFT of hours
    of audio would take minutes and gigabytes)."""
    if n > block:
        return np.concatenate([colored_noise(min(block, n - i), rng, exponent, block) for i in range(0, n, block)])
    white = rng.standard_normal(n)
    if exponent == 0:
        out = white
    else:
        spectrum = np.fft.rfft(white)
        freqs = np.fft.rfftfreq(n)
        freqs[0] = freqs[1] if n > 1 else 1
        spectrum /= freqs ** (exponent / 2)
        out = np.fft.irfft(spectrum, n)
    out = out / (np.sqrt(np.mean(out**2)) + 1e-12)
    return out.astype(np.float32)


def room_noise(n: int, rng: np.random.Generator, level_db: float = -65.0) -> np.ndarray:
    """The hiss and hum of a quiet room as a MacBook microphone hears it: pink noise plus a little mains hum."""
    noise = colored_noise(n, rng, 1.0) * 10 ** (level_db / 20)
    t = np.arange(n) / RATE
    hum = 10 ** ((level_db - 8) / 20) * np.sin(2 * np.pi * 50 * t + rng.uniform(0, 6.28))
    return (noise + hum).astype(np.float32)


def mix_at_snr(speech: np.ndarray, background: np.ndarray, snr_db: float, rng: np.random.Generator) -> np.ndarray:
    """Adds `background` (looped/cropped to length) so that speech RMS (over its voiced part) is `snr_db` above it."""
    if background.size == 0:
        return speech
    n = speech.size
    if background.size < n:
        reps = int(math.ceil(n / background.size))
        background = np.tile(background, reps)
    start = int(rng.integers(0, background.size - n + 1))
    bg = background[start:start + n].astype(np.float32)
    voiced = speech[np.abs(speech) > 0.05 * (np.max(np.abs(speech)) + 1e-9)]
    speech_rms = np.sqrt(np.mean(voiced**2)) if voiced.size else np.sqrt(np.mean(speech**2))
    bg_rms = np.sqrt(np.mean(bg**2)) + 1e-12
    gain = speech_rms / bg_rms / 10 ** (snr_db / 20)
    return (speech + gain * bg).astype(np.float32)


# --- Acoustic transformations ---------------------------------------------------------------------------------------

def synthetic_rir(rt60: float, rng: np.random.Generator, direct_ratio_db: float = 0.0) -> np.ndarray:
    """A room impulse response: a direct path plus exponentially decaying noise with the given RT60."""
    length = int(min(1.2, rt60 * 1.2) * RATE)
    t = np.arange(length) / RATE
    decay = np.exp(-6.9 * t / max(rt60, 0.05))
    tail = rng.standard_normal(length) * decay
    # Early reflections are sparser: thin out the first 30 ms.
    early = int(0.03 * RATE)
    tail[:early] *= rng.random(early) < 0.08
    tail /= np.sqrt(np.sum(tail**2)) + 1e-12
    rir = tail * 10 ** (-direct_ratio_db / 20)
    rir[0] += 1.0
    return rir.astype(np.float32)


def reverberate(x: np.ndarray, rt60: float, rng: np.random.Generator, direct_ratio_db: float = 0.0) -> np.ndarray:
    rir = synthetic_rir(rt60, rng, direct_ratio_db)
    out = signal.fftconvolve(x, rir)[: x.size]
    return (out * (np.max(np.abs(x)) / (np.max(np.abs(out)) + 1e-9))).astype(np.float32)


def speed(x: np.ndarray, factor: float) -> np.ndarray:
    """Plays the clip `factor` times faster (pitch moves with it, like a person who speaks faster and higher)."""
    if abs(factor - 1) < 1e-3:
        return x
    ratio = Fraction(1 / factor).limit_denominator(200)
    return signal.resample_poly(x, ratio.numerator, ratio.denominator).astype(np.float32)


def whisperize(x: np.ndarray, rng: np.random.Generator, lifter: int = 28) -> np.ndarray:
    """Whisper-like, pitchless speech: every STFT frame keeps its spectral envelope (cepstrally smoothed, so the
    harmonics of the voice disappear) and gets random phase — the vocal tract without the vocal folds."""
    if x.size < 512:
        return x
    _, _, spec = signal.stft(x, fs=RATE, nperseg=512, noverlap=384)
    magnitude = np.abs(spec) + 1e-9
    cepstrum = np.fft.irfft(np.log(magnitude), axis=0)
    cepstrum[lifter:-lifter or None] = 0.0
    envelope = np.exp(np.fft.rfft(cepstrum, axis=0).real)[: magnitude.shape[0]]
    phase = np.exp(2j * np.pi * rng.random(envelope.shape))
    _, out = signal.istft(envelope * phase, fs=RATE, nperseg=512, noverlap=384)
    out = out[: x.size].astype(np.float32)
    if out.size < x.size:
        out = np.pad(out, (0, x.size - out.size))
    # Whispers are brighter than voiced speech; the caller sets the final level.
    out = signal.lfilter([1, -0.6], [1], out).astype(np.float32)
    out *= (np.max(np.abs(x)) / (np.max(np.abs(out)) + 1e-9))
    return out


def microphone(x: np.ndarray, kind: str) -> np.ndarray:
    """A rough microphone colouring: 'laptop' (high-passed, slight presence), 'headset' (band-limited), 'phone'."""
    if kind == "laptop":
        b, a = signal.butter(2, 120 / (RATE / 2), "highpass")
    elif kind == "headset":
        b, a = signal.butter(2, [200 / (RATE / 2), 7000 / (RATE / 2)], "bandpass")
    elif kind == "phone":
        b, a = signal.butter(4, [300 / (RATE / 2), 3400 / (RATE / 2)], "bandpass")
    else:
        return x
    return signal.lfilter(b, a, x).astype(np.float32)


def pad(x: np.ndarray, before: float, after: float) -> np.ndarray:
    return np.concatenate([np.zeros(int(before * RATE), np.float32), x.astype(np.float32), np.zeros(int(after * RATE), np.float32)])
