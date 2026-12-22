# Notices

Friday is © 2026 Alejandro Newport Diaz, MIT licence (see [LICENSE](LICENSE)). It incorporates and builds on:

* **Speech**, **Apple-Integrations**, **Jarvis** — the author's earlier projects, merged here (see docs/INTEGRATION_AUDIT.md).
* **openWakeWord** front end (Apache-2.0; github.com/dscripka/openWakeWord v0.5.1): `melspectrogram.onnx` and
  `embedding_model.onnx` (Google's speech_embedding, Apache-2.0), downloaded and verified by
  `Scripts/fetch-neural-wakeword.sh`. Friday's own wake-word classifier (`Models/WakeWord/jarvis.onnx`) was trained in
  `Tools/WakeWordLab` on synthetic speech (Microsoft Edge "Read aloud" voices, macOS voices only for testing, Kokoro,
  Piper voices incl. LibriTTS-R and VCTK speakers) and on Multilingual LibriSpeech / LibriSpeech (CC BY 4.0) as negatives.
  openWakeWord's own pre-trained wake words (CC BY-NC-SA 4.0) were only benchmarked, not shipped. The second-stage
  verifier (`Models/WakeWord/verifier.onnx`) was trained the same way, with real Spanish speech from the Multilingual
  LibriSpeech Spanish *train* shards 00, 01, 10 and 19 (CC BY 4.0; Pratap et al., 2020) and English from LibriSpeech
  dev-clean (CC BY 4.0) as negatives; its evaluation uses other MLS shards and test sets.
* **ONNX Runtime C API headers** (MIT) — `Sources/COnnxRuntime/vendor/` (from Homebrew's onnxruntime 1.32.0 bottle,
  unmodified), used to call the ONNX Runtime that ships with sherpa-onnx.
* **sherpa-onnx** (Apache-2.0) and **ONNX Runtime** (MIT) — `Vendor/SherpaOnnx` (library, downloaded and verified by
  `Scripts/fetch-sherpa.sh`); the keyword-spotting model from the sherpa-onnx `kws-models` release.
  **Licensing note:** Friday vendors the *full* sherpa-onnx build (text-to-speech enabled), which links
  **espeak-ng** and **piper-phonemize** (GPL-3.0-or-later). Friday loads that library at runtime with `dlopen`; it is
  not modified. If you distribute Friday, review the GPL's terms for the bundled library, or re-pin
  `Vendor/SherpaOnnx/sherpa.lock` to the `-no-tts` build (Apache-2.0/MIT only) and use Apple voices for speech.
* **Kokoro-82M** (Apache-2.0, hexgrad) as exported by sherpa-onnx (`kokoro-multi-lang-v1_0`), with **espeak-ng data**
  (GPL-3.0-or-later; data files used unmodified for Spanish and other non-English phonemization) — `Vendor/Speech`.
* **Piper voice es_ES "miro"** (OpenVoiceOS, as exported by sherpa-onnx `vits-piper-es_ES-miro-high`) —
  **CC BY-NC-SA 4.0**: free to use and share for non-commercial purposes, with attribution and under the same licence;
  `Vendor/Speech/piper-es_ES-miro-high/README.md` has the terms. Friday is non-commercial; anyone redistributing it
  commercially must drop this voice (Kokoro and Apple voices remain).
* **Silero VAD** (MIT) — `Vendor/Speech/silero_vad.onnx`.
* **Smart Turn v3.2** (BSD-2-Clause, Daily / pipecat-ai; huggingface.co/pipecat-ai/smart-turn-v3 at a fixed commit,
  pinned in `Vendor/Speech/speech.lock`) — the end-of-turn model, `Vendor/Speech/smart-turn-v3.2/`, run unmodified by
  `Sources/SmartTurnBackend` (its encoder derives from OpenAI Whisper-tiny, MIT).
* **Laya** (Convai Innovations, Apache-2.0) and **laya-mlx** (Apache-2.0) — used by the sidecar; checkpoint
  `aac6fef/laya-typed-decisions-mlx` downloaded on demand.
* **jev-ultrafast**, **laya-ultrafast**, **browser-harness** (MIT, Browser Use) — the observed-action browser
  architecture and in-page runtime in `Sidecar/jarvis/page.js`, `policy.py`, `browser.py`, `chrome.py` (see `Sidecar/NOTICE`).
* **atticus-mac** (MIT, © 2026 SaarthurR) and **Plip** (MIT, © 2026 Hussain) — Accessibility, window, screenshot,
  permissions and overlay helpers adapted in `Sources/FridayComputer` (see `NOTICE-ATTICUS.md` for the exact pieces and
  the licence texts).
* FastAPI/Starlette/uvicorn (BSD), httpx (BSD), websockets (BSD), huggingface-hub (Apache-2.0), keyring (MIT),
  pydantic (MIT), MLX (MIT), certifi and tqdm (MPL-2.0, unmodified) — sidecar dependencies; the release zip's
  `Licenses/python-packages.md` lists every bundled package with its licence text.
* **Obscura** 0.2.9 (Apache-2.0, github.com/h4ckf0r0day/obscura) — the browser agent's headless engine, the unmodified
  release binary `obscura-aarch64-macos`, downloaded and verified by `Scripts/fetch-obscura.sh` (pinned SHA-256) and
  embedded in release builds as `Contents/Helpers/obscura`; licence text in `Vendor/Obscura/LICENSE` (the release zip's
  `Licenses/obscura-LICENSE.txt`). The binary statically includes V8 (BSD-3-Clause) and Rust crates under the
  permissive licences Obscura's `deny.toml` admits (MIT, Apache-2.0, BSD, ISC, Zlib, Unicode-3.0, MPL-2.0, BSL-1.0,
  CDLA-Permissive-2.0, IJG); their source is the project's `v0.2.9` tag.
