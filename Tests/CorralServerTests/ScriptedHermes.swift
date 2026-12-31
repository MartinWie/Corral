/// An agent of its own that is a script: it speaks the Agent Client Protocol, in `sh` as Linux images have no more.
enum ScriptedHermes {
    /// What it gets is logged. "ASK" in a message: it wants a permission; "WAIT": it goes on until it is stopped.
    static let script = #"""
    #!/bin/sh
    log=$HOME/hermes.log
    echo "started $* $$" >> "$log"
    say() { printf '%s\n' "$1"; }
    text() { say "{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":\"$1\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"$2\"}}}}"; }
    over() { say "{\"jsonrpc\":\"2.0\",\"id\":$1,\"result\":{\"stopReason\":\"$2\"}}"; }
    while IFS= read -r line; do
        printf '%s\n' "$line" >> "$log"
        id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
        s=$(printf '%s' "$line" | sed -n 's/.*"sessionId":"\([^"]*\)".*/\1/p')
        case $line in
            *'"initialize"'*) say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true}}}" ;;
            *'session\/new'*) new=c$$; : > "$HOME/$new"; say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{\"sessionId\":\"$new\"}}" ;;
            *'session\/load'*) if [ -f "$HOME/$s" ]; then say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":{}}"; else say "{\"jsonrpc\":\"2.0\",\"id\":$id,\"result\":null}"; fi ;;
            *'session\/cancel'*) over "$turn" cancelled ;;
            *'session\/prompt'*)
                turn=$id at=$s
                case $line in
                    *ASK*) say "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"session/request_permission\",\"params\":{\"sessionId\":\"$s\",\"toolCall\":{\"toolCallId\":\"t\",\"title\":\"terminal\",\"rawInput\":{\"command\":\"ls\"}},\"options\":[{\"optionId\":\"y\",\"name\":\"Once\",\"kind\":\"allow_once\"},{\"optionId\":\"n\",\"name\":\"No\",\"kind\":\"reject_once\"}]}}" ;;
                    *WAIT*) ;;
                    *) text "$s" "done with it"; over "$id" end_turn ;;
                esac ;;
            *'"optionId":"y"'*) text "$at" "did it"; over "$turn" end_turn ;;
            *'"optionId":"n"'*) text "$at" "left it"; over "$turn" end_turn ;;
        esac
    done
    """#
}
