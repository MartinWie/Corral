import Foundation

/// The Corral a server binary came with: an install's `bin/VERSION` on a host, or its app's Info.plist.
public struct InstallManifest: Codable, Equatable, Sendable {
    public var build: Int
    public var version: String

    public init(build: Int, version: String) {
        self.build = build
        self.version = version
    }

    /// For `<install>/bin/corral-server` or `Contents/MacOS/corral-server` (the app).
    public static func near(binary: URL) -> InstallManifest? {
        let dir = binary.deletingLastPathComponent()
        if let data = try? Data(contentsOf: dir.appendingPathComponent("VERSION")),
           let m = try? JSONDecoder().decode(Self.self, from: data) { return m }
        guard let plist = NSDictionary(contentsOf: dir.deletingLastPathComponent().appendingPathComponent("Info.plist")),
              let build = (plist["CFBundleVersion"] as? String).flatMap(Int.init),
              let version = plist["CFBundleShortVersionString"] as? String else { return nil }
        return InstallManifest(build: build, version: version)
    }
}

/// Puts Corral's server on a host (once the user agreed) over the same ssh as its connection: into
/// `RemoteHost.installDir`, swapped in whole, so a server running there keeps going on what it loaded.
public struct HostInstaller: Sendable {
    public let host: RemoteHost
    public let environment: [String: String]

    public init(host: RemoteHost, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.host = host
        self.environment = environment
    }

    public struct Probe: Equatable, Sendable {
        /// `uname -s`, lowercased (darwin, linux), and the CPU (arm64 for Apple silicon, also under Rosetta).
        public var os: String
        public var arch: String
        public var installed: InstallManifest?

        public init(os: String, arch: String, installed: InstallManifest?) {
            self.os = os
            self.arch = arch
            self.installed = installed
        }

        /// The server build this host runs: `darwin-arm64` (the app's own), `linux-aarch64` or `linux-x86_64`; nil for none.
        public var platform: String? {
            switch (os, arch) {
            case ("darwin", "arm64"): return "darwin-arm64"
            case ("linux", "aarch64"), ("linux", "arm64"): return "linux-aarch64"
        case ("linux", "x86_64"), ("linux", "amd64"): return "linux-x86_64"
            default: return nil
            }
        }

        public var supported: Bool { platform != nil }
    }

    public enum Failure: Error, Equatable, Sendable {
        /// ssh didn't get there (`HostState.classify`).
        case unreachable(HostState)
        case failed(String)
    }

    /// What goes there: files or folders by their path in the install; the manifest goes in bin/.
    public struct Payload: Sendable {
        public var files: [(source: URL, path: String)]
        public var manifest: InstallManifest

        public init(files: [(source: URL, path: String)], manifest: InstallManifest) {
            self.files = files
            self.manifest = manifest
        }

        /// The server, its hook, and the parts of Ghostty's resources sessions use.
        public static func standard(server: URL, hook: URL, ghostty: URL, terminfo: URL, manifest: InstallManifest) -> Payload {
            Payload(files: [(server, "bin/corral-server"), (hook, "bin/corral-hook"),
                            (ghostty.appendingPathComponent("shell-integration"), "share/ghostty/shell-integration"),
                            (terminfo, "share/terminfo")], manifest: manifest)
        }

        /// The macOS server is already in the app. Linux uses a pinned release archive instead.
        public static func app(_ bundle: Bundle = .main) -> Payload? {
            let contents = bundle.bundleURL.appendingPathComponent("Contents")
            guard let manifest = InstallManifest.near(binary: contents.appendingPathComponent("MacOS/corral-server")) else { return nil }
            let bin = contents.appendingPathComponent("MacOS")
            return standard(server: bin.appendingPathComponent("corral-server"), hook: bin.appendingPathComponent("corral-hook"),
                            ghostty: contents.appendingPathComponent("Resources/ghostty"), terminfo: contents.appendingPathComponent("Resources/terminfo"),
                            manifest: manifest)
        }
    }

    /// `$HOME/…`: `~` doesn't expand inside quotes.
    static let dir = "\"$HOME/" + RemoteHost.installDir.dropFirst(2) + "\""
    /// Before the answer: rc files may print first.
    static let probeMarker = "corral-probe"

    /// Scripts stay on one line without backslashes: csh can't quote a newline, fish reads `\` in quotes.
    public func probe(timeout: TimeInterval = 30) async -> Result<Probe, Failure> {
        let script = "echo \(Self.probeMarker); uname -s; uname -m; sysctl -n hw.optional.arm64 2>/dev/null || echo 0; cat \(Self.dir)/bin/VERSION 2>/dev/null; true"
        let r = await Subprocess.run(host.command(running: script), environment: environment, timeout: timeout, askpass: host.askpassHost)
        guard r.status == 0, !r.timedOut else { return .failure(Self.failure(r)) }
        guard let probe = Self.parse(r.out) else { return .failure(.failed("The host's shell answered something Corral doesn't understand")) }
        return .success(probe)
    }

