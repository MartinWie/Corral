#!/bin/bash
# iOS app tests in the simulator, the SSH ones against a throwaway sshd (scripts/ios-sandbox.sh) on
# 127.0.0.1:2222. Usage: scripts/ios-e2e.sh [simulator name]
set -euo pipefail
cd "$(dirname "$0")/.."
SIM=${1:-iPhone 17}
PORT=${CORRAL_E2E_PORT:-2222}

[[ -d vendor/ghostty-out-apple-vt/lib/ghostty-vt.xcframework ]] || scripts/build-ios-vt.sh
T=$(mktemp -d /tmp/ce2e.XXXXXX)
LOG=${CORRAL_E2E_LOG:-$T/test.log}
. scripts/ios-sandbox.sh
trap sandbox_cleanup EXIT
swift build --product corral-server > "$T/build.log" 2>&1 || { tail -20 "$T/build.log"; exit 1; }
SERVER=$PWD/.build/debug/corral-server
ssh-keygen -q -t ecdsa -b 256 -m PKCS8 -N '' -f "$T/client" -C e2e-phone
ssh-keygen -q -t ecdsa -b 256 -m PKCS8 -N '' -f "$T/watcher" -C e2e-watcher
# The full key, and one with the line a phone gets by default (approve-only), on the same server.
PHONE=$(uuidgen | tr 'A-Z' 'a-z')
sandbox_start "$T/m" "$PORT" "$T/client.pub: --phone $PHONE" "$T/watcher.pub: --phone $(uuidgen | tr 'A-Z' 'a-z') --approve-only"

scripts/ios-project.sh
cd ios
export TEST_RUNNER_CORRAL_E2E_PORT=$PORT
export TEST_RUNNER_CORRAL_E2E_USER=$(id -un)
export TEST_RUNNER_CORRAL_E2E_HOSTKEY=$(sandbox_fingerprint "$T/m")
export TEST_RUNNER_CORRAL_E2E_PHONE=$PHONE
export TEST_RUNNER_CORRAL_E2E_KEY=$(base64 < "$T/client" | tr -d '\n')
# What the app itself connects with (`Remote`), instead of the simulator's own key.
export TEST_RUNNER_CORRAL_DEMO_KEY=$TEST_RUNNER_CORRAL_E2E_KEY
export TEST_RUNNER_CORRAL_E2E_WATCHER=$(base64 < "$T/watcher" | tr -d '\n')
mkdir -p "$T/media"
export TEST_RUNNER_CORRAL_E2E_MEDIA=$T/media
status=0
xcodebuild -project Corral.xcodeproj -scheme Corral -destination "platform=iOS Simulator,name=$SIM" \
    -derivedDataPath /tmp/corral-ios-dd -onlyUsePackageVersionsFromResolvedFile -only-testing:CorralTests test > "$LOG" 2>&1 || status=$?
grep -E "✔|✘|error:|Test run with" "$LOG" | tail -30 || true
if [[ $status != 0 ]]; then
    echo "sshd log:"; tail -20 "$T/m/sshd.log"
    [[ -n ${CORRAL_E2E_LOG:-} ]] || { cp "$LOG" /tmp/corral-ios-e2e-failed.log; echo "log: /tmp/corral-ios-e2e-failed.log"; }
fi
exit $status
