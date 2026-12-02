#!/usr/bin/env bash
# Runs all tests. The CLT don't find the swift-testing macro plugin on their own.
# corral-hook (and corral-server) are built first: tests run the real binaries.
set -euo pipefail
cd "$(dirname "$0")/.."
swift build --product corral-hook >/dev/null
# The server's tests run the real corral-server (attach client), built when libghostty-vt is there.
if [[ -f vendor/ghostty-out/lib/libghostty-vt.a ]]; then swift build --product corral-server >/dev/null; fi
swift test -Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing "$@"
