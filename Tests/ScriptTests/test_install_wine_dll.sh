#!/bin/bash
#
# Isolated E2E tests for Scripts/install-wine-dll.sh.
#
# Everything happens inside a mktemp -d /tmp/macxinput-script-tests.XXXXXX
# directory; the real CrossOver bottles directory is never touched. The
# temporary tree is removed by an EXIT trap.
#
# Usage:
#   /bin/bash Tests/ScriptTests/test_install_wine_dll.sh
#
# Output is a flat PASS/FAIL log on stdout so the caller can tee it into an
# evidence directory. Exit code 0 means every case passed.
#
# Compatibility: macOS /bin/bash 3.2 with `set -euo pipefail` (no mapfile, no
# associative arrays, no expansion of empty arrays).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
INSTALLER="${ROOT_DIR}/Scripts/install-wine-dll.sh"
BUILDER="${ROOT_DIR}/Scripts/build-wine-dll.sh"
DLL_DIR="${ROOT_DIR}/.build/wine-dll"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'PASS: %s\n' "$1"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'FAIL: %s\n' "$1"
}

check() {
  local desc="$1"
  shift
  if "$@"; then
    pass "${desc}"
  else
    fail "${desc}"
  fi
}

check_eq() {
  local desc="$1"
  local actual="$2"
  local expected="$3"
  if [[ "${actual}" == "${expected}" ]]; then
    pass "${desc}"
  else
    fail "${desc} (expected '${expected}', got '${actual}')"
  fi
}

check_eq_file() {
  local desc="$1"
  local path="$2"
  local expected="$3"
  local actual
  if [[ -f "${path}" ]]; then
    actual="$(cat "${path}")"
  else
    actual="<missing file>"
  fi
  check_eq "${desc}" "${actual}" "${expected}"
}

check_eq_link() {
  local desc="$1"
  local path="$2"
  local expected="$3"
  local actual
  if [[ -L "${path}" ]]; then
    actual="$(readlink "${path}")"
  else
    actual="<not a symlink>"
  fi
  check_eq "${desc}" "${actual}" "${expected}"
}

path_exists() {
  [[ -e "$1" ]]
}

path_absent() {
  [[ ! -e "$1" && ! -L "$1" ]]
}

is_symlink() {
  [[ -L "$1" ]]
}

lacks_line() {
  ! grep -q -- "$1" "$2"
}

LAST_RC=0
run() {
  local log_file="$1"
  shift
  set +e
  "$@" > "${log_file}" 2>&1
  LAST_RC=$?
  set -e
}

expect_rc() {
  local desc="$1"
  local expected="$2"
  if [[ "${LAST_RC}" -eq "${expected}" ]]; then
    pass "${desc}"
  else
    fail "${desc} (expected rc=${expected}, got ${LAST_RC})"
  fi
}

printf '=== install-wine-dll isolated E2E tests ===\n'
printf 'Root: %s\n' "${ROOT_DIR}"

if [[ ! -f "${DLL_DIR}/xinput1_4.dll" ]]; then
  printf '== Building bridge DLLs (missing %s/xinput1_4.dll) ==\n' "${DLL_DIR}"
  "${BUILDER}"
fi

TMP_ROOT="$(mktemp -d /tmp/macxinput-script-tests.XXXXXX)"
cleanup() {
  rm -rf "${TMP_ROOT}"
}
trap cleanup EXIT

LOG_DIR="${TMP_ROOT}/logs"
mkdir -p "${LOG_DIR}"
printf 'Isolated temp dir: %s\n\n' "${TMP_ROOT}"

# ---------------------------------------------------------------------------
# Single bottle: list / install / status / uninstall
# ---------------------------------------------------------------------------
printf -- '--- single bottle: list/install/status/uninstall ---\n'

BOTTLES_DIR="${TMP_ROOT}/bottles"
BOTTLE="${BOTTLES_DIR}/TestBottle"
SYS32="${BOTTLE}/drive_c/windows/system32"
WINE_XINPUT="${TMP_ROOT}/wine-xinput1_4.dll"

