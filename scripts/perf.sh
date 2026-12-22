#!/usr/bin/env bash
# Performance budgets in isolation (serial, release build) and the real-app benchmark.
#   scripts/perf.sh          budget tests (fake terminals) — fails when a budget is exceeded
#   scripts/perf.sh --app    also runs dist/Corral.app headless (CORRAL_BENCH) with real terminals
#   scripts/perf.sh --app --check   and fails on scripts/perf-budgets.json or a regression past the
#                                   last release (dist/perf-baseline.json); release.sh runs this
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == "--app" ]]; then
    # With the display asleep each redraw costs ~2 ms per open session, whatever the build: create and
    # close then read several times too high.
    if ! python3 -c 'import ctypes, sys
cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
sys.exit(1 if cg.CGDisplayIsAsleep(cg.CGMainDisplayID()) else 0)'; then
        echo "the display is asleep: wake it and run again (its timings would be wrong)" >&2
        exit 1
    fi
    caffeinate -d -w $$ &
fi
LOG=$(mktemp -t corral-perf)
swift build -c release --product corral-hook >/dev/null
if ! CORRAL_PERF=1 swift test -c release --no-parallel --filter 'PerformanceTests|SidebarDiffTests/planCostStaysFlat|RemoteIOCopyTests/largeCopyThroughput|RemoteIOForwardTests|RemoteIOServiceTests' \
        -Xswiftc -enable-testing -Xswiftc -plugin-path \
        -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing >"$LOG" 2>&1; then
    grep -E 'PERF|✘|↳|error:' "$LOG" | grep -v 'Testing Library\|Target Platform' >&2
    echo "perf budgets failed, full log: $LOG" >&2
    exit 1
fi
grep -E 'PERF' "$LOG"

if [[ "${1:-}" == "--app" ]]; then
    DIST=${CORRAL_DIST:-dist}
    APP=$DIST/Corral.app/Contents/MacOS/Corral
    [[ -x "$APP" ]] || { echo "build the app first: scripts/bundle.sh" >&2; exit 1; }
    # A bench of an older build passes or fails for the wrong code.
    if [[ -n $(find Sources Package.swift -newer "$APP" -type f -print -quit) ]]; then
        echo "$APP is older than Sources: run scripts/bundle.sh first" >&2
        exit 1
    fi
    # Headless: throwaway state, a window never ordered in, no focus change, no control socket.
    # A hung app must not hold up a release: killed after 10 minutes (its result then is missing).
    bench() {
        local out pid waited=0
        out=$(mktemp -t corral-bench).json
        CORRAL_BENCH="$out" "$APP" >/dev/null 2>&1 &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            if (( waited >= 600 )); then kill -9 "$pid" 2>/dev/null; echo "bench hung, killed" >&2; break; fi
            sleep 1
            waited=$((waited + 1))
        done
        wait "$pid" 2>/dev/null || true
        [[ -s "$out" ]] || echo '[]' >"$out"
        echo "$out"
    }
    # macOS checks a newly signed binary on its first run (~600 ms on launch_to_ready): not ours to time.
    "$APP" help >/dev/null 2>&1 || true
    RUN1=$(bench)
    if [[ "${2:-}" == "--check" ]]; then
        # Budgets plus the last release's numbers (machine-local, kept in dist/).
        rm -f "$DIST/perf-candidate.json"
        CHECK=(--baseline "$DIST/perf-baseline.json" --save "$DIST/perf-candidate.json")
        if ! scripts/perf-check.py "$RUN1" "${CHECK[@]}"; then
            echo "Running the bench again; each metric keeps its best of both runs." >&2
            RUN2=$(bench)
            if ! scripts/perf-check.py "$RUN1" "$RUN2" "${CHECK[@]}"; then
                # The Mac's state (load, display, GPU) moves these numbers for every build: the last
                # release benched now tells a regression from a slow moment. The gate still fails.
                # The appcast's newest entry: a zip left by an unpublished attempt is no release.
                LAST_V=$(grep -o 'sparkle:shortVersionString>[^<]*' "$DIST/appcast.xml" 2>/dev/null | sed -n 1,1p | cut -d'>' -f2 || true)
                LAST=$DIST/Corral-$LAST_V.zip
                if [[ -n "$LAST_V" && -f "$LAST" ]]; then
                    REF=$(mktemp -d -t corral-ref)
                    trap 'rm -rf "$REF"' EXIT
                    if ditto -x -k "$LAST" "$REF"; then
                        echo "Benching the last release ($(basename "$LAST" .zip)) for comparison…" >&2
                        REF_RUN=$(APP=$REF/Corral.app/Contents/MacOS/Corral bench)
                        scripts/perf-check.py "$RUN1" "$RUN2" --baseline "$DIST/perf-baseline.json" --reference "$REF_RUN" || true
                    fi
                fi
                exit 1
            fi
        fi
    else
        python3 - "$RUN1" <<'PY'
import json, sys
for m in json.load(open(sys.argv[1])):
    print(f"{m['name']:26} p50 {m['p50']:9.2f} p95 {m['p95']:9.2f} max {m['max']:9.2f} {m['unit']}")
PY
    fi
fi
