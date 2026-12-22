# PersonaPlex and speech-to-speech models on this Mac

December 2026. Question: can a full-duplex speech-to-speech model (NVIDIA PersonaPlex, or the Kyutai Moshi it is built
on) replace or sit next to Friday's voice pipeline on an Apple-Silicon Mac, in Spanish and English, with Friday's tools?

Short answer: **not today.** PersonaPlex now runs here (speech-swift, MLX, measured on 22 December 2026): in English it
answers on topic, in its own voice, within 0.55–0.7 s, and the 4-bit weights keep up with real time for the first
20–40 seconds of a session. But it **never answered a Spanish question in Spanish** (0 of 7), it has no tool calling,
and over a three-minute conversation each step slows from ≈ 70 ms to 110–160 ms, so it falls a minute or more behind
on this Mac as it is normally used. Moshi, measured earlier, is slower and also ignores Spanish. Friday therefore keeps
its own pipeline, made full duplex with PersonaPlex's ideas (docs/REALTIME_CONVERSATION.md), behind a provider contract
a future model can plug into (`RealtimeConversationProvider`, `Sources/FridayAssistant/ConversationProvider.swift`).

Hardware: MacBook Pro M2 Max, 64 GB unified memory, macOS 27.2.1.

## What PersonaPlex is

* A fine-tune of Kyutai's Moshi (7B, `kyutai/moshiko-pytorch-bf16`), released by NVIDIA ADLR as
  `nvidia/personaplex-7b-v1`. The model card lists **English only** (`language: [en]`).
* Moshi's architecture: the Mimi codec turns 24 kHz audio into tokens at 12.5 Hz (one frame every 80 ms); a 7B temporal
  transformer models the user's and the assistant's audio streams plus the assistant's text ("inner monologue") at the
  same time, which is what makes it full duplex — it listens while it speaks and can be interrupted by construction.
  A small depformer then predicts the 16 audio codebooks of each frame one after another.
* What PersonaPlex adds: personas (a text prompt for role and an audio prompt for the voice, 18 voices) and training
  for natural turn-taking, backchannels ("mm-hm") and interruptions.
* Context: 3 000 frames (240 s) in the configuration the MLX port ships; NVIDIA's README describes a sliding window and
  a `--pin-system-prompt` option that keeps the persona prompt in it, so the conversation itself slides out.
* No tool calling, no function-call output: the text stream is the words it says.
* Licences: code MIT; NVIDIA's weights under the NVIDIA Open Model License, **gated** (each user accepts it on Hugging
  Face; Friday never accepts terms for the user). The MLX conversions used here, `aufklarer/PersonaPlex-7B-MLX-4bit`
  and `-8bit`, are published under CC-BY-NC-4.0 and are not gated. Non-commercial: fine for a personal assistant, not
  for anything sold.
* Reference hardware: NVIDIA GPUs (A100/H100 class). No MPS or MLX path in the official repository.

## Apple-Silicon routes

