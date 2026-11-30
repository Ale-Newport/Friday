# Teaching Friday how you say "Jarvis"

The general model (docs/WAKE_WORD_BENCHMARK.md) is trained for every common way Spanish and English speakers say the name.
Your own pronunciation, voice and room may still sit at its edge. Friday can learn them from a short calibration — locally,
without keeping your audio, and only if it measurably helps.

## The calibration (Settings ▸ General ▸ "Entrenar «Jarvis»…")

With the neural engine selected the window runs a **compact** script (`VoiceLessonScript.calibration`), about two minutes:

| Step | What you say | How many |
|---|---|---|
| Di «Jarvis» | the name, as you say it day to day | 6 |
| De varias maneras | bajito · fuerte desde más lejos · rápido · preguntando · a la española · en inglés | 6 |
| Llámalo | "Hey Jarvis", "Oye Jarvis" | 4 |
| Pídele algo | "Jarvis, abre Chrome", "Hey Jarvis, ¿qué hora es?", "Jarvis, ponme música" (in one breath) | 3 |
| Ahora habla normal | read a short text aloud (what must *not* wake Friday) | 20–35 s |

The lesson notices by itself when each phrase has been said, warns when a phrase is too quiet, too loud or clipped, and
keeps the audio **in memory only** for the length of the lesson. Nothing is written to disk but the result.

If the result says some recordings are still not heard ("record a few more of those — quieter, from further away, or
faster"), run it again: it starts small and asks for more only when the evaluation says so.

## What it learns, and how it decides whether to keep it

`NeuralVoiceTrainer` (Sources/NeuralWakeWordBackend/NeuralVoiceTrainer.swift):

1. Every recording is run through the engine's own networks, as the engine would hear it. For each recorded wake word the
   step the general model scored highest marks the end of the word; the **12 speech embeddings** (0.96 s) ending there
   become a *template* — 1 152 numbers. Templates cannot be turned back into audio.
2. While listening, each 80 ms step is compared with the templates (mean cosine similarity of aligned embeddings, the word
   allowed to sit one step earlier or later). A close match raises the step's score by up to 0.7 (`PersonalVerifier`), so
   a "Jarvis" of yours that the general model is unsure of (score ≥ 0.1) can reach the threshold. Steps below 0.1 are never
   promoted, whatever they sound like.
3. **The similarity needed is set above everything that must not wake Friday**: your own reading in the calibration, and a
   bank of 400 look-alike windows shipped with the model ("Javier", "llave", "ya había", "Travis", "Gervais"…) — the
   highest similarity any of them reaches, plus a margin of 0.03 (between 0.6 and 0.97).
4. **It is kept only if it helps, measured on recordings it did not learn from**: the recordings are split into folds;
   each fold is checked with templates from the others only, before (general model) and after (with your profile), using
   the engine's own rule (three consecutive steps over the threshold). The profile is installed only if it hears more of
   the held-out recordings *and* none of your talk or the look-alikes would wake Friday. Otherwise nothing changes and the
   window says why.

Other people can still wake Friday with their own clear "Jarvis": the profile only adds to the general model.
**Owner-only mode** (`PersonalVerifier.ownerOnly`) is available for a profile and requires a match with your voice for
every activation; it is off unless you turn it on.

### The file, and going back

The profile is `~/Library/Application Support/Friday/Models/neural-jarvis/personal.json` (templates, threshold, weights).
Installing a new one moves the previous one aside (`personal.previous.json`, `-2`, …) instead of overwriting it; the
lesson window can put the previous one back, and "remove" sets it aside. Deleting the file returns Friday to the general
model at the next start.

## Learning from use (optional, off by default)

Settings ▸ Voice ▸ *Aprender del uso* ▸ "Guardar mis activaciones para mejorar el reconocimiento":

* Friday keeps **about two seconds around each activation** (1.8 s before the detected end of the word, 0.4 s after) —
  never continuous audio, nothing between activations — as 16-bit WAV files in
  `~/Library/Application Support/Friday/Voice/Activations/` (folder readable only by you), **at most 200**, oldest first out.
* Each clip is labelled by what followed: **confirmed** (a request followed), **false activation** (the wake-word check
  rejected it, or you said "no era para ti" / "that wasn't for you" / "no te he llamado" right after), or unlabelled.
* "Aprender de ellas" runs the same calibration analysis on them — confirmed clips as your wake word, false activations as
  talk that must not wake Friday — with the same held-out check and the same rule: installed only if it helps.
* "Borrar todas" deletes every clip and the index at once; the counts are shown next to the buttons.

Missed activations can be captured on purpose by running the calibration again ("Entrenar «Jarvis»"), which is the
intentional testing session: whatever it does not hear is reported, and those recordings are what it learns from.

**Drift and over-fitting** are bounded by construction: the general model is never retrained on the Mac; a profile only
adds templates whose effect is checked on held-out recordings and capped (≤ +0.7 to a score that must already be ≥ 0.1);
the similarity threshold is re-derived from your talk and the look-alike bank each time; the previous profile is always
kept.

## Is personalisation worth it? (measured, not assumed)

`uv run python -m lab.personal evaluate --model jarvis-ens-r3` simulates the calibration with **12 pseudo-users**: voices
never used in training (Colombia, Mexico, Chile, Argentina, Dominican Republic, Peru, Venezuela, El Salvador, US Spanish,
Uruguay, Ireland, US English), each with *one* consistent pronunciation (Spanish jota, "Yarvis", "Jarbis", "Yarbis" or
English J), 40 clips each with varied speed, pitch and intonation: 15 recorded like the calibration, 25 held out and
tested in four conditions, plus 18 clips of their own talk and look-alike words.

| | clean | quiet | far | music | false alarms on their own talk (12 users) | others' speech (12.4 h) |
|---|---|---|---|---|---|---|
| General model (ensemble, default sensitivity) | 99.3 % | 95.7 % | 88.0 % | 89.6 % | 11 | 0.24/h |
| + templates (length 12, weight 0.7) | **99.7 %** | **96.3 %** | **89.6 %** | **90.9 %** | 11 (none added) | 0.27/h |
| + templates (length 10) | 99.7 % | 96.0 % | 88.3 % | 90.2 % | 11 | 0.26/h |
| + templates (weight 0.4) | 99.3 % | 96.3 % | 89.3 % | 90.6 % | 11 | 0.26/h |

(Grid: template length 8/10/12, weight 0.4/0.7, score floor 0.1/0.3, margin 0.03. The 11 false alarms are the general
model's own, on look-alike words said by the same voices; the profile adds none. "Others' speech" = the real Spanish and
English streams.)

**Conclusion**: for these synthetic speakers the general model already hears almost everything, so the profile adds a
small, consistent gain (+0.4 to +1.6 points, largest far from the microphone and over music) without new false alarms.
That matches the instruction not to assume personalisation helps: it is optional, it is installed only when the held-out
check shows a gain for *you*, and a person whose pronunciation is further from the training data than these voices is
exactly who it is for. Speaker identification was not adopted as the default (owner-only mode exists but would make Friday
ignore everyone else).

## On real recordings

No recordings of the user existed during this work, so no personal result is claimed. After a calibration, the report in
the lesson window *is* the measurement (held-out recordings heard before and after, false alarms on the user's talk).
For a deeper look, save calibration-style recordings as WAV files (`pos-*.wav` for the name, `talk-*.wav` for ordinary
speech) in a folder and run the same evaluation as the pseudo-users with `lab.personal` on it.
