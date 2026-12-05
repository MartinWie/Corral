#!/usr/bin/env bash
# Security checks release.sh runs; any failure stops the release.
#   scripts/security-check.sh               source checks only
#   scripts/security-check.sh <Corral.app>  also the built bundle (entitlements, hardened runtime, updates,
#                                           the Linux servers it ships)
set -euo pipefail
cd "$(dirname "$0")/.."
fail=0
problem() { echo "security: $*" >&2; fail=1; }
# rg that prints its hits (also left in HITS) and says whether there were any; an rg error (exit 2) fails the check
# instead of reading as "no match".
hits() {
    local rc=0
    HITS=$(rg "$@") || rc=$?
    (( rc < 2 )) || { problem "rg $* failed"; return 1; }
    [[ -n "$HITS" ]] && echo "$HITS"
}

# Every socket Corral listens on takes only this user's processes: connections are accepted in
# UnixListener alone, which checks the peer's uid.
hits -l '\baccept\(' Sources >/dev/null || true
for f in $HITS; do
    [[ "$f" == Sources/CorralCore/UnixListener.swift ]] || problem "$f accepts connections itself (use UnixListener)"
done
hits 'peerUID\(client\) == getuid\(\)' Sources/CorralCore/UnixListener.swift >/dev/null || problem "UnixListener doesn't check the peer's uid"
# SessionManager's state is internal for its extension files only.
if hits -n '\b(manager|m)\.(workspace|live|panes|paneLayouts)\s*(\[[^]]*\])?\s*=[^=]' Sources --glob '!SessionManager*.swift'; then
    problem "SessionManager state assigned outside its files"
fi
# Typed launches go through AgentLaunch.typed (fish, csh and control characters can't be typed as-is).
if hits -n 'initialInput = (input|text|command)\b' Sources/CorralKit; then
    problem "text typed into a shell without AgentLaunch.typed"
fi
# Diagnostics never carry secrets or what was typed.
if hits -n 'Diag\.log\(.*\\\([^)]*(password|secret|token|prompt|toolInput|bytes|text)' Sources; then
    problem "Diag.log with a password, prompt or typed text"
fi
# No credentials in tracked or new files (deleted ones skipped: rg would fail on them).
files=()
while IFS= read -r -d '' f; do [[ -f "$f" ]] && files+=("$f"); done < <(git ls-files -z --cached --others --exclude-standard)
if hits -n -e '-----BEGIN [A-Z ]*PRIVATE KEY-----\s*$' -e 'ghp_[A-Za-z0-9]{30}' -e 'sk-[A-Za-z0-9_-]{30}' \
        -e 'AKIA[0-9A-Z]{16}' -e 'xox[bp]-[A-Za-z0-9-]{20}' -- "${files[@]}"; then
    problem "something that looks like a credential is in the repository"
fi

APP=${1:-}
if [[ -n "$APP" ]]; then
    PLIST="$APP/Contents/Info.plist"
    get() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true; }
    [[ "$(get SUAllowsAutomaticUpdates)" == false ]] || problem "updates may install without asking"
    [[ "$(get SUFeedURL)" == https://* ]] || problem "update feed isn't https"
    [[ "$(get SURequireSignedFeed)" == true ]] || problem "unsigned update feeds accepted"
    [[ "$(get SUVerifyUpdateBeforeExtraction)" == true ]] || problem "updates unpacked before their signature is checked"
    [[ "$(get SUPublicEDKey)" == "$(cat Resources/app/sparkle-public-key)" ]] || problem "update key differs from Resources/app/sparkle-public-key"
    [[ -z "$(get NSAppTransportSecurity:NSAllowsArbitraryLoads)" ]] || problem "arbitrary loads allowed"

    # Captured, not piped into grep -q: with pipefail an early grep exit fails the pipe (SIGPIPE).
    sig=$(codesign -dvv "$APP" 2>&1 || true)
    allowed=$(/usr/libexec/PlistBuddy -c Print Resources/app/Corral.entitlements | sed -n 's/^ *\([a-z][a-z.-]*\) = .*/\1/p' | sort)
    while IFS= read -r bin; do
        [[ "$(file -b "$bin")" == *Mach-O* ]] || continue
        ents=$(codesign -d --entitlements - --xml "$bin" 2>/dev/null | plutil -convert xml1 -o - - 2>/dev/null \
            | sed -n 's/.*<key>\(.*\)<\/key>.*/\1/p' | sort || true)
        for e in $ents; do
            [[ $'\n'"$allowed"$'\n' == *$'\n'"$e"$'\n'* ]] || problem "$bin has entitlement $e"
        done
        # Signed with a Developer ID: every binary runs hardened.
        if [[ "$sig" == *"Authority=Developer ID"* ]]; then
            [[ "$(codesign -dvv "$bin" 2>&1 || true)" =~ flags=[^[:space:]]*runtime ]] || problem "$bin isn't hardened"
        fi
    done < <(find "$APP/Contents" -type f -perm -u+x)

    # The Linux servers hosts get, one per architecture, built for it.
    for arch in aarch64 x86_64; do
        dir="$APP/Contents/Resources/linux-$arch"
        [[ -x "$dir/corral-server" && -x "$dir/corral-hook" ]] || { problem "no Linux $arch server in the app"; continue; }
        want=$([[ $arch == aarch64 ]] && echo 'ARM aarch64' || echo 'x86-64')
        for b in corral-server corral-hook; do
            [[ "$(file -b "$dir/$b")" == "ELF 64-bit"*"$want"* ]] || problem "$dir/$b isn't a Linux $arch binary"
        done
    done
fi

[[ $fail == 0 ]] && echo "security checks passed${APP:+ ($APP)}"
exit $fail
