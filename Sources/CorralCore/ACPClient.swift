#if canImport(Darwin)
import Foundation

/// Talks with one agent over the Agent Client Protocol: JSON-RPC, a line each, on its stdio. Main queue only. What it says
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
    }

    public enum End: Equatable, Sendable { case answered(String), stopped, failed(String) }

    private struct Turn {
        /// Since the last tool it used; `before`: what it said until then.
        var text = "", before = ""
        var message: String?
        let done: (End) -> Void
    }

    public private(set) var state = State.starting
    /// The settings it offers, as they are now.
    public private(set) var options: [BotConnection.Option] = []
    /// State, a prompt, settings.
    public var onChange: () -> Void = {}
    private var process: LineProcess?
    private var nextId = 0
    private var pending: [Int: (Result<[String: Any], Problem>) -> Void] = [:]
    private var turns: [String: Turn] = [:]
    /// Questions up, the oldest first, with the id of their request.
    private var asks: [(ask: Ask, id: Any, allow: String?, deny: String?)] = []
    private var canResume = false, canLoad = false
    /// Waits until it is `ready`, or has ended.
    private var unready: [() -> Void] = []
    static let maxText = 200_000

    public struct Problem: Error, Equatable {
        public var text: String
        /// It doesn't have the conversation (any more).
        public var isGone = false

        public init(text: String, isGone: Bool = false) { (self.text, self.isGone) = (text, isGone) }
    }
    /// Its last connection may still be letting go of the conversation: asked again after this long.
    static var openAgain: TimeInterval = 2

    public init(_ argv: [String], environment: [String: String], askpass: UUID? = nil, startLimit: TimeInterval = 45) {
        do {
            process = try LineProcess(argv, environment: environment, askpass: askpass, onLine: { [weak self] in self?.take($0) },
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
                self.canResume = (can["sessionCapabilities"] as? [String: Any])?["resume"] != nil
                self.state = .ready
                self.begin()
                self.onChange()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + startLimit) { [weak self] in if self?.state == .starting { self?.end("It didn't answer.") } }
    }

    deinit { process?.stop() }

    public func stop() { end("Disconnected.") }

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
    public func open(_ known: String?, folder: String, choices: [String: String], tries: Int = 3, _ done: @escaping (Result<Opened, Problem>) -> Void) {
        // What it can do comes with its first answer.
        if state == .starting { return unready.append { [weak self] in self?.open(known, folder: folder, choices: choices, tries: tries, done) } }
        let place: [String: Any] = ["cwd": folder, "mcpServers": [Any]()]
        func set(_ session: String, new: Bool, _ r: [String: Any]) {
            options = BotConnection.Option.list(r["configOptions"])
            onChange()
            choose(options.compactMap { o in choices[o.id].flatMap { v in v != o.current && o.choices.contains { $0.value == v } ? (o.id, v) : nil } }, session) { done($0.map { Opened(session: session, isNew: new) }) }
        }
        func new() {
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
            case .failure(let p) where p.isGone: new()
            case .failure(let p):
                guard self.state == .ready, tries > 1 else { return done(.failure(p)) }
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.openAgain) { [weak self] in
                    self?.open(known, folder: folder, choices: choices, tries: tries - 1, done)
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
            // Never goes on with less care than the user chose.
            case .failure(let p): done(.failure(Problem(text: "It didn't take a setting: \(p.text)")))
            case .success(let r):
                if r["configOptions"] != nil { self.options = BotConnection.Option.list(r["configOptions"]) }
                self.choose(Array(left.dropFirst()), session, done)
            }
        }
    }

    public func say(_ text: String, in session: String, _ done: @escaping (End) -> Void) {
        guard turns[session] == nil else { return done(.failed("It is still answering.")) }
        turns[session] = Turn(done: done)
        request("session/prompt", ["sessionId": session, "prompt": [["type": "text", "text": text]]], limit: nil) { [weak self] r in
            guard let self, let turn = self.turns.removeValue(forKey: session) else { return }
            self.asks.removeAll { $0.ask.session == session }
            switch r {
            case .failure(let p): turn.done(.failed(p.text))
            case .success(let r):
                switch r["stopReason"] as? String {
                case "cancelled": turn.done(.stopped)
                case "refusal": turn.done(.failed("It declined to answer."))
                default: turn.done(.answered((turn.text.isEmpty ? turn.before : turn.text).trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
            self.onChange()
        }
    }

    /// Ends the turn there; its `done` comes with the agent's word on it.
    public func cancel(_ session: String) {
        for a in asks where a.ask.session == session { reply(a.id, ["outcome": ["outcome": "cancelled"]]) }
        asks.removeAll { $0.ask.session == session }
        send(["method": "session/cancel", "params": ["sessionId": session]])
    }

    public func isAnswering(_ session: String) -> Bool { turns[session] != nil }
    public func ask(in session: String) -> Ask? { asks.first { $0.ask.session == session }?.ask }

    /// False: it isn't up any more.
    public func answer(_ ask: Ask, allow: Bool) -> Bool {
        guard let i = asks.firstIndex(where: { $0.ask == ask }), !allow || ask.canAllow else { return false }
        let a = asks.remove(at: i)
        let choice = allow ? a.allow : a.deny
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
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { [weak self] in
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
            } else if method == "session/update", let session = params["sessionId"] as? String, let update = params["update"] as? [String: Any] {
                updated(session, update)
            }
        } else if let id = m["id"] as? Int, let done = pending.removeValue(forKey: id) {
            if let e = m["error"] as? [String: Any] {
                let text = String((e["message"] as? String ?? "It reported an error.").prefix(500)), data = (e["data"] as? String ?? "") + text
                done(.failure(Problem(text: text, isGone: e["code"] as? Int == -32002 || ["not_found", "not found"].contains { data.lowercased().contains($0) })))
            } else if m["result"] is NSNull {
                done(.failure(Problem(text: "It has nothing by that name.", isGone: true)))
            } else {
                done(.success(m["result"] as? [String: Any] ?? [:]))
            }
        }
    }

    private func updated(_ session: String, _ u: [String: Any]) {
        switch u["sessionUpdate"] as? String {
        case "agent_message_chunk":
            guard var turn = turns[session], let text = (u["content"] as? [String: Any])?["text"] as? String else { return }
            let message = u["messageId"] as? String
            if let message, let was = turn.message, was != message { (turn.before, turn.text) = (turn.text, "") }
            turn.message = message ?? turn.message
            if turn.text.utf8.count < Self.maxText { turn.text += text }
            turns[session] = turn
        // What it said before was on its way to the answer.
        case "tool_call":
            guard var turn = turns[session], !turn.text.isEmpty else { return }
            (turn.before, turn.text) = (turn.text, "")
            turns[session] = turn
        case "config_option_update":
            options = BotConnection.Option.list(u["configOptions"])
            onChange()
        default: break
        }
    }

    private func asked(_ id: Any, _ p: [String: Any]) {
        guard let session = p["sessionId"] as? String, turns[session] != nil else { return reply(id, ["outcome": ["outcome": "cancelled"]]) }
        let call = p["toolCall"] as? [String: Any] ?? [:], choices = p["options"] as? [[String: Any]] ?? []
        func option(_ kind: String) -> String? { choices.first { $0["kind"] as? String == kind }?["optionId"] as? String }
        let title = call["title"] as? String ?? "Use a tool"
        let input = (call["rawInput"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.map { String(decoding: $0, as: UTF8.self) }
        let one = title.split(whereSeparator: \.isWhitespace).joined(separator: "\u{a0}")
        // Without its input nobody can tell what the yes is for.
        let shown = input.flatMap { BotPrompt.describe(call: one + " " + $0) }
        let allow = option("allow_once"), whole = shown?.whole == true
        nextId += 1
        asks.append((Ask(session: session, text: shown?.text ?? title, whole: whole, token: "\(nextId)", canAllow: whole && allow != nil), id, allow, option("reject_once")))
        onChange()
    }
}
#endif
