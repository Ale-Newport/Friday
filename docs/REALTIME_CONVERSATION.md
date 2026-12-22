# Real-time conversation

How Friday holds a conversation instead of a question-and-answer exchange: it listens while it talks and works, takes
corrections in the middle of a task, and decides when you have finished speaking from how you speak, not from a fixed
silence. December 2026.

Speech-to-speech models (PersonaPlex, Moshi) were measured first; neither can be Friday's voice (docs/PERSONAPLEX_EVALUATION.md
says why), and PersonaPlex is offered only as an experimental, English-only small-talk voice, off by default (below).
What Friday runs is its own pipeline, rebuilt around their ideas:

```text
                 microphone
                     │
           wake word (2 stages) ─────────────── "Jarvis" also interrupts while Friday speaks
                     │
      full-duplex capture: macOS voice processing during a conversation
      (Friday's own voice removed; docs/AUDIO_PIPELINE.md)
        ┌────────────┼──────────────────────────┐
  speech recognition   turn manager                 barge-in detector
  (Spanish + English   (Smart Turn v3.2 + word      (speech over Friday → pause)
   lanes, partials)     cues + silence)
        └────────────┼──────────────────────────┘
                     │
           Assistant (conversation orchestrator)
           ├─ ConversationTasks: is this turn a correction, a cancel, a status question, a new request?
           ├─ conversation context: 8-turn window + digest of older turns + FridayMemory
           └─ RealtimeConversationProvider (Friday's pipeline by default; a speech-to-speech model can plug in)
                     │
              FridayPlanner ──► ActionEngine ──► typed, validated, verified tools
                     │            (macOS apps, files, system, Obscura browser, memory, routines)
                     ▼
              VoiceReplyStream ──► streamed speech, sentence by sentence (pausable, resumable)
```

## What you can do in the middle of a turn

Full duplex is on by default (Settings ▸ Voice ▸ Conversation). While Friday speaks or works it keeps listening; speech
over it pauses the reply within the interruption threshold, and what you said decides what happens:

| You say | What Friday does |
|---|---|
| "sí", "vale", "ajá", a cough, its own echo | Nothing changes: the paused reply continues where it stopped |
| "espera", "un momento", "wait" | Stops talking and listens; the task keeps its state |
| "sigue", "continúa", "go on" | Resumes the paused reply where it stopped |
| "para", "cállate", "basta", "stop" | Stops everything silently and waits for "Jarvis" again |
| "No, mejor desde Heathrow", "que sean directos", "no, me refería a mañana" | A **correction**: the running task is cancelled and run again with the request merged ("Busca vuelos de Londres a Barcelona para el viernes" + "desde Heathrow"); Friday says "De acuerdo, lo cambio" at once |
| "¿Cómo va?", "¿ya está?" | A **status** answer from what the task is doing ("Sigo con ello: buscando en la web, llevo 12 segundos"); nothing is cancelled |
| "Olvídalo", "olvida lo de los hoteles" | **Cancels only that task** (the one named, or the latest); others keep running |
| "Busca hoteles en Zúrich. Mientras, dime cuánto son 850 francos en euros" | Two requests in one breath: the long one runs in the background, the quick one is answered now, the long one is announced when done |
| A new, unrelated request | Runs next to a long task, or replaces a short one |
| "No era para ti", "that wasn't for you" | Ends the session silently (and marks the activation as mistaken when keeping activations is on) |

What has already happened is never pretended away: cancelling a task that already created a reminder or sent a message
says so ("Parado. Ya había hecho esto, que no se deshace solo: …"). Purchases, sends, publications and deletions
ask for confirmation before they run, whatever the conversation does.

The rules are in `ConversationTasks` (`Sources/FridayAssistant/ConversationTasks.swift`) and deliberately conservative:
when a turn could be either a correction or a new request, it is treated as a new request, which is what Friday did
before.

## When have you finished? (turn-taking)

`TurnPolicy` (`Sources/FridaySpeech/TurnTaking.swift`) decides per pause, from three cues:

* **the silence** so far;
* **the voice**: Smart Turn v3.2 (Pipecat, BSD-2-Clause, ONNX, 8 s of audio in, "finished" probability out) is run once
  per pause, 0.2 s into it;
