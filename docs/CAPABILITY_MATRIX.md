# Capability matrix

Legend — **Verified live**: exercised on this Mac on the integrated build through the running app (`fridayctl`,
synthesised audio played into the microphone pipeline, or the browser agent driving Chrome). **Verified (unit)**:
covered by the automated suites with fakes. **Needs a model**: the planner path; exercised here with a local Ollama
model (qwen2.5 7B / qwen3 8B), whose quality bounds the result; works with any connected provider and is expected to
be noticeably better with ChatGPT. **Pending user**: needs a macOS permission prompt or an account only the user can
grant. **Unsupported**: a platform limit, reported honestly by the tool.

## Voice

| Capability | State | Evidence |
|---|---|---|
| Wake word "Jarvis", local, low power | **Verified live** | 12-item bilingual corpus (`Scripts/voice-e2e.sh`): detection, capture from 0.6 s before the detector's keyword end, transcription, action, spoken reply; 553 wake-word tests |
| Second-stage verifier for the neural wake word (runs only on candidate detections) | **Verified (benchmark + unit)** | look-alike activations 437 → 193 at the default sensitivity, ≈ 1 point of recall; ≈ 0.3 ms per check; Swift/Python parity `SecondStageTests` — docs/WAKE_WORD_BENCHMARK.md |
| Train «Jarvis» with your voice (Settings ▸ General): six recorded steps (the name; different ways incl. quietly; from further away; «oye/hey Jarvis»; the name + a request; a reading that opens with look-alikes), then automatic calibration, the profile vs. the base model, the live test; optional speaker check; report missed / wrong activations; delete all training data | Verified (unit + build): `CalibrationVerdictTests`, `ProfileFileTests`, `VoiceLessonTests` | not run with a person this round (needs the microphone) |
| Live wake-word test (Settings ▸ General ▸ Test the wake word…): tries with decoys, false activations while reading | Verified (build); runner unit-tested (`AccuracyTestRunner`) | not run this round (needs the microphone) |
| Optional wake-word verification (second recognition pass) | Verified (unit) | `WakeWordVerificationLatencyTests`: 12/12 correct on Kokoro clips, median 125 ms; off by default (Settings ▸ Voice) |
| Configurable wake word | Partial | Settings field; needs a keyword the model can express (docs/KNOWN_LIMITATIONS.md) |
| Command in the same breath ("Jarvis what time is it") | **Verified live** | corpus: "What time is it?" heard whole (was "is it?" before the capture margin) |
| Spanish / English / mixed recognition, on device, with dynamic vocabulary (app names, playlists, contacts) | **Verified live** | WER 0.05 benchmark; corpus; `ContextualStringsTests`; vocabulary of 166 names loaded at launch |
| End of utterance (Silero / energy) | Verified | `SileroVoiceActivityDetectorTests`, `EnergyVADTests`, one cached detector per listener |
| Follow-ups without the wake word (conversation mode), end phrases, re-prompt on unintelligible speech | Verified (unit, `VoiceLoopTests`) + live (sessions end promptly after replies) | |
| Interruptions ("stop", "cancel", "espera") and barge-in while speaking | Verified (unit): `bargeInStopsTheSpeechAndHearsTheInterruption`, `FullDuplexTests` | echo-cancelled during conversations on speakers (macOS voice processing, measured in docs/AUDIO_PIPELINE.md); not tested live with AirPods |
| Full duplex: pause/resume over a reply, "espera"/"sigue", corrections that rerun the running task, "olvídalo" for one task, status questions, two requests in one breath | Verified (unit): `ConversationTasksTests`, `FullDuplexTests` | spoken battery (`Scripts/conversation-battery.sh`, 12 conversations) written, **not run** (needs sound) — docs/REALTIME_CONVERSATION.md |
| Adaptive end of turn (Smart Turn v3.2 + Spanish/English word cues) | Verified (unit + timing): `TurnTakingTests`, `SmartTurnTests`; 54 ms median per call | 0.3 s for a finished request, up to 2.4 s after "para el…" |
| Swappable conversation provider (speech-to-speech models behind the planner) | Verified (unit, fake provider) | no speech-to-speech model can be Friday's voice on this Mac (docs/PERSONAPLEX_EVALUATION.md) |
| PersonaPlex as an experimental English small-talk voice (off by default) | Verified from files: the helper answers a WAV question through Friday's code; gate and routing unit-tested | not heard live yet (no sound in this session); falls behind on a busy Mac, and Friday then answers itself |
| Spoken replies in the reply's language (Kokoro, Apple fallback) | **Verified live** | mixed replies pick the voice per sentence language (`SpokenLanguage`) |
| Keyboard shortcut, menu bar, chat input, click-to-talk — also with the wake word off | Verified (unit: `ManualActivationTests`) + build | `WakeWordRuntime.activateManually()` |

## Understanding

