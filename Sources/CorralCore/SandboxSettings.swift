import Foundation

/// What the user chose for a sandbox that Corral makes itself (Settings › Servers).
public struct SandboxSettings: Codable, Equatable, Sendable {
    /// `session`: removed `expiry` after its last session closed.
    public enum Keep: String, Codable, Sendable { case lasting, session }

    /// `everything`: but never this Mac, its networks or Tailscale (`SandboxNet`).
    public enum Internet: String, Codable, Sendable { case everything, none }

    /// A folder of this Mac. `copy`: copied in once, this Mac's stays as it is.
    public struct Folder: Codable, Equatable, Sendable {
        public enum Access: String, Codable, CaseIterable, Sendable { case copy, read, write }
        /// With its links followed when it was chosen (`SandboxFolders.choose`): it is used only while it still leads there.
        public var path: String
        public var access: Access

        public init(path: String, access: Access) {
            self.path = path
            self.access = access
        }
    }

    public var keep = Keep.lasting
    /// Installed in it, in the order of `AgentKind`.
    public var agents: [AgentKind] = []
    public var folders: [Folder] = []
    public var internet = Internet.everything
    /// Megabytes; 0: no limit.
    public var memory = Self.standardMemory
    /// 0: no limit.
    public var processors = 2
    /// Always a limit: a program that takes them all locks Corral out.
    public var processes = 256
    /// When its last session closed (`Keep.session`).
    public var closedAt: Date?

    public static let expiry: TimeInterval = 7 * 86400
    public static let standardMemory = 2048, leastMemory = 256, leastProcesses = 64, mostProcesses = 32768

    public init(agents: [AgentKind] = []) { self.agents = Self.ordered(agents) }

    /// For choices that can't be read at all.
    static var unread: SandboxSettings {
        var s = SandboxSettings()
        s.internet = .none
        return s
    }

    public static func ordered(_ agents: [AgentKind]) -> [AgentKind] { AgentKind.allCases.filter { $0 != .shell && agents.contains($0) } }

    private enum CodingKeys: String, CodingKey { case keep, agents, folders, internet, memory, processors, processes, closedAt }

    /// What this version can't read gets the default, and for the internet the narrow choice.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ standard: T) -> T { (try? c.decode(T.self, forKey: key)) ?? standard }
        keep = read(.keep, .lasting)
        agents = Self.ordered(read(.agents, [String]()).compactMap(AgentKind.init(rawValue:)))
        folders = read(.folders, [Kept<Folder>]()).compactMap(\.value)
        internet = c.contains(.internet) ? read(.internet, .none) : .everything
        let (m, p, n) = (read(.memory, Self.standardMemory), read(.processors, 2), read(.processes, 256))
        memory = m == 0 ? 0 : max(m, Self.leastMemory)
        processors = max(p, 0)
        processes = min(max(n, Self.leastProcesses), Self.mostProcesses)
        closedAt = try? c.decode(Date.self, forKey: .closedAt)
    }

    /// Each folder's name in the sandbox: its own, told apart where two have the same.
    public var places: [(folder: Folder, name: String)] {
        // `~/Mac` leads to the folders of the Mac.
        var taken: Set<String> = ["mac"]
        return folders.map { f in
            let own = String((f.path as NSString).lastPathComponent.drop { $0 == "." }), base = own.isEmpty || own == "/" ? "folder" : own
            var name = base, n = 2
            while !taken.insert(name.lowercased()).inserted { (name, n) = ("\(base)-\(n)", n + 1) }
            return (f, name)
        }
    }
}

#if os(macOS)
/// Which folders of this Mac a sandbox may get.
public enum SandboxFolders {
    /// Where programs keep logins, wherever such a folder is.
    private static let logins: Set<String> = [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".claude", ".codex", ".pi", ".config", ".password-store"]
    private static let system = ["/system", "/library", "/usr", "/bin", "/sbin", "/dev", "/cores", "/private/etc", "/private/var/db",
                                 "/private/var/root", "/private/var/run", "/private/var/vm"]

    /// A folder that a sandbox has. `who`: whose it is, as in "which <who> can change".
    public struct Given: Equatable, Sendable {
        public var folder: SandboxSettings.Folder
        public var who: String

        public init(_ folder: SandboxSettings.Folder, who: String) {
            self.folder = folder
            self.who = who
        }
    }

    public struct Refusal: Error, Equatable { public let why: String }

    /// The folder picked at `path` as it is kept, or why it can't be used. `beside`: what sandboxes have already.
    public static func choose(_ path: String, access: SandboxSettings.Folder.Access, home: String, own: [String], beside: [Given]) -> Result<SandboxSettings.Folder, Refusal> {
        let folder = SandboxSettings.Folder(path: Beneath.real(path) ?? path, access: access)
        let way = way(path).map(key)
        for g in beside where g.folder.access == .write && !within(key(folder.path), key(g.folder.path)) {
            if way.contains(where: { within($0, key(g.folder.path)) }) {
                return .failure(Refusal(why: "\(quoted(path)) leads through “\(short(g.folder.path, home))”, which \(g.who) can change. Choose the folder itself."))
            }
        }
        return problem(folder, home: home, own: own, beside: beside).map { .failure(Refusal(why: $0)) } ?? .success(folder)
    }

