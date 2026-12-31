import Foundation

/// Talks with one agent over the Agent Client Protocol: JSON-RPC, a line each, on its stdio. Used on `queue` only. What it says
/// is data: it is shown, and it gets no files or terminals of this Mac.
public final class ACPClient {
    public enum State: Equatable, Sendable {
        case starting, ready
        /// For good: a new client starts over.
        case ended(String)
    }

    public struct Opened: Equatable, Sendable {
        public var session: String
        /// It knows nothing yet.
        public var isNew: Bool
    }

    public struct Ask: Equatable, Sendable {
        public var session: String
        public var text: String
        /// All of it is shown.
        public var whole: Bool
        /// Tells it from another with the same text.
        public var token: String
        /// It offers a yes for just this once.
        public var canAllow: Bool
        /// Not a permission but a question: its answers. nil: a permission.
        public var answers: [String]?
        /// It only asks something: nothing runs with an answer.
        public var isHarmless = false
    }

    public enum Answer: Equatable, Sendable {
        case allow, deny
        /// One of `Ask.answers`.
        case pick(Int)
    }

    /// `gone`: it no longer has the conversation, and nothing was told.
    public enum End: Equatable, Sendable { case answered(String), stopped, failed(String), gone }

    private struct Turn {
        /// Since the last tool it used; `before`: what it said until then.
        var text = "", before = ""
        var message: String?
        var isCancelled = false
        /// The agent has the message; until then its files are being read.
        var isTold = false
        /// It has done something with it: told again, it would do that twice.
        var hasBegun = false
        /// What it said was too long to keep.
        var isCut = false
        let id = UUID()
        let done: (End) -> Void
    }

    private struct Question {
        let ask: Ask, id: Any, call: String?
        /// What it calls each answer.
        let allow: [String], deny: String?
    }

    public private(set) var state = State.starting
    /// The settings it offers, as they are now.
    public private(set) var options: [BotConnection.Option] = []
    /// State, a prompt, settings.
    public var onChange: () -> Void = {}
    private let queue: DispatchQueue
    private var process: LineProcess?
    private var nextId = 0
    private var pending: [Int: (Result<[String: Any], Problem>) -> Void] = [:]
    private var turns: [String: Turn] = [:]
    /// Questions up, the oldest first, with the id of their request.
    private var asks: [Question] = []
    private var canResume = false, canLoad = false, canSee = false
    /// Waits until it is `ready`, or has ended.
    private var unready: [() -> Void] = []
    static let maxText = 50_000, maxTitle = 500, maxAsks = 20
    static let cutMark = "…\n\n(Cut here: it is too long for the chat.)"

    public struct Problem: Error, Equatable {
        public var text: String
        /// It doesn't have the conversation (any more).
        public var isGone = false
        var code: Int?

        public init(text: String, isGone: Bool = false) { (self.text, self.isGone) = (text, isGone) }
        init(text: String, isGone: Bool, code: Int?) { (self.text, self.isGone, self.code) = (text, isGone, code) }
    }
    /// Its last connection may still be letting go of the conversation: asked again after this long.
    static var openAgain: TimeInterval = 2