mkdir -p "${SYS32}"
printf "ORIGINAL_14" > "${SYS32}/xinput1_4.dll"
printf "ORIGINAL_13" > "${SYS32}/xinput1_3.dll"
# Intentionally leave xinput9_1_0.dll absent to exercise .macxinput.absent.
printf "WINE_ORIGINAL_XINPUT14" > "${WINE_XINPUT}"
cat > "${BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF

run "${LOG_DIR}/single-list.log" "${INSTALLER}" list --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: list exits 0" 0
check "single: list reports TestBottle" grep -q -- "- TestBottle" "${LOG_DIR}/single-list.log"

run "${LOG_DIR}/single-install.log" "${INSTALLER}" install TestBottle \
  --bottles-dir "${BOTTLES_DIR}" --crossover-xinput "${WINE_XINPUT}"
expect_rc "single: install exits 0" 0

check "single: xinput1_4.dll matches built bridge" \
  cmp -s "${DLL_DIR}/xinput1_4.dll" "${SYS32}/xinput1_4.dll"
check "single: xinput1_3.dll matches built bridge" \
  cmp -s "${DLL_DIR}/xinput1_3.dll" "${SYS32}/xinput1_3.dll"
check "single: xinput9_1_0.dll matches built bridge" \
  cmp -s "${DLL_DIR}/xinput9_1_0.dll" "${SYS32}/xinput9_1_0.dll"
check_eq_file "single: xinput1_4.dll backup kept" \
  "${SYS32}/xinput1_4.dll.macxinput.bak" "ORIGINAL_14"
check_eq_file "single: xinput1_3.dll backup kept" \
  "${SYS32}/xinput1_3.dll.macxinput.bak" "ORIGINAL_13"
check "single: xinput9_1_0.dll absent marker created" \
  path_exists "${SYS32}/xinput9_1_0.dll.macxinput.absent"
check "single: xinput1_4 override installed" \
  grep -q '"xinput1_4"="native,builtin"' "${BOTTLE}/user.reg"
check "single: xinput1_3 override installed" \
  grep -q '"xinput1_3"="native,builtin"' "${BOTTLE}/user.reg"
check "single: xinput9_1_0 override installed" \
  grep -q '"xinput9_1_0"="native,builtin"' "${BOTTLE}/user.reg"
check "single: existing d3d11 override preserved" \
  grep -q '"d3d11"="native,builtin"' "${BOTTLE}/user.reg"
check "single: fallback is a symlink" is_symlink "${SYS32}/xinput1_4_wine.dll"
check_eq_link "single: fallback symlink target" \
  "${SYS32}/xinput1_4_wine.dll" "${WINE_XINPUT}"
check "single: manifest written" path_exists "${BOTTLE}/.macxinput-bridge.json"

if python3 - "${BOTTLE}/.macxinput-bridge.json" \
  "${DLL_DIR}/xinput1_4.dll" "${WINE_XINPUT}" << 'PYEOF'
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
then
  pass "single: manifest schema and SHA256 values"
else
  fail "single: manifest schema and SHA256 values"
fi

run "${LOG_DIR}/single-status-healthy.log" "${INSTALLER}" status TestBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: status healthy exits 0" 0
check "single: status healthy reports OK" grep -q "OK" "${LOG_DIR}/single-status-healthy.log"

mv "${WINE_XINPUT}" "${WINE_XINPUT}.moved"
run "${LOG_DIR}/single-status-broken-link.log" "${INSTALLER}" status TestBottle \
  --bottles-dir "${BOTTLES_DIR}"
mv "${WINE_XINPUT}.moved" "${WINE_XINPUT}"
expect_rc "single: status with broken fallback symlink exits 1" 1
check "single: status broken symlink reports ISSUE" \
  grep -q "ISSUE" "${LOG_DIR}/single-status-broken-link.log"
check "single: status broken symlink names the cause" \
  grep -q "broken fallback symlink" "${LOG_DIR}/single-status-broken-link.log"

