#!/bin/bash
# libghostty-vt as an xcframework (iOS, simulator, macOS) for the iPhone app, from the same Ghostty
# checkout and Zig as scripts/build-ghostty.sh, into vendor/ghostty-out-apple-vt.
set -euo pipefail
cd "$(dirname "$0")/.."
ZIG=vendor/zig-aarch64-macos-$(sed -n 's/^ZIG_VERSION=//p' scripts/build-ghostty.sh)/zig
[[ -x $ZIG && -d vendor/ghostty ]] || { echo "Run scripts/build-ghostty.sh first (Zig and Ghostty's source)." >&2; exit 1; }
rm -rf vendor/ghostty-out-apple-vt
(cd vendor/ghostty && "../../$ZIG" build -Doptimize=ReleaseFast -Demit-lib-vt=true -Demit-xcframework=true \
    -Demit-docs=false -Di18n=false -Dsentry=false -p ../ghostty-out-apple-vt)
test -d vendor/ghostty-out-apple-vt/lib/ghostty-vt.xcframework/ios-arm64
echo "Built vendor/ghostty-out-apple-vt/lib/ghostty-vt.xcframework"
