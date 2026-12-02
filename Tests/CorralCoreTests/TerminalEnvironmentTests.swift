@testable import CorralCore
import Foundation
import Testing

/// Ghostty's spawn environment (Exec.zig, shell_integration.zig), as the server sets it up.
struct TerminalEnvironmentTests {
    let res = "/opt/corral/share/ghostty"
    let base = ["HOME": "/home/u", "PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "TERM": "dumb",
                "SSH_TTY": "/dev/pts/3", "SSH_CONNECTION": "a b c d", "SSH_AUTH_SOCK": "/tmp/ssh-x/agent.1",
                "GHOSTTY_RESOURCES_DIR": "/stale", "CORRAL_SOCKET": "/stale.sock", "ZDOTDIR": "/home/u/.zsh",
                "SHLVL": "2", "TMUX": "/tmp/tmux-1/default,1,0", "LC_TERMINAL": "iTerm2"]

    func launch(_ command: String? = nil, shell: String, darwin: Bool = false, resources: String?? = nil,
                base: [String: String]? = nil) -> TerminalEnvironment.Launch {
        TerminalEnvironment.launch(command: command, shell: shell, base: base ?? self.base,
                                   resources: resources ?? res, features: "cursor:blink,ssh-env,title,ssh-terminfo,path",
                                   version: "1.4.0", home: "/home/u", darwin: darwin, locale: "de_DE.UTF-8",
                                   exists: { _ in true })
    }

    @Test func terminalVariablesAndWhatMustNotLeak() {
        let l = launch(shell: "/bin/zsh")
        #expect(l.env["TERM"] == "xterm-ghostty" && l.env["COLORTERM"] == "truecolor")
        #expect(l.env["TERMINFO"] == "/opt/corral/share/terminfo")
        #expect(l.env["GHOSTTY_RESOURCES_DIR"] == res)
        #expect(l.env["TERM_PROGRAM"] == "ghostty" && l.env["TERM_PROGRAM_VERSION"] == "1.4.0")
        #expect(l.env["SSH_TTY"] == nil && l.env["SSH_CONNECTION"] == nil && l.env["CORRAL_SOCKET"] == nil)
        #expect(l.env["SHLVL"] == nil && l.env["TMUX"] == nil && l.env["LC_TERMINAL"] == nil)
        #expect(l.env["PATH"] == "/usr/bin:/bin" && l.env["LANG"] == "en_US.UTF-8")
    }

    /// The ssh wrapper and PATH entry call the ghostty binary, which a server doesn't have.
    @Test func featuresThatNeedGhosttyAreLeftOut() {
        #expect(launch(shell: "/bin/zsh").env["GHOSTTY_SHELL_FEATURES"] == "cursor:blink,title")
        let none = TerminalEnvironment.launch(command: nil, shell: "/bin/zsh", base: base, resources: res,
                                              features: "ssh-env", home: "/home/u", darwin: false, exists: { _ in true })
        #expect(none.env["GHOSTTY_SHELL_FEATURES"] == nil)
    }

    /// An agent forwarded by the SSH login that started the server dies with it; the system's own
    /// (no SSH login) stays.
    @Test func aForwardedAgentDoesntOutliveItsLogin() {
        #expect(launch(shell: "/bin/zsh").env["SSH_AUTH_SOCK"] == nil)
        var local = base
        local["SSH_CONNECTION"] = nil
        #expect(launch(shell: "/bin/zsh", base: local).env["SSH_AUTH_SOCK"] == "/tmp/ssh-x/agent.1")
    }

    @Test func langComesFromTheSystemWhenUnset() {
        var b = base
        b["LANG"] = nil
        #expect(launch(shell: "/bin/zsh", base: b).env["LANG"] == "de_DE.UTF-8")
        b["LANG"] = ""
        #expect(launch(shell: "/bin/zsh", base: b).env["LANG"] == "de_DE.UTF-8")
    }

    @Test func withoutResourcesTheTerminalIsXterm() {
        let l = launch(shell: "/bin/zsh", resources: .some(nil))
        #expect(l.env["TERM"] == "xterm-256color" && l.env["TERMINFO"] == nil && l.env["ZDOTDIR"] == "/home/u/.zsh")
        #expect(l.path == "/bin/zsh" && l.argv0 == "-zsh" && l.args.isEmpty)
    }

    @Test func zshKeepsTheUsersZdotdirForLater() {
        let l = launch(shell: "/usr/bin/zsh")
        #expect(l.path == "/usr/bin/zsh" && l.argv0 == "-zsh" && l.args.isEmpty)
        #expect(l.env["ZDOTDIR"] == res + "/shell-integration/zsh" && l.env["GHOSTTY_ZSH_ZDOTDIR"] == "/home/u/.zsh")
    }

