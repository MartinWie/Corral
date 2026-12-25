import AppKit
import CorralCore
import CryptoKit

/// Runs the bots: seats each one in a session per chat, channel and thread, types it what was said,
/// posts how its turn ended, and wakes the bots a reply mentions. Event-driven: everything here follows
/// from a message, a hook or a status change.
final class BotManager {
    unowned let manager: SessionManager
    let store: BotStore
    /// Something changed: messages, bots, or what a seat is doing.
    private var observers: [() -> Void] = []
    /// Whether that place is on screen in the key window (the chat window sets it).
    var isShown: (BotPlace) -> Bool = { _ in false }
    /// What is known about a seat's session beyond its status; dropped with each new turn.
    private struct Memo {
        /// The closing message from its Stop hook, until the turn's end is handled.
        var reply: String?
        /// It asked again while a permission prompt was up.
        var crowded = false
        /// Closes it when nobody writes.
        var idle: DispatchWorkItem?
    }
    private var memos: [UUID: Memo] = [:]
    /// Times bots woke each other, per message of the user's.
    private var handed: [UUID: Int] = [:]
    /// A seat's session closes after this long without a message; the next one resumes it.
    static var idleClose: TimeInterval = 15 * 60
    /// PI and OpenCode may still be writing the closing message when they report the end.
    static var readRetry: TimeInterval = 0.6
    /// A closed session's process gets this long to end: resumed sooner, its exit report would reach the new one.
    var restartDelay: TimeInterval = 3
    /// After Stop: an agent still at work then is ended; its next message resumes it.
    var stopGrace: TimeInterval = 4
    /// A message the agent hasn't taken up by then: said so, as its terminal may wait for the user (a login).
    var startNotice: TimeInterval = 60
    static let folderName = "Bots"

    init(manager: SessionManager, store: BotStore) {
        self.manager = manager
        self.store = store
        manager.observe { [weak self] change in
            guard let self else { return }
            switch change {
            case .status(let id): self.statusChanged(id)
            case .structure: self.sessionsChanged()
            default: break
            }
        }
    }

    func observe(_ fn: @escaping () -> Void) { observers.append(fn) }
    private func changed() { observers.forEach { $0() } }

    // MARK: Lookups

    var bots: [Bot] { store.state.bots }
    var channels: [BotChannel] { store.state.channels }
    func bot(_ id: UUID?) -> Bot? { id.flatMap { id in bots.first { $0.id == id } } }
    func channel(_ id: UUID) -> BotChannel? { channels.first { $0.id == id } }
    func members(_ channel: BotChannel) -> [Bot] { channel.members.compactMap { bot($0) } }
    func access(_ bot: Bot) -> BotAccess { Bot.asks(bot.agent) ? bot.access ?? manager.workspace.settings.botAccess : .full }
    func unread(_ room: UUID) -> Int { store.state.unread[room.uuidString] ?? 0 }
    /// Agents a bot can run here.
    var agents: [AgentKind] { AgentKind.allCases.filter { $0 != .shell && manager.installedAgents.contains($0) } }

    func seats(_ place: BotPlace) -> [BotSeat] { store.state.seats.filter { $0.place == place } }
    func seat(session id: UUID) -> BotSeat? { store.state.seats.first { $0.session == id } }

    private func index(_ bot: UUID, _ place: BotPlace) -> Int? { store.state.seats.firstIndex { $0.bot == bot && $0.place == place } }

    private func edit(_ bot: UUID, _ place: BotPlace, _ body: (inout BotSeat) -> Void) {
        store.change { s in
            if let i = s.seats.firstIndex(where: { $0.bot == bot && $0.place == place }) {
                body(&s.seats[i])
            } else {
                var seat = BotSeat(bot: bot, place: place)
                body(&seat)
                s.seats.append(seat)
            }
        }
    }

    /// What a seat shows while its turn runs.
    enum Work: Equatable {
        case queued, starting, working
        /// Asks something its terminal answers.
        case asking(String)
        case waiting(BotPrompt)
    }

    func work(_ seat: BotSeat) -> Work? {
        guard seat.running != nil else { return seat.queue.isEmpty ? nil : .queued }
        guard let id = seat.session, let ls = manager.live[id] else { return .starting }
        if ls.status.activity == .needsInput {
            return prompt(id, ls.status).map { .waiting($0) } ?? .asking(ls.status.detail ?? "")
        }
        return seat.hasStarted ? .working : .starting
    }

