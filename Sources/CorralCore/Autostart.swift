import Foundation
#if canImport(ServiceManagement)
import ServiceManagement
#endif

/// Starts the server installed on another computer (`RemoteHost.installDir`) once after a restart, without root: a
/// LaunchAgent on a Mac (runs when the user logs in there), a systemd unit of the user on Linux (runs at boot while the
/// user lingers). Nothing starts it a second time: it ends by itself when it has nothing to do.
public struct Autostart: Sendable {
    /// The request and the feature in hello.
    public static let feature = "startup"
    public static let label = "dev.corral.server"
    static let unitName = "corral-server.service"
    static let agentPath = "Library/LaunchAgents/\(label).plist"
    static let unitPath = ".config/systemd/user/\(unitName)"
    static let wantPath = ".config/systemd/user/default.target.wants/\(unitName)"
    /// What an uninstall removes, relative to the home folder.
    static let files = [agentPath, wantPath, unitPath]

    public struct Status: Equatable, Sendable {
        /// The server starts after a restart, as things are set there now.
        public var on = false
        /// Turning it on needs lingering first (`HostInstaller.enableLinger`).
        public var needsLinger = false
        /// Why it can't be turned on, as a sentence.
        public var why: String?

        public init(on: Bool = false, needsLinger: Bool = false, why: String? = nil) {
            self.on = on
            self.needsLinger = needsLinger
            self.why = why
        }

        public init?(wire m: [String: Any]?) {
            guard let on = m?["on"] as? Bool else { return nil }
            self.init(on: on, needsLinger: m?["linger"] as? Bool ?? false, why: m?["why"] as? String)
        }

        public var wire: [String: Any] {
            var m: [String: Any] = ["t": Autostart.feature, "on": on, "linger": needsLinger]
            m["why"] = why
            return m
        }
    }

    public struct Refused: LocalizedError {
        let why: String
        public var errorDescription: String? { why }
    }

    let home: String
    let socket: String
    let environment: [String: String]
    #if os(Linux)
    var linux = true
    #else
    var linux = false
    #endif
    var user = NSUserName()
    var uid = getuid()
    /// Where systemd's own files are (tests: a folder).
    var root = "/"
    /// A command's exit status and output.
    var run: @Sendable ([String]) async -> (status: Int32, out: String) = { command in
        let r = await Subprocess.run(command, environment: ["PATH": "/usr/bin:/bin"], timeout: 5)
        return (r.timedOut ? -1 : r.status, String(decoding: r.out, as: UTF8.self))
    }
    /// The user turned the agent off in System Settings.
    var isBlocked: @Sendable (URL) -> Bool = { url in
        #if canImport(ServiceManagement)
        SMAppService.statusForLegacyPlist(at: url) == .requiresApproval
        #else
        false
        #endif
    }

    /// `environment`: of a server started over ssh, which the file passes on; `socket`: where that one listens, so the
    /// two never run side by side.
    public init(home: String, socket: String, environment: [String: String]) {
        self.home = home
        self.socket = socket
        self.environment = environment
    }

    var binary: String { home + RemoteHost.remoteServer.dropFirst() }
    private func url(_ path: String) -> URL { URL(fileURLWithPath: home).appendingPathComponent(path) }
    var file: URL { url(linux ? Self.unitPath : Self.agentPath) }

    // MARK: State

    public func status() async -> Status {
        guard FileManager.default.isExecutableFile(atPath: binary) else { return Status(why: "Corral's server isn't installed in its usual folder there.") }
        guard linux else {
            if isBlocked(file) { return Status(why: "It is turned off in System Settings › General › Login Items & Extensions on that Mac.") }
            guard isSet else { return Status() }
            return Status(on: await !isDisabled())
        }
        guard FileManager.default.fileExists(atPath: root + "run/systemd/system") else {
            return Status(why: "That computer doesn't use systemd, which starts programs there.")
        }
        if Logind.lingers(user, root: root) { return Status(on: isSet) }
        guard await mayLinger() else {
            return Status(why: "Only an administrator can let your programs start there before you log in (loginctl enable-linger).")
        }
        return Status(needsLinger: true)
    }

