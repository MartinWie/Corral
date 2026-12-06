
# Corral: macOS top is setuid, so it ignores TERMINFO and knows only the system's terminals.
if [[ $OSTYPE == darwin* ]]; then
    function top {
        if [[ ${TERM-} == xterm-ghostty ]]; then TERM=xterm-256color command top "$@"; else command top "$@"; fi
    }
fi
