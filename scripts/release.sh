#!/usr/bin/env bash
# Publishes VERSION as a GitHub release: a notarized DMG for first installs, a zip that installed copies
# update to (Sparkle, after asking), and appcast.xml.
#   scripts/release.sh          notes from release-notes/<version>.md (Markdown: "- " lines, "## " headings and paragraphs)
#   CORRAL_SKIP_TESTS=1 ...     when the suite just ran on this commit
#   CORRAL_SKIP_PERF=1 ...      skips the performance gate (budgets + real-app bench vs the last release)
#   CORRAL_DIST=dir ...         build into dir instead of dist/ (e.g. while dist/Corral.app runs)
# Notarization: APPLE_ID + TEAM_ID + NOTARY_PASSWORD (app-specific password) in the environment, else the
# notarytool keychain profile CORRAL_NOTARY_PROFILE (default corral-notary).
# The feed is releases/latest/download/appcast.xml, so each release carries the appcast for itself.
set -euo pipefail
cd "$(dirname "$0")/.."

REPO=MartinWie/Corral
VERSION=$(cat VERSION)
TAG="v$VERSION"
NOTES="release-notes/$VERSION.md"

[[ -z "$(git status --porcelain)" ]] || { echo "Uncommitted changes: commit first, releases build committed source." >&2; exit 1; }
git fetch -q origin main --tags
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || { echo "HEAD isn't origin/main: push first." >&2; exit 1; }
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
    echo "$TAG exists: bump VERSION." >&2; exit 1
fi
[[ -f "$NOTES" ]] || { echo "$NOTES missing." >&2; exit 1; }

# Everything that can fail late is checked before the build.
SPARKLE_BIN=$(scripts/sparkle-tools.sh)
if [[ "$("$SPARKLE_BIN/generate_keys" --account corral -p 2>/dev/null)" != "$(cat Resources/app/sparkle-public-key)" ]]; then
    echo "The keychain's Sparkle key (account corral) doesn't match Resources/app/sparkle-public-key:" >&2
    echo "installed copies would reject this update. Import the right key: generate_keys --account corral -f <file>" >&2
    exit 1
fi
if [[ -n "${APPLE_ID:-}" && -n "${TEAM_ID:-}" && -n "${NOTARY_PASSWORD:-}" ]]; then
    NOTARY=(--apple-id "$APPLE_ID" --team-id "$TEAM_ID" --password "$NOTARY_PASSWORD")
else
    NOTARY=(--keychain-profile "${CORRAL_NOTARY_PROFILE:-corral-notary}")
fi
xcrun notarytool history "${NOTARY[@]}" >/dev/null 2>&1 \
    || { echo "Notarization credentials don't work (see the top of this script)." >&2; exit 1; }

notarize() {
    local result status id
    result=$(xcrun notarytool submit "$1" "${NOTARY[@]}" --wait --output-format json) || true
    status=$(/usr/bin/plutil -extract status raw - <<<"$result" 2>/dev/null || echo unknown)
    if [[ "$status" != Accepted ]]; then
        echo "Notarization of $1: $status" >&2
        echo "$result" >&2
        id=$(/usr/bin/plutil -extract id raw - <<<"$result" 2>/dev/null || true)
        if [[ -n "$id" ]]; then xcrun notarytool log "$id" "${NOTARY[@]}" >&2; fi
        exit 1
    fi
}

# Right after approval the ticket may not be fetchable yet: retry before failing (loudly).
staple() {
    local attempt
    for attempt in 1 2 3 4 5 6; do
        xcrun stapler staple -q "$1" && return 0
        sleep 10
    done
    xcrun stapler staple "$1"
}

DIST=${CORRAL_DIST:-dist}
export CORRAL_DIST=$DIST
mkdir -p "$DIST"
scripts/security-check.sh
python3 -I scripts/test-linux-assets.py
linux_tests=()
if [[ "${CORRAL_SKIP_TESTS:-}" != 1 ]]; then
    linux_tests=(--test)
    # Tests with the coverage gate (CorralCore + CorralKit >= 90%).
    scripts/coverage.sh >"$DIST/release-tests.log" 2>&1 || { tail -30 "$DIST/release-tests.log" >&2; echo "Tests failed: $DIST/release-tests.log" >&2; exit 1; }
fi
# Skip suites, not builds: never re-label unrelated prebuilt binaries as this release.
for arch in aarch64 x86_64; do
    env -u CORRAL_SWIFT_IMAGE ARCH=$arch scripts/build-linux.sh ${linux_tests[@]+"${linux_tests[@]}"} >"$DIST/release-linux-$arch.log" 2>&1 \
        || { tail -30 "$DIST/release-linux-$arch.log" >&2; echo "Linux $arch failed: $DIST/release-linux-$arch.log" >&2; exit 1; }
done
if [[ "${CORRAL_SKIP_TESTS:-}" != 1 ]]; then
    # A real host's use cases: install, start, type, reconnect. Opt-in (needs a host to install onto).
    if [[ -n "${CORRAL_LIVE_HOST:-}" ]]; then
        scripts/test.sh --filter LiveHostTests >"$DIST/release-live.log" 2>&1 \
            || { tail -30 "$DIST/release-live.log" >&2; echo "Live host tests failed: $DIST/release-live.log" >&2; exit 1; }
    else
        echo "warning: CORRAL_LIVE_HOST unset, live host tests skipped" >&2
    fi
