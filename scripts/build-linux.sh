#!/usr/bin/env bash
# The session server for Linux hosts: corral-server and corral-hook, built in a Swift container (Docker)
# with the Swift runtime linked in, so a host needs only glibc and libstdc++.
#   scripts/build-linux.sh           → dist/linux-<arch>/{corral-server,corral-hook}
#   scripts/build-linux.sh --test    also runs CorralServerTests on Linux
#   ARCH=x86_64 scripts/build-linux.sh   another architecture (default: aarch64, emulated otherwise)
# libghostty-vt for Linux is cross-built with the vendored Zig into vendor/ghostty-out-linux-<arch>.
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH=${ARCH:-aarch64}
# swift:6.4-noble (6.4.3) pinned per platform by manifest digest, so a retagged image can't change
# what ships. Docker keeps one platform per tag; by digest both live side by side and nothing is
# pulled unchecked. To move on: docker buildx imagetools inspect swift:<tag>
SWIFT_AMD64=sha256:6257929ee2aa73b6a2dbfffb0518522964194fb9885455c131c4aaafcb805a17
SWIFT_ARM64=sha256:6289c5303f8dfb894828fcdd004056201e2a4bc8643d17967ae17b95645f2537
ZIG=vendor/zig-aarch64-macos-0.17.1/zig
TEST=0
for arg in "$@"; do
    case $arg in
        --test) TEST=1 ;;
        *) echo "unknown option $arg" >&2; exit 2 ;;
    esac
done
case $ARCH in
    aarch64) PLATFORM=linux/arm64 DIGEST=$SWIFT_ARM64 ;;
    x86_64) PLATFORM=linux/amd64 DIGEST=$SWIFT_AMD64 ;;
    *) echo "unsupported ARCH $ARCH" >&2; exit 2 ;;
esac

[[ -x $ZIG && -d vendor/ghostty ]] || { echo "Run scripts/build-ghostty.sh first (Zig and Ghostty's source)." >&2; exit 1; }
VT=vendor/ghostty-out-linux-$ARCH
if [[ ! -f $VT/lib/libghostty-vt.a || vendor/ghostty-out/lib/libghostty.a -nt $VT/lib/libghostty-vt.a ]]; then
    # glibc 2.35: Ubuntu 22.04 and newer.
    (cd vendor/ghostty && "../../$ZIG" build -Doptimize=ReleaseFast -Demit-lib-vt=true -Dtarget=$ARCH-linux-gnu.2.35 \
        -Demit-docs=false -Di18n=false -Dsentry=false -p "../ghostty-out-linux-$ARCH")
fi

SCRATCH=.build-linux-$ARCH
OUT=dist/linux-$ARCH
IMAGE=${CORRAL_SWIFT_IMAGE:-swift@$DIGEST}
run() { docker run --rm --pull=never --platform "$PLATFORM" -v "$PWD":/src -w /src "$IMAGE" "$@"; }
docker image inspect --platform "$PLATFORM" "$IMAGE" >/dev/null 2>&1 || docker pull -q --platform "$PLATFORM" "$IMAGE" >/dev/null
log=$(mktemp)
if ! run sh -c "swift build -c release --static-swift-stdlib --scratch-path $SCRATCH --product corral-server && \
                swift build -c release --static-swift-stdlib --scratch-path $SCRATCH --product corral-hook" >"$log" 2>&1; then
    tail -40 "$log"; rm -f "$log"; exit 1
fi
mkdir -p "$OUT"
BIN=$(run swift build -c release --scratch-path $SCRATCH --show-bin-path 2>/dev/null | tail -1 | sed "s|^/src/||")
for p in corral-server corral-hook; do cp "$BIN/$p" "$OUT/$p"; done
# Debug symbols hold the build's paths.
run strip "$OUT/corral-server" "$OUT/corral-hook"
echo "Built $OUT ($(du -h "$OUT/corral-server" | cut -f1) server)"

if [[ $TEST == 1 ]]; then
    # zsh: the login-shell tests. Output to a file: piping would hide the exit status.
    if ! run sh -c "apt-get -qq update >/dev/null && apt-get -qq install -y zsh >/dev/null 2>&1; \
                    swift build --build-tests --scratch-path $SCRATCH-test && \
                    swift test --skip-build --scratch-path $SCRATCH-test --filter CorralServerTests" >"$log" 2>&1; then
        grep -E "recorded an issue|Test run with|error:" "$log" | sed -n 1,40p; echo "Linux tests failed (log: $log)" >&2; exit 1
    fi
    grep -E "Test run with" "$log"
fi
rm -f "$log"