cp "${SYS32}/xinput1_4.dll" "${SYS32}/xinput1_4.dll.saved"
printf "TAMPERED" >> "${SYS32}/xinput1_4.dll"
run "${LOG_DIR}/single-status-tampered.log" "${INSTALLER}" status TestBottle \
  --bottles-dir "${BOTTLES_DIR}"
cp "${SYS32}/xinput1_4.dll.saved" "${SYS32}/xinput1_4.dll"
rm -f "${SYS32}/xinput1_4.dll.saved"
expect_rc "single: status with tampered DLL exits 1" 1
check "single: status tampered reports ISSUE" \
  grep -q "ISSUE" "${LOG_DIR}/single-status-tampered.log"
check "single: status tampered names the DLL" \
  grep -q "modified bridge DLL: xinput1_4.dll" "${LOG_DIR}/single-status-tampered.log"

run "${LOG_DIR}/single-status-all.log" "${INSTALLER}" status \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: status for all installed bottles exits 0" 0
check "single: status all includes TestBottle" \
  grep -q "TestBottle" "${LOG_DIR}/single-status-all.log"

run "${LOG_DIR}/single-uninstall.log" "${INSTALLER}" uninstall TestBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: uninstall exits 0" 0
check_eq_file "single: original xinput1_4.dll restored" \
  "${SYS32}/xinput1_4.dll" "ORIGINAL_14"
check_eq_file "single: original xinput1_3.dll restored" \
  "${SYS32}/xinput1_3.dll" "ORIGINAL_13"
check "single: xinput9_1_0.dll removed" path_absent "${SYS32}/xinput9_1_0.dll"
check "single: xinput1_4.dll backup removed" \
  path_absent "${SYS32}/xinput1_4.dll.macxinput.bak"
check "single: xinput9_1_0.dll absent marker removed" \
  path_absent "${SYS32}/xinput9_1_0.dll.macxinput.absent"
check "single: fallback symlink removed" \
  path_absent "${SYS32}/xinput1_4_wine.dll"
check "single: manifest removed" \
  path_absent "${BOTTLE}/.macxinput-bridge.json"
check "single: xinput1_4 override removed" \
  lacks_line '"xinput1_4"=' "${BOTTLE}/user.reg"
check "single: xinput1_3 override removed" \
  lacks_line '"xinput1_3"=' "${BOTTLE}/user.reg"
check "single: xinput9_1_0 override removed" \
  lacks_line '"xinput9_1_0"=' "${BOTTLE}/user.reg"
check "single: d3d11 override still preserved" \
  grep -q '"d3d11"="native,builtin"' "${BOTTLE}/user.reg"

run "${LOG_DIR}/single-status-uninstalled.log" "${INSTALLER}" status TestBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: status after uninstall exits 0" 0
check "single: status after uninstall reports NOT_INSTALLED" \
  grep -q "NOT_INSTALLED" "${LOG_DIR}/single-status-uninstalled.log"

# Deterministic copy-mode fixture for the status inspector.
COPY_BOTTLE="${BOTTLES_DIR}/CopyBottle"
COPY_SYS32="${COPY_BOTTLE}/drive_c/windows/system32"
mkdir -p "${COPY_SYS32}"
for dll in xinput1_4.dll xinput1_3.dll xinput9_1_0.dll; do
  cp "${DLL_DIR}/${dll}" "${COPY_SYS32}/${dll}"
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
  "${DLL_DIR}/xinput1_4.dll" "${COPY_SYS32}/xinput1_4_wine.dll" << 'PYEOF'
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

run "${LOG_DIR}/single-status-copy.log" "${INSTALLER}" status CopyBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: copy-mode fixture status exits 0" 0
check "single: copy-mode fixture reports OK" \
  grep -q "OK" "${LOG_DIR}/single-status-copy.log"

if python3 - "${COPY_BOTTLE}/user.reg" << 'PYEOF'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
    content = f.read()
content = content.replace('"xinput9_1_0"="native,builtin"\n', "")
with open(path, "w", encoding="utf-8") as f:
    f.write(content)
PYEOF
then
  pass "single: copy-mode fixture override line removed"
