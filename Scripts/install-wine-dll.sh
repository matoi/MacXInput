#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DLL_DIR="${ROOT_DIR}/.build/wine-dll"
DLL_NAMES=("xinput1_4.dll" "xinput1_3.dll" "xinput9_1_0.dll")
OVERRIDE_NAMES=("xinput1_4" "xinput1_3" "xinput9_1_0")
FALLBACK_DLL_NAME="xinput1_4_wine.dll"
MANIFEST_NAME=".macxinput-bridge.json"

usage() {
  cat << 'EOF'
Usage:
  ./Scripts/install-wine-dll.sh list [--bottles-dir DIR]
  ./Scripts/install-wine-dll.sh install (<prefix-path-or-bottle-name> | --all) [--bottles-dir DIR] [--wine-xinput PATH]
  ./Scripts/install-wine-dll.sh uninstall (<prefix-path-or-bottle-name> | --all) [--bottles-dir DIR]
  ./Scripts/install-wine-dll.sh status [<prefix-path-or-bottle-name>] [--bottles-dir DIR]

Options:
  --all                     Apply `install` to all existing bottles/registered
                            prefixes (fails if none exist) or `uninstall` to
                            all with an installed MacXInput bridge (skips
                            untouched prefixes).
  --wine-xinput PATH        Source Wine xinput1_4.dll used as the xinput1_4_wine.dll
                            fallback (also MACXINPUT_WINE_XINPUT14). When omitted,
                            CrossOver bottles auto-detect CrossOver.app's DLL;
                            generic Wine prefixes never link CrossOver.app.

Targets may be a Wine prefix path, a Wineskin/Kegworks wrapper .app path
(<app>/Contents/SharedSupport/prefix), or a CrossOver bottle name.

Resolves CrossOver's Bottles directory automatically from:
  1. --bottles-dir DIR (or MACXINPUT_BOTTLES_DIR env var)
  2. defaults read com.codeweavers.CrossOver BottleDir
  3. ~/Library/Application Support/CrossOver/Bottles

Generic Wine prefix registry file:
  MACXINPUT_WINE_PREFIXES_FILE (default ~/.config/macxinput/wine-prefixes.json)

Exit codes for `status`: 0 = all inspected prefixes healthy (or not installed),
1 = at least one issue, 2 = invalid arguments.

Exit codes for other commands: 1 = missing/multiple/invalid prefixes,
2 = invalid arguments or missing explicit --wine-xinput file.
EOF
}

resolve_bottles_dir() {
  local override="${1:-}"
  if [[ -n "${override}" ]]; then
    echo "${override}"
    return
  fi
  if [[ -n "${MACXINPUT_BOTTLES_DIR:-}" ]]; then
    echo "${MACXINPUT_BOTTLES_DIR}"
    return
  fi
  local configured
  if configured="$(defaults read com.codeweavers.CrossOver BottleDir 2>/dev/null)" && [[ -n "${configured}" ]]; then
    echo "${configured/#\~/$HOME}"
    return
  fi
  echo "${HOME}/Library/Application Support/CrossOver/Bottles"
}

resolve_prefix_path() {
  local target="$1"
  local bottles_dir="$2"
  local failure_code="${3:-1}"

  if [[ -d "${target}/drive_c/windows/system32" ]]; then
    echo "${target}"
    return 0
  fi
  if [[ -d "${target}/Contents/SharedSupport/prefix/drive_c/windows/system32" ]]; then
    echo "${target}/Contents/SharedSupport/prefix"
    return 0
  fi
  if [[ -d "${bottles_dir}/${target}/drive_c/windows/system32" ]]; then
    echo "${bottles_dir}/${target}"
    return 0
  fi

  echo "Error: Could not find Wine prefix '${target}' (checked direct path, Wineskin wrapper, and '${bottles_dir}')." >&2
  exit "${failure_code}"
}

realpath_path() {
  python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$1"
}

resolve_registry_file() {
  local override="${MACXINPUT_WINE_PREFIXES_FILE:-}"
  if [[ -n "${override}" ]]; then
    if [[ "${override}" == "~" ]]; then
      echo "${HOME}"
    elif [[ "${override}" == "~/"* ]]; then
      echo "${HOME}/${override:2}"
    else
      echo "${override}"
    fi
    return 0
  fi
  echo "${HOME}/.config/macxinput/wine-prefixes.json"
}

