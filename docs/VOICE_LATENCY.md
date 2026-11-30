# Voice latency: from "Jarvis" to Friday's first word

Measured live in the running app on this Mac (MacBook Pro M2 Max, macOS 27.2.1, Debug build, built-in speakers) on
30 November 2026, with `Tools/WakeWordLab/lab/e2e.py`. Raw runs: `Tools/WakeWordLab/data/e2e/run-*.jsonl` (git-ignored).

## How it is measured

Eleven recordings with known word timings (synthesised; the end of "Jarvis" and of the request come from the
synthesiser's word boundaries) are played into the app's microphone pipeline with `fridayctl --voice`, which replaces
the microphone samples in real time and reports when it started. The app now records the wall-clock instant of every
stage in its latency report (`LatencyReport.activatedAt … speechDoneAt`), so each interval is exact:

| Interval | From → to |
|---|---|
| detection | end of the word "Jarvis" → activation |
| ready to listen | activation → listening (includes the speech-recognition check of the wake word, when it runs) |
| endpoint | end of the request → the listener decides the user has finished |
| transcript | endpoint → final transcript (includes the faster-whisper second opinion when Apple's recogniser is unsure) |
| **first audio** | **end of the request → first samples handed to the speakers** |

The clips: "¿Qué hora es?", "¿Cuánto es diecisiete por veinticuatro?", "Abre / Cierra Calculadora", "What time is it?",
"Hey Jarvis, ¿qué día es hoy?" (with a 0.5 s pause), "¿Cuál es la capital de Australia?" (a language-model answer), and
four said in one breath with the name pronounced the Spanish way ("Jarvis, ¿qué hora es?", "Yarvis, ¿qué día es hoy?"…).
Three rounds each, 33 runs per configuration, the same build, the same room.

* **Baseline** = Friday as it was: sherpa-onnx at this Mac's sensitivity (1.0), every activation transcribed to verify it,
  0.7 s of silence to end every request, the online voice played after the whole phrase was synthesised.
* **Optimised** = the new defaults: neural engine, the wake-word check only for uncertain detections, quick endpoint for
  complete short commands, streamed online voice, capture margin matched to the engine (0.2 s).

## Results

| | Baseline median | p95 | max | Optimised median | p95 | max |
|---|---|---|---|---|---|---|
| Wake word detected (of 33) | 31 | | | **33** | | |
| detection (end of "Jarvis" → activation) | 490 ms | 655 | 837 | **29 ms** | 188 | 220 |
| ready to listen (activation → listening) | 136 ms | 148 | 156 | **1 ms** | 1 | 1 |
| endpoint (end of request → decision) | 802 ms | 847 | 863 | 787 ms | 857 | 894 |
| … when the quick endpoint applied (8 of 33) | — | | | **≈ 510–590 ms** | | |
| transcript (endpoint → text) | 172 ms | 1 981 | 2 027 | 151 ms | 1 974 | 2 030 |
| **first audio, fast-path commands** (27/24 runs) | 1 409 ms | 2 789 | | **1 088 ms** | 4 097 | |
| first audio, all runs | 1 761 ms | 4 002 | 4 707 | 1 974 ms | 4 754 | 5 382 |
| first audio → end of speaking | 3 916 ms | 6 530 | 6 579 | **2 501 ms** | 4 087 | 5 282 |

So, from the end of the word "Jarvis" to Friday listening: **≈ 626 ms → ≈ 30 ms** (detection 490 → 29 ms, verification
136 → 1 ms). "Jarvis, abre Chrome" in one breath works: the capture starts 0.2 s before the detection, at the end of the
word, so the first word of the request is kept and the name is not (with sherpa's 0.6 s margin, the neural engine's early
detection made the recogniser hear "Jarvis, que horas" and "Service. Cierra calculadora": those transcripts fell off the
fast path and asked for a second opinion; the margin was tuned on that evidence).

What the medians do not show, and why the "all runs" first-audio median did not improve:

* **The second opinion** (faster-whisper in the sidecar, asked when Apple's confidence is < 0.8) costs ≈ 1.9 s; it ran on
  8 of 33 runs in both configurations, mostly on "diecisiete por veinticuatro" (numbers) — that is the p95.
* **Replies that change every minute** ("Son las 17:43.") cannot come from the new phrase cache; the baseline's
  repeated replies ("Abrí Calculadora", read from the cache from the second round) were. The online voice's own response
  time varies between 0.15 s and > 1 s per phrase (Microsoft's service), which dominates uncached first audio.
* **The language-model answer** ("capital de Australia", 3.1–3.7 s to first audio) is model time.

### What each change bought (measured separately)

| Change | Measurement |
|---|---|
| Neural wake-word engine | detection 490 → 29 ms median (end of word → activation, live); in the lab 396 → 42 ms over 2 000 clips |
| Wake-word check only for uncertain detections | 136 ms → 1 ms from activation to listening (the neural engine's detections at the default sensitivity are all "confident"; sherpa reports no score, so it is always checked — as before) |
| Quick endpoint for complete short commands (0.45 s instead of 0.7 s of silence) | 802 → 510–590 ms when it applies ("abre/cierra Calculadora", "¿qué día es hoy?"); it applies only when the partial transcript is already complete at that moment (8 of 33 runs) |
| Streamed online voice (sidecar `/api/tts/stream`, progressive MP3 decoding) | first audio of a phrase over the sidecar's HTTP API: **0.30 s vs 0.58 s** median for the whole phrase (10 alternating requests); direct to the service 0.16–0.30 s vs 0.36–0.84 s |
| Phrase cache (≤ 32 characters, 48 entries) | a repeated short reply plays 3 ms after it is ready (was the full synthesis, 0.3–1.7 s); "¿Sí?", "Un momento.", "¿Perdona?", "Hecho." are synthesised ahead on activation |
| Concise answers to time/date | "¿Qué hora es?" → "Son las 17:43." (was "lunes, 30 de noviembre de 2026, 17:10"): ~1 s of speech instead of ~5 s |
| Output engine stopped after 20 s idle | no change in latency (it restarts in a few ms with the next reply) |

### End-to-end latency targets

| Target | Status |
|---|---|
| Near-instant wake-word detection | met: 29 ms median, 188 ms p95 after the end of the word (live); 42/290 ms in the lab |
| Very short delay before listening | met: 1 ms (the capture is the ring buffer; nothing waits) |
| Sub-second response start for simple local commands | met at the median for cached replies (≈ 0.86–1.0 s from the end of the request); not met when the online voice is slow or the second opinion runs (p95 ≈ 4 s) |
| Fast first spoken response for AI answers | 3.1–3.7 s, dominated by the model; the reply is spoken while it is generated (first clause, then sentences) |
| No unnecessary silence before playback | met: the volume floor and the ducking happen before the first sample, MP3 encoder padding is trimmed, phrases are joined without gaps |

## Where the time goes now, and what was not changed

* **Endpointing** remains the largest fixed cost (≈ 0.8 s from the end of speech for most requests). Shorter silences cut
  people off mid-sentence (Friday's earlier measurements: 0.5 s was too short); the quick endpoint takes the saving only
  when the words already form a complete command.
* **The second opinion** trades ≈ 1.9 s for a correct transcript when Apple's recogniser is unsure (it was added on
  21 November for Spanish numbers). It was left on.
* **Audio output latency** is outside the measurement: ≈ 10–20 ms on the built-in speakers, ≈ 150–250 ms on Bluetooth.
* **Language-model time** (first token) depends on the provider; Friday already streams the reply into speech.

## Reproduce

```bash
cd Tools/WakeWordLab
uv run python -m lab.e2e prepare
uv run python -m lab.e2e configure baseline      # app quit first; Scripts/relaunch-debug.sh after
uv run python -m lab.e2e run --label baseline --repeat 3
uv run python -m lab.e2e configure optimised
uv run python -m lab.e2e run --label optimised --repeat 3
uv run python -m lab.e2e report
uv run python -m lab.e2e restore                 # the user's own settings back
```
