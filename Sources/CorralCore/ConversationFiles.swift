import Foundation

/// An agent's conversation as a file that goes along when a bot moves: read in parts where it ran, written
/// in parts where it runs next, for the folder it works in there. Claude and PI only: Codex and OpenCode
/// have no file that another machine can resume for sure.
public struct ConversationFiles: Sendable {
    public static let part = 512 << 10
    /// Past this the bot goes on from the chat instead.
    public static let maxSize: Int64 = 64 << 20
    public var roots: Conversation.Roots
    /// Where a file goes that a newer one replaces.
    public var aside: URL

    public init(roots: Conversation.Roots, aside: URL) {
        self.roots = roots
        self.aside = aside
    }

    public static func travels(_ agent: AgentKind) -> Bool { agent == .claude || agent == .pi }

    public struct Part: Sendable {
        public var data: Data
        public var size: Int64
        public var name: String

        public init(data: Data, size: Int64, name: String) {
            self.data = data
            self.size = size
            self.name = name
        }
    }

    public func read(_ agent: AgentKind, id: String, offset: Int64) -> Part? {
        guard Self.travels(agent), offset >= 0, let place = Conversation.locate(agent: agent.rawValue, path: nil, id: id, roots: roots) else { return nil }
        return Beneath.open(root: place.root, parts: place.parts) { _, name, fd, st in
            guard st.st_mode & S_IFMT == S_IFREG, Int64(st.st_size) <= Self.maxSize else { return nil }
            return Beneath.read(fd, count: Self.part, at: offset).map { Part(data: $0, size: Int64(st.st_size), name: name) }
        }
    }

    public struct Refused: LocalizedError {
        public var errorDescription: String?
        init(_ why: String) { errorDescription = why }
    }

    /// Adds a part (offset 0 starts over); after the last one the conversation is in place, and its id there
    /// comes back: PI's is the file.
    public func write(_ agent: AgentKind, name: String, cwd: String, offset: Int64, data: Data, last: Bool) throws -> String? {
        guard let folder = Self.folder(agent, cwd: PiPaths.canonical(cwd)), let root = agent == .claude ? roots.claude : agent == .pi ? roots.pi : nil,
              name.hasSuffix(".jsonl"), !name.hasPrefix("."), !name.contains("/"), !name.contains("\0"), name.utf8.count < 200,
              agent != .claude || UUID(uuidString: String(name.dropLast(6))) != nil else { throw Refused("bad conversation") }
        let fm = FileManager.default
        let dir = URL(fileURLWithPath: root).appendingPathComponent(folder, isDirectory: true)
        let staged = dir.appendingPathComponent(".corral-\(name).part"), file = dir.appendingPathComponent(name)
        if offset == 0 {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.removeItem(at: staged)
            guard fm.createFile(atPath: staged.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw Refused("couldn't write the conversation") }
        }
        do {
            let h = try FileHandle(forWritingTo: staged)
            defer { try? h.close() }
            guard Int64(try h.seekToEnd()) == offset, offset + Int64(data.count) <= Self.maxSize else { throw Refused("parts out of order") }
            try h.write(contentsOf: data)
        }
        guard last else { return nil }
        if agent == .pi { try Self.move(piHeaderOf: staged, to: PiPaths.canonical(cwd)) }
        if fm.fileExists(atPath: file.path) {
            // It ran here before.
            try fm.createDirectory(at: aside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.moveItem(at: file, to: aside.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4))-\(name)"))
        }
        try fm.moveItem(at: staged, to: file)
        return agent == .pi ? PiPaths.canonical(file.path) : String(name.dropLast(6))
    }

    /// The agent's name for its folder of conversations held in `cwd`; nil where that can't be told.
    static func folder(_ agent: AgentKind, cwd: String) -> String? {
        switch agent {
        case .claude:
            // Per UTF-16 unit, as Claude's own replace. Longer ones get a hash of its making.
            let units = cwd.utf16.map { u in
                (48...57).contains(u) || (65...90).contains(u) || (97...122).contains(u) ? Character(UnicodeScalar(UInt8(u))) : "-"
            }
            return units.isEmpty || units.count > 200 ? nil : String(units)
        case .pi:
            return "--" + String(cwd.drop { $0 == "/" }.map { $0 == "/" || $0 == ":" || $0 == "\\" ? "-" : $0 }) + "--"
        default: return nil
        }
    }

    /// PI works in the folder its file names.
    private static func move(piHeaderOf file: URL, to cwd: String) throws {
        let all = try Data(contentsOf: file)
        guard let end = all.firstIndex(of: 0x0A),
              var header = try? JSONSerialization.jsonObject(with: all[..<end]) as? [String: Any], header["type"] as? String == "session" else {
            throw Refused("not a PI conversation")
        }
        header["cwd"] = cwd
        var out = try JSONSerialization.data(withJSONObject: header, options: [.withoutEscapingSlashes])
        out.append(all[end...])
        try out.write(to: file)
    }

    // MARK: Wire (the `conversation` part of a `bot-home` request)

    /// `data` in it: a part to write, else a part is asked for.
    func reply(_ m: [String: Any]) throws -> [String: Any] {
        guard let agent = (m["agent"] as? String).flatMap(AgentKind.init(rawValue:)), let offset = (m["offset"] as? NSNumber)?.int64Value else {
            throw Refused("bad conversation request")
        }
        if let text = m["data"] as? String {
            guard let data = Data(base64Encoded: text), data.count <= Self.part else { throw Refused("bad conversation data") }
            let id = try write(agent, name: m["name"] as? String ?? "", cwd: m["cwd"] as? String ?? "", offset: offset, data: data, last: m["last"] as? Bool == true)
            return id.map { ["conversation": $0] } ?? [:]
        }
        guard let part = read(agent, id: m["id"] as? String ?? "", offset: offset) else { throw Refused("no such conversation") }
        return ["data": part.data.base64EncodedString(), "size": part.size, "name": part.name]
    }
}