fi
# Developer ID, hardened runtime, timestamp; leak-scanned before signing.
scripts/bundle.sh --release
APP=$DIST/Corral.app
IDENTITY=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p')
[[ -n "$IDENTITY" ]] || { echo "$APP isn't signed with a Developer ID." >&2; exit 1; }
# Entitlements, hardened runtime, update settings and the Linux builds of what ships.
scripts/security-check.sh "$APP"

# Performance gate before notarizing: budget tests, then the release build itself headless against
# scripts/perf-budgets.json and the last release's numbers (launch, memory, idle CPU, frames, loops).
rm -f "$DIST/perf-candidate.json"
if [[ "${CORRAL_SKIP_PERF:-}" != 1 ]]; then
    scripts/perf.sh --app --check >"$DIST/release-perf.log" 2>&1 \
        || { awk '/^metric/{t=""} {t=t $0 "\n"} END{printf "%s", t}' "$DIST/release-perf.log" >&2; echo "Performance check failed: $DIST/release-perf.log" >&2; exit 1; }
    sed -n '/^metric/,$p' "$DIST/release-perf.log"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# ditto keeps the bundle's signature intact (a plain zip can break it: "Corral is damaged").
ditto -c -k --keepParent "$APP" "$WORK/notarize.zip"
notarize "$WORK/notarize.zip"
staple "$APP"
spctl -a -t exec "$APP"

# Sparkle's archive. No extended attributes (provenance, quarantine); the signature uses none.
ZIP=$DIST/Corral-$VERSION.zip
rm -f "$ZIP"
ditto -c -k --norsrc --noextattr --keepParent "$APP" "$ZIP"
ditto -x -k "$ZIP" "$WORK/check"
codesign --verify --strict --deep "$WORK/check/Corral.app"

# First installs: drag Corral onto Applications.
DMG=$DIST/Corral-$VERSION.dmg
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/Corral.app"
ln -s /Applications "$WORK/dmg/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname Corral -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO -ov "$DMG"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
notarize "$DMG"
staple "$DMG"
spctl -a -t open --context context:primary-signature "$DMG"

SIGNATURE=$("$SPARKLE_BIN/sign_update" --account corral -p "$ZIP")
case "$SIGNATURE" in ''|*[[:space:]]*|*\"*) echo "Unexpected sign_update output: $SIGNATURE" >&2; exit 1 ;; esac

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
python3 -I - "$VERSION" "$(plist CFBundleVersion)" "$(plist LSMinimumSystemVersion)" "$(stat -f %z "$ZIP")" \
    "$SIGNATURE" "$REPO" "$NOTES" >"$DIST/appcast.xml" <<'PY'
import email.utils, glob, os, sys
version, build, minimum, length, signature, repo, notes = sys.argv[1:]
# Every release's notes, newest first, each under "Corral X.Y.Z": the app shows those newer than the
# installed copy (UpdateText.releaseNotes). Plain text, so Sparkle hands it to the app to filter.
def parts(v):
    return tuple(int(p) for p in v.split("."))
names = (os.path.basename(f)[:-3] for f in glob.glob(os.path.join(os.path.dirname(notes), "*.md")))
versions = sorted((v for v in names if all(p.isdigit() for p in v.split("."))), key=parts, reverse=True)
sections = []
for v in (v for v in versions if parts(v) <= parts(version)):
    lines = [f"Corral {v}"]
    for line in open(os.path.join(os.path.dirname(notes), f"{v}.md"), encoding="utf-8").read().splitlines():
        line = line.strip()
        # A heading is a line without a full stop (UpdateText.isHeading): older copies show it as it is.
        if line:
            lines.append("• " + line[2:] if line.startswith("- ") else line.lstrip("#").strip())
    sections.append("\n".join(lines))
body = "\n\n".join(sections).replace("]]>", "]] >")
url = f"https://github.com/{repo}/releases/download/v{version}/Corral-{version}.zip"
print(f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Corral</title>
    <item>
      <title>Corral {version}</title>
      <pubDate>{email.utils.formatdate(usegmt=True)}</pubDate>
      <sparkle:version>{build}</sparkle:version>
      <sparkle:shortVersionString>{version}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{minimum}</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <sparkle:fullReleaseNotesLink>https://github.com/{repo}/releases/tag/v{version}</sparkle:fullReleaseNotesLink>
      <description sparkle:format="plain-text"><![CDATA[{body}]]></description>
      <enclosure url="{url}" length="{length}" type="application/octet-stream" sparkle:edSignature="{signature}"/>
    </item>
  </channel>
</rss>""")
PY
scripts/leak-scan.py --skip-xattrs "$DIST/appcast.xml"
# Signed last (the signature is embedded and covers the whole feed): the app requires it (SURequireSignedFeed).
"$SPARKLE_BIN/sign_update" --account corral --disable-signing-warning "$DIST/appcast.xml"
"$SPARKLE_BIN/sign_update" --account corral --verify "$DIST/appcast.xml"

python3 -I scripts/linux-assets.py check "$APP"
gh release create "$TAG" "$DMG" "$ZIP" "$DIST/appcast.xml" "$DIST/Corral-linux-aarch64.tar.gz" "$DIST/Corral-linux-x86_64.tar.gz" -R "$REPO" --target "$(git rev-parse HEAD)" \
    --title "Corral $VERSION" --notes-file "$NOTES"
git fetch -q origin --tags
# This release's numbers are the next one's baseline.
if [[ -f "$DIST/perf-candidate.json" ]]; then mv "$DIST/perf-candidate.json" "$DIST/perf-baseline.json"; fi
echo "Released $TAG: https://github.com/$REPO/releases/tag/$TAG"
