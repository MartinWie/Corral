import LocalAuthentication
import CorralWire
import Foundation
import Observation

/// What the server's `observe` says about one session.
nonisolated struct SessionStatus: Identifiable, Equatable, Codable {
    var id: UUID
    var agent: String
    var activity: String
    var need: String?
    var detail: String?
    var title: String?
    var cwd: String?
    var prompt: String?
    /// Changes with each prompt shown: a delayed Return goes out only while it's the same.
    var promptGeneration: String?
    /// The prompt lives in the agent's terminal UI, not its conversation.
    var terminalPrompt: Bool
    /// What answering approves, verbatim, when the server read it for us (echoed back as `reviewed`).
    var requestText: String?
    /// Labels for allow and deny, when the agent's prompt words them otherwise.
    var choices: [String]?
    /// False while the prompt's own selection would make Allow a deny.
    var canAllow: Bool
    /// The prompt's whole tool input (JSON), when the server sends it.
    var input: String?
    /// Claude's question up now (AskUserQuestion), answered with `choose` by `questionId`.
    var questions: [AskedQuestion]?
    var questionId: String?
    /// The program's process: another one after a restart under the same id.
    var pid: Int?
    var meta: [String: String]

    init?(_ e: [String: Any]) {
        guard let s = e["session"] as? String, let id = UUID(uuidString: s) else { return nil }
        self.id = id
        agent = e["agent"] as? String ?? ""
        activity = e["activity"] as? String ?? ""
        need = e["need"] as? String
        detail = e["detail"] as? String
        title = e["title"] as? String
        cwd = e["cwd"] as? String
        prompt = e["prompt"] as? String
        promptGeneration = e["promptGeneration"] as? String
        terminalPrompt = e["terminalPrompt"] as? Bool ?? false
        requestText = e["request"] as? String
        choices = (e["choices"] as? [String]).flatMap { $0.count == 2 ? $0 : nil }
        canAllow = e["canAllow"] as? Bool ?? true
        input = e["input"] as? String
        questionId = e["questionId"] as? String
        questions = (e["question"] as? String).flatMap(AskedQuestion.parse)
        pid = e["pid"] as? Int
        meta = e["meta"] as? [String: String] ?? [:]
    }

    /// To look at later: without what its prompt needs to be answered.
    var kept: Self {
        var s = self
        (s.prompt, s.promptGeneration, s.requestText, s.input, s.questions, s.questionId) = (nil, nil, nil, nil, nil, nil)
        return s
    }

    func acceptsDelayedSubmit(from original: Self) -> Bool {
        id == original.id && promptGeneration == original.promptGeneration && !asksPermission
    }

    /// What the prompt would run, in full: the command, file or address, else the whole input.
    var request: String? {
        if let requestText { return requestText }
        guard let input, let data = input.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return detail }
        // A command or an address is the whole story; a file change shows path and content (all of it).
        for key in ["command", "url"] {
            if let v = o[key] as? String, !v.isEmpty { return v }
        }
        guard let pretty = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return input }
        return String(decoding: pretty, as: UTF8.self)
    }

    /// Short enough to judge from the list; anything else is answered on the session's screen.
    var answerableInList: Bool {
        guard let r = request else { return true }
        return r.count <= 120 && !r.contains("\n")
    }

    var hidden: Bool { meta["hidden"] == "1" || meta["hidden"] == "true" }
    var name: String {
        for v in [meta["name"], meta["title"], title] { if let v, !v.isEmpty { return v } }
        if let cwd { return (cwd as NSString).lastPathComponent }
        return "Session"
    }
    var needsUser: Bool { activity == "needsInput" }
    var asksPermission: Bool { needsUser && need == "permission" && prompt != nil }
    var asksQuestion: Bool { needsUser && questionId != nil && questions != nil }
}

