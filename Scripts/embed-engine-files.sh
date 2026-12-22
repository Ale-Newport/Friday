#!/bin/bash
# Xcode build phase: copies the native speech libraries, the wake-word and speech models, and the browser sidecar into
# Friday.app, and signs the libraries. Missing optional pieces produce a note, never a failed build: a fresh clone builds,
# and the app explains at runtime what is not installed.
set -euo pipefail

APP="${TARGET_BUILD_DIR}/${FULL_PRODUCT_NAME}"
FRAMEWORKS="${APP}/Contents/Frameworks"
ENGINES="${APP}/Contents/Resources/Engines"
SPEECH="${APP}/Contents/Resources/Speech"
BACKEND="${APP}/Contents/Resources/backend"
IDENTITY="${EXPANDED_CODE_SIGN_IDENTITY:-}"

# With a real identity, only Release builds ask Apple's timestamp server (needed for notarisation; needs the network).
# Debug builds, or FRIDAY_CODESIGN_TIMESTAMP=0 in the environment, sign without a timestamp so the app builds offline.
sign() {
  if [[ -z "${IDENTITY}" || "${IDENTITY}" == "-" ]]; then
    codesign --force --sign - --timestamp=none "$1"
  elif [[ "${CONFIGURATION:-Debug}" == "Release" && "${FRIDAY_CODESIGN_TIMESTAMP:-1}" != "0" ]]; then
    codesign --force --sign "${IDENTITY}" --options runtime --timestamp "$1"
  else
    codesign --force --sign "${IDENTITY}" --options runtime --timestamp=none "$1"
  fi
}

mkdir -p "${FRAMEWORKS}" "${ENGINES}" "${SPEECH}"

# --- sherpa-onnx: wake word, Kokoro text-to-speech, Silero voice activity (one library) ----------------------------
SHERPA="${SRCROOT}/Vendor/SherpaOnnx"
SHERPA_MODEL="${SHERPA}/models/sherpa-kws"
if [[ -f "${SHERPA}/lib/libsherpa-onnx-c-api.dylib" && -f "${SHERPA}/lib/libonnxruntime.dylib" && -f "${SHERPA_MODEL}/tokens.txt" ]]; then
  cp -f "${SHERPA}/lib/libsherpa-onnx-c-api.dylib" "${FRAMEWORKS}/libsherpa-onnx-c-api.dylib"
  cp -f "${SHERPA}/lib/libonnxruntime.dylib" "${FRAMEWORKS}/libonnxruntime.dylib"
  sign "${FRAMEWORKS}/libsherpa-onnx-c-api.dylib"
  sign "${FRAMEWORKS}/libonnxruntime.dylib"
  mkdir -p "${ENGINES}/sherpa-kws"
  while read -r name; do
    cp -f "${SHERPA_MODEL}/${name}" "${ENGINES}/sherpa-kws/${name}"
  done < <(awk '$1=="EXTRACT" && $4 ~ /^models\/sherpa-kws\//{n=split($4, parts, "/"); print parts[n]}' "${SHERPA}/sherpa.lock")
  echo "Embedded the sherpa-onnx library and the wake-word model"
else
  echo "warning: Vendor/SherpaOnnx is incomplete — run Scripts/fetch-sherpa.sh. The app builds, but the wake word and Kokoro will show as not installed."
fi

