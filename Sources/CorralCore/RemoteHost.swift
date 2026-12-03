import Foundation

/// Another machine whose session server Corral uses, reached over SSH.
public struct RemoteHost: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// What the sidebar and Settings call it.
    public var name: String
    /// As given to ssh: a Host from ~/.ssh/config, user@host, or ssh://user@host:port.
    public var target: String
    /// Instead of ssh: a shell command whose stdin and stdout reach `corral-server stdio` on the host.
    public var via: String?
    /// Private key to log in with (only that one); nil leaves it to the ssh config and agent.
    public var identityFile: String?
    public var port: Int?

    public init(id: UUID = UUID(), name: String, target: String, via: String? = nil, identityFile: String? = nil, port: Int? = nil) {
        self.id = id
        self.name = name
        self.target = target
        self.via = via
        self.identityFile = identityFile
        self.port = port
    }

    /// Same connection, whatever the name.
    public func reaches(like other: RemoteHost) -> Bool {
        var me = self
        me.name = other.name
        return me == other
    }

    /// What this host adds to an ssh command line before `--`.
    public var sshOptions: [String] {
        var o: [String] = []
        if let identityFile, !identityFile.isEmpty { o += ["-i", identityFile, "-o", "IdentitiesOnly=yes"] }
        if let port { o += ["-p", String(port)] }
        return o
    }

    /// Typed into a terminal to log in by hand (a password, a passphrase, a new host key).
    public var loginCommand: String {
        var words = ["ssh"]
        if let identityFile, !identityFile.isEmpty { words += ["-i", shellQuote(identityFile), "-o", "IdentitiesOnly=yes"] }
        if let port { words += ["-p", String(port)] }
        return (words + ["--", shellQuote(target)]).joined(separator: " ")
    }

    /// Where the installer puts Corral on a host (`~` is the remote login's home).
    public static let installDir = "~/.local/share/corral"
    public static let remoteServer = installDir + "/bin/corral-server"

    /// The connection's process.
    public var command: [String] {
        if let via, !via.isEmpty { return ["/bin/sh", "-c", via] }
        return ssh(Self.remoteServer + " stdio")
    }

    /// A one-shot command on the host, run by `sh` whatever the login shell (fish reads POSIX differently).
    /// With `via` it runs here: tests point HOME elsewhere.
    public func command(running script: String) -> [String] {
        if let via, !via.isEmpty { return ["/bin/sh", "-c", script] }
        return ssh("sh -c " + shellQuote(script))
    }

    /// System ssh (the user's config, agent, ProxyJump, Tailscale SSH), never prompting (a prompt is the
    /// "Log in" case), no pty (the stream is binary), probing a dead link within ~45 s. A master the
    /// user opened is used, never started: a persisting one would hold this process's pipes open.
    private func ssh(_ remote: String) -> [String] {
        ["/usr/bin/ssh", "-T", "-e", "none", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "ControlMaster=no",
         "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=3"] + sshOptions + ["--", target, remote]
    }
}

/// Where a host's connection stands.
public enum HostState: Equatable, Sendable {
    case connecting
    case connected(HostInfo)
    /// Unreachable or dropped; retrying on its own.
    case offline(String)
    /// ssh needs the user: a password, a passphrase, an unknown or changed host key.
    case needsLogin(String)
    /// No Corral server on the host.
    case needsInstall
    /// The host's server speaks another wire version (nil: lacks what this app needs).
    case needsUpdate(Int?)
    case stopped

    /// Why a connection that never said hello ended: ssh's exit status and what it printed.
    public static func classify(status: Int32, stderr: String) -> HostState {
        let text = stderr.lowercased()
        // ssh's own failures end with 255; with BatchMode a needed password or passphrase is "Permission denied".
        let login = ["permission denied", "host key verification failed", "remote host identification has changed",
                     "too many authentication failures", "no more authentication methods"]
        if status == 255, login.contains(where: text.contains) { return .needsLogin(lastLine(stderr) ?? "SSH needs you to log in") }
        // 127: not found, 126: not executable.
        if status == 127 || status == 126 || text.contains("corral-server") && (text.contains("not found") || text.contains("no such file")) {
            return .needsInstall
        }
        // corral-server stdio's own: no server answers and none starts.
        if status == 2 { return .offline("Corral's server didn't start on the host") }
        return .offline(lastLine(stderr) ?? "Connection closed")
    }

    static func lastLine(_ text: String) -> String? {
        text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty }
    }
}

/// A host's server as its `hello` describes it.
public struct HostInfo: Equatable, Sendable {
    public var instance: String
    public var os: String
    public var home: String
    public var shell: String
    public var sessions: Int
    public var memory: Double
    /// The Corral build and version it came with, when known.
    public var build: Int?
    public var app: String?

    public init?(hello m: [String: Any]) {
        guard let instance = m["instance"] as? String else { return nil }
        self.instance = instance
        os = m["os"] as? String ?? ""
        home = m["home"] as? String ?? ""
        shell = m["shell"] as? String ?? ""
        sessions = m["sessions"] as? Int ?? 0
        memory = m["memory"] as? Double ?? 0
        build = m["build"] as? Int
        app = m["app"] as? String
    }
}
