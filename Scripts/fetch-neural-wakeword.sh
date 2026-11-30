#!/bin/bash
# Downloads the front-end models of the neural "Jarvis" engine (openWakeWord's mel spectrogram and speech embedding)
# into Vendor/NeuralWakeWord, verified against Vendor/NeuralWakeWord/neural.lock. The classifier itself is in the
# repository (Models/WakeWord/jarvis.onnx); ONNX Runtime comes with sherpa-onnx (Scripts/fetch-sherpa.sh).
#
# Usage: Scripts/fetch-neural-wakeword.sh [--force]
set -euo pipefail
cd "$(dirname "$0")/.."
VENDOR=Vendor/NeuralWakeWord
LOCK="$VENDOR/neural.lock"
FORCE=${1:-}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
while read -r kind digest url destination; do
  [[ "$kind" == "FILE" ]] || continue
  target="$VENDOR/$destination"
  if [[ -f "$target" && "$FORCE" != "--force" ]] && [[ "$(shasum -a 256 "$target" | cut -d' ' -f1)" == "$digest" ]]; then
    echo "ok   $destination"
    continue
  fi
  curl -sSfL --retry 3 -o "$tmp/download" "$url"
  actual=$(shasum -a 256 "$tmp/download" | cut -d' ' -f1)
  if [[ "$actual" != "$digest" ]]; then
    echo "error: $url has SHA-256 $actual, expected $digest — nothing installed" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$target")"
  mv "$tmp/download" "$target"
  echo "got  $destination"
done < "$LOCK"