registry_register() {
  local prefix="$1"
  local registry_file
  registry_file="$(resolve_registry_file)"
  python3 - "${registry_file}" "${prefix}" << 'PYEOF'
import json
import os
import sys
import tempfile

registry_file, prefix = sys.argv[1], sys.argv[2]

prefixes = []
try:
    with open(registry_file, "r", encoding="utf-8") as f:
        loaded = json.load(f)
    if (
        isinstance(loaded, dict)
        and type(loaded.get("version")) is int
        and loaded.get("version") == 1
        and isinstance(loaded.get("prefixes"), list)
        and all(isinstance(entry, str) for entry in loaded["prefixes"])
    ):
        prefixes = loaded["prefixes"]
except Exception:
    prefixes = []

prefixes.append(prefix)
normalized = sorted({os.path.realpath(entry) for entry in prefixes})

directory = os.path.dirname(registry_file) or "."
os.makedirs(directory, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".wine-prefixes.", suffix=".tmp", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"prefixes": normalized, "version": 1}, f, indent=2, sort_keys=True, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp_path, registry_file)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYEOF
}

registry_unregister() {
  local prefix="$1"
  local registry_file
  registry_file="$(resolve_registry_file)"
  python3 - "${registry_file}" "${prefix}" << 'PYEOF'
import json
import os
import sys
import tempfile

registry_file, prefix = sys.argv[1], sys.argv[2]
if not os.path.exists(registry_file):
    sys.exit(0)

prefixes = []
try:
    with open(registry_file, "r", encoding="utf-8") as f:
        loaded = json.load(f)
    if (
        isinstance(loaded, dict)
        and type(loaded.get("version")) is int
        and loaded.get("version") == 1
        and isinstance(loaded.get("prefixes"), list)
        and all(isinstance(entry, str) for entry in loaded["prefixes"])
    ):
        prefixes = loaded["prefixes"]
except Exception:
    prefixes = []

target = os.path.realpath(prefix)
remaining = sorted({os.path.realpath(entry) for entry in prefixes if os.path.realpath(entry) != target})

directory = os.path.dirname(registry_file) or "."
os.makedirs(directory, exist_ok=True)
fd, tmp_path = tempfile.mkstemp(prefix=".wine-prefixes.", suffix=".tmp", dir=directory)
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump({"prefixes": remaining, "version": 1}, f, indent=2, sort_keys=True, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp_path, registry_file)
except Exception:
    try:
        os.unlink(tmp_path)
    except OSError:
        pass
    raise
PYEOF
}

load_registered_prefixes() {
  local registry_file
  registry_file="$(resolve_registry_file)"
  python3 - "${registry_file}" << 'PYEOF'
import json
import os
import sys

registry_file = sys.argv[1]
try:
    with open(registry_file, "r", encoding="utf-8") as f:
        loaded = json.load(f)
    if (
        isinstance(loaded, dict)
        and type(loaded.get("version")) is int
        and loaded.get("version") == 1
        and isinstance(loaded.get("prefixes"), list)
        and all(isinstance(entry, str) for entry in loaded["prefixes"])
    ):
        prefixes = loaded["prefixes"]
    else:
        prefixes = []
except Exception:
    prefixes = []

seen = set()
valid = []
for entry in prefixes:
    normalized = os.path.realpath(entry)
    if normalized in seen:
        continue
    seen.add(normalized)
    if os.path.isdir(os.path.join(normalized, "drive_c", "windows", "system32")):
        valid.append(normalized)

for entry in sorted(valid):
    print(entry)
PYEOF
}