| Route | What exists | Result here |
|---|---|---|
| Official PyTorch on MPS | No MPS support in `NVIDIA/personaplex`; CUDA kernels and `torch.compile` paths | Not attempted: gated weights (the user's licence acceptance) and no MPS path to measure |
| MLX port of PersonaPlex | `soniqo/speech-swift` (Swift/MLX, Apache-2.0) with `aufklarer/PersonaPlex-7B-MLX-4bit` (5.4 GB) and `-8bit` (9.1 GB); also `Acelogic/personaplex-mlx` (MIT, Python) | **Measured** (below), both quantisations |
| MLX Moshi (the base model) | `kyutai/moshiko-mlx-q4` with `moshi_mlx` | **Measured** (below): slower than real time, English only |
| Quantisation | INT8 / INT4 MLX exports exist for both | Measured. Unlike the card's claim (INT8 112 ms, INT4 158 ms per step), INT4 was the faster one here; its English was a little less coherent |
| Hybrid (Friday's pipeline with PersonaPlex's behaviour) | — | **Adopted**: full duplex, echo cancellation, adaptive end of turn, pause/resume on barge-in, backchannels kept short (docs/REALTIME_CONVERSATION.md) |

## Measurement: PersonaPlex on MLX (22 December 2026)

**Setup.** speech-swift at `e2fbb6d` (13 Dec 2026), release build, MLX's Metal library compiled with Apple's Metal
Toolchain. The benchmark is `Tools/SpeechToSpeech/PersonaPlexBench` (pinned to that revision): it reads WAV files and
writes WAV files, and never plays audio or opens a microphone. Voice `NATF2`; persona prompt "You are Friday, a calm,
helpful personal assistant. Answer briefly." Two modes:

* **Whole clip** (`respond`): the question in, a reply of up to 10 s out; reports generation time per step.
* **Live** (`respondRealtime`): the audio is written into the model's ring buffer 80 ms at a time at wall-clock pace,
  as a microphone would; each produced frame is timed. *Step* = time between frames (pure compute; the budget is
  80 ms); *lag* = how far behind real time the output is by the end.

Inputs: short questions read by macOS voices (Samantha, en-US; Mónica, es-ES) — "What's the weather usually like in
Barcelona in May?", "Can you tell me a quick tip for sleeping better?" and their Spanish versions (2.1–2.8 s); the two
16–17 s Barcelona requests of the Moshi run; and a 161 s session of eight of these, separated by 14 s silences.
Replies were judged from a Whisper large-v3-turbo transcription of the **audio** PersonaPlex produced.

**The Mac was not idle**, and this is deliberate: these numbers are the brief's "while other AI models run" case. During
every run the user's own work was also running — an MLX image server (≈ 26 GB), ComfyUI (≈ 7.5 GB), a vision service
(≈ 3.4 GB) and a headless-browser video render — with 16 of 17 GB of swap in use and the GPU 41–72 % busy before
PersonaPlex started. An idle Mac would do better; that was not measured (those processes were not Friday's to stop).

### Whole clip

| Weights | Generation per step | Real-time factor (total ÷ reply length) | Memory (process) | Load / warm-up |
|---|---|---|---|---|
| INT8 | 85.9–93.8 ms | 1.09–1.19 | 12.5–14.7 GB | 2.9–6.1 s / 0.2–1.2 s |
| INT4 | 60.0–65.3 ms | 0.77–0.83 | 9.2–9.3 GB (peak 11.4) | — |

### Live, short questions (a new session for each)

| Weights | Clip | Step p50 | p90 | p99 | Real-time factor | Behind by the end | Memory |
|---|---|---|---|---|---|---|---|
| INT8 | English, 2.8 s | 88 ms | 143 | 236 | 1.10 | 2.7 s | 12.2 GB |
| INT8 | Spanish, 2.1 s | 91 ms | 116 | 163 | 1.14 | 2.2 s | 12.2 GB |
| INT8 | English, 16.6 s | 96 ms | 145 | 309 | 1.21 | 9.2 s | 12.5 GB |
| INT8 | Spanish, 17.2 s | 74 ms | 82 | 98 | 0.92 | 0 | 12.5 GB |
| INT4 | English, 2.8 s (two runs) | 67 / 82 ms | 83 / 127 | 102 / 157 | 0.84 / 1.02 | 0 / 1.1 s | 8.3 GB |
| INT4 | English sleep tip, 2.5 s | 82 ms | 149 | 196 | 1.03 | 1.7 s | 8.3 GB |
| INT4 | Spanish, 2.1 s (two runs) | 71 / 75 ms | 92 / 102 | 127 / 134 | 0.88 / 0.93 | 0 / 0 | 8.3 GB |
| INT4 | Spanish sleep tip, 2.4 s | 62 ms | 67 | 74 | 0.77 | 0 | 8.3 GB |
| INT4 | English, 16.6 s | 75 ms | 96 | 142 | 0.93 | 0 | 8.5 GB |

* Voice and persona prompt before the first frame: 0.25–0.83 s. GPU ("Device Utilization") 67–70 % on average during
  a run, up to 84 %; CPU ≈ 0.9–1.0 of one core (loading included).
* Start of the reply after an English question ends (INT4, runs that kept up): **0.55 s and 0.70 s**.

### Live, a three-minute conversation

| | INT8 (run past the 3 000-frame context, 251 s) | INT4 | INT4 with a 20 s window (experiment) |
|---|---|---|---|
| Step p50, first quarter → last quarter | 141 → 187 ms | 77 → 158 ms | 76 → 108 ms |
| Step p50 overall / real-time factor | 161 ms / 2.0 | 111 ms / 1.39 | 103 ms / 1.29 |
| Behind real time by the end | 294 s | 81 s | 56 s |
| Peak memory | 18.2 GB | 11.4 GB | 8.9 GB |
| GPU, mean | 65 % | 78 % | 76 % |
| CPU (user + system ÷ wall time) | 0.88 cores | 0.88 cores | 0.75 cores |

INT4 step time per 20 s of conversation: 69, 97, 98, 107, 108, 132, 146, 161, 160 ms. With the window: 88, 72, 101,
101, 113, 107, 105, 112, 110 ms. The model ran past its context without crashing, but by then it was answering speech
from minutes earlier.

### What it said

* **English: on topic in 7 of 8 short replies**, natural and brief, e.g. "In May, Barcelona's weather is warm and sunny.
  You'll get about 20 degrees Celsius, maybe a few rainy days…"; "try a short reading exercise before you sleep. Focus
  on your breath…". It took the persona ("Hello, this is Friday"). The 4-bit whole-clip reply contradicted itself
  ("pretty warm… No, not really… pretty rainy").
* **Spanish: 0 of 7 replies in Spanish, none answering the question** (stretching, "the league's still going", the
  Italian Renaissance, hummus, page layouts); two picked up a place name (Barcelona, La Rambla) and talked about it in
  English. PersonaPlex does not understand Spanish, as its card says.
* **Long conversation:** the first answer is right; once it falls behind it drifts ("highs around 90 to 100", "thank
  you for calling") and stops answering the later questions.

### What the measurement found in speech-swift

These are properties of the port, not of PersonaPlex, and each is small enough to fix upstream:

1. **The voice is read from the library's own cache folder** (`QWEN3_CACHE_DIR/qwen3-speech/models/<repo>/voices`),
   not from the `cacheDir:` given to `fromPretrained`. With the weights elsewhere it silently runs with no voice prompt
   and speaks word salad ("thoughts Baker discount parking…") — this happened on the first runs here; the benchmark's
   instructions below avoid it.
2. **The temporal transformer's memory grows without limit.** It uses `KVCacheSimple`, which concatenates (copying the
   whole cache every step), and the compiled step attends to everything, even past the 3 000-frame context. The
   library's own `RingKVCache` is not used. This is why each step gets slower as the conversation goes on.
3. **Mimi's caches also grow**: its transformer attends only to the last 250 frames but keeps all of them.
4. **The live loop reads the microphone buffer without waiting**: running ahead of real time it reads silence in the
   middle of the user's speech; running behind, the demo's 5 s buffer overflows and drops audio.

The window experiment (`Tools/SpeechToSpeech/PersonaPlexBench/sliding-window.patch`, `PP_WINDOW` frames kept plus
`PP_PIN` frames of voice and persona prompt) shows item 2 matters — the per-step cost stops climbing, memory falls by
2.5 GB — but under this load the cost settles at ≈ 105 ms, still above the 80 ms budget.

## Measurement: Moshi on MLX (INT4)

`bench_moshi.py` streams a 16–17 s recording through the model frame by frame — Mimi encode, one LM step, Mimi decode —
exactly what a live session does, and times every 80 ms frame (first 10 frames excluded as warm-up). Two runs; inputs:
an English and a Spanish request about Barcelona read by a TTS voice. No other heavy job ran.

| Run / input | Frames | Step p50 | p90 | p99 | Worst | Real-time factor (p50 ÷ 80 ms) | Peak memory | First text |
|---|---|---|---|---|---|---|---|---|
| 1 · English | 206 | 131 ms | 216 | 398 | 470 | 1.64 | 4.98 GB | 0.56 s |
| 1 · Spanish | 215 | 83 ms | 116 | 280 | 561 | 1.04 | 5.20 GB | — (no words) |
| 2 · Spanish | 215 | 103 ms | 199 | 299 | 341 | 1.29 | 4.98 GB | 0.48 s |
| 2 · English | 206 | 101 ms | 124 | 172 | 247 | 1.26 | 5.20 GB | 4.16 s |
| 2 · English (again) | 206 | 100 ms | 119 | 150 | 175 | 1.25 | 5.35 GB | 0.16 s |

* Load 0.5–1.3 s, warm-up 1.0–2.6 s. GPU rose to 82–84 % during a run and stayed there.
* **Slower than real time on every run.** **Spanish fails**: no words in run 1 and an unrelated English reply in run 2
  ("I'm not from Greece…"). English replies were on topic but rambling.

## Decision

| Requirement (from the brief) | Moshi INT4 | PersonaPlex INT4 | PersonaPlex INT8 | Friday's pipeline (Dec 2026) |
|---|---|---|---|---|
| Faster than real time | No (RTF 1.25–1.64) | Short exchanges only: 62–82 ms in the first 20–40 s, 110–160 ms later | No (88–96 ms short, 160 ms in a conversation) | Yes (each model runs once per turn) |
| Spanish (Spain) | No | No (0 of 7) | No | Yes: Apple + Whisper recognition, neural/Piper/Kokoro voices |
| Tools, typed and verified | No | No | No | Yes: FridayPlanner + ActionEngine |
| Full duplex, barge-in | Yes (by construction) | Yes, trained for it | Yes | Yes: echo-cancelled listening while speaking |
| Memory during a session | ≈ 5 GB | 8.3–11.4 GB | 12–18 GB | see docs/PERFORMANCE.md |
| Idle cost | GPU busy while a session is open | GPU 67–78 % while open | Same | Wake word only (docs/PERFORMANCE.md) |
| Licence | CC-BY-4.0 | CC-BY-NC-4.0 (NVIDIA Open Model License upstream) | Same | — |

**PersonaPlex is not integrated as a conversation provider.** It fails the provider contract's rules for this user: it
cannot be offered for Spanish sessions, it cannot carry a conversation in real time on this Mac while the user's other
models run, and it cannot act — Friday would hold its voice for every request that needs a tool. An English-only
small-talk mode that falls behind after half a minute would add MLX, speech-swift and a Metal build step to the app
for little use. What would change the decision, and how to check it again:

* a full-duplex model that speaks Spanish (none measured so far), or
* speech-swift with bounded caches (items 2 and 3 above) keeping the step under 80 ms for a whole conversation — re-run
  the three-minute session below and compare the last quarter with 80 ms.

What Friday took from PersonaPlex instead:

* **Listening and speaking at once**, with the user's voice separated from Friday's (macOS voice processing, the
  reference signal being Friday's own output) — docs/AUDIO_PIPELINE.md.
* **Turn-taking that reads the voice, not only the silence** — Smart Turn v3.2, a small open model of the same idea,
  plus Spanish and English word cues ("para el…", "a ver…").
* **Interruptions as conversation**: talking over Friday pauses it; "sí"/"vale" (a backchannel) lets it go on;
  "espera" holds; a correction becomes the next turn and changes the running task.
* **The context problem, solved outside the model**: PersonaPlex's cost and memory grow with the conversation; Friday
  keeps the conversation in a bounded digest plus FridayMemory, so a restart or a long call loses nothing relevant.

## Plugging in a speech-to-speech model later

`RealtimeConversationProvider` (and its `RealtimeConversationSession`) is the seam. A provider declares what it really
does (`ConversationCapabilities`: full duplex, own voice, tool calling, languages, backchannels, local, context window),
receives Friday's 16 kHz echo-cancelled audio, and reports turns as events. Friday keeps control of everything that is
not small talk: when a turn needs an action, the provider's voice is held (`holdSpeech(true)`) so it cannot claim a
result, the planner runs the tools, and the verified answer is spoken through the provider (`say`). A model that ignores
the hold or cannot speak Spanish is not offered for Spanish sessions. Settings ▸ Voice ▸ Conversation engine lists what
is registered; today that is only Friday's own pipeline.

## Re-running the measurements

Moshi: `uv run --python 3.12 --with moshi_mlx python Tools/SpeechToSpeech/bench_moshi.py kyutai/moshiko-mlx-q4 en.wav es.wav`
(24 kHz mono inputs).

PersonaPlex (≈ 15 GB of disk for both weight sets, ≈ 2 GB for the build):

```bash
xcodebuild -downloadComponent MetalToolchain        # once, if `xcrun metal` reports it missing
cd Tools/SpeechToSpeech/PersonaPlexBench
swift build -c release --disable-sandbox --product ppbench
.build/checkouts/speech-swift/scripts/build_mlx_metallib.sh release   # with BUILD_DIR=$PWD/.build
# speech-swift reads the voices from QWEN3_CACHE_DIR/qwen3-speech/models/aufklarer/<repo>: put (or link, file by
# file) the downloaded weights there and pass the same folder as MODEL_DIR.
QWEN3_CACHE_DIR=<cache> .build/release/ppbench <cache>/qwen3-speech/models/aufklarer/PersonaPlex-7B-MLX-4bit \
  realtime <out-dir> "You are Friday, a calm, helpful personal assistant. Answer briefly." question.wav
```

`offline` instead of `realtime` gives the whole-clip mode; `PP_VOICE` picks a voice, `PP_TAIL_S` the silence after the
clip. The sliding window needs `sliding-window.patch` applied to the speech-swift checkout, then `PP_WINDOW=250
PP_PIN=83`.
