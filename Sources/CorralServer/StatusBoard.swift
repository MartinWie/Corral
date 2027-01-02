import CorralCore
import Foundation

/// Each session's status, worked out from its hooks and input as the app does (`StatusReducer`, never
/// focused), plus what the app tells about it (`meta`), for `observe` clients such as the iPhone app.
/// The app keeps its own status from the hooks; this is a read-only copy for others. Runs on the
/// server's queue.
final class StatusBoard {
    private(set) var statuses: [UUID: LiveStatus] = [:]
    private(set) var metas: [UUID: [String: String]] = [:]
    /// What a session asks now, beyond its status: there exactly while it `needsInput`, new for each prompt.
    private struct Asked {
        /// Any agent's: a phone's delayed Return must not reach a newer prompt. Also the question's id for `choose`.
        let id = UUID()
        var about: About?

        enum About {
            /// Claude's permission prompt: the whole tool input (JSON, `HookWire.maxToolInput`). The detail is a
            /// one-line summary, and an answer shouldn't rest on that alone.
            case call(String)
            /// Claude's AskUserQuestion (its tool input).
            case question(String)
            /// Pi's confirmation: the hook's one-use token, and the request once this server's screen shows the
            /// selector it hashes (`review`). Only then is it offered as a prompt. Navigation and resizes bring a
            /// new token, so a found review stands; a body that never matches stops being read after `maxPiReviews`.
            case piConfirmation(token: String, review: PiConfirmation?, tries: Int)
        }
    }
    private var asked: [UUID: Asked] = [:]
    static let maxPiReviews = 20
    /// The transcript each session's agent last reported (Claude, Codex), for `conversation`.
    private(set) var transcripts: [UUID: String] = [:]
    /// Those before it in the same session (Claude's /clear starts a new one), oldest first.
    private(set) var earlier: [UUID: [String]] = [:]
    static let maxEarlier = 20
    /// Sessions whose agent took up an earlier conversation.
    private(set) var resumed: Set<UUID> = []
    /// Each session's transcript once found, and what it was looked up by (agent, path, id).
    var places: [UUID: (key: String, place: Conversation.Place)] = [:]
    /// The last `opencode export` per session and conversation: a phone asks again on every change while it watches.
    var exports: [UUID: (conversation: String, at: Date, messages: [Conversation.Message])] = [:]
    /// Changed since the last `takeChanged`.
    private var changed: Set<UUID> = []
    /// `hidden`: closed in the app but held for Undo Close.
    /// `order`: the session's place in the app's sidebar.
    /// `bot`, `botId`, `room`, `thread`: the bot's it is, and where it writes; `mute`, `quiet`: for `PushDesk`.
    /// `atWork`: its Claude background job works on, in Claude's daemon where only the app sees it.
    static let metaKeys: Set<String> = ["title", "name", "folder", "agent", "conversation", "hidden", "order", "atWork", "bot", "botId", "room", "thread", "mute", "quiet"]
    static let maxMetaValue = 1024

    func open(_ id: UUID) {
        statuses[id] = LiveStatus()
        changed.insert(id)
    }

    var nested = NestedAgents()

    /// Ended or closed: no status, no meta.
    func remove(_ id: UUID) {
        nested.forget(id)
        statuses[id] = nil
        metas[id] = nil
        asked[id] = nil
        transcripts[id] = nil
        earlier[id] = nil
        MediaMentions.forget(id)
        places[id] = nil
        resumed.remove(id)
        exports[id] = nil
        changed.remove(id)
    }