resolve_crossover_app_xinput() {
  local candidates=(
    "${HOME}/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
    "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/lib/wine/x86_64-windows/xinput1_4.dll"
  )
  local candidate
  for candidate in "${candidates[@]}"; do
    if [[ -f "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

resolve_symlink_regular_target() {
  local path="$1"
  python3 - "${path}" << 'PYEOF'
import os
import sys

path = sys.argv[1]
if not os.path.islink(path):
    sys.exit(1)
resolved = os.path.realpath(path)
if not os.path.isfile(resolved):
    sys.exit(1)
print(resolved)
PYEOF
}

is_crossover_bottle() {
  local prefix="$1"
  local bottles_dir="$2"
  python3 - "${prefix}" "${bottles_dir}" << 'PYEOF'
import os
import sys

prefix, bottles_dir = sys.argv[1], sys.argv[2]
if os.path.exists(os.path.join(prefix, "cxbottle.conf")):
    sys.exit(0)
if os.path.isdir(bottles_dir):
    parent = os.path.dirname(os.path.normpath(prefix))
    if os.path.realpath(parent) == os.path.realpath(bottles_dir):
        sys.exit(0)
sys.exit(1)
PYEOF
}

sha256_file() {
  local path="$1"
  shasum -a 256 "${path}" | awk '{print $1}'
}

write_manifest() {
  local bottle_path="$1"
  local bridge_sha="$2"
  local fallback_mode="$3"
  local fallback_target="$4"
  local fallback_sha="$5"

  python3 - "${bottle_path}/${MANIFEST_NAME}" "${bridge_sha}" "${fallback_mode}" "${fallback_target}" "${fallback_sha}" << 'PYEOF'
import json
import sys

path, bridge_sha, fallback_mode, fallback_target, fallback_sha = sys.argv[1:6]
data = {
    "version": 1,
    "bridgeDllSha256": bridge_sha,
    "fallbackMode": fallback_mode,
    "fallbackTarget": fallback_target if fallback_target else None,
    "fallbackSha256": fallback_sha if fallback_sha else None,
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, sort_keys=True)
    f.write("\n")
PYEOF
}

update_user_reg() {
  local user_reg="$1"
  local mode="$2" # install | uninstall

  python3 - "${user_reg}" "${mode}" "${OVERRIDE_NAMES[@]}" << 'PYEOF'
import os
import re
import shutil
import sys

user_reg = sys.argv[1]
mode = sys.argv[2]
names = sys.argv[3:]

if not os.path.exists(user_reg):
    if mode == "uninstall":
        sys.exit(0)
    content = "WINE REGISTRY Version 2\n\n"
else:
    backup = user_reg + ".macxinput.bak"
    if mode == "install" and not os.path.exists(backup):
        shutil.copy2(user_reg, backup)
    with open(user_reg, "r", encoding="utf-8", errors="surrogateescape") as f:
        content = f.read()

section_re = re.compile(r"^\[Software\\\\Wine\\\\DllOverrides\](?:\s+\d+)?\s*$", re.MULTILINE)
match = section_re.search(content)

if not match:
    if mode == "uninstall":
        sys.exit(0)
    lines = [f'"{name}"="native,builtin"' for name in names]
    addition = "\n[Software\\\\Wine\\\\DllOverrides]\n" + "\n".join(lines) + "\n"
    new_content = content.rstrip("\n") + "\n" + addition
else:
    start = match.end()
    next_sec = re.search(r"^\[", content[start:], re.MULTILINE)
    end = start + next_sec.start() if next_sec else len(content)
    body = content[start:end]

    body_lines = body.splitlines()
    filtered = []
    for line in body_lines:
        stripped = line.strip()
        if any(stripped.startswith(f'"{name}"=') for name in names):
            continue
        filtered.append(line)

    if mode == "install":
        while filtered and filtered[-1].strip() == "":
            filtered.pop()
        for name in names:
            filtered.append(f'"{name}"="native,builtin"')
        filtered.append("")

    new_body = "\n".join(filtered)
    if not new_body.startswith("\n"):
        new_body = "\n" + new_body
    if not new_body.endswith("\n"):
        new_body += "\n"
    new_content = content[:start] + new_body + content[end:]

tmp_path = user_reg + ".macxinput.tmp"
with open(tmp_path, "w", encoding="utf-8", errors="surrogateescape") as f:
    f.write(new_content)
os.replace(tmp_path, user_reg)
PYEOF
}

run_status() {
  local bottles_dir="$1"
  local target="$2"
  local current_bridge_sha=""
  local registry_file
  registry_file="$(resolve_registry_file)"

  if [[ -f "${DLL_DIR}/xinput1_4.dll" ]]; then
    current_bridge_sha="$(sha256_file "${DLL_DIR}/xinput1_4.dll")"
  fi

  python3 - "${bottles_dir}" "${target}" "${current_bridge_sha}" "${registry_file}" << 'PYEOF'
import hashlib
import json
import os
import re
import sys

bottles_dir = sys.argv[1]
target = sys.argv[2] if len(sys.argv) > 2 else ""
current_bridge_sha = sys.argv[3] if len(sys.argv) > 3 else ""
registry_file = sys.argv[4] if len(sys.argv) > 4 else ""
bridge_names = ["xinput1_4.dll", "xinput1_3.dll", "xinput9_1_0.dll"]
override_names = ["xinput1_4", "xinput1_3", "xinput9_1_0"]
manifest_name = ".macxinput-bridge.json"
fallback_name = "xinput1_4_wine.dll"


def sha256_file(path):
    digest = hashlib.sha256()
    try:
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1024 * 1024), b""):
                digest.update(chunk)
    except OSError:
        return None
    return digest.hexdigest()


def load_registry_prefixes():
    if not registry_file:
        return []
    try:
        with open(registry_file, "r", encoding="utf-8") as f:
            loaded = json.load(f)
    except Exception:
        return []
    if (
        not isinstance(loaded, dict)
        or type(loaded.get("version")) is not int
        or loaded.get("version") != 1
        or not isinstance(loaded.get("prefixes"), list)
        or not all(isinstance(entry, str) for entry in loaded["prefixes"])
    ):
        return []
    unique = []
    seen = set()
    for entry in loaded["prefixes"]:
        normalized = os.path.realpath(entry)
        if normalized in seen:
            continue
        seen.add(normalized)
        unique.append(normalized)
    return sorted(unique)


def discover_prefixes():
    candidates = []
    if os.path.isdir(bottles_dir):
        for entry in sorted(os.listdir(bottles_dir)):
            bottle = os.path.join(bottles_dir, entry)
            if not os.path.isdir(bottle):
                continue
            if not os.path.isdir(os.path.join(bottle, "drive_c", "windows", "system32")):
                continue
            candidates.append(bottle)
    for registered in load_registry_prefixes():
        if not os.path.isdir(os.path.join(registered, "drive_c", "windows", "system32")):
            continue
        candidates.append(registered)

    unique = []
    seen = set()
    for candidate in candidates:
        key = os.path.realpath(candidate)
        if key in seen:
            continue
        seen.add(key)
        unique.append(candidate)
    return unique


def parse_overrides(path):
    if not os.path.isfile(path):
        return set()
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()

    in_section = False
    found = set()
    for line in lines:
        stripped = line.strip()
        lower = stripped.lower()
        if stripped.startswith("["):
            if lower.startswith("[software\\\\wine\\\\dlloverrides]"):
                in_section = True
                continue
            if in_section:
                break
        if not in_section:
            continue
        for name in override_names:
            if stripped.startswith(f'"{name}"=') and '"native,builtin"' in stripped:
                found.add(name)
    return found


def inspect_bottle(bottle, current_bridge_sha):
    manifest_path = os.path.join(bottle, manifest_name)
    if not os.path.exists(manifest_path):
        return "NOT_INSTALLED", []

    try:
        with open(manifest_path, "r", encoding="utf-8") as f:
            meta = json.load(f)
        if not isinstance(meta, dict):
            raise ValueError("top-level JSON value must be an object")
    except Exception as exc:
        return "ISSUE", [f"invalid metadata JSON: {exc}"]

    issues = []
    if meta.get("version") != 1:
        issues.append(f"invalid metadata version: {meta.get('version')!r}")

    bridge_hash = meta.get("bridgeDllSha256")
    valid_bridge_hash = isinstance(bridge_hash, str) and bool(
        re.fullmatch(r"[0-9a-fA-F]{64}", bridge_hash)
    )
    if not valid_bridge_hash:
        issues.append("invalid metadata bridgeDllSha256")
        bridge_hash = None
    elif (
        isinstance(current_bridge_sha, str)
        and re.fullmatch(r"[0-9a-fA-F]{64}", current_bridge_sha)
        and bridge_hash.lower() != current_bridge_sha.lower()
    ):
        issues.append("outdated bridge DLL (update available)")

    fallback_mode = meta.get("fallbackMode")
    if fallback_mode not in ("symlink", "copy", "none"):
        issues.append(f"invalid metadata fallbackMode: {fallback_mode!r}")
        fallback_mode = None

    fallback_target = meta.get("fallbackTarget")
    if fallback_target is not None and not isinstance(fallback_target, str):
        issues.append("invalid metadata fallbackTarget")

    fallback_hash = meta.get("fallbackSha256")
    if fallback_hash is not None and not isinstance(fallback_hash, str):
        issues.append("invalid metadata fallbackSha256")

    sys32 = os.path.join(bottle, "drive_c", "windows", "system32")
    for name in bridge_names:
        path = os.path.join(sys32, name)
        if not os.path.isfile(path):
            issues.append(f"missing bridge DLL: {name}")
            continue
        if bridge_hash is not None:
            actual = sha256_file(path)
            if actual is None:
                issues.append(f"unreadable bridge DLL: {name}")
            elif actual.lower() != bridge_hash.lower():
                issues.append(f"modified bridge DLL: {name}")

    if fallback_mode in ("symlink", "copy"):
        fallback_path = os.path.join(sys32, fallback_name)
        if os.path.islink(fallback_path) and not os.path.exists(fallback_path):
            issues.append(f"broken fallback symlink: {fallback_name}")
        elif not os.path.exists(fallback_path):
            issues.append(f"missing fallback DLL: {fallback_name}")

    overrides = parse_overrides(os.path.join(bottle, "user.reg"))
    for name in override_names:
        if name not in overrides:
            issues.append(f"missing DllOverride: {name}")

    dosdevices_dir = os.path.join(bottle, "dosdevices")
    z_path = os.path.join(dosdevices_dir, "z:")
    if not os.path.islink(z_path):
        issues.append("invalid Z: drive mapping: missing dosdevices/z: symlink (expected /)")
    else:
        dest = os.readlink(z_path)
        resolved = os.path.realpath(os.path.join(dosdevices_dir, dest))
        if resolved != "/":
            issues.append(f"invalid Z: drive mapping: points to {dest} (expected /)")

    return ("OK" if not issues else "ISSUE"), issues


def print_report(bottle, status, issues):
    name = os.path.basename(os.path.normpath(bottle))
    if status == "ISSUE":
        print(f"ISSUE: {name} ({bottle}) - " + "; ".join(issues))
    else:
        print(f"{status}: {name} ({bottle})")


def main():
    if target:
        status, issues = inspect_bottle(target, current_bridge_sha)
        print_report(target, status, issues)
        return 1 if status == "ISSUE" else 0

    bottles_dir_exists = os.path.isdir(bottles_dir)
    if not bottles_dir_exists:
        print(f"(Bottles directory does not exist: {bottles_dir})")

    inspected = 0
    any_issue = False
    for bottle in discover_prefixes():
        if not os.path.exists(os.path.join(bottle, manifest_name)):
            continue
        inspected += 1
        status, issues = inspect_bottle(bottle, current_bridge_sha)
        print_report(bottle, status, issues)
        if status == "ISSUE":
            any_issue = True

    if inspected == 0 and bottles_dir_exists:
        print("(No installed MacXInput bridges found)")

    return 1 if any_issue else 0


sys.exit(main())
PYEOF
}

bottle_has_bridge_artifacts() {
  local bottle_path="$1"
  local sys32="${bottle_path}/drive_c/windows/system32"

  if [[ -e "${bottle_path}/${MANIFEST_NAME}" || -L "${bottle_path}/${MANIFEST_NAME}" ]]; then
    return 0
  fi
  if [[ -e "${sys32}/${FALLBACK_DLL_NAME}" || -L "${sys32}/${FALLBACK_DLL_NAME}" ]]; then
    return 0
  fi

  local dll
  for dll in "${DLL_NAMES[@]}"; do
    if [[ -e "${sys32}/${dll}.macxinput.bak" || -e "${sys32}/${dll}.macxinput.absent" ]]; then
      return 0
    fi
  done
  return 1
}

install_bottle() {
  local bottle_path="$1"
  local explicit_fallback="$2"
  local bottles_dir="$3"
  local bridge_sha="$4"
  local sys32="${bottle_path}/drive_c/windows/system32"
  local dll dest bak absent
  local fallback_path fallback_mode fallback_target fallback_sha
  local fallback_plan="copy_or_none"
  local resolved_target=""

  fallback_path="${sys32}/${FALLBACK_DLL_NAME}"
  fallback_mode="none"
  fallback_target=""
  fallback_sha=""

  if [[ -n "${explicit_fallback}" ]]; then
    fallback_plan="symlink"
    fallback_target="${explicit_fallback}"
  elif is_crossover_bottle "${bottle_path}" "${bottles_dir}"; then
    if resolved_target="$(resolve_crossover_app_xinput)"; then
      fallback_plan="symlink"
      fallback_target="${resolved_target}"
    elif resolved_target="$(resolve_symlink_regular_target "${sys32}/xinput1_4.dll")"; then
      fallback_plan="symlink"
      fallback_target="${resolved_target}"
    else
      fallback_plan="copy_or_none"
    fi
  else
    # Generic Wine prefix: never auto-link CrossOver.app's DLL.
    if [[ ! -f "${sys32}/xinput1_4.dll.macxinput.bak" && ! -f "${sys32}/xinput1_4.dll.macxinput.absent" ]]; then
      if resolved_target="$(resolve_symlink_regular_target "${sys32}/xinput1_4.dll")"; then
        fallback_plan="symlink"
        fallback_target="${resolved_target}"
      fi
    fi
  fi

  for dll in "${DLL_NAMES[@]}"; do
    dest="${sys32}/${dll}"
    bak="${dest}.macxinput.bak"
    absent="${dest}.macxinput.absent"
    if [[ ! -f "${bak}" && ! -f "${absent}" ]]; then
      if [[ -f "${dest}" ]]; then
        cp -p "${dest}" "${bak}"
      else
        : > "${absent}"
      fi
    fi
    rm -f "${dest}"
    cp "${DLL_DIR}/${dll}" "${dest}"
  done

  rm -f "${fallback_path}"
  if [[ "${fallback_plan}" == "symlink" ]]; then
    ln -sfn "${fallback_target}" "${fallback_path}"
    fallback_mode="symlink"
    fallback_sha="$(sha256_file "${fallback_target}")"
  elif [[ -f "${sys32}/xinput1_4.dll.macxinput.bak" ]]; then
    cp -p "${sys32}/xinput1_4.dll.macxinput.bak" "${fallback_path}"
    fallback_mode="copy"
    fallback_sha="$(sha256_file "${fallback_path}")"
  fi

  write_manifest "${bottle_path}" "${bridge_sha}" "${fallback_mode}" \
    "${fallback_target}" "${fallback_sha}"

  update_user_reg "${bottle_path}/user.reg" install
  echo "Installed MacXInput XInput bridge DLLs into: ${bottle_path}"
  echo "Set DllOverrides (xinput1_4, xinput1_3, xinput9_1_0) = native,builtin in user.reg."
  case "${fallback_mode}" in
    symlink)
      echo "Linked ${FALLBACK_DLL_NAME} -> ${fallback_target} (native controller fallback)."
      ;;
    copy)
      echo "Copied original Wine DLL to ${FALLBACK_DLL_NAME} (native controller fallback)."
      ;;
    none)
      echo "No Wine fallback DLL found; bridge will operate in shared-memory-only mode."
      ;;
  esac
  echo "Wrote bridge metadata: ${bottle_path}/${MANIFEST_NAME}"
}

