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
        /// user, assistant, tool or question.
        public var role: String
        public var text: String
        public var ts: Double?
        /// A question's parts: what was asked and, once answered, the answer.
        public var asked: [Asked]?
        /// The tool call a question came in, to match its answer (not sent).
        var callId: String?
        /// Where its line starts in the transcript: the phone merges pages by it.
        public var at: Int64?

        public init(role: String, text: String, ts: Double? = nil, asked: [Asked]? = nil) {
            self.role = role
            self.text = String(text.prefix(Conversation.maxText))
            self.ts = ts
            self.asked = asked
        }

        public var wire: [String: Any] {
            var o: [String: Any] = ["role": role, "text": text]
            if let ts { o["ts"] = ts }
            if let asked { o["asked"] = asked.map(\.wire) }
            if let at { o["at"] = at }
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
            if let p = beneath(roots.claude, path, depth: 2...2) { return p }
            // No hook yet (a resume): the id's file in any project folder.
            guard let id, UUID(uuidString: id) != nil,
                  let dirs = try? FileManager.default.contentsOfDirectory(atPath: roots.claude) else { return nil }
            for d in dirs where !d.hasPrefix(".") && FileManager.default.fileExists(atPath: "\(roots.claude)/\(d)/\(id).jsonl") {
                return Place(root: roots.claude, parts: [d, id + ".jsonl"])
            }
            return nil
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

    /// Windows one request reads at most, looking for messages (long tool output holds none).
    static let maxWindows = 16

    public struct Page: Sendable {
        /// nil: the file still has the size the phone knows.
        public var messages: [Message]?
        /// Where the page before ends (0: none earlier).
        public var start: Int64
        public var size: Int64
    }

    /// The last messages before `end`, stepping back over windows without any. `since`: the size the phone has.
    public static func read(agent: String, _ place: Place, before end: Int64? = nil, since: Int64? = nil,
                            window: Int = Conversation.window) -> Page? {
        if end == nil, let since, size(place) == since { return Page(messages: nil, start: 0, size: since) }
        func step(_ end: Int64?) -> Page? {
            autoreleasepool {
                guard let part = tail(place, before: end, window: window) else { return nil }
                let found = page(agent: agent, part.data, start: part.start, limit: since == nil ? maxMessages : maxNews)
                return Page(messages: found.messages, start: found.start, size: part.size)
            }
        }
        guard var found = step(end) else { return nil }
        for _ in 1..<maxWindows where found.messages?.isEmpty == true && found.start > 0 {
            guard let earlier = step(found.start) else { break }
            found = Page(messages: earlier.messages, start: earlier.start, size: found.size)
        }
        return found
    }

    private static func size(_ place: Place) -> Int64? {
        Beneath.open(root: place.root, parts: place.parts) { _, _, _, st in
            (st.st_mode & S_IFMT) == S_IFREG && st.st_nlink == 1 ? Int64(st.st_size) : nil
        }
    }

    /// The last `limit` messages of `data` (read from `start`), and where the first one's line
    /// starts: the page before ends there (0: none earlier).
    public static func page(agent: String, _ data: Data, start: Int64, limit: Int = maxMessages) -> (messages: [Message], start: Int64) {
        let all = parseLines(agent: agent, data, base: start)
        guard all.count > limit else { return (all, start) }
        // Whole lines: the page before ends where the first one starts.
        let first = all[all.count - limit].at
        let kept = Array(all[(all.firstIndex { $0.at == first } ?? 0)...])
        return (kept, first ?? start)
    }

    /// The messages in JSONL `data`, oldest first, the last `maxMessages`.
    public static func parse(agent: String, _ data: Data) -> [Message] {
        Array(parseLines(agent: agent, data, base: 0).suffix(maxMessages))
    }

    /// Each message and where its line starts (`base`: the data's place in the file).
    static func parseLines(agent: String, _ data: Data, base: Int64) -> [Message] {
        var out: [Message] = []
        // Claude's questions by tool call, for the answer a later line brings.
        var questions: [String: Int] = [:]
        for line in data.split(separator: 0x0A) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            let ts = timestamp(o["timestamp"])
            let found: [Message]
            switch agent {
            case "claude":
                if answer(o, into: &out, questions: questions) { continue }
                found = claude(o, ts)
            case "codex": found = codex(o, ts)
            case "pi": found = pi(o, ts)
            default: found = []
            }
            let at = base + Int64(line.startIndex - data.startIndex)
            for var m in found {
                if let id = m.callId { questions[id] = out.count }
                m.at = at
                out.append(m)
            }
        }
        return out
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
                    out.append(Message(role: "tool", text: tool(p["tool"] as? String ?? "tool", state["input"] as? [String: Any], title: state["title"] as? String), ts: ts))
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
        guard o["isSidechain"] as? Bool != true, o["isMeta"] as? Bool != true,
              let type = o["type"] as? String, type == "user" || type == "assistant",
              let message = o["message"] as? [String: Any] else { return [] }
        if let s = message["content"] as? String {
            return type == "user" && !isSystemText(s) ? [Message(role: "user", text: s, ts: ts)] : []
        }
        var out: [Message] = []
        for block in message["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                guard let t = block["text"] as? String, !t.isEmpty, !(type == "user" && isSystemText(t)) else { continue }
                out.append(Message(role: type, text: t, ts: ts))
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
                out.append(Message(role: "tool", text: tool(block["name"] as? String ?? "Tool", block["input"] as? [String: Any]), ts: ts))
            default: continue
            }
        }
        return out
    }

    /// A Claude line answering an asked question (`toolUseResult.answers`, by question text): the
    /// answers go onto that question. True when the line was that.
    private static func answer(_ o: [String: Any], into out: inout [Message], questions: [String: Int]) -> Bool {
        guard let result = o["toolUseResult"] as? [String: Any], let answers = result["answers"] as? [String: Any],
              let blocks = (o["message"] as? [String: Any])?["content"] as? [[String: Any]],
              let id = blocks.lazy.compactMap({ $0["tool_use_id"] as? String }).first, let i = questions[id],
              out.indices.contains(i) else { return false }
        for (n, a) in (out[i].asked ?? []).enumerated() {
            out[i].asked?[n].answer = answers[a.question].map { "\($0)" }
        }
        return true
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
        guard o["type"] as? String == "message", let msg = o["message"] as? [String: Any],
              let role = msg["role"] as? String, role == "user" || role == "assistant" else { return [] }
        if let s = msg["content"] as? String { return s.isEmpty ? [] : [Message(role: role, text: s, ts: ts)] }
        var out: [Message] = []
        for block in msg["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text":
                if let t = block["text"] as? String, !t.isEmpty { out.append(Message(role: role, text: t, ts: ts)) }
            case "toolCall":
                out.append(Message(role: "tool", text: tool(block["name"] as? String ?? "tool", block["arguments"] as? [String: Any]), ts: ts))
            default: continue
            }
        }
        return out
    }

    /// One line for a tool call: its name and what it works on.
    static func tool(_ name: String, _ input: [String: Any]?, title: String? = nil) -> String {
        let label = name.prefix(1).uppercased() + name.dropFirst()
        for key in ["command", "file_path", "filePath", "path", "pattern", "url", "query", "description"] {
            if let v = input?[key] as? String, !v.isEmpty {
                return label + " " + (v.split(whereSeparator: \.isNewline).first.map(String.init) ?? v).prefix(300)
            }
        }
        return title.map { label + " " + $0 } ?? label
    }

    /// Text Claude adds to the user's turns (reminders, local commands, interrupts): not what they typed.
    static func isSystemText(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("<system-reminder>") || t.hasPrefix("<local-command-") || t.hasPrefix("<command-")
            || t.hasPrefix("<task-notification>") || t.hasPrefix("[Request interrupted") || t.hasPrefix("Caveat:")
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoWhole = ISO8601DateFormatter()

    /// Seconds since 1970 from an ISO 8601 string or a number (milliseconds past 1e11).
    static func timestamp(_ v: Any?) -> Double? {
        if let n = v as? Double { return n > 1e11 ? n / 1000 : n }
        guard let s = v as? String else { return nil }
        return (iso.date(from: s) ?? isoWhole.date(from: s))?.timeIntervalSince1970
    }
}
