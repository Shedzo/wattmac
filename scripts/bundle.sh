#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="WattMac"
APP_BUNDLE="${ROOT_DIR}/${APP_NAME}.app"
MODE="${1:-release}"

cd "${ROOT_DIR}"

if [[ "${MODE}" == "universal" ]]; then
    echo "Building ${APP_NAME} (universal: arm64 + x86_64)..."
    swift build -c release --arch arm64 --arch x86_64
    BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
    BIN_PATH="${BIN_DIR}/${APP_NAME}"
else
    echo "Building ${APP_NAME} (${MODE})..."
    swift build -c "${MODE}"
    BIN_DIR="$(swift build -c "${MODE}" --show-bin-path)"
    BIN_PATH="${BIN_DIR}/${APP_NAME}"
fi

if [[ ! -f "${BIN_PATH}" ]]; then
    echo "Error: binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "Assembling ${APP_BUNDLE}..."
rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"
if [[ -f "${ROOT_DIR}/Resources/AppIcon.icns" ]]; then
    cp "${ROOT_DIR}/Resources/AppIcon.icns" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"
fi

codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true

echo "Done! Launch with: open \"${APP_BUNDLE}\""