    /// Why `folder` can't be used (any more); nil: it can. Asked when it is chosen and before each start.
    /// `own`: Corral's and the agents' folders.
    public static func problem(_ folder: SandboxSettings.Folder, home: String, own: [String], beside: [Given]) -> String? {
        refused(folder.path, home: home, own: own) ?? conflict(folder, beside, home: home)
    }

    /// Why a sandbox can't have `folder` while others, or itself, have `beside`. Nothing may change what is above or below a
    /// folder in use. The very same one can be shared, as a sandbox can't replace it, only change what is in it: but not
    /// while it is copied.
    public static func conflict(_ folder: SandboxSettings.Folder, _ beside: [Given], home: String) -> String? {
        let name = quoted(folder.path), path = key(folder.path)
        for g in beside {
            let other = "“\(short(g.folder.path, home))”", writes = (folder.access == .write, g.folder.access == .write)
            if path == key(g.folder.path) {
                if folder.access == .copy, writes.1 { return "\(name) can't be copied in, because \(g.who) can change it. Make it read only there, or choose another folder." }
                if writes.0, g.folder.access == .copy { return "\(name) can't be changed here, because \(g.who) gets a copy of it. Make it read only, or choose another folder." }
                continue
            }
            let inside = within(path, key(g.folder.path)), lies = "\(name) \(inside ? "lies in" : "holds") \(other)"
            guard inside || within(key(g.folder.path), path) else { continue }
            if writes.1 { return "\(lies), which \(g.who) can change. Choose another folder, or make \(other) read only there." }
            if writes.0 { return "\(lies), which \(g.who) uses. Make \(name) read only, or choose another folder." }
        }
        return nil
    }

    private static func quoted(_ path: String) -> String { "“\((path as NSString).lastPathComponent)”" }
    private static func short(_ path: String, _ home: String) -> String {
        within(key(path), key(home)) ? "~" + path.dropFirst(home.count) : path
    }
    /// As the disk compares them.
    private static func key(_ path: String) -> String { path.lowercased().precomposedStringWithCanonicalMapping }
    /// By bytes, as `parts`: an accent at the start of a name makes one character with the slash before it.
    private static func within(_ a: String, _ b: String) -> Bool { a == b || a.utf8.starts(with: (b == "/" ? b : b + "/").utf8) }
    private static func parts(_ path: String) -> [String] { path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) } }

    /// Each place that `path` leads through, its links followed one at a time.
    static func way(_ path: String) -> [String] {
        var rest = parts(path)[...], at: [String] = [], places: [String] = [], links = 0
        while let part = rest.popFirst() {
            if part == "." { continue }
            if part == ".." { _ = at.popLast(); continue }
            let next = "/" + (at + [part]).joined(separator: "/")
            places.append(next)
            guard let to = try? FileManager.default.destinationOfSymbolicLink(atPath: next) else { at.append(part); continue }
            links += 1
            // As many as macOS follows.
            guard links <= 32 else { break }
            if to.utf8.first == UInt8(ascii: "/") { at = [] }
            rest = (parts(to) + rest)[...]
        }
        return places
    }

    private static func refused(_ path: String, home: String, own: [String]) -> String? {
        let name = quoted(path)
        var info = stat()
        guard let real = Beneath.real(path), stat(real, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return "\(name) isn't there, or Corral can't read it." }
        guard real == path else { return "\(name) isn't the folder you chose any more: it leads somewhere else now. Check it, then remove it under Edit and add it again." }
        guard !real.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return "\(name) has a name that Docker can't use." }
        let p = key(real), h = key(Beneath.real(home) ?? home)
        if within(h, p) { return "\(name) holds your whole home folder, with your logins. Choose a project in it." }
        if within(p, h), let first = parts(p).dropFirst(parts(h).count).first, first.hasPrefix(".") || first == "library" {
            return "\(name) is where programs keep logins and settings. Choose another folder."
        }
        if parts(p).contains(where: logins.contains) { return "\(name) is where programs keep logins. Choose another folder." }
        for o in own.map({ key(Beneath.real($0) ?? $0) }) where within(p, o) || within(o, p) {
            return "\(name) holds data of Corral or your agents. Choose another folder."
        }
        if system.contains(where: { within(p, $0) || within($0, p) }) { return "\(name) belongs to macOS. Choose another folder." }
        let parts = parts(p)
        if parts.first == "users", parts.count == 1 || parts[1] != "shared" && !within(p, h) { return "\(name) belongs to someone else on this Mac. Choose another folder." }
        return nil
    }
}
#endif
