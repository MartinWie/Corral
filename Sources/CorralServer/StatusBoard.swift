import CorralCore
import Foundation

/// Each session's status, worked out from its hooks and input as the app does (`StatusReducer`, never
/// focused), plus what the app tells about it (`meta`), for `observe` clients such as the iPhone app.
/// The app keeps its own status from the hooks; this is a read-only copy for others. Runs on the
/// server's queue.
final class StatusBoard {
    private(set) var statuses: [UUID: LiveStatus] = [:]
    private(set) var metas: [UUID: [String: String]] = [:]
    /// The permission prompt's whole tool input (JSON, `HookWire.maxToolInput`): the detail is a one-line
    /// summary, and an answer shouldn't rest on that alone.
    private var inputs: [UUID: (prompt: UUID, json: String)] = [:]
    /// Pi's confirmation up now: the hook's one-use token, and the request once this server's screen shows
    /// the selector it hashes (`review`). Only then is it offered as a prompt. Navigation and resizes bring a
    /// new token, so a found review stands; a body that never matches stops being read after `maxPiReviews`.
    private var piConfirmations: [UUID: (token: String, review: PiConfirmation?, tries: Int)] = [:]
    static let maxPiReviews = 20
    /// New for each prompt shown, any agent's: a phone's delayed Return must not reach a newer one.
    private var promptGenerations: [UUID: UUID] = [:]
    /// Claude's AskUserQuestion up now (its tool input), which `choose` may answer by its id.
    private var questions: [UUID: (id: UUID, json: String)] = [:]
    /// The transcript each session's agent last reported (Claude, Codex), for `conversation`.
    private(set) var transcripts: [UUID: String] = [:]
    /// Each session's transcript once found, and what it was looked up by (agent, path, id).
    var places: [UUID: (key: String, place: Conversation.Place)] = [:]
    /// The last `opencode export` per session and conversation: a phone asks again on every change while it watches.
    var exports: [UUID: (conversation: String, at: Date, messages: [Conversation.Message])] = [:]
    /// Changed since the last `takeChanged`.
    private var changed: Set<UUID> = []
    /// `hidden`: closed in the app but held for Undo Close.
    /// `order`: the session's place in the app's sidebar.
    static let metaKeys: Set<String> = ["title", "name", "folder", "agent", "conversation", "hidden", "order"]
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
        promptGenerations[id] = nil
        piConfirmations[id] = nil
        inputs[id] = nil
        questions[id] = nil
        transcripts[id] = nil
        places[id] = nil
        exports[id] = nil
        changed.remove(id)
    }

    func apply(_ signal: Signal, to id: UUID) {
        guard var s = statuses[id] else { return }
        let before = s
        if case .hook(let e) = signal, let path = e.transcriptPath, !path.isEmpty { transcripts[id] = path }
        StatusReducer.reduce(&s, signal, focused: false)
        if s.activity != .needsInput {
            piConfirmations[id] = nil
            promptGenerations[id] = nil
        } else if case .hook(let e) = signal {
            let pi = e.agent == .pi && e.event == "needs_input"
            if pi || before.activity != .needsInput || s.promptId != before.promptId || e.event == "PermissionRequest" {
                promptGenerations[id] = UUID()
                changed.insert(id)
            }
            if pi {
                let tag = e.notificationType ?? ""
                let token = String(tag.dropFirst("confirm:".count))
                piConfirmations[id] = tag.hasPrefix("confirm:") && PiConfirmation.nonce(token) != nil ? (token, nil, 0) : nil
            }
        }
        if case .hook(let e) = signal, e.event == "PermissionRequest", let prompt = s.promptId, let json = e.toolInput {
            inputs[id] = (prompt, json)
        } else if s.promptId != inputs[id]?.prompt {
            inputs[id] = nil
        }
        if case .hook(let e) = signal, e.event == "PermissionRequest", e.tool == "AskUserQuestion", let json = e.toolInput,
           s.activity == .needsInput {
            questions[id] = (UUID(), json)
            changed.insert(id)
        } else if questions[id] != nil, s.activity != .needsInput || s.need != .input {
            questions[id] = nil
            changed.insert(id)
        }
        // Kept whatever observers see: the reducer's bookkeeping (compaction, hooks seen) matters later.
        statuses[id] = s
        if !Self.sameForObservers(s, before) { changed.insert(id) }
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

    func takeChanged() -> [UUID] {
        defer { changed.removeAll() }
        return changed.filter { statuses[$0] != nil }
    }

    /// The Claude permission prompt up now, which `answer` may answer.
    func prompt(_ id: UUID) -> String? {
        guard let s = statuses[id], s.activity == .needsInput, s.need == .permission, s.agent == .claude else { return nil }
        return s.promptId?.uuidString
    }

    func piConfirmation(_ id: UUID) -> String? { piConfirmations[id]?.token }

    /// The token whose request the screen should be read for: none found yet, tries left.
    func piReviewDue(_ id: UUID) -> String? {
        guard let c = piConfirmations[id], c.review == nil, c.tries < Self.maxPiReviews else { return nil }
        return c.token
    }

    /// What the server's screen shows for the token (nil: not yet). False when nothing changed.
    @discardableResult
    func review(_ id: UUID, token: String, _ review: PiConfirmation?) -> Bool {
        guard let c = piConfirmations[id], c.token == token else { return false }
        piConfirmations[id] = (token, review, c.tries + 1)
        guard review != nil else { return false }
        changed.insert(id)
        return true
    }

    /// One answer per confirmation. Pi ends the prompt itself, or announces a new one if it refused.
    func dropPiConfirmation(_ id: UUID) {
        if piConfirmations.removeValue(forKey: id) != nil { changed.insert(id) }
    }

    /// The question up now and its id.
    func question(_ id: UUID) -> (id: UUID, json: String)? {
        guard let s = statuses[id], s.activity == .needsInput, s.need == .input else { return nil }
        return questions[id]
    }

    func entry(_ id: UUID) -> [String: Any]? {
        guard let s = statuses[id] else { return nil }
        var e: [String: Any] = ["session": id.uuidString, "agent": s.agent.rawValue, "activity": s.activity.rawValue,
                                "since": s.since.timeIntervalSince1970]
        if s.activity == .needsInput { e["need"] = s.need == .permission ? "permission" : "input" }
        if let d = s.detail { e["detail"] = d }
        if let t = s.title { e["title"] = t }
        if let c = s.cwd { e["cwd"] = c }
        if let p = prompt(id) {
            e["prompt"] = p
            if let i = inputs[id], i.prompt.uuidString == p { e["input"] = i.json }
        }
        if let g = promptGenerations[id] { e["promptGeneration"] = g.uuidString }
        if s.agent == .pi, s.activity == .needsInput {
            // Pi's prompts live in its terminal UI, not the transcript.
            e["terminalPrompt"] = true
            if let c = piConfirmations[id], let r = c.review {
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
        a.agent == b.agent && a.activity == b.activity && a.need == b.need && a.detail == b.detail && a.title == b.title
            && a.cwd == b.cwd && a.promptId == b.promptId
    }
}