else
  fail "single: copy-mode fixture override line removed"
fi

run "${LOG_DIR}/single-status-missing-override.log" "${INSTALLER}" status CopyBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: status with missing DllOverride exits 1" 1
check "single: status missing override names xinput9_1_0" \
  grep -q "missing DllOverride: xinput9_1_0" "${LOG_DIR}/single-status-missing-override.log"

run "${LOG_DIR}/single-status-invalid.log" "${INSTALLER}" status /does/not/exist \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "single: status for nonexistent bottle exits 2" 2

# ---------------------------------------------------------------------------
# Outdated bridge DLL detection and non-destructive reinstall recovery
# ---------------------------------------------------------------------------
printf -- '\n--- outdated bridge DLL status and reinstall ---\n'

OUTDATED_BOTTLE="${BOTTLES_DIR}/OutdatedBottle"
OUTDATED_SYS32="${OUTDATED_BOTTLE}/drive_c/windows/system32"
OUTDATED_WINE_XINPUT="${TMP_ROOT}/outdated-wine-xinput1_4.dll"
mkdir -p "${OUTDATED_SYS32}"
printf "WINE_ORIGINAL_OUTDATED" > "${OUTDATED_WINE_XINPUT}"
for dll in xinput1_4.dll xinput1_3.dll xinput9_1_0.dll; do
  printf "OLD_BRIDGE_V0" > "${OUTDATED_SYS32}/${dll}"
done
printf "ORIGINAL_14" > "${OUTDATED_SYS32}/xinput1_4.dll.macxinput.bak"
printf "ORIGINAL_13" > "${OUTDATED_SYS32}/xinput1_3.dll.macxinput.bak"
printf "ORIGINAL_9_1_0" > "${OUTDATED_SYS32}/xinput9_1_0.dll.macxinput.bak"
printf "ORIGINAL_FALLBACK" > "${OUTDATED_SYS32}/xinput1_4_wine.dll"
cat > "${OUTDATED_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"xinput1_4"="native,builtin"
"xinput1_3"="native,builtin"
"xinput9_1_0"="native,builtin"
EOF
python3 - "${OUTDATED_BOTTLE}/.macxinput-bridge.json" \
  "${OUTDATED_SYS32}/xinput1_4.dll" \
  "${OUTDATED_SYS32}/xinput1_4_wine.dll" << 'PYEOF'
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

run "${LOG_DIR}/single-status-outdated.log" "${INSTALLER}" status OutdatedBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "outdated: status exits 1" 1
check "outdated: status reports outdated bridge DLL" \
  grep -q "outdated bridge DLL (update available)" "${LOG_DIR}/single-status-outdated.log"
check "outdated: status does not report modified bridge DLL" \
  lacks_line "modified bridge DLL" "${LOG_DIR}/single-status-outdated.log"

run "${LOG_DIR}/single-install-outdated.log" "${INSTALLER}" install OutdatedBottle \
  --bottles-dir "${BOTTLES_DIR}" --crossover-xinput "${OUTDATED_WINE_XINPUT}"
expect_rc "outdated: reinstall exits 0" 0
check "outdated: xinput1_4.dll updated to built bridge" \
  cmp -s "${DLL_DIR}/xinput1_4.dll" "${OUTDATED_SYS32}/xinput1_4.dll"
run "${LOG_DIR}/single-status-outdated-reinstalled.log" "${INSTALLER}" status OutdatedBottle \
  --bottles-dir "${BOTTLES_DIR}"
expect_rc "outdated: status after reinstall exits 0" 0
check "outdated: status after reinstall reports OK" \
  grep -q "OK" "${LOG_DIR}/single-status-outdated-reinstalled.log"
check_eq_file "outdated: original xinput1_4.dll backup preserved" \
  "${OUTDATED_SYS32}/xinput1_4.dll.macxinput.bak" "ORIGINAL_14"
check_eq_file "outdated: original xinput1_3.dll backup preserved" \
  "${OUTDATED_SYS32}/xinput1_3.dll.macxinput.bak" "ORIGINAL_13"
