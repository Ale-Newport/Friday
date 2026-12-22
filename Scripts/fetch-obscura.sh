#!/bin/bash
# Fetches the pinned Obscura browser into Vendor/Obscura (git-ignored) and verifies it. Idempotent.
#
#   Scripts/fetch-obscura.sh              # fetch (if needed) and verify
#   Scripts/fetch-obscura.sh --cache DIR  # use DIR/<archive name> instead of the network when its checksum matches
#
# Downloads only the release archive named in Vendor/Obscura/obscura.lock from github.com/h4ckf0r0day/obscura, checks
# its SHA-256 BEFORE extracting it (into a fresh temporary directory), extracts only the `obscura` binary, and checks
# that too. Nothing is installed on a mismatch. Needs no account or key.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR="$ROOT/Vendor/Obscura"
LOCK="$VENDOR/obscura.lock"
CACHE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cache) [[ $# -ge 2 ]] || { echo "error: --cache needs a directory" >&2; exit 2; }; CACHE="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -f "$LOCK" ]] || { echo "error: missing $LOCK" >&2; exit 1; }
[[ "$(uname -m)" == "arm64" ]] || { echo "error: Friday's Obscura build is pinned for Apple silicon (arm64) only" >&2; exit 1; }

VERSION=$(awk '$1 == "VERSION" {print $2}' "$LOCK")
read -r _ _ ARCHIVE ARCHIVE_SHA < <(awk '$1 == "ARCHIVE" && $2 == "arm64"' "$LOCK")
read -r _ _ BINARY_SHA < <(awk '$1 == "BINARY" && $2 == "arm64"' "$LOCK")
sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

TARGET="$VENDOR/obscura"
if [[ -f "$TARGET" && "$(sha256_of "$TARGET")" == "$BINARY_SHA" ]]; then
  echo "Obscura $VERSION is installed and verified."
  exit 0
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
if [[ -n "$CACHE" && -f "$CACHE/$ARCHIVE" && "$(sha256_of "$CACHE/$ARCHIVE")" == "$ARCHIVE_SHA" ]]; then
  cp "$CACHE/$ARCHIVE" "$WORK/$ARCHIVE"
else
  echo "Downloading Obscura $VERSION ($ARCHIVE)…"
  curl --fail --location --silent --show-error --proto '=https' --tlsv1.2 \
    -o "$WORK/$ARCHIVE" "https://github.com/h4ckf0r0day/obscura/releases/download/v$VERSION/$ARCHIVE"
fi
GOT=$(sha256_of "$WORK/$ARCHIVE")
[[ "$GOT" == "$ARCHIVE_SHA" ]] || { echo "error: $ARCHIVE has SHA-256 $GOT, expected $ARCHIVE_SHA — not installed" >&2; exit 1; }
mkdir "$WORK/x"
tar -xzf "$WORK/$ARCHIVE" -C "$WORK/x" obscura
GOT=$(sha256_of "$WORK/x/obscura")
[[ "$GOT" == "$BINARY_SHA" ]] || { echo "error: the obscura binary has SHA-256 $GOT, expected $BINARY_SHA — not installed" >&2; exit 1; }
chmod 755 "$WORK/x/obscura"
mv "$WORK/x/obscura" "$TARGET"
echo "Installed Obscura $VERSION (Apache-2.0) at Vendor/Obscura/obscura."
