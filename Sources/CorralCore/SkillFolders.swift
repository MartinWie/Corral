import Foundation

/// The agents' skills on one machine (`<skills>/<name>/SKILL.md`), as Settings › Skills shows and changes
/// them, here and on a host through its server. A skill turned off moves to Corral's own folder
/// (`off/<agent>/<name>`), so nothing is deleted; turned on it moves back.
public struct SkillFolders: Sendable {
    public static let agents = ["claude", "opencode", "pi", "codex"]
    /// What one skill may hold (fonts and examples make some several MB).
    public static let maxBytes = 32 << 20
    /// What a copy to a server may hold: one wire frame (`ServerWire.maxFrame`) after base64 and JSON.
    public static let maxWireBytes = 2_900_000
    public static let maxFiles = 500
    /// Kept in a skill Corral installed from a source: where it came from and which version.
    public static let markerFile = ".corral-skill.json"

    public var home: String
    /// Claude's config folder (CLAUDE_CONFIG_DIR, else ~/.claude).
    public var claude: String
    public var pi: String
    public var codex: String
    public var off: String

    public init(home: String, claude: String? = nil, pi: String? = nil, codex: String? = nil, off: String) {
        self.home = home
        self.claude = claude ?? home + "/.claude"
        self.pi = pi ?? home + "/.pi/agent"
        self.codex = codex ?? home + "/.codex"
        self.off = off
    }

    public static func standard(_ environment: [String: String] = ProcessInfo.processInfo.environment,
                                support: URL = CorralPaths.support) -> SkillFolders {
        let home = Integrations.hostHome(environment)
        let claude = ClaudePaths.config(home) { environment[$0] }
        let codex = CodexPaths.home(home) { environment[$0] }
        let pi = PiPaths.agent(home: home) { environment[$0] }
        return SkillFolders(home: home.path, claude: claude.path, pi: pi.path, codex: codex.path,
                            off: support.appendingPathComponent("skills-off").path)
    }

    /// The agent's config folder: it has run here.
    public func config(_ agent: String) -> String? {
        switch agent {
        case "claude": return claude
        case "opencode": return home + "/.config/opencode"
        case "codex": return codex
        case "pi": return pi
        default: return nil
        }
    }

    public func root(_ agent: String) -> String? {
        if agent == "codex" { return home + "/.agents/skills" }
        return config(agent).map { $0 + "/skills" }
    }

    public func present(_ agent: String) -> Bool {
        var isDir: ObjCBool = false
        return config(agent).map { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue } ?? false
    }

    public struct Skill: Equatable, Sendable {
        public var agent: String
        public var name: String
        public var description: String
        public var enabled: Bool
        /// From `markerFile`: the source's id and version.
        public var source: String?
        public var version: String?
        /// Corral's own (`AgentSkill`).
        public var corral: Bool
        /// Holds something besides text (scripts the agent may run).
        public var scripts: Bool

        public var wire: [String: Any] {
            var w: [String: Any] = ["agent": agent, "name": name, "description": description, "enabled": enabled,
                                    "corral": corral, "scripts": scripts]
            if let source { w["source"] = source }
            if let version { w["version"] = version }
            return w
        }

        public init(agent: String, name: String, description: String, enabled: Bool, source: String? = nil,
                    version: String? = nil, corral: Bool = false, scripts: Bool = false) {
            self.agent = agent
            self.name = name
            self.description = description
            self.enabled = enabled
            self.source = source
            self.version = version
            self.corral = corral
            self.scripts = scripts
        }

        public init?(wire: [String: Any]) {
            guard let agent = wire["agent"] as? String, let name = wire["name"] as? String else { return nil }
            self.init(agent: agent, name: name, description: wire["description"] as? String ?? "",
                      enabled: wire["enabled"] as? Bool ?? false, source: wire["source"] as? String,
                      version: wire["version"] as? String, corral: wire["corral"] as? Bool ?? false,
                      scripts: wire["scripts"] as? Bool ?? false)
        }
    }

    /// One file of a skill, its path inside the skill's folder.
    public struct File: Equatable, Sendable {
        public var path: String
        public var data: Data
        public var executable: Bool

        public init(path: String, data: Data, executable: Bool = false) {
            self.path = path
            self.data = data
            self.executable = executable
        }

        public var wire: [String: Any] { ["path": path, "data": data.base64EncodedString(), "executable": executable] }

        public init?(wire: [String: Any]) {
            guard let path = wire["path"] as? String, let b64 = wire["data"] as? String, let data = Data(base64Encoded: b64) else { return nil }
            self.init(path: path, data: data, executable: wire["executable"] as? Bool ?? false)
        }
    }

