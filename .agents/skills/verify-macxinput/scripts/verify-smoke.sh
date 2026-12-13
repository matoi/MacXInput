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

# 4. Host-compiled C unit test for pure slot-merging logic
record ""
record "[4/5] Host C unit test for slot merge routing"
SLOT_TEST_DIR="$(mktemp -d /tmp/macxinput-slot-test.XXXXXX)"
trap 'rm -rf "${TMP_BOTTLES:-}" "${SLOT_TEST_DIR}"' EXIT
cat > "${SLOT_TEST_DIR}/slot_route_test.c" << EOF
#define MXIP_HOST_TEST
#include "${ROOT_DIR}/WindowsBridge/xinput_bridge.c"

#include <assert.h>
#include <stdio.h>

static void expect_route_ex(
    DWORD index,
    const uint32_t *connected,
    const uint32_t *route_specs,
    uint32_t flags,
    uint32_t wine_mask,
    int expected_target,
    DWORD expected_index
) {
    MXSlotRoute route = resolve_slot_route_ex(
        index, connected, route_specs, MXIP_MAX_SLOTS, flags, wine_mask
    );
    assert(route.target == expected_target);
    assert(route.index == expected_index);
}

static void expect_legacy(
    DWORD index,
    const uint32_t *connected,
    int expected_target,
    DWORD expected_index
) {
    MXSlotRoute route = resolve_slot_route(index, connected, MXIP_MAX_SLOTS);
    assert(route.target == expected_target);
    assert(route.index == expected_index);
}