* **edge-tts** (LGPL-3.0; one file MIT) — the online neural voices in the sidecar. The release app ships it as plain,
  replaceable `.py` files.
* Optional, only when built with `make personaplex`: the `friday-personaplex` helper (Helpers/PersonaPlex) is built
  from **speech-swift** (Apache-2.0, github.com/soniqo/speech-swift at the commit in Vendor/PersonaPlex/personaplex.lock,
  with Friday's patches in Helpers/PersonaPlex/patches) and **MLX Swift** (MIT); a Release app built after it embeds the
  helper, MLX's Metal kernels and speech-swift's licence. The PersonaPlex model it runs is never shipped: the person
  installs `aufklarer/PersonaPlex-7B-MLX-4bit` (CC-BY-NC-4.0 — non-commercial; converted from NVIDIA's
  `nvidia/personaplex-7b-v1`, NVIDIA Open Model License) from Settings, or links a copy they already downloaded.
* Measurement tools only, not part of the app: `Tools/SpeechToSpeech/PersonaPlexBench` builds against
  **speech-swift** (Apache-2.0, github.com/soniqo/speech-swift at a fixed commit) and MLX Swift (MIT), and loads the
  PersonaPlex MLX weights `aufklarer/PersonaPlex-7B-MLX-4bit`/`-8bit` (CC-BY-NC-4.0; converted from NVIDIA's
  `nvidia/personaplex-7b-v1`, NVIDIA Open Model License); `bench_moshi.py` uses `moshi_mlx` (MIT) and
  `kyutai/moshiko-mlx-q4` (CC-BY-4.0). The person running them downloads the weights; Friday distributes none.

**Binary releases** attach the exact corresponding source of the GPL/LGPL components (espeak-ng and piper-phonemize
at the commits sherpa-onnx v1.13.8 builds from, and the edge-tts sdist) and the licence texts, fetched and
checksum-verified by `Scripts/fetch-corresponding-source.sh`.

Apple frameworks (SpeechAnalyzer, AVFoundation, EventKit, ScreenCaptureKit, Vision, FoundationModels) are used under
the macOS SDK licence.
