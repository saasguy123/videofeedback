#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG="release"

if [[ "${1:-}" == "--debug" ]]; then
    CONFIG="debug"
fi

APP_NAME="Videofeedback"
DIST_DIR="${ROOT_DIR}/dist"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "==> Building ${APP_NAME} (${CONFIG})..."
cd "${ROOT_DIR}"
swift build -c "${CONFIG}"

BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
BINARY_PATH="${BIN_DIR}/${APP_NAME}"

if [[ ! -x "${BINARY_PATH}" ]]; then
    echo "Error: built binary not found at ${BINARY_PATH}" >&2
    exit 1
fi

echo "==> Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BINARY_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${CONTENTS_DIR}/Info.plist"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

# Copy any SwiftPM resource bundles emitted alongside the executable
while IFS= read -r -d '' bundle; do
    cp -R "${bundle}" "${RESOURCES_DIR}/"
done < <(find "${BIN_DIR}" -maxdepth 1 -name '*.bundle' -print0)

# Copy any extra resource files (excluding Info.plist)
if [[ -d "${ROOT_DIR}/Resources" ]]; then
    while IFS= read -r -d '' asset; do
        cp -R "${asset}" "${RESOURCES_DIR}/"
    done < <(find "${ROOT_DIR}/Resources" -mindepth 1 -maxdepth 1 ! -name 'Info.plist' -print0)
fi

SIGN_IDENTITY="${CODESIGN_IDENTITY:--}"
echo "==> Signing ${APP_BUNDLE} (identity: ${SIGN_IDENTITY})..."
codesign --force --deep --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"

echo ""
echo "Built ${APP_BUNDLE}"
echo ""
echo "Launch with:"
echo "  open \"${APP_BUNDLE}\""
echo ""
echo "Note: Grant Screen Recording & Microphone permissions to Videofeedback.app"
echo "in System Settings -> Privacy & Security (Accessibility is optional)."