    static func parse(_ out: Data) -> Probe? {
        let lines = String(decoding: out, as: UTF8.self).components(separatedBy: "\n")
        guard let start = lines.firstIndex(of: probeMarker), lines.count > start + 3 else { return nil }
        let os = lines[start + 1].lowercased(), machine = lines[start + 2]
        guard !os.isEmpty, !machine.isEmpty else { return nil }
        let rest = Data(lines[(start + 4)...].joined(separator: "\n").utf8)
        return Probe(os: os, arch: os == "darwin" && lines[start + 3] == "1" ? "arm64" : machine,
                     installed: try? JSONDecoder().decode(InstallManifest.self, from: rest))
    }

    /// Unpacked next to the install, checked, then promoted under the host's install lock.
    public func install(_ payload: Payload, timeout: TimeInterval = 300) async -> Result<Void, Failure> {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("corral-install-\(UUID().uuidString)")
        let tree = staging.appendingPathComponent("tree"), archive = staging.appendingPathComponent("package.tgz")
        do { try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
        catch { return .failure(.failed("Couldn't create a private staging directory: \(error.localizedDescription)")) }
        defer { try? fm.removeItem(at: staging) }
        do {
            // No staged link may serve as a parent (including the manifest's parent).
            let paths = payload.files.map(\.path) + ["bin/VERSION"]
            for path in paths {
                guard !path.components(separatedBy: "/").contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\0") })
                else { return .failure(.failed("Invalid package path")) }
                try fm.createDirectory(at: tree.appendingPathComponent(path).deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            try JSONEncoder().encode(payload.manifest).write(to: tree.appendingPathComponent("bin/VERSION"))
            for (source, path) in payload.files {
                // tar would keep a dangling link as a link to this Mac's path.
                guard fm.fileExists(atPath: source.path) else { return .failure(.failed("This Corral lacks \(path)")) }
                try fm.createSymbolicLink(at: tree.appendingPathComponent(path), withDestinationURL: source)
            }
        } catch {
            return .failure(.failed("Couldn't prepare Corral's server: \(error.localizedDescription)"))
        }
        // Links followed; omit macOS metadata on Linux.
        let pack = ["/usr/bin/tar", "-c", "-z", "-L", "--uid", "0", "--gid", "0", "--uname", "", "--gname", "",
                    "--no-xattrs", "--no-mac-metadata", "--no-fflags", "--no-acls", "-f", archive.path, "-C", tree.path, "."]
        var tarEnv = environment
        tarEnv["COPYFILE_DISABLE"] = "1"
        // tar can emit a valid partial archive before exiting unsuccessfully. Finish packing before upload.
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let packed = await Subprocess.run(pack, environment: tarEnv, timeout: timeout)
        guard packed.status == 0, !packed.timedOut else { return .failure(Self.failure(packed)) }
        return await installArchive(archive, timeout: max(0, deadline - ProcessInfo.processInfo.systemUptime))
    }

    // The stable lock inode is outside the install (uninstall removes that directory).
    // Lock the shell's open description: a killed shell can't strand a pid-file lock.
    private static let lockInstall = "umask 077; mkdir -p \"${d%/*}\" || exit 1; exec 9>>\"$d.install-lock\"; if [ \"$(uname -s)\" = Darwin ]; then lockf 9; else flock -x 9; fi || exit 1"

    /// What build-linux.sh checks the Linux server against.
    static let cantStart = "Corral's server doesn't start there, so nothing was changed. On Linux it needs Ubuntu 22.04, Debian 12 or another system with at least glibc 2.35 and libstdc++ 12"

    func installArchive(_ archive: URL, timeout: TimeInterval) async -> Result<Void, Failure> {
        guard let bytes = try? archive.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else {
            return .failure(.failed("Couldn't read the server archive"))
        }
        let script = [
            "set -e", "d=\(Self.dir)", Self.lockInstall, "mkdir -p \"$d\"", "j=\"$d/.installing\"", "t=\"$j/new\"",
            // A backup or an absent marker exists before replacing each entry. Recovery can itself be interrupted.
            #"recover() { for x in bin share hooks; do if [ -e "$j/$x" ]; then rm -rf "$d/$x" && mv "$j/$x" "$d/$x" || return 1; elif [ -f "$j/no-$x" ]; then rm -rf "$d/$x" || return 1; fi; done; rm -rf "$j"; }"#,
            #"recover; rm -rf "$d/.committed"; trap 'recover' EXIT; trap 'exit 1' HUP INT TERM; mkdir -p "$t"; cat > "$j/upload""#,
            #"[ "$(wc -c < "$j/upload")" -eq \#(bytes) ] || { echo 'Incomplete server upload' >&2; exit 1; }; tar -xzf "$j/upload" -C "$t""#,
            "[ -x \"$t/bin/corral-server\" ] && [ -f \"$t/bin/VERSION\" ] && [ -d \"$t/share\" ] || { echo 'Corral sent an incomplete package' >&2; exit 1; }",
            // Before it replaces one that works. Its own words (the loader's) would read as "not installed".
            "\"$t/bin/corral-server\" check >/dev/null 2>&1 9>&- || { echo \"\(Self.cantStart)\" >&2; exit 1; }",
            #"for x in share bin; do if [ -e "$d/$x" ]; then mv "$d/$x" "$j/$x"; else touch "$j/no-$x"; fi; mv "$t/$x" "$d/$x"; done"#,
            #"if [ ! -e "$d/hooks" ]; then touch "$j/no-hooks" "$d/hooks"; fi; mv "$j" "$d/.committed"; rm -rf "$d/.committed""#,
            // Claude's hooks there (agreed with the install), kept up by each connection.
            "\"$d/bin/corral-server\" hooks install 9>&- >/dev/null 2>&1 || true",
        ].joined(separator: "; ")
        let r = await Subprocess.run(host.command(running: script), environment: environment, timeout: timeout, input: (["/bin/cat", archive.path], [:]), askpass: host.askpassHost)
        guard r.status == 0, !r.timedOut, r.inputFailure == nil else { return .failure(Self.failure(r)) }
        return .success(())
    }

    /// Takes Corral off the host: stops servers started from the install (their sessions end), then
    /// deletes the install. On Linux also Corral's agent hooks and its socket folders when empty. A Mac
    /// host keeps both: a Corral app there shares them (and its server runs from the app, not the install).
    public func uninstall(timeout: TimeInterval = 60) async -> Result<Void, Failure> {
        let script = [
            "d=\(Self.dir)", Self.lockInstall,
            // First: a connection starting meanwhile would add the hooks again while the marker is there.
            "rm -f \"$d/hooks\"",
            "rm -f " + Autostart.files.map { "\"$HOME/\($0)\"" }.joined(separator: " "),
            "if [ \"$(uname -s)\" = Linux ] && [ -x \"$d/bin/corral-server\" ]; then \"$d/bin/corral-server\" hooks remove 9>&- >/dev/null 2>&1 || true; fi",
            // Also the resolved path: a server started through a symlinked ~/.local runs under that one.
            "r=$(cd \"$d\" 2>/dev/null && pwd -P || echo \"$d\")",
            "for g in TERM KILL; do pkill -$g -f \"^$d/bin/corral-server( |$)\" 2>/dev/null; pkill -$g -f \"^$r/bin/corral-server( |$)\" 2>/dev/null; [ $g = TERM ] && sleep 1; done",
            "rm -rf \"$d\"",
            "if [ \"$(uname -s)\" = Linux ]; then for s in \"${XDG_STATE_HOME:-$HOME/.local/state}/corral\" \"$HOME/Library/Application Support/Corral\"; do rm -f \"$s/server.sock\" \"$s/server-hooks.sock\" \"$s/server-phones-seen.json\" \"$s/shell-env.json\"; rmdir \"$s\" 2>/dev/null; done; rmdir \"$HOME/Library/Application Support\" \"$HOME/Library\" 2>/dev/null; fi",
            "true",
        ].joined(separator: "; ")
        let r = await Subprocess.run(host.command(running: script), environment: environment, timeout: timeout, askpass: host.askpassHost)
        guard r.status == 0, !r.timedOut else { return .failure(Self.failure(r)) }
        return .success(())
    }

    /// The user's systemd manager outlives their logins (logind's linger), so a server under it keeps its sessions.
    public func enableLinger(timeout: TimeInterval = 30) async -> Result<Void, Failure> {
        let r = await Subprocess.run(host.command(running: "loginctl enable-linger"), environment: environment, timeout: timeout, askpass: host.askpassHost)
        guard r.status == 0, !r.timedOut else { return .failure(Self.failure(r)) }
        return .success(())
    }

    /// The host's side first: ssh leaving early makes tar fail too.
    private static func failure(_ r: Subprocess.Result) -> Failure {
        if r.timedOut { return .failed("The host took too long") }
        if r.status == 0, let packing = r.inputFailure { return .failed("Couldn't pack Corral's server: \(packing)") }
        let err = String(decoding: r.err, as: UTF8.self)
        switch HostState.classify(status: r.status, stderr: err) {
        case .needsLogin(let why): return .unreachable(.needsLogin(why))
        case .offline(let why) where r.status == 255: return .unreachable(.offline(why))
        default: return .failed(HostState.lastLine(err) ?? "The host's shell failed (\(r.status))")
        }
    }
}
