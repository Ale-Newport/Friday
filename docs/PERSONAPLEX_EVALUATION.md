# PersonaPlex and speech-to-speech models on this Mac

December 2026. Question: can a full-duplex speech-to-speech model (NVIDIA PersonaPlex, or the Kyutai Moshi it is built
on) replace or sit next to Friday's voice pipeline on an Apple-Silicon Mac, in Spanish and English, with Friday's tools?

Short answer: **not today.** The one model of the family that ran here is slower than real time, ignores Spanish and has
no tool calling. PersonaPlex itself is English-only, has no tool calling either, and its Apple-Silicon ports are, by
their own account, slower than the 80 ms per frame that real time needs. Friday therefore keeps its own pipeline, made
full duplex with PersonaPlex's ideas (docs/REALTIME_CONVERSATION.md), behind a provider contract a future model can
plug into (`RealtimeConversationProvider`, `Sources/FridayAssistant/ConversationProvider.swift`).

Hardware: MacBook Pro M2 Max, 64 GB unified memory, macOS 27.2.1. No other heavy job ran during the Moshi runs.

## What PersonaPlex is

* A fine-tune of Kyutai's Moshi (7B, `kyutai/moshiko-pytorch-bf16`), released by NVIDIA ADLR as
  `nvidia/personaplex-7b-v1`. The model card lists **English only** (`language: [en]`).
* Moshi's architecture: the Mimi codec turns 24 kHz audio into tokens at 12.5 Hz (one frame every 80 ms); a 7B temporal
  transformer models the user's and the assistant's audio streams plus the assistant's text ("inner monologue") at the
  same time, which is what makes it full duplex — it listens while it speaks and can be interrupted by construction.
* What PersonaPlex adds: personas (a text prompt for role and an audio prompt for the voice, 18 voices) and training
  for natural turn-taking, backchannels ("mm-hm") and interruptions.
* Context: 2 048 frames (≈ 164 s) with a sliding window; the README's `--pin-system-prompt` keeps the persona prompt in
  the window, but the conversation itself slides out. A session open for ten minutes does not remember the first eight.
* No tool calling, no function-call output: the text stream is the words it says.
* Licences: code MIT; weights under the NVIDIA Open Model License, **gated** (each user accepts it on Hugging Face).
  Friday never accepts terms for the user, so it cannot download the official weights on its own.
* Reference hardware: NVIDIA GPUs (A100/H100 class; a `--cpu-offload` flag for smaller cards). No MPS or MLX path in
  the official repository.

## Apple-Silicon routes

