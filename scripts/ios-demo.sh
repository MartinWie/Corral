#!/bin/bash
# Screenshots and a video of the iPhone app with demo data: two sandbox machines ("MacBook Pro", "Build
# Server"; scripts/ios-sandbox.sh) with made-up sessions (scripts/ios-demo-sessions.py), then the UI tour
# (CorralUITests) in light and dark mode. Output: dist/ios-demo/{light,dark}-*.png and tour.mp4.
# Usage: scripts/ios-demo.sh [simulator name]
# CORRAL_LIVE=<test>: no tour, only that one of GestureTests, in a chat that grows meanwhile (testALiveChatHoldsStill,
# testAPhotoGoesAlong, testAConversationShowsItAll, testTheConnectionPage, testSharedChats: with a key that reaches only chats, and only the Mac,
# testWritingWithoutAConnection, testReadingWithoutAConnection: take the Mac away, testBotsStayWhileCorralIsClosed, testTheLockIsAboveWhatIsOpen), or TourTests/<test>. CORRAL_LOOK=dark: in dark mode.
set -euo pipefail
cd "$(dirname "$0")/.."
SIM=${1:-iPhone 17}
OUT=$PWD/dist/ios-demo

[[ -d vendor/ghostty-out-apple-vt/lib/ghostty-vt.xcframework ]] || scripts/build-ios-vt.sh
T=$(mktemp -d /tmp/cdemo.XXXXXX)
. scripts/ios-sandbox.sh
rec=""
look_before=""
finish() {
    [[ -n ${away:-} ]] && kill "$away" 2>/dev/null || true
    [[ -n ${grow:-} ]] && kill "$grow" 2>/dev/null || true
    [[ -n $rec ]] && kill -INT "$rec" 2>/dev/null && wait "$rec" 2>/dev/null
    [[ -n $look_before ]] && xcrun simctl ui "$SIM" appearance "$look_before" 2>/dev/null
    sandbox_cleanup
}
trap finish EXIT
swift build --product corral-server > "$T/build.log" 2>&1 || { tail -20 "$T/build.log"; exit 1; }
SERVER=$PWD/.build/debug/corral-server
mkdir -p "$T/media"
swift scripts/ios-demo-media.swift "$T/media"
# A clip: the settings screen turning dark.
command -v ffmpeg > /dev/null && ffmpeg -loglevel error -loop 1 -t 2 -i "$T/media/settings-light.png" -loop 1 -t 2 -i "$T/media/settings-dark.png" \
    -filter_complex "[0][1]xfade=transition=fade:duration=1:offset=1,format=yuv420p,scale=750:1500" -c:v libx264 -movflags +faststart \
    "$T/media/settings-switch.mp4"
ssh-keygen -q -t ecdsa -b 256 -m PKCS8 -N '' -f "$T/phone" -C demo-phone

pairing=""
specs=("mac:2232:MacBook Pro" "server:2233:Build Server") reach=""
if [[ ${CORRAL_LIVE:-} == testSharedChats ]]; then
    specs=("mac:2232:Alex’s MacBook") reach=":chats --phone 11111111-2222-3333-4444-555555555555"
fi
for spec in "${specs[@]}"; do
    IFS=: read -r name port title <<< "$spec"
    sandbox_start "$T/$name" "$port" "$T/phone.pub$reach"
    sandbox_server "$T/$name"
    code=$(python3 -I - "$name" "$title" "$(id -un)" "$port" "$(sandbox_fingerprint "$T/$name")" <<'PY'
import base64, json, sys, uuid
name, title, user, port, fp = sys.argv[1:]
info = {"phone": str(uuid.uuid4()).upper(), "machines": [
    {"id": name, "name": title, "user": user, "port": int(port), "addresses": ["127.0.0.1"], "hostKeys": [fp]}]}
print("corral-pair:1:" + base64.urlsafe_b64encode(json.dumps(info).encode()).decode().rstrip("="))
PY
)
    pairing+="$code"$'\n'
done

