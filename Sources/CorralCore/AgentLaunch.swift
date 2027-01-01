import Foundation

/// How a new terminal starts its agent.
///
/// With zsh as login shell the terminal's command runs the agent directly: nothing is typed or
/// echoed and the terminal opens straight into the agent. The user's rc files still load (aliases,
/// PATH), and the terminal hands over to a normal login shell with Ghostty shell integration when
/// the agent exits. Other shells keep the typed fallback (the command is typed into the shell's
/// first prompt).
public enum AgentLaunch {
    /// Hook event the launch script sends through corral-hook when the agent exits.
    public static let exitEvent = "CorralAgentExit"

    /// What the agent launch is doing, for the launch cover and the sidebar subtitle.
    public enum Kind: Equatable, Sendable {
        case starting, resuming, attaching

        public func title(agent: AgentKind) -> String {
            switch self {
            case .starting: return "Starting \(agent.displayName)"
            case .resuming: return "Resuming \(agent.displayName)"
            case .attaching: return "Attaching to background agent"
            }
        }

        public var rowSubtitle: String {
            switch self {
            case .starting: return "Starting…"
            case .resuming: return "Resuming…"
            case .attaching: return "Attaching…"
            }
        }

        /// The row's state for VoiceOver ("Starting", without the ellipsis).
        public var accessibilityState: String {
            switch self {
            case .starting: return "Starting"
            case .resuming: return "Resuming"
            case .attaching: return "Attaching"
            }
        }
    }

    /// Direct launch needs zsh (the scripts below are zsh; Ghostty's zsh integration reaches the
    /// follow-up shell through the untouched environment).
    public static func supportsDirect(shell: String) -> Bool {
        let leaf = shell.pathLeaf
        return leaf == "zsh"
    }

    /// The terminal command for a direct launch, or nil when `shell` needs the typed fallback.
    ///
    /// Ghostty runs it as `bash --noprofile --norc -c "exec -l <command>"`, so the outer script is
    /// passed as one POSIX single-quoted word. Ghostty detects zsh from arg0 and injects its
    /// integration through ZDOTDIR; `-f` keeps the outer zsh from consuming it.
    public static func command(input: String, shell: String, agent: AgentKind) -> String? {
        guard supportsDirect(shell: shell) else { return nil }
        return "\(shellQuote(shell)) -fc \(shellQuote(outerScript(input: input, shell: shell, agent: agent)))"
    }

    /// Holds the command a typed launch runs: the text typed at the prompt is fixed and only names it,
    /// so the command is never parsed with another shell's quoting, nor typed (control characters act
    /// as keys there).
    public static let inputVariable = "CORRAL_INPUT"
    /// Claude's fullscreen renderer, even after Claude turned it off on its own: two starts that never
    /// finished (a session closed or restarted while starting) switch every later one to the classic renderer.
    public static let claudeFullscreen = "CLAUDE_CODE_NO_FLICKER"
    /// Set by a host's server: Claude's theme there follows the terminal (`followingTerminal`).
    public static let claudeFollows = "CORRAL_CLAUDE_FOLLOWS"
    /// A full-access bot's: skips Claude's one-time warning about that mode, which would wait unseen.
    static let botSettings = #"{"skipDangerousModePermissionPrompt":true}"#

