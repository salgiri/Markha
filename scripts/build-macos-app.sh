#!/bin/sh
# Builds Markha.app (v2): Rust core -> XCFramework -> SwiftPM -> app bundle with
# the pinned rclone inside -> ad-hoc signature (no Apple Developer account).
# Usage: scripts/build-macos-app.sh [release|debug]   (default: release)
# Output: apps/macos/build/app.noindex/Markha.app (".noindex": Spotlight and the Apps list skip
# it, so the copy in /Applications stays the only Markha people see)
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
profile="${1:-release}"
mac="$root/apps/macos"
out="$mac/build"
mkdir -p "$out"

"$root/scripts/build-core-macos.sh" "$profile" >/dev/null
[ -x "$out/rclone" ] || "$root/scripts/fetch-rclone-macos.sh" >/dev/null

# The static library plus a header folder whose module map names the module
# the generated Swift imports.
hdr="$out/ffi-headers"
rm -rf "$hdr" "$out/MarkhaFFI.xcframework"
mkdir -p "$hdr"
cp "$mac/Generated/markha_ffiFFI.h" "$hdr/"
cp "$mac/Generated/markha_ffiFFI.modulemap" "$hdr/module.modulemap"
xcodebuild -create-xcframework -library "$root/core/target/$profile/libmarkha_ffi.a" \
  -headers "$hdr" -output "$out/MarkhaFFI.xcframework" >/dev/null

bin="$mac/.build/$profile/Markha"
# Without this a failed compile would leave the last good binary to be packaged.
rm -f "$bin"
swift build -c "$profile" --package-path "$mac" 2>&1 | grep -E "error|warning: .*Sources/Markha" || true
[ -x "$bin" ] || { echo "swift build failed" >&2; exit 1; }

app="$out/app.noindex/Markha.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/Markha"
cp "$mac/Resources/Info.plist" "$app/Contents/Info.plist"
cp "$mac/Resources/AppIcon.icns" "$mac/Resources/MenuBarLogo.pdf" "$mac/Resources/MenuBarAttention.pdf" \
  "$app/Contents/Resources/"
cp "$out/rclone" "$app/Contents/Helpers/rclone"
cp "$out/rclone-COPYING" "$app/Contents/Resources/rclone-COPYING"

# Inner code first, then the app. A stable ad-hoc identity is what lets macOS
# register Markha for notifications and as a login item.
codesign --force --sign - "$app/Contents/Helpers/rclone"
codesign --force --sign - --identifier app.markha.Markha "$app"
echo "$app"