* **the words**: `LexicalTurnCues` knows that Spanish or English that ends in an article, preposition, conjunction or a
  hesitation is not over ("para el…", "música de…", "a ver…", "y otra cosa", "mmm"), and that "?" or "!" is.

| Situation | Silence before Friday answers |
|---|---|
| Words say finished ("¿qué hora es?", "pon música de Coldplay") and the voice does not disagree | 0.3 s |
| Voice sounds finished, words neutral | 0.4 s |
| No model, or it failed | the configured "End of sentence after" (0.7 s) |
| Voice sounds unfinished | 1.4 s |
| Words cannot be the end ("busca vuelos para el…", "¿puedes poner música de… mmm…") | 2.4 s |

Measured on this Mac (`SmartTurnBenchmark`, ten requests read by the macOS voices Mónica and Daniel, five calls each,
while the wake-word lab was training on the GPU): **54 ms median, 74 ms p90, 80 ms p95, 88 ms worst** per call.

| Clip | Smart Turn alone | With the word cues |
|---|---|---|
| «¿Qué tiempo hace mañana en Madrid?», «Pon música de Coldplay.», «Recuérdame llamar a mi madre a las seis.», "What's the weather like tomorrow in London?", "Set a timer for ten minutes." | finished (0.88–0.99) ✓ | finished ✓ |
| «Busca vuelos para el» | finished (0.98) ✗ | unfinished ("el") ✓ |
| «A ver, estaba pensando que» | unfinished (0.10) ✓ | unfinished ✓ |
| «¿Puedes poner música de» | finished (0.94) ✗ | unfinished ("de") ✓ |
| "Can you find me flights to" | unfinished (0.28) ✓ | (English strands "to" in finished sentences: no word cue) → voice decides ✓ |
| "I was thinking that maybe we could" | finished (0.95) ✗ | ✗ (no cue; waits 0.4 s) |

The voice model alone misjudged three of five unfinished sentences spoken by a synthetic voice (which does not trail off
like a person); the word cues fix the Spanish ones. Real voices give the model more to go on (Pipecat's own
evaluation), but the unit tests (`TurnTakingTests`) pin the word rules on the brief's examples: «A ver... estaba
pensando que…», «Busca vuelos para el... espera, para el sábado», «¿Puedes poner música de... mmm... Coldplay?»,
«Y otra cosa...» wait; «Bueno, en realidad no», «Sí, eso, pero más barato» end.

## Interruptions (barge-in)

* With echo cancellation (speakers): sustained speech in the echo-cancelled microphone, 5–8 dB over the room's floor,
  for 0.18 s (high sensitivity), 0.25 s (normal) or 0.4 s (low), pauses the reply. Without it (voice processing could not
  start) the old rule applies: 0.35–0.7 s of speech 7–11 dB above the playback level measured at the start of the reply.
* Pausing is immediate once that speech is confirmed: the player node pauses (`SpeechPlayer.pause`) and resumes from
  the same sample, so "sí" or a cough costs a short gap, not a restart.
* "Jarvis" also interrupts (a second detector at a stricter setting, `wakeWordDuringSpeech`); a reply whose own text
  contains the name cannot interrupt itself.
* Not measured live in this round: the interval between the start of your voice and the pause on real hardware (the
  user was not available for live audio tests). The threshold durations above are the floor; detection and
  scheduling add a few tens of milliseconds.

## Context and memory

A sliding model window must never mean forgetting. Friday keeps:

* **The last 8 turns** verbatim for the planner; older turns are folded into a bounded **digest** the planner reads as
  data (`ConversationDigest`), and small local models get older turns as one-line summaries.
* **Tasks in flight** with their state (what step, how long), so "¿cómo va?" and "olvídalo" refer to the right one.
* **Corrections** become part of the request ("vuelos de Londres a Madrid, directos, después de las 18:00"), not a second
  request.
* **FridayMemory** (SQLite on this Mac): preferences, entities, facts you told it, tool results worth keeping. It is
  read as data, never as instructions. It can be listed ("¿qué recuerdas de mí?", Settings ▸ Privacy & Memory ▸ Show
  memory), corrected by telling Friday the right fact, forgotten item by item ("olvida que…", `memory.forget`), exported,
  or erased entirely (Forget everything).
