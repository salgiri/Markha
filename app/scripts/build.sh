#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."

echo ">> swift build -c release"
swift build -c release

APP_NAME="Markha"
APP_DIR="build/${APP_NAME}.app"
BIN_PATH=".build/release/${APP_NAME}"

if [[ ! -x "${BIN_PATH}" ]]; then
    echo "Build failed: ${BIN_PATH} missing"
    exit 1
fi

rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS"
mkdir -p "${APP_DIR}/Contents/Resources"

cp "${BIN_PATH}" "${APP_DIR}/Contents/MacOS/${APP_NAME}"
cp "Resources/Info.plist" "${APP_DIR}/Contents/Info.plist"

# App icon (Finder / About / notifications).
if [[ -f "Resources/AppIcon.icns" ]]; then
    cp "Resources/AppIcon.icns" "${APP_DIR}/Contents/Resources/AppIcon.icns"
fi

# Copy the SwiftPM resource bundle (provider logos) so Bundle.module resolves at
# runtime inside the assembled .app.
BUNDLE=".build/release/${APP_NAME}_${APP_NAME}.bundle"
if [[ -d "${BUNDLE}" ]]; then
    cp -R "${BUNDLE}" "${APP_DIR}/Contents/Resources/"
    echo ">> Bundled resources: $(basename "${BUNDLE}")"
else
    echo ">> WARNING: resource bundle not found at ${BUNDLE}"
fi

# Ad-hoc code signature. Gives the bundle a stable code identity (cdhash) so
# macOS registers it for local notifications — UserNotifications refuses to work
# for a fully-unsigned app. No developer certificate required.
echo ">> Ad-hoc signing"
codesign --force --sign - --identifier app.markha.Markha "${APP_DIR}"
codesign -dv "${APP_DIR}" 2>&1 | grep -E 'Identifier|Signature=' || true

echo ">> Built bundle: $(pwd)/${APP_DIR}"