    func apply(_ signal: Signal, to id: UUID) {
        guard var s = statuses[id] else { return }
        let before = s
        // Not a nested run's (`claude -p` from the agent's own Bash tool): its conversation isn't the session's.
        if case .hook(let e) = signal, StatusReducer.accepts(s, e) {
            if let path = e.transcriptPath, !path.isEmpty {
                if let before = transcripts[id], before != path { earlier[id] = ((earlier[id] ?? []).filter { $0 != before && $0 != path } + [before]).suffix(Self.maxEarlier) }
                transcripts[id] = path
            }
            if e.event == "SessionStart" { if e.source == "resume" { resumed.insert(id) } else if e.source != "compact" { resumed.remove(id) } }
        }
        StatusReducer.reduce(&s, signal, focused: false)
        if s.activity != .needsInput {
            asked[id] = nil
        } else if let next = s.prompt, before.waiting.contains(next) {
            asked[id] = Asked(about: Self.about(next))
            changed.insert(id)
        } else if case .hook(let e) = signal, StatusReducer.accepts(before, e),
                  asked[id] == nil || s.prompt?.id != before.prompt?.id || (e.event == "PermissionRequest" && s.waiting.isEmpty)
                    || (e.agent == .pi && e.event == "needs_input") {
            asked[id] = Asked(about: s.prompt.flatMap(Self.about) ?? Self.piConfirmation(e))
            changed.insert(id)
        }
        // Kept whatever observers see: the reducer's bookkeeping (compaction, hooks seen) matters later.
        statuses[id] = s
        if !Self.sameForObservers(s, before) { changed.insert(id) }
        onChange(id, before, s)
    }

    /// A session's status, before and after.
    var onChange: (UUID, LiveStatus, LiveStatus) -> Void = { _, _, _ in }

    private static func about(_ p: Prompt) -> Asked.About? {
        p.input.map { p.call == "AskUserQuestion" ? .question($0) : .call($0) }
    }

    private static func piConfirmation(_ e: HookEvent) -> Asked.About? {
        guard e.agent == .pi, e.event == "needs_input", let tag = e.notificationType, tag.hasPrefix("confirm:") else { return nil }
        let token = String(tag.dropFirst("confirm:".count))
        return PiConfirmation.nonce(token) != nil ? .piConfirmation(token: token, review: nil, tries: 0) : nil
    }

    static let pasteStart = Data("\u{1b}[200~".utf8)
    /// Esc, also as the kitty keyboard protocol sends it (Claude turns that on).
    static let cancelKeys: Set<Data> = [Data([0x1b]), Data("\u{1b}[27u".utf8), Data("\u{1b}[27;1u".utf8)]
    static let submitKeys: Set<Data> = [Data("\u{1b}[13u".utf8), Data("\u{1b}[13;1u".utf8)]
    /// A menu choice answers a prompt as Return does (the app's `handleKey`).
    static let choiceKeys = Set("123456789ynYN".utf8)

    /// Keys typed by any client that answer a prompt, so it doesn't look open until the agent's next
    /// hook (a Deny from the phone would then interrupt the running tool). Pastes don't answer; Ctrl-C
    /// is left to hooks (it may only clear the composer).
    func typed(_ bytes: Data, into id: UUID) {
        guard let s = statuses[id], !bytes.starts(with: Self.pasteStart) else { return }
        // Pi owns the prompt lifecycle. A digit or y/n can just be text in an input field.
        if s.agent == .pi, s.activity == .needsInput {
            if !PiConfirmation.passive(bytes) { dropPiConfirmation(id) }
            return
        }
        if Self.cancelKeys.contains(bytes) {
            apply(.userCancelled, to: id)
        } else if Self.submitKeys.contains(bytes) || bytes.contains(0x0d)
                    || (s.activity == .needsInput && bytes.count == 1 && Self.choiceKeys.contains(bytes[bytes.startIndex])) {
            apply(.userSubmitted, to: id)
        }
    }

    /// Fields the app sends (`metaKeys`, strings only, cut at `maxMetaValue`); empty removes one.
    /// False when nothing changed.
    @discardableResult
    func setMeta(_ fields: [String: Any], for id: UUID) -> Bool {
        guard statuses[id] != nil else { return false }
        var m = metas[id] ?? [:]
        for (key, value) in fields where Self.metaKeys.contains(key) {
            guard let v = value as? String else { continue }
            m[key] = v.isEmpty ? nil : String(v.prefix(Self.maxMetaValue))
        }
        guard m != metas[id] ?? [:] else { return false }
        metas[id] = m.isEmpty ? nil : m
        changed.insert(id)
        return true
    }

