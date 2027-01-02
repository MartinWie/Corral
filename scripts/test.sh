#!/usr/bin/env bash
# Runs all tests, or those the arguments pick (`--filter X`). The CLT don't find the swift-testing macro
# plugin on their own. corral-hook (and corral-server) are built first: tests run the real binaries.
set -euo pipefail
cd "$(dirname "$0")/.."
PLUGIN=(-Xswiftc -plugin-path -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing)
swift build --product corral-hook >/dev/null
# The server's tests run the real corral-server (attach client), built when libghostty-vt is there.
if [[ -f vendor/ghostty-out/lib/libghostty-vt.a ]]; then swift build --product corral-server >/dev/null; fi
if [[ $# -gt 0 ]]; then exec swift test "${PLUGIN[@]}" "$@"; fi

# All of them: side by side, as each process does its UI work on one main thread. The last part takes
# whatever the others leave, so a new suite is never missed.
swift build --build-tests "${PLUGIN[@]}"
LOGS=$(mktemp -d -t corral-tests)
trap 'rm -rf "$LOGS"' EXIT
OTHERS=('CorralCoreTests\.' 'CorralServerTests\.' 'CorralKitTests\.S' 'CorralKitTests\.[A-E]')
pids=()
part() { swift test --skip-build --ignore-lock "${PLUGIN[@]}" "$@" >"$LOGS/${#pids[@]}" 2>&1 & pids+=($!); }
skips=()
for p in "${OTHERS[@]}"; do part --filter "$p"; skips+=(--skip "$p"); done
part "${skips[@]}"
failed=0
for i in "${!pids[@]}"; do
    wait "${pids[$i]}" || failed=1
    cat "$LOGS/$i"
done
exit $failed
