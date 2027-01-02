#!/usr/bin/env bash
# Whether a sandbox stays out of this Mac, its networks and Tailscale, with real Docker and from inside a real sandbox:
# made-up services are tried without the rules (each must be reached, else the test proves nothing), then with them, then
# as root with tools against them, and all again after each restart, change and update. Prints a table without addresses.
#   scripts/sandbox-net.sh [Corral-linux-aarch64.tar.gz]
# Uses this Mac's own addresses and the router's, nothing else of the home network. With Tailscale off, its part says
# "not tested". Leaves nothing behind.
set -euo pipefail
cd "$(dirname "$0")/.."
SERVER=${1:-dist/Corral-linux-aarch64.tar.gz}
[[ -f $SERVER ]] || { echo "No $SERVER: scripts/build-linux.sh and scripts/bundle.sh make it." >&2; exit 1; }
mkdir -p tmp
LOG=$(mktemp tmp/sandbox-net.XXXXXX) REPORT=$(mktemp tmp/sandbox-net.XXXXXX)
trap 'rm -f "$LOG" "$REPORT"' EXIT
status=0
CORRAL_LIVE_DOCKER=$(cd "$(dirname "$SERVER")" && pwd)/$(basename "$SERVER") CORRAL_NET_REPORT=$PWD/$REPORT \
    scripts/test.sh --filter LiveSandboxNetTests >"$LOG" 2>&1 || status=$?
cat "$REPORT"
grep -E "recorded an issue|↳|error:|Test run with [1-9]" "$LOG" | cut -c1-300 || true
exit $status
