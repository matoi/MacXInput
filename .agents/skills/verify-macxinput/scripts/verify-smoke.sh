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
record "[1/5] swift test --disable-sandbox"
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
record "[2/5] CLI binary checks (.build/debug/macxinput)"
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
record "[3/5] Windows XInput DLL build & PE export check"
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
import re
import sys

text = open(sys.argv[1], "r", encoding="utf-8", errors="replace").read()
expected_ordinals = {
    "XInputGetState": 2,
    "XInputSetState": 3,
    "XInputGetCapabilities": 4,
    "XInputEnable": 5,
    "XInputGetDSoundAudioDeviceGuids": 6,
    "XInputGetBatteryInformation": 7,
    "XInputGetKeystroke": 8,
    "XInputGetAudioDeviceIds": 10,
    "XInputGetStateEx": 100,
}
found = {}
for line in text.splitlines():
    m = re.search(r"\[\s*\d+\]\s+\+base\[\s*(\d+)\]\s+[0-9a-fA-F]+\s+(\S+)", line)
    if m:
        found[m.group(2)] = int(m.group(1))
for sym, expected in expected_ordinals.items():
    assert sym in found, f"Missing exported symbol: {sym}"
    assert found[sym] == expected, f"Wrong ordinal for {sym}: expected {expected}, got {found[sym]}"
PYEOF
record "  PASS: 3 DLLs built and 9 XInput exports verified (log: wine-dll.log, dll-exports.txt)"

# 4. Host-compiled C unit tests (Tests/WindowsBridgeTests/test_xinput_bridge.c)
record ""
record "[4/5] Host C unit tests (Tests/WindowsBridgeTests/test_xinput_bridge.c)"
BRIDGE_TEST_DIR="$(mktemp -d /tmp/macxinput-bridge-test.XXXXXX)"
trap 'rm -rf "${BRIDGE_TEST_DIR}"' EXIT
cc -std=c11 -Wall -Wextra -Werror -I"${ROOT_DIR}" \
  -o "${BRIDGE_TEST_DIR}/test_xinput_bridge" \
  "${ROOT_DIR}/Tests/WindowsBridgeTests/test_xinput_bridge.c" \
  > "${EVIDENCE_DIR}/windows-bridge-tests.log" 2>&1
"${BRIDGE_TEST_DIR}/test_xinput_bridge" >> "${EVIDENCE_DIR}/windows-bridge-tests.log" 2>&1
record "  PASS: Windows bridge host C tests (log: windows-bridge-tests.log)"

# 5. Isolated CrossOver bottle installer E2E tests (Tests/ScriptTests/test_install_wine_dll.sh)
record ""
record "[5/5] Isolated CrossOver bottle installer E2E (Tests/ScriptTests/test_install_wine_dll.sh)"
/bin/bash "${ROOT_DIR}/Tests/ScriptTests/test_install_wine_dll.sh" \
  > "${EVIDENCE_DIR}/install-wine-dll-tests.log" 2>&1
record "  PASS: install-wine-dll.sh E2E suite (log: install-wine-dll-tests.log)"
record ""
record "ALL SMOKE CHECKS PASSED."
