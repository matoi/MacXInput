#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/../../../.." && pwd)"
TIMESTAMP="$(date +%Y%m%d-%H%M%S)"
EVIDENCE_DIR="${VERIFY_EVIDENCE_DIR:-${ROOT_DIR}/.build/verify-evidence/${TIMESTAMP}-smoke}"
mkdir -p "${EVIDENCE_DIR}"

export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/macxinput-clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/macxinput-swift-cache}"

SUMMARY="${EVIDENCE_DIR}/summary.txt"
: > "${SUMMARY}"

record() {
  echo "$1" | tee -a "${SUMMARY}"
}

record "=== MacXInput Smoke Verification ==="
record "Timestamp: ${TIMESTAMP}"
record "Evidence:  ${EVIDENCE_DIR}"

# 1. Swift unit & integration tests (Core + SharedMemoryBridge)
record ""
record "[1/4] swift test --disable-sandbox"
SWIFT_TEST_EXTRA_ARGS=()
DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
if [[ -n "${DEV_DIR}" && -d "${DEV_DIR}/usr/lib/swift/host/plugins/testing" ]]; then
  SWIFT_TEST_EXTRA_ARGS+=(-Xswiftc -plugin-path -Xswiftc "${DEV_DIR}/usr/lib/swift/host/plugins/testing")
fi
(
  cd "${ROOT_DIR}"
  swift test --disable-sandbox "${SWIFT_TEST_EXTRA_ARGS[@]}"
) > "${EVIDENCE_DIR}/swift-test.log" 2>&1
record "  PASS: swift test (log: swift-test.log)"

# 2. CLI real binary checks
record ""
record "[2/4] CLI binary checks (.build/debug/macxinput)"
CLI_BIN="${ROOT_DIR}/.build/debug/macxinput"
if [[ ! -x "${CLI_BIN}" ]]; then
  (cd "${ROOT_DIR}" && swift build --disable-sandbox --product macxinput) >> "${EVIDENCE_DIR}/cli.log" 2>&1
fi

{
  echo "--- macxinput --help ---"
  "${CLI_BIN}" --help
  echo "--- macxinput list ---"
  "${CLI_BIN}" list
} > "${EVIDENCE_DIR}/cli.log" 2>&1

grep -q "macxinput list" "${EVIDENCE_DIR}/cli.log"
grep -q "macxinput bridge" "${EVIDENCE_DIR}/cli.log"

"${CLI_BIN}" dump-default-config > "${EVIDENCE_DIR}/default-config.json"
python3 - "${EVIDENCE_DIR}/default-config.json" << 'PYEOF'
import json, sys
with open(sys.argv[1], "r", encoding="utf-8") as f:
    cfg = json.load(f)
assert isinstance(cfg.get("triggerThreshold"), int) and cfg["triggerThreshold"] > 0, "invalid triggerThreshold"
assert isinstance(cfg.get("leftStickAsDpad"), bool), "invalid leftStickAsDpad"
assert isinstance(cfg.get("stickDeadzone"), int) and cfg["stickDeadzone"] > 0, "invalid stickDeadzone"
bindings = cfg.get("bindings", {})
for req in ("up", "down", "left", "right", "a", "b", "x", "y", "lb", "rb", "lt", "rt", "start", "back"):
    assert req in bindings and isinstance(bindings[req], str) and bindings[req], f"missing binding {req}"
PYEOF

set +e
"${CLI_BIN}" __invalid_subcommand__ >> "${EVIDENCE_DIR}/cli.log" 2>&1
UNKNOWN_RC=$?
set -e
if [[ "${UNKNOWN_RC}" -ne 2 ]]; then
  echo "Expected exit code 2 for unknown CLI command, got ${UNKNOWN_RC}" >&2
  exit 1
fi

# If no physical controller is connected, verify monitor fails cleanly with exit code 1
if grep -q "No X-Input (XUSB FF/5D/01) controllers detected." "${EVIDENCE_DIR}/cli.log"; then
  set +e
  "${CLI_BIN}" monitor >> "${EVIDENCE_DIR}/cli.log" 2>&1
  MON_RC=$?
  set -e
  if [[ "${MON_RC}" -ne 1 ]]; then
    echo "Expected exit code 1 for monitor without controller, got ${MON_RC}" >&2
    exit 1
  fi
fi
record "  PASS: CLI --help, list, dump-default-config JSON, unknown-cmd exit=2 (log: cli.log)"

# 3. Windows XInput bridge DLL build & PE export table verification
record ""
record "[3/4] Windows XInput DLL build & PE export check"
"${ROOT_DIR}/Scripts/build-wine-dll.sh" > "${EVIDENCE_DIR}/wine-dll.log" 2>&1

for dll in xinput1_4.dll xinput1_3.dll xinput9_1_0.dll; do
  if [[ ! -f "${ROOT_DIR}/.build/wine-dll/${dll}" ]]; then
    echo "Missing built DLL: ${dll}" >&2
    exit 1
  fi