    private func prompt(_ id: UUID, _ s: LiveStatus) -> BotPrompt? {
        let detail = s.detail ?? ""
        if s.prompt?.kind == .trust { return BotPrompt(text: detail, canAllow: true) }
        guard s.need == .permission else { return nil }
        // Several at once: which one the terminal shows first isn't known.
        let single = memos[id]?.crowded != true
        if let token = SessionManager.promptToken(s) {
            guard let call = s.prompt?.call.flatMap(BotPrompt.describe) else { return BotPrompt(text: detail, token: token, canAllow: false) }
            return BotPrompt(text: SessionManager.shown(call.text, limit: .max), token: token, canAllow: call.whole && single)
        }
        return BotPrompt(text: SessionManager.shown(detail), canAllow: s.agent == .opencode && single && !detail.hasSuffix("…"))
    }

    // MARK: Bots and channels

    /// Adds or updates a bot and its SOUL.md. Its sessions take changes with their next message (`setup`).
    func save(_ bot: Bot, soul: String) throws {
        var bot = bot
        bot.name = Bot.cleanName(bot.name)
        if bot.folder.isEmpty { bot.folder = store.freeFolder(for: bot.name) }
        try store.writeSoul(soul, of: bot)
        let before = self.bot(bot.id)?.picture
        store.change { s in
            if let i = s.bots.firstIndex(where: { $0.id == bot.id }) { s.bots[i] = bot } else { s.bots.append(bot) }
        }
        if before != bot.picture { store.retire(picture: before) }
        changed()
    }

    /// `name` is free: mentions need to tell bots apart.
    func nameTaken(_ name: String, except id: UUID?) -> Bool {
        let name = Bot.cleanName(name)
        return name.caseInsensitiveCompare("everyone") == .orderedSame
            || bots.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func save(_ channel: BotChannel) {
        store.change { s in
            if let i = s.channels.firstIndex(where: { $0.id == channel.id }) { s.channels[i] = channel } else { s.channels.append(channel) }
        }
        // Who left stops there.
        dropSeats { $0.place.room == channel.id && !channel.members.contains($0.bot) }
        changed()
    }

    func delete(bot id: UUID) {
        guard let bot = bot(id) else { return }
        dropSeats { $0.bot == id }
        store.change { s in
            s.bots.removeAll { $0.id == id }
            s.unread[id.uuidString] = nil
            for i in s.channels.indices {
                s.channels[i].members.removeAll { $0 == id }
                if s.channels[i].lead == id { s.channels[i].lead = nil }
            }
        }
        store.retire(folder: bot, room: id)
        store.retire(picture: bot.picture)
        changed()
    }

    func delete(channel id: UUID) {
        dropSeats { $0.place.room == id }
        store.change { s in
            s.channels.removeAll { $0.id == id }
            s.unread[id.uuidString] = nil
        }
        store.retire(room: id)
        changed()
    }

    private func dropSeats(_ which: (BotSeat) -> Bool) {
        let gone = store.state.seats.filter(which)
        store.change { s in s.seats.removeAll(where: which) }
        for id in gone.compactMap(\.session) {
            forget(id)
            if manager.live[id] != nil || manager.isPendingRestore(id) { manager.close(id) }
            manager.forget(id)
        }
    }

    private func forget(_ session: UUID) {
        memos.removeValue(forKey: session)?.idle?.cancel()
    }

    // MARK: Talking

    func messages(_ place: BotPlace) -> [BotMessage] { store.messages(place) }

    func markSeen(_ place: BotPlace) {
        guard unread(place.room) > 0 else { return }
        store.change { $0.unread[place.room.uuidString] = nil }
        changed()
    }

    /// The user says `text`: posted, and handed to whoever answers there.
    func post(_ text: String, in place: BotPlace) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let message = BotMessage(text: text, thread: place.thread)
        let roots = Set(store.state.seats.flatMap { ($0.queue + [$0.current].compactMap { $0 }).map(\.root) })
        handed = handed.filter { roots.contains($0.key) }
        let before = store.messages(place)
        store.append(message, to: place.room)
        let to: [UUID]
        if let channel = channel(place.room) {
            to = BotTalk.answering(text, in: channel, bots: bots, thread: place.thread == nil ? [] : before)
            if to.isEmpty { notice("Nobody was asked. Mention a bot with @, or give the channel a lead.", in: place) }
        } else {
            to = [place.room]
        }
        for id in to { enqueue(id, place, .init(message: message.id)) }
        changed()
    }