    public struct Failure: LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// A folder name: one plain component.
    public static func isName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\0")
    }

    /// A path inside a skill: relative, no `..`.
    public static func isInside(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return !path.isEmpty && path.utf8.count < 1024 && !path.hasPrefix("/")
            && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
    }

    private func folder(_ agent: String, enabled: Bool) -> String? {
        enabled ? root(agent) : (config(agent) != nil ? off + "/" + agent : nil)
    }

    /// Every skill of every agent here, on and off (on wins when both have one of a name).
    public func list() -> [Skill] {
        var out: [Skill] = []
        for agent in Self.agents {
            var seen: Set<String> = []
            for enabled in [true, false] {
                guard let dir = folder(agent, enabled: enabled) else { continue }
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted()
                for name in names where Self.isName(name) && !seen.contains(name) {
                    guard let skill = read(agent: agent, name: name, at: dir + "/" + name, enabled: enabled) else { continue }
                    seen.insert(name)
                    out.append(skill)
                }
            }
        }
        return out
    }

    /// Whether a SKILL.md's frontmatter sets `allowed-tools` or `hooks`.
    public static func grants(_ text: String) -> Bool {
        // Per scalar: "\r\n" is one Character, and a BOM may lead.
        let lines = text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String(String.UnicodeScalarView($0)).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}\r")) }
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return false }
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { return false }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if key == "allowed-tools" || key == "hooks" { return true }
        }
        return false
    }

    private func read(agent: String, name: String, at path: String, enabled: Bool) -> Skill? {
        guard let text = try? String(contentsOfFile: path + "/SKILL.md", encoding: .utf8) else { return nil }
        let meta = Self.frontmatter(text)
        let marker = (try? Data(contentsOf: URL(fileURLWithPath: path + "/" + Self.markerFile)))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let files = (FileManager.default.enumerator(atPath: path)?.allObjects as? [String]) ?? []
        let scripts = files.prefix(Self.maxFiles).contains { f in
            !f.hasSuffix(".md") && f != Self.markerFile && !Self.isDirectory(path + "/" + f)
        } || Self.grants(text)
        return Skill(agent: agent, name: name, description: meta["description"] ?? "", enabled: enabled,
                     source: marker?["source"] as? String, version: marker?["version"] as? String,
                     corral: text.contains(AgentSkill.marker), scripts: scripts)
    }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    /// `name:` and `description:` from a SKILL.md's leading `---` block (one-line values).
    public static func frontmatter(_ text: String) -> [String: String] {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "---" else { return [:] }
        var out: [String: String] = [:]
        for line in lines.dropFirst() {
            if line == "---" { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q { value = String(value.dropFirst().dropLast()) }
            if ["name", "description"].contains(key), !value.isEmpty, value != ">", value != "|" { out[key] = value }
        }
        return out
    }

    /// Moves a skill between the agent's folder and Corral's (a link goes as an absolute one, so it
    /// still leads to its skill from the other folder).
    public func set(agent: String, name: String, enabled: Bool) throws {
        guard Self.isName(name), present(agent), let to = folder(agent, enabled: enabled), let from = folder(agent, enabled: !enabled) else {
            throw Failure("No skill \(name) for \(agent).")
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: from + "/" + name + "/SKILL.md") || isLink(from + "/" + name) else {
            if fm.fileExists(atPath: to + "/" + name) { return }
            throw Failure("No skill \(name) for \(agent).")
        }
        guard !fm.fileExists(atPath: to + "/" + name) else { throw Failure("\(name) is already in \(to).") }
        try fm.createDirectory(atPath: to, withIntermediateDirectories: true)
        if isLink(from + "/" + name) {
            let target = URL(fileURLWithPath: from + "/" + name).resolvingSymlinksInPath().path
            try fm.createSymbolicLink(atPath: to + "/" + name, withDestinationPath: target)
            try fm.removeItem(atPath: from + "/" + name)
        } else {
            try fm.moveItem(atPath: from + "/" + name, toPath: to + "/" + name)
        }
    }

    /// Installed by Corral (a source's, a copy, or its own): what `put` may replace.
    public func isCorrals(_ path: String) -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: path + "/" + Self.markerFile) { return true }
        return (try? String(contentsOfFile: path + "/SKILL.md", encoding: .utf8))?.contains(AgentSkill.marker) == true
    }

    /// Reuse a disabled copy before updating it. A second copy would block the next toggle off.
    @discardableResult
    public func installCorralSkill(for target: AgentSkill.Target, executable: URL? = CommandLineLink.executable) throws -> URL {
        let agent = target.rawValue
        guard let active = root(agent), let disabled = folder(agent, enabled: false) else {
            throw Failure("No skills folder for \(target.title).")
        }
        let path = disabled + "/" + AgentSkill.name
        if FileManager.default.fileExists(atPath: path) || isLink(path) {
            guard !isLink(path), AgentSkill.isOurs(URL(fileURLWithPath: path + "/SKILL.md")) else {
                throw Failure("Another disabled skill named corral already exists for \(target.title).")
            }
            try set(agent: agent, name: AgentSkill.name, enabled: true)
        }
        return try AgentSkill.install(into: URL(fileURLWithPath: active), home: URL(fileURLWithPath: home), executable: executable)
    }

    private func isLink(_ path: String) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    /// Writes a skill whole, on or off, replacing one of that name only when Corral installed it: the
    /// user's own skill of the same name is never overwritten.
    public func put(agent: String, name: String, files: [File], enabled: Bool) throws {
        guard Self.isName(name), let dir = folder(agent, enabled: enabled), let other = folder(agent, enabled: !enabled) else {
            throw Failure("Not a skill name: \(name)")
        }
        guard present(agent) else { throw Failure("\(agent) hasn't run here.") }
        guard files.contains(where: { $0.path == "SKILL.md" }) else { throw Failure("\(name) has no SKILL.md.") }
        guard files.count <= Self.maxFiles, files.reduce(0, { $0 + $1.data.count }) <= Self.maxBytes else {
            throw Failure("\(name) is larger than a skill may be (32 MB).")
        }
        guard files.allSatisfy({ Self.isInside($0.path) }) else { throw Failure("\(name) has a file outside its folder.") }
        let fm = FileManager.default
        let existing = [dir + "/" + name, other + "/" + name].filter { fm.fileExists(atPath: $0) || isLink($0) }
        for old in existing where isLink(old) || !isCorrals(old) {
            throw Failure("\(agent) already has a skill named \(name) that Corral didn't install. Rename or remove it first.")
        }
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let temp = dir + "/.corral-" + UUID().uuidString
        var aside: [(from: String, to: String)] = []
        do {
            for f in files {
                let path = temp + "/" + f.path
                try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                guard fm.createFile(atPath: path, contents: f.data, attributes: [.posixPermissions: f.executable ? 0o755 : 0o644]) else {
                    throw Failure("Couldn't write \(f.path).")
                }
            }
            // The old copies step aside first and go only once the new one is in place.
            for old in existing {
                let to = (old as NSString).deletingLastPathComponent + "/.corral-old-" + UUID().uuidString
                try fm.moveItem(atPath: old, toPath: to)
                aside.append((old, to))
            }
            try fm.moveItem(atPath: temp, toPath: dir + "/" + name)
        } catch {
            try? fm.removeItem(atPath: temp)
            for a in aside { try? fm.moveItem(atPath: a.to, toPath: a.from) }
            throw error
        }
        for a in aside { try? fm.removeItem(atPath: a.to) }
    }

    /// What a crash mid-`put` left (`.corral-*` beside the skills), older than a minute.
    public func sweep() {
        let fm = FileManager.default
        for agent in Self.agents {
            for enabled in [true, false] {
                guard let dir = folder(agent, enabled: enabled), let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for n in names where n.hasPrefix(".corral-") {
                    let attrs = try? fm.attributesOfItem(atPath: dir + "/" + n)
                    if let m = attrs?[.modificationDate] as? Date, Date().timeIntervalSince(m) > 60 { try? fm.removeItem(atPath: dir + "/" + n) }
                }
            }
        }
    }

    /// Deletes a skill, on or off (a link only as the link).
    public func remove(agent: String, name: String) throws {
        guard Self.isName(name) else { throw Failure("Not a skill name: \(name)") }
        let fm = FileManager.default
        for enabled in [true, false] {
            guard let dir = folder(agent, enabled: enabled) else { continue }
            let path = dir + "/" + name
            if fm.fileExists(atPath: path) || isLink(path) { try fm.removeItem(atPath: path) }
        }
    }

    /// A skill's files, to copy it elsewhere (links and what's past the limits left out).
    public func files(agent: String, name: String) throws -> [File] {
        guard Self.isName(name) else { throw Failure("Not a skill name: \(name)") }
        for enabled in [true, false] {
            guard let dir = folder(agent, enabled: enabled), Self.isDirectory(dir + "/" + name) else { continue }
            return try Self.read(folder: URL(fileURLWithPath: dir + "/" + name).resolvingSymlinksInPath().path)
        }
        throw Failure("No skill \(name) for \(agent).")
    }

    /// The regular files under `folder` (no links), within the limits.
    public static func read(folder: String) throws -> [File] {
        var out: [File] = []
        var total = 0
        let fm = FileManager.default
        for rel in (fm.enumerator(atPath: folder)?.allObjects as? [String] ?? []).sorted() {
            let path = folder + "/" + rel
            let attrs = try? fm.attributesOfItem(atPath: path)
            guard attrs?[.type] as? FileAttributeType == .typeRegular, isInside(rel) else { continue }
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            total += data.count
            guard out.count < maxFiles, total <= maxBytes else { throw Failure("\((folder as NSString).lastPathComponent) is larger than a skill may be (32 MB).") }
            let mode = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0
            out.append(File(path: rel, data: data, executable: mode & 0o111 != 0))
        }
        return out
    }
}

/// A collection of skills Corral installs from and checks for changes (Settings › Skills › Sources):
/// a GitHub repository or a folder in one, an archive, or one SKILL.md. Never updated on its own.
public struct SkillSource: Codable, Equatable, Sendable {
    public var id: UUID
    public var url: String
    public var enabled: Bool
    /// What its installed skills came from (a commit, else a content hash).
    public var version: String?
    /// What Check found there, when that differs.
    public var latest: String?
    public var checked: Date?

    public init(id: UUID = UUID(), url: String, enabled: Bool = true, version: String? = nil) {
        self.id = id
        self.url = url
        self.enabled = enabled
        self.version = version
    }

    public var updateAvailable: Bool { latest != nil && latest != version }
}