int main(void) {
    uint32_t none[MXIP_MAX_SLOTS] = {0, 0, 0, 0};
    uint32_t slot0[MXIP_MAX_SLOTS] = {1, 0, 0, 0};
    uint32_t sparse[MXIP_MAX_SLOTS] = {1, 0, 1, 0};
    uint32_t all[MXIP_MAX_SLOTS] = {1, 1, 1, 1};
    uint32_t explicit_routes[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE | (1U << 8),
        MXIP_ROUTE_SHM,
        MXIP_ROUTE_WINE,
        MXIP_ROUTE_NONE
    };
    uint32_t mixed_routes[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    uint32_t invalid_source[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_SHM | (4U << 8), MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    uint32_t invalid_wine_source[MXIP_MAX_SLOTS] = {
        MXIP_ROUTE_WINE | (4U << 8), MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    uint32_t unknown_kind[MXIP_MAX_SLOTS] = {
        0x99U, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO, MXIP_ROUTE_AUTO
    };
    DWORD i;

    assert(sizeof(SharedMemoryBlock) == 144);
    assert(offsetof(SharedHeader, flags) == 12);
    assert(offsetof(SharedSlot, routeSpec) == 24);
    assert(offsetof(SharedSlot, wineFeedback) == 28);
    assert(MXIP_TARGET_NONE == 0 && MXIP_TARGET_SHM == 1 && MXIP_TARGET_WINE == 2);

    /* Missing shared memory always passes through to the same Wine index. */
    for (i = 0; i <= MXIP_MAX_SLOTS; ++i) {
        expect_route_ex(i, NULL, NULL, 0, 0, MXIP_TARGET_WINE, i);
    }

    /* Legacy AUTO behavior remains 1:1 SHM plus compacted Wine fallback. */
    for (i = 0; i < MXIP_MAX_SLOTS; ++i) {
        expect_legacy(i, none, MXIP_TARGET_WINE, i);
    }
    expect_legacy(0, slot0, MXIP_TARGET_SHM, 0);
    expect_legacy(1, slot0, MXIP_TARGET_WINE, 0);
    expect_legacy(2, slot0, MXIP_TARGET_WINE, 1);
    expect_legacy(3, slot0, MXIP_TARGET_WINE, 2);
    expect_legacy(0, sparse, MXIP_TARGET_SHM, 0);
    expect_legacy(1, sparse, MXIP_TARGET_WINE, 0);
    expect_legacy(2, sparse, MXIP_TARGET_SHM, 2);
    expect_legacy(3, sparse, MXIP_TARGET_WINE, 1);
    for (i = 0; i < MXIP_MAX_SLOTS; ++i) {
        expect_legacy(i, all, MXIP_TARGET_SHM, i);
    }

    /* Gapped Wine native indices are filled by connection mask, not compacted. */
    expect_route_ex(0, none, NULL, 0, 0x2U, MXIP_TARGET_WINE, 1);

    /* Wine Native First consumes Wine 0 before assigning connected SHM 0. */
    expect_route_ex(0, slot0, NULL, MXIP_FLAG_WINE_PRIORITY, 0x1U, MXIP_TARGET_WINE, 0);
    expect_route_ex(1, slot0, NULL, MXIP_FLAG_WINE_PRIORITY, 0x1U, MXIP_TARGET_SHM, 0);

    /* Explicit routes form an arbitrary exact permutation and can disable P4. */
    expect_route_ex(0, all, explicit_routes, 0, 0, MXIP_TARGET_WINE, 1);
    expect_route_ex(1, all, explicit_routes, 0, 0, MXIP_TARGET_SHM, 0);
    expect_route_ex(2, all, explicit_routes, 0, 0, MXIP_TARGET_WINE, 0);
    expect_route_ex(3, all, explicit_routes, 0, 0, MXIP_TARGET_NONE, 3);

    /* Explicit Wine 0 is reserved before AUTO P2 receives connected SHM 0. */
    expect_route_ex(0, slot0, mixed_routes, 0, 0, MXIP_TARGET_WINE, 0);
    expect_route_ex(1, slot0, mixed_routes, 0, 0, MXIP_TARGET_SHM, 0);

    /* Out-of-range players, invalid source indices, and unknown kinds are safe. */
    expect_route_ex(4, all, NULL, 0, 0, MXIP_TARGET_NONE, 4);
    expect_route_ex(0, all, invalid_source, 0, 0, MXIP_TARGET_NONE, 0);
    expect_route_ex(0, all, invalid_wine_source, 0, 0, MXIP_TARGET_NONE, 0);
    expect_route_ex(0, all, unknown_kind, 0, 0, MXIP_TARGET_NONE, 0);

    printf("slot route tests passed\n");
    return 0;
}
EOF
cc -std=c11 -Wall -Wextra -o "${SLOT_TEST_DIR}/slot_route_test" \
  "${SLOT_TEST_DIR}/slot_route_test.c" > "${EVIDENCE_DIR}/slot-route.log" 2>&1
"${SLOT_TEST_DIR}/slot_route_test" >> "${EVIDENCE_DIR}/slot-route.log" 2>&1
record "  PASS: slot merge equivalence classes (log: slot-route.log)"

# 5. Isolated CrossOver bottle install/status/uninstall E2E
record ""
record "[5/5] Isolated CrossOver bottle install/status/uninstall E2E"
TMP_BOTTLES="$(mktemp -d /tmp/macxinput-verify-bottles.XXXXXX)"

BOTTLE="${TMP_BOTTLES}/TestBottle"
SYS32="${BOTTLE}/drive_c/windows/system32"
mkdir -p "${SYS32}"
printf "ORIGINAL_14" > "${SYS32}/xinput1_4.dll"
printf "ORIGINAL_13" > "${SYS32}/xinput1_3.dll"
# Intentionally leave xinput9_1_0.dll absent to test .macxinput.absent marker
WINE_XINPUT="${TMP_BOTTLES}/wine-xinput1_4.dll"
printf "WINE_ORIGINAL_XINPUT14" > "${WINE_XINPUT}"
cat > "${BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF

{
  echo "--- list ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" list --bottles-dir "${TMP_BOTTLES}"
  echo "--- install ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" install TestBottle \
    --bottles-dir "${TMP_BOTTLES}" --crossover-xinput "${WINE_XINPUT}"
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
[[ -L "${SYS32}/xinput1_4_wine.dll" ]]
[[ "$(readlink "${SYS32}/xinput1_4_wine.dll")" == "${WINE_XINPUT}" ]]
[[ -f "${BOTTLE}/.macxinput-bridge.json" ]]

python3 - "${BOTTLE}/.macxinput-bridge.json" \
  "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${WINE_XINPUT}" << 'PYEOF'
import hashlib
import json
import sys

manifest_path, bridge_path, source_path = sys.argv[1:4]
with open(manifest_path, "r", encoding="utf-8") as f:
    meta = json.load(f)
with open(bridge_path, "rb") as f:
    bridge_sha = hashlib.sha256(f.read()).hexdigest()
with open(source_path, "rb") as f:
    source_sha = hashlib.sha256(f.read()).hexdigest()
assert meta["version"] == 1, meta
assert meta["bridgeDllSha256"] == bridge_sha, meta
assert meta["fallbackMode"] == "symlink", meta
assert meta["fallbackTarget"] == source_path, meta
assert meta["fallbackSha256"] == source_sha, meta
PYEOF

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status TestBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-healthy.log" 2>&1
STATUS_HEALTHY_RC=$?
set -e
[[ "${STATUS_HEALTHY_RC}" -eq 0 ]]
grep -q "OK" "${EVIDENCE_DIR}/status-healthy.log"

mv "${WINE_XINPUT}" "${WINE_XINPUT}.moved"
set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status TestBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-broken-symlink.log" 2>&1
STATUS_BROKEN_RC=$?
set -e
mv "${WINE_XINPUT}.moved" "${WINE_XINPUT}"
[[ "${STATUS_BROKEN_RC}" -eq 1 ]]
grep -q "ISSUE" "${EVIDENCE_DIR}/status-broken-symlink.log"
grep -q "broken fallback symlink" "${EVIDENCE_DIR}/status-broken-symlink.log"

cp "${SYS32}/xinput1_4.dll" "${SYS32}/xinput1_4.dll.saved"
printf "TAMPERED" >> "${SYS32}/xinput1_4.dll"
set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status TestBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-modified.log" 2>&1
STATUS_MODIFIED_RC=$?
set -e
cp "${SYS32}/xinput1_4.dll.saved" "${SYS32}/xinput1_4.dll"
rm -f "${SYS32}/xinput1_4.dll.saved"
[[ "${STATUS_MODIFIED_RC}" -eq 1 ]]
grep -q "ISSUE" "${EVIDENCE_DIR}/status-modified.log"
grep -q "modified bridge DLL: xinput1_4.dll" "${EVIDENCE_DIR}/status-modified.log"

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status --bottles-dir "${TMP_BOTTLES}" \
  > "${EVIDENCE_DIR}/status-all.log" 2>&1
STATUS_ALL_RC=$?
set -e
[[ "${STATUS_ALL_RC}" -eq 0 ]]
grep -q "TestBottle" "${EVIDENCE_DIR}/status-all.log"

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
[[ ! -e "${SYS32}/xinput1_4_wine.dll" && ! -L "${SYS32}/xinput1_4_wine.dll" ]]
[[ ! -e "${BOTTLE}/.macxinput-bridge.json" ]]
! grep -q '"xinput1_4"=' "${BOTTLE}/user.reg"
! grep -q '"xinput1_3"=' "${BOTTLE}/user.reg"
! grep -q '"xinput9_1_0"=' "${BOTTLE}/user.reg"
grep -q '"d3d11"="native,builtin"' "${BOTTLE}/user.reg"

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status TestBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-uninstalled.log" 2>&1
STATUS_UNINSTALLED_RC=$?
set -e
[[ "${STATUS_UNINSTALLED_RC}" -eq 0 ]]
grep -q "NOT_INSTALLED" "${EVIDENCE_DIR}/status-uninstalled.log"

# Deterministic copy-mode fixture for the status inspector.
COPY_BOTTLE="${TMP_BOTTLES}/CopyBottle"
COPY_SYS32="${COPY_BOTTLE}/drive_c/windows/system32"
mkdir -p "${COPY_SYS32}"
for dll in xinput1_4.dll xinput1_3.dll xinput9_1_0.dll; do
  cp "${ROOT_DIR}/.build/wine-dll/${dll}" "${COPY_SYS32}/${dll}"
done
printf "WINE_FALLBACK_COPY" > "${COPY_SYS32}/xinput1_4_wine.dll"
cat > "${COPY_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"xinput1_4"="native,builtin"
"xinput1_3"="native,builtin"
"xinput9_1_0"="native,builtin"
EOF
python3 - "${COPY_BOTTLE}/.macxinput-bridge.json" \
  "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${COPY_SYS32}/xinput1_4_wine.dll" << 'PYEOF'
import hashlib
import json
import sys

manifest_path, bridge_path, fallback_path = sys.argv[1:4]


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


with open(manifest_path, "w", encoding="utf-8") as f:
    json.dump(
        {
            "version": 1,
            "bridgeDllSha256": sha256(bridge_path),
            "fallbackMode": "copy",
            "fallbackTarget": None,
            "fallbackSha256": sha256(fallback_path),
        },
        f,
        indent=2,
        sort_keys=True,
    )
    f.write("\n")
PYEOF

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status CopyBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-copy-healthy.log" 2>&1
STATUS_COPY_RC=$?
set -e
[[ "${STATUS_COPY_RC}" -eq 0 ]]
grep -q "OK" "${EVIDENCE_DIR}/status-copy-healthy.log"

python3 - "${COPY_BOTTLE}/user.reg" << 'PYEOF'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    content = f.read()
content = content.replace('"xinput9_1_0"="native,builtin"\n', "")
with open(path, "w", encoding="utf-8") as f:
    f.write(content)
PYEOF

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status CopyBottle \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-missing-override.log" 2>&1
STATUS_OVERRIDE_RC=$?
set -e
[[ "${STATUS_OVERRIDE_RC}" -eq 1 ]]
grep -q "missing DllOverride: xinput9_1_0" "${EVIDENCE_DIR}/status-missing-override.log"

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status /does/not/exist \
  --bottles-dir "${TMP_BOTTLES}" > "${EVIDENCE_DIR}/status-invalid.log" 2>&1
STATUS_INVALID_RC=$?
set -e
[[ "${STATUS_INVALID_RC}" -eq 2 ]]

# Bulk --all install/uninstall E2E (equivalence classes & boundary cases)
ALL_BOTTLES_DIR="${TMP_BOTTLES}/bulk-bottles"
mkdir -p "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32"
mkdir -p "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32"
mkdir -p "${ALL_BOTTLES_DIR}/NotABottle/some_dir"
printf "NOT_A_BOTTLE" > "${ALL_BOTTLES_DIR}/plain-file.txt"
printf "ALPHA_ORIG_14" > "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll"
printf "SPACE_ORIG_14" > "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_4.dll"
cat > "${ALL_BOTTLES_DIR}/AlphaBottle/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF
cat > "${ALL_BOTTLES_DIR}/Space Bottle/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"dxgi"="native,builtin"
EOF

# Invalid --all argument combinations (all must exit 2 and leave bottles unmodified)
for bad_cmd in \
  "install AlphaBottle --all" \
  "install --all AlphaBottle" \
  "uninstall AlphaBottle --all" \
  "list --all" \
  "status --all" \
  "install" \
  "uninstall" \
  "install --all --crossover-xinput /does/not/exist/xinput1_4.dll"; do
  set +e
  # shellcheck disable=SC2086
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" ${bad_cmd} --bottles-dir "${ALL_BOTTLES_DIR}" \
    >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1
  BAD_RC=$?
  set -e
  if [[ "${BAD_RC}" -ne 2 ]]; then
    echo "Expected exit code 2 for '${bad_cmd}', got ${BAD_RC}" >&2
    exit 1
  fi
done
[[ "$(cat "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll")" == "ALPHA_ORIG_14" ]]

# Missing bottles directory must exit 1 for both install --all and uninstall --all
for missing_cmd in "install --all" "uninstall --all"; do
  set +e
  # shellcheck disable=SC2086
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" ${missing_cmd} --bottles-dir "${TMP_BOTTLES}/does-not-exist" \
    >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1
  MISSING_DIR_RC=$?
  set -e
  if [[ "${MISSING_DIR_RC}" -ne 1 ]]; then
    echo "Expected exit code 1 for '${missing_cmd}' on missing dir, got ${MISSING_DIR_RC}" >&2
    exit 1
  fi
done

# Empty (0 valid bottles) directory: install --all exits 1, uninstall --all exits 0
EMPTY_BOTTLES_DIR="${TMP_BOTTLES}/empty-bottles"
mkdir -p "${EMPTY_BOTTLES_DIR}/NotABottle"
set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" install --all --bottles-dir "${EMPTY_BOTTLES_DIR}" \
  >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1
EMPTY_INSTALL_RC=$?
set -e
[[ "${EMPTY_INSTALL_RC}" -eq 1 ]]

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" uninstall --all --bottles-dir "${EMPTY_BOTTLES_DIR}" \
  >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1
EMPTY_UNINSTALL_RC=$?
set -e
[[ "${EMPTY_UNINSTALL_RC}" -eq 0 ]]

# install --all across multiple bottles (including space in name) + idempotent re-run
{
  echo "--- install --all (1st run) ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" install --all \
    --bottles-dir "${ALL_BOTTLES_DIR}" --crossover-xinput "${WINE_XINPUT}"
  echo "--- install --all (2nd idempotent run) ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" install --all \
    --bottles-dir "${ALL_BOTTLES_DIR}" --crossover-xinput "${WINE_XINPUT}"
} >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1

for bname in "AlphaBottle" "Space Bottle"; do
  bsys="${ALL_BOTTLES_DIR}/${bname}/drive_c/windows/system32"
  cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${bsys}/xinput1_4.dll"
  cmp -s "${ROOT_DIR}/.build/wine-dll/xinput1_3.dll" "${bsys}/xinput1_3.dll"
  cmp -s "${ROOT_DIR}/.build/wine-dll/xinput9_1_0.dll" "${bsys}/xinput9_1_0.dll"
  [[ -f "${bsys}/xinput1_3.dll.macxinput.absent" ]]
  [[ -L "${bsys}/xinput1_4_wine.dll" ]]
  [[ -f "${ALL_BOTTLES_DIR}/${bname}/.macxinput-bridge.json" ]]
  grep -q '"xinput1_4"="native,builtin"' "${ALL_BOTTLES_DIR}/${bname}/user.reg"
done
[[ "$(cat "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll.macxinput.bak")" == "ALPHA_ORIG_14" ]]
[[ "$(cat "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_4.dll.macxinput.bak")" == "SPACE_ORIG_14" ]]
[[ ! -e "${ALL_BOTTLES_DIR}/NotABottle/.macxinput-bridge.json" ]]

set +e
"${ROOT_DIR}/Scripts/install-wine-dll.sh" status --bottles-dir "${ALL_BOTTLES_DIR}" \
  > "${EVIDENCE_DIR}/bulk-status.log" 2>&1
BULK_STATUS_RC=$?
set -e
[[ "${BULK_STATUS_RC}" -eq 0 ]]
grep -q "OK: AlphaBottle" "${EVIDENCE_DIR}/bulk-status.log"
grep -q "OK: Space Bottle" "${EVIDENCE_DIR}/bulk-status.log"

# Add an untouched bottle and a legacy (manifest-less, backup-marker-only) bottle before uninstall --all
mkdir -p "${ALL_BOTTLES_DIR}/UntouchedBottle/drive_c/windows/system32"
printf "UNTOUCHED_ORIG_14" > "${ALL_BOTTLES_DIR}/UntouchedBottle/drive_c/windows/system32/xinput1_4.dll"
cat > "${ALL_BOTTLES_DIR}/UntouchedBottle/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF
cp "${ALL_BOTTLES_DIR}/UntouchedBottle/user.reg" "${TMP_BOTTLES}/untouched-user.reg.expected"

mkdir -p "${ALL_BOTTLES_DIR}/LegacyBottle/drive_c/windows/system32"
cp "${ROOT_DIR}/.build/wine-dll/xinput1_4.dll" "${ALL_BOTTLES_DIR}/LegacyBottle/drive_c/windows/system32/xinput1_4.dll"
printf "LEGACY_ORIG_14" > "${ALL_BOTTLES_DIR}/LegacyBottle/drive_c/windows/system32/xinput1_4.dll.macxinput.bak"
cat > "${ALL_BOTTLES_DIR}/LegacyBottle/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"xinput1_4"="native,builtin"
EOF

{
  echo "--- uninstall --all (1st run: mixed installed + legacy + untouched) ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" uninstall --all --bottles-dir "${ALL_BOTTLES_DIR}"
  echo "--- uninstall --all (2nd run: 0 installed remaining, must exit 0) ---"
  "${ROOT_DIR}/Scripts/install-wine-dll.sh" uninstall --all --bottles-dir "${ALL_BOTTLES_DIR}"
} >> "${EVIDENCE_DIR}/bulk-all.log" 2>&1

[[ "$(cat "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll")" == "ALPHA_ORIG_14" ]]
[[ "$(cat "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_4.dll")" == "SPACE_ORIG_14" ]]
[[ "$(cat "${ALL_BOTTLES_DIR}/LegacyBottle/drive_c/windows/system32/xinput1_4.dll")" == "LEGACY_ORIG_14" ]]
[[ ! -e "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_3.dll" ]]
[[ ! -e "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_3.dll" ]]
[[ ! -e "${ALL_BOTTLES_DIR}/AlphaBottle/.macxinput-bridge.json" ]]
[[ ! -e "${ALL_BOTTLES_DIR}/Space Bottle/.macxinput-bridge.json" ]]
! grep -q '"xinput1_4"=' "${ALL_BOTTLES_DIR}/AlphaBottle/user.reg"
! grep -q '"xinput1_4"=' "${ALL_BOTTLES_DIR}/Space Bottle/user.reg"
! grep -q '"xinput1_4"=' "${ALL_BOTTLES_DIR}/LegacyBottle/user.reg"
grep -q '"d3d11"="native,builtin"' "${ALL_BOTTLES_DIR}/AlphaBottle/user.reg"
grep -q '"dxgi"="native,builtin"' "${ALL_BOTTLES_DIR}/Space Bottle/user.reg"

# UntouchedBottle must remain 100% intact
[[ "$(cat "${ALL_BOTTLES_DIR}/UntouchedBottle/drive_c/windows/system32/xinput1_4.dll")" == "UNTOUCHED_ORIG_14" ]]
cmp -s "${TMP_BOTTLES}/untouched-user.reg.expected" "${ALL_BOTTLES_DIR}/UntouchedBottle/user.reg"
[[ ! -e "${ALL_BOTTLES_DIR}/UntouchedBottle/user.reg.macxinput.bak" ]]

record "  PASS: bottle install/status/uninstall, --all bulk operations, fallback symlink, metadata, anomaly detection (log: bottle-e2e.log, bulk-all.log)"
record ""
record "ALL SMOKE CHECKS PASSED."
