import Foundation
import Synchronization

/// The ssh processes this app started for password hosts, by pid: askpass answers only their children.
/// Added right after launch, removed when they end.
public enum AskpassPids {
    private static let pids = Mutex<[pid_t: UUID]>([:])
    public static func add(_ pid: pid_t, host: UUID) { pids.withLock { $0[pid] = host } }
    public static func remove(_ pid: pid_t) { _ = pids.withLock { $0.removeValue(forKey: pid) } }
    public static func host(of pid: pid_t) -> UUID? { pids.withLock { $0[pid] } }
}

/// Another machine whose session server Corral uses, reached over SSH.
public struct RemoteHost: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    /// What the sidebar and Settings call it.
    public var name: String
    /// As given to ssh: a Host from ~/.ssh/config, user@host, or ssh://user@host:port.
    public var target: String
    /// Instead of ssh: a shell command that runs its arguments (`"$@"`) on the host, with stdin and stdout passed on.
    /// The connection and every setup script go through it.
    public var via: String?
    /// Private key to log in with (only that one); nil leaves it to the ssh config and agent.
    public var identityFile: String?
    public var port: Int?
    /// Logs in with a password the app keeps (Keychain) and hands ssh through `SSH_ASKPASS`.
    public var password: Bool?
    /// Where paired iPhones may log in from (nil: its tailnet only).
    public var phones: PhoneReach?
    /// Nothing it says or sends is trusted (`Sandbox`). Set here only, never by what the host says.
    public var sandbox: Bool?
    public var isSandbox: Bool { sandbox == true }
    /// One that Corral makes and runs itself: what was chosen for it.
    public var box: SandboxSettings?
    /// Tests on a real host: every remote command runs with HOME at this folder under the login's home
    /// (XDG locations cleared), so install, socket and hooks stay out of the user's own. Never saved.
    public var sandboxHome: String?

    private enum CodingKeys: String, CodingKey { case id, name, target, via, identityFile, port, password, phones, sandbox, box }

    public init(id: UUID = UUID(), name: String, target: String, via: String? = nil, identityFile: String? = nil, port: Int? = nil,
                password: Bool? = nil, sandbox: Bool? = nil) {
        self.id = id
        self.name = name
        self.target = target
        self.via = via
        self.identityFile = identityFile
        self.port = port
        self.password = password
        self.sandbox = sandbox
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        target = try c.decode(String.self, forKey: .target)
        via = try c.decodeIfPresent(String.self, forKey: .via)
        identityFile = try c.decodeIfPresent(String.self, forKey: .identityFile)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        password = try c.decodeIfPresent(Bool.self, forKey: .password)
        // One this version doesn't know is the narrowest.
        phones = (try? c.decodeIfPresent(PhoneReach.self, forKey: .phones)) ?? nil
        // Marked in a way this version can't read: still a sandbox.
        sandbox = c.contains(.sandbox) ? (try? c.decode(Bool.self, forKey: .sandbox)) ?? true : nil
        box = c.contains(.box) ? (try? c.decode(SandboxSettings.self, forKey: .box)) ?? SandboxSettings() : nil
        if box != nil { sandbox = true }
    }

    public var usesPassword: Bool { password == true }
    public var phoneReach: PhoneReach { phones ?? .tailnet }

    /// The host askpass may answer for: a password host Corral's own ssh reaches (never `via`).
    public var askpassHost: UUID? { usesPassword && (via ?? "").isEmpty ? id : nil }

    /// `user@host` split (no user: ssh's own default or the config's).
    public var user: String? { target.lastIndex(of: "@").map { String(target[..<$0]) } }
    public var hostname: String { target.lastIndex(of: "@").map { String(target[target.index(after: $0)...]) } ?? target }

    /// What ssh needs to get a password from the app: `askpass` (the app's binary) asks it at `socket`.
    public func askpassEnvironment(askpass: String, socket: String) -> [String: String] {
        guard askpassHost != nil else { return [:] }
        return ["SSH_ASKPASS": askpass, "SSH_ASKPASS_REQUIRE": "force", Self.askpassSocketVariable: socket]
    }

    public static let askpassSocketVariable = "CORRAL_ASKPASS_SOCKET"

    /// Where ssh goes: `target port` (what a saved password is kept for).
    public var binding: String { "\(target) \(port ?? 22)" }

    /// Which ssh prompts get the saved password: a login password, never a passphrase or a host key question.
    public static func askpassAnswers(_ prompt: String) -> Bool {
        let p = prompt.lowercased()
        return p.contains("password") && !p.contains("passphrase") && !p.contains("yes/no")
    }

#if os(macOS)
    /// A new sandbox that Corral makes.
    public static func sandbox(name: String, _ change: (inout SandboxSettings) -> Void = { _ in }) -> RemoteHost {
        var box = SandboxSettings(agents: [.claude])
        change(&box)
        let id = UUID()
        var host = RemoteHost(id: id, name: name, target: Docker.name(id), via: Docker.wayIn(id))
        (host.sandbox, host.box) = (true, box)
        return host
    }