done
cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${ROOT_DIR}/.build/wine-dll/xinput1_3.dll"
cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${ROOT_DIR}/.build/wine-dll/xinput9_1_0.dll"

x86_64-w64-mingw32-objdump -p "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" > "${EVIDENCE_DIR}/dll-exports.txt"
python3 - "${EVIDENCE_DIR}/dll-exports.txt" << 'PYEOF'
import sys
text = open(sys.argv[1], "r", encoding="utf-8", errors="replace").read()
required = [
    "XInputEnable",
    "XInputGetState",
    "XInputSetState",
    "XInputGetCapabilities",
    "XInputGetDSoundAudioDeviceGuids",
    "XInputGetBatteryInformation",
    "XInputGetKeystroke",
    "XInputGetAudioDeviceIds",
    "XInputGetStateEx",
]
for sym in required:
    assert sym in text, f"Missing exported symbol: {sym}"
assert "+base[ 100]" in text or "100" in text.split("XInputGetStateEx")[0].splitlines()[-1], "XInputGetStateEx must be ordinal 100"
PYEOF
record "  PASS: 3 DLLs built and 9 XInput exports verified (log: wine-dll.log, dll-exports.txt)"

# 4. Isolated CrossOver bottle install/uninstall E2E
record ""
record "[4/4] Isolated CrossOver bottle install-wine-dll.sh E2E"
TMP_BOTTLES="$(mktemp -d /tmp/macxinput-verify-bottles.XXXXXX)"
trap 'rm -rf "${TMP_BOTTLES}"' EXIT

BOTTLE="${TMP_BOTTLES}/TestBottle"
SYS32="${BOTTLE}/drive_c/windows/system32"
mkdir -p "${SYS32}"
printf "ORIGINAL_14" > "${SYS32}/xinput1_4.dll"
printf "ORIGINAL_13" > "${SYS32}/xinput1_3.dll"
# Intentionally leave xinput9_1_0.dll absent to test .macxinput.absent marker
cat > "${BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF

{
  echo "--- list ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" list --bottles-dir "${TMP_BOTTLES}"
  echo "--- install ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" install TestBottle --bottles-dir "${TMP_BOTTLES}"
  echo "--- user.reg after install ---"
  cat "${BOTTLE}/user.reg"
} > "${EVIDENCE_DIR}/bottle-e2e.log" 2>&1

grep -q -- "- TestBottle" "${EVIDENCE_DIR}/bottle-e2e.log"
cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${SYS32}/xinput1_4.dll"
cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_3.dll" "${SYS32}/xinput1_3.dll"
cmp -s "${ROOT_DIR}/.build/wine-dll/xinput9_1_0.dll" "${SYS32}/xinput9_1_0.dll"
[[ "$(cat "${SYS32}/xinput1_4.dll.macxinput.bak")" == "ORIGINAL_14" ]]
[[ "$(cat "${SYS32}/xinput1_3.dll.macxinput.bak")" == "ORIGINAL_13" ]]
[[ -f "${SYS32}/xinput9_1_0.dll.macxinput.absent" ]]
grep -q '"xinput1_4"="native,builtin"' "${BOTTLE}/user.reg"
grep -q '"xinput1_3"="native,builtin"' "${BOTTLE}/user.reg"
grep -q '"xinput9_1_0"="native,builtin"' "${BOTTLE}/user.reg"
grep -q '"d3d11"="native,builtin"' "${BOTTLE}/user.reg"

{
  echo "--- uninstall ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" uninstall TestBottle --bottles-dir "${TMP_BOTTLES}"
  echo "--- user.reg after uninstall ---"
  cat "${BOTTLE}/user.reg"
} >> "${EVIDENCE_DIR}/bottle-e2e.log" 2>&1

[[ "$(cat "${SYS32}/xinput1_4.dll")" == "ORIGINAL_14" ]]
[[ "$(cat "${SYS32}/xinput1_3.dll")" == "ORIGINAL_13" ]]
[[ ! -e "${SYS32}/xinput9_1_0.dll" ]]
[[ ! -e "${SYS32}/xinput1_4.dll.macxinput.bak" ]]
[[ ! -e "${SYS32}/xinput9_1_0.dll.macxinput.absent" ]]
! grep -q '"xinput1_4"=' "${BOTTLE}/user.reg"
! grep -q '"xinput1_3"=' "${BOTTLE}/user.reg"
! grep -q '"xinput9_1_0"=' "${BOTTLE}/user.reg"
grep -q '"d3d11"="native,builtin"' "${BOTTLE}/user.reg"

record "  PASS: isolated bottle list/install/uninstall & user.reg roundtrip (log: bottle-e2e.log)"
record ""
record "ALL SMOKE CHECKS PASSED."
