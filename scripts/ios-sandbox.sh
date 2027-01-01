# Sourced by ios-e2e.sh and ios-demo.sh: throwaway "machines" for the iPhone app, each an sshd run as this
# user on 127.0.0.1:<port> with its own host key and authorized_keys, forcing a sandboxed corral-server
# stdio (temp HOME, support folder and socket under $T). Nothing in ~/.ssh or the real server is touched.
# Needs T (a mktemp -d folder, removed by sandbox_cleanup), SERVER (a corral-server binary) and SIM (the simulator,
# shut down by sandbox_cleanup unless it was running before).
SIMS_BEFORE=$(xcrun simctl list devices booted)

# sandbox_start DIR PORT PUBKEY[:ARGS]...: ARGS are added to `stdio` for that key (e.g. " --approve-only"), or, as
# "chats --phone ID", stand in its place.
sandbox_start() {
    local d=$1 port=$2 spec pub extra
    shift 2
    mkdir -p "$d/home" "$d/support"
    ssh-keygen -q -t ed25519 -N '' -f "$d/host" -C sandbox-host
    for spec in "$@"; do
        pub=${spec%%:*}
        extra=""
        [[ $spec == *:* ]] && extra=${spec#*:}
        # A --phone line carries Corral's comment, as paired ones do (the server checks it).
        local comment="" run=stdio
        [[ $extra == chats* ]] && run=chats && extra=${extra#chats}
        [[ $extra =~ --phone\ ([0-9a-f-]+) ]] && comment=" corral-iphone-${BASH_REMATCH[1]}"
        printf 'restrict,command="env -i HOME=%s CORRAL_SUPPORT_DIR=%s %s %s --socket %s%s" %s%s\n' \
            "$d/home" "$d/support" "$SERVER" "$run" "$d/s.sock" "$extra" "$(cut -d' ' -f1-2 "$pub")" "$comment"
    done > "$d/authorized_keys"
    # The sandbox server's own view of its phones (its HOME).
    mkdir -p "$d/home/.ssh"
    cp "$d/authorized_keys" "$d/home/.ssh/authorized_keys"
    cat > "$d/sshd_config" <<CONF
Port $port
ListenAddress 127.0.0.1
HostKey $d/host
AuthorizedKeysFile $d/authorized_keys
PidFile $d/sshd.pid
UsePAM no
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
AllowUsers $(id -un)
CONF
    /usr/sbin/sshd -f "$d/sshd_config" -E "$d/sshd.log"
    for _ in $(seq 50); do [[ -f $d/sshd.pid ]] && return 0; sleep 0.1; done
    cat "$d/sshd.log" >&2
    return 1
}

# The server of DIR, started now (stdio would start it on the first connection).
sandbox_server() {
    env -i HOME="$1/home" CORRAL_SUPPORT_DIR="$1/support" PATH=/usr/bin:/bin "$SERVER" --socket "$1/s.sock" \
        > "$1/server.log" 2>&1 &
    for _ in $(seq 50); do [[ -S $1/s.sock ]] && return 0; sleep 0.1; done
    return 1
}

sandbox_fingerprint() { ssh-keygen -l -E sha256 -f "$1/host.pub" | awk '{print $2}'; }

# Only what was started under $T: its sshds, servers and their sessions.
sandbox_cleanup() {
    : "${T:?}"
    grep -qF "    $SIM (" <<< "$SIMS_BEFORE" || xcrun simctl shutdown "$SIM" 2>/dev/null || true
    local pid
    for pid in "$T"/*/sshd.pid; do [[ -f $pid ]] && kill "$(cat "$pid")" 2>/dev/null; done
    pkill -f "$T/" 2>/dev/null || true
    rm -rf "$T"
}
