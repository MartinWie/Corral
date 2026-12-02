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

        /// Apple silicon Macs for now.
        public var supported: Bool { os == "darwin" && arch == "arm64" }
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

        /// This app's own (Contents/MacOS, Contents/Resources).
        public static func app(_ bundle: Bundle = .main) -> Payload? {
            let contents = bundle.bundleURL.appendingPathComponent("Contents")
            guard let manifest = InstallManifest.near(binary: contents.appendingPathComponent("MacOS/corral-server")) else { return nil }
            return standard(server: contents.appendingPathComponent("MacOS/corral-server"), hook: contents.appendingPathComponent("MacOS/corral-hook"),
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
        let r = await Self.run(host.command(running: script), environment: environment, timeout: timeout)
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

    /// Unpacked next to the install, checked, then swapped in (bin/ last: it holds VERSION).
    public func install(_ payload: Payload, timeout: TimeInterval = 300) async -> Result<Void, Failure> {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("corral-install-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        do {
            for (source, path) in payload.files {
                // tar would keep a dangling link as a link to this Mac's path.
                guard fm.fileExists(atPath: source.path) else { return .failure(.failed("This Corral lacks \(path)")) }
                let link = staging.appendingPathComponent(path)
                try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.createSymbolicLink(at: link, withDestinationURL: source)
            }
            try JSONEncoder().encode(payload.manifest).write(to: staging.appendingPathComponent("bin/VERSION"))
        } catch {
            return .failure(.failed("Couldn't prepare Corral's server: \(error.localizedDescription)"))
        }
        let script = [
            "set -e", "d=\(Self.dir)", "t=\"$d/.new-$$\"", "trap 'rm -rf \"$t\"' EXIT", "trap 'exit 1' HUP INT TERM",
            "rm -rf \"$d\"/.new-*", "mkdir -p \"$t\"", "tar -xzf - -C \"$t\"",
            "[ -x \"$t/bin/corral-server\" ] && [ -f \"$t/bin/VERSION\" ] && [ -d \"$t/share\" ] || { echo 'Corral sent an incomplete package' >&2; exit 1; }",
            "for x in share bin; do rm -rf \"$d/$x.old\"; if [ -e \"$d/$x\" ]; then mv \"$d/$x\" \"$d/$x.old\"; fi; mv \"$t/$x\" \"$d/$x\"; done",
            "rm -rf \"$d/bin.old\" \"$d/share.old\"",
        ].joined(separator: "; ")
        // Links followed; no owners, flags, ACLs or Mac metadata (AppleDouble files, warnings on Linux).
        let pack = ["/usr/bin/tar", "-c", "-z", "-L", "--uid", "0", "--gid", "0", "--uname", "", "--gname", "",
                    "--no-xattrs", "--no-mac-metadata", "--no-fflags", "--no-acls", "-f", "-", "-C", staging.path, "."]
        var tarEnv = environment
        tarEnv["COPYFILE_DISABLE"] = "1"
        let r = await Self.run(host.command(running: script), environment: environment, timeout: timeout, input: (pack, tarEnv))
        guard r.status == 0, !r.timedOut, r.inputFailure == nil else { return .failure(Self.failure(r)) }
        return .success(())
    }

    /// The host's side first: ssh leaving early makes tar fail too.
    private static func failure(_ r: Ran) -> Failure {
        if r.timedOut { return .failed("The host took too long") }
        if r.status == 0, let packing = r.inputFailure { return .failed("Couldn't pack Corral's server: \(packing)") }
        let err = String(decoding: r.err, as: UTF8.self)
        switch HostState.classify(status: r.status, stderr: err) {
        case .needsLogin(let why): return .unreachable(.needsLogin(why))
        case .offline(let why) where r.status == 255: return .unreachable(.offline(why))
        default: return .failed(HostState.lastLine(err) ?? "The host's shell failed (\(r.status))")
        }
    }

    struct Ran {
        var status: Int32
        var out = Data()
        var err = Data()
        var timedOut = false
        /// The process feeding stdin exited with an error.
        var inputFailure: String?
    }

    /// `argv`, its stdin from `input`'s stdout when given; killed after `timeout` or when the task is cancelled.
    static func run(_ argv: [String], environment: [String: String], timeout: TimeInterval,
                    input: (argv: [String], environment: [String: String])? = nil) async -> Ran {
        let running = Running()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    done.resume(returning: runBlocking(argv, environment: environment, timeout: timeout, input: input, running))
                }
            }
        } onCancel: {
            running.stop()
        }
    }

    private static func runBlocking(_ argv: [String], environment: [String: String], timeout: TimeInterval,
                                    input: (argv: [String], environment: [String: String])?, _ running: Running) -> Ran {
        func process(_ argv: [String], _ env: [String: String]) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
            p.environment = env
            return p
        }
        let p = process(argv, environment)
        let out = Pipe(), err = Pipe(), feederErr = Pipe()
        p.standardOutput = out
        p.standardError = err
        var feeder: Process?
        do {
            if let input {
                let f = process(input.argv, input.environment)
                let link = Pipe()
                f.standardOutput = link
                f.standardError = feederErr
                f.standardInput = FileHandle.nullDevice
                p.standardInput = link
                guard try running.launch(f) else { return Ran(status: -1, err: Data("Cancelled".utf8)) }
                feeder = f
            } else {
                p.standardInput = FileHandle.nullDevice
            }
            guard try running.launch(p) else {
                running.stop()
                return Ran(status: -1, err: Data("Cancelled".utf8))
            }
        } catch {
            running.stop()
            return Ran(status: -1, err: Data("Can't run \(argv[0]): \(error.localizedDescription)".utf8))
        }
        let expiry = DispatchWorkItem { [weak running] in running?.stop(timedOut: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: expiry)
        // stderr on their own threads: a full pipe would stall its process while stdout is read.
        let errData = Box(), feederData = Box()
        let group = DispatchGroup()
        for (pipe, box) in [(err, errData), (feederErr, feederData)] where pipe !== feederErr || feeder != nil {
            group.enter()
            DispatchQueue.global().async {
                box.data = pipe.fileHandleForReading.readDataToEndOfFile()
                try? pipe.fileHandleForReading.close()
                group.leave()
            }
        }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        try? out.fileHandleForReading.close()
        group.wait()
        p.waitUntilExit()
        feeder?.waitUntilExit()
        expiry.cancel()
        var r = Ran(status: p.terminationStatus, out: outData, err: errData.data, timedOut: running.timedOut)
        if let feeder, feeder.terminationReason == .exit, feeder.terminationStatus != 0 {
            r.inputFailure = HostState.lastLine(String(decoding: feederData.data, as: UTF8.self)) ?? "status \(feeder.terminationStatus)"
        }
        return r
    }

    /// One run's processes, for its timeout and cancellation: launched under the lock, so a stop
    /// either comes first (nothing starts) or sees them.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [Process] = []
        private var stopped = false
        private var expired = false

        var timedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return expired
        }

        func launch(_ p: Process) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { return false }
            try p.run()
            processes.append(p)
            return true
        }

        func stop(timedOut: Bool = false) {
            lock.lock()
            stopped = true
            if timedOut { expired = true }
            let all = processes
            lock.unlock()
            for p in all where p.isRunning { p.terminate() }
        }
    }

    private final class Box: @unchecked Sendable {
        var data = Data()
    }
}
