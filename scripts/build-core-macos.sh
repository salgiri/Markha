#!/bin/sh
# Builds the Rust core for the Mac app and regenerates its Swift bindings.
# Usage: scripts/build-core-macos.sh [debug|release]   (default: release)
# A release build covers Apple Silicon and Intel in one universal library; a debug build covers this
# Mac only, to keep the pre-flight quick.
# Output: core/target/macos/<profile>/libmarkha_ffi.a and apps/macos/Generated/
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
profile="${1:-release}"
out="target/macos/$profile"
cd "$root/core"
mkdir -p "$out"
if [ "$profile" = "release" ]; then
  host="$(uname -m | sed 's/^arm64$/aarch64/')-apple-darwin"
  libs=""
  for target in aarch64-apple-darwin x86_64-apple-darwin; do
    cargo build --release -p markha-ffi --target "$target"
    libs="$libs target/$target/release/libmarkha_ffi.a"
  done
  # shellcheck disable=SC2086 # one path per word, none with spaces
  lipo -create $libs -output "$out/libmarkha_ffi.a"
  dylib="target/$host/release/libmarkha_ffi.dylib"
else
  cargo build -p markha-ffi
  cp target/debug/libmarkha_ffi.a "$out/libmarkha_ffi.a"
  dylib="target/debug/libmarkha_ffi.dylib"
fi
cargo run -q -p markha-ffi --features bindgen --bin uniffi-bindgen -- generate \
  --library "$dylib" --language swift --out-dir "$root/apps/macos/Generated"
echo "core: core/$out/libmarkha_ffi.a ($(lipo -archs "$out/libmarkha_ffi.a"))"
echo "bindings: apps/macos/Generated/"
