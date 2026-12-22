# Audio pipeline

How sound gets from the microphone to Friday's understanding and back to the speakers, and what was measured about each
piece. December 2026, MacBook Pro M2 Max, macOS 27.2.1, built-in microphone and speakers unless stated otherwise.

```text
 microphone ──► capture (AVAudioEngine input tap, any rate/channels)
                  │   SwitchableCaptureSource: plain microphone while waiting for "Jarvis";
                  │   DuplexVoiceEngine (voice processing: AEC + noise suppression + AGC) during a conversation
                  ▼
        16 kHz mono ──► wake-word runtime ──► stage 1: neural keyword spotter (openWakeWord front end + Friday's
                  │                            Spanish-aware classifier, every 80 ms)
                  │                         ──► stage 2: verifier over the last 1.5 s of sound, only on a candidate
                  │                         ──► optional: speech check of uncertain detections (SpeechAnalyzer)
                  ▼
        MicrophoneRecorder (30 s ring buffer, sample positions ↔ host time)
                  │   the request starts just before where "Jarvis" ended (0.2 s margin), so "Jarvis, abre Spotify…" in one
                  │   breath keeps its first word
                  ▼
        VoiceListener: Apple SpeechAnalyzer, Spanish and English lanes on the same audio (+ faster-whisper second
                  │   opinion when unsure); TurnPolicy decides when the turn is over (Smart Turn v3.2 + word cues)
                  ▼
        Assistant ──► FridayPlanner / ActionEngine ──► reply text, sentence by sentence (VoiceReplyStream)
                  ▼
        SpeechOutput: online neural voice (streamed) → Piper → Kokoro → Apple, per phrase
                  ▼
        SpeechPlayer ──► its own output engine, or the DuplexVoiceEngine while echo cancellation runs
                         (Friday's voice must go out through the engine that cancels it)
```

## Capture and format

* `AudioCapture` installs one input tap at the device's native format; `FridayAudio` resamples to 16 kHz mono
  (`StreamingResampler`) for everything downstream. The wake word, the ring buffer and the recogniser read one
  continuous stream, so a switch to echo cancellation mid-session does not lose or duplicate samples.
* Device changes (AirPods connecting, a USB microphone unplugged, the default input changing) arrive as
  `AVAudioEngineConfigurationChange` and Core Audio device notifications; the runtime restarts the capture on the
  chosen or default input, falls back when a chosen device disappears and returns to it when it comes back
  (`WakeWordRuntime.handleDevices`); Settings ▸ General shows the device in use. The
  player re-schedules the unplayed buffers of the current utterance on the new output (`SpeechPlayer.recoveries`).
* Nothing is written to disk: the ring buffer lives in memory, 30 s, overwritten continuously. The only audio ever kept
  is what the user asks for (calibration recordings, or "keep my activations", both on this Mac and deletable).

## Echo cancellation (AEC)

Friday's previous barge-in compared the microphone level with the level of its own playback, measured during the first
0.8 s of each reply. It had no echo cancellation: voice-processing I/O changes the capture format, and the wake-word
models had been calibrated on raw audio. Both problems are solved now:

* **Voice processing (`AVAudioEngine.inputNode.setVoiceProcessingEnabled(true)`)** runs during conversations on the
  Mac's speakers (`DuplexVoiceEngine`). Friday's speech is played through that same engine, so it is the canceller's
  reference signal. With headphones there is no echo and the plain capture stays.