| Capability | State | Evidence |
|---|---|---|
| Fillers, wake-word residue (incl. a heard tail of "Jarvis"), "no wait" corrections (EN/ES) | **Verified live** | "open... no, wait, open Notes instead" → Notes opened; `UtteranceNormalizerTests` |
| Deterministic fast path (time/date, open/close apps incl. Spanish names and articles, arithmetic, Friday timers, "remember that …", music/system, weather) | **Verified live** | corpus and acceptance table in docs/TEST_RESULTS.md |
| Keyword routing (bilingual) and Laya routing through the sidecar | **Verified live** | 75–130 ms per route |
| Planner: per-model tool budget, Spanish-aware tool search, function calling, batch rule, `friday.find_tools`, `friday.ask_user` round trip (free text, options), `maxToolRounds` | **Verified** | `NarrowingTests`, `EnginePipelineTests`, `PersonalDataGuardTests`, `LocalModelTests` (live Ollama) |
| Honest answers about the user's data (calendar, reminders, mail, files, screen…): tool required, invented answers never shown | **Verified live** | calendar question through the local model lists the real events; a tool-free "answer" is rejected and retried |
| Provider chain ChatGPT → API key → compatible → Apple on-device, typed bilingual errors, 404/offline fall through, a vanished local model replaced by one the server lists | Verified (unit) + live (Ollama model change) | `ProviderFallbackTests`, `ProviderErrorMappingTests` |
| Sign in with ChatGPT (dynamic client, PKCE, loopback, refresh, revoke, JWKS), compared with OpenAI's documentation | Implemented, **pending user** | cannot be exercised without the user's account; every failure path ends with a bilingual error |
| Local model auto-discovery (Ollama, LM Studio) | Verified (build) | Settings ▸ Intelligence ▸ Detect local servers; applied at launch when nothing is configured |
| Apple on-device model as offline fallback | **Verified live** | general questions answered when the local server is down |
| Context across turns, memory of facts | **Verified live** | "remember that my favourite editor is Xcode" → "what is my favourite editor?" → "Xcode" |

## Apple apps (136 tools from Apple-Integrations)

| Integration | State | Notes |
|---|---|---|
| Music (play/pause/next/volume/playlists/shuffle/repeat, fuzzy library matching, catalog) | **Verified live** (pause, playlist listing) + unit-tested | queue playlist now "Friday Queue" (a legacy "Jarvis Queue" is renamed once) |
| Reminders (create/list/update/complete/delete, lists, recurrence, batch) | **Verified live** (create with date) + unit-tested | sections/subtasks: **Unsupported** (EventKit) |
| Notes (create/search/read/append/update/folders/merge/backups) | Unit-tested; **pending user** (Automation prompt) | |
| Calendar (events, conflicts, free slots, recurrence, time zones) | **Verified live** (list, by voice and typed) + unit-tested | |
| Contacts | Unit-tested; off by default; **pending user** | |
| Mail (search/read/draft/reply/send with confirmation, delivery verified in Sent) / Messages | Unit-tested; **pending user** (Automation prompt) | Messages delivery unverifiable (docs/KNOWN_LIMITATIONS.md) |
| Clock alarms/timers via Shortcuts | **Unsupported until the user creates the Shortcuts** (guide in Settings ▸ Integrations); Friday's own timers verified, **pending user** (notification permission) | |
| Weather (Open-Meteo), maths, conversions, currency | **Verified live** (weather, arithmetic) | default location in Settings ▸ Integrations |
| System: volume, brightness, open/close apps, clipboard, settings panes, screenshot | **Verified live** (open/close) + unit-tested | |
| Files: search, metadata, read, move/copy/rename/trash, duplicates, organize, compress/extract, convert | Unit-tested; approved folders configured in Settings ▸ Integrations | |
| Browser tabs (Safari/Chrome tab reading) | Unit-tested; needs "Allow JavaScript from Apple Events" | |
| Rain-check condition agent (login item + launchd) | Built and packaged; **pending user** (enable + notifications) | `ConditionAgentPackagingTests` |

## New capabilities

| Capability | State | Evidence |
|---|---|---|
| Browser agent (`web.task`, status, connect, cancel, focus) through the sidecar on **Obscura** (headless, managed by Friday, no Chrome needed), bilingual approvals, CAPTCHA/sign-in and unsupported pages handed to the user's default browser | **Verified** (30 local fixture tests + 23 public pages, two runs) | docs/OBSCURA_COMPATIBILITY.md; Chrome remains selectable in Settings ▸ Browser, never a silent fallback |
| Computer control: windows, displays, focus, arrange, UI tree, click, type, keys, menus, selected text | **Verified live** (AX capture, window list, menu bar) | 67 `FridayComputerTests`; mutating actions unit-tested only |
| Screen understanding: screenshot + OCR + AX description (AX-only without Screen Recording) | **Verified live** | `LiveScreenTests` |
| Dark mode / lock screen | Implemented, honest verification | not exercised live |
| Memory: preferences, entities, knowledge, conversations, tasks, routines, export to a file, retention, off switch | **Verified live** + 27 `FridayMemoryTests` | |
| Scheduled commands ("at 8 PM …", daily/weekdays/weekly) | Verified (unit); runs while Friday is open | |
| Routines (whole-phrase trigger match, run without a model) | Verified (unit) | |
| Local control channel (`fridayctl` incl. `--say`, `--voice`, `--synthesize`, `--transcript`) | **Verified live** | every live result in docs/TEST_RESULTS.md went through it |
| Settings: integrations capability setup (file roots, Shortcuts, SearXNG, weather default, Clock guide), permissions with refresh, provider status, local model detection, diagnostics | Verified (build) | |

## Not built

* Automatic offer to save repeated workflows as routines — routines are saved on request only.
* Image input to the model for screen questions — text (AX + OCR) only.
* Whisper as the main recogniser: faster-whisper in the sidecar is used as a second opinion on uncertain utterances, not as a selectable primary recogniser.
* Spotify, WhatsApp, Slack, Notion, Home Assistant … — not implemented and not claimed.
