#!/bin/sh
# Packages a release of the Mac app for GitHub: a universal, ad-hoc signed Markha.app in a disk image
# with a shortcut to Applications, plus its SHA-256.
# Usage: scripts/package-macos.sh
# Output: dist/Markha-<version>.dmg and dist/Markha-<version>.dmg.sha256
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
app="$("$root/scripts/build-macos-app.sh" release | tail -1)"
version="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")"
[ "$(lipo -archs "$app/Contents/MacOS/Markha")" = "x86_64 arm64" ] || { echo "not universal" >&2; exit 1; }
codesign --verify --deep --strict "$app"

dist="$root/dist"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$dist"
ditto "$app" "$stage/Markha.app"
ln -s /Applications "$stage/Applications"
dmg="$dist/Markha-$version.dmg"
rm -f "$dmg"
hdiutil create -quiet -volname "Markha $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
(cd "$dist" && shasum -a 256 "Markha-$version.dmg" > "Markha-$version.dmg.sha256")
echo "$dmg"
cat "$dmg.sha256"
