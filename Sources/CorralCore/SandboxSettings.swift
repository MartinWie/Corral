import Foundation

/// What the user chose for a sandbox that Corral makes itself (Settings › Servers).
public struct SandboxSettings: Codable, Equatable, Sendable {
    /// `session`: removed `expiry` after its last session closed.
    public enum Keep: String, Codable, Sendable { case lasting, session }

    /// A folder of this Mac. `copy`: copied in once, this Mac's stays as it is.
    public struct Folder: Codable, Equatable, Sendable {
        public enum Access: String, Codable, CaseIterable, Sendable { case copy, read, write }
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
    /// Megabytes; 0: no limit.
    public var memory = 1024
    /// 0: no limit.
    public var processors = 2
    /// Always a limit: a program that takes them all locks Corral out.
    public var processes = 256
    /// When its last session closed (`Keep.session`).
    public var closedAt: Date?

    public static let expiry: TimeInterval = 7 * 86400
    public static let leastMemory = 256, leastProcesses = 64, mostProcesses = 32768

    public init(agents: [AgentKind] = []) { self.agents = Self.ordered(agents) }

    public static func ordered(_ agents: [AgentKind]) -> [AgentKind] { AgentKind.allCases.filter { $0 != .shell && agents.contains($0) } }

    private enum CodingKeys: String, CodingKey { case keep, agents, folders, memory, processors, processes, closedAt }

    /// What this version can't read gets the default, which is the narrow one.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, _ standard: T) -> T { (try? c.decode(T.self, forKey: key)) ?? standard }
        keep = read(.keep, .lasting)
        agents = Self.ordered(read(.agents, [String]()).compactMap(AgentKind.init(rawValue:)))
        folders = read(.folders, [Kept<Folder>]()).compactMap(\.value)
        let (m, p, n) = (read(.memory, 1024), read(.processors, 2), read(.processes, 256))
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

    /// Why `path` can't be used; nil: it can. Asked when it is chosen and before each start: a link may lead elsewhere by then.
    /// `own`: Corral's and the agents' folders.
    public static func problem(_ path: String, home: String, own: [String]) -> String? {
        let name = "“\((path as NSString).lastPathComponent)”"
        var info = stat()
        guard let real = Beneath.real(path), stat(real, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return "\(name) isn't there, or Corral can't read it." }
        guard !real.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else { return "\(name) has a name that Docker can't use." }
        // As the disk compares them.
        let p = real.lowercased(), h = (Beneath.real(home) ?? home).lowercased()
        func within(_ a: String, _ b: String) -> Bool { a == b || a.hasPrefix(b.hasSuffix("/") ? b : b + "/") }
        if within(h, p) { return "\(name) holds your whole home folder, with your logins. Choose a project in it." }
        if within(p, h), let first = p.dropFirst(h.count + 1).split(separator: "/").first, first.hasPrefix(".") || first == "library" {
            return "\(name) is where programs keep logins and settings. Choose another folder."
        }
        if p.split(separator: "/").contains(where: { logins.contains(String($0)) }) { return "\(name) is where programs keep logins. Choose another folder." }
        for o in own.map({ (Beneath.real($0) ?? $0).lowercased() }) where within(p, o) || within(o, p) {
            return "\(name) holds data of Corral or your agents. Choose another folder."
        }
        if system.contains(where: { within(p, $0) || within($0, p) }) { return "\(name) belongs to macOS. Choose another folder." }
        let parts = p.split(separator: "/")
        if parts.first == "users", parts.count == 1 || parts[1] != "shared" && !within(p, h) { return "\(name) belongs to someone else on this Mac. Choose another folder." }
        return nil
    }
}
#endif
