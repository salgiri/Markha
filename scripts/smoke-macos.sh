#!/bin/sh
# Builds the core, then drives it from Swift inside a throwaway folder with the
# real rclone. Never touches the real Markha setup (sandboxed Env).
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
"$root/scripts/build-core-macos.sh" debug >/dev/null
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
gen="$root/apps/macos/Generated"
swiftc -parse-as-library -I "$gen" -Xcc -fmodule-map-file="$gen/markha_ffiFFI.modulemap" \
  "$gen/markha_ffi.swift" "$root/apps/macos/Smoke/main.swift" "$root/core/target/macos/debug/libmarkha_ffi.a" \
  -framework CoreServices -framework CoreFoundation -framework Security -o "$work/smoke" 2>&1 | grep -v '^warning' || true
mkdir -p "$work/run"
"$work/smoke" "$work/run" | tee "$work/out.txt"
grep -q "SMOKE OK" "$work/out.txt"
