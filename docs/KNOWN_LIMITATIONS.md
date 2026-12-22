# Known limitations

Each item names the technical cause. "Platform" means Apple exposes no supported way to do it.

## Voice

* **Wake word in a room full of Spanish speech.** The default neural engine wakes ≈ 0.5 times per hour of continuous
  real Spanish speech and 0 per hour of English (docs/WAKE_WORD_BENCHMARK.md; sherpa-onnx at the old maximum
  sensitivity: 6.5/h and 2.5/h). The remaining triggers are words like *hallarlo*, *llevarlos*, *gallardo*, acoustically
  the "Yarvis" pronunciation Friday is built to accept; their scores are as high as a real "Jarvis", so neither the
  slider nor the speech check of uncertain detections removes them. The second-stage verifier (22 Dec) halves the
  activations on look-alike words and sentences (437 → 193 at the default; «ya ves» 25 → 4, «ya había» 22 → 10), but it
  lets those three Spanish-speech events through: 5 → 4 events in 15 h of real streams is no measurable change, and
  the < 1 per 24 h goal is not demonstrated (it would need ≈ 72 h of negative audio). Turning "Only when the detector is
  unsure" off transcribes every activation (≈ 0.15–0.3 s more) and drops those that contain no form of the name.
* **The verifier costs a little recall** (≈ 1 point on unseen voices, 4 on an unseen synthesiser family), so its threshold
  is low and a calibrated voice profile bypasses it. On the 8 activations of the owner's voice kept on this Mac it would
  have rejected none, but that is too few clips to measure the owner's recall; the live test in Settings does.
* **Speaker check (optional, off by default)**: "Only my voice wakes Friday" refuses any "Jarvis" that does not match
  the calibrated profile. It is measured only on the calibration's own held-out recordings (shown in Settings), not
  across days, colds or microphones; leave it off if Friday starts missing you.
* **Measured on synthetic speakers.** No recordings of real people saying "Jarvis" the Spanish way exist publicly; the
  engine was chosen on 1 600 synthetic voices and 13 h of real (non-wake-word) speech. The calibration measures it on
  your voice (held-out recordings, before and after).
* **Babble** — someone else talking over your "Jarvis" — is the hardest condition (≈ 63 % heard).
* **Changing the wake word** needs a keyword spelling the model's phoneme set can express; "Jarvis" ships with four
  spellings. Other words work by editing the keyword file (Settings ▸ General explains); accuracy is not guaranteed.