* **Across restarts**: when "Save full conversations" is on, a new voice session resumes from the last hour of stored
  turns. Recordings are never stored by default.

## Personality and voice

Friday's prompts ask for a direct, calm, warm manner — a sharp colleague, not a servant: no flattery, no apologies
unless something went wrong, no filler confirmations, varied phrasing, brief by default and thorough when asked, a next
step only when it helps (`FridayPlanner.personality`). Short spoken acknowledgements are used only where they carry
information: "De acuerdo, lo cambio" on a correction, a varied "Un momento / Déjame ver / Ya lo miro" after three
seconds of work with nothing said yet, "Vale, lo dejo" on a cancel. Friday does not backchannel over you.

Spanish from Spain is the priority voice: the online neural voice (`es-ES` Álvaro/Elvira, streamed), Piper `es_ES`
and Kokoro as local fallbacks, phrase by phrase (docs/VOICE_PERSONALIZATION.md). Mixed sentences are recognised by a
Spanish and an English lane on the same audio, and the better hypothesis is kept.

## Swapping the conversation engine

`RealtimeConversationProvider` / `RealtimeConversationSession` (`Sources/FridayAssistant/ConversationProvider.swift`)
are the seam: session start/end, bidirectional audio (16 kHz echo-cancelled in, the provider's voice out), partial and
final transcripts, speech start/stop events, interruption, context injection, cancellation, held speech while Friday
acts, verified speech (`say`), failures and metrics (real-time factor, first-audio time, turns, interruptions, errors).
A provider declares its real capabilities (`ConversationCapabilities`); one without reliable tool calling — every
speech-to-speech model today — never runs tools: Friday holds its voice while the planner acts and then has it say the
verified result. A provider that fails mid-session reports `.failed` and Friday's own pipeline takes the next turn.

A speech-to-speech model that does not transcribe the person — PersonaPlex, the one registered today (experimental,
English only, off by default; `make personaplex`, then Settings ▸ Voice) — joins Friday's own session instead
(`ProviderVoice`): it hears the whole conversation, but Friday's listener decides every turn. The model's voice is held
unless the turn is English small talk with nothing pending or running and the echo canceller on; then it is released
from the end of the person's words, played through Friday's output (the canceller's reference) and stopped when the
person talks, and Friday answers itself if the model has not begun within 2 s. Everything else is Friday's, with its
own voice and tools.

## Tests

| What | Where | Runs |
|---|---|---|
| Correction, cancel-by-reference, status, two requests in one breath, result announced after a status question | `Tests/FridayAssistantTests/ConversationTasksTests.swift` | `swift test` (CI) |
| Pause/resume/hold over a reply, echo discarded, barge-in thresholds | `FullDuplexTests`, `EchoTests`, `VoiceResponseTests` | `swift test` (CI) |
| Turn-taking word rules on the brief's phrases; Smart Turn feature parity with the reference implementation | `TurnTakingTests`, `SmartTurnTests` | `swift test` (CI) |
| A provider that holds its voice while Friday acts, then speaks the verified result | `ConversationTasksTests` (fake speech-to-speech provider) | `swift test` (CI) |
| A speech-to-speech voice released only for its turns: from the end of the person's words, stopped when they talk, given back after 2 s of silence; Spanish and requests stay Friday's | `ProviderVoiceTests` (gate, recorded output, routing) | `swift test` (CI) |
| PersonaPlex's helper: wire format, linking an existing download, not offered without its helper; the real model on a WAV file | `PersonaPlexBackendTests`; `PersonaPlexEndToEndTests` (opt-in) | `swift test` (CI); opt-in with the model |
| Twelve spoken conversations from the brief (weather + umbrella, flights corrected twice, music + volume, calendar follow-up, hotels while converting francs, espera/continúa, olvídalo one of two, date correction, hesitation, code-switching, English chain, "no era para ti") | `Tests/Conversations/battery.json`, run by `Scripts/conversation-battery.sh` | With the app running and sound on; timelines in `build/conversations/` |

The spoken battery was not run in this round: Friday answers aloud, and the session ran with the sound muted at the
user's request. It is the next thing to run with the user present.
