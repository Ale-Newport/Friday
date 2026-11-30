# Voice test results — 30 November 2026

Everything below was measured on this Mac (MacBook Pro M2 Max, 64 GB, macOS 27.2.1, built-in microphone and speakers,
iPhone microphone available but not used). Details and methods: docs/WAKE_WORD_BENCHMARK.md, docs/VOICE_LATENCY.md,
docs/VOICE_PERSONALIZATION.md, docs/AUDIO_VOLUME_CONTROL.md. Nothing here is a projection.

**Not measured, because it needs you**: your own voice. No recordings of you existed; nothing below claims how well
Friday hears *you*. Run Settings ▸ General ▸ "Entrenar «Jarvis»…" once — its report is that measurement (held-out
recordings heard before/after, false alarms on your talk).

## 1. Wake word

Held-out voices (never in training), 10 acoustic conditions, real speech for false activations. Default sensitivity.

| | sherpa-onnx as shipped | sherpa-onnx at this Mac's setting (1.0) | **Neural "Jarvis" (new default)** |
|---|---|---|---|
| "Jarvis"/"Hey Jarvis" heard, quiet room (1 532 clips) | 73.0 % | 75.6 % | **95.2 %** |
| … quiet speech / loud / far (reverberant) | 63.4 / 73.4 / 13.4 % | 67.9 / 76.1 / 16.8 % | **94.3 / 95.2 / 89.4 %** |
| … whispered / fast / slow | 28.8 / 60.6 / 75.0 % | 36.0 / 66.0 / 77.0 % | **92.0 / 91.2 / 88.7 %** |
| … over music / babble / noise | 59.2 / 37.9 / 52.4 % | 63.8 / 44.7 / 57.0 % | **85.0 / 62.7 / 93.4 %** |
| Spanish jota / "Yarvis" / English J | 43.2 / 28.7 / 94.5 % | 47.9 / 31.2 / 95.3 % | **94.8 / 86.1 / 98.2 %** |
| Unseen synthesiser family (macOS voices) | 49.1 % | 51.6 % | **76.9 %** |
| False activations, 6.35 h real Spanish speech | 12 | 41 | **3** |
| … 6.03 h real English speech | 4 | 15 | **0** |
| … 1.06 h Spanish speech over music / 1 h music / 0.7 h noise | 2 / 0 / 0 | 6 / 0 / 0 | **2 / 0 / 0** |
| … Friday's own replies (85 clips, normal and loud) | 0 | 0 | **0** |
| Detection after the end of the word, median / p95 / p99 | 396 / 602 / 699 ms | 395 / 604 / 699 ms | **42 / 290 / 455 ms** |
| Compute while sound is present (Release, one core) | 1.19 ms per 100 ms (1.2 %) | same | 1.37 ms per 80 ms (1.7 %) |
| Compute in a quiet room | gate closed | gate closed | gate closed: 0 steps reach the networks (test) |

Also measured: openWakeWord "hey jarvis" (38.6 % clean, 2 FA in Spanish speech) and microWakeWord "hey jarvis" (18.7 %,
1 FA) — both need "hey" and do not hear Spanish pronunciations; Picovoice Porcupine needs an account (not measured).

## 2. End-to-end latency (live app, 33 runs per configuration)

| | Before | After |
|---|---|---|
| End of "Jarvis" → listening (median) | ≈ 626 ms (490 detection + 136 check) | **≈ 30 ms** (29 + 1) |
| Wake word detected | 31 / 33 | **33 / 33** (incl. "Jarvis" with the Spanish jota and "Yarvis", in one breath) |
| End of request → endpoint (median) | 802 ms | 787 ms; **510–590 ms** when the quick endpoint applies |
| End of request → first audio, fast-path commands (median) | 1 409 ms | **1 088 ms** |
| First audio → end of speaking (median) | 3 916 ms | **2 501 ms** (shorter replies) |
| Online voice: first audio of a phrase (sidecar, 10 requests) | 0.58 s (whole phrase) | **0.30 s** (streamed) |

The p95 (≈ 4 s) is set by faster-whisper's second opinion (≈ 1.9 s, 8 of 33 runs in both) and the online voice's own
variance; the language-model answer took 3.1–3.7 s to first audio.

## 3. Text-to-speech (`lab.tts_bench`; intelligibility = word error rate of faster-whisper `medium` on the audio)