    /// A Claude command with its theme set to match the terminal's background, for this start only; `/theme` still changes
    /// and saves it. `onHost`: only where the server there says so (`claudeFollows`).
    /// Claude takes only the last `--settings`: a bot's gets the theme too, and the user's own stays, in `extra` (the
    /// agent's arguments) or in their `claude` alias or function.
    public static func followingTerminal(_ input: String, extra: [String], onHost: Bool = false) -> String {
        guard input.hasPrefix("claude --") else { return input }
        let rest = input.dropFirst("claude ".count), follows = "${\(claudeFollows)-}"
        if extra.contains(botSettings), let at = rest.range(of: shellQuote(botSettings)) {
            let both = shellQuote(#"{"skipDangerousModePermissionPrompt":true,"theme":"auto"}"#)
            guard onHost else { return "claude " + rest.replacingCharacters(in: at, with: both) }
            return "__corral_s=\(shellQuote(botSettings)); case \(follows) in 1) __corral_s=\(both) ;; esac; claude "
                + rest.replacingCharacters(in: at, with: "\"$__corral_s\"")
        }
        guard !extra.contains(where: { $0.hasPrefix("--settings") }) else { return input }
        return "__corral_s=; case \(onHost ? follows : "1")$(alias claude 2>/dev/null; typeset -f claude 2>/dev/null) in *--settings*) ;; "
            + "1*) __corral_s=\(shellQuote(#"{"theme":"auto"}"#)) ;; esac; "
            + "claude ${__corral_s:+--settings} ${__corral_s:+\"$__corral_s\"} \(rest)"
    }

    /// Claude takes `CLAUDE_CODE_SESSION_NAME` as a name the user gave; a background job passes its own on.
    public static let inheritedClaudeVariables = ["CLAUDE_CODE_SESSION_NAME", "CLAUDE_JOB_DIR"]

    /// Shells that parse `shellQuote`'s quoting (an allowlist: pwsh, xonsh or elvish would run part of a
    /// prompt typed as is).
    public static let posixShells: Set<String> = ["sh", "bash", "dash", "ksh", "mksh", "yash", "zsh"]
    /// Shells `typedLine` knows how to hand `$CORRAL_INPUT` to sh in. Others get no typed line at all.
    public static func typable(shell: String) -> Bool {
        posixShells.contains(shell.pathLeaf) || ["fish", "csh", "tcsh", "nu"].contains(shell.pathLeaf)
    }

    /// What to type at a non-zsh login shell's first prompt for `input` (POSIX-quoted), and the variables
    /// that go with it. POSIX shells get the command itself (it shows, and lands in history) when it is
    /// printable ASCII (control characters act as keys, high bytes as Meta keys in some readlines).
    public static func typed(input: String, shell: String) -> (line: String, env: [String: String]) {
        if posixShells.contains(shell.pathLeaf), input.unicodeScalars.allSatisfy({ (0x20..<0x7F).contains($0.value) }) {
            return (input, [:])
        }
        return (typedLine(shell: shell), [inputVariable: input])
    }

    /// What gets typed at a login shell's first prompt to run `$CORRAL_INPUT` (POSIX-quoted), then forget
    /// it: POSIX shells eval it (aliases and functions still apply), fish, csh and nu hand it to sh.
    public static func typedLine(shell: String) -> String {
        let v = inputVariable
        switch shell.pathLeaf {
        case "fish": return "sh -c \"$\(v)\"; set -e \(v)"
        case "csh", "tcsh": return "sh -c $\(v):q; unsetenv \(v)"
        case "nu": return "sh -c $env.\(v); hide-env \(v)"
        default: return "eval \"$\(v)\"; unset \(v)"
        }
    }

    /// A shell session that starts with `input` (an application) in a server, where nothing can be typed
    /// at its first prompt: the user's login shell runs it interactively (rc files, aliases), then stays.
    /// `$SHELL`: on a host it's that machine's.
    public static func shellCommand(input: String) -> String {
        let sh = "\"${SHELL:-/bin/sh}\""
        return "/bin/sh -c " + shellQuote("trap : INT QUIT TSTP; \(sh) -lic \(shellQuote(input)); trap - INT QUIT TSTP; exec \(sh) -l")
    }

    /// For a login shell `typable` refuses: the terminal runs this instead, `input` in sh, then the shell.
    public static func viaSh(input: String, shell: String) -> String {
        "/bin/sh -c \(shellQuote("\(input); exec \(shellQuote(shell)) -l"))"
    }

    /// On a host, run by sh there: the agent in its login shell (interactive; csh takes `-l` only alone,
    /// so no login there), then that shell. Shells with other quoting rules (csh, fish, nu) get the
    /// command through a variable and hand it to sh, never parsing it themselves.
    public static func remoteCommand(input: String) -> String {
        let q = shellQuote(input), v = inputVariable
        return "\(v)=\(q); export \(v); s=${SHELL:-/bin/sh}; case ${s##*/} in "
            + "csh|tcsh) \"$s\" -i -c 'sh -c $\(v):q' ;; "
            + "fish) \"$s\" -lic 'sh -c \"$\(v)\"' ;; "
            + "nu) \"$s\" -l -i -c 'sh -c $env.\(v)' ;; "
            + "sh|bash|dash|ksh|mksh|yash|zsh) \"$s\" -lic \"$\(v)\" ;; "
            + "*) sh -c \"$\(v)\" ;; esac; unset \(v); exec \"$s\" -l"
    }

    /// The outer, non-interactive zsh (no rc files, Ghostty's environment untouched): runs the agent in
    /// an interactive login zsh, reports how that ended, then `exec`s the follow-up login shell.
    ///
    /// - Being outside the interactive shell, the handover survives whatever kills or aborts it:
    ///   Ctrl-C while the rc files load, Ctrl-C killing the agent (an interactive `zsh -c` drops the
    ///   rest of its command list then), a crash.
    /// - INT/QUIT/TSTP are caught (not ignored, so the inner shell and the agent get the defaults
    ///   back on exec): a key landing in the few milliseconds the outer shell owns the terminal
    ///   must not kill or stop it.
    /// - The follow-up shell inherits the terminal's original environment, so Ghostty's ZDOTDIR
    ///   injection (or the user's choice to disable it) reaches it as for any new terminal.
    /// - corral-hook is a no-op outside Corral; `CORRAL_HOOK` is only set inside it.
    public static func outerScript(input: String, shell: String, agent: AgentKind) -> String {
        let sh = shellQuote(shell)
        // An agent and what it runs don't get to register resume commands (OSC 7577), nor take a Claude
        // background job's name or job from wherever Corral was started.
        return """
        unset \(ProgramResume.tokenVariable) \(inheritedClaudeVariables.joined(separator: " "))
        trap : INT QUIT TSTP
        \(sh) -lic \(shellQuote(innerScript(input: input)))
        __corral_rc=$?
        [[ -n $CORRAL_HOOK ]] && printf '{"exit":%d}' $__corral_rc | "$CORRAL_HOOK" \(shellQuote(agent.rawValue)) \(exitEvent) 2>/dev/null
        exec \(sh) -l
        """
    }

    /// The interactive login zsh that runs the agent (rc files loaded, job control on, so the agent
    /// owns the terminal's foreground process group).
    ///
    /// - The agent input sits on its own lines at top level, so a trailing comment or `&&`/`||`
    ///   chain stays intact. It must not be wrapped in `{ }`/a function: a job suspended there is
    ///   forked off out of reach of `jobs`/`fg`.
    /// - Ctrl-Z suspends the agent like at a prompt; with no prompt to `fg` from, stopped jobs are
    ///   resumed right away, and the exit status is the resumed job's. Inputs must stay brace-free
    ///   (see `SessionRecord.attachOrResume`); an agent wrapped in a shell function by the user's rc
    ///   files can't be resumed (zsh drops it from the job table), an alias can.
    /// - gitstatus (powerlevel10k) starts its daemon while the rc files load and only finishes the
    ///   handshake, and registers its own cleanup, at the first prompt. This shell never prompts, so
    ///   without the exit hook every launch would leave a zsh blocked forever on gitstatus' FIFO.
    ///   The hook stops each started instance through gitstatus' own `gitstatus_stop*` (it kills
    ///   the daemon's process group and removes its files). It runs on every exit of this shell
    ///   except a Ctrl-C while the rc files are still loading (the hook isn't registered yet).
    public static func innerScript(input: String) -> String {
        """
        \(reapGitstatus)
        zshexit_functions+=(__corral_reap)
        \(input)
        __corral_rc=$?
        while (( ${#${(M)jobstates:#suspended:*}} )); do fg %${${(k)jobstates[(R)suspended:*]}[1]}; __corral_rc=$?; done
        exit $__corral_rc
        """
    }

    /// Exit hook of the inner shell (see `innerScript`). p10k loads gitstatus with a function suffix
    /// (`gitstatus_stop_p9k_`), so the stop function is looked up by prefix. Subshells run zshexit
    /// hooks too (`(exit 3)` in the agent input) and must leave the daemon alone.
    static let reapGitstatus = #"__corral_reap() { (( ZSH_SUBSHELL )) && return 0; local stop=${${(k)functions[(I)gitstatus_stop*]}[1]} v; [[ -n $stop ]] || return 0; for v in ${(k)parameters[(I)GITSTATUS_DAEMON_PID_*]}; do $stop ${v#GITSTATUS_DAEMON_PID_} 2>/dev/null; done; return 0 }"#

    /// Launch kind for a session that starts `input`.
    public static func kind(resuming: Bool, backgroundJob: Bool) -> Kind {
        backgroundJob ? .attaching : (resuming ? .resuming : .starting)
    }
}