| Route | What exists | Result here |
|---|---|---|
| Official PyTorch on MPS | No MPS support in `NVIDIA/personaplex`; CUDA kernels and `torch.compile` paths | Not attempted: gated weights (user's licence acceptance needed) and no MPS path to measure |
| MLX port of PersonaPlex | `aufklarer/PersonaPlex-7B-MLX-4bit` and `-8bit` (CC-BY-NC-4.0), run by `soniqo/speech-swift` (Swift/MLX, Apache-2.0); also `Acelogic/personaplex-mlx` (MIT) | 4-bit weights downloaded (≈ 4.9 GB, 18 voices). **Not run**: speech-swift was not built here (see below). The card itself says 4-bit output is garbled and recommends 8-bit at **112 ms per step** (158 ms for 4-bit) — their figure, not measured here — both above the 80 ms a real-time frame allows |
| MLX Moshi (the base model) | `kyutai/moshiko-mlx-q4` with `moshi_mlx` | **Measured** (below): slower than real time, English only |
| Quantisation | INT8 / INT4 MLX exports exist for both | INT4 measured for Moshi; the PersonaPlex card reports INT4 breaks its output |
| Hybrid (Friday's pipeline with PersonaPlex's behaviour) | — | **Adopted**: full duplex, echo cancellation, adaptive end of turn, pause/resume on barge-in, backchannels kept short (docs/REALTIME_CONVERSATION.md) |

Building speech-swift (a large Swift/MLX package from a third party) was stopped by this session's safety checks before
it ran; it was not worked around. Running PersonaPlex here needs the user to approve that build (and, for the official
weights, to accept NVIDIA's licence on Hugging Face). Nothing below depends on it.

## Measurement: Moshi on MLX (INT4)

`bench_moshi.py` streams a 16–17 s recording through the model frame by frame — Mimi encode, one LM step, Mimi decode —
exactly what a live session does, and times every 80 ms frame (first 10 frames excluded as warm-up). Two runs; inputs:
an English and a Spanish request about Barcelona read by a TTS voice.

| Run / input | Frames | Step p50 | p90 | p99 | Worst | Real-time factor (p50 ÷ 80 ms) | Peak memory | First text |
|---|---|---|---|---|---|---|---|---|
| 1 · English | 206 | 131 ms | 216 | 398 | 470 | 1.64 | 4.98 GB | 0.56 s |
| 1 · Spanish | 215 | 83 ms | 116 | 280 | 561 | 1.04 | 5.20 GB | — (no words) |
| 2 · Spanish | 215 | 103 ms | 199 | 299 | 341 | 1.29 | 4.98 GB | 0.48 s |
| 2 · English | 206 | 101 ms | 124 | 172 | 247 | 1.26 | 5.20 GB | 4.16 s |
| 2 · English (again) | 206 | 100 ms | 119 | 150 | 175 | 1.25 | 5.35 GB | 0.16 s |

* Load 0.5–1.3 s, warm-up 1.0–2.6 s. GPU ("Device Utilization") rose to 82–84 % during a run and stayed there:
  a model of this size occupies the GPU the whole time a session is open.
* **Slower than real time on every run** (RTF 1.04–1.64 at the median, worse in the tail). A live session would fall
  behind by 2–5 s per minute or drop frames, which Moshi does not tolerate (its audio stream is causal).
* **Spanish fails.** Spanish input produced no words in run 1 and an unrelated English reply in run 2 ("I'm not from
  Greece…"). English replies were on topic but rambling ("Yeah, yeah, that's right, that' right…").
* Energy was not measured separately: a GPU held at > 80 % is well above what Friday's pipeline uses between turns
  (≈ 0 % GPU; its models run for a few hundred milliseconds per turn).

## Decision

| Requirement (from the brief) | Moshi INT4 (measured) | PersonaPlex (documented) | Friday's pipeline (Dec 2026) |
|---|---|---|---|
| Faster than real time | No (RTF 1.25–1.64) | No on Apple Silicon (112 ms/frame, card) | Yes (each model runs once per turn) |
| Spanish (Spain) | No | No (English only) | Yes: Apple + Whisper recognition, neural/Piper/Kokoro voices |
| Tools, typed and verified | No | No | Yes: FridayPlanner + ActionEngine |
| Full duplex, barge-in | Yes (by construction) | Yes, trained for it | Yes: echo-cancelled listening while speaking |
| Idle cost | GPU busy while a session is open | Same | Wake word only (docs/PERFORMANCE.md) |
| Runs offline, no gated licence | Yes (CC-BY-4.0) | Licence acceptance per user | Yes |

What Friday took from PersonaPlex instead:

* **Listening and speaking at once**, with the user's voice separated from Friday's (macOS voice processing, the
  reference signal being Friday's own output) — docs/AUDIO_PIPELINE.md.
* **Turn-taking that reads the voice, not only the silence** — Smart Turn v3.2, a small open model of the same idea,
  plus Spanish and English word cues ("para el…", "a ver…").
* **Interruptions as conversation**: talking over Friday pauses it; "sí"/"vale" (a backchannel) lets it go on;
  "espera" holds; a correction becomes the next turn and changes the running task.
* **The context problem, solved outside the model**: PersonaPlex forgets after ≈ 164 s; Friday keeps the conversation
  in a bounded digest plus FridayMemory, so a restart or a long call loses nothing relevant.

## Plugging in a speech-to-speech model later

`RealtimeConversationProvider` (and its `RealtimeConversationSession`) is the seam. A provider declares what it really
does (`ConversationCapabilities`: full duplex, own voice, tool calling, languages, backchannels, local, context window),
receives Friday's 16 kHz echo-cancelled audio, and reports turns as events. Friday keeps control of everything that is
not small talk: when a turn needs an action, the provider's voice is held (`holdSpeech(true)`) so it cannot claim a
result, the planner runs the tools, and the verified answer is spoken through the provider (`say`). A model that ignores
the hold or cannot speak Spanish is not offered for Spanish sessions. Settings ▸ Voice ▸ Conversation engine lists what
is registered; today that is only Friday's own pipeline.

To re-run the measurement: `uv run --python 3.12 --with moshi_mlx python Tools/SpeechToSpeech/bench_moshi.py kyutai/moshiko-mlx-q4 en.wav es.wav`
(24 kHz mono inputs). For PersonaPlex, build speech-swift and use its `personaplex` command with the 8-bit weights,
then compare its per-frame time with the 80 ms budget.
