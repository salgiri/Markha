#!/bin/sh
# Fetches the pinned rclone for the Mac app: both architectures, each checked
# against a SHA-256 pinned here, joined into one universal binary.
# Output: apps/macos/build/rclone and apps/macos/build/rclone-COPYING.
# The pins were taken from rclone.org's and GitHub's SHA256SUMS (they agree).
# To move to a new rclone: change VERSION and both pins, then run the tests.
set -eu
VERSION=1.74.2
SHA_ARM64=e170fc4f225cbe3685695c4761259fe5883115a2b022a2f39b7298f946b8d898
SHA_AMD64=fc24831eefa3918c278c4a10be4de78288422426e2f7e64509205167f845874d

root="$(cd "$(dirname "$0")/.." && pwd)"
out="$root/apps/macos/build"
cache="$out/rclone-v$VERSION"
mkdir -p "$cache"

fetch() { # arch sha
  zip="$cache/rclone-v$VERSION-osx-$1.zip"
  [ -f "$zip" ] || curl -fsSL "https://downloads.rclone.org/v$VERSION/rclone-v$VERSION-osx-$1.zip" -o "$zip"
  echo "$2  $zip" | shasum -a 256 -c - >/dev/null || { rm -f "$zip"; echo "checksum mismatch: $zip" >&2; exit 1; }
  unzip -o -q -j "$zip" "rclone-v$VERSION-osx-$1/rclone" -d "$cache/$1"
}
fetch arm64 "$SHA_ARM64"
fetch amd64 "$SHA_AMD64"
lipo -create "$cache/arm64/rclone" "$cache/amd64/rclone" -output "$out/rclone"
chmod 755 "$out/rclone"
[ -f "$out/rclone-COPYING" ] || curl -fsSL "https://raw.githubusercontent.com/rclone/rclone/v$VERSION/COPYING" -o "$out/rclone-COPYING"
"$out/rclone" version | head -1
lipo -archs "$out/rclone"
