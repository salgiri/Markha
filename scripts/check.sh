#!/bin/sh
# Pre-flight for v2: file-size guard, formatting, lints, tests, the Mac app build. Run before every commit.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
"$root/scripts/guard.sh"
cd "$root/core"
cargo fmt --check
cargo clippy --all-targets -- -D warnings
cargo test -q
"$root/scripts/smoke-macos.sh" >/dev/null && echo "smoke: Swift drives the core OK"
"$root/scripts/build-macos-app.sh" debug >/dev/null && echo "app: Markha.app builds"