    @Test func bashStartsInPosixModeWithTheScript() {
        var b = base
        b["ENV"] = "/home/u/.envrc"
        let l = launch(shell: "/usr/bin/bash", base: b)
        #expect(l.path == "/usr/bin/bash" && l.argv0 == "-bash" && l.args == ["--posix"])
        #expect(l.env["ENV"] == res + "/shell-integration/bash/ghostty.bash" && l.env["GHOSTTY_BASH_ENV"] == "/home/u/.envrc")
        #expect(l.env["GHOSTTY_BASH_INJECT"] == "1")
        #expect(l.env["HISTFILE"] == "/home/u/.bash_history" && l.env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] == "1")
        b["HISTFILE"] = "/home/u/.hist"
        let own = launch(shell: "/usr/bin/bash", base: b)
        #expect(own.env["HISTFILE"] == "/home/u/.hist" && own.env["GHOSTTY_BASH_UNEXPORT_HISTFILE"] == nil)
    }

    /// Apple's bash 3.2 ignores ENV in POSIX mode (Ghostty skips it too); Homebrew's bash is fine.
    @Test func applesBashGetsNoIntegration() {
        let apple = launch(shell: "/bin/bash", darwin: true)
        #expect(apple.args.isEmpty && apple.env["ENV"] == nil && apple.env["GHOSTTY_BASH_INJECT"] == nil)
        #expect(launch(shell: "/opt/homebrew/bin/bash", darwin: true).args == ["--posix"])
        #expect(launch(shell: "/bin/bash", darwin: false).args == ["--posix"])
    }

    @Test func fishFindsItThroughXdgDataDirs() {
        let l = launch(shell: "/usr/bin/fish")
        #expect(l.argv0 == "-fish")
        #expect(l.env["GHOSTTY_SHELL_INTEGRATION_XDG_DIR"] == res + "/shell-integration")
        #expect(l.env["XDG_DATA_DIRS"] == res + "/shell-integration:/usr/local/share:/usr/share")
        var b = base
        b["XDG_DATA_DIRS"] = "/opt/share"
        #expect(launch(shell: "/usr/bin/fish", base: b).env["XDG_DATA_DIRS"] == res + "/shell-integration:/opt/share")
    }

    @Test func otherShellsStartPlain() {
        let l = launch(shell: "/bin/sh")
        #expect(l.argv0 == "-sh" && l.args.isEmpty && l.env["ZDOTDIR"] == "/home/u/.zsh" && l.env["ENV"] == nil)
    }

    /// A command runs through sh as given (assignments, lists); the login shell's integration waits in
    /// the environment for the shell the command ends in (bash's needs its arguments, so it has none).
    @Test func aCommandRunsThroughSh() {
        let zsh = launch("FOO=1 claude --resume x", shell: "/bin/zsh")
        #expect(zsh.path == "/bin/sh" && zsh.argv0 == nil && zsh.args == ["-c", "FOO=1 claude --resume x"])
        #expect(zsh.env["ZDOTDIR"] == res + "/shell-integration/zsh")
        let bash = launch("cd x && claude", shell: "/usr/bin/bash")
        #expect(bash.args == ["-c", "cd x && claude"] && bash.env["ENV"] == nil)
    }

    @Test func integrationNeedsItsFiles() {
        for shell in ["/bin/zsh", "/usr/bin/bash", "/usr/bin/fish"] {
            let l = TerminalEnvironment.launch(command: nil, shell: shell, base: base, resources: res, home: "/home/u",
                                               darwin: false, exists: { _ in false })
            #expect(l.env["ZDOTDIR"] == "/home/u/.zsh" && l.env["TERM"] == "xterm-ghostty", "\(shell)")
            #expect(l.args.isEmpty && l.env["ENV"] == nil && l.env["XDG_DATA_DIRS"] == nil, "\(shell)")
        }
    }

    @Test func pathsStartAtHome() {
        #expect(TerminalEnvironment.resolve("~", home: "/home/u") == "/home/u")
        #expect(TerminalEnvironment.resolve("~/src/", home: "/home/u") == "/home/u/src")
        #expect(TerminalEnvironment.resolve("src/app", home: "/home/u") == "/home/u/src/app")
        #expect(TerminalEnvironment.resolve("/srv/~x/../y", home: "/home/u") == "/srv/y")
    }
}