/// One of Claude's questions and its choices.
nonisolated struct AskedQuestion: Equatable, Codable {
    struct Option: Equatable, Codable {
        let label: String
        let detail: String
    }

    let question: String
    let header: String
    let multiSelect: Bool
    let options: [Option]

    /// AskUserQuestion's input; nil unless every question has 1…9 choices (what the server can type).
    static func parse(_ json: String) -> [AskedQuestion]? {
        guard let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let list = o["questions"] as? [[String: Any]], !list.isEmpty else { return nil }
        let parsed = list.compactMap { q -> AskedQuestion? in
            guard let text = q["question"] as? String, let raw = q["options"] as? [[String: Any]] else { return nil }
            let options = raw.compactMap { o in (o["label"] as? String).map { Option(label: $0, detail: o["description"] as? String ?? "") } }
            guard (1...9).contains(options.count) else { return nil }
            return AskedQuestion(question: text, header: q["header"] as? String ?? "", multiSelect: q["multiSelect"] as? Bool == true,
                                 options: options)
        }
        return parsed.count == list.count ? parsed : nil
    }
}

/// One machine's connection: its sessions, kept current by `observe`. Every connect gets a generation;
/// a disconnect bumps it, so a connect still waiting on Face ID (or the passcode) or SSH, or an old client's late close,
/// can't touch the current one.
@Observable
final class Remote: Identifiable {
    enum State: Equatable { case idle, connecting, ready, failed(String) }

    /// While ready, a ping this often: a dead network otherwise shows nothing.
    static let pingInterval: Duration = .seconds(30)

    /// Updated in place by the Mac's list (addresses, name): the next connect uses it, open screens keep
    /// this object.
    var machine: Machine
    var id: String { machine.id }
    /// The name given on this phone (Rename), else the Mac's.
    var nickname: String?
    var name: String { nickname ?? machine.info.name }
    private(set) var state = State.idle
    private(set) var sessions: [SessionStatus] = []
    /// How each address did in the latest connect; not there: not needed.
    private(set) var tries: [String: AddressTry] = [:]
    /// Bumped by every connection that becomes ready: open terminals attach again then.
    private(set) var connection = 0
    /// What this phone's line on the machine lets it do, as the server says at every connect.
    enum Reach: String { case watching, everything, chats }
    private(set) var reach = Reach.watching
    /// Full access: it may type.
    var canType: Bool { reach == .everything }
    /// Only the chats shared with this phone's user; remembered, so the home screen starts as it will be.
    private(set) var onlyChats: Bool
    @ObservationIgnored var onChats: () -> Void = {}

    @ObservationIgnored private var client: WireClient?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var screens: [UUID: TerminalScreen] = [:]
    /// The latest attach asked for, per session: an older one ending late must not detach it.
    @ObservationIgnored private var attaches: [UUID: Int] = [:]
    @ObservationIgnored private var attachCount = 0
    /// Per session, the last message on its way (`send`): the next one waits for its Return, or the two would merge.
    @ObservationIgnored private var sending: [UUID: (count: Int, task: Task<Bool, Never>)] = [:]
    @ObservationIgnored private var sendCount = 0
    /// Per session, the newest image or video the user saw (the "new" dot).
    var mediaSeen: [UUID: Double] = [:]
    /// Why the last try to connect failed, until one works: it is tried again and again, and what shows stays.
    private(set) var failure: String?
    /// When it was connected last, while it isn't.
    private(set) var updated: Date?
    /// When each conversation was read last.
    var readAt: [UUID: Date] = [:]
    @ObservationIgnored weak var seen: LastSeen?
    /// Face ID, if it is asked for, has passed.
    @ObservationIgnored var onUnlock: () -> Void = {}
    /// It lets this iPhone see less than before, or nothing.
    @ObservationIgnored var onNarrowed: () -> Void = {}
    /// The end of each conversation read here, so it opens with its messages.
    @ObservationIgnored var conversations: [UUID: ConversationLog] = [:]
    /// Each transcript at the last look: its file and how long it was.
    @ObservationIgnored var conversationEnds: [UUID: (file: String?, size: Int64)] = [:]
    /// Sent to an agent from here and not in its conversation yet.
    var sent: [UUID: [SentMessage]] = [:]
    /// The Mac's current pairing code for this phone and the machine ids it may keep (`machines`).
    @ObservationIgnored var onMachines: (PairingInfo, Set<String>) -> Void = { _, _ in }
    @ObservationIgnored var onReady: () -> Void = {}
    @ObservationIgnored private var ping: Task<Void, Never>?
    /// Reconnects after a drop wait 2, 4, 8… s, up to a minute; a connection that works resets it.
    @ObservationIgnored private var retries = 0
    /// The server makes the grid's previews (macOS servers): a few KB instead of the whole file.
    private(set) var makesThumbnails = false

