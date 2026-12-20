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
  ./Scripts/install-wine-dll.sh install (<bottle-name-or-path> | --all) [--bottles-dir DIR] [--crossover-xinput PATH]
  ./Scripts/install-wine-dll.sh uninstall (<bottle-name-or-path> | --all) [--bottles-dir DIR]
  ./Scripts/install-wine-dll.sh status [<bottle-name-or-path>] [--bottles-dir DIR]

Options:
  --all                     Apply `install` to all existing bottles (fails if none
                            exist) or `uninstall` to all bottles with an installed
                            MacXInput bridge (skips untouched bottles).
  --crossover-xinput PATH   Source Wine xinput1_4.dll used as the xinput1_4_wine.dll
                            fallback (also MACXINPUT_WINE_XINPUT14). When omitted,
                            CrossOver.app is auto-detected.

Resolves CrossOver's Bottles directory automatically from:
  1. --bottles-dir DIR (or MACXINPUT_BOTTLES_DIR env var)
  2. defaults read com.codeweavers.CrossOver BottleDir
  3. ~/Library/Application Support/CrossOver/Bottles

Exit codes for `status`: 0 = all inspected bottles healthy (or not installed),
1 = at least one issue, 2 = invalid arguments.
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

resolve_fallback_source() {
  local explicit="${1:-}"

  if [[ -n "${explicit}" ]]; then
    echo "${explicit}"
    return 0
  fi
  if [[ -n "${MACXINPUT_WINE_XINPUT14:-}" ]]; then
    echo "${MACXINPUT_WINE_XINPUT14}"
    return 0
  fi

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

  if [[ -f "${DLL_DIR}/xinput1_4.dll" ]]; then
    current_bridge_sha="$(sha256_file "${DLL_DIR}/xinput1_4.dll")"
  fi

  python3 - "${bottles_dir}" "${target}" "${current_bridge_sha}" << 'PYEOF'
import hashlib
import json
import os
import re
import sys

bottles_dir = sys.argv[1]
target = sys.argv[2] if len(sys.argv) > 2 else ""
current_bridge_sha = sys.argv[3] if len(sys.argv) > 3 else ""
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


def resolve_bottle(candidate, root):
    if os.path.isdir(os.path.join(candidate, "drive_c", "windows", "system32")):
        return candidate
    joined = os.path.join(root, candidate)
    if os.path.isdir(os.path.join(joined, "drive_c", "windows", "system32")):
        return joined
    return None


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

    return ("OK" if not issues else "ISSUE"), issues


def print_report(bottle, status, issues):
    name = os.path.basename(os.path.normpath(bottle))
    if status == "ISSUE":
        print(f"ISSUE: {name} ({bottle}) - " + "; ".join(issues))
    else:
        print(f"{status}: {name} ({bottle})")


def main():
    if target:
        bottle = resolve_bottle(target, bottles_dir)
        if bottle is None:
            print(
                f"Error: Could not find CrossOver bottle '{target}' "
                f"(checked direct path and '{bottles_dir}').",
                file=sys.stderr,
            )
            return 2
        status, issues = inspect_bottle(bottle, current_bridge_sha)
        print_report(bottle, status, issues)
        return 1 if status == "ISSUE" else 0

    if not os.path.isdir(bottles_dir):
        print(f"(Bottles directory does not exist: {bottles_dir})")
        return 0

    inspected = 0
    any_issue = False
    for entry in sorted(os.listdir(bottles_dir)):
        bottle = os.path.join(bottles_dir, entry)
        if not os.path.isdir(bottle):
            continue
        if not os.path.exists(os.path.join(bottle, manifest_name)):
            continue
        inspected += 1
        status, issues = inspect_bottle(bottle, current_bridge_sha)
        print_report(bottle, status, issues)
        if status == "ISSUE":
            any_issue = True

    if inspected == 0:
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
  local fallback_source="$2"
  local bridge_sha="$3"
  local sys32="${bottle_path}/drive_c/windows/system32"
  local dll dest bak absent
  local fallback_path fallback_mode fallback_target fallback_sha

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

  fallback_path="${sys32}/${FALLBACK_DLL_NAME}"
  fallback_mode="none"
  fallback_target=""
  fallback_sha=""

  rm -f "${fallback_path}"
  if [[ -n "${fallback_source}" && -f "${fallback_source}" ]]; then
    ln -sfn "${fallback_source}" "${fallback_path}"
    fallback_mode="symlink"
    fallback_target="${fallback_source}"
    fallback_sha="$(sha256_file "${fallback_source}")"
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
crossover_xinput_override=""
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
    --crossover-xinput)
      if [[ $# -lt 2 ]]; then
        echo "Error: --crossover-xinput requires a value." >&2
        exit 2
      fi
      crossover_xinput_override="$2"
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

    fallback_source="$(resolve_fallback_source "${crossover_xinput_override}" || true)"
    if [[ -n "${crossover_xinput_override}" || -n "${MACXINPUT_WINE_XINPUT14:-}" ]]; then
      if [[ -z "${fallback_source}" || ! -f "${fallback_source}" ]]; then
        echo "Error: specified Wine xinput1_4.dll not found: ${fallback_source:-<empty>}" >&2
        exit 2
      fi
    fi

    target_bottles=()
    if [[ "${all_bottles}" -eq 1 ]]; then
      if [[ ! -d "${bottles_dir}" ]]; then
        echo "Error: Bottles directory does not exist or is not accessible: ${bottles_dir}" >&2
        exit 1
      fi
      for entry in "${bottles_dir}"/*; do
        if [[ -d "${entry}/drive_c/windows/system32" ]]; then
          target_bottles+=("${entry}")
        fi
      done
      if [[ ${#target_bottles[@]} -eq 0 ]]; then
        echo "Error: No CrossOver bottles found in '${bottles_dir}'." >&2
        exit 1
      fi
    else
      target_bottles+=("$(resolve_bottle_path "${target}" "${bottles_dir}")")
    fi

    if [[ ! -f "${DLL_DIR}/xinput1_4.dll" ]]; then
      echo "DLLs not built yet; running ./Scripts/build-wine-dll.sh ..."
      "${ROOT_DIR}/Scripts/build-wine-dll.sh"
    fi

    bridge_sha="$(sha256_file "${DLL_DIR}/xinput1_4.dll")"
    for bottle_path in "${target_bottles[@]}"; do
      install_bottle "${bottle_path}" "${fallback_source}" "${bridge_sha}"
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
      installed_bottles=()
      skipped_count=0
      for entry in "${bottles_dir}"/*; do
        if [[ -d "${entry}/drive_c/windows/system32" ]]; then
          if bottle_has_bridge_artifacts "${entry}"; then
            installed_bottles+=("${entry}")
          else
            skipped_count=$((skipped_count + 1))
          fi
        fi
      done
      if [[ ${#installed_bottles[@]} -eq 0 ]]; then
        echo "(No installed MacXInput bridges found in: ${bottles_dir})"
        exit 0
      fi
      for bottle_path in "${installed_bottles[@]}"; do
        uninstall_bottle "${bottle_path}"
      done
      echo "Uninstalled MacXInput XInput bridge DLLs from ${#installed_bottles[@]} bottle(s)."
      if [[ "${skipped_count}" -gt 0 ]]; then
        echo "(Skipped ${skipped_count} bottle(s) without MacXInput bridge)"
      fi
    else
      bottle_path="$(resolve_bottle_path "${target}" "${bottles_dir}")"
      uninstall_bottle "${bottle_path}"
    fi
    ;;

  status)
    if [[ "${all_bottles}" -eq 1 ]]; then
      echo "Error: --all is only supported with 'install' and 'uninstall'." >&2
      usage
      exit 2
    fi
    set +e
    run_status "${bottles_dir}" "${target}"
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
