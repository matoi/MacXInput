#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DLL_DIR="${ROOT_DIR}/.build/wine-dll"
DLL_NAMES=("xinput1_4.dll" "xinput1_3.dll" "xinput9_1_0.dll")
OVERRIDE_NAMES=("xinput1_4" "xinput1_3" "xinput9_1_0")

usage() {
  cat << 'EOF'
Usage:
  ./Scripts/install-wine-dll.sh list [--bottles-dir DIR]
  ./Scripts/install-wine-dll.sh install <bottle-name-or-path> [--bottles-dir DIR]
  ./Scripts/install-wine-dll.sh uninstall <bottle-name-or-path> [--bottles-dir DIR]

Resolves CrossOver's Bottles directory automatically from:
  1. --bottles-dir DIR (or MACXINPUT_BOTTLES_DIR env var)
  2. defaults read com.codeweavers.CrossOver BottleDir
  3. ~/Library/Application Support/CrossOver/Bottles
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

resolve_bottle_path() {
  local target="$1"
  local bottles_dir="$2"

  if [[ -d "${target}/drive_c/windows/system32" ]]; then
    echo "${target}"
    return
  fi
  if [[ -d "${bottles_dir}/${target}/drive_c/windows/system32" ]]; then
    echo "${bottles_dir}/${target}"
    return
  fi

  echo "Error: Could not find CrossOver bottle '${target}' (checked direct path and '${bottles_dir}')." >&2
  exit 1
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

cmd="${1:-}"
if [[ -z "${cmd}" || "${cmd}" == "-h" || "${cmd}" == "--help" ]]; then
  usage
  exit 0
fi
shift

target=""
bottles_dir_override=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --bottles-dir)
      bottles_dir_override="${2:-}"
      shift 2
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
    echo "Bottles directory: ${bottles_dir}"
    if [[ ! -d "${bottles_dir}" ]]; then
      echo "(Directory does not exist or is not accessible)"
      exit 1
    fi
    found=0
    for entry in "${bottles_dir}"/*; do
      if [[ -d "${entry}/drive_c/windows/system32" ]]; then
        echo "  - $(basename "${entry}")"
        found=1
      fi
    done
    if [[ "${found}" -eq 0 ]]; then
      echo "  (No CrossOver bottles found)"
    fi
    ;;

  install)
    if [[ -z "${target}" ]]; then
      echo "Error: bottle name or path is required." >&2
      usage
      exit 2
    fi
    if [[ ! -f "${DLL_DIR}/xinput1_4.dll" ]]; then
      echo "DLLs not built yet; running ./Scripts/build-wine-dll.sh ..."
      "${ROOT_DIR}/Scripts/build-wine-dll.sh"
    fi
    bottle_path="$(resolve_bottle_path "${target}" "${bottles_dir}")"
    sys32="${bottle_path}/drive_c/windows/system32"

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
      cp "${DLL_DIR}/${dll}" "${dest}"
    done

    update_user_reg "${bottle_path}/user.reg" install
    echo "Installed MacXInput XInput bridge DLLs into: ${bottle_path}"
    echo "Set DllOverrides (xinput1_4, xinput1_3, xinput9_1_0) = native,builtin in user.reg."
    echo "Note: Restart CrossOver/bottle apps for changes to take effect."
    ;;

  uninstall)
    if [[ -z "${target}" ]]; then
      echo "Error: bottle name or path is required." >&2
      usage
      exit 2
    fi
    bottle_path="$(resolve_bottle_path "${target}" "${bottles_dir}")"
    sys32="${bottle_path}/drive_c/windows/system32"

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

    update_user_reg "${bottle_path}/user.reg" uninstall
    echo "Uninstalled MacXInput XInput bridge DLLs from: ${bottle_path}"
    echo "Restored original DLLs (where backed up) and removed xinput overrides from user.reg."
    ;;

  *)
    echo "Error: unknown command '${cmd}'" >&2
    usage
    exit 2
    ;;
esac