    init(machine: Machine) {
        self.machine = machine
        onlyChats = UserDefaults.standard.bool(forKey: Self.chatsKey(machine))
    }

    private static func chatsKey(_ m: Machine) -> String { "onlyChats." + m.id }

    private func take(reach new: Reach) {
        reach = new
        guard onlyChats != (new == .chats) else { return }
        onlyChats = new == .chats
        if onlyChats {
            forgetSessions()
            UserDefaults.standard.set(true, forKey: Self.chatsKey(machine))
            onNarrowed()
        } else { UserDefaults.standard.removeObject(forKey: Self.chatsKey(machine)) }
    }

    private func forgetSessions() {
        (sessions, conversations, conversationEnds, readAt, sent) = ([], [:], [:], [:], [:])
        seen?.keep(only: [], of: owner)
    }

    var owner: LastSeen.Owner { .sessions(machine.id) }

    /// As it was when the app was left; nothing that came since is touched.
    func restore(_ m: SeenList.Machine) {
        guard connection == 0, updated == nil else { return }
        updated = m.date
        if !onlyChats { sessions = m.sessions }
    }

    var kept: SeenList.Machine? {
        (state == .ready ? .now : updated).map { .init(date: $0, sessions: onlyChats ? [] : sessions.map(\.kept)) }
    }

    var shown: [SessionStatus] { sessions.filter { !$0.hidden } }

    func connect() async {
        guard state != .connecting, state != .ready else { return }
        generation += 1
        let gen = generation
        state = .connecting
        tries = [:]
        let client = WireClient()
        client.onPush = { [weak self, weak client] m in
            guard let self, let client, self.client === client else { return }
            self.push(m)
        }
        client.onOutput = { [weak self, weak client] id, bytes in
            guard let self, let client, self.client === client else { return }
            self.screens[id]?.feed(bytes)
        }
        client.pace = { [weak self] in
            for screen in self?.screens.values.map({ $0 }) ?? [] { await screen.caughtUp() }
        }
        client.onClose = { [weak self, weak client] in
            guard let self, let client, self.client === client else { return }
            self.dropped()
        }
        do {
            let key = try await PhoneIdentity.unlock(reason: "Connect to \(machine.info.name)")
            onUnlock()
            guard gen == generation else { return }
            let hello = try await client.connect(to: machine.info, own: machine.own, key: key) { [weak self] address, how in
                guard let self, gen == self.generation else { return false }
                self.tries[address] = how
                return true
            }
            guard gen == generation else { return client.close() }
            take(reach: (hello["reach"] as? String).flatMap(Reach.init) ?? .watching)
            makesThumbnails = (hello["features"] as? [String])?.contains("media-thumb") == true
            self.client = client
            if reach != .chats {
                _ = try await client.request("observe") { [weak self] reply in
                    // Inline: pushes read after this reply are newer.
                    self?.takeSessions(reply)
                }
            }
            guard gen == generation else { return }
            state = .ready
            failure = nil
            retries = 0
            connection += 1
            startPing(client)
            fetchMachines(client)
            onReady()
        } catch {
            guard gen == generation else { return }
            self.client = nil
            client.close()
            failure = SSHLink.describe(error)
            state = .failed(SSHLink.describe(error))
            // Removed there, or its time is over: what it let this iPhone see goes too.
            if case SSHLink.LinkError.refused = error {
                forgetSessions()
                updated = nil
                onNarrowed()
            }
            if Self.retryable(error) { scheduleRetry() }
        }
    }

    /// Only from the Mac this phone paired with: servers added or removed there since the code was scanned.
    private func fetchMachines(_ client: WireClient) {
        guard machine.info.isMac else { return }
        Task { [weak self] in
            guard let r = try? await client.request("machines", closesLink: false), let self, self.client === client,
                  let info = (r["code"] as? String).flatMap(PairingInfo.init(qr:)), info.phone == self.machine.pairing,
                  let known = r["known"] as? [String] else { return }
            self.onMachines(info, Set(known))
        }
    }

