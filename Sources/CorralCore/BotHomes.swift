import CorralWire
import Foundation

/// The folders of bots that run on a server, kept there (`bot-home` requests): SOUL.md and MEMORY.md.
/// The app keeps a copy of both and sends what changed on its side.
public struct BotHomes: Sendable {
    /// Files a request may read and write.
    public static let files = ["SOUL.md", "MEMORY.md"]
    /// More than a bot is ever told of either (`BotTalk.maxMemory`), and well within a wire frame.
    static let maxFile = 512 << 10
    public var root: URL

    public init(root: URL = CorralPaths.support.appendingPathComponent("bot-homes", isDirectory: true)) { self.root = root }

    /// The folder's name on a server: its name on the Mac plus the bot's id, as several Macs may share one.
    public static func name(_ bot: Bot) -> String { "\(bot.folder)-\(bot.id.uuidString.prefix(8).lowercased())" }

    static func isName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 120 && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
    }

    /// Writes `put`, then answers with both files as they are and the folder's path.
    /// `conversation`: instead, a part of one that moves (`ConversationFiles`).
    public func reply(_ m: [String: Any], home: String, conversations: Conversation.Roots, hooks: (AgentKind) -> Bool) -> [String: Any] {
        if let c = m["conversation"] as? [String: Any] {
            do {
                let files = ConversationFiles(roots: conversations, aside: root.appendingPathComponent(".removed", isDirectory: true))
                return try files.reply(c).merging(["t": "bot-home"]) { $1 }
            } catch { return ["t": "error", "error": error.localizedDescription] }
        }
        guard let name = m["name"] as? String, Self.isName(name) else { return ["t": "error", "error": "bad bot folder"] }
        let dir = root.appendingPathComponent(name, isDirectory: true), fm = FileManager.default
        do {
            if m["retire"] as? Bool == true {
                if fm.fileExists(atPath: dir.path) { try fm.moveItem(at: dir, to: removed(name)) }
                return ["t": "bot-home"]
            }
            let put = m["put"] as? [String: String] ?? [:]
            guard put.keys.allSatisfy(Self.files.contains) else { return ["t": "error", "error": "bad bot file"] }
            for (file, text) in put where text.utf8.count > Self.maxFile { return Self.tooLarge(file) }
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for file in Self.files {
                let url = dir.appendingPathComponent(file)
                let old = fm.fileExists(atPath: url.path)
                guard let text = put[file] else { continue }
                if old {
                    if (try? Data(contentsOf: url)) == Data(text.utf8) { continue }
                    // What is replaced stays findable.
                    try fm.moveItem(at: url, to: removed("\(name)-\(file)"))
                }
                try Data(text.utf8).write(to: url, options: .atomic)
            }
            var out: [String: Any] = ["t": "bot-home", "path": dir.path]
            var texts: [String: String] = [:]
            // One that isn't there is left out: the app then sends its copy.
            for file in Self.files where fm.fileExists(atPath: dir.appendingPathComponent(file).path) {
                let h = try FileHandle(forReadingFrom: dir.appendingPathComponent(file))
                defer { try? h.close() }
                let text = String(decoding: try h.read(upToCount: Self.maxFile + 1) ?? Data(), as: UTF8.self)
                // Never a part of it: the app would take that for the whole.
                guard text.utf8.count <= Self.maxFile else { return Self.tooLarge(file) }
                texts[file] = text
            }
            out["files"] = texts
            if let agent = (m["agent"] as? String).flatMap(AgentKind.init(rawValue:)) { out["hooks"] = hooks(agent) }
            // Where it is to work, when that isn't this folder: absent when it isn't there.
            if let asked = m["directory"] as? String {
                let path = TerminalEnvironment.resolve(asked, home: home)
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue { out["directory"] = path }
            }
            return out
        } catch {
            return ["t": "error", "error": error.localizedDescription]
        }
    }

    private static func tooLarge(_ file: String) -> [String: Any] {
        ["t": "error", "error": "\(file) is larger than \(maxFile >> 10) KB; shorten it"]
    }

    private func removed(_ name: String) throws -> URL {
        let dir = root.appendingPathComponent(".removed", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(4))-\(name)")
    }
}
