#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_BUNDLE="${ROOT_DIR}/.build/MacXInput.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

echo "Building MacXInputApp (release)..."
swift build -c release --package-path "${ROOT_DIR}" --product MacXInputApp

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}"

cp "${ROOT_DIR}/.build/release/MacXInputApp" "${MACOS_DIR}/MacXInputApp"

cat > "${CONTENTS_DIR}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>MacXInputApp</string>
  <key>CFBundleIdentifier</key>
  <string>com.matoi.macxinput</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MacXInput</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
</dict>
</plist>
EOF

WINE_DLL_DIR="${ROOT_DIR}/.build/wine-dll"
WINE_DLL_NAMES=("xinput1_4.dll" "xinput1_3.dll" "xinput9_1_0.dll")
BUNDLED_DLL_DIR="${CONTENTS_DIR}/Resources/wine-dll"
MINGW_CC_BIN="${MINGW_CC:-x86_64-w64-mingw32-gcc}"

missing_wine_dll=0
for dll in "${WINE_DLL_NAMES[@]}"; do
  if [[ ! -f "${WINE_DLL_DIR}/${dll}" ]]; then
    missing_wine_dll=1
  fi
done

if [[ "${missing_wine_dll}" -eq 1 ]] && command -v "${MINGW_CC_BIN}" >/dev/null 2>&1; then
  echo "Building Windows bridge DLLs..."
  if ! "${ROOT_DIR}/Scripts/build-wine-dll.sh"; then
    echo "Warning: failed to build Windows bridge DLLs." >&2
  fi
fi

all_wine_dlls_present=1
for dll in "${WINE_DLL_NAMES[@]}"; do
  if [[ ! -f "${WINE_DLL_DIR}/${dll}" ]]; then
    all_wine_dlls_present=0
  fi
done

if [[ "${all_wine_dlls_present}" -eq 1 ]]; then
  mkdir -p "${BUNDLED_DLL_DIR}"
  for dll in "${WINE_DLL_NAMES[@]}"; do
    cp "${WINE_DLL_DIR}/${dll}" "${BUNDLED_DLL_DIR}/${dll}"
  done
else
  echo "Warning: Windows bridge DLLs not found in ${WINE_DLL_DIR}; building app without bundled wine-dll resources." >&2
fi

codesign --force --deep --sign - "${APP_BUNDLE}"
codesign --verify --verbose=2 "${APP_BUNDLE}"

echo "Built: ${APP_BUNDLE}"
echo "Launch with: open \"${APP_BUNDLE}\""
