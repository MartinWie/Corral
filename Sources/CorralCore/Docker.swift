#if os(macOS)
import CryptoKit
import Foundation

/// Docker's side of sandboxes: the only place that knows its commands, so that another one can take its place. It runs the
/// `docker` the user installed, never through a shell, and never installs or starts Docker itself.
///
/// What Corral makes carries `label` (whose it is) and `ownerLabel` (which Corral made it). Before anything is started,
/// stopped or removed both are read from Docker, and then it is named by its ID: nothing else is ever touched.
public struct Docker: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case missing, off, full, cancelled
        /// Something without Corral's label has the name.
        case foreign(String)
        /// The rules for a sandbox's network don't hold.
        case unblocked
        case failed(String)

        /// For the user: what happened and what to do.
        public var text: String {
            switch self {
            case .missing: "Sandboxes need Docker, and Corral can't find it. Install Docker Desktop, OrbStack or Colima, start it, then try again. Everything else in Corral works without it."
            case .off: "Docker isn't running. Start it, then try again."
            case .full: "Docker has no disk space left. Remove what you no longer need in Docker, or give it more space in its settings, then try again."
            case .cancelled: "Stopped."
            case .foreign(let name): "Docker already has something named \(name) that Corral didn't make. Corral leaves it alone. Rename or remove it, then try again."
            case .unblocked: "Corral couldn't make sure that this sandbox stays out of your home network and this Mac, so it didn't start. Restart Docker, then try again. Or choose “None” for its internet in Edit."
            case .failed(let why): why
            }
        }
    }

    public static let label = "dev.corral.sandbox", ownerLabel = "dev.corral.owner"
    private static let specLabel = "dev.corral.spec", imageLabel = "dev.corral.image", agentsLabel = "dev.corral.agents",
                       foldersLabel = "dev.corral.folders"
    /// `label` of an image: it belongs to no single sandbox.
    public static let imageMark = "image"
    /// Where folders of the Mac are in a sandbox.
    static let folders = "/mac"

    /// Which Corral on this Mac: another one (a test, a second folder of data) has sandboxes of its own.
    public let owner: String
    let program: String?
    let environment: [String: String]

    public static let places = ["/usr/local/bin", "/opt/homebrew/bin", "/Applications/Docker.app/Contents/Resources/bin"]

    /// `support`: this Corral's folder. `environment`: with the login shell's PATH.
    public init(support: URL, environment: [String: String], places: [String]? = nil) {
        owner = Self.short(Beneath.real(support.path) ?? support.path)
        let home = environment["HOME"] ?? NSHomeDirectory()
        program = BackgroundAgents.command("docker", path: environment["PATH"],
                                           fallbacks: places ?? Self.places + ["\(home)/.docker/bin", "\(home)/.orbstack/bin"])
        self.environment = Self.environment(environment, program: program)
    }

    /// Docker's own folder on PATH too: it starts helpers from there.
    private static func environment(_ base: [String: String], program: String?) -> [String: String] {
        guard let program else { return base }
        var env = base
        env["PATH"] = [base["PATH"] ?? "/usr/bin:/bin", (program as NSString).deletingLastPathComponent].joined(separator: ":")
        return env
    }

    /// For the connection (`RemoteHost.via`): the environment that finds Docker.
    public var connectionEnvironment: [String: String] { environment }

    /// Runs its arguments in the sandbox, as `RemoteHost.via` wants it.
    public static func wayIn(_ sandbox: UUID) -> String { "exec docker exec -i \(name(sandbox)) \"$@\"" }

    /// Of its container and its volume.
    public static func name(_ sandbox: UUID) -> String { "corral-sandbox-" + sandbox.uuidString.lowercased() }

    /// Of its network, and of the helper that keeps the rules for it.
    public static func netName(_ sandbox: UUID) -> String { name(sandbox) + "-net" }

    static func short(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined() }

    // MARK: Running it

    private func run(_ args: [String], timeout: TimeInterval = 30, input: (argv: [String], environment: [String: String])? = nil,
                     with more: [String: String] = [:], onError: (@Sendable (Data) -> Void)? = nil) async throws -> Subprocess.Result {
        guard let program else { throw Failure.missing }
        let r = await Subprocess.run([program] + args, environment: environment.merging(more) { $1 }, timeout: timeout, input: input, onError: onError)
        if Task.isCancelled { throw Failure.cancelled }
        return r
    }

    @discardableResult
    private func call(_ args: [String], timeout: TimeInterval = 30) async throws -> String {
        let r = try await run(args, timeout: timeout)
        guard r.status == 0, !r.timedOut else { throw Self.failure(r) }
        return String(decoding: r.out, as: UTF8.self)
    }

    static func failure(_ r: Subprocess.Result, doing what: String = "Docker") -> Failure {
        if r.timedOut { return .failed("Docker didn't answer in time. If this happens again, restart Docker.") }
        let text = String(decoding: r.err.suffix(8 << 10), as: UTF8.self), low = text.lowercased()
        if ["cannot connect to the docker daemon", "failed to connect to the docker api", "is the docker daemon running", "error during connect"].contains(where: low.contains) { return .off }
        if ["no space left on device", "not enough space", "disk quota exceeded"].contains(where: low.contains) { return .full }
        let last = HostState.lastLine(text).map { $0.replacingOccurrences(of: "Error response from daemon: ", with: "") }
        return .failed("\(what) reports: \(Sandbox.clip(last ?? "error \(r.status)", 300))")
    }

    /// What `inspect` shows of something; nil: it isn't there.
    private func inspect(_ kind: Thing.Kind, _ name: String) async throws -> [String: Any]? {
        let r = try await run([kind.rawValue, "inspect", "--format", "{{json .}}", name])
        let gone = kind == .network ? "not found" : "no such"
        if r.status != 0, String(decoding: r.err, as: UTF8.self).lowercased().contains(gone) { return nil }
        guard r.status == 0, !r.timedOut else { throw Self.failure(r) }
        guard let found = try? JSONSerialization.jsonObject(with: r.out) as? [String: Any] else { throw Failure.failed("Docker answered something Corral doesn't understand.") }
        return found
    }

    private static func labels(_ found: [String: Any]) -> [String: String] {
        (found["Labels"] ?? (found["Config"] as? [String: Any])?["Labels"]) as? [String: String] ?? [:]
    }

    /// The same, only of Corral's own.
    private func own(_ kind: Thing.Kind, _ name: String, of sandbox: String) async throws -> [String: Any]? {
        guard let found = try await inspect(kind, name) else { return nil }
        let labels = Self.labels(found)
        guard labels[Self.label] == sandbox, labels[Self.ownerLabel] == owner else { throw Failure.foreign(name) }
        return found
    }

    // MARK: What is there

    public struct Machine: Equatable, Sendable {
        public var processors: Int
        /// Bytes.
        public var memory: Int64
    }

    /// What all sandboxes together can have: on a Mac, Docker's own Linux machine.
    public func machine() async throws -> Machine {
        let parts = try await call(["info", "--format", "{{.NCPU}} {{.MemTotal}}"]).split(whereSeparator: \.isWhitespace)
        // Without an answer from its server it prints zeros, with any status.
        guard parts.count == 2, let n = Int(parts[0]), let m = Int64(parts[1]), n > 0 else { throw Failure.off }
        return Machine(processors: n, memory: m)
    }

    /// "aarch64" or "x86_64", as Corral's servers for Linux are named.
    public func processor() async throws -> String {
        let arch = try await call(["version", "--format", "{{.Server.Arch}}"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let known = ["arm64": "aarch64", "aarch64": "aarch64", "amd64": "x86_64", "x86_64": "x86_64"][arch] else {
            throw Failure.failed("Corral has no server for Docker's processor (\(arch)).")
        }
        return known
    }

    /// Something that carries Corral's labels.
    public struct Thing: Equatable, Hashable, Sendable {
        public enum Kind: String, Sendable, CaseIterable { case container, network, volume, image }
        public var kind: Kind
        public var name: String
        /// The sandbox's ID, or `imageMark`.
        public var sandbox: String
        public var running = false
        /// The image a container was made from.
        public var image: String?

        public init(kind: Kind, name: String, sandbox: String, running: Bool = false, image: String? = nil) {
            (self.kind, self.name, self.sandbox, self.running, self.image) = (kind, name, sandbox, running, image)
        }

        public var host: UUID? { UUID(uuidString: sandbox) }
    }

    /// Everything of this Corral, containers first (they hold the rest).
    public func things() async throws -> [Thing] {
        var all: [Thing] = []
        let filter = ["--filter", "label=\(Self.ownerLabel)=\(owner)", "--filter", "label=\(Self.label)"]
        for (args, kind) in [(["container", "ls", "--all", "--format", "{{.Names}}\t{{.Label \"\(Self.label)\"}}\t{{.State}}\t{{.Label \"\(Self.imageLabel)\"}}"], Thing.Kind.container),
                             (["network", "ls", "--format", "{{.Name}}\t{{.Label \"\(Self.label)\"}}"], .network),
                             (["volume", "ls", "--format", "{{.Name}}\t{{.Label \"\(Self.label)\"}}"], .volume),
                             (["image", "ls", "--format", "{{.Repository}}:{{.Tag}}\t\(Self.imageMark)"], .image)] {
            for line in try await call(args + filter).split(separator: "\n") {
                let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard f.count >= 2, !f[1].isEmpty, !f[0].contains("<none>") else { continue }
                all.append(Thing(kind: kind, name: f[0], sandbox: f[1], running: f.count > 2 && f[2] == "running", image: f.count > 3 ? f[3] : nil))
            }
        }
        return all
    }

    /// The folders of this Mac that running sandboxes have, of each Corral here: what one was started with may not be what is
    /// chosen for it now. From Corral's own label, as Docker's programs name the paths each in their way.
    public func mounted() async throws -> [(sandbox: String, folder: SandboxSettings.Folder)] {
        let format = "{{.Names}}\t{{.Label \"\(Self.label)\"}}\t{{.Label \"\(Self.foldersLabel)\"}}"
        return try await call(["container", "ls", "--format", format, "--filter", "label=\(Self.label)"]).split(separator: "\n").flatMap { line in
            let f = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3, let folders = try? JSONDecoder().decode([SandboxSettings.Folder].self, from: Data(f[2].utf8)) else {
                throw Failure.failed("Corral can't tell which folders \(f[0]) has in Docker. Stop or remove it there, then try again.")
            }
            return folders.map { (f[1], $0) }
        }
    }

    private static func label(folders: [SandboxSettings.Folder]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(folders.filter { $0.access != .copy })).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Bytes: `memory` while it runs, `disk` of its own files. What Docker can't say is left out.
    public struct Use: Equatable, Sendable { public var memory: Int64?, disk: Int64? }

    public func use(_ sandboxes: [UUID]) async -> [UUID: Use] {
        let ids = Dictionary(sandboxes.map { (Self.name($0), $0) }, uniquingKeysWith: { a, _ in a })
        guard !ids.isEmpty else { return [:] }
        // stats takes two seconds and fails as a whole for one that isn't there.
        let running = ((try? await things()) ?? []).filter { $0.kind == .container && $0.running && ids[$0.name] != nil }.map(\.name)
        async let stats = running.isEmpty ? nil : try? call(["stats", "--no-stream", "--format", "{{.Name}}\t{{.MemUsage}}"] + running)
        async let volumes = try? call(["system", "df", "--verbose", "--format", "{{range .Volumes}}{{.Name}}\t{{.Size}}\n{{end}}"])
        var out: [UUID: Use] = [:]
        for (text, key) in [(await stats, \Use.memory), (await volumes, \Use.disk)] {
            for line in (text ?? "").split(separator: "\n") {
                let f = line.split(separator: "\t").map(String.init)
                guard f.count == 2, let id = ids[f[0]] else { continue }
                out[id, default: Use()][keyPath: key] = Self.bytes(f[1].components(separatedBy: " / ")[0])
            }
        }
        return out
    }

    /// "7.1MiB", "320.5MB", "0B".
    static func bytes(_ text: String) -> Int64? {
        guard let m = text.trimmingCharacters(in: .whitespaces).wholeMatch(of: #/([0-9.]+) ?([kKMGT]?)(i?)B/#), let n = Double(m.1) else { return nil }
        let power = ["": 0, "k": 1, "m": 2, "g": 3, "t": 4][m.2.lowercased()] ?? 0
        return Int64(n * pow(m.3.isEmpty ? 1000 : 1024, Double(power)))
    }

    // MARK: The image

    public func has(_ image: SandboxImage) async throws -> Bool { try await has(image.tag) }

    /// The helpers' image.
    public var netTag: String { SandboxNet(owner: owner).tag }
    public func hasNet() async throws -> Bool { try await has(netTag) }

    private func has(_ tag: String) async throws -> Bool { try await own(.image, tag, of: Self.imageMark) != nil }

    /// Builds `image` with Corral's server from `archive`, telling each step. Ends with the task that waits for it.
    public func build(_ image: SandboxImage, archive: URL, step: @escaping @Sendable (Int, Int) -> Void) async throws {
        try await build(image.tag, image.dockerfile, step: step) { try FileManager.default.copyItem(at: archive, to: $0.appendingPathComponent(SandboxImage.archive)) }
    }

    public func buildNet(step: @escaping @Sendable (Int, Int) -> Void) async throws {
        try await build(netTag, SandboxNet(owner: owner).dockerfile, step: step) { dir in
            for (name, text) in SandboxNet.files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        }
    }

    private func build(_ tag: String, _ dockerfile: String, step: @escaping @Sendable (Int, Int) -> Void, fill: (URL) throws -> Void) async throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent("corral-image-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        try Data(dockerfile.utf8).write(to: dir.appendingPathComponent("Dockerfile"))
        try fill(dir)
        let lines = Lines()
        let r = try await run(["build", "--label", "\(Self.label)=\(Self.imageMark)", "--label", "\(Self.ownerLabel)=\(owner)",
                               "--tag", tag, dir.path], timeout: 3600, with: ["BUILDKIT_PROGRESS": "plain"]) { data in
            for line in lines.add(data) { if let s = SandboxImage.step(line) { step(s.at, s.of) } }
        }
        guard r.status == 0, !r.timedOut else {
            // Its last lines: why it failed (the start may fill what `run` keeps).
            throw Self.failure(.init(status: r.status, err: lines.tail, timedOut: r.timedOut), doing: "Building the sandbox's image failed. Check the internet connection. Docker")
        }
    }

    /// Output as it comes, by lines.
    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var rest = "", last = Data()
        var tail: Data { lock.withLock { last } }
        func add(_ data: Data) -> [Substring] {
            lock.withLock {
                last = (last + data).suffix(8 << 10)
                let all = (rest + String(decoding: data, as: UTF8.self)).split(separator: "\n", omittingEmptySubsequences: false)
                rest = String((all.last ?? "").prefix(4096))
                return Array(all.dropLast())
            }
        }
    }

    // MARK: Its internet

    /// A network with its rules in place, for `sandbox` to join: the ID of the helper that made it. `own`: this Mac's networks
    /// with public addresses. The helper is new for each start and Docker forgets it when it ends, so a sandbox that Corral
    /// doesn't start, after a restart of Docker for example, finds no network to join and doesn't run.
    private func openNet(_ sandbox: UUID, own networks: [String]) async throws -> String {
        try await closeNet(sandbox)
        let name = Self.netName(sandbox), labels = ["--label", "\(Self.label)=\(sandbox.uuidString)", "--label", "\(Self.ownerLabel)=\(owner)"]
        try await call(["network", "create"] + labels + [name])
        do {
            let helper = try await call(["container", "run", "--detach", "--rm", "--name", name, "--hostname", "sandbox"] + labels
                + ["--label", "\(Self.foldersLabel)=[]", "--label", "\(Self.imageLabel)=\(netTag)", "--pull", "never", "--network", name]
                + SandboxNet.names.flatMap { ["--dns", $0] }
                + ["--cap-drop", "ALL", "--cap-add", "NET_ADMIN", "--security-opt", "no-new-privileges", "--read-only", "--pids-limit", "32",
                   "--memory", "64m", "--memory-swap", "64m", "--log-driver", "none", netTag, "/corral/start"] + networks, timeout: 60)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let checked = try await run(["container", "exec", helper, "/corral/check"] + networks)
            guard checked.status == 0, !checked.timedOut else { throw Failure.unblocked }
            return helper
        } catch {
            // Its own task: this one may be cancelled.
            await Task { try? await closeNet(sandbox) }.value
            throw error
        }
    }

    private func closeNet(_ sandbox: UUID) async throws {
        for kind in [Thing.Kind.container, .network] { try await remove(Thing(kind: kind, name: Self.netName(sandbox), sandbox: sandbox.uuidString)) }
    }

    /// `networks` are blocked from now on too. If that fails, the sandbox loses its network.
    public func block(_ networks: [String], for sandbox: UUID) async throws {
        guard let helper = try await own(.container, Self.netName(sandbox), of: sandbox.uuidString)?["Id"] as? String else { return }
        let r = try await run(["container", "exec", helper, "/corral/block"] + networks)
        if r.status != 0 || r.timedOut { try await closeNet(sandbox) }
    }

    // MARK: A sandbox

    /// The CLI hands on the user's proxies, with their logins. They are for this Mac, and in its network.
    private static let noProxies = ["HTTP_PROXY", "HTTPS_PROXY", "FTP_PROXY", "ALL_PROXY", "NO_PROXY"].flatMap { ["--env", $0 + "=", "--env", $0.lowercased() + "="] }

    /// How its container is made, without its image: no rights, nothing of the Mac but the folders chosen. `helper`: whose
    /// network it joins (`openNet`), and has the name of.
    static func arguments(_ sandbox: UUID, _ s: SandboxSettings, owner: String, processors: Int = .max, helper: String = "") -> [String] {
        let home = SandboxImage.home, user = "\(SandboxImage.uid):\(SandboxImage.uid)"
        let network = switch s.internet {
        case .everything: ["--network", "container:\(helper)"]
        case .none: ["--network", "none", "--hostname", "sandbox"]
        }
        var a = ["--name", name(sandbox)] + network + noProxies + ["--label", "\(label)=\(sandbox.uuidString)", "--label", "\(ownerLabel)=\(owner)",
                 "--label", "\(agentsLabel)=\(s.agents.map(\.rawValue).joined(separator: ","))",
                 "--label", "\(foldersLabel)=\(label(folders: s.folders))", "--pull", "never", "--init", "--restart", "no", "--log-driver", "none", "--user", user, "--cap-drop", "ALL",
                 "--security-opt", "no-new-privileges", "--read-only", "--ipc", "private",
                 // `exec`, which Docker leaves out: compilers and installers run programs there, as they can in the home folder.
                 "--tmpfs", "/tmp:rw,exec,nosuid,nodev,size=\(s.memory == 0 ? 1024 : max(64, s.memory / 4))m", "--tmpfs", "/run:rw,nosuid,nodev,noexec,size=16m",
                 "--pids-limit", String(s.processes)]
        // The same for both: no swap on top.
        if s.memory > 0 { a += ["--memory", "\(s.memory)m", "--memory-swap", "\(s.memory)m"] }
        if s.processors > 0 { a += ["--cpus", String(min(s.processors, processors))] }
        a += ["--mount", mount(["type=volume", "source=\(name(sandbox))", "target=\(home)"])]
        for (folder, name) in s.places where folder.access != .copy {
            a += ["--mount", mount(["type=bind", "source=\(folder.path)", "target=\(folders)/\(name)"] + (folder.access == .read ? ["readonly"] : []))]
        }
        return a
    }

    /// Docker reads these as a line of CSV: a comma or quote in a path stays part of it.
    static func mount(_ fields: [String]) -> String {
        fields.map { $0.contains(where: { ",\"\n\r".contains($0) }) ? "\"" + $0.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : $0 }.joined(separator: ",")
    }

    private static func spec(_ sandbox: UUID, _ s: SandboxSettings, owner: String) -> String {
        short(arguments(sandbox, s, owner: owner).joined(separator: "\n"))
    }

    public struct State: Equatable, Sendable {
        public var running: Bool
        /// It runs with other limits, folders or another image than chosen now.
        public var outdated: Bool
        /// It was ended for using more memory than it may.
        public var outOfMemory = false
        /// It runs without the network it should have: its helper is gone.
        public var cut = false
        public var image: String?
    }

    /// nil: it has no container (yet).
    public func state(_ sandbox: UUID, _ s: SandboxSettings, image: SandboxImage?) async throws -> State? {
        guard let found = try await own(.container, Self.name(sandbox), of: sandbox.uuidString) else { return nil }
        var now = state(found, sandbox, s, image)
        if now.running, let joined = (found["HostConfig"] as? [String: Any])?["NetworkMode"] as? String, joined.hasPrefix("container:") {
            let helper = try await own(.container, Self.netName(sandbox), of: sandbox.uuidString)
            now.cut = helper.map { joined != "container:\($0["Id"] as? String ?? "")" || ($0["State"] as? [String: Any])?["Running"] as? Bool != true } ?? true
        }
        return now
    }

    private func state(_ found: [String: Any], _ sandbox: UUID, _ s: SandboxSettings, _ image: SandboxImage?) -> State {
        let labels = Self.labels(found), now = found["State"] as? [String: Any]
        return State(running: now?["Running"] as? Bool == true,
                     outdated: labels[Self.specLabel] != Self.spec(sandbox, s, owner: owner) || image.map { labels[Self.imageLabel] != $0.tag } ?? false,
                     outOfMemory: now?["OOMKilled"] as? Bool == true, image: labels[Self.imageLabel])
    }

    /// Runs it, in a container made anew: its files are in its volume. With `image` if it is built, else with the one it had,
    /// if that has all agents. nil: something has to be built. One that runs stays as it is. `own`: as in `openNet`.
    public func start(_ sandbox: UUID, _ s: SandboxSettings, image: SandboxImage, own networks: [String] = []) async throws -> State? {
        let name = Self.name(sandbox), found = try await own(.container, name, of: sandbox.uuidString)
        let labels = found.map(Self.labels) ?? [:]
        if let now = found.map({ state($0, sandbox, s, image) }), now.running { return now }
        if s.internet != .none, try await !hasNet() { return nil }
        var tag = image.tag
        if try await !has(tag) {
            let had = Set((labels[Self.agentsLabel] ?? "").split(separator: ",").map(String.init))
            guard let old = labels[Self.imageLabel], had.isSuperset(of: s.agents.map(\.rawValue)), try await has(old) else { return nil }
            tag = old
        }
        if try await own(.volume, name, of: sandbox.uuidString) == nil {
            try await call(["volume", "create", "--label", "\(Self.label)=\(sandbox.uuidString)", "--label", "\(Self.ownerLabel)=\(owner)", name])
        }
        // More processors than there are: Docker refuses.
        let most = s.processors > 0 ? try await machine().processors : .max
        let helper = s.internet == .none ? "" : try await openNet(sandbox, own: networks)
        do {
            if let id = found?["Id"] as? String { try await call(["container", "rm", id], timeout: 60) }
            let made = try await call(["container", "create"] + Self.arguments(sandbox, s, owner: owner, processors: most, helper: helper)
                + ["--label", "\(Self.specLabel)=\(Self.spec(sandbox, s, owner: owner))", "--label", "\(Self.imageLabel)=\(tag)", tag], timeout: 60)
            try await call(["container", "start", made.trimmingCharacters(in: .whitespacesAndNewlines)], timeout: 60)
        } catch {
            await Task { try? await closeNet(sandbox) }.value
            throw error
        }
        return State(running: true, outdated: tag != image.tag, image: tag)
    }

    /// Also one in which nothing answers: Docker ends it from outside.
    public func stop(_ sandbox: UUID) async throws {
        if let id = try await own(.container, Self.name(sandbox), of: sandbox.uuidString)?["Id"] as? String {
            try await call(["container", "stop", "--time", "3", id], timeout: 60)
        }
        try await closeNet(sandbox)
    }

    /// Removes it, if it is Corral's. An image that something uses stays.
    public func remove(_ thing: Thing) async throws {
        guard let found = try await own(thing.kind, thing.name, of: thing.sandbox) else { return }
        switch thing.kind {
        case .container:
            guard let id = found["Id"] as? String else { return }
            try await call(["container", "rm", "--force", id], timeout: 60)
        case .network: try await call(["network", "rm", thing.name], timeout: 60)
        case .volume: try await call(["volume", "rm", thing.name], timeout: 60)
        case .image: try await call(["image", "rm", thing.name], timeout: 60)
        }
    }

    /// Its container, its network and its files.
    public func remove(_ sandbox: UUID) async throws {
        try await remove(Thing(kind: .container, name: Self.name(sandbox), sandbox: sandbox.uuidString))
        try await closeNet(sandbox)
        try await remove(Thing(kind: .volume, name: Self.name(sandbox), sandbox: sandbox.uuidString))
    }

    /// Copies a folder of this Mac into the home of a running sandbox, unless something of that name is there.
    public func copy(_ folder: String, to name: String, in sandbox: UUID) async throws {
        guard let id = try await own(.container, Self.name(sandbox), of: sandbox.uuidString)?["Id"] as? String else { return }
        let target = "\(SandboxImage.home)/\(name)"
        let there = try await run(["container", "exec", id, "test", "-e", target])
        if there.status == 0 { return }
        // As the installer packs: without what only macOS knows.
        let pack = ["/usr/bin/tar", "-c", "--no-xattrs", "--no-mac-metadata", "--no-fflags", "--no-acls", "-f", "-", "-C", folder, "."]
        // Beside it first: one that was cut short isn't taken for the whole.
        let script = "rm -rf \"$1.part\" && mkdir \"$1.part\" && tar -xf - -C \"$1.part\" && mv \"$1.part\" \"$1\""
        let r = try await run(["container", "exec", "-i", id, "sh", "-c", script, "sh", target], timeout: 3600,
                              input: (pack, environment.merging(["COPYFILE_DISABLE": "1"]) { $1 }))
        guard r.status == 0, !r.timedOut else { throw Self.failure(r, doing: "Copying “\(name)” failed. Docker") }
    }
}
#endif