    /// No app is left to say when the jobs end.
    func appLeft() {
        for id in metas.keys where metas[id]?["atWork"] != nil {
            metas[id]?["atWork"] = nil
            changed.insert(id)
        }
    }

    func takeChanged() -> [UUID] {
        defer { changed.removeAll() }
        return changed.filter { statuses[$0] != nil }
    }

    /// The Claude permission prompt up now, which `answer` may answer.
    func prompt(_ id: UUID) -> String? {
        guard let s = statuses[id], s.agent == .claude, s.need == .permission else { return nil }
        return s.prompt?.id?.uuidString
    }

    private func pi(_ id: UUID) -> (token: String, review: PiConfirmation?, tries: Int)? {
        if case .piConfirmation(let token, let review, let tries)? = asked[id]?.about { (token, review, tries) } else { nil }
    }

    func piConfirmation(_ id: UUID) -> String? { pi(id)?.token }

    /// The token whose request the screen should be read for: none found yet, tries left.
    func piReviewDue(_ id: UUID) -> String? {
        guard let c = pi(id), c.review == nil, c.tries < Self.maxPiReviews else { return nil }
        return c.token
    }

    /// What the server's screen shows for the token (nil: not yet). False when nothing changed.
    @discardableResult
    func review(_ id: UUID, token: String, _ review: PiConfirmation?) -> Bool {
        guard let c = pi(id), c.token == token else { return false }
        asked[id]?.about = .piConfirmation(token: token, review: review, tries: c.tries + 1)
        guard review != nil else { return false }
        changed.insert(id)
        return true
    }

    /// One answer per confirmation. Pi ends the prompt itself, or announces a new one if it refused.
    func dropPiConfirmation(_ id: UUID) {
        guard pi(id) != nil else { return }
        asked[id]?.about = nil
        changed.insert(id)
    }

    /// The question up now and its id.
    func question(_ id: UUID) -> (id: UUID, json: String)? {
        guard let a = asked[id], case .question(let json)? = a.about else { return nil }
        return (a.id, json)
    }

    func entry(_ id: UUID) -> [String: Any]? {
        guard let s = statuses[id] else { return nil }
        let atWork = metas[id]?["atWork"] != nil && (s.activity == .idle || s.activity == .done)
        var e: [String: Any] = ["session": id.uuidString, "agent": s.agent.rawValue, "activity": (atWork ? .working : s.activity).rawValue,
                                "since": s.since.timeIntervalSince1970]
        if s.activity == .needsInput { e["need"] = s.need == .permission ? "permission" : "input" }
        if !atWork, let d = s.detail { e["detail"] = d }
        if let t = s.title { e["title"] = t }
        if let c = s.cwd { e["cwd"] = c }
        if let p = prompt(id) {
            e["prompt"] = p
            if case .call(let json)? = asked[id]?.about { e["input"] = json }
        }
        if let a = asked[id] { e["promptGeneration"] = a.id.uuidString }
        if s.agent == .pi, s.activity == .needsInput {
            // Pi's prompts live in its terminal UI, not the transcript.
            e["terminalPrompt"] = true
            if let c = pi(id), let r = c.review {
                e["need"] = "permission"
                e["prompt"] = c.token
                e["request"] = r.text
                e["choices"] = ["Yes", "No"]
                if !r.yesSelected { e["canAllow"] = false }
            }
        }
        if let q = question(id) {
            e["question"] = q.json
            e["questionId"] = q.id.uuidString
        }
        if let m = metas[id] { e["meta"] = m }
        return e
    }

    /// Unread and hook bookkeeping aren't shown to observers: no push for them.
    static func sameForObservers(_ a: LiveStatus, _ b: LiveStatus) -> Bool {
        a.agent == b.agent && a.phase == b.phase && a.title == b.title && a.cwd == b.cwd
    }
}
