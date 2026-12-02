import Foundation

/// What Ghostty gives a shell it starts (termio/Exec.zig, termio/shell_integration.zig), built by the
/// session server for sessions it starts itself: a remote pane's own environment is another machine's.
public enum TerminalEnvironment {
    public struct Launch: Equatable, Sendable {
        public var path: String
        /// argv[0]: `-zsh` makes a login shell, as login(1) and sshd do; nil is `path`.
        public var argv0: String?
        public var args: [String]
        public var env: [String: String]

        public init(path: String, argv0: String? = nil, args: [String], env: [String: String]) {
            self.path = path
            self.argv0 = argv0
            self.args = args
            self.env = env
        }
    }

    /// Inherited from the server's own environment but not true for a session: other terminals'
    /// variables, and the SSH login that happened to start the server (sessions outlive it).
    static let stale: Set<String> = [
        "TERM", "COLORTERM", "TERMINFO", "TERM_PROGRAM", "TERM_PROGRAM_VERSION", "VTE_VERSION", "SHLVL", "OLDPWD", "_",
        "SSH_TTY", "SSH_CONNECTION", "SSH_CLIENT", "SSH_ORIGINAL_COMMAND", "LC_TERMINAL", "LC_TERMINAL_VERSION",
        "TMUX", "TMUX_PANE", "TERM_SESSION_ID", "ITERM_SESSION_ID", "ITERM_PROFILE", "WINDOWID", "KITTY_WINDOW_ID",
        "KITTY_PID", "WEZTERM_PANE", "WEZTERM_EXECUTABLE", "ALACRITTY_WINDOW_ID", "ALACRITTY_SOCKET",
    ]
    /// Shell features that call the ghostty binary (`ssh` wrapper) or add it to PATH: none on a server.
    static let unusableFeatures: Set<String> = ["ssh-env", "ssh-terminfo", "path"]

    /// `command` nil: the login shell, interactive, with Ghostty's shell integration. Otherwise
    /// `/bin/sh -c command` with the server's PATH (wrap it in a login shell to get the user's, as
    /// `AgentLaunch` does), and the login shell's integration in the environment for a shell the command
    /// ends in (the direct agent launch's `exec zsh -l`).
    /// `resources`: Ghostty's resources folder (shell-integration/); its terminfo sits next to it.
    /// `darwin`: Apple's /bin/bash (3.2) ignores ENV in POSIX mode, so it gets no integration there.
    /// `locale`: LANG when none is set (Ghostty sets one from the system's on macOS).
    public static func launch(command: String?, shell: String, base: [String: String], resources: String?,
                              features: String? = nil, version: String? = nil, home: String, darwin: Bool,
                              locale: String? = nil,
                              exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Launch {
        var env = base.filter { !stale.contains($0.key) && !$0.key.hasPrefix("GHOSTTY_") && !$0.key.hasPrefix("CORRAL_") }
        // A forwarded agent dies with the login that started the server.
        if base["SSH_CONNECTION"] != nil { env["SSH_AUTH_SOCK"] = nil }
        if (env["LANG"] ?? "").isEmpty, let locale { env["LANG"] = locale }
        if let resources {
            env["GHOSTTY_RESOURCES_DIR"] = resources
            env["TERM"] = "xterm-ghostty"
            env["TERMINFO"] = (resources as NSString).deletingLastPathComponent + "/terminfo"
        } else {
            env["TERM"] = "xterm-256color"
        }
        env["COLORTERM"] = "truecolor"
        env["TERM_PROGRAM"] = "ghostty"
        if let version { env["TERM_PROGRAM_VERSION"] = version }
        let usable = (features ?? "").split(separator: ",").filter {
            !unusableFeatures.contains(String($0.split(separator: ":").first ?? $0))
        }
        if !usable.isEmpty { env["GHOSTTY_SHELL_FEATURES"] = usable.joined(separator: ",") }

        let name = (shell as NSString).lastPathComponent
        var launch = command.map { Launch(path: "/bin/sh", args: ["-c", $0], env: env) }
            ?? Launch(path: shell, argv0: "-" + name, args: [], env: env)
        guard let resources else { return launch }
        let integration = resources + "/shell-integration"
        switch name {
        case "zsh":
            guard exists(integration + "/zsh") else { break }
            if let old = launch.env["ZDOTDIR"] { launch.env["GHOSTTY_ZSH_ZDOTDIR"] = old }
            launch.env["ZDOTDIR"] = integration + "/zsh"
        case "bash":
            // Needs the shell's own arguments (POSIX mode reads ENV), so only when starting the shell.
            let script = integration + "/bash/ghostty.bash"
            guard command == nil, !(darwin && shell == "/bin/bash"), exists(script) else { break }
            launch.args = ["--posix"]
            if let old = launch.env["ENV"] { launch.env["GHOSTTY_BASH_ENV"] = old }
            launch.env["ENV"] = script
            launch.env["GHOSTTY_BASH_INJECT"] = "1"
            // POSIX mode's history file is ~/.sh_history.
            if launch.env["HISTFILE"] == nil {
                launch.env["HISTFILE"] = home + "/.bash_history"
                launch.env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] = "1"
            }
        case "fish", "elvish":
            guard exists(integration) else { break }
            launch.env["GHOSTTY_SHELL_INTEGRATION_XDG_DIR"] = integration
            let dirs = launch.env["XDG_DATA_DIRS"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/local/share:/usr/share"
            launch.env["XDG_DATA_DIRS"] = integration + ":" + dirs
        default:
            break
        }
        return launch
    }

    /// A path a client sent, on this machine: `~` and `~/…` are home, relative paths start there too
    /// (the server's own directory is `/` or wherever SSH left it).
    public static func resolve(_ path: String, home: String) -> String {
        var p = path
        if p == "~" { p = home } else if p.hasPrefix("~/") { p = home + p.dropFirst() }
        if !p.hasPrefix("/") { p = home + "/" + p }
        return (p as NSString).standardizingPath
    }
}