uninstall_bottle() {
  local bottle_path="$1"
  local sys32="${bottle_path}/drive_c/windows/system32"
  local dll dest bak absent

  for dll in "${DLL_NAMES[@]}"; do
    dest="${sys32}/${dll}"
    bak="${dest}.macxinput.bak"
    absent="${dest}.macxinput.absent"
    if [[ -f "${bak}" ]]; then
      mv -f "${bak}" "${dest}"
    elif [[ -f "${absent}" ]]; then
      rm -f "${absent}" "${dest}"
    elif [[ -f "${dest}" ]]; then
      rm -f "${dest}"
    fi
  done

  rm -f "${sys32}/${FALLBACK_DLL_NAME}"
  rm -f "${bottle_path}/${MANIFEST_NAME}"
  update_user_reg "${bottle_path}/user.reg" uninstall
  echo "Uninstalled MacXInput XInput bridge DLLs from: ${bottle_path}"
  echo "Restored original DLLs (where backed up), removed ${FALLBACK_DLL_NAME},"
  echo "removed ${MANIFEST_NAME}, and removed xinput overrides from user.reg."
}

cmd="${1:-}"
if [[ -z "${cmd}" || "${cmd}" == "-h" || "${cmd}" == "--help" ]]; then
  usage
  exit 0
