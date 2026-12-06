status is-interactive; or return

# Corral: macOS top is setuid, so it ignores TERMINFO and knows only the system's terminals.
if test (uname) = Darwin
    function top
        if test "$TERM" = xterm-ghostty
            env TERM=xterm-256color top $argv
        else
            command top $argv
        end
    end
end