    private func notice(_ text: String, in place: BotPlace, bot: UUID? = nil) {
        store.append(BotMessage(bot: bot, name: self.bot(bot)?.name, text: text, thread: place.thread, notice: true), to: place.room)
    }

    private func enqueue(_ bot: UUID, _ place: BotPlace, _ turn: BotSeat.Turn) {
        edit(bot, place) { $0.queue.append(turn) }
        pump(bot, place)
    }

    /// Interrupts every bot at work there and drops what waits.
    func stop(_ place: BotPlace) {
        for seat in seats(place) where seat.running != nil || !seat.queue.isEmpty {
            edit(seat.bot, place) { $0.queue = []; $0.phase = .idle; $0.seen = seat.running?.message ?? $0.seen }
            if seat.running != nil { notice("Stopped.", in: place, bot: seat.bot) }
            guard seat.running != nil, let id = seat.session, let ls = manager.live[id] else { continue }
            forget(id)
            guard seat.hasStarted, ls.launch == nil else {
                // Its prompt is on the command line: only ending it takes that back.
                manager.close(id)
                continue
            }
            // Claude reports no end after an interrupt: its screen is looked at.
            manager.scheduleInterruptChecks(id)
            _ = ls.terminal.perform(binding: "text:\\x1b")
            manager.apply(.userCancelled, to: id)
            let turn = ls.status.turn
            DispatchQueue.main.asyncAfter(deadline: .now() + stopGrace) { [weak self] in
                guard let self, self.seat(session: id)?.running == nil, let now = self.manager.live[id]?.status, now.turn == turn,
                      now.activity == .working || now.activity == .needsInput else { return }
                self.manager.close(id)
            }
            scheduleIdle(id)
        }
        changed()
    }

    /// Allow or deny `prompt`, if it is still the one that is up.
    @discardableResult
    func answer(_ seat: BotSeat, _ prompt: BotPrompt, allow: Bool) -> Bool {
        guard let id = seat.session, let now = self.seat(session: id), work(now) == .waiting(prompt), prompt.canAllow || !allow else { return false }
        return manager.answerPermission(id, allow: allow)
    }

    // MARK: Turns