    public init(_ argv: [String], environment: [String: String], askpass: UUID? = nil, startLimit: TimeInterval = 45, queue: DispatchQueue = .main) {
        self.queue = queue
        do {
            process = try LineProcess(argv, environment: environment, askpass: askpass, queue: queue, onLine: { [weak self] in self?.take($0) },
                                      onEnd: { [weak self] status, said in self?.end(Self.reason(status, said)) })
        } catch {
            state = .ended("Couldn't start: \(error.localizedDescription)")
            return
        }
        request("initialize", ["protocolVersion": 1, "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
                               "clientInfo": ["name": "corral", "version": "1"]]) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let p): self.end(p.text)
            case .success(let r):
                guard r["protocolVersion"] as? Int == 1 else { return self.end("It speaks another version of the protocol.") }
                let can = r["agentCapabilities"] as? [String: Any] ?? [:]
                self.canLoad = can["loadSession"] as? Bool == true
                self.canSee = (can["promptCapabilities"] as? [String: Any])?["image"] as? Bool == true
                self.canResume = (can["sessionCapabilities"] as? [String: Any])?["resume"] != nil
                self.state = .ready
                self.begin()
                self.onChange()
            }
        }
        queue.asyncAfter(deadline: .now() + startLimit) { [weak self] in if self?.state == .starting { self?.end("It didn't answer.") } }
    }

    deinit { process?.stop() }

    /// `now`: this process ends too.
    public func stop(now: Bool = false) {
        if now { process?.endNow() }
        end("Disconnected.")
    }

    private func end(_ why: String) {
        if case .ended = state { return }
        state = .ended(why)
        process?.stop()
        process = nil
        let (waiting, open) = (pending.values, turns.values)
        (pending, turns, asks) = ([:], [:], [])
        waiting.forEach { $0(.failure(Problem(text: why))) }
        open.forEach { $0.done(.failed(why)) }
        begin()
        onChange()
    }

    private func begin() {
        let all = unready
        unready = []
        all.forEach { $0() }
    }

    /// Why it ended, from what it, docker or ssh wrote last.
    static func reason(_ status: Int32, _ said: String) -> String {
        let lines = said.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if said.contains("No such container") || said.contains("is not running") { return "Its container isn't running." }
        if status == 127 || status == 126 { return "Its program isn't there any more." }
        return "Its connection ended" + (lines.last.map { ": " + String($0.prefix(300)) } ?? ".")
    }

    // MARK: Conversations

    /// `known`: goes on with that conversation, or with a new one only if the agent says it no longer has it. Answers which it is.
    /// `orNew` false: only that one.
    public func open(_ known: String?, orNew: Bool = true, folder: String, choices: [String: String], tries: Int = 3, _ done: @escaping (Result<Opened, Problem>) -> Void) {
        // What it can do comes with its first answer.
        if state == .starting { return unready.append { [weak self] in self?.open(known, orNew: orNew, folder: folder, choices: choices, tries: tries, done) } }
        let place: [String: Any] = ["cwd": folder, "mcpServers": [Any]()]
        func set(_ session: String, new: Bool, _ r: [String: Any]) {
            let listed = r["configOptions"] != nil
            if listed { options = BotConnection.Option.list(r["configOptions"]) }
            onChange()
            var left: [(String, String)] = []
            for (id, value) in choices.sorted(by: { $0.key < $1.key }) {
                // Never goes on with less care than the user chose. Not listed: it says itself whether it takes it.
                if listed {
                    guard let o = options.first(where: { $0.id == id }), o.choices.contains(where: { $0.value == value }) else {
                        return done(.failure(Problem(text: "It no longer offers the setting “\(id): \(value)”. Choose another in the bot's settings.")))
                    }
                    if o.current == value { continue }
                }
                left.append((id, value))
            }
            choose(left, session) { done($0.map { Opened(session: session, isNew: new) }) }
        }
        func new() {
            guard orNew else { return done(.failure(Problem(text: "It no longer has that conversation.", isGone: true))) }
            request("session/new", place) { r in
                switch r {
                case .failure(let p): done(.failure(p))
                case .success(let r): (r["sessionId"] as? String).map { set($0, new: true, r) } ?? done(.failure(Problem(text: "It didn't start a conversation.")))
                }
            }
        }
        guard let known, canResume || canLoad else { return new() }
        // Load first: a resume may start a new one without a word (Hermes).
        request(canLoad ? "session/load" : "session/resume", place.merging(["sessionId": known]) { $1 }) { [weak self] r in
            guard let self else { return }
            switch r {
            case .success(let r): set(known, new: false, r)
            case .failure(let p) where p.isGone || p.code == Self.invalid: new()
            case .failure(let p):
                guard self.state == .ready, tries > 1 else { return done(.failure(p)) }
                queue.asyncAfter(deadline: .now() + Self.openAgain) { [weak self] in
                    self?.open(known, orNew: orNew, folder: folder, choices: choices, tries: tries - 1, done)
                }
            }
        }
    }

    /// One after the other: each answer lists the settings anew.
    private func choose(_ left: [(String, String)], _ session: String, _ done: @escaping (Result<Void, Problem>) -> Void) {
        guard let (id, value) = left.first else { return done(.success(())) }
        request("session/set_config_option", ["sessionId": session, "configId": id, "value": value]) { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let p): done(.failure(Problem(text: "It didn't take a setting: \(p.text)")))
            case .success(let r):
                if r["configOptions"] != nil { self.options = BotConnection.Option.list(r["configOptions"]) }
                self.choose(Array(left.dropFirst()), session, done)
            }
        }
    }

    private static let preparing = DispatchQueue(label: "corral.agent.attachments", qos: .userInitiated)

    /// `files`: their contents go along as far as the agent takes them; `left` gets those of which it only knows the name.
    public func say(_ text: String, files: [AttachedFile] = [], in session: String, left: @escaping ([AttachedFile]) -> Void = { _ in }, _ done: @escaping (End) -> Void) {
        guard turns[session] == nil else { return done(.failed("It is still answering.")) }
        let turn = Turn(done: done), said: [String: Any] = ["type": "text", "text": text]
        turns[session] = turn
        guard !files.isEmpty else { return prompt([said], in: session) }
        #if canImport(Darwin)
        Self.preparing.async { [canSee, queue] in
            let ready = AgentAttachments.prepare(files, images: canSee)
            queue.async { [weak self] in
                guard let self, self.turns[session]?.id == turn.id else { return }
                if !ready.left.isEmpty { left(ready.left) }
                self.prompt([said] + ready.blocks, in: session)
            }
        }
        #else
        left(files)
        prompt([said], in: session)
        #endif
    }

    private func prompt(_ blocks: [[String: Any]], in session: String) {
        turns[session]?.isTold = true
        request("session/prompt", ["sessionId": session, "prompt": blocks], limit: nil) { [weak self] r in
            guard let self, let turn = self.turns.removeValue(forKey: session) else { return }
            self.asks.removeAll { $0.ask.session == session }
            switch r {
            case .failure(let p): turn.done(p.isGone && !turn.hasBegun ? .gone : .failed(p.text))
            case .success(let r):
                switch r["stopReason"] as? String {
                case "cancelled": turn.done(.stopped)
                case "refusal": turn.done(.failed("It declined to answer."))
                default:
                    let last = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    turn.done(.answered((last.isEmpty ? turn.before.trimmingCharacters(in: .whitespacesAndNewlines) : last) + (turn.isCut ? Self.cutMark : "")))
                }
            }
            self.onChange()
        }
    }

    /// Ends the turn there; its `done` comes with the agent's word on it.
    public func cancel(_ session: String) {
        if let turn = turns[session], !turn.isTold {
            turns[session] = nil
            turn.done(.stopped)
            return onChange()
        }
        turns[session]?.isCancelled = true
        for a in asks where a.ask.session == session { reply(a.id, ["outcome": ["outcome": "cancelled"]]) }
        asks.removeAll { $0.ask.session == session }
        send(["method": "session/cancel", "params": ["sessionId": session]])
    }

    public var isAnswering: Bool { !turns.isEmpty }
    /// The turn that runs in `session`.
    public func turn(in session: String) -> UUID? { turns[session]?.id }
    public func ask(in session: String) -> Ask? { asks.first { $0.ask.session == session }?.ask }

    /// False: it isn't up any more.
    public func answer(_ ask: Ask, _ answer: Answer) -> Bool {
        guard let i = asks.firstIndex(where: { $0.ask == ask }) else { return false }
        let a = asks[i], choice: String?
        switch answer {
        case .deny: choice = a.deny
        case .allow:
            guard ask.canAllow else { return false }
            choice = a.allow.first
        case .pick(let n):
            guard ask.answers != nil, a.allow.indices.contains(n) else { return false }
            choice = a.allow[n]
        }
        asks.remove(at: i)
        reply(a.id, ["outcome": choice.map { ["outcome": "selected", "optionId": $0] } ?? ["outcome": "cancelled"]])
        onChange()
        return true
    }

    // MARK: Lines

    private func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message.merging(["jsonrpc": "2.0"]) { $1 }) else { return }
        data.append(10)
        process?.send(data)
    }

    private func reply(_ id: Any, _ result: [String: Any]) { send(["id": id, "result": result]) }

    private func request(_ method: String, _ params: [String: Any], limit: TimeInterval? = 60, _ done: @escaping (Result<[String: Any], Problem>) -> Void) {
        if case .ended(let why) = state { return done(.failure(Problem(text: why))) }
        nextId += 1
        let id = nextId
        pending[id] = done
        send(["id": id, "method": method, "params": params])
        guard let limit else { return }
        queue.asyncAfter(deadline: .now() + limit) { [weak self] in
            self?.pending.removeValue(forKey: id)?(.failure(Problem(text: "It didn't answer.")))
        }
    }

    private func take(_ line: Data) {
        guard let m = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let params = m["params"] as? [String: Any] ?? [:]
        if let method = m["method"] as? String {
            if let id = m["id"] {
                guard method == "session/request_permission" else {
                    return send(["id": id, "error": ["code": -32601, "message": "Not offered"]])
                }
                asked(id, params)
            } else if method == "$/cancel_request", let id = params["requestId"] {
                settled { "\($0.id)" == "\(id)" }
            } else if method == "session/update", let session = params["sessionId"] as? String, let update = params["update"] as? [String: Any] {
                updated(session, update)
            }
        } else if let id = m["id"] as? Int, let done = pending.removeValue(forKey: id) {
            if let e = m["error"] as? [String: Any] {
                let text = String((e["message"] as? String ?? "It reported an error.").prefix(500)), code = e["code"] as? Int
                done(.failure(Problem(text: text, isGone: code == -32002 || Self.isGone(text) || Self.isGone(e["data"] as? String ?? ""), code: code)))
            } else if m["result"] is NSNull {
                done(.failure(Problem(text: "It has nothing by that name.", isGone: true)))
            } else {
                done(.success(m["result"] as? [String: Any] ?? [:]))
            }
        }
    }

    private static let invalid = -32602

    /// A model or a file can be missing too: only the conversation counts.
    static func isGone(_ text: String) -> Bool {
        let text = text.lowercased().replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text == "not found" || text.contains("not found") && (text.contains("session") || text.contains("conversation"))
    }

    /// Answered elsewhere, or no longer asked.
    private func settled(_ which: (Question) -> Bool) {
        let before = asks.count
        asks.removeAll(where: which)
        if asks.count != before { onChange() }
    }

    private static let doings: Set = ["agent_message_chunk", "agent_thought_chunk", "tool_call", "tool_call_update", "plan"]

    private func updated(_ session: String, _ u: [String: Any]) {
        if turns[session]?.isTold == true, Self.doings.contains(u["sessionUpdate"] as? String ?? "") { turns[session]!.hasBegun = true }
        switch u["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard var turn = turns[session], let text = (u["content"] as? [String: Any])?["text"] as? String else { return }
            let message = u["messageId"] as? String
            if let message, let was = turn.message, was != message { (turn.before, turn.text, turn.isCut) = (turn.text, "", false) }
            turn.message = message ?? turn.message
            let room = Self.maxText - turn.text.utf8.count
            var size = 0
            turn.text += text.prefix { size += $0.utf8.count; return size <= room }
            if text.utf8.count > room { turn.isCut = true }
            turns[session] = turn
        // What it said before was on its way to the answer.
        case "tool_call":
            guard var turn = turns[session], !turn.text.isEmpty else { return }
            (turn.before, turn.text, turn.isCut) = (turn.text, "", false)
            turns[session] = turn
        case "tool_call_update":
            guard let call = u["toolCallId"] as? String, ["completed", "failed"].contains(u["status"] as? String) else { return }
            settled { $0.call == call && $0.ask.session == session }
        case "config_option_update":
            let new = BotConnection.Option.list(u["configOptions"])
            guard new != options else { return }
            options = new
            onChange()
        default: break
        }
    }

    private func asked(_ id: Any, _ p: [String: Any]) {
        // A few at once are parallel tools; more is one that has lost its way.
        guard let session = p["sessionId"] as? String, let turn = turns[session], !turn.isCancelled, asks.count(where: { $0.ask.session == session }) < Self.maxAsks else {
            return reply(id, ["outcome": ["outcome": "cancelled"]])
        }
        turns[session]!.hasBegun = true
        let call = p["toolCall"] as? [String: Any] ?? [:], choices = p["options"] as? [[String: Any]] ?? []
        func options(_ kind: String) -> [(id: String, name: String)] {
            choices.compactMap { o in o["kind"] as? String == kind ? (o["optionId"] as? String).map { ($0, o["name"] as? String ?? $0) } : nil }
        }
        let yes = options("allow_once"), input = call["rawInput"] as? [String: Any] ?? [:]
        // Several answers, or Hermes' question: a yes would pick one of them.
        let asks = yes.count > 1 || input["question"] is String
        let shown = Self.describe(call, input, asks: asks)
        var ask = Ask(session: session, text: shown.text, whole: shown.whole, token: UUID().uuidString, canAllow: shown.whole && !asks && yes.count == 1,
                      answers: asks ? yes.map { $0.name } : nil)
        // As Hermes asks: nothing in it but the question. A tool that takes one ("ask the database") has a title of its own.
        if let q = input["question"] as? String, Set(input.keys).isSubset(of: ["question", "choices"]), call["title"] as? String == q { ask.isHarmless = asks }
        self.asks.append(Question(ask: ask, id: id, call: call["toolCallId"] as? String, allow: yes.map { $0.id }, deny: options("reject_once").first?.id))
        onChange()
    }

    /// What a yes is for. Its input is what will run: without one, or with something that can't be shown, it isn't whole.
    private static func describe(_ call: [String: Any], _ input: [String: Any], asks: Bool) -> (text: String, whole: Bool) {
        let title = call["title"] as? String ?? "Use a tool", short = String(title.prefix(maxTitle))
        let content = call["content"] as? [[String: Any]] ?? []
        // Input of another shape can't be shown.
        var texts: [String] = [], whole = call["rawInput"] == nil || call["rawInput"] is NSNull || call["rawInput"] is [String: Any]
        for c in content {
            switch c["type"] as? String {
            case "content":
                if let t = (c["content"] as? [String: Any])?["text"] as? String { texts.append(t) } else { whole = false }
            case "diff":
                // Mostly its input says what changes; else the new text does.
                let path = c["path"] as? String ?? "?", new = c["newText"] as? String ?? "?"
                if !says(input, new) { texts.append("\(path):\n\(new)") } else if !title.contains(path) { texts.append(path) }
            default: whole = false
            }
        }
        if asks {
            let question = input["question"] as? String ?? title
            return (String(([question] + texts.filter { $0 != question && $0 != title }).joined(separator: "\n").prefix(8_000)), whole)
        }
        // "arguments" of its own: their fields.
        var fields: [String: Any] = [:]
        for (key, value) in input {
            if let inner = value as? [String: Any], !inner.isEmpty { for (k, v) in inner { fields["\(key).\(k)"] = v } } else { fields[key] = value }
        }
        // Mostly the input once more.
        for (i, t) in texts.filter({ !repeats($0, input) }).enumerated() { fields[i == 0 ? "note" : "note \(i + 1)"] = t }
        guard !fields.isEmpty, let json = try? JSONSerialization.data(withJSONObject: fields) else { return (short, false) }
        let one = short.split(whereSeparator: \.isWhitespace).joined(separator: "\u{a0}")
        guard let all = BotPrompt.describe(call: one + " " + String(decoding: json, as: UTF8.self), maxText: 8_000, maxLines: 160) else { return (short, false) }
        return (all.text, all.whole && whole && short == title)
    }

    private static func says(_ input: [String: Any], _ text: String) -> Bool {
        input.values.contains { ($0 as? String)?.contains(text) ?? ($0 as? [String: Any]).map { says($0, text) } ?? false }
    }

    private static func repeats(_ text: String, _ input: [String: Any]) -> Bool {
        var rest = text
        for v in input.values.compactMap({ $0 as? String }).sorted(by: { $0.count > $1.count }) where !v.isEmpty { rest = rest.replacingOccurrences(of: v, with: "") }
        return rest.allSatisfy { $0.isWhitespace || $0 == "$" || $0 == ":" }
    }
}