# --- Neural "Jarvis" engine: openWakeWord's front end (Vendor/NeuralWakeWord) + Friday's classifier (Models/WakeWord) --
NEURAL="${SRCROOT}/Vendor/NeuralWakeWord/models"
CLASSIFIER="${SRCROOT}/Models/WakeWord"
if [[ -f "${NEURAL}/melspectrogram.onnx" && -f "${NEURAL}/embedding_model.onnx" && -f "${CLASSIFIER}/jarvis.onnx" ]]; then
  mkdir -p "${ENGINES}/neural-jarvis"
  cp -f "${NEURAL}/melspectrogram.onnx" "${NEURAL}/embedding_model.onnx" "${ENGINES}/neural-jarvis/"
  cp -f "${CLASSIFIER}/jarvis.onnx" "${ENGINES}/neural-jarvis/jarvis.onnx"
  [[ -f "${CLASSIFIER}/jarvis.json" ]] && cp -f "${CLASSIFIER}/jarvis.json" "${ENGINES}/neural-jarvis/jarvis.json"
  [[ -f "${CLASSIFIER}/hard-negatives.f32" ]] && cp -f "${CLASSIFIER}/hard-negatives.f32" "${ENGINES}/neural-jarvis/hard-negatives.f32"
  [[ -f "${CLASSIFIER}/verifier.onnx" ]] && cp -f "${CLASSIFIER}/verifier.onnx" "${ENGINES}/neural-jarvis/verifier.onnx"
  echo "Embedded the neural wake-word models"
else
  echo "note: the neural wake-word models are missing — run Scripts/fetch-neural-wakeword.sh (Friday falls back to sherpa-onnx)."
fi

# --- Speech models: Kokoro (multilingual), Piper, Smart Turn and Silero VAD ------------------------------------------
SPEECH_SRC="${SRCROOT}/Vendor/Speech"
if [[ -d "${SPEECH_SRC}/kokoro-multi-lang-v1_0" ]]; then
  rsync -a --delete "${SPEECH_SRC}/kokoro-multi-lang-v1_0/" "${SPEECH}/kokoro-multi-lang-v1_0/"
  echo "Embedded Kokoro"
else
  echo "note: Vendor/Speech/kokoro-multi-lang-v1_0 is missing — run Scripts/fetch-speech-models.sh (Friday falls back to Apple voices)."
fi
if [[ -d "${SPEECH_SRC}/piper-es_ES-miro-high" ]]; then
  rsync -a --delete "${SPEECH_SRC}/piper-es_ES-miro-high/" "${SPEECH}/piper-es_ES-miro-high/"
  echo "Embedded the Piper Spanish voice"
else
  echo "note: Vendor/Speech/piper-es_ES-miro-high is missing — run Scripts/fetch-speech-models.sh (offline Spanish falls back to Kokoro)."
fi
if [[ -f "${SPEECH_SRC}/smart-turn-v3.2/smart-turn-v3.2-cpu.onnx" ]]; then
  rsync -a --delete "${SPEECH_SRC}/smart-turn-v3.2/" "${SPEECH}/smart-turn-v3.2/"
  echo "Embedded the end-of-turn model"
else
  echo "note: Vendor/Speech/smart-turn-v3.2 is missing — run Scripts/fetch-speech-models.sh (turns end on silence and words alone)."
fi
if [[ -f "${SPEECH_SRC}/silero_vad.onnx" ]]; then
  cp -f "${SPEECH_SRC}/silero_vad.onnx" "${SPEECH}/silero_vad.onnx"
else
  echo "note: Vendor/Speech/silero_vad.onnx is missing — run Scripts/fetch-speech-models.sh (Friday uses energy-based endpointing)."
fi

# --- Porcupine (optional, paid key) ------------------------------------------------------------------------------
VENDOR="${SRCROOT}/Vendor/Porcupine"
if [[ -f "${VENDOR}/lib/libpv_porcupine.dylib" && -f "${VENDOR}/models/porcupine_params.pv" && -f "${VENDOR}/keywords/jarvis_mac.ppn" ]]; then
  cp -f "${VENDOR}/lib/libpv_porcupine.dylib" "${FRAMEWORKS}/libpv_porcupine.dylib"
  cp -f "${VENDOR}/models/porcupine_params.pv" "${ENGINES}/porcupine_params.pv"
  cp -f "${VENDOR}/keywords/jarvis_mac.ppn" "${ENGINES}/jarvis_mac.ppn"
  sign "${FRAMEWORKS}/libpv_porcupine.dylib"