* Considered and not adopted: WebRTC AEC3 (it would need a native build, its own resampling and delay estimation;
  not built or measured here — Apple's canceller met the need without a new dependency), the raw `VoiceProcessingIO`
  audio unit (what `AVAudioEngine` uses underneath: the same canceller with more code). The old level comparison stays
  as the fallback when voice processing cannot start.
* The wake-word engine was re-checked on voice-processed audio (below): it still hears the user.

Measured with `aecprobe` (a 60-line AVAudioEngine program that plays a track through the engine, records the
microphone raw or voice-processed, and the lab's analyser scores it with the shipped wake-word model). Tracks: a
17 s Friday reply in Spanish and English ("reply"), six "Jarvis + command" clips played from another speaker at
half volume ("user"), and a reply in which Friday itself says "Jarvis" six times ("self-wake").

| Condition | Mic level, raw (mean / median dBFS) | Voice-processed | Wake word, raw | Voice-processed |
|---|---|---|---|---|
| Quiet room | −66.5 / −67.8 | −56.8 / −69.4 (comfort noise) | 0 | 0 |
| Friday's reply playing | −44.3 / −48.1 | **−55.1 / −100** (most frames silent) | 0 | 0 |
| Friday's reply + user | −43.7 / −48.0 | −50.4 / −68.2 | 2 of 6 user wakes | 0 of 6 (double talk) |
| User alone | −55.5 / −61.7 | −52.3 / −65.1 | 2 of 6 | 2 of 6 (same as raw) |
| Audio from another app | — | −40.7 / −60.4 | — | 0 (not cancelled: not the reference) |
| Friday says "Jarvis" ×6 | — | — | **5 false wakes** | **2** |

What this says:

* Friday's own voice is removed: ≈ 11 dB less on average, and silence most of the time. Comparing the user's voice with
  "the playback level + 8 dB" is no longer needed during voice-processed conversations (the margins in
  `InterruptionSensitivity.bargeIn(echoCancelled: true)` are 5–8 dB above a floor of ≈ −55 dB).
* Audio from other apps (music, a video, a call) is not cancelled: only what Friday plays through its engine is the
  reference. Music is lowered while Friday listens and speaks instead (Settings ▸ Voice ▸ Loudness, Music and Spotify).
* **Double talk is the weak point on laptop speakers**: while Friday's reply played, the user's "Jarvis" from another
  speaker was suppressed along with the echo (0 of 6). Interruptions therefore do not depend on the wake word: speech
  over Friday is detected from the echo-cancelled residue, and "para"/"espera"/"stop" need no name. With headphones
  there is no double talk.
* **Friday must never wake itself**: voice processing alone cut self-activations from 5 to 2 of 6; the rest are blocked
  by a rule, not by acoustics — while a reply whose text contains the wake word is being spoken, a detection of that
  word is ignored (`Assistant.runSpeakingAndWatching`). Friday's reply text is known, so this costs nothing and cannot
  miss.
* The test tracks were played by the Mac's own speakers into its own microphone; the "user" was synthetic speech from
  the lab, which is why only 2 of 6 were heard even raw at that distance and volume. These numbers compare raw with
  processed under identical conditions; they are not the wake word's accuracy (docs/WAKE_WORD_BENCHMARK.md).
* Not tested: AirPods and other Bluetooth headsets (the Mac in use had none connected during the tests), external USB
  microphones. With a headset the input switches to the headset's microphone (or stays on the Mac's, per macOS), and
  echo cancellation is skipped as unnecessary.

Engineering notes from the measurements:

* The voice-processed input changes format once, asynchronously, a few hundred milliseconds after starting (7 → 9
  channels on this Mac), and the tap stops delivering. `DuplexVoiceEngine` re-installs its tap on every configuration
  change and a watchdog re-installs it after 0.45–0.5 s without input (4 re-installs on a cold start in the probe log).
* While voice processing runs, any other capture of the same microphone gets almost nothing (≈ −90 dBFS), so it
  replaces the plain capture (`SwitchableCaptureSource`) instead of running beside it.
* Cost: ≈ 6 CPU points more than the plain capture, plus coreaudiod. It is on only for a conversation, never while
  waiting for "Jarvis".

## Noise suppression and gain

Voice processing brings Apple's noise suppression and automatic gain control. AGC was tested on and off: with it off the
user's voice over Friday scored higher in the wake-word model (max 0.9998 against 0.49) but still did not cross the
balanced threshold; it stays on (Apple's default), because it also levels a quiet user for the recogniser. Outside
conversations the raw microphone is used: the wake-word model was trained on unprocessed audio with its own noise
augmentation (babble, music, fans) and the voice lesson tests each recording in noise.

## Output and volume

* Friday's volume is its own: `SpeechPlayer.volume` (Settings ▸ Voice ▸ Speaking ▸ Volume) scales Friday's samples, not
  the system. `AudibilityPolicy` can raise the Mac's output for the length of a reply when it is too low to hear — off
  until the user enables it, never above the user's preference, restored afterwards, and AirPlay/virtual outputs are
  never touched (docs/AUDIO_VOLUME_CONTROL.md).
* Replies stream: the first sentence plays while the rest is synthesised (online voice ≈ 0.2 s to first audio), and
  consecutive sentences are scheduled back to back on one player node, so there is no gap or click between fragments.
* An idle output engine renders silence continuously; the player stops it after 20 s without speech.

## Keeping the words after "Jarvis"

Every detector reports the keyword a little after it ends. The default neural engine reports it a median 37–42 ms
late, because it needs three steps above its threshold; sherpa-onnx reports it ≈ 0.4 s late. The request's audio is
taken from the ring buffer starting a margin before the detection's end-of-keyword position: 0.2 s for the neural
engine, 0.6 s for sherpa-onnx (`Assistant.commandStartMargin(engineID:)`). So a request said in one breath keeps its
first word, and a capture that starts inside the name is cleaned by the normaliser, which removes whatever tail of the
name the recogniser hears ("Jarvis, abre…" → "abre…"). The second-stage verifier does not move this point: it runs on
the same step and delays nothing. Measured on 33 replayed requests, four of them said in one breath: the name was detected
in all 33, and the margin was tuned on transcripts that had lost or kept a piece of the name (docs/VOICE_LATENCY.md).