scripts/ios-project.sh
mkdir -p "$OUT"
rm -f "$OUT"/*.png "$OUT"/tour.mp4 "$OUT"/ui-*.log
xcrun simctl boot "$SIM" 2>/dev/null || true
look_before=$(xcrun simctl ui "$SIM" appearance)
export TEST_RUNNER_CORRAL_DEMO_KEY=$(base64 < "$T/phone" | tr -d '\n')
export TEST_RUNNER_CORRAL_DEMO_PAIRING=$pairing
export TEST_RUNNER_CORRAL_SHOTS=$OUT
# The hands-on checks too (GestureTests: image swipes, list filters).
[[ -z ${CORRAL_SWIPES:-} ]] || export TEST_RUNNER_CORRAL_SWIPES=1
status=0
# The test makes this file, and the Mac is out of reach while it is there.
export TEST_RUNNER_CORRAL_AWAY=$T/away TEST_RUNNER_CORRAL_CLOSED=$T/closed
if [[ ${CORRAL_LIVE:-} == *WithoutAConnection ]]; then
    (while sleep 0.2; do
        if [[ -f $T/away && -f $T/mac/sshd.pid ]]; then
            kill "$(cat "$T/mac/sshd.pid")"; rm -f "$T/mac/sshd.pid"
            pkill -f "stdio --socket $T/mac/s.sock" || true
        elif [[ ! -f $T/away && ! -f $T/mac/sshd.pid ]]; then
            /usr/sbin/sshd -f "$T/mac/sshd_config" -E "$T/mac/sshd.log"
            for _ in $(seq 20); do [[ -f $T/mac/sshd.pid ]] && break; sleep 0.1; done
        fi
    done) &
    away=$!
fi
only=CorralUITests looks="light dark" grow=""
if [[ -n ${CORRAL_LIVE:-} ]]; then
    only=CorralUITests/GestureTests/$CORRAL_LIVE looks=${CORRAL_LOOK:-light}
    [[ $CORRAL_LIVE != */* ]] || only=CorralUITests/$CORRAL_LIVE
    export TEST_RUNNER_CORRAL_LIVE=1
fi
for look in $looks; do
    xcrun simctl ui "$SIM" appearance "$look"
    for name in mac server; do [[ -d $T/$name ]] || continue; python3 -I scripts/ios-demo-sessions.py "$T/$name/s.sock" "$name" "$T/media" > /dev/null; done
    export TEST_RUNNER_CORRAL_SHOT_PREFIX="$look-"
    if [[ -n ${CORRAL_LIVE:-} ]]; then
        chat=$(ls "$T"/mac/home/.claude/projects/-work-ios-app/*.jsonl)
        withImages=$([[ $CORRAL_LIVE == testAConversationShowsItAll || $CORRAL_LIVE == testAnImageClosesWithASwipe ]] && echo 1 || true)
        [[ -z $withImages ]] || python3 -I - "$chat" "$T/media" <<'PY'
import base64, glob, json, sys, time
def image(name): return {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64.b64encode(open(f"{sys.argv[2]}/{name}.png", "rb").read()).decode()}}
def line(kind, content): return {"type": kind, "message": {"role": kind, "content": content}}
def call(name, **given): return {"type": "tool_use", "id": name, "name": name, "input": given}
with open(sys.argv[1], "a") as f:
    for o in [
        {"type": "system", "subtype": "compact_boundary"}, {**line("user", "This session is being continued"), "isCompactSummary": True},
        line("user", "<command-name>/model</command-name><command-args>opus</command-args>"),
        line("user", [{"type": "text", "text": "[Image #1] Is this the right gray?"}, image("settings-light")]),
        line("assistant", [call("Bash", command="swift test --filter Settings", description="Run the settings tests"), call("Read", file_path="/work/ios-app/Settings/Colors.swift"),
                           call("Edit", file_path="/work/ios-app/Settings/Colors.swift"), call("Grep", pattern="Color(.white)")]),
        line("assistant", [call("Read", file_path="/work/ios-app/screenshots/settings-dark.png")]),
        line("user", [{"type": "tool_result", "tool_use_id": "Read", "content": [image("settings-dark")]}]),
        line("assistant", [{"type": "text", "text": "## What changed\n\nNot quite, so I **changed** it:\n\n- The rows use `secondarySystemBackground`\n- The header follows the system\n  1. in light mode\n  2. in dark mode\n- [x] Tests pass\n\n> Gray 6 is for backgrounds only.\n\nNext is the about screen."}]),
        {"type": "queue-operation", "operation": "enqueue", "content": "Then do the about screen too"},
    ]: f.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()), **o}) + "\n")
PY
        [[ -n $withImages ]] && times=0 || times=2000
        (for ((i = 1; i < times; i++)); do
            printf '{"type":"assistant","timestamp":"%s","message":{"role":"assistant","content":[{"type":"text","text":"Live %d: one more screen follows the system."}]}}\n' \
                "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$i" >> "$chat"
            sleep 0.7
        done) &
        grow=$!
    fi
    rec=""
    if [[ $look == dark ]]; then
        xcrun simctl io "$SIM" recordVideo --codec h264 --force "$OUT/tour.mp4" > "$T/rec.log" 2>&1 &
        rec=$!
        sleep 1
    fi
    (cd ios && xcodebuild -project Corral.xcodeproj -scheme Corral -destination "platform=iOS Simulator,name=$SIM" \
        -derivedDataPath /tmp/corral-ios-dd -onlyUsePackageVersionsFromResolvedFile -only-testing:$only test \
        > "$T/ui-$look.log" 2>&1) || status=$?
    if [[ -n $rec ]]; then kill -INT "$rec"; wait "$rec" || true; rec=""; fi
    grep -E "Test Case .* (passed|failed)|error:" "$T/ui-$look.log" | tail -10 || true
    [[ $status == 0 ]] || { cp "$T/ui-$look.log" "$OUT/ui-$look.log"; break; }
done
ls "$OUT"
exit $status