check_eq_file "outdated: original xinput9_1_0.dll backup preserved" \
  "${OUTDATED_SYS32}/xinput9_1_0.dll.macxinput.bak" "ORIGINAL_9_1_0"

# ---------------------------------------------------------------------------
# Bulk --all install/uninstall (equivalence classes and boundary cases)
# ---------------------------------------------------------------------------
printf -- '\n--- bulk --all install/uninstall ---\n'

ALL_BOTTLES_DIR="${TMP_ROOT}/bulk-bottles"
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

# Invalid --all argument combinations: all must exit 2 and leave bottles untouched.
BAD_CMDS=(
  "install AlphaBottle --all"
  "install --all AlphaBottle"
  "uninstall AlphaBottle --all"
  "list --all"
  "status --all"
  "install"
  "uninstall"
  "install --all --crossover-xinput /does/not/exist/xinput1_4.dll"
)
for bad_cmd in "${BAD_CMDS[@]}"; do
  # Intentional word splitting of the canned command line.
  run "${LOG_DIR}/bulk-bad-args.log" "${INSTALLER}" ${bad_cmd} \
    --bottles-dir "${ALL_BOTTLES_DIR}"
  expect_rc "bulk: invalid args '$bad_cmd' exits 2" 2
done
check_eq_file "bulk: invalid args left AlphaBottle DLL unchanged" \
  "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll" "ALPHA_ORIG_14"

# Missing bottles directory: install --all and uninstall --all both exit 1.
for missing_cmd in "install --all" "uninstall --all"; do
  run "${LOG_DIR}/bulk-missing-dir.log" "${INSTALLER}" ${missing_cmd} \
    --bottles-dir "${TMP_ROOT}/does-not-exist"
  expect_rc "bulk: '$missing_cmd' with missing bottles dir exits 1" 1
done

# Empty (0 valid bottles) directory: install --all exits 1, uninstall --all exits 0.
EMPTY_BOTTLES_DIR="${TMP_ROOT}/empty-bottles"
mkdir -p "${EMPTY_BOTTLES_DIR}/NotABottle"
run "${LOG_DIR}/bulk-empty-install.log" "${INSTALLER}" install --all \
  --bottles-dir "${EMPTY_BOTTLES_DIR}"
expect_rc "bulk: install --all with 0 bottles exits 1" 1
run "${LOG_DIR}/bulk-empty-uninstall.log" "${INSTALLER}" uninstall --all \
  --bottles-dir "${EMPTY_BOTTLES_DIR}"
expect_rc "bulk: uninstall --all with 0 bottles exits 0" 0

# install --all across multiple bottles (including a space) + idempotent re-run.
run "${LOG_DIR}/bulk-install-1.log" "${INSTALLER}" install --all \
  --bottles-dir "${ALL_BOTTLES_DIR}" --crossover-xinput "${WINE_XINPUT}"
expect_rc "bulk: install --all first run exits 0" 0
run "${LOG_DIR}/bulk-install-2.log" "${INSTALLER}" install --all \
  --bottles-dir "${ALL_BOTTLES_DIR}" --crossover-xinput "${WINE_XINPUT}"
expect_rc "bulk: install --all idempotent second run exits 0" 0

for bname in "AlphaBottle" "Space Bottle"; do
  bsys="${ALL_BOTTLES_DIR}/${bname}/drive_c/windows/system32"
  check "bulk: ${bname} xinput1_4.dll installed" \
    cmp -s "${DLL_DIR}/xinput1_4.dll" "${bsys}/xinput1_4.dll"
  check "bulk: ${bname} xinput1_3.dll installed" \
    cmp -s "${DLL_DIR}/xinput1_3.dll" "${bsys}/xinput1_3.dll"
  check "bulk: ${bname} xinput9_1_0.dll installed" \
    cmp -s "${DLL_DIR}/xinput9_1_0.dll" "${bsys}/xinput9_1_0.dll"
  check "bulk: ${bname} xinput1_3.dll absent marker created" \
    path_exists "${bsys}/xinput1_3.dll.macxinput.absent"
  check "bulk: ${bname} fallback symlink created" \
    is_symlink "${bsys}/xinput1_4_wine.dll"
  check "bulk: ${bname} manifest created" \
    path_exists "${ALL_BOTTLES_DIR}/${bname}/.macxinput-bridge.json"
  check "bulk: ${bname} xinput1_4 override installed" \
    grep -q '"xinput1_4"="native,builtin"' "${ALL_BOTTLES_DIR}/${bname}/user.reg"
