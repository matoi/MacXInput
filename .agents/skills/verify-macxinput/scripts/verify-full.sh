#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../../../.." && pwd)"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
EVIDENCE_DIR="${VERIFY_EVIDENCE_DIR:-${ROOT_DIR}/.build/verify-evidence/${TIMESTAMP}-full}"
mkdir -p "${EVIDENCE_DIR}"

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/macxinput-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/macxinput-swift-cache}"

VERIFY_EVIDENCE_DIR="${EVIDENCE_DIR}" "${SCRIPT_DIR}/verify-smoke.sh"

SUMMARY="${EVIDENCE_DIR}/summary.txt"
record() {
  echo "$1" | tee -a "${SUMMARY}"
}

record ""
record "[5/5] Full verification: MacXInput.app release bundle & codesign"
"${ROOT_DIR}/Scripts/build-app.sh" > "${EVIDENCE_DIR}/app-bundle.log" 2>&1

APP_BUNDLE="${ROOT_DIR}/.build/MacXInput.app"
PLIST="${APP_BUNDLE}/Contents/Info.plist"
EXEC_BIN="${APP_BUNDLE}/Contents/MacOS/MacXInputApp"
BUNDLED_DLL_DIR="${APP_BUNDLE}/Contents/Resources/wine-dll"

[[ -x "${EXEC_BIN}" ]]
[[ -f "${PLIST}" ]]
for dll in xinput1_4.dll xinput1_3.dll xinput9_1_0.dll; do
  [[ -f "${BUNDLED_DLL_DIR}/${dll}" ]]
  cmp -s "${ROOT_DIR}/.build/wine-dll/${dll}" "${BUNDLED_DLL_DIR}/${dll}"
done

{
  echo "--- bundled wine-dll ---"
  ls -la "${BUNDLED_DLL_DIR}"
  echo "--- plutil -lint ---"
  plutil -lint "${PLIST}"
  echo "--- codesign --verify ---"
  codesign --verify --verbose=2 "${APP_BUNDLE}"
} >> "${EVIDENCE_DIR}/app-bundle.log" 2>&1

python3 - "${PLIST}" << 'PYEOF'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    p = plistlib.load(f)
assert p.get("CFBundleIdentifier") == "com.matoi.macxinput", f"unexpected bundle id: {p.get('CFBundleIdentifier')}"
assert p.get("CFBundleExecutable") == "MacXInputApp", f"unexpected executable: {p.get('CFBundleExecutable')}"
assert p.get("LSUIElement") is True, "LSUIElement must be true"
assert p.get("LSMinimumSystemVersion") == "14.0", f"unexpected min macOS: {p.get('LSMinimumSystemVersion')}"
PYEOF

record "  PASS: MacXInput.app bundle, Info.plist, and ad-hoc codesign verified (log: app-bundle.log)"
record ""
record "ALL FULL CHECKS PASSED."
