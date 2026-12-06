#!/bin/sh
# Builds the Rust core for the Mac app and regenerates its Swift bindings.
# Usage: scripts/build-core-macos.sh [debug|release]   (default: release)
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
profile="${1:-release}"
flag=""; [ "$profile" = "release" ] && flag="--release"
cd "$root/core"
cargo build $flag -p markha-ffi
cargo run -q -p markha-ffi --features bindgen --bin uniffi-bindgen -- generate \
  --library "target/$profile/libmarkha_ffi.dylib" --language swift --out-dir "$root/apps/macos/Generated"
echo "core: core/target/$profile/libmarkha_ffi.a"
echo "bindings: apps/macos/Generated/"
