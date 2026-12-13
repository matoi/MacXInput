#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../../../.." && pwd)"
STATUS=0

echo "=== MacXInput Verification Doctor ==="
echo "Repo: ${ROOT_DIR}"

check_cmd() {
  local name="$1"
  local required="$2"
  if command -v "${name}" >/dev/null 2>&1; then
    echo "[OK]   command '${name}': $(command -v "${name}")"
  elif [[ "${required}" == "required" ]]; then
    echo "[FAIL] required command '${name}' not found"
    STATUS=1
  else
    echo "[WARN] optional command '${name}' not found"
  fi
}

check_file() {
  local rel="$1"
  if [[ -f "${ROOT_DIR}/${rel}" ]]; then
    echo "[OK]   file '${rel}'"
  else
    echo "[FAIL] missing file '${rel}'"
    STATUS=1
  fi
}

check_cmd swift required
check_cmd python3 required
check_cmd x86_64-w64-mingw32-gcc required
check_cmd x86_64-w64-mingw32-objdump required
check_cmd codesign optional
check_cmd plutil optional

echo "[INFO] $(swift --version | head -n 1)"
if command -v x86_64-w64-mingw32-gcc >/dev/null 2>&1; then
  echo "[INFO] $(x86_64-w64-mingw32-gcc --version | head -n 1)"
fi

check_file "Package.swift"
check_file "Scripts/build-wine-dll.sh"
check_file "Scripts/install-wine-dll.sh"
check_file "Scripts/build-app.sh"
check_file "WindowsBridge/xinput_bridge.c"
check_file "WindowsBridge/xinput1_4.def"
check_file "Tests/WindowsBridgeTests/test_xinput_bridge.c"
check_file "Tests/ScriptTests/test_install_wine_dll.sh"

if [[ -x "${ROOT_DIR}/.build/debug/macxinput" ]]; then
  echo "[OK]   built CLI present: .build/debug/macxinput"
else
  echo "[INFO] built CLI not yet present (will be built by verify-smoke.sh)"
fi

if [[ -f "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" ]]; then
  echo "[OK]   built DLL present: .build/wine-dll/xinput1_4.dll"
else
  echo "[INFO] built DLL not yet present (will be built by verify-smoke.sh)"
fi

if [[ "${STATUS}" -ne 0 ]]; then
  echo "Doctor FAILED."
  exit "${STATUS}"
fi

echo "Doctor PASSED."
