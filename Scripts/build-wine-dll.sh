#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/.build/wine-dll"
CC="${MINGW_CC:-x86_64-w64-mingw32-gcc}"

if ! command -v "${CC}" >/dev/null 2>&1; then
  echo "Error: ${CC} not found. Install it with: brew install mingw-w64" >&2
  exit 1
fi

mkdir -p "${OUT_DIR}"

"${CC}" -shared -O2 -Wall -Wextra \
  -o "${OUT_DIR}/xinput1_4.dll" \
  "${ROOT_DIR}/WindowsBridge/xinput_bridge.c" \
  "${ROOT_DIR}/WindowsBridge/xinput1_4.def" \
  -Wl,--enable-stdcall-fixup \
  -static-libgcc

cp "${OUT_DIR}/xinput1_4.dll" "${OUT_DIR}/xinput1_3.dll"
cp "${OUT_DIR}/xinput1_4.dll" "${OUT_DIR}/xinput9_1_0.dll"

echo "Built Windows XInput bridge DLLs in: ${OUT_DIR}"
ls -lh "${OUT_DIR}"
