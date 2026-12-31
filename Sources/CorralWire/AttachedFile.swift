import Foundation

/// A file the user sent along with a message from the iPhone. It lies in Corral's own folder on the machine that
/// reads it, `attachments/<id>/<name>`; the message begins with its path, which is all an agent needs.
public struct AttachedFile: Equatable, Hashable, Sendable {
    public static let folder = "attachments"
    public static let feature = "attach-file"
    /// A server takes them for its bots too, without the Mac.
    public static let chatFeature = "bot-chat-files"
    /// Per part of an upload: small enough to share a slow link with typing.
    public static let maxPart = 256 << 10
    public static let maxSize: Int64 = 200 << 20

    /// 12 hex digits, made by the phone: the same on every machine the file goes to.
    public let id: String
    public let name: String
    public let path: String

    public init?(root: URL, id: String, name: String) {
        guard Self.isId(id), !name.isEmpty, name == Self.clean(name) else { return nil }
        (self.id, self.name) = (id, name)
        path = root.appendingPathComponent(id, isDirectory: true).appendingPathComponent(name).path
    }

    private init(id: String, name: String, path: String) { (self.id, self.name, self.path) = (id, name, path) }

    public static func newId() -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12)) }
    static func isId(_ s: String) -> Bool { s.utf8.count == 12 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } }

    /// A name that is safe in a path, in quotes and in a message: letters, digits, `-`, `_` and dots, its end kept.
    public static func clean(_ name: String) -> String {
        let mapped = String(name.precomposedStringWithCanonicalMapping.map { c in
            c.isLetter || c.isNumber || c == "_" || c == "." ? c : "-"
        })
        var parts = mapped.split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        while let first = parts.first, first == "." || first == "-" { parts.removeFirst() }
        while parts.utf8.count > 120, let dot = parts.lastIndex(of: "."), dot > parts.index(after: parts.startIndex), parts[dot...].utf8.count < 20 {
            parts.remove(at: parts.index(before: dot))
        }
        while parts.utf8.count > 120 { parts.removeLast() }
        return parts.isEmpty ? "file" : parts
    }

    /// How a message names it. Claude reads what `@` names without asking; a bare path outside its folder needs permission.
    public func mention(agent: String?) -> String { (agent == "claude" ? "@" : "") + "\"\(path)\"" }

    /// `mentions` first, then what was typed.
    public static func message(_ mentions: [String], _ text: String) -> String {
        guard !mentions.isEmpty else { return text }
        // The blank ends the last one: agents offer completions while the cursor is on it.
        return mentions.joined(separator: " ") + (text.isEmpty ? " " : "\n" + text)
    }

    /// The message with each file as `mention` names it where it is read; of others (nil) only the name.
    public static func renamed(_ message: String, _ mention: (AttachedFile) -> String?) -> String {
        let (files, text) = split(message), mentions = files.map(mention)
        let left = zip(files, mentions).filter { $1 == nil }.map { "[\($0.0.name)]" }
        return self.message(mentions.compactMap { $0 }, (left + [text]).filter { !$0.isEmpty }.joined(separator: " "))
    }

    /// The files a message begins with, and the rest of it.
    public static func split(_ message: String) -> (files: [AttachedFile], text: String) {
        var files: [AttachedFile] = [], rest = message[...]
        while true {
            var at = rest.drop(while: \.isWhitespace)
            if at.first == "@" { at.removeFirst() }
            guard at.first == "\"", let end = at.dropFirst().firstIndex(where: { $0 == "\"" || $0.isNewline }), at[end] == "\"" else { break }
            let path = at[at.index(after: at.startIndex)..<end], parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard path.first == "/", parts.count > 3, parts[parts.count - 3] == folder[...] else { break }
            let id = String(parts[parts.count - 2]), name = String(parts[parts.count - 1])
            guard isId(id), !name.isEmpty, name == clean(name) else { break }
            files.append(AttachedFile(id: id, name: name, path: String(path)))
            rest = at[at.index(after: end)...]
        }
        return files.isEmpty ? ([], message) : (files, rest.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The message with names instead of paths, where only a line of it shows.
    public static func plain(_ message: String) -> String {
        let (files, text) = split(message)
        return files.isEmpty ? message : files.map { "[\($0.name)]" }.joined(separator: " ") + (text.isEmpty ? "" : " " + text)
    }

    public enum Kind: Sendable { case image, video, document }
    public var kind: Kind { Self.kind(name) }
    public static func kind(_ name: String) -> Kind {
        switch (name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tiff", "bmp": .image
        case "mp4", "mov", "m4v", "webm", "avi", "mkv": .video
        default: .document
        }
    }
}