* **PersonaPlex is an experimental English voice only**: it runs here (MLX, in its own helper) and answers well in
  English, but it never answered in Spanish, has no tool calling, and on a busy Mac each step takes longer than real
  time (112–149 ms per 80 ms frame while other AI work ran), so it skips ahead and Friday answers most turns itself.
  It is off by default; it gets only English small talk, and only with echo cancellation on or headphones. It needs
  `make personaplex` (Xcode's Metal Toolchain), a 5.4 GB model under a non-commercial licence, and ≈ 8 GB of memory and
  the GPU while a conversation is open. It has not been heard live yet. Moshi is slower still
  (docs/PERSONAPLEX_EVALUATION.md). Friday's own pipeline provides the full-duplex behaviour.
* **Language identification is per utterance, not per word**: Apple's `SpeechTranscriber` is one locale per
  transcriber. Friday runs an English and a Spanish transcriber on the same audio and keeps the better hypothesis, so
  code-switched sentences come back mostly right from the dominant language's lane, but a single foreign word may be
  spelt phonetically. Whisper (optional, via the sidecar, `mlx-whisper`) is better at mixed sentences and worse at latency.
* **Interrupting with "Jarvis"** works while Friday works or speaks (a second detector at a stricter setting); "para",
  "cállate", "stop" work without the name. A reply that itself contains the name cannot interrupt itself.
* **Raising the Mac's volume** for Friday (off unless enabled) raises every app's audio for the length of the reply:
  macOS has no per-app volume above the system's. Music and Spotify are lowered at the same time; a video in a browser is
  not. AirPlay and virtual outputs are never changed; a hardware mute is respected unless allowed.
* **Echo cancellation and double talk.** During a conversation on the Mac's speakers, macOS voice processing removes
  Friday's own voice from the microphone (≈ 11 dB on average, silence most of the time; docs/AUDIO_PIPELINE.md).
  It cancels only what Friday plays: music or a video from another app is not removed (music is lowered instead).
  While Friday's reply plays, the canceller also suppresses much of *your* voice on laptop speakers (double talk):
  a "Jarvis" said over the reply was not heard in the measurement, so interrupting relies on speech detection in the
  echo-cancelled residue and on "para"/"espera", not on the name. With headphones there is no echo and none of this
  applies. When voice processing cannot start, the older rule (speech 7–11 dB above the playback level) is used.
* **Not tested live this round**: AirPods and other Bluetooth headsets, external microphones and speakers, the
  spoken conversation battery (`Scripts/conversation-battery.sh`), and the time from your voice to the reply pausing
  on real hardware — the session ran with the sound muted.
* **Kokoro's Spanish voices say "Jarvis" with a Spanish J**, which the English keyword model does not detect; this only
  matters for synthesised test audio (`Scripts/voice-e2e.sh` prefixes an English "Jarvis,"), a person's "Jarvis" with
  a Spanish accent is covered by the "b for v" pronunciation and the voice lesson.
* **Kokoro Spanish** relies on espeak-ng phonemization (sherpa-onnx 1.13.8 is the last release bundling it); its
  Spanish voices (`ef_dora`, `em_alex`, `em_santa`) are fewer and slightly less natural than its English ones.
* **Apple voices** are only as good as the ones you downloaded (System Settings ▸ Accessibility ▸ Spoken Content);
  compact voices sound robotic.

## Intelligence

* **Laya routing is English-only** (no multilingual typed-decisions checkpoint exists). Spanish requests are routed by
  bilingual keyword rules; anything else goes to the planner with the full tool catalogue, which is correct but slower.
  Laya's `question` probability is not a reliable question detector; it is only used as a hint.
* **ChatGPT plan sharing** is OpenAI's preview flow: usage counts against your plan's shared cap, some accounts may be
  ineligible, and the Responses route rejects audio input, hosted tools and sampling parameters. Friday reports the
  documented error codes verbatim and never retries in a loop. Whether a given account is accepted can only be verified
  by signing in; the flow itself is the one OpenAI documents for open-source apps.
* **Image understanding** of screenshots is sent to the model only when the active provider accepts images (API key
  path); on the plan path Friday answers screen questions from Accessibility text and OCR.
* The deterministic fast path covers common music/system/timer/weather/calculation commands; everything else needs a
  model. Without any provider, Friday says so instead of guessing.
* **Small local models** (7B class through Ollama/LM Studio) get at most 20 tool schemas per call and may need
  `friday.find_tools` to reach the rest; they are slower on multi-step work (7–13 s for a calendar question) and they
  sometimes answer a question about your own data from imagination. Friday never shows such an answer: a request about
  calendar/reminders/mail/notes/files/music is accepted only when the model read the data through a tool, with one
  retry that requires a tool call, otherwise an honest "I could not" (the deterministic parser still answers the common
  cases). A hosted frontier model (ChatGPT) does not have these limits.

## Apple apps (platform)

* **Reminders sections and subtasks**: `EKReminder` exposes neither. The tools exist, accept the parameters and
  explain honestly that the reminder was *not* created in a section/as a subtask rather than silently flattening it.
* **Clock alarms and timers** have no scripting interface; Friday uses the user-created Shortcuts from the
  Apple-Integrations project (Settings ▸ Integrations ▸ Clock shows which exist and the steps to build the missing
  ones), and otherwise its own notification timers.
* **Notes rich text**: notes are written as simple HTML; attachments and locked notes are never rewritten.
* **Mail delivery** is verified against Mail's Sent mailbox for up to 25 s after sending (a new message with the
  draft's subject and recipients); results say "sent (verified in Sent)" or "handed to Mail (not yet in Sent)".
  **Messages** cannot be verified: the Messages scripting dictionary exposes no message objects and reading the
  chat database needs Full Disk Access, so `messages.send` stays "sent (unverified)" and says why.
* **Music** goes through AppleScript (MusicKit's system player is unavailable on macOS); catalog metadata comes from the
  iTunes Search API.

## Computer control

* Accessibility works only for apps that expose their UI (most native apps, Electron apps with accessibility on; some
  games and custom-drawn views do not). Friday falls back to OCR for reading, never to blind coordinate clicking.
* No background input: Friday brings a window to the front before clicking or typing (private APIs that type into
  background windows were deliberately not reused from Atticus).

## Browser agent

* The engine is Obscura 0.2.9 (headless, Apache-2.0). Its gaps, each with Friday's workaround, are listed in
  docs/OBSCURA_COMPATIBILITY.md: JavaScript dialogs never reach CDP (a shim records them), pages cannot be frozen
  (idle tabs are parked), memory is not returned after heavy pages (the engine restarts above 1.5 GB), same-origin
  iframes cannot reach their parent (not fixable client-side), heavy JavaScript sites are slow (Iberia 14–16 s).
  Pages it cannot handle are handed to your default browser with a note, never to a hidden Chrome. Chrome can still be
  chosen in Settings ▸ Browser.
* One task at a time. File uploads, drag and drop, cross-origin iframes and closed shadow DOM are not supported by the
  in-page runtime. CAPTCHAs and sign-ins are handed to you. Purchases always ask.
* The agent plans with the same model Friday uses; with a small local model it is slow (tens of seconds per plan).

## Background tasks

* Scheduled and conditional tasks run while Friday is running (it is a login item). The one separate launchd helper is
  the rain-check condition agent ported from Apple-Integrations: `Friday Condition Agent.app` is built by the
  `FridayConditionAgent` target and embedded in Friday.app (`Contents/Library/LoginItems`, with its launchd plist in
  `Contents/Library/LaunchAgents`). It is off until you enable it in Settings ▸ Integrations ▸ Future conditions, which
  registers it with `SMAppService` (macOS asks for approval under Login Items & Extensions) and lets you authorise its
  notifications; launchd then runs one bounded pass every 15 minutes, with Friday open or closed. It needs the app in a
  stable location (/Applications); sleep or offline periods delay checks, and expired jobs do not fire. Friday never
  claims any other task will run after it quits.

## Licensing

* The vendored sherpa-onnx library is the full build with text-to-speech, which links espeak-ng and piper-phonemize
  (GPL-3.0-or-later). The wake word alone works with the `-no-tts` build (Apache-2.0/MIT); Kokoro's Spanish output does
  not. See NOTICE.md before redistributing a bundle.

## Packaging

* The Debug app uses `Sidecar/.venv`; the Release app embeds a PyInstaller build (≈ 275 MB with MLX). The Laya
  checkpoint is downloaded on first use, not bundled.
* Ad-hoc signed builds lose macOS permissions on every rebuild; use `Config/Local.xcconfig` with a real identity.
