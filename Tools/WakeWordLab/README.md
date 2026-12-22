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
| Multilingual LibriSpeech Spanish **train** shards 00, 01, 02, 10, 19, 28 (≈ 30 h each; stage-2 training and validation) | same dataset, `spanish/train-000NN-of-00048.parquet` → `data/downloads/realspeech/mls_spanish_train-NN.parquet` | CC BY 4.0 |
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

Second stage (December 2026) — a verifier that looks again at the last 1.5 s of sound whenever the first stage would
fire:

```bash
uv run python -m lab.extra_negatives synth     # 2 324 local clips of the look-alikes («ya ves», «Javi», «llevarlos», "Charles", "Harvey"…), split by voice
uv run python -m lab.extra_negatives render    # data/eval/neg-extra-test+ood-{clean,quiet,loud}
uv run python -m lab.stage2 mine --parts train-mls-00,train-mls-01,train-mls-10,train-mls-19,train-english,train-music-noise
uv run python -m lab.stage2 mine --parts train-clips,val-clips,val-mls   # every candidate the first stage raises, plus positives and easy negatives
uv run python -m lab.stage2 fit --name verifier-r1                       # TC-ResNet on 150 mel frames; picks the epoch on validation only
uv run python -m lab.stage2 bench --name verifier-r1                     # the cascade on every evaluation set, both thresholds swept
uv run python -m lab.stage2_report --name verifier-r1 --svg ../../docs/assets/wake-word-det.svg   # picks T on validation only; test numbers, DET curves
uv run python -m lab.stage2 export --name verifier-r1 --threshold T      # → Models/WakeWord/verifier.onnx + jarvis.json + the Swift parity fixture
```

Mining keeps the mel frames that end at each first-stage step whose score reaches 0.05, so the verifier learns exactly
the cases the first stage gets wrong. Training speakers (MLS shards 00/01/10/19, the train-split synthetic voices) never
appear in validation (shards 02/28 minus any shared speaker) or in the test sets the benchmark reports.

Splits are by voice: no voice heard in training is ever in a test set, and all macOS `say` voices are held out entirely
(an unseen synthesiser family, "ood"). Synthetic speech is a stand-in: it measures how engines compare and how they
generalise across many voices, accents and conditions, not how well any of them hears *you* — that is what the
calibration recordings and `lab.personal` are for.
