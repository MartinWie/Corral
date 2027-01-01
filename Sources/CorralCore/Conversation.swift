import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A session's conversation as the iPhone shows it: the last messages of the agent's transcript, read
/// by the server that runs it. Claude, Codex and PI from their files (only beneath the agent's own
/// folder, links not followed), OpenCode through `opencode export`.
public enum Conversation {
    /// Bytes read from a transcript's end.
    public static let window = 1 << 20
    public static let maxMessages = 250
    /// What a look for news brings (every 2 s while an agent works): the phone keeps the ones before.
    public static let maxNews = 80
    /// OpenCode has no pages: this much of its newest text, in one answer (a frame holds 4 MB).
    static let maxExport = 1 << 20
    public static let maxText = 8_000

    public struct Message: Equatable, Sendable {
        /// user, assistant, tool, question, command (what the user ran: `/compact`, `! ls`), image (a tool's) or note (what happened).
        public var role: String
        public var text: String
        /// A tool call in short, where there is a better line than `text`.
        public var title: String?
        /// The line's images, in order, with their sizes (nil: unknown): `picture` reads one.
        public var images: [ImageSize?] = []
        public var ts: Double?
        /// A question's parts: what was asked and, once answered, the answer.
        public var asked: [Asked]?
        /// The tool call a question came in, to match its answer (not sent).
        var callId: String?
        /// Where its line starts in the transcript: the phone merges pages by it.
        public var at: Int64?
        /// Where the last line that made or changed it ends (not sent).
        var end: Int64 = 0

        public init(role: String, text: String, title: String? = nil, ts: Double? = nil, asked: [Asked]? = nil) {
            self.role = role
            self.text = String(text.prefix(Conversation.maxText))
            self.title = title
            self.ts = ts
            self.asked = asked
        }

        public var wire: [String: Any] {
            var o: [String: Any] = ["role": role, "text": text]
            if let ts { o["ts"] = ts }
            if let asked { o["asked"] = asked.map(\.wire) }
            if let at { o["at"] = at }
            if let title { o["title"] = title }
            if !images.isEmpty { o["images"] = images.map { [$0?.width ?? 0, $0?.height ?? 0] } }
            return o
        }
    }

    public struct Asked: Equatable, Sendable {
        public var header: String
        public var question: String
        public var answer: String?

        var wire: [String: Any] {
            var o: [String: Any] = ["header": header, "question": question]
            if let answer { o["answer"] = answer }
            return o
        }
    }

    /// The agents' transcript folders for this user.
    public struct Roots: Sendable {
        public var claude: String
        public var codex: String
        public var pi: String

        public init(claude: String, codex: String, pi: String) {
            self.claude = claude
            self.codex = codex
            self.pi = pi
        }

