#!/bin/bash
# Builds friday-personaplex (Helpers/PersonaPlex): the optional, experimental PersonaPlex conversation engine (English
# only; docs/PERSONAPLEX_EVALUATION.md). Fetches soniqo/speech-swift at the commit pinned in
# Vendor/PersonaPlex/personaplex.lock, checks it, applies Helpers/PersonaPlex/patches, and builds the helper and MLX's
# Metal library into Vendor/PersonaPlex/bin. Friday's own build never needs this: without it the engine is simply not
# offered. Needs Xcode with its Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOCK="${ROOT}/Vendor/PersonaPlex/personaplex.lock"
REPO=$(awk '$1=="REPO"{print $2}' "${LOCK}")
COMMIT=$(awk '$1=="COMMIT"{print $2}' "${LOCK}")
SRC="${ROOT}/Vendor/PersonaPlex/speech-swift"
HELPER="${ROOT}/Helpers/PersonaPlex"
OUT="${ROOT}/Vendor/PersonaPlex/bin"

if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
  echo "error: Xcode's Metal Toolchain is missing (MLX compiles its GPU kernels with it). Install it with:" >&2
  echo "  xcodebuild -downloadComponent MetalToolchain" >&2
  exit 1
fi

# Exactly the pinned commit, with Friday's patches applied afresh every time.
if [[ ! -d "${SRC}/.git" ]]; then
  git init -q "${SRC}"
  git -C "${SRC}" remote add origin "${REPO}"
fi
if ! git -C "${SRC}" cat-file -e "${COMMIT}^{commit}" 2>/dev/null; then
  git -C "${SRC}" fetch -q --depth 1 "${REPO}" "${COMMIT}"
fi
git -C "${SRC}" checkout -q --force --detach "${COMMIT}"
git -C "${SRC}" clean -qfdx
if [[ "$(git -C "${SRC}" rev-parse HEAD)" != "${COMMIT}" ]]; then
  echo "error: speech-swift is not at the pinned commit ${COMMIT}" >&2
  exit 1
fi
for patch in "${HELPER}"/patches/*.patch; do
  git -C "${SRC}" apply --whitespace=nowarn "${patch}"
  echo "applied $(basename "${patch}")"
done

swift build -c release --disable-sandbox --package-path "${HELPER}" --product friday-personaplex
BUILD_DIR="${HELPER}/.build" "${SRC}/scripts/build_mlx_metallib.sh" release

# MLX looks for its kernels next to the executable, or in Resources/ beside it.
mkdir -p "${OUT}/Resources"
cp -f "${HELPER}/.build/release/friday-personaplex" "${OUT}/friday-personaplex"
cp -f "${HELPER}/.build/release/mlx.metallib" "${OUT}/Resources/mlx.metallib"
cp -f "${SRC}/LICENSE" "${OUT}/speech-swift-LICENSE"
echo "${COMMIT}" > "${OUT}/COMMIT"
echo "Built ${OUT}/friday-personaplex (speech-swift ${COMMIT})"
