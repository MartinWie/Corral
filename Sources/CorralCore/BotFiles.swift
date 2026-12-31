import CorralWire
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Files a bot sends with a message: it names each on a line of its own, as a Markdown image (`![](/path)`) or as
/// Hermes and OpenClaw do it (`MEDIA:/path`). They are read where the bot runs and kept with the user's attachments.
public enum BotFiles {
    /// Reads one on a server (`bot-file` requests).
    public static let feature = "bot-file"
    public static let maxFiles = 10
    /// Out of a container in one piece, through memory.
    public static let maxFromContainer = 64 << 20

    /// The paths `text` sends, in order, and the text without those lines. More than `maxFiles` stay text.
    public static func split(_ text: String) -> (paths: [String], text: String) {
        var paths: [String] = [], out: [String] = [], fence: Character?
        for line in text.components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") || t.hasPrefix("~~~") {
                if fence == nil { fence = t.first } else if fence == t.first { fence = nil }
            } else if fence == nil, let path = path(t), paths.count < maxFiles || paths.contains(path) {
                if !paths.contains(path) { paths.append(path) }
                continue
            }
            out.append(line)
        }
        return paths.isEmpty ? ([], text) : (paths, out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// What `line` sends, if that is all it does.
    private static func path(_ line: String) -> String? {
        var p: Substring
        if line.hasPrefix("!["), line.hasSuffix(")"), let middle = line.range(of: "](") {
            p = line[middle.upperBound...].dropLast()
        } else if line.hasPrefix("MEDIA:") {
            p = line.dropFirst(6).drop(while: \.isWhitespace)
        } else { return nil }
        for (open, close) in [("<", ">"), ("\"", "\""), ("`", "`")] where p.count > 2 && p.hasPrefix(open) && p.hasSuffix(close) { p = p.dropFirst().dropLast() }
        var path = String(p)
        if path.hasPrefix("file://") { path = URL(string: path)?.path ?? "" }
        // A web address stays a link; nothing hidden in a path.
        guard !path.isEmpty, path.utf8.count < 1024, !path.contains("://"), !path.hasPrefix("data:"), !path.contains("]("),
              !path.unicodeScalars.contains(where: { [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }),
              !(path as NSString).lastPathComponent.isEmpty, !path.hasSuffix("/") else { return nil }
        return path
    }

    /// The message with names instead of paths, where only a line of it shows.
    public static func plain(_ text: String) -> String {
        let (paths, said) = split(text)
        return paths.isEmpty ? text : paths.map { "[\(AttachedFile.clean(($0 as NSString).lastPathComponent))]" }.joined(separator: " ") + (said.isEmpty ? "" : " " + said)
    }

    /// Where a bot may send files from.
    public enum Reach: Equatable, Sendable {
        case anywhere
        /// One that asks first reads elsewhere only with the user's yes, which a file sent wouldn't ask for.
        case folders([String])
    }

    public struct Part: Sendable {
        public let data: Data
        public let size: Int64
        public let modified: Double
    }

    public struct Refusal: LocalizedError, Equatable {
        public let errorDescription: String?
        public init(_ why: String) { errorDescription = why }
        public static let missing = Refusal("it isn't there")
    }

    /// Where a file is, links followed: `parts` beneath `root`, opened one by one, so nothing swapped for a link since leads out.
    public struct Place: Equatable, Sendable {
        let root: String
        let parts: [String]
        public var path: String { root + (root == "/" ? "" : "/") + parts.joined(separator: "/") }

        /// Open while `body` runs; nil: it can't be, or isn't a file of a size to send.
        func open<T>(_ body: (Int32, _ size: Int64, _ modified: Double) throws -> T) throws -> T {
            var result: Result<T, Error> = .failure(Refusal("it can't be read"))
            _ = Beneath.open(root: root, parts: parts) { _, _, fd, st -> Bool? in
                guard st.st_mode & S_IFMT == S_IFREG else { return nil }
                let size = Int64(st.st_size)
                result = Result {
                    guard size > 0 else { throw Refusal("it is empty") }
                    guard size <= AttachedFile.maxSize else { throw Refusal("it is larger than \(AttachedFile.maxSize >> 20) MB") }
                    return try body(fd, size, Beneath.modified(st))
                }
                return true
            }
            return try result.get()
        }

        /// Up to a part of it from `offset`.
        public func read(offset: Int64) throws -> Part {
            try open { fd, size, modified in
                guard let data = Beneath.read(fd, count: AttachedFile.maxPart, at: offset) else { throw Refusal("it can't be read") }
                return Part(data: data, size: size, modified: modified)
            }
        }
    }

    /// `folder`: what a relative path starts from.
    public static func resolve(_ path: String, folder: String, home: String, reach: Reach) throws -> Place {
        let asked = path.hasPrefix("/") || path.hasPrefix("~") ? TerminalEnvironment.resolve(path, home: home)
            : TerminalEnvironment.resolve(folder + "/" + path, home: home)
        guard let real = real(asked), AttachmentStore.size(real) != nil else { throw Refusal.missing }
        guard case .folders(let folders) = reach else {
            let url = URL(fileURLWithPath: real)
            return Place(root: url.deletingLastPathComponent().path, parts: [url.lastPathComponent])
        }
        guard let root = folders.compactMap(Self.real).first(where: { $0 != "/" && real.hasPrefix($0 + "/") }) else {
            throw Refusal("this bot asks first, so it can only send files from its own folder and the one it works in")
        }
        return Place(root: root, parts: real.dropFirst(root.count + 1).split(separator: "/").map(String.init))
    }

    private static func real(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    /// On a server, for the Mac: {path, bot, folder?, within?, offset} → {data, size, modified}. `bot`: its folder's name there.
    public static func reply(_ m: [String: Any], home: String, homes: BotHomes) -> [String: Any] {
        guard let path = m["path"] as? String, let bot = m["bot"] as? String, BotHomes.isName(bot), let offset = (m["offset"] as? NSNumber)?.int64Value, offset >= 0 else {
            return ["t": "error", "error": "bad file"]
        }
        let own = homes.root.appendingPathComponent(bot, isDirectory: true).path
        do {
            let within = (m["within"] as? [String])?.map { TerminalEnvironment.resolve($0, home: home) }
            let part = try resolve(path, folder: m["folder"] as? String ?? own, home: home, reach: within.map { .folders($0 + [own]) } ?? .anywhere).read(offset: offset)
            return ["t": feature, "data": part.data.base64EncodedString(), "size": part.size, "modified": part.modified]
        } catch { return ["t": "error", "error": error.localizedDescription] }
    }
}

/// A file a bot has sent that isn't here yet. Its message is: it names the file by where it is going to be.
public struct BotIncoming: Codable, Equatable, Sendable {
    /// `AttachedFile.id`
    public var file: String
    public var name: String
    public var bot: UUID
    public var room: UUID
    public var thread: UUID?
    /// As the bot wrote it, for the machine it ran on.
    public var path: String
    /// Where a relative one starts; nil: the bot's own folder on its server.
    public var folder: String?
    public var host: UUID?
    public var connection: BotConnection?
    /// Only from these; nil: from anywhere.
    public var within: [String]?

    public init(file: String, name: String, bot: UUID, room: UUID, thread: UUID?, path: String, folder: String?, host: UUID?,
                connection: BotConnection?, within: [String]?) {
        (self.file, self.name, self.bot, self.room, self.thread) = (file, name, bot, room, thread)
        (self.path, self.folder, self.host, self.connection, self.within) = (path, folder, host, connection, within)
    }
}

extension BotConnection {
    /// Where a file from the user lies in its container. In `/tmp`: a copy, gone when the container is made anew.
    /// Each user's own: nobody else may write there.
    var inbox: URL {
        let name = user.map { "-" + String($0.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }) } ?? ""
        return URL(fileURLWithPath: "/tmp/corral\(name)/attachments", isDirectory: true)
    }
    public func inside(_ file: AttachedFile) -> AttachedFile? { container == nil ? nil : AttachedFile(root: inbox, id: file.id, name: file.name) }

    /// For `sh`, on its machine: copies `file`, which lies there, to where `inside` says.
    public func placing(_ file: AttachedFile, size: Int64) -> String? {
        guard let container else { return nil }
        let script = #"""
        umask 077; d=$1/$2; f=$d/$3; has() { [ -f "$1" ] && [ "$(wc -c <"$1")" -eq "$2" ]; }
        has "$f" "$4" && exit 0; mkdir -p "$d" && cat >"$d/.part" && has "$d/.part" "$4" && mv -f "$d/.part" "$f"
        """#
        return "exec docker exec -i " + (user.map { "-u \(shellQuote($0)) " } ?? "") + shellQuote(container) + " sh -c " + shellQuote(script)
            + " sh \(shellQuote(inbox.path)) \(file.id) \(shellQuote(file.name)) \(size) < \(shellQuote(file.path))"
    }

    /// For `sh`, where its container runs: prints a file of the agent's. Ends with 3: not there, 4: too large, 5: empty.
    public func reading(_ path: String) -> String? {
        guard let container else { return nil }
        let script = #"""
        p=$1; case $p in /*) ;; "~/"*) p=$HOME/${p#"~/"};; *) p=$2/$p;; esac
        [ -f "$p" ] || exit 3; n=$(wc -c <"$p") || exit 3; [ "$n" -gt 0 ] || exit 5; [ "$n" -le "$3" ] || exit 4; exec cat <"$p"
        """#
        return "exec docker exec " + (user.map { "-u \(shellQuote($0)) " } ?? "") + shellQuote(container) + " sh -c " + shellQuote(script)
            + " sh \(shellQuote(path)) \(shellQuote(folder)) \(BotFiles.maxFromContainer)"
    }
}