fi

# --- Obscura: the browser engine (Release; the Debug app runs Vendor/Obscura/obscura in place) -----------------------
# Its pinned SHA-256 is checked before it is copied: signing it into the bundle changes the file's hash, after which
# the app's own signature is what protects it (Sidecar/jarvis/obscura.py trusts a signed copy inside Friday.app).
OBSCURA="${SRCROOT}/Vendor/Obscura"
if [[ "${CONFIGURATION:-Debug}" == "Release" && -x "${OBSCURA}/obscura" ]]; then
  expected=$(awk '$1=="BINARY" && $2=="arm64"{print $3}' "${OBSCURA}/obscura.lock")
  actual=$(shasum -a 256 "${OBSCURA}/obscura" | awk '{print $1}')
  if [[ -z "${expected}" || "${actual}" != "${expected}" ]]; then
    echo "error: Vendor/Obscura/obscura does not match its pinned SHA-256 (${actual}); run Scripts/fetch-obscura.sh again." >&2
    exit 1
  fi
  mkdir -p "${APP}/Contents/Helpers"
  cp -f "${OBSCURA}/obscura" "${APP}/Contents/Helpers/obscura"
  sign "${APP}/Contents/Helpers/obscura"
  echo "Embedded Obscura $(awk '$1=="VERSION"{print $2}' "${OBSCURA}/obscura.lock") (checked against its pinned SHA-256)"
elif [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  echo "note: Vendor/Obscura/obscura not found — run Scripts/fetch-obscura.sh to embed the browser engine (otherwise Friday downloads the pinned build on first use)."
fi

# --- PersonaPlex helper (optional, experimental; Release — the Debug app runs Vendor/PersonaPlex/bin in place) -------
# Only when it was built (Scripts/build-personaplex.sh): the helper and MLX's Metal kernels, which MLX looks for in
# Resources/ beside the executable. The model is never embedded: the person installs it from Settings.
PERSONAPLEX="${SRCROOT}/Vendor/PersonaPlex/bin"
if [[ "${CONFIGURATION:-Debug}" == "Release" && -x "${PERSONAPLEX}/friday-personaplex" && -f "${PERSONAPLEX}/Resources/mlx.metallib" ]]; then
  mkdir -p "${APP}/Contents/Resources/PersonaPlex/Resources"
  cp -f "${PERSONAPLEX}/friday-personaplex" "${APP}/Contents/Resources/PersonaPlex/friday-personaplex"
  cp -f "${PERSONAPLEX}/Resources/mlx.metallib" "${APP}/Contents/Resources/PersonaPlex/Resources/mlx.metallib"
  cp -f "${PERSONAPLEX}/speech-swift-LICENSE" "${APP}/Contents/Resources/PersonaPlex/speech-swift-LICENSE"
  sign "${APP}/Contents/Resources/PersonaPlex/friday-personaplex"
  echo "Embedded the PersonaPlex helper (speech-swift $(cat "${PERSONAPLEX}/COMMIT" 2>/dev/null))"
fi

# --- Browser sidecar (packaged PyInstaller build, Release) ---------------------------------------------------------
SIDECAR_DIST="${SRCROOT}/Sidecar/dist/jarvis-backend"
if [[ "${CONFIGURATION:-Debug}" == "Release" && -x "${SIDECAR_DIST}/jarvis-backend" ]]; then
  rsync -a --delete "${SIDECAR_DIST}/" "${BACKEND}/"
  echo "Embedded the packaged browser sidecar"
elif [[ "${CONFIGURATION:-Debug}" == "Release" ]]; then
  echo "note: Sidecar/dist/jarvis-backend not found — run Scripts/package-sidecar.sh to embed the browser agent in the Release app (the Debug app uses Sidecar/.venv directly)."
fi
