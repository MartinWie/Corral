#!/usr/bin/env bash
# The session server for Linux hosts: corral-server and corral-hook, built in a Swift container (Docker)
# with the Swift runtime linked in, so a host needs only glibc 2.35 and libstdc++ 12 (Ubuntu 22.04, Debian 12) or
# newer. Checked before anything reaches dist/: what both programs ask for, and that they start on those two.
#   scripts/build-linux.sh           → dist/linux-<arch>/{corral-server,corral-hook}
#   scripts/build-linux.sh --test    also runs CorralServerTests on Linux
#   ARCH=x86_64 scripts/build-linux.sh   another architecture (default: aarch64, emulated otherwise)
# libghostty-vt for Linux is cross-built with the vendored Zig into vendor/ghostty-out-linux-<arch>.
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH=${ARCH:-aarch64}
# swift:6.4.3-jammy: a program needs at least the glibc it was linked on, so the image is the oldest Ubuntu promised.
# Pinned per platform by manifest digest, so a retagged image can't change what ships. Docker keeps one platform per tag; by digest both live side by side and nothing is
# pulled unchecked. To move on: docker buildx imagetools inspect swift:<tag>
SWIFT_AMD64=sha256:71d4b8d4b0a9c44218c1280ef25bc00abf140ad81f4d915310a7857e672ccfd5
SWIFT_ARM64=sha256:d1f309c24443df7562a6129b80ce88b9b2a3a0d240af894230e38df3e5fdb9e5
# ubuntu:22.04 and debian:bookworm-slim, pinned the same way.
OLDEST_AMD64="ubuntu@sha256:9040fa528ca1bf83869d9572c53fa2047335e980ac5606774b369d3363d97591 debian@sha256:89752e4ca018819124905ecbc6990f385c0e2aab3b7cf7ccb104d7ad3fc5ab5b"
OLDEST_ARM64="ubuntu@sha256:477286735e8d748f06cd3ed2891148bf5cdd1cd1651f1ec6931b79b5d308c056 debian@sha256:898b9f95fe67a02cfcc6bf94ad4876c4294e434edc9052e858cb430c2af40ec5"
ZIG=vendor/zig-aarch64-macos-0.17.1/zig
TEST=0
for arg in "$@"; do
    case $arg in
        --test) TEST=1 ;;
        *) echo "unknown option $arg" >&2; exit 2 ;;
    esac
done
case $ARCH in
    aarch64) PLATFORM=linux/arm64 DIGEST=$SWIFT_ARM64 OLDEST=$OLDEST_ARM64 ;;
    x86_64) PLATFORM=linux/amd64 DIGEST=$SWIFT_AMD64 OLDEST=$OLDEST_AMD64 ;;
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
fetch() { docker image inspect --platform "$PLATFORM" "$1" >/dev/null 2>&1 || docker pull -q --platform "$PLATFORM" "$1" >/dev/null; }
fetch "$IMAGE"
# Objects compiled against another image's headers ask for that image's glibc.
if [[ "$(cat "$SCRATCH/image" 2>/dev/null)" != "$IMAGE" ]]; then
    rm -rf "$SCRATCH" "$SCRATCH-test"
    mkdir -p "$SCRATCH" && echo "$IMAGE" >"$SCRATCH/image"
fi
log=$(mktemp)
if ! run sh -c "swift build -c release --static-swift-stdlib --scratch-path $SCRATCH --product corral-server && \
                swift build -c release --static-swift-stdlib --scratch-path $SCRATCH --product corral-hook" >"$log" 2>&1; then
    tail -40 "$log"; rm -f "$log"; exit 1
fi
BIN=$(run swift build -c release --scratch-path $SCRATCH --show-bin-path 2>/dev/null | tail -1 | sed "s|^/src/||")
SHIP=$SCRATCH/ship
mkdir -p "$SHIP" "$OUT"
for p in corral-server corral-hook; do cp "$BIN/$p" "$SHIP/$p"; done
# Debug symbols hold the build's paths.
run strip "$SHIP/corral-server" "$SHIP/corral-hook"

# The newest version of each library they ask for, against the promised one.
run sh -c 'for p in "$@"; do
    asks=$(objdump -T "$p" | grep -oE "(GLIBC|GLIBCXX|CXXABI)_[0-9.]+" | sort -Vu)
    echo "$asks" | grep -q ^GLIBC_ || { echo "$p: no glibc versions found in it" >&2; exit 1; }
    for most in GLIBC_2.35 GLIBCXX_3.4.30 CXXABI_1.3.13; do
        newest=$(echo "$asks" | grep "^${most%%_*}_" | tail -1)
        [ "$(printf "%s\n" $newest $most | sort -V | tail -1)" = $most ] && continue
        echo "$p asks for $newest, newer than the promised $most:" >&2; objdump -T "$p" | grep -F "$newest)" >&2; exit 1
    done
done' sh "$SHIP/corral-server" "$SHIP/corral-hook"
for old in $OLDEST; do
    fetch "$old"
    # The hook ends at once outside Corral.
    docker run --rm --pull=never --network none --platform "$PLATFORM" -v "$PWD/$SHIP":/ship:ro "$old" \
        sh -c '/ship/corral-server check && /ship/corral-hook' || { echo "Doesn't start on $old" >&2; exit 1; }
done
for p in corral-server corral-hook; do mv "$SHIP/$p" "$OUT/$p"; done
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