#endif

    /// Same connection, whatever the name and what a sandbox may use.
    public func reaches(like other: RemoteHost) -> Bool {
        var me = self
        me.name = other.name
        me.box = other.box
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
        var words = usesPassword ? ["ssh", "-F", "/dev/null"] : ["ssh"]
        if let identityFile, !identityFile.isEmpty { words += ["-i", shellQuote(identityFile), "-o", "IdentitiesOnly=yes"] }
        if let port { words += ["-p", String(port)] }
        return (words + ["--", shellQuote(target)]).joined(separator: " ")
    }

    /// Where the installer puts Corral on a host (`~` is the remote login's home).
    public static let installDir = "~/.local/share/corral"
    /// What a current server reports on every platform (`hello`); one lacking any isn't used until it is updated (`serves`).
    public static let serverFeatures = ["codex", "terminal", "watch", "ls", "transcripts", "control", "skills", "observe", "phones",
                                        "viewport", "ping", "media", "machines", "app", "conversation", "pi-confirm", "phone-anywhere", "bot-home", BotWire.feature,
                                        RemoteIO.feature, AttachedFile.feature, AttachedFile.chatFeature, PushOrder.feature, BotAuthor.feature, BotFiles.feature, BotCopy.feature,
                                        BotReader.feature, Autostart.feature]
    /// Whether the server that said `hello` can all this app needs.
    public static func serves(_ hello: [String: Any]) -> Bool { Set(serverFeatures).isSubset(of: hello["features"] as? [String] ?? []) }
    public static let remoteServer = installDir + "/bin/corral-server"
    /// In a sandbox it comes with the image, where nothing in there can change it.
    public static let sandboxServer = "/opt/corral/bin/corral-server"

    /// The connection's process.
    public var command: [String] {
        through("exec \(box == nil ? Self.remoteServer : Self.sandboxServer) stdio") ?? ssh(Self.remoteServer + " stdio")
    }

    /// A one-shot command on the host, run by `sh` whatever the login shell (fish reads POSIX differently).
    public func command(running script: String) -> [String] {
        through(script) ?? ssh("sh -c " + shellQuote(script))
    }

    /// `script` handed to `via` as arguments, so nothing of it runs on this Mac; nil: over ssh.
    private func through(_ script: String) -> [String]? {
        guard let via, !via.isEmpty else { return nil }
        return ["/bin/sh", "-c", via, "corral", "sh", "-c", script]
    }

    /// System ssh (the user's config, agent, ProxyJump, Tailscale SSH), never prompting (a prompt is the
    /// "Log in" case), no pty (the stream is binary), probing a dead link within ~45 s. A master the
    /// user opened is used, never started: a persisting one would hold this process's pipes open.
    /// A password host asks once, through askpass (BatchMode would turn passwords off), without the
    /// user's ssh config (which could send the connection, and the password, elsewhere) and only to a
    /// known host key (a new one goes through Log In).
    private func ssh(_ remote: String) -> [String] {
        var remote = remote
        if let sandboxHome {
            // The server finds its socket from the passwd home, not HOME: CORRAL_SUPPORT_DIR moves it too.
            remote = "HOME=\"$HOME\"/\(shellQuote(sandboxHome)); export HOME; unset XDG_STATE_HOME XDG_RUNTIME_DIR XDG_DATA_HOME "
                + "XDG_CONFIG_HOME PI_CODING_AGENT_DIR PI_CODING_AGENT_SESSION_DIR CLAUDE_CONFIG_DIR; CORRAL_SUPPORT_DIR=\"$HOME/.local/state/corral\"; export CORRAL_SUPPORT_DIR; "
                + "mkdir -p \"$CORRAL_SUPPORT_DIR\" && cd \"$HOME\" && " + remote
        }
        let prompts = usesPassword
            ? ["-F", "/dev/null", "-o", "BatchMode=no", "-o", "NumberOfPasswordPrompts=1", "-o", "StrictHostKeyChecking=yes"]
            : ["-o", "BatchMode=yes"]
        return ["/usr/bin/ssh", "-T", "-e", "none"] + prompts + ["-o", "ConnectTimeout=10", "-o", "ControlMaster=no",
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

    /// What its server said in hello, while connected.
    public var info: HostInfo? { if case .connected(let info) = self { info } else { nil } }
    public var isConnected: Bool { info != nil }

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
    /// `os` as people say it ("macOS", "Linux"); nil for others.
    public var osName: String? { ["darwin": "macOS", "linux": "Linux"][os] }
    public var home: String
    public var sessions: Int
    public var memory: Double
    /// The Corral build and version it came with, when known.
    public var build: Int?
    public var app: String?
    /// Logging out of the host ends its sessions (Linux: logind's KillUserProcesses without linger).
    public var logoutEnds = false
    /// Agent commands found there; nil: unknown (offer all).
    public var agents: [String]?
    /// Its sshd's public host keys ("type base64"), pinned in an iPhone's pairing code.
    public var hostKeys: [String] = []
    /// Its Tailscale addresses: where a phone reaches it (`AuthorizedKeys.tailnet`).
    public var tailnet: [String] = []

    /// Whether `agent` can start there (shell always; yes when unknown).
    public func has(_ agent: AgentKind) -> Bool {
        guard let agents, let command = agent.launchCommand else { return true }
        return agents.contains(command)
    }

    public init?(hello m: [String: Any]) {
        guard let instance = m["instance"] as? String else { return nil }
        self.instance = instance
        os = m["os"] as? String ?? ""
        home = m["home"] as? String ?? ""
        sessions = m["sessions"] as? Int ?? 0
        memory = m["memory"] as? Double ?? 0
        build = m["build"] as? Int
        app = m["app"] as? String
        logoutEnds = m["logoutEnds"] as? Bool ?? false
        agents = m["agents"] as? [String]
        hostKeys = (m["hostKeys"] as? [String] ?? []).filter { SSHFingerprint.of($0) != nil }
        tailnet = (m["tailnet"] as? [String] ?? []).filter { AddressKind($0) == .tailscale }
    }
}