    /// Gives the seat its next message once its session can take one.
    private func pump(_ botId: UUID, _ place: BotPlace) {
        guard !manager.terminating, let i = index(botId, place), let bot = bot(botId) else { return }
        let seat = store.state.seats[i]
        guard seat.running == nil, let turn = seat.queue.first else { return }
        let all = store.messages(place)
        guard let at = all.firstIndex(where: { $0.id == turn.message }) else {
            edit(botId, place) { $0.queue.removeFirst() }
            return pump(botId, place)
        }
        let setup = setup(bot, place)
        let renewed = seat.setup.map { $0 != setup } ?? false
        var session = seat.session.flatMap { manager.workspace.sessions[$0] != nil ? $0 : nil }
        if let id = session, renewed {
            // Set up otherwise now (access, model, job…): it goes on in a new process, with another agent or
            // folder in a new conversation.
            guard manager.live[id].map({ takesMessage($0.status) || $0.launch != nil }) ?? true else { return }
            if manager.live[id] != nil || manager.isPendingRestore(id) { manager.close(id) }
            let record = manager.workspace.sessions[id]
            if record?.agent != bot.agent || (record?.agentCwd ?? record?.cwd) != directory(bot, place) {
                manager.forget(id)
                forget(id)
                session = nil
                edit(botId, place) { $0.session = nil; $0.seen = nil }
            }
        }
        if let id = session, manager.isPendingRestore(id) { manager.restore(id) }
        if let id = session, let ls = manager.live[id] {
            if manager.control.quit.contains(id) {
                // The agent ended and left its shell: resumed below.
                manager.close(id)
            } else {
                // Still coming up, or at something else (used from its terminal): its next status change asks again.
                guard ls.launch == nil, takesMessage(ls.status) else { return }
                let text = self.text(all, at: at, seat: seat, bot: bot, fresh: false)
                begin(botId, place, id, setup)
                manager.typeText(text, into: id, submit: true) { [weak self] in self?.typed($0, botId, place, turn, id) }
                return
            }
        }
        if let id = session {
            // Held for Undo Close, maybe at a prompt the message would answer: ended, then resumed.
            manager.endHeldCloses([id])
            let wait = (manager.workspace.sessions[id]?.closedAt).map { restartDelay + $0.timeIntervalSinceNow } ?? 0
            if wait > 0 {
                return DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.pump(botId, place) }
            }
        }
        guard manager.installedAgents.contains(bot.agent) else { return fail(botId, place, "\(bot.agent.displayName) isn't installed on this Mac.") }
        guard manager.integrations.installed(bot.agent) else {
            return fail(botId, place, "\(bot.agent.displayName)'s status hooks are missing, so Corral can't tell when it answers. "
                + "Install them in Settings › Agents, then send it again.")
        }
        let start = launch(bot, place)
        // Corral made the bot's own folder; any other one's trust question goes to the user.
        let own = start.directory == store.home(bot).path
        let folder = sidebarFolder()
        let model = bot.model.isEmpty ? manager.workspace.settings.model(for: bot.agent, named: nil) : bot.model
        if let id = session, manager.resume(id, prompt: (renewed ? start.changed : "") + self.text(all, at: at, seat: seat, bot: bot, fresh: false), extra: start.extra,
                                            vars: start.env, model: model, folder: folder) {
            if own { manager.control.trusted.insert(id) }
            return begin(botId, place, id, setup)
        }
        guard SessionManager.isDirectory(start.directory) else { return fail(botId, place, "Its folder is gone: \(start.directory)") }
        session = manager.newSession(agent: bot.agent, cwd: start.directory, folder: .some(folder), model: model,
                                     prompt: start.preamble + self.text(all, at: at, seat: seat, bot: bot, fresh: true), extra: start.extra,
                                     name: title(bot, place), select: false, host: .some(nil), vars: start.env, bot: bot.id)
        if let session, own { manager.control.trusted.insert(session) }
        if let session { begin(botId, place, session, setup) }
    }

    /// At its prompt: idle, or finished with a command still running in the background.
    private func takesMessage(_ s: LiveStatus) -> Bool {
        s.agent != .shell && ([.idle, .done, .error].contains(s.activity) || s.inBackground)
    }

    private func directory(_ bot: Bot, _ place: BotPlace) -> String {
        channel(place.room)?.directory ?? bot.directory ?? store.home(bot).path
    }

    /// Everything a session gets at its start except the memory: a change means it starts anew.
    private func setup(_ bot: Bot, _ place: BotPlace) -> String {
        let channel = channel(place.room)
        let parts = [bot.agent.rawValue, access(bot).rawValue, bot.model, bot.name, directory(bot, place), store.read("SOUL.md", of: bot),
                     channel?.name ?? "", channel.map { members($0).map(\.name).joined(separator: "\n") } ?? "",
                     "\(manager.workspace.settings.control)"]
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func begin(_ bot: UUID, _ place: BotPlace, _ session: UUID, _ setup: String) {
        forget(session)
        let turns = manager.live[session]?.status.turn ?? 0
        edit(bot, place) {
            $0.session = session
            $0.setup = setup
            $0.phase = .starting($0.queue.removeFirst(), turns: turns)
        }
        changed()
        watchStart(bot, place, session)
    }

    /// A message that doesn't start a turn mustn't hold up the ones behind it.
    private func watchStart(_ bot: UUID, _ place: BotPlace, _ session: UUID) {
        guard let turn = index(bot, place).flatMap({ store.state.seats[$0].running }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + startNotice) { [weak self] in
            guard let self, let seat = self.seat(session: session), seat.running == turn, !seat.hasStarted else { return }
            let s = self.manager.live[session]?.status
            guard s?.activity != .needsInput else { return }
            if let s, s.hooksSeen, self.takesMessage(s) {
                return self.fail(bot, place, "No new turn began for the last message. Send it again if it went unanswered.")
            }
            self.notice("Hasn't started yet. Its terminal may be waiting for you, for a login for example.", in: place, bot: bot)
            self.changed()
        }
    }

    private func typed(_ outcome: TypedText.Outcome, _ bot: UUID, _ place: BotPlace, _ turn: BotSeat.Turn, _ session: UUID) {
        // Stopped or closed meanwhile.
        guard seat(session: session)?.running == turn else { return }
        switch outcome {
        // Turns before its Return were someone else's.
        case .sent: edit(bot, place) { $0.phase = .starting(turn, turns: manager.live[session]?.status.turn ?? 0) }
        case .refused: fail(bot, place, "Its terminal didn't take the message.")
        case .withheld: fail(bot, place, "A prompt came up in its terminal as the message went in: it is in the input there, not sent.")
        }
    }

    /// `fresh`: a new conversation gets what was said before, its own words too.
    private func text(_ all: [BotMessage], at: Int, seat: BotSeat, bot: Bot, fresh: Bool) -> String {
        let message = all[at]
        var history = all[..<at].filter { $0.notice != true }
        if !fresh {
            if let seen = seat.seen, let from = all.firstIndex(where: { $0.id == seen }) {
                let later = Set(all[(from + 1)...].map(\.id))
                history = history.filter { later.contains($0.id) }
            }
            history = history.filter { $0.bot != bot.id }
        }
        return BotTalk.turn(message, history: Array(history), channel: channel(seat.place.room), from: message.bot == nil ? nil : message.name)
    }

    private func title(_ bot: Bot, _ place: BotPlace) -> String {
        bot.name + (channel(place.room).map { " · #\($0.name)" } ?? "") + (place.thread == nil ? "" : " · thread")
    }

    private func launch(_ bot: Bot, _ place: BotPlace) -> (extra: [String], env: [String: String], preamble: String, changed: String, directory: String) {
        let home = store.home(bot).path
        var (extra, env) = Bot.launch(bot.agent, access: access(bot), home: home)
        let channel = channel(place.room)
        let rules = BotTalk.instructions(bot, home: home, soul: store.read("SOUL.md", of: bot), memory: store.read("MEMORY.md", of: bot),
                                         channel: channel, members: channel.map(members) ?? [], corral: manager.workspace.settings.control)
        var preamble = ""
        // Last: the option before it may take several values.
        if bot.agent == .claude || bot.agent == .pi { extra += ["--append-system-prompt", rules] } else { preamble = rules + "\n\n---\n\n" }
        // A resumed conversation keeps the instructions it began with, Claude's recorded system prompt too.
        let changed = "Your instructions changed. These replace the earlier ones:\n\n" + rules + "\n\n---\n\n"
        return (extra, env, preamble, changed, directory(bot, place))
    }

    /// Bots' sessions sit in one folded sidebar folder.
    private func sidebarFolder() -> UUID? {
        if let known = manager.resolveFolder(Self.folderName, create: false, on: .some(nil)) { return known }
        let made = manager.resolveFolder(Self.folderName, create: true, on: .some(nil))
        if let made { manager.setExpanded(made, false) }
        return made
    }

    // MARK: How turns end

    func note(_ msg: HookWire.Message) {
        if msg.event.event == "PermissionRequest", let s = manager.live[msg.surface]?.status, SessionManager.promptToken(s) != nil,
           seat(session: msg.surface) != nil { memos[msg.surface, default: Memo()].crowded = true }
        guard msg.event.event == "Stop", let text = msg.event.lastMessage, let seat = seat(session: msg.surface),
              seat.phase != .idle else { return }
        memos[msg.surface, default: Memo()].reply = text
    }

    private func statusChanged(_ id: UUID) {
        guard let seat = seat(session: id), let s = manager.live[id]?.status else { return }
        if s.activity != .needsInput { memos[id]?.crowded = false }
        switch seat.phase {
        case .idle: return pump(seat.bot, seat.place)
        case .open(let turn):
            followUp(id, seat, turn, s)
            return pump(seat.bot, seat.place)
        // Over already, whatever the session does next.
        case .ending: return
        case .starting, .working: break
        }
        defer { changed() }
        if manager.control.quit.contains(id) { return fail(seat.bot, seat.place, "Its agent ended before answering.") }
        switch (seat.phase, s.phase) {
        case (_, .exited): fail(seat.bot, seat.place, "Its session ended before answering.")
        case (.starting(let turn, let turns), .working) where s.hooksSeen && s.turn != turns:
            memos[id]?.reply = nil
            edit(seat.bot, seat.place) { $0.phase = .working(turn) }
        // What it did before ended (a background command it left): said, but not the answer.
        case (.starting(let turn, _), .done), (.starting(let turn, _), .working(.background)):
            if let text = takeReply(id) { say(text, seat, turn) }
        // It said its piece and left a command running (a server, a worker): that is the answer.
        case (.working(let turn), .working(.background)):
            if let text = takeReply(id) { deliver(id, seat, turn, text, then: .open(turn)) }
        case (.working(let turn), .done): finish(id, seat, turn, retry: true)
        case (.working, .error(let why)): fail(seat.bot, seat.place, why ?? "Something went wrong.")
        case (.working, .idle): fail(seat.bot, seat.place, "Stopped.")
        default: break
        }
    }

    private func takeReply(_ id: UUID) -> String? {
        defer { memos[id]?.reply = nil }
        return memos[id]?.reply
    }

    /// The background command ended and the agent added something (or not).
    private func followUp(_ id: UUID, _ seat: BotSeat, _ turn: BotSeat.Turn, _ s: LiveStatus) {
        guard s.activity == .done || s.activity == .error || s.inBackground else { return }
        if !s.inBackground { edit(seat.bot, seat.place) { $0.phase = .idle } }
        if let text = takeReply(id) { say(text, seat, turn) }
    }

    /// A resume without the message (the server its session ran in went away): the turn is over.
    func sessionRestarted(_ id: UUID) {
        guard let seat = seat(session: id), seat.running != nil else { return }
        fail(seat.bot, seat.place, "Interrupted: its session had to restart. Send it again to go on.")
    }

    /// Posts the turn's closing message and hands on to the bots it names.
    private func finish(_ id: UUID, _ seat: BotSeat, _ turn: BotSeat.Turn, retry: Bool) {
        if let text = takeReply(id) { return deliver(id, seat, turn, text) }
        let ending = BotSeat.Phase.ending(turn, UUID())
        edit(seat.bot, seat.place) { $0.phase = ending }
        readReply(id) { [weak self] text in
            guard let self, self.seat(session: id)?.phase == ending else { return }
            guard text == nil, retry else { return self.deliver(id, seat, turn, text ?? "") }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.readRetry) {
                if self.seat(session: id)?.phase == ending { self.finish(id, seat, turn, retry: false) }
            }
        }
    }

    private func readReply(_ id: UUID, _ done: @escaping (String?) -> Void) {
        guard let record = manager.workspace.sessions[id], let sid = record.agentSessionId else { return done(nil) }
        func last(_ messages: [Conversation.Message]?) -> String? {
            // Something else last: the closing message isn't written yet.
            guard let m = messages?.last, m.role == "assistant" else { return nil }
            return m.text.count < Conversation.maxText ? m.text : m.text + "…\n\n(Cut here. The rest is in its terminal.)"
        }
        switch record.agent {
        case .opencode:
            let env = ProcessInfo.processInfo.environment.merging(["PATH": ShellEnvironment.value("PATH") ?? ""]) { $0.isEmpty ? $1 : $1.isEmpty ? $0 : $1 }
            Task { @MainActor in
                done(last(await Conversation.openCode(id: sid, home: NSHomeDirectory(), environment: env)))
            }
        default:
            let r = manager.env.roots
            let roots = Conversation.Roots(claude: r.claudeProjects.path, codex: Conversation.Roots.standard().codex, pi: r.piSessions.path)
            let place = Conversation.locate(agent: record.agent.rawValue, path: nil, id: sid, roots: roots)
            done(last(place.flatMap { Conversation.read(agent: record.agent.rawValue, $0)?.messages }))
        }
    }

    private func deliver(_ id: UUID, _ seat: BotSeat, _ turn: BotSeat.Turn, _ raw: String, then next: BotSeat.Phase = .idle) {
        edit(seat.bot, seat.place) { $0.phase = next; $0.seen = turn.message }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            notice("Finished without a message.", in: seat.place, bot: seat.bot)
        } else {
            say(raw, seat, turn)
        }
        settle(id, seat)
    }

    private func say(_ raw: String, _ seat: BotSeat, _ turn: BotSeat.Turn) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines), place = seat.place
        guard !text.isEmpty, text != BotTalk.silent else { return }
        let reply = BotMessage(bot: seat.bot, name: bot(seat.bot)?.name, text: text, thread: place.thread)
        store.append(reply, to: place.room)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        guard let channel = channel(place.room) else { return changed() }
        let next = BotTalk.handoffs(text, from: seat.bot, in: channel, bots: bots, left: BotTalk.maxHandoffs - handed[turn.root, default: 0])
        // A bot that asks first can't have one with full access do it unasked.
        let asks = bot(seat.bot).map { access($0) == .ask } ?? true
        let held = next.to.compactMap { bot($0) }.filter { asks && access($0) == .full }
        if !held.isEmpty {
            let names = held.map { "@\($0.name)" }.joined(separator: ", ")
            notice("Not passed on to \(names): full access, while \(bot(seat.bot)?.name ?? "this bot") asks first. Mention \(names) yourself to go on.",
                   in: place)
        }
        let woken = next.to.filter { id in !held.contains { $0.id == id } }
        handed[turn.root, default: 0] += woken.count
        for to in woken { enqueue(to, place, .init(message: reply.id, root: turn.root)) }
        if next.stopped {
            notice("The bots have passed this on \(BotTalk.maxHandoffs) times. Write something to let them go on.", in: place)
        }
        changed()
    }

    private func fail(_ bot: UUID, _ place: BotPlace, _ why: String) {
        guard let i = index(bot, place) else { return }
        let seat = store.state.seats[i]
        if let id = seat.session { forget(id) }
        edit(bot, place) {
            // One it may not have got stays unseen: the next message brings it along.
            if $0.hasStarted { $0.seen = $0.running?.message }
            if $0.running != nil { $0.phase = .idle } else if !$0.queue.isEmpty { $0.queue.removeFirst() }
        }
        notice(why, in: place, bot: bot)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        if let id = seat.session { settle(id, seat) } else { DispatchQueue.main.async { [weak self] in self?.pump(bot, place) } }
        changed()
    }

    /// After a turn: the next message, or closing once nobody writes for a while.
    private func settle(_ id: UUID, _ seat: BotSeat) {
        changed()
        // Not inside the status change that ended the turn.
        DispatchQueue.main.async { [weak self] in self?.pump(seat.bot, seat.place) }
        scheduleIdle(id)
    }

    private func scheduleIdle(_ id: UUID) {
        memos[id]?.idle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.memos[id]?.idle = nil
            guard let now = self.seat(session: id), let ls = self.manager.live[id] else { return }
            // In use: looked at again later.
            guard now.running == nil, now.queue.isEmpty, self.manager.workspace.selected != id,
                  ![.working, .needsInput].contains(ls.status.activity) else { return self.scheduleIdle(id) }
            self.manager.close(id)
        }
        memos[id, default: Memo()].idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.idleClose, execute: work)
    }

    /// A session closed under a running turn, or with a message waiting for it.
    private func sessionsChanged() {
        for seat in store.state.seats {
            if seat.running == nil, !seat.queue.isEmpty, let id = seat.session, manager.live[id] == nil, !manager.isPendingRestore(id) {
                DispatchQueue.main.async { [weak self] in self?.pump(seat.bot, seat.place) }
            }
            guard seat.running != nil, let id = seat.session, manager.live[id] == nil, !manager.isPendingRestore(id) else { continue }
            fail(seat.bot, seat.place, "Its session was closed.")
        }
    }

    /// At launch, before sessions restore: turns whose agent didn't outlive Corral won't end by themselves.
    func start(alive: Set<UUID>) {
        for seat in store.state.seats where seat.running != nil || !seat.queue.isEmpty {
            if let turn = seat.running, let id = seat.session, alive.contains(id) {
                // Counted and read by the last run.
                edit(seat.bot, seat.place) { $0.phase = seat.hasStarted ? .working(turn) : .starting(turn, turns: -1) }
                continue
            }
            edit(seat.bot, seat.place) { $0.phase = .idle; $0.queue = [] }
            notice("Interrupted when Corral quit. Send it again to go on.", in: seat.place, bot: seat.bot)
        }
        // Once they are attached: a turn may have ended as Corral quit, and open ones close when nobody writes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for id in self.store.state.seats.compactMap(\.session) where self.manager.live[id] != nil {
                self.statusChanged(id)
                self.scheduleIdle(id)
                if let seat = self.seat(session: id), seat.running != nil, !seat.hasStarted { self.watchStart(seat.bot, seat.place, id) }
            }
        }
    }

    /// No notification for what the user is looking at, or for a turn that says nothing.
    func mutes(_ kind: NotificationKind, session id: UUID) -> Bool {
        guard let seat = seat(session: id) else { return false }
        return isShown(seat.place) || (kind == .finished && memos[id]?.reply?.trimmingCharacters(in: .whitespacesAndNewlines) == BotTalk.silent)
    }
}