    /// The network came back: try at once, the backoff starts over.
    func networkReturned() {
        // Not with Face ID out of the blue: past the unlock window the user taps Try Again.
        guard case .failed = state, PhoneIdentity.isUnlocked else { return }
        retries = 0
        Task { await connect() }
    }

    /// Worth trying again by itself: not a refused key, a wrong host key or a cancelled unlock.
    static func retryable(_ error: Error) -> Bool {
        if error is LAError || error is PhoneIdentity.IdentityError || error is WireClient.ServerError { return false }
        if error is WireClient.Closed { return true }
        if let link = error as? SSHLink.LinkError, case .unreachable = link { return true }
        return !(error is SSHLink.LinkError)
    }

    /// 2, 4, 8… s, up to a minute; cancelled by any newer connect or disconnect.
    private func scheduleRetry() {
        retries += 1
        let gen = generation
        let wait = Duration.seconds(min(60, 1 << min(retries, 6)))
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, self.generation == gen, case .failed = self.state, PhoneIdentity.isUnlocked else { return }
            await self.connect()
        }
    }

    /// The sessions stay (shown dimmed) until the next connection's list replaces them.
    func disconnect() {
        generation += 1
        ping?.cancel()
        ping = nil
        if state == .ready { updated = .now }
        let old = client
        client = nil
        old?.close()
        screens = [:]
        state = .idle
    }

    /// Pull to refresh: reconnect, or ask a working connection for the list again.
    func refresh() async {
        guard state == .ready, let client else { return await connect() }
        guard reach != .chats else { return onChats() }
        _ = try? await client.request("observe") { [weak self] reply in self?.takeSessions(reply) }
    }

    /// The `observing` list; media marks go with their sessions.
    private func takeSessions(_ reply: Message) {
        sessions = (reply["sessions"] as? [[String: Any]] ?? []).compactMap(SessionStatus.init)
        let ids = Set(sessions.map(\.id))
        mediaSeen = mediaSeen.filter { ids.contains($0.key) }
        conversations = conversations.filter { ids.contains($0.key) }
        conversationEnds = conversationEnds.filter { ids.contains($0.key) }
        readAt = readAt.filter { ids.contains($0.key) }
        sent = sent.filter { ids.contains($0.key) }
    }

    /// Allow or Deny for the prompt the phone shows; the server checks it's still that one.
    func answer(_ session: SessionStatus, allow: Bool) async throws {
        guard let client, state == .ready else { throw WireClient.Closed() }
        guard let prompt = session.prompt else { return }
        var fields: [String: Any] = ["session": session.id.uuidString, "prompt": prompt, "allow": allow]
        if let reviewed = session.requestText { fields["reviewed"] = reviewed }
        _ = try await client.request("answer", fields)
    }

    /// Claude's question answered: the chosen options' indexes, per question.
    func choose(_ session: SessionStatus, picks: [[Int]]) async throws {
        guard let id = session.questionId else { return }
        _ = try await request("choose", ["session": session.id.uuidString, "question": id, "picks": picks])
    }

    /// False when nothing could be sent (not connected, or watch-only).
    @discardableResult
    func type(_ session: UUID, _ bytes: Data) -> Bool {
        guard canType, state == .ready, let client else { return false }
        return client.input(session, bytes)
    }

    /// A message, then Return after `TypedMessage.submitDelay` (at once, the agent reads both as one paste).
    /// `failed` runs when the text couldn't go out after all (the link dropped meanwhile), `withheld` when
    /// it went out but Return didn't: the text waits in the agent's input, so it isn't offered again.
    /// `unsure`: the link died before the server confirmed the text (a dead one takes writes for a while).
    func send(message: String, to session: UUID, screen: TerminalScreen,
              failed: @escaping @MainActor @Sendable () -> Void = {},
              withheld: @escaping @MainActor @Sendable () -> Void = {},
              unsure: @escaping @MainActor @Sendable () -> Void = {}) -> Bool {
        guard canType, state == .ready, screens[session] === screen,
              let original = sessions.first(where: { $0.id == session }), !original.asksPermission else { return false }
        let before = sending[session]?.task
        sendCount += 1
        let mine = sendCount
        let shown = show(message, for: original)
        sending[session] = (mine, Task { [weak self] in
            // However it ends: one that failed holds back only what was sent before it was known.
            defer { if self?.sending[session]?.count == mine { self?.sending[session] = nil } }
            // The one before didn't go through: this one would join its text, or go out alone.
            guard await before?.value ?? true, let self else {
                self?.sent[session]?.removeAll { $0.id == shown }
                failed()
                return false
            }
            // What the message before changed doesn't hold this one back, unless a prompt came up.
            let now = self.sessions.first { $0.id == session }
            let from = before != nil && now?.promptGeneration == nil ? now ?? original : original
            let isSent = await self.deliver(message, to: session, screen: screen, from: from, failed: failed, withheld: withheld, unsure: unsure)
            if !isSent { self.sent[session]?.removeAll { $0.id == shown } }
            return isSent
        })
        return true
    }

    /// In the conversation at once, waiting. Not commands (`/`, `!`), which agents don't keep as messages.
    private func show(_ message: String, for s: SessionStatus) -> UUID? {
        let agent = s.agent.isEmpty || s.agent == "shell" ? s.meta["agent"] ?? "" : s.agent
        guard !agent.isEmpty, agent != "shell", !message.hasPrefix("/"), !message.hasPrefix("!") else { return nil }
        let end = conversationEnds[s.id], m = SentMessage(id: UUID(), text: message, file: end?.file, after: end?.size ?? 0)
        sent[s.id] = (sent[s.id] ?? []).suffix(19) + [m]
        return m.id
    }

    /// Text, then Return; false when either didn't go in.
    private func deliver(_ message: String, to session: UUID, screen: TerminalScreen, from original: SessionStatus,
                         failed: () -> Void, withheld: () -> Void, unsure: () -> Void) async -> Bool {
        // Encoding and the paste delay both yield. Never submit to a new prompt or a reattached terminal.
        func typeIfCurrent(_ bytes: Data, submit: Bool) -> Bool {
            guard screens[session] === screen, let current = sessions.first(where: { $0.id == session }),
                  current.acceptsDelayedSubmit(from: original) || (!submit && current == original) else { return false }
            return type(session, bytes)
        }
        guard typeIfCurrent(await screen.bytes(forText: message), submit: false), let client else { failed(); return false }
        // Answered in order: the text arrived. No answer closes the link.
        do { _ = try await client.request("ping") } catch { unsure(); return false }
        try? await Task.sleep(for: .seconds(TypedMessage.submitDelay))
        guard typeIfCurrent(await screen.bytes(for: .enter), submit: true) else { withheld(); return false }
        try? await Task.sleep(for: .seconds(TypedMessage.submitDelay))
        return true
    }

    /// Starts following a session's terminal: the screen exists before its snapshot is read.
    func attach(_ session: UUID, dark: Bool) async throws -> TerminalScreen {
        guard let client else { throw WireClient.Closed() }
        var made: TerminalScreen?
        attachCount += 1
        let mine = attachCount
        attaches[session] = mine
        // The screen only (no scrollback, smaller backlog): this view doesn't scroll back.
        _ = try await client.request("attach", ["session": session.uuidString, "viewport": true]) { [weak self] reply in
            guard let self else { return }
            let cols = UInt16(clamping: reply["cols"] as? Int ?? 80), rows = UInt16(clamping: reply["rows"] as? Int ?? 24)
            made = TerminalScreen(cols: cols, rows: rows, dark: dark)
            self.screens[session] = made
        }
        // Left (the view's task was cancelled) or dropped while waiting.
        guard !Task.isCancelled, self.client === client else {
            if attaches[session] == mine { detach(session) }
            // Detached meanwhile: its late reply still made a screen.
            else if attaches[session] == nil { screens[session] = nil }
            throw CancellationError()
        }
        guard let made else {
            detach(session)
            throw WireClient.ServerError(message: "This iPhone couldn’t set up the terminal.")
        }
        return made
    }

    /// Asks Corral on the Mac, through this machine's server (`app`): search, new, close, open, places.
    var reachesApp: Bool { state == .ready }

    func app(_ request: [String: Any], timeout: Duration = WireClient.timeout) async throws -> Message {
        guard reachesApp else { throw WireClient.Closed() }
        return try await self.request("app", ["request": request], timeout: timeout)
    }

    static let unreadable = WireClient.ServerError.unreadable

    /// A request that may take its time: a late one fails alone, the link stays.
    func request(_ type: String, _ fields: [String: Any], timeout: Duration = WireClient.timeout) async throws -> Message {
        guard let client, state == .ready else { throw WireClient.Closed() }
        return try await client.request(type, fields, timeout: timeout, closesLink: false)
    }

    /// Images and videos made in the session's folder (full connections only).
    func media(_ session: UUID) async throws -> MediaListing {
        let r = try await request("media", ["session": session.uuidString])
        return MediaListing(files: (r["files"] as? [[String: Any]] ?? []).compactMap(MediaFile.init),
                            truncated: r["truncated"] as? Bool ?? false, incomplete: r["incomplete"] as? Bool ?? false,
                            note: r["note"] as? String)
    }

    func mediaThumbnail(_ session: UUID, path: String, pixels: Int) async throws -> String {
        let r = try await request("media-thumb", ["session": session.uuidString, "path": path, "pixels": pixels])
        guard let data = r["data"] as? String else { throw Self.unreadable }
        return data
    }

    /// Part of one from `offset` (the server's `media-read`), still base64: decoded off the main actor.
    func mediaPart(_ session: UUID, path: String, offset: Int64) async throws -> (data: String, size: Int64, modified: Double) {
        // A part on a slow link takes longer than a ping.
        let r = try await request("media-read", ["session": session.uuidString, "path": path, "offset": offset], timeout: .seconds(60))
        guard let data = r["data"] as? String, let size = (r["size"] as? NSNumber)?.int64Value, let modified = r["modified"] as? Double else {
            throw Self.unreadable
        }
        return (data, size, modified)
    }

    var takesFiles: Bool { reach != .watching }

    func upload(_ file: OutgoingFile, from url: URL, for session: UUID?, progress: (Double) -> Void) async throws -> String {
        // A part on a slow link takes longer than a ping.
        try await Outbox.upload(file, from: url, for: session, ask: { try await request(AttachedFile.feature, $0, timeout: .seconds(60)) }, progress: progress)
    }

    /// Sent at once, so a quick reopen's attach comes after it.
    func detach(_ session: UUID) {
        screens[session] = nil
        attaches[session] = nil
        client?.send("detach", ["session": session.uuidString])
    }

    private func startPing(_ client: WireClient) {
        ping?.cancel()
        ping = Task { [weak self, weak client] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pingInterval)
                guard !Task.isCancelled, let client, self?.client === client else { return }
                // A missing answer closes the link (request timeout), which ends up in dropped().
                // Longer than other requests: a media part already being written goes first.
                _ = try? await client.request("ping", timeout: .seconds(30))
            }
        }
    }

    private func push(_ m: Message) {
        switch m.type {
        case "status":
            guard let s = SessionStatus(m.fields) else { return }
            if s.activity == "exited" { return ended(s.id) }
            if let i = sessions.firstIndex(where: { $0.id == s.id }) { sessions[i] = s } else { sessions.append(s) }
        case "exited":
            if let id = (m["session"] as? String).flatMap(UUID.init(uuidString:)) { ended(id) }
        case "size":
            guard let id = (m["session"] as? String).flatMap(UUID.init(uuidString:)),
                  let c = m["cols"] as? Int, let r = m["rows"] as? Int else { return }
            screens[id]?.resize(cols: UInt16(clamping: c), rows: UInt16(clamping: r))
        case "bots-changed":
            onChats()
        default:
            break
        }
    }

    private func ended(_ id: UUID) {
        sessions.removeAll { $0.id == id }
        screens[id] = nil
        attaches[id] = nil
        mediaSeen[id] = nil
        conversations[id] = nil
        conversationEnds[id] = nil
        sent[id] = nil
    }

    private func dropped() {
        generation += 1
        ping?.cancel()
        ping = nil
        client = nil
        screens = [:]
        if state == .ready { updated = .now }
        state = .failed("The connection closed.")
        scheduleRetry()
    }
}