    /// The file is there and says to start, whoever changed it.
    private var isSet: Bool {
        guard let data = try? Data(contentsOf: file), !data.isEmpty else { return false }
        if linux { return (try? FileManager.default.destinationOfSymbolicLink(atPath: url(Self.wantPath).path)) != nil }
        let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        return plist?["RunAtLoad"] as? Bool == true && plist?["Disabled"] as? Bool != true
    }

    /// `launchctl disable` is kept outside the file.
    private func isDisabled() async -> Bool {
        await run(["/bin/launchctl", "print-disabled", "user/\(uid)"]).out.split(separator: "\n")
            .contains { $0.contains("\"\(Self.label)\"") && ($0.hasSuffix("disabled") || $0.hasSuffix("true")) }
    }

    /// Asked without changing anything; no polkit: only root may.
    private func mayLinger() async -> Bool {
        if uid == 0 { return true }
        return await run(["/usr/bin/pkcheck", "--action-id", "org.freedesktop.login1.set-self-linger", "--process", "\(getpid())"]).status == 0
    }

    // MARK: Changes

    /// Never loads or unloads anything: the server running now stays as it is.
    public func set(_ on: Bool) async throws {
        let fm = FileManager.default
        guard on else {
            for path in linux ? [Self.wantPath, Self.unitPath] : [Self.agentPath] {
                do { try fm.removeItem(at: url(path)) } catch CocoaError.fileNoSuchFile {}
            }
            return
        }
        let now = await status()
        if let why = now.why { throw Refused(why: why) }
        if now.needsLinger { throw Refused(why: "Your programs can't start there before you log in (loginctl enable-linger).") }
        // A masked unit is a link to /dev/null: replaced, not written through.
        if (try? fm.destinationOfSymbolicLink(atPath: file.path)) != nil { try fm.removeItem(at: file) }
        try write()
        if linux {
            let want = url(Self.wantPath)
            try fm.createDirectory(at: want.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.destinationOfSymbolicLink(atPath: want.path)) != nil { try fm.removeItem(at: want) }
            try fm.createSymbolicLink(at: want, withDestinationURL: file)
        } else if await isDisabled() {
            _ = await run(["/bin/launchctl", "enable", "user/\(uid)/\(Self.label)"])
        }
    }

    /// Brings a file that is on up to date with this version, home folder and environment.
    public func refresh() {
        guard let old = try? Data(contentsOf: file), old != content, isSet else { return }
        try? write()
    }

    private func write() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: file, options: .atomic)
        // launchd ignores one that others may write.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    // MARK: Content

    /// What a login shell over ssh sets and launchd or systemd doesn't. Not SSH_AUTH_SOCK: it changes with each login.
    static let keys = Set(ShellEnvironment.keys).subtracting(["SSH_AUTH_SOCK"]).union(["LANG", "LC_ALL", "LC_CTYPE", "CORRAL_SUPPORT_DIR"])

    private var passed: [String: String] {
        environment.filter { key, value in Self.keys.contains(key) && !value.isEmpty && !value.unicodeScalars.contains { $0.value < 32 } }
    }

    var content: Data { linux ? Data(unit.utf8) : agent }

    /// Interactive: launchd slows other agents' CPU and disk, and with them every session. No KeepAlive.
    private var agent: Data {
        let plist: [String: Any] = ["Label": Self.label, "ProgramArguments": [binary, "--socket", socket], "EnvironmentVariables": passed,
                                    "WorkingDirectory": home, "RunAtLoad": true, "ProcessType": "Interactive"]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }

    /// OOMPolicy: else one process out of memory ends every session. No Restart.
    private var unit: String {
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "%", with: "%%") + "\""
        }
        let variables = passed.sorted { $0.key < $1.key }.map { "Environment=" + quoted("\($0.key)=\($0.value)") }
        return (["[Unit]", "Description=Corral's server", "ConditionFileIsExecutable=" + binary.replacingOccurrences(of: "%", with: "%%"), "",
                 "[Service]"] + variables
            + ["ExecStart=\(quoted(binary)) --socket \(quoted(socket.replacingOccurrences(of: "$", with: "$$")))", "OOMPolicy=continue", "",
               "[Install]", "WantedBy=default.target", ""]).joined(separator: "\n")
    }
}