        public static func standard(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Roots {
            let files = TranscriptFiles.standard(environment)
            let home = Integrations.hostHome(environment)
            let codex = environment["CODEX_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home.path + "/.codex"
            return Roots(claude: files.claude, codex: codex + "/sessions", pi: files.pi)
        }
    }

    /// A file found for a session: its root and the parts beneath it.
    public struct Place: Equatable, Sendable {
        public var root: String
        public var parts: [String]
        public var path: String { ([root] + parts).joined(separator: "/") }
        public var isThere: Bool { FileManager.default.fileExists(atPath: path) }
    }

    /// `path`: what the agent's hooks reported (Claude, Codex); `id`: its session id (PI: its file).
    public static func locate(agent: String, path: String?, id: String?, roots: Roots) -> Place? {
        func beneath(_ root: String, _ file: String?, depth: ClosedRange<Int>) -> Place? {
            guard let file, file.hasSuffix(".jsonl") else { return nil }
            let base = root.hasSuffix("/") ? root : root + "/"
            guard file.hasPrefix(base) else { return nil }
            let parts = file.dropFirst(base.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard depth.contains(parts.count), parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return nil }
            return Place(root: root, parts: parts)
        }
        switch agent {
        case "claude":
            let said = beneath(roots.claude, path, depth: 2...2)
            if let said, said.isThere { return said }
            // No hook yet, or one of a resume in another folder (a worktree left), which names a file Claude
            // hasn't written there: the id's file in any project folder.
            guard let id, UUID(uuidString: id) != nil,
                  let dirs = try? FileManager.default.contentsOfDirectory(atPath: roots.claude) else { return said }
            for d in dirs where !d.hasPrefix(".") && FileManager.default.fileExists(atPath: "\(roots.claude)/\(d)/\(id).jsonl") {
                return Place(root: roots.claude, parts: [d, id + ".jsonl"])
            }
            return said
        case "codex":
            if let p = beneath(roots.codex, path, depth: 1...4) { return p }
            guard let id, UUID(uuidString: id) != nil else { return nil }
            return newestCodex(id: id, root: roots.codex)
        case "pi":
            return beneath(roots.pi, path, depth: 1...2) ?? beneath(roots.pi, id, depth: 1...2)
        default:
            return nil
        }
    }

    /// Everything a session said: its transcript, those it had before and Claude's subagents' (in a folder next to theirs).
    public static func all(agent: String, path: String?, id: String?, earlier: [String], roots: Roots) -> [Place] {
        let main = earlier.compactMap { locate(agent: agent, path: $0, id: nil, roots: roots) } + [locate(agent: agent, path: path, id: id, roots: roots)].compactMap { $0 }
        guard agent == "claude" else { return main }
        return main.flatMap { place -> [Place] in
            let folder = place.parts.dropLast() + [String(place.parts.last!.dropLast(".jsonl".count)), "subagents"]
            let files = (try? FileManager.default.contentsOfDirectory(atPath: ([place.root] + folder).joined(separator: "/"))) ?? []
            return [place] + files.filter { $0.hasSuffix(".jsonl") && !$0.hasPrefix(".") }.sorted().map { Place(root: place.root, parts: folder + [$0]) }
        }
    }

    /// Codex keeps `YYYY/MM/DD/rollout-<time>-<id>.jsonl`: newest days first, the last 60 days.
    static func newestCodex(id: String, root: String) -> Place? {
        let fm = FileManager.default
        func dirs(_ path: String) -> [String] {
            ((try? fm.contentsOfDirectory(atPath: path)) ?? []).filter { $0.allSatisfy(\.isNumber) }.sorted(by: >)
        }
        var days = 0
        for y in dirs(root) {
            for m in dirs("\(root)/\(y)") {
                for d in dirs("\(root)/\(y)/\(m)") {
                    days += 1
                    guard days <= 60 else { return nil }
                    let files = (try? fm.contentsOfDirectory(atPath: "\(root)/\(y)/\(m)/\(d)")) ?? []
                    if let f = files.first(where: { $0.hasPrefix("rollout-") && $0.hasSuffix("-\(id).jsonl") }) {
                        return Place(root: root, parts: [y, m, d, f])
                    }
                }
            }
        }
        return nil
    }

    /// The `window` bytes before `end` (the file's end by default), where they start, and the file's
    /// size; nil unless a regular file with one link.
    public static func tail(_ place: Place, before end: Int64? = nil, window: Int = Conversation.window)
        -> (data: Data, start: Int64, size: Int64)? {
        Beneath.open(root: place.root, parts: place.parts) { _, _, fd, st in
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1 else { return nil }
            let size = Int64(st.st_size)
            let end = min(max(0, end ?? size), size)
            var start = max(0, end - Int64(window))
            guard var data = Beneath.read(fd, count: Int(end - start), at: start) else { return nil }
            // A cut first line isn't JSON; drop it so it can't parse as something else. A line longer than
            // the window leaves nothing: the next one before starts from here, inside it.
            if start > 0 {
                guard let nl = data.firstIndex(of: 0x0A), nl + 1 < data.endIndex else { return (Data(), start, size) }
                start += Int64(nl + 1 - data.startIndex)
                data = data.subdata(in: (nl + 1)..<data.endIndex)
            }
            return (data, start, size)
        }
    }

    /// Windows one request reads at most, looking for messages (long tool output holds none) or a long line's start.
    static let maxWindows = 16

    public struct Page: Sendable {
        /// nil: the file still has the size the phone knows.
        public var messages: [Message]?
        /// Where the page before ends (0: none earlier).
        public var start: Int64
        public var size: Int64
        /// Typed while the agent works and not read by it yet (Claude); none on a page before.
        public var queued: [Message] = []
    }

    /// The last messages before `end`, stepping back over windows without any. `since`: the size the phone has; `newOnly`:
    /// without those it then has too (`start`: what it keeps ends there).
    public static func read(agent: String, _ place: Place, before: Int64? = nil, since: Int64? = nil, newOnly: Bool = false,
                            window: Int = Conversation.window) -> Page? {
        if before == nil, let since, Self.size(place) == since { return Page(messages: nil, start: 0, size: since) }
        var queue: [Queue] = []
        /// nil: can't be read. Without data `end` is inside a line that begins further back than `windows`.
        func step(_ end: Int64?, _ windows: Int) -> (page: Page, inside: Bool)? {
            autoreleasepool {
                guard let part = tail(place, before: end, window: window * windows) else { return nil }
                let all = parseLines(agent: agent, part.data, base: part.start)
                let found = page(all.messages, start: part.start, limit: since == nil ? maxMessages : maxNews)
                queue = all.queue + queue
                return (Page(messages: found.messages, start: found.start, size: part.size), part.data.isEmpty && part.start > 0)
            }
        }
        // News reach back to what the phone has, also past a long line (images): else it would start over.
        let news = before == nil ? since.map { max(0, (Self.size(place) ?? 0) - $0) } ?? 0 : 0
        var end = before, windows = min(Int(news / Int64(window)) + 1, maxWindows / 2), read = windows
        guard var found = step(end, windows) else { return nil }
        let size = found.page.size
        while found.page.messages?.isEmpty == true, found.page.start > 0, read < maxWindows {
            // A long line (images) is read whole; after one without messages it goes on before it.
            if found.inside { windows *= 2 } else { (end, windows) = (found.page.start, 1) }
            guard read + windows <= maxWindows else { break }
            read += windows
            guard let earlier = step(end, windows) else { break }
            found = earlier
        }
        found.page.size = size
        if before == nil { found.page.queued = Queue.left(queue) }
        // Not when the file was written anew, or more came than a page holds: the phone starts over then.
        if newOnly, let since, since <= size, found.page.start <= since, let all = found.page.messages {
            let first = all.first { $0.end >= since }?.at ?? since
            found.page.messages = all.filter { ($0.at ?? 0) >= first }
            found.page.start = min(first, since)
        }
        return found.page
    }

    private static func size(_ place: Place) -> Int64? {
        Beneath.open(root: place.root, parts: place.parts) { _, _, _, st in
            (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink == 1 ? Int64(st.st_size) : nil
        }
    }

    /// The last `limit` messages of `data` (read from `start`), and where the first one's line
    /// starts: the page before ends there (0: none earlier).
    public static func page(agent: String, _ data: Data, start: Int64, limit: Int = maxMessages) -> (messages: [Message], start: Int64) {
        page(parseLines(agent: agent, data, base: start).messages, start: start, limit: limit)
    }

    private static func page(_ all: [Message], start: Int64, limit: Int) -> (messages: [Message], start: Int64) {
        guard all.count > limit else { return (all, start) }
        // Whole lines: the page before ends where the first one starts.
        let first = all[all.count - limit].at
        let kept = Array(all[(all.firstIndex { $0.at == first } ?? 0)...])
        return (kept, first ?? start)
    }

    /// The messages in JSONL `data`, oldest first, the last `maxMessages`.
    public static func parse(agent: String, _ data: Data) -> [Message] {
        Array(parseLines(agent: agent, data, base: 0).messages.suffix(maxMessages))
    }

    /// Each message and where its line starts (`base`: the data's place in the file).
    static func parseLines(agent: String, _ data: Data, base: Int64) -> (messages: [Message], queue: [Queue]) {
        var out: [Message] = [], queue: [Queue] = []
        // Claude's questions by tool call, for the answer a later line brings.
        var questions: [String: Int] = [:]
        for line in data.lineSlices() {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let ts = timestamp(o["timestamp"]), end = base + Int64(line.endIndex - data.startIndex)
            var found: [Message]
            switch agent {
            case "claude":
                if let q = Queue(o, ts) {
                    queue.append(q)
                    continue
                }
                if let i = answer(o, into: &out, questions: questions) {
                    out[i].end = end
                    continue
                }
                found = claude(o, ts)
            case "codex": found = codex(o, ts)
            case "pi": found = pi(o, ts)
            default: found = []
            }
            let (images, isTheirs) = pictures(agent: agent, o)
            if !images.isEmpty {
                if isTheirs { found = found.isEmpty ? [Message(role: "user", text: "", ts: ts)] : found } else { found.append(Message(role: "image", text: "Image", ts: ts)) }
                let i = isTheirs ? 0 : found.count - 1
                found[i].images = images.map { ImageSize(header: Data(base64Encoded: String($0.prefix(headerBytes))) ?? Data()) }
                if isTheirs { found[i].text = found[i].text.replacing(#/\[Image #\d+\]/#, with: "").trimmingCharacters(in: .whitespacesAndNewlines) }
            }
            let at = base + Int64(line.startIndex - data.startIndex)
            for var m in found {
                if let id = m.callId { questions[id] = out.count }
                (m.at, m.end) = (at, end)
                out.append(m)
            }
        }
        return (out, queue)
    }

    /// `opencode export` JSON.
    public static func parseOpenCode(_ data: Data) -> [Message] {
        guard let start = data.firstIndex(of: UInt8(ascii: "{")),
              let o = try? JSONSerialization.jsonObject(with: data.subdata(in: start..<data.endIndex)) as? [String: Any],
              let messages = o["messages"] as? [[String: Any]] else { return [] }
        var out: [Message] = []
        for m in messages {
            let info = m["info"] as? [String: Any] ?? [:]
            let role = info["role"] as? String ?? ""
            let ts = ((info["time"] as? [String: Any])?["created"] as? Double).map { $0 / 1000 }
            for p in m["parts"] as? [[String: Any]] ?? [] {
                switch p["type"] as? String {
                case "text":
                    guard p["synthetic"] as? Bool != true, let t = p["text"] as? String, !t.isEmpty, role == "user" || role == "assistant" else { continue }
                    out.append(Message(role: role, text: t, ts: ts))
                case "tool":
                    let state = p["state"] as? [String: Any] ?? [:]
                    out.append(tool(p["tool"] as? String ?? "tool", state["input"] as? [String: Any], title: state["title"] as? String, ts))
                default: continue
                }
            }
        }
        var size = 0
        let first = out.lastIndex { m in
            size += m.text.utf8.count + 100
            return size > maxExport
        }
        return Array(out[(first.map { $0 + 1 } ?? 0)...])
    }

    /// `opencode export <id>`, with `environment`'s PATH or the usual install folders; nil when it fails.
    public static func openCode(id: String, home: String, environment: [String: String]) async -> [Message]? {
        guard id.hasPrefix("ses_"), id.count < 128, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }) else { return nil }
        let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + AgentCommands.fallbackDirs(home: home)
        guard let exe = dirs.map({ $0 + "/opencode" }).first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        // Shorter than a phone's request timeout, so a slow one still gets its answer.
        let r = await Subprocess.run([exe, "export", id], environment: environment, timeout: 10, limit: 32 << 20)
        guard r.status == 0, !r.timedOut else { return nil }
        return parseOpenCode(r.out)
    }

    // MARK: Agents

    private static func claude(_ o: [String: Any], _ ts: Double?) -> [Message] {
        guard o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true, let type = o["type"] as? String else { return [] }
        switch type {
        case "system":
            return o["subtype"] as? String == "compact_boundary" ? [Message(role: "note", text: "Conversation compacted", ts: ts)] : []
        case "attachment":
            // Read while it worked: no turn of its own.
            guard let a = o["attachment"] as? [String: Any], a["type"] as? String == "queued_command", a["commandMode"] as? String == "prompt",
                  a["isMeta"] as? Bool != true else { return [] }
            let text = a["prompt"] as? String ?? blocks(a["prompt"]).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return typed(text, ts).map { [$0] } ?? []
        // A compacted conversation begins with its summary, as if the user had said it.
        case "user" where o["isCompactSummary"] as? Bool != true, "assistant": break
        default: return []
        }
        guard let message = o["message"] as? [String: Any] else { return [] }
        if let s = message["content"] as? String {
            return type == "user" ? typed(s, ts).map { [$0] } ?? [] : []
        }
        var out: [Message] = []
        for block in blocks(message["content"]) {
            switch block["type"] as? String {
            case "text":
                guard let t = block["text"] as? String, !t.isEmpty else { continue }
                if type == "assistant" { out.append(Message(role: type, text: t, ts: ts)) } else if let m = typed(t, ts) { out.append(m) }
            case "tool_use" where block["name"] as? String == "AskUserQuestion":
                let input = block["input"] as? [String: Any]
                let asked = (input?["questions"] as? [[String: Any]] ?? []).compactMap { q -> Asked? in
                    (q["question"] as? String).map { Asked(header: q["header"] as? String ?? "", question: $0) }
                }
                guard !asked.isEmpty else { continue }
                var m = Message(role: "question", text: asked.map(\.question).joined(separator: "\n"), ts: ts, asked: asked)
                m.callId = block["id"] as? String
                out.append(m)
            case "tool_use":
                out.append(tool(block["name"] as? String ?? "Tool", block["input"] as? [String: Any], ts))
            default: continue
            }
        }
        return out
    }

    private static func blocks(_ content: Any?) -> [[String: Any]] { content as? [[String: Any]] ?? [] }

    /// What the user typed, as Claude keeps it; nil for what it added itself.
    static func typed(_ s: String, _ ts: Double?) -> Message? {
        func tagged(_ name: String) -> String? {
            guard let from = s.range(of: "<\(name)>"), let to = s.range(of: "</\(name)>", range: from.upperBound..<s.endIndex) else { return nil }
            return s[from.upperBound..<to.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix("<command-"), let name = tagged("command-name") {
            let arguments = tagged("command-args") ?? ""
            return Message(role: "command", text: arguments.isEmpty ? name : name + " " + arguments, ts: ts)
        }
        if t.hasPrefix("<bash-input>"), let command = tagged("bash-input") { return Message(role: "command", text: "! " + command, ts: ts) }
        if t.hasPrefix("[Request interrupted") { return Message(role: "note", text: "Interrupted", ts: ts) }
        if isSystemText(t) { return nil }
        // Around what was pasted.
        let said = t.replacing(#/</?pasted_content\b[^>]*>/#, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return said.isEmpty ? nil : Message(role: "user", text: said, ts: ts)
    }

    /// A change of what Claude still has to read, from its transcript.
    enum Queue: Equatable {
        case added(Message), taken(String)
        /// The next one, which one isn't said.
        case next
        case emptied

        init?(_ o: [String: Any], _ ts: Double?) {
            guard o["type"] as? String == "queue-operation" else { return nil }
            let text = o["content"] as? String ?? ""
            switch o["operation"] as? String {
            case "enqueue": self = .added(Message(role: "user", text: text, ts: ts))
            case "remove": self = .taken(String(text.prefix(maxText)))
            case "dequeue": self = .next
            case "popAll": self = .emptied
            default: return nil
            }
        }

        /// What the user typed that is still waiting.
        static func left(_ all: [Queue]) -> [Message] {
            var waiting: [Message] = []
            for change in all {
                switch change {
                case .added(let m): waiting.append(m)
                case .taken(let text): if let i = waiting.firstIndex(where: { $0.text == text }) { waiting.remove(at: i) }
                case .emptied: waiting = []
                case .next:
                    // The user's go before what jobs and other agents report.
                    if let i = waiting.firstIndex(where: { !isSystemText($0.text) }) ?? waiting.indices.first { waiting.remove(at: i) }
                }
            }
            return waiting.compactMap { typed($0.text, $0.ts) }
        }
    }

    // MARK: Images

    /// Enough base64 to find an image's size.
    private static let headerBytes = 64 << 10
    /// Longest line read for an image, and what one answer may hold in base64 (a frame takes 4 MB).
    private static let maxLine = 48 << 20, maxPicture = 3_800_000

    /// The images in a transcript line, in base64; `isTheirs`: the user's, not a tool's.
    private static func pictures(agent: String, _ o: [String: Any]) -> (images: [String], isTheirs: Bool) {
        func all(_ list: [[String: Any]]) -> [String] {
            list.filter { $0["type"] as? String == "image" }.compactMap { $0["data"] as? String ?? ($0["source"] as? [String: Any])?["data"] as? String }
        }
        let content = blocks((o["message"] as? [String: Any])?["content"])
        switch agent {
        case "claude":
            guard o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true else { return ([], false) }
            if let a = o["attachment"] as? [String: Any] {
                return (a["type"] as? String == "queued_command" && a["isMeta"] as? Bool != true ? all(blocks(a["prompt"])) : [], true)
            }
            let results = content.filter { $0["type"] as? String == "tool_result" }
            return results.isEmpty ? (all(content), true) : (results.flatMap { all(blocks($0["content"])) }, false)
        case "pi": return (all(content), (o["message"] as? [String: Any])?["role"] as? String == "user")
        default: return ([], false)
        }
    }

    /// The `n`th image of the line at `at`, at most `side` on its longer side where images can be made smaller.
    public static func picture(agent: String, _ place: Place, at: Int64, n: Int, side: Int?) -> Data? {
        autoreleasepool {
            guard at >= 0, n >= 0, let line = line(place, at: at), let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return nil }
            let images = pictures(agent: agent, o).images
            guard images.indices.contains(n), let data = Data(base64Encoded: images[n]), ImageSize(header: data)?.isSafe == true else { return nil }
            #if canImport(ImageIO)
            if let side { return ImageScaler.jpeg(data, side: max(16, min(side, 1024))) }
            if images[n].utf8.count > maxPicture { return ImageScaler.jpeg(data, side: 2048) }
            #endif
            return images[n].utf8.count > maxPicture ? nil : data
        }
    }

    /// The whole line that starts at `at`.
    private static func line(_ place: Place, at: Int64) -> Data? {
        Beneath.open(root: place.root, parts: place.parts) { _, _, fd, st in
            guard (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1,
                  at == 0 || Beneath.read(fd, count: 1, at: at - 1) == Data([0x0A]) else { return nil }
            var line = Data()
            while line.count < maxLine {
                guard let part = Beneath.read(fd, count: window, at: at + Int64(line.count)), !part.isEmpty else { return nil }
                if let end = part.firstIndex(of: 0x0A) { return line + part[..<end] }
                line += part
            }
            return nil
        }
    }

    /// What the agent said last; nil when something else came after it.
    public static func lastAnswer(_ messages: [Message]?) -> String? {
        guard let m = messages?.last(where: { $0.role != "note" && $0.role != "command" }), m.role == "assistant" else { return nil }
        return m.text.count < maxText ? m.text : m.text + "…\n\n(Cut here. The rest is in its terminal.)"
    }

    /// A Claude line answering an asked question (`toolUseResult.answers`, by question text): the
    /// answers go onto that question, whose place is returned. nil: the line was something else.
    private static func answer(_ o: [String: Any], into out: inout [Message], questions: [String: Int]) -> Int? {
        guard let result = o["toolUseResult"] as? [String: Any], let answers = result["answers"] as? [String: Any],
              let blocks = (o["message"] as? [String: Any])?["content"] as? [[String: Any]],
              let id = blocks.lazy.compactMap({ $0["tool_use_id"] as? String }).first, let i = questions[id],
              out.indices.contains(i) else { return nil }
        for (n, a) in (out[i].asked ?? []).enumerated() {
            out[i].asked?[n].answer = answers[a.question].map { "\($0)" }
        }
        return i
    }

    private static func codex(_ o: [String: Any], _ ts: Double?) -> [Message] {
        guard o["type"] as? String == "event_msg", let p = o["payload"] as? [String: Any] else { return [] }
        switch p["type"] as? String {
        case "user_message":
            return (p["message"] as? String).map { [Message(role: "user", text: $0, ts: ts)] } ?? []
        case "agent_message":
            return (p["message"] as? String).map { [Message(role: "assistant", text: $0, ts: ts)] } ?? []
        case "item_completed":
            guard let item = p["item"] as? [String: Any], let type = item["type"] as? String else { return [] }
            switch type {
            case "UserMessage", "AgentMessage":
                let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
                return text.isEmpty ? [] : [Message(role: type == "UserMessage" ? "user" : "assistant", text: text, ts: ts)]
            case "CommandExecution":
                return (item["command"] as? String).map { [Message(role: "tool", text: "Run " + $0, ts: ts)] } ?? []
            default:
                return []
            }
        case "exec_command_begin":
            let cmd = (p["command"] as? [String]).map { $0.count == 3 && $0[1] == "-lc" ? $0[2] : $0.joined(separator: " ") }
            return cmd.map { [Message(role: "tool", text: "Run " + $0, ts: ts)] } ?? []
        default:
            return []
        }
    }

    private static func pi(_ o: [String: Any], _ ts: Double?) -> [Message] {
        if o["type"] as? String == "compaction" { return [Message(role: "note", text: "Conversation compacted", ts: ts)] }
        guard o["type"] as? String == "message", let msg = o["message"] as? [String: Any],
              let role = msg["role"] as? String, role == "user" || role == "assistant" else { return [] }
        if let s = msg["content"] as? String { return s.isEmpty ? [] : [Message(role: role, text: s, ts: ts)] }
        var out: [Message] = []
        for block in msg["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                if let t = block["text"] as? String, !t.isEmpty { out.append(Message(role: role, text: t, ts: ts)) }
            case "toolCall":
                out.append(tool(block["name"] as? String ?? "tool", block["arguments"] as? [String: Any], ts))
            default: continue
            }
        }
        return out
    }

    /// A tool call in one line: its name and what it works on; in short what it is for, or only the file's name.
    static func tool(_ name: String, _ input: [String: Any]?, title: String? = nil, _ ts: Double?) -> Message {
        // mcp__server__tool
        let plain: String = name.hasPrefix("mcp__") ? String(name.dropFirst(5)).replacing("__", with: ": ").replacing("_", with: " ") : name
        let label = plain.prefix(1).uppercased() + plain.dropFirst()
        func value(_ key: String) -> String? {
            (input?[key] as? String)?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(300)) }
        }
        for key in ["command", "file_path", "filePath", "path", "pattern", "url", "query", "description"] {
            guard let v = value(key) else { continue }
            let short: String? = switch key {
            case "command": value("description")
            case "file_path", "filePath", "path": v.contains("/") ? label + " " + (v as NSString).lastPathComponent : nil
            case "description": v
            default: nil
            }
            return Message(role: "tool", text: label + " " + v, title: short, ts: ts)
        }
        return Message(role: "tool", text: title.map { label + " " + $0 } ?? label, ts: ts)
    }

    /// Text Claude adds to the user's turns (reminders, local commands, interrupts): not what they typed.
    static func isSystemText(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("<system-reminder>") || t.hasPrefix("<local-command-") || t.hasPrefix("<command-")
            || t.hasPrefix("<task-notification>") || t.hasPrefix("<agent-message") || t.hasPrefix("<bash-stdout>") || t.hasPrefix("<bash-stderr>") || t.hasPrefix("[Request interrupted") || t.hasPrefix("Caveat:")
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoWhole = ISO8601DateFormatter()

    /// "2026-12-01T10:00:00.000Z", as the agents write it on every line: the formatter took most of a read. nil: another form.
    private static func utc(_ s: String) -> Double? {
        var s = s
        return s.withUTF8 { c in
            guard c.count == 24, c[4] == 0x2D, c[7] == 0x2D, c[10] == 0x54, c[13] == 0x3A, c[16] == 0x3A, c[19] == 0x2E, c[23] == 0x5A else { return nil }
            func number(_ i: Int, _ n: Int) -> Int? {
                var v = 0
                for b in c[i..<i + n] {
                    guard (0x30...0x39).contains(b) else { return nil }
                    v = v * 10 + Int(b - 0x30)
                }
                return v
            }
            guard let year = number(0, 4), let month = number(5, 2), let day = number(8, 2), let hour = number(11, 2), let minute = number(14, 2),
                  let second = number(17, 2), let ms = number(20, 3),
                  year >= 1970, (1...12).contains(month), day >= 1, day <= days(year, month), hour < 24, minute < 60, second < 60 else { return nil }
            // Years counted from March: the leap day is the last.
            let y = month > 2 ? year : year - 1, m = month > 2 ? month - 3 : month + 9
            let date = y * 365 + y / 4 - y / 100 + y / 400 + (m * 153 + 2) / 5 + day - 719_469
            return Double(((date * 24 + hour) * 60 + minute) * 60 + second) + Double(ms) / 1000
        }
    }

    private static func days(_ year: Int, _ month: Int) -> Int {
        month == 2 ? (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) ? 29 : 28) : [4, 6, 9, 11].contains(month) ? 30 : 31
    }

    /// Seconds since 1970 from an ISO 8601 string or a number (milliseconds past 1e11).
    static func timestamp(_ v: Any?) -> Double? {
        if let n = v as? Double { return n > 1e11 ? n / 1000 : n }
        guard let s = v as? String else { return nil }
        return utc(s) ?? (iso.date(from: s) ?? isoWhole.date(from: s))?.timeIntervalSince1970
    }
}