done
check_eq_file "bulk: AlphaBottle first-run backup preserved" \
  "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll.macxinput.bak" \
  "ALPHA_ORIG_14"
check_eq_file "bulk: Space Bottle first-run backup preserved" \
  "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_4.dll.macxinput.bak" \
  "SPACE_ORIG_14"
check "bulk: NotABottle left without manifest" \
  path_absent "${ALL_BOTTLES_DIR}/NotABottle/.macxinput-bridge.json"

run "${LOG_DIR}/bulk-status.log" "${INSTALLER}" status \
  --bottles-dir "${ALL_BOTTLES_DIR}"
expect_rc "bulk: status --bottles-dir for all bottles exits 0" 0
check "bulk: status reports OK: AlphaBottle" \
  grep -q "OK: AlphaBottle" "${LOG_DIR}/bulk-status.log"
check "bulk: status reports OK: Space Bottle" \
  grep -q "OK: Space Bottle" "${LOG_DIR}/bulk-status.log"

# Untouched bottle plus legacy bottles (backup-only, absent-only, broken
# fallback symlink-only) before uninstall --all.
UNTOUCHED_BOTTLE="${ALL_BOTTLES_DIR}/UntouchedBottle"
mkdir -p "${UNTOUCHED_BOTTLE}/drive_c/windows/system32"
printf "UNTOUCHED_ORIG_14" > "${UNTOUCHED_BOTTLE}/drive_c/windows/system32/xinput1_4.dll"
cat > "${UNTOUCHED_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF
cp "${UNTOUCHED_BOTTLE}/user.reg" "${TMP_ROOT}/untouched-user.reg.expected"

LEGACY_BOTTLE="${ALL_BOTTLES_DIR}/LegacyBottle"
mkdir -p "${LEGACY_BOTTLE}/drive_c/windows/system32"
cp "${DLL_DIR}/xinput1_4.dll" "${LEGACY_BOTTLE}/drive_c/windows/system32/xinput1_4.dll"
printf "LEGACY_ORIG_14" > "${LEGACY_BOTTLE}/drive_c/windows/system32/xinput1_4.dll.macxinput.bak"
cat > "${LEGACY_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"xinput1_4"="native,builtin"
EOF

ABSENT_ONLY_BOTTLE="${ALL_BOTTLES_DIR}/AbsentOnlyBottle"
mkdir -p "${ABSENT_ONLY_BOTTLE}/drive_c/windows/system32"
: > "${ABSENT_ONLY_BOTTLE}/drive_c/windows/system32/xinput1_4.dll.macxinput.absent"
cat > "${ABSENT_ONLY_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF

BROKEN_LINK_BOTTLE="${ALL_BOTTLES_DIR}/BrokenLinkBottle"
mkdir -p "${BROKEN_LINK_BOTTLE}/drive_c/windows/system32"
ln -s "${TMP_ROOT}/missing-wine-xinput.dll" \
  "${BROKEN_LINK_BOTTLE}/drive_c/windows/system32/xinput1_4_wine.dll"
cat > "${BROKEN_LINK_BOTTLE}/user.reg" << 'EOF'
WINE REGISTRY Version 2

[Software\\Wine\\DllOverrides] 1700000000
"d3d11"="native,builtin"
EOF

run "${LOG_DIR}/bulk-uninstall-1.log" "${INSTALLER}" uninstall --all \
  --bottles-dir "${ALL_BOTTLES_DIR}"
expect_rc "bulk: uninstall --all (mixed installed/legacy/untouched) exits 0" 0
run "${LOG_DIR}/bulk-uninstall-2.log" "${INSTALLER}" uninstall --all \
  --bottles-dir "${ALL_BOTTLES_DIR}"