| Voice | First audio | Real-time factor | WER Spanish / English / mixed | Notes |
|---|---|---|---|---|
| **Online es-ES Álvaro** (Friday's default Spanish) | 0.30 s via the warm pool* | 0.48 | **0.00** / – / 0.07 | most natural; best with English names inside Spanish |
| Online es-ES Elvira | ″ | 0.36 | 0.00 / – / 0.03 | |
| Online es-ES Ximena | ″ | 0.47 | 0.00 / – / 0.03 | |
| Online en-GB Ryan (default English) | ″ | 0.66 | – / 0.08 / – | |
| Online multilingual (Andrew, Ava) | 3.7–14 s, failures | 1.2–4.9 | 0.13 / 0.03 / – | throttled by the service during the test: not usable |
| Piper es_ES miro (offline fallback) | **0.15 s** | **0.05** | 0.09 / – / 0.15 | 20× real time; weaker on English words |
| Piper es_ES sharvard (speaker 1) | 0.16 s | 0.05 | 0.02 / – / 0.06 | the clearest offline Spanish measured |
| Kokoro em_alex / ef_dora | 2.1 s | 0.63 | 0.00 / – / 0.13 | slow for a whole sentence |
| Kokoro af_heart / bm_george | 2.6–2.9 s | 0.75 | – / 0.03 / – | |
| macOS Mónica / Daniel | 0.9 s | 0.29–0.36 | 0.00 / 0.11 / 0.06 | compact voices |

\* The benchmark opened a fresh connection per request (1.1–1.6 s first audio including TLS); Friday keeps two warm
connections, measured at 0.30 s median. Kept: online Spain-Spanish voice first, Piper miro offline, then Kokoro and Apple.
Samples to listen to (A/B): `Tools/WakeWordLab/runs/tts/samples/` (one WAV per voice and sentence).

**Speech style** (unit tests, `SpokenFormattingTests`): "Claro, con mucho gusto. Cuatrocientos ocho." → "Cuatrocientos
ocho."; "17 × 24 = 408 🎉" → "17 por 24 es 408"; "¿Qué hora es?" → "Son las 17:43." (was the full date, ≈ 5 s of
speech); "Abre Calculadora" → "Calculadora abierta." only after the app opened; long answers stop after ≈ 320 characters
with "Te dejo el resto en pantalla" — never questions, warnings or failures.

## 4. Volume

| Starting volume (built-in speakers) | While Friday speaks | After | How verified |
|---|---|---|---|
| 0 %, 5 %, 20 % | 40 % (speech floor) | back to 0 / 5 / 20 % within 0.02 | **real Core Audio device on this Mac** + unit tests |
| 50 %, 100 % | unchanged | unchanged | unit tests |
| muted, slider at 60 % | mute respected (or, if allowed, ≤ 65 %) | muted 60 % | unit tests |
| user moves the volume during speech | their value kept | their value kept | **real device** + unit tests |
| crash / force-quit mid-sentence | — | restored at next launch if untouched | **real device** + unit tests |
| wired headphones / Bluetooth (AirPods) at 0 % | ≤ 35 % / ≤ 38 % (ceilings) | restored | unit tests only (no headphones connected) |
| Bluetooth disconnects mid-sentence | — | the gone device is not touched | unit tests only |

Raising the system volume is **off unless you enable it**; Friday's own loudness levelling (one level for all voices,
limiter at −1 dBFS, click-free joins) and Music/Spotify ducking are on.

## 5. Interruption

* "Jarvis, …" while Friday works or speaks: a second, stricter detector runs over the ring buffer during the turn; a
  detection stops speech and the command and listens from the name on ("para" ends the session, "espera" waits, anything
  else is the new command). Unit-tested (`InterruptionByWakeWordTests`); a reply that itself says the name does not
  interrupt. Friday's own synthesised replies (4 voices), fed to the engine at normal and loud levels, triggered it **0 times in 170 clips** (not played through the speakers).
* "Para", "cállate", "stop" without the name: unchanged (stop watcher).
* **Not tested live**: the interruption through the speakers of this Mac, AirPods or external speakers — `fridayctl
  --voice` can only inject audio while the detector is idle.

## 6. Resources (this Mac)

| | |
|---|---|
| App idle, wake word **off** (Debug build) | 0.07 % of one core |
| App idle, wake word on, this room (Debug build) | 14.4 % (neural) vs 15.6 % (sherpa-onnx): the room is loud enough to keep both engines' gates open; the Debug build's Swift capture path dominates (Release engine cost: 1.2–1.7 %) |
| Memory | 428 MB (neural) vs 439 MB (sherpa-onnx), Debug app RSS incl. speech models |
| Output engine | now stopped after 20 s without speech (it rendered silence continuously before) |

## 7. Automated tests

New suites (all passing): `NeuralEngineTests` (Swift engine = lab scores step for step, one detection per "Hey Jarvis",
quiet room costs nothing, NaN frames, lifecycle, missing files), `NeuralTuningTests`, `PersonalVerifierTests`,
`CalibrationVerdictTests`, `ProfileFileTests`, `OutputVolumeGuardTests` (14 cases), `OutputVolumeHardwareTests` (opt-in,
real device), `SpeechLoudnessTests`, `ProgressiveMP3Tests` (streamed decoding = whole-file decoding, 3 chunk sizes),
`SpokenFormattingTests`, `QuickEndpointTests`, `VoiceSettingsNewOptionsTests`, `InterruptionByWakeWordTests`, updated
`SystemAppNameTests`, and the sidecar's `/api/tts/stream` tests.

Full runs on 30 November 2026 after all changes: `swift test` — **974 Swift Testing tests passed, every XCTest suite
passed (0 failures)**, exit 0 (≈ 18 min on this Mac while it was also busy); the opt-in hardware volume suite passed
separately; sidecar `pytest` — **244 passed**. The app builds (`xcodebuild`, Debug) with the neural models embedded and
signed with the configured identity.
