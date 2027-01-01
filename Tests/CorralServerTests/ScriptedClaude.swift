/// A `claude` that is a script: it reports its turns through the real hook. CorralKitTests links to this file.
enum ScriptedClaude {
    /// Each prompt is logged; "WAIT" in it: not answered before `go` is there; "QUIET": nothing to tell.
    static let script = #"""
    #!/bin/sh
    hook() { printf '%s' "$2" | "$CORRAL_HOOK" claude "$1"; }
    id=none; prev=
    for a in "$@"; do
        case $prev in --session-id|--resume) id=$a ;; esac
        [ "$prev" = --resume ] && echo "resumed $a" >> "$HOME/log"
        prev=$a; last=$a
    done
    if [ -f "$HOME/ask-trust" ]; then
        printf 'Do you trust this folder?\n  1. No, exit\n\342\235\257 2. Yes, I trust this folder\nEnter to confirm\n'
        read -r _ && echo trusted >> "$HOME/log"
    fi
    hook SessionStart "{\"session_id\":\"$id\"}"
    # What a conversation leaves, or it can't be resumed.
    mkdir -p "$HOME/.claude/projects/p"; echo '{}' > "$HOME/.claude/projects/p/$id.jsonl"
    turn() {
        printf '%s\n<end>\n' "$1" >> "$HOME/log"
        hook UserPromptSubmit "{\"session_id\":\"$id\"}"
        case $1 in *WAIT*) while [ ! -f "$HOME/go" ]; do sleep 0.05; done ;; esac
        sleep 0.2
        say="done with it"; case $1 in *QUIET*) say=NO_REPLY ;; esac
        hook Stop "{\"session_id\":\"$id\",\"last_assistant_message\":\"$say\"}"
    }
    turn "$last"
    all=
    while IFS= read -r line; do
        all="$all$line
    "
        case $line in *'[201~'*) turn "typed $all"; all= ;; esac
    done
    """#
}