fi
shift

target=""
all_bottles=0
bottles_dir_override=""
wine_xinput_override=""
wine_xinput_set=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --all)
      all_bottles=1
      shift
      ;;
    --bottles-dir)
      if [[ $# -lt 2 ]]; then
        echo "Error: --bottles-dir requires a value." >&2
        exit 2
      fi
      bottles_dir_override="$2"
      shift 2
      ;;
    --wine-xinput)
      if [[ $# -lt 2 ]]; then
        echo "Error: --wine-xinput requires a value." >&2
        exit 2
      fi
      wine_xinput_override="$2"
      wine_xinput_set=1
      shift 2
      ;;
    -*)
      echo "Error: unknown option '$1'" >&2
      usage
      exit 2
      ;;
    *)
      if [[ -z "${target}" ]]; then
        target="$1"
        shift
      else
        echo "Error: unexpected argument '$1'" >&2
        usage
        exit 2
      fi
      ;;
  esac
done

bottles_dir="$(resolve_bottles_dir "${bottles_dir_override}")"

case "${cmd}" in
  list)
    if [[ "${all_bottles}" -eq 1 ]]; then
      echo "Error: --all is only supported with 'install' and 'uninstall'." >&2
      usage
      exit 2
    fi
    echo "Bottles directory: ${bottles_dir}"
    if [[ ! -d "${bottles_dir}" ]]; then
      echo "(Directory does not exist or is not accessible)"
      exit 1
    fi
    found=0
    seen_paths=$'\n'
    for entry in "${bottles_dir}"/*; do
      if [[ -d "${entry}/drive_c/windows/system32" ]]; then
        rp="$(realpath_path "${entry}")"
        case "${seen_paths}" in
          *$'\n'"${rp}"$'\n'*) ;;
          *)
            seen_paths="${seen_paths}${rp}"$'\n'
            echo "  - $(basename "${entry}")"
            found=1
            ;;
        esac
      fi
    done
    while IFS= read -r reg_prefix; do
      [[ -n "${reg_prefix}" ]] || continue
      rp="${reg_prefix}"
      case "${seen_paths}" in
        *$'\n'"${rp}"$'\n'*) ;;
        *)
          seen_paths="${seen_paths}${rp}"$'\n'
          echo "  - $(basename "${reg_prefix}")"
          found=1
          ;;
      esac
    done < <(load_registered_prefixes)
    if [[ "${found}" -eq 0 ]]; then
      echo "  (No CrossOver bottles found)"
    fi
    ;;

  install)
    if [[ "${all_bottles}" -eq 1 && -n "${target}" ]]; then
      echo "Error: cannot specify both a bottle name/path and --all." >&2
      usage
      exit 2
    fi
    if [[ "${all_bottles}" -eq 0 && -z "${target}" ]]; then
      echo "Error: bottle name/path or --all is required." >&2
      usage
      exit 2
    fi

    explicit_fallback="${wine_xinput_override}"
    if [[ "${wine_xinput_set}" -eq 0 && -z "${explicit_fallback}" ]]; then
      explicit_fallback="${MACXINPUT_WINE_XINPUT14:-}"
    fi
    if [[ "${wine_xinput_set}" -eq 1 || -n "${MACXINPUT_WINE_XINPUT14:-}" ]]; then
      if [[ -z "${explicit_fallback}" || ! -f "${explicit_fallback}" ]]; then
        echo "Error: specified Wine xinput1_4.dll not found: ${explicit_fallback:-<empty>}" >&2
        exit 2
      fi
    fi

    target_bottles=()
    if [[ "${all_bottles}" -eq 1 ]]; then
      if [[ ! -d "${bottles_dir}" ]]; then
        echo "Error: Bottles directory does not exist or is not accessible: ${bottles_dir}" >&2
        exit 1
      fi
      seen_paths=$'\n'
      for entry in "${bottles_dir}"/*; do
        if [[ -d "${entry}/drive_c/windows/system32" ]]; then
          rp="$(realpath_path "${entry}")"
          case "${seen_paths}" in
            *$'\n'"${rp}"$'\n'*) ;;
            *)
              seen_paths="${seen_paths}${rp}"$'\n'
              target_bottles+=("${entry}")
              ;;
          esac
        fi
      done
      while IFS= read -r reg_prefix; do
        [[ -n "${reg_prefix}" ]] || continue
        rp="${reg_prefix}"
        case "${seen_paths}" in
          *$'\n'"${rp}"$'\n'*) ;;
          *)
            seen_paths="${seen_paths}${rp}"$'\n'
            target_bottles+=("${reg_prefix}")
            ;;
        esac
      done < <(load_registered_prefixes)
      if [[ ${#target_bottles[@]} -eq 0 ]]; then
        echo "Error: No Wine prefixes found in '${bottles_dir}' or the Wine prefix registry." >&2
        exit 1
      fi
    else
      resolved_target="$(resolve_prefix_path "${target}" "${bottles_dir}" 1)" || exit $?
      target_bottles+=("${resolved_target}")
    fi

    if [[ ! -f "${DLL_DIR}/xinput1_4.dll" ]]; then
      echo "DLLs not built yet; running ./Scripts/build-wine-dll.sh ..."
      "${ROOT_DIR}/Scripts/build-wine-dll.sh"
    fi

    bridge_sha="$(sha256_file "${DLL_DIR}/xinput1_4.dll")"
    for bottle_path in "${target_bottles[@]}"; do
      install_bottle "${bottle_path}" "${explicit_fallback}" "${bottles_dir}" "${bridge_sha}"
      registry_register "${bottle_path}"
    done
    if [[ "${all_bottles}" -eq 1 ]]; then
      echo "Installed MacXInput XInput bridge DLLs into ${#target_bottles[@]} bottle(s)."
    fi
    echo "Note: Restart CrossOver/bottle apps for changes to take effect."
    ;;

  uninstall)
    if [[ "${all_bottles}" -eq 1 && -n "${target}" ]]; then
      echo "Error: cannot specify both a bottle name/path and --all." >&2
      usage
      exit 2
    fi
    if [[ "${all_bottles}" -eq 0 && -z "${target}" ]]; then
      echo "Error: bottle name/path or --all is required." >&2
      usage
      exit 2
    fi

    if [[ "${all_bottles}" -eq 1 ]]; then
      if [[ ! -d "${bottles_dir}" ]]; then
        echo "Error: Bottles directory does not exist or is not accessible: ${bottles_dir}" >&2
        exit 1
      fi
      candidates=()
      seen_paths=$'\n'
      for entry in "${bottles_dir}"/*; do
        if [[ -d "${entry}/drive_c/windows/system32" ]]; then
          rp="$(realpath_path "${entry}")"
          case "${seen_paths}" in
            *$'\n'"${rp}"$'\n'*) ;;
            *)
              seen_paths="${seen_paths}${rp}"$'\n'
              candidates+=("${entry}")
              ;;
          esac
        fi
      done
      while IFS= read -r reg_prefix; do
        [[ -n "${reg_prefix}" ]] || continue
        rp="${reg_prefix}"
        case "${seen_paths}" in
          *$'\n'"${rp}"$'\n'*) ;;
          *)
            seen_paths="${seen_paths}${rp}"$'\n'
            candidates+=("${reg_prefix}")
            ;;
        esac
      done < <(load_registered_prefixes)
      installed_bottles=()
      skipped_count=0
      if [[ ${#candidates[@]} -gt 0 ]]; then
        for candidate in "${candidates[@]}"; do
          if bottle_has_bridge_artifacts "${candidate}"; then
            installed_bottles+=("${candidate}")
          else
            skipped_count=$((skipped_count + 1))
          fi
        done
      fi
      if [[ ${#installed_bottles[@]} -eq 0 ]]; then
        echo "(No installed MacXInput bridges found in: ${bottles_dir})"
        exit 0
      fi
      for bottle_path in "${installed_bottles[@]}"; do
        uninstall_bottle "${bottle_path}"
        registry_unregister "${bottle_path}"
      done
      echo "Uninstalled MacXInput XInput bridge DLLs from ${#installed_bottles[@]} bottle(s)."
      if [[ "${skipped_count}" -gt 0 ]]; then
        echo "(Skipped ${skipped_count} bottle(s) without MacXInput bridge)"
      fi
    else
      resolved_target="$(resolve_prefix_path "${target}" "${bottles_dir}" 1)" || exit $?
      uninstall_bottle "${resolved_target}"
      registry_unregister "${resolved_target}"
    fi
    ;;

  status)
    if [[ "${all_bottles}" -eq 1 ]]; then
      echo "Error: --all is only supported with 'install' and 'uninstall'." >&2
      usage
      exit 2
    fi
    resolved_target=""
    if [[ -n "${target}" ]]; then
      resolved_target="$(resolve_prefix_path "${target}" "${bottles_dir}" 2)" || exit $?
    fi
    set +e
    run_status "${bottles_dir}" "${resolved_target}"
    status_rc=$?
    set -e
    exit "${status_rc}"
    ;;

  *)
    echo "Error: unknown command '${cmd}'" >&2
    usage
    exit 2
    ;;
esac