expect_rc "bulk: uninstall --all with 0 installed remaining exits 0" 0

check_eq_file "bulk: AlphaBottle original restored" \
  "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_4.dll" "ALPHA_ORIG_14"
check_eq_file "bulk: Space Bottle original restored" \
  "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_4.dll" "SPACE_ORIG_14"
check_eq_file "bulk: LegacyBottle backup restored" \
  "${LEGACY_BOTTLE}/drive_c/windows/system32/xinput1_4.dll" "LEGACY_ORIG_14"
check "bulk: AlphaBottle xinput1_3.dll removed" \
  path_absent "${ALL_BOTTLES_DIR}/AlphaBottle/drive_c/windows/system32/xinput1_3.dll"
check "bulk: Space Bottle xinput1_3.dll removed" \
  path_absent "${ALL_BOTTLES_DIR}/Space Bottle/drive_c/windows/system32/xinput1_3.dll"
check "bulk: AlphaBottle manifest removed" \
  path_absent "${ALL_BOTTLES_DIR}/AlphaBottle/.macxinput-bridge.json"
check "bulk: Space Bottle manifest removed" \
  path_absent "${ALL_BOTTLES_DIR}/Space Bottle/.macxinput-bridge.json"
check "bulk: AlphaBottle xinput1_4 override removed" \
  lacks_line '"xinput1_4"=' "${ALL_BOTTLES_DIR}/AlphaBottle/user.reg"
check "bulk: Space Bottle xinput1_4 override removed" \
  lacks_line '"xinput1_4"=' "${ALL_BOTTLES_DIR}/Space Bottle/user.reg"
check "bulk: LegacyBottle xinput1_4 override removed" \
  lacks_line '"xinput1_4"=' "${LEGACY_BOTTLE}/user.reg"
check "bulk: AlphaBottle d3d11 override preserved" \
  grep -q '"d3d11"="native,builtin"' "${ALL_BOTTLES_DIR}/AlphaBottle/user.reg"
check "bulk: Space Bottle dxgi override preserved" \
  grep -q '"dxgi"="native,builtin"' "${ALL_BOTTLES_DIR}/Space Bottle/user.reg"
check "bulk: AbsentOnlyBottle absent marker removed" \
  path_absent "${ABSENT_ONLY_BOTTLE}/drive_c/windows/system32/xinput1_4.dll.macxinput.absent"
check "bulk: AbsentOnlyBottle d3d11 override preserved" \
  grep -q '"d3d11"="native,builtin"' "${ABSENT_ONLY_BOTTLE}/user.reg"
check "bulk: BrokenLinkBottle fallback symlink removed" \
  path_absent "${BROKEN_LINK_BOTTLE}/drive_c/windows/system32/xinput1_4_wine.dll"
check "bulk: BrokenLinkBottle d3d11 override preserved" \
  grep -q '"d3d11"="native,builtin"' "${BROKEN_LINK_BOTTLE}/user.reg"

# UntouchedBottle must remain byte-for-byte intact.
check_eq_file "bulk: UntouchedBottle DLL untouched" \
  "${UNTOUCHED_BOTTLE}/drive_c/windows/system32/xinput1_4.dll" "UNTOUCHED_ORIG_14"
check "bulk: UntouchedBottle user.reg byte-identical" \
  cmp -s "${TMP_ROOT}/untouched-user.reg.expected" "${UNTOUCHED_BOTTLE}/user.reg"
check "bulk: UntouchedBottle user.reg backup never created" \
  path_absent "${UNTOUCHED_BOTTLE}/user.reg.macxinput.bak"

printf -- '\n=== install-wine-dll isolated E2E summary ===\n'
printf 'PASS: %d\n' "${PASS_COUNT}"
printf 'FAIL: %d\n' "${FAIL_COUNT}"
if [[ "${FAIL_COUNT}" -ne 0 ]]; then
  printf 'RESULT: FAIL\n'
  exit 1
fi
printf 'RESULT: PASS\n'
