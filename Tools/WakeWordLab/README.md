# Wake-word lab

Reproducible corpus, training and comparison of wake-word engines for Friday ("Jarvis" / "Hey Jarvis", with the way
Spanish speakers say it). Results and their interpretation: `docs/WAKE_WORD_BENCHMARK.md`.

Everything runs locally except the synthesis of the Edge voices (Microsoft's online "Read aloud" service, used only to
make stand-in speakers) and the one-time downloads below. Nothing here touches the user's microphone; real recordings of
the user come from Friday's calibration (Settings ▸ Voice ▸ "Calibrate Jarvis…") and are evaluated with `lab.personal`.

## Setup

```bash
cd Tools/WakeWordLab
uv sync                                                   # Python 3.12 environment (PyTorch, ONNX Runtime, sherpa-onnx 1.13.8 …)
(cd ../.. && swift build -c release --product friday-bench) # the shipped sherpa engine, driven exactly as the app drives it
```

One-time data (all public, all into `data/`, which git ignores):

| What | Where it comes from | Licence |
|---|---|---|
| openWakeWord front end + pre-trained "hey jarvis" | github.com/dscripka/openWakeWord release v0.5.1 → `data/downloads/openwakeword/` | Apache-2.0 (front end), CC BY-NC-SA 4.0 (hey jarvis) |
| Piper voices (LibriTTS-R 904 speakers, VCTK 109, five Spanish voices) | github.com/k2-fsa/sherpa-onnx `tts-models` → `data/downloads/piper/` | see each MODEL_CARD |
| Multilingual LibriSpeech Spanish dev/test | huggingface.co/datasets/facebook/multilingual_librispeech → `data/downloads/realspeech/` | CC BY 4.0 |
| LibriSpeech dev-clean / test-clean | openslr.org/12 → `data/downloads/realspeech/LibriSpeech/` | CC BY 4.0 |
| Apple Loops (music) | this Mac's `/Library/Audio/Apple Loops`, converted with `afconvert -f WAVE -d LEI16@16000 -c 1` into `data/music/` | Apple's GarageBand licence (local use only) |

## Pipeline

```bash
uv run python -m lab.build_corpus        # ≈ 8 800 synthetic clips (Edge, macOS say, Kokoro, Piper); resumable
uv run python -m lab.render              # evaluation streams: 10 conditions × positives, negatives, Friday's voice, real speech, music, noise
uv run python -m lab.train features      # augmented training windows (train-split voices only)
uv run python -m lab.train fit --arch dnn --name jarvis-dnn
uv run python -m lab.bench               # every engine over every set → runs/results/*.json
uv run python -m lab.report              # docs tables (docs/WAKE_WORD_BENCHMARK.md data)
```

Splits are by voice: no voice heard in training is ever in a test set, and all macOS `say` voices are held out entirely
(an unseen synthesiser family, "ood"). Synthetic speech is a stand-in: it measures how engines compare and how they
generalise across many voices, accents and conditions, not how well any of them hears *you* — that is what the
calibration recordings and `lab.personal` are for.
