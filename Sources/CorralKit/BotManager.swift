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
    /// What the main window shows of the bots.
    enum Shown: Equatable {
        /// A room's chat, with the open thread beside it.
        case chat(BotPlace)
        case terminal(BotPlace)
        var place: BotPlace { switch self { case .chat(let p), .terminal(let p): p } }
    }
    var shown: Shown? { onScreen() }
    /// Reads it from the main window (its container sets it).
    var onScreen: () -> Shown? = { nil }
    /// What is known about a seat's session beyond its status; dropped with each new turn.
    private struct Memo {
        /// The closing message from its Stop hook, until the turn's end is handled.
        var reply: String?
        /// It asked again while a permission prompt was up.
        var crowded = false
        /// Puts it in order and closes it when nobody writes; while that runs, its time limit.
        var idle: DispatchWorkItem?
    }
    private var memos: [UUID: Memo] = [:]
    /// What the chats last showed, by session.
    private var drawn: [UUID: Work] = [:]
    /// Tells apart prompts the agent doesn't number (the trust question, OpenCode's): a new one for each that may be up.
    private var asks: [UUID: Int] = [:]
    private var lastAsk = 0
    private func newAsk(_ id: UUID) {
        lastAsk += 1
        asks[id] = lastAsk
    }
    /// Where a bot's process starts, as looked up for the next start.
    private struct Home {
        var path: String
        /// Where it works; nil: the folder it was given isn't there.
        var directory: String?
        var hooks: Bool
    }
    private enum Files { case asking(UUID), ready(Home) }
    /// Files of bots about to start that a server has, per bot; read anew for every start.
    private var files: [UUID: Files] = [:]
    /// A server that didn't answer is asked once more after this long.
    static var askAgain: TimeInterval = 1
    /// Questions of connected agents the user was notified of, by their token.
    private var told: [String: String] = [:]
    /// Times bots woke each other, per message of the user's.
    private var handed: [UUID: Int] = [:]
    /// A seat's session is put in order (`tidy`) and closes after this long without a message; the next one resumes it.
    var idleClose: TimeInterval = 30 * 60
    /// Each step of putting it in order ends after this long, whatever became of it.
    var tidyLimit: TimeInterval = 5 * 60
    /// An agent that hasn't begun to compact by then won't.
    var compactStart: TimeInterval = 20
    /// Codex doesn't report it: it gets this long.
    var compactUnseen: TimeInterval = 90
    /// PI and OpenCode may still be writing the closing message when they report the end.
    static var readRetry: TimeInterval = 0.6
    /// A closed session's process gets this long to end: resumed sooner, its exit report would reach the new one.
    var restartDelay: TimeInterval = 3
    /// After Stop: an agent still at work then is ended; its next message resumes it.
    var stopGrace: TimeInterval = 4
    /// A message the agent hasn't taken up by then: said so, as its terminal may wait for the user (a login).
    var startNotice: TimeInterval = 60
    static let folderName = "Bots"
    private(set) lazy var triggers = BotTriggers(self)
    private(set) lazy var servers = BotServers(self)
    private(set) lazy var links = BotLinks(self)
    /// What connected agents ask in a turn their server has.
    private var asksThere: [UUID: BotPrompt] = [:]
    /// Files that came with messages, here and on their way to servers.
    /// Files added to messages not sent yet. Drafts end with Corral, so what an earlier run left goes.
    private(set) lazy var unsent: AttachmentStore = {
        let folder = store.root.deletingLastPathComponent().appendingPathComponent("unsent", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        return AttachmentStore(root: folder)
    }()
    private(set) lazy var attachments = AttachmentStore(root: store.root.deletingLastPathComponent().appendingPathComponent(AttachedFile.folder, isDirectory: true))
    /// Those bots send, on their way here.
    private(set) lazy var inbox = BotInbox(self)
    private lazy var parcels = BotParcels(manager, attachments) { [weak self] host in
        self?.pumpAll(on: host)
        self?.changed()
    }

    init(manager: SessionManager, store: BotStore) {
        self.manager = manager
        self.store = store
        manager.observe { [weak self] change in
            guard let self else { return }
            switch change {
            case .status(let id): self.statusChanged(id)
            case .structure: self.sessionsChanged()
            case .hosts: self.hostsChanged()
            default: break
            }
        }
        manager.listBots(!bots.isEmpty, quietly: true)
    }

    func observe(_ fn: @escaping () -> Void) { observers.append(fn) }
    private func changed() {
        manager.listBots(!bots.isEmpty)
        servers.changed()
        checkWaiting()
        drawn = Dictionary(store.state.seats.compactMap { s in s.session.flatMap { id in work(s).map { (id, $0) } } }) { $1 }
        manager.botsChanged()
        manager.tellPhonesOfBots()
        manager.push.changed()
        observers.forEach { $0() }
    }

    // MARK: Lookups

    var bots: [Bot] { store.state.bots }
    var channels: [BotChannel] { store.state.channels }
    func bot(_ id: UUID?) -> Bot? { id.flatMap { id in bots.first { $0.id == id } } }
    func channel(_ id: UUID) -> BotChannel? { channels.first { $0.id == id } }
    func members(_ channel: BotChannel) -> [Bot] { channel.members.compactMap { bot($0) } }
    /// A connected agent does what its own settings let it: nothing here holds it back.
    func access(_ bot: Bot) -> BotAccess { bot.connection == nil && Bot.asks(bot.agent) ? bot.access ?? manager.workspace.settings.botAccess : .full }
    func unread(_ room: UUID) -> Int { store.state.unread[room.uuidString] ?? 0 }
    /// For someone a chat is shared with: what bots said since they looked.
    func unread(_ room: UUID, by phone: UUID, since: Date?) -> Int {
        let seen = max(since ?? .distantPast, store.state.seenBy[phone.uuidString]?[room.uuidString] ?? .distantPast)
        return store.messages(room).reversed().prefix(200).count { $0.bot != nil && $0.notice != true && $0.date > seen }
    }
    /// `date`: up to then; nil: all of it.
    func markSeen(_ room: UUID, by phone: UUID, upTo date: Date? = nil) {
        guard let last = date ?? store.messages(room).last?.date, store.state.seenBy[phone.uuidString]?[room.uuidString] ?? .distantPast < last else { return }
        let phones = Set(manager.workspace.settings.phones.map(\.id.uuidString)), rooms = Set((bots.map(\.id) + channels.map(\.id)).map(\.uuidString))
        store.change {
            $0.seenBy[phone.uuidString, default: [:]][room.uuidString] = last
            $0.seenBy = $0.seenBy.filter { phones.contains($0.key) }.mapValues { $0.filter { rooms.contains($0.key) } }
        }
        servers.changed()
    }
    /// Agents a bot can run on `host` (nil: this Mac).
    func agents(on host: UUID?) -> [AgentKind] {
        let offered = manager.agents(on: host)
        return AgentKind.allCases.filter { $0 != .shell && offered.contains($0) }
    }
    /// Where a bot can run: this Mac and the saved servers, those with an agent. Not yet in a sandbox that Corral stops.
    var places: [(host: UUID?, name: String)] {
        ([(nil, "This Mac")] + manager.workspace.settings.hosts.filter { $0.box == nil }.map { ($0.id, $0.name) }).filter { !agents(on: $0.host).isEmpty }
    }
    /// Agent, access and, on a server, where.
    func describe(_ bot: Bot) -> String {
        if let c = bot.connection { return ([c.kind.displayName] + [bot.host.map(manager.serverName)].compactMap { $0 }).joined(separator: " · ") }
        return ([bot.agent.displayName, BotEditor.accessNames[access(bot)]!] + [bot.host.map(manager.serverName)].compactMap { $0 }).joined(separator: " · ")
    }

    /// On screen in the key window.
    func isShown(_ place: BotPlace) -> Bool {
        guard manager.ui?.isWindowKey == true, manager.env.appIsActive() else { return false }
        switch shown {
        case .chat(let p): return place == p || place == BotPlace(room: p.room)
        case .terminal(let p): return place == p
        case nil: return false
        }
    }

    /// On screen, and someone was at the Mac lately.
    func isRead(_ place: BotPlace, within limit: TimeInterval) -> Bool { isShown(place) && manager.env.userIdle() < limit }

    /// Its chat is open here or on a phone, or someone types there: an agent of its own gets ready.
    func opened(_ place: BotPlace) {
        guard !manager.terminating, place.thread == nil, let bot = bot(place.room), let connection = bot.connection,
              // In a turn there: loaded once that is over.
              !seats(place).contains(where: { if case .onServer = $0.phase { true } else { false } }),
              // Never a password question for only looking.
              bot.host.map({ manager.hosts.state($0).isConnected }) ?? true else { return }
        links.warm(bot, connection, in: place, conversation: seats(place).first { $0.bot == bot.id }?.conversation)
    }

    /// For the chat on screen, while someone is there to write.
    private func getReady() { if let place = shown?.place, isRead(place, within: links.idleClose) { opened(place) } }

    /// The Mac woke, or its network changed.
    func networkChanged() {
        links.hostsChanged(woke: true)
        getReady()
    }

    /// What a room's row says.
    enum RoomState: String { case idle, background, working, needsInput }

    /// What a room's bots are doing, the most pressing first.
    func activity(_ room: UUID) -> RoomState {
        let work = store.state.seats.filter { $0.place.room == room }.compactMap(work)
        if work.contains(where: { switch $0 { case .asking, .waiting: true; default: false } }) { return .needsInput }
        return work.isEmpty ? .idle : work.allSatisfy { $0 == .background } ? .background : .working
    }

    /// Bots hear it with their next message.
    func setMyName(_ name: String) {
        let clean = Bot.cleanName(name)
        guard clean != store.state.myName ?? "" else { return }
        store.change { $0.myName = clean.isEmpty ? nil : clean }
        changed()
    }

    func setMyPicture(_ picture: String?) {
        let before = store.state.me
        store.change { $0.me = picture }
        if before != picture { store.retire(picture: before) }
        changed()
    }

    func seats(_ place: BotPlace) -> [BotSeat] { store.state.seats.filter { $0.place == place } }
    func seat(session id: UUID) -> BotSeat? { store.state.seats.first { $0.session == id } }

    private func index(_ bot: UUID, _ place: BotPlace) -> Int? { store.state.seats.firstIndex { $0.bot == bot && $0.place == place } }

    private func edit(_ bot: UUID, _ place: BotPlace, _ body: (inout BotSeat) -> Void) {
        let tidied = seats(place).first { $0.bot == bot }?.tidying != nil
        // Its server keeps quiet about that.
        defer { if let seat = seats(place).first(where: { $0.bot == bot }), (seat.tidying != nil) != tidied, let id = seat.session { manager.schedulePhoneMeta(id) } }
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

    private var tells = BotTells()

    /// What a seat shows while its turn runs.
    enum Work: Equatable {
        case queued, starting, working
        /// It answered; a command it started still runs, and it may go on once that ends.
        case background
        /// Its server isn't connected; the message goes once it is.
        case offline(String)
        /// Asks something its terminal answers.
        case asking(String)
        case waiting(BotPrompt)
    }

    func work(_ seat: BotSeat) -> Work? {
        guard seat.running != nil else {
            let status = seat.session.flatMap { manager.live[$0]?.status }
            // It may ask before it writes its memory, or as it goes on by itself.
            if let id = seat.session, let s = status, s.activity == .needsInput {
                return prompt(id, s).map { .waiting($0) } ?? .asking(s.detail ?? "")
            }
            guard !seat.queue.isEmpty else {
                guard seat.tidying == nil, let s = status, s.agent != .shell, s.activity == .working else { return nil }
                return s.inBackground ? .background : .working
            }
            if let host = bot(seat.bot).flatMap(missing) { return .offline(manager.serverName(host)) }
            return .queued
        }
        if case .talking = seat.phase {
            if let ask = links.ask(seat.bot, seat.place) { return .waiting(BotPrompt(ask)) }
            return links.hasStarted(seat.bot, seat.place) ? .working : .starting
        }
        if case .onServer = seat.phase, bot(seat.bot)?.connection != nil { return asksThere[seat.bot].map { .waiting($0) } ?? .working }
        guard let id = seat.session, let ls = manager.live[id] else { return .starting }
        if ls.status.activity == .needsInput {
            return prompt(id, ls.status).map { .waiting($0) } ?? .asking(ls.status.detail ?? "")
        }
        return seat.hasStarted ? .working : .starting
    }

    private func prompt(_ id: UUID, _ s: LiveStatus) -> BotPrompt? {
        let detail = s.detail ?? ""
        let ask = "\(asks[id] ?? 0)"
        if s.prompt?.kind == .trust { return BotPrompt(text: detail, token: ask, canAllow: true) }
        guard s.need == .permission else { return nil }
        // Several at once: which one the terminal shows first isn't known.
        let single = memos[id]?.crowded != true
        if let token = SessionManager.promptToken(s) {
            guard let call = s.prompt?.call.flatMap({ BotPrompt.describe(call: $0) }) else { return BotPrompt(text: detail, token: token, canAllow: false) }
            return BotPrompt(text: SessionManager.shown(call.text, limit: .max), token: token, canAllow: call.whole && single)
        }
        return BotPrompt(text: SessionManager.shown(detail), token: ask, canAllow: s.agent == .opencode && single && !detail.hasSuffix("…"))
    }

    // MARK: Bots and channels

    /// Adds or updates a bot and, those the user wrote, its SOUL.md and MEMORY.md. Its sessions take changes
    /// with their next message (`setup`).
    func save(_ bot: Bot, soul: String? = nil, memory: String? = nil) throws {
        var bot = bot
        bot.name = Bot.cleanName(bot.name)
        if bot.folder.isEmpty { bot.folder = store.freeFolder(for: bot.name) }
        let old = self.bot(bot.id)
        let memory = memory == store.read("MEMORY.md", of: bot) ? nil : memory
        // Not the user's: a soul the bot wrote stays for `reviewSoul` to judge.
        let edited = [soul.map { $0 != store.read("SOUL.md", of: bot) } == true ? "SOUL.md" : nil, memory == nil ? nil : "MEMORY.md"].compactMap { $0 }
        bot.unsent = bot.connection == nil ? Self.unsent(bot, before: old, edited: edited) : nil
        if let soul {
            store.keepCurrentSoul(of: bot)
            try store.writeSoul(soul, of: bot)
        }
        if let memory {
            try store.writeMemory(memory, of: bot)
            bot.memoryEdited = Date()
        }
        files[bot.id] = nil
        let before = old?.picture
        store.change { s in
            if let i = s.bots.firstIndex(where: { $0.id == bot.id }) { s.bots[i] = bot } else { s.bots.append(bot) }
            // Another agent knows nothing of what the last one was told.
            if let c = bot.connection, old?.connection?.isSame(c) != true || old?.host != bot.host {
                for i in s.seats.indices where s.seats[i].bot == bot.id { s.seats[i].conversation = nil }
            }
            // Copied for where, and what, it ran until now.
            if let old, old.host != bot.host {
                // What was looked at there says nothing about here.
                for i in s.triggers.indices where s.triggers[i].bot == bot.id { (s.triggers[i].last, s.triggers[i].seen) = (Date(), nil) }
            }
            if old?.host != bot.host || old?.agent != bot.agent || old?.directory != bot.directory { for i in s.seats.indices where s.seats[i].bot == bot.id { s.seats[i].carried = nil } }
        }
        if before != bot.picture { store.retire(picture: before) }
        triggers.refresh()
        changed()
        // What waited for its last place, or for files that were being fetched for it.
        DispatchQueue.main.async { [weak self] in self?.pumpWaiting(bot.id) }
    }

    /// Runs it elsewhere from its next message on, with its files and conversations.
    func move(_ id: UUID, to host: UUID?) throws {
        guard var bot = bot(id), bot.host != host else { return }
        bot.host = host
        try save(bot)
    }

    /// What the place it runs in has to get before its next start.
    static func unsent(_ bot: Bot, before: Bot?, edited: [String] = []) -> Bot.Unsent? {
        guard let before else { return bot.host == nil ? nil : .moved(from: nil) }
        let all = BotHomes.files.filter((edited + (before.unsent?.edited ?? [])).contains)
        // Moved before it ever ran there: its files are still at the first place.
        var from = before.host, moved = before.host != bot.host
        if case .moved(let first, _)? = before.unsent { (from, moved) = (first, first != bot.host) }
        if moved { return .moved(from: from, edited: all) }
        return bot.host == nil || all.isEmpty ? nil : .edited(all)
    }

    /// `name` is free: mentions need to tell bots apart.
    func nameTaken(_ name: String, except id: UUID?) -> Bool {
        let name = Bot.cleanName(name)
        return name.caseInsensitiveCompare("everyone") == .orderedSame
            || bots.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Bots stay among the bots, channels behind them. `index`: in the whole list, before it is taken out there.
    func move(_ room: UUID, to index: Int) {
        func moved<T: Identifiable>(_ list: [T], _ index: Int) -> [T]? where T.ID == UUID {
            guard let from = list.firstIndex(where: { $0.id == room }) else { return nil }
            var out = list
            let to = min(max(index, 0), list.count)
            out.insert(out.remove(at: from), at: to > from ? to - 1 : to)
            return out.map(\.id) == list.map(\.id) ? nil : out
        }
        let bots = moved(bots, index), channels = moved(channels, index - self.bots.count)
        guard bots != nil || channels != nil else { return }
        store.change {
            $0.bots = bots ?? $0.bots
            $0.channels = channels ?? $0.channels
        }
        changed()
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
        links.drop(id)
        files[id] = nil
        // Also where it ran before, when it hasn't moved yet.
        if case .moved(let from?, _)? = bot.unsent { retire(BotHomes.name(bot), on: from) }
        if let host = bot.host, bot.connection == nil { retire(BotHomes.name(bot), on: host) }
        store.change { s in
            s.bots.removeAll { $0.id == id }
            s.triggers.removeAll { $0.bot == id }
            s.incoming.removeAll { $0.bot == id || $0.room == id }
            s.unread[id.uuidString] = nil
            for i in s.channels.indices {
                s.channels[i].members.removeAll { $0 == id }
                if s.channels[i].lead == id { s.channels[i].lead = nil }
            }
        }
        store.retire(folder: bot, room: id)
        store.retire(picture: bot.picture)
        triggers.refresh()
        changed()
    }

    // MARK: Triggers

    func triggers(of bot: UUID) -> [BotTrigger] { store.state.triggers.filter { $0.bot == bot } }

    func hasTriggers(on host: UUID) -> Bool { bots.contains { b in b.host == host && b.connection == nil && triggers(of: b.id).contains(where: \.on) } }

    /// The bot's triggers are `new` from now on. One set otherwise counts from now.
    func save(triggers new: [BotTrigger], of bot: UUID) {
        let old = triggers(of: bot)
        guard new != old else { return }
        let next = new.map { t in
            var t = t
            t.bot = bot
            guard let was = old.first(where: { $0.id == t.id }) else { t.last = Date(); return t }
            // It may have gone off while the form was open.
            (t.last, t.seen) = (was.last, was.seen)
            if was.when != t.when || (t.on && !was.on) { (t.last, t.seen) = (Date(), nil) }
            return t
        }
        store.change { s in
            s.triggers.removeAll { $0.bot == bot }
            s.triggers += next
        }
        triggers.refresh()
        changed()
    }

    /// Where a trigger speaks: its channel while the bot is in it, else the bot's own chat.
    private func place(_ t: BotTrigger) -> BotPlace {
        BotPlace(room: t.channel.flatMap { channel($0)?.members.contains(t.bot) == true ? $0 : nil } ?? t.bot)
    }

    /// In a turn, in which it may write files.
    func isAtWork(_ bot: UUID) -> Bool {
        store.state.seats.contains { seat in
            guard seat.bot == bot else { return false }
            if case .memory? = seat.tidying { return true }
            return seat.running != nil
        }
    }

    /// Its last message is still waiting or being answered.
    func isPending(_ t: BotTrigger) -> Bool { pending(t) > 0 }

    private func pending(_ t: BotTrigger) -> Int {
        store.state.seats.reduce(0) { n, seat in
            guard seat.bot == t.bot else { return n }
            let turns = Set((seat.queue + [seat.running].compactMap { $0 }).map(\.message))
            return turns.isEmpty ? n : n + store.messages(seat.place.room).count { $0.trigger?.id == t.id && turns.contains($0.id) }
        }
    }

    /// Calls of one trigger that may wait for their bot.
    static let maxCalls = 20

    /// `corral trigger`: every call is told, each may bring something else. Answers why not, or nil.
    func call(_ botName: String, _ name: String, input: String?) -> String? {
        guard let bot = bots.first(where: { $0.name.caseInsensitiveCompare(Bot.cleanName(botName)) == .orderedSame }) else {
            return "No bot is named “\(botName)”."
        }
        let callable = triggers(of: bot.id).filter { $0.when == .call }
        guard let t = callable.first(where: { $0.name.caseInsensitiveCompare(Bot.cleanName(name)) == .orderedSame }) else {
            return "\(bot.name) has no trigger “\(name)” for a command."
                + (callable.isEmpty ? " Add one in its settings, under Triggers." : " It has: \(callable.map(\.name).joined(separator: ", ")).")
        }
        guard t.on else { return "The trigger “\(t.name)” is off." }
        guard (input ?? "").count <= BotTalk.maxMessage else { return "That is too much input: at most \(BotTalk.maxMessage) characters." }
        guard pending(t) < Self.maxCalls else { return "\(bot.name) still has \(Self.maxCalls) calls of “\(t.name)” to answer." }
        store.change { s in if let i = s.triggers.firstIndex(where: { $0.id == t.id }) { s.triggers[i].last = Date() } }
        say(t, data: input)
        return nil
    }

    /// Says the trigger's prompt to its bot, unless it is still at the last one.
    func setOff(_ t: BotTrigger, data: String? = nil) {
        guard bot(t.bot) != nil, !isPending(t) else { return }
        say(t, data: data)
    }

    private func say(_ t: BotTrigger, data: String?) {
        let mark = BotTrigger.Mark(id: t.id, name: t.name, quiet: t.quiet, data: data.map { String($0.prefix(BotTalk.maxMessage)) })
        say(BotMessage(text: t.prompt, trigger: mark), to: t.bot, in: place(t))
    }

    private func say(_ message: BotMessage, to bot: UUID, in place: BotPlace) {
        forgetHandoffs()
        // A quiet one is no part of the chat: gone once it is answered.
        store.append(message, to: place.room, saved: !message.isQuiet)
        enqueue(bot, place, .init(message: message.id))
        changed()
    }

    // MARK: What servers do

    /// What the server needs to answer the bot's triggers itself.
    func order(_ bot: Bot, _ triggers: [BotTrigger]) -> BotOrder {
        if bot.connection != nil {
            // Only its own chat; files that came with a message stay here.
            let place = BotPlace(room: bot.id), seat = seats(place).first { $0.bot == bot.id }, mark = mark(introduction(bot, place))
            let history = BotTalk.history(messages(place)[...], seen: seat?.seen, bot: bot.id, fresh: seat?.conversation == nil).map { m in
                var m = m
                m.text = AttachedFile.plain(m.text)
                return m
            }
            return BotOrder(bot: bot, access: access(bot), model: nil, control: false, triggers: [], places: [
                .init(room: bot.id, title: title(bot, place), conversation: seat?.conversation, setup: mark, renewed: seat?.setup != mark, history: BotTalk.brief(history)),
            ], user: store.state.myName)
        }
        let model = bot.model.isEmpty ? manager.workspace.settings.model(for: bot.agent, named: nil) : bot.model
        var rooms: [UUID] = []
        let tells = manager.workspace.settings.botsTell
        for room in [bot.id] + triggers.map({ place($0).room }) + (tells ? store.state.seats.filter { $0.bot == bot.id }.map(\.place.room) : []) where !rooms.contains(room) { rooms.append(room) }
        return BotOrder(bot: bot, access: access(bot), model: model, control: manager.workspace.settings.control, triggers: triggers, places: rooms.map { room in
            let place = BotPlace(room: room), seat = seats(place).first { $0.bot == bot.id }, setup = setup(bot, place), channel = channel(room)
            let record = seat?.session.flatMap { manager.workspace.sessions[$0] }.flatMap { $0.host == bot.host && $0.agent == bot.agent ? $0 : nil }
            let conversation: String? = if case .copied(let id)? = seat?.carried { id } else { record?.agentSessionId }
            let known = messages(place)
            return .init(room: room, channel: channel, members: channel.map(members)?.map { $0.id == bot.id ? $0 : Bot(id: $0.id, name: $0.name) } ?? [], title: title(bot, place),
                         session: record == nil ? nil : seat?.session, conversation: conversation, setup: setup,
                         renewed: seat?.setup.map { $0 != setup } ?? false,
                         history: BotTalk.brief(BotTalk.history(known[...], seen: seat?.seen, bot: bot.id, fresh: conversation == nil)))
        }, sessions: store.state.seats.filter { $0.bot == bot.id }.compactMap(\.session).filter { manager.workspace.sessions[$0]?.host == bot.host && manager.live[$0] != nil }, tells: tells ? true : nil, user: store.state.myName)
    }

    /// Its chat as iPhones get it from its server.
    func copy(_ bot: Bot) -> BotCopy {
        BotCopy(bot, picture: MainActor.assumeIsolated { BotPictures.picture(bot) },
                shown: shownMessages(BotPlace(room: bot.id)), unread: unread(bot.id))
    }

    /// Its files go to its server now, not with its next message.
    func sendFiles(_ bot: Bot) { if missing(bot) == nil { _ = home(bot, BotPlace(room: bot.id)) } }

    /// What waited for the news of a server that is back.
    func pumpAll(on host: UUID?) {
        let left = Set(host.map { h in bots.filter { hasLeft($0, h) }.map(\.id) } ?? [])
        for seat in store.state.seats where seat.running == nil && !seat.queue.isEmpty && (bot(seat.bot)?.host == host || left.contains(seat.bot)) { pump(seat.bot, seat.place) }
        if !left.isEmpty { servers.changed() }
    }

    /// What its server did with the triggers while Corral was away, or didn't take them.
    func take(_ news: BotWire.News, from host: UUID) {
        let news = manager.admitted(news, from: host)
        for p in news.places where !adopt(p, from: host) {
            // Nobody's here: not left running there, unless it is still at something (it is told of again).
            guard p.alive, let id = p.session, manager.workspace.sessions[id] == nil,
                  !news.runs.contains(where: { if case .running(id, _, _) = $0.phase { true } else { false } }) else { continue }
            manager.hosts.request(host, ["t": "close", "session": id.uuidString]) { _ in }
        }
        for run in news.runs {
            // A bot that left there: only what it is still at, and the end of that.
            let isStarted = run.isRunning || !run.isPending
            // What a person wrote there isn't lost: it goes on where the bot is now.
            let isTheirs = run.person != nil && (run.phase == .taken || !run.isPending)
            guard let bot = bot(run.bot), bot.host == host || isTheirs || isStarted && (hasLeft(bot, host) || isAt(run, host)) else { continue }
            let place = BotPlace(room: run.room == bot.id || channel(run.room)?.members.contains(bot.id) == true ? run.room : bot.id)
            let known = store.messages(place).contains { $0.id == run.id }, turn = BotSeat.Turn(message: run.id)
            // Taken before, then done there after all.
            if known, run.phase != .taken, index(bot.id, place) != nil { edit(bot.id, place) { $0.queue.removeAll { $0.message == run.id } } }
            switch run.phase {
            case .offered, .waiting: break
            case .taken where run.person != nil:
                if !known, !store.state.deleted.contains(run.id) { post(message(run, from: host), in: place) }
            case .taken:
                // Switched off or removed meanwhile, or still at the last time: only calls are told each.
                guard let t = store.state.triggers.first(where: { $0.id == run.trigger.id && $0.bot == bot.id }), t.on, t.when == .call || !isPending(t) else { break }
                if !known { say(run.message(t), to: bot.id, in: place) }
            case .running(let session, _, _):
                if !known { store.append(message(run, from: host), to: place.room, saved: !run.trigger.quiet) }
                // One that is at something else here ends that first.
                if let i = index(bot.id, place), store.state.seats[i].running == nil, store.state.seats[i].session == session || bot.host != host {
                    if store.state.seats[i].tidying != nil { forget(session) }
                    edit(bot.id, place) { $0.phase = .onServer(turn, host: host) }
                }
            case .talking(_, let ask):
                if !known { store.append(message(run, from: host), to: place.room) }
                asks(bot, ask)
                if seats(place).first(where: { $0.bot == bot.id })?.running == nil { edit(bot.id, place) { $0.phase = .onServer(turn, host: host) } }
            // Files it sends are looked for where it runs now: an earlier server's word doesn't pick them.
            case .answered(let a) where run.isTold: told(bot.host == host ? a.text : BotFiles.plain(a.text), by: bot, in: place, id: a.id, date: a.date)
            case .answered(let a): over(run, from: host, bot, place, known) { seat in
                guard !store.messages(place).contains(where: { $0.id == a.id }) else { return }
                if a.text.isEmpty { if !run.trigger.quiet { notice(BotTalk.finished, in: place, bot: bot.id) } } else { say(bot.host == host ? a.text : BotFiles.plain(a.text), seat, turn, id: a.id, date: a.date) }
            }
            case .failed(let why, let date): over(run, from: host, bot, place, known) { _ in
                notice(why, in: place, bot: bot.id, date: date)
                if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
            }
            }
        }
        // Lost with that server: it says nothing of them any more.
        let told = Set(news.runs.map(\.id))
        for seat in store.state.seats {
            guard case .onServer(let turn, host) = seat.phase, !told.contains(turn.message) else { continue }
            fail(seat.bot, seat.place, "Its server doesn't know what became of this.")
        }
        // Read on an iPhone there: what came since is still news.
        for s in news.seen ?? [] where bot(s.bot)?.host == host {
            if let by = s.by {
                if manager.workspace.settings.phones.first(where: { $0.id == by })?.rooms?[s.bot] != nil { markSeen(s.bot, by: by, upTo: min(s.date, Date())) }
            } else if let last = store.messages(s.bot).last(where: { $0.bot != nil })?.date, last <= s.date { markSeen(BotPlace(room: s.bot)) }
        }
        for id in Set(news.runs.map(\.bot)) {
            copyBack(id, BotPlace(room: id))
            DispatchQueue.main.async { [weak self] in self?.pumpWaiting(id) }
        }
        if !news.runs.isEmpty { changed() }
    }

    /// It moves away from there, and hasn't started elsewhere yet.
    private func hasLeft(_ bot: Bot, _ host: UUID) -> Bool { if case .moved(let from?, _)? = bot.unsent { from == host } else { false } }

    private func isAt(_ run: BotRun, _ host: UUID) -> Bool {
        store.state.seats.contains { s in if case .onServer(let t, host) = s.phase { s.bot == run.bot && t.message == run.id } else { false } }
    }

    /// With what a person sent along named by where it is going to be here.
    private func message(_ run: BotRun, from host: UUID) -> BotMessage {
        var m = run.message()
        if run.person != nil { m.text = inbox.fetch(m.text, of: run, from: host) }
        return m
    }

    private func over(_ run: BotRun, from host: UUID, _ bot: Bot, _ place: BotPlace, _ known: Bool, _ say: (BotSeat) -> Void) {
        asks(bot, nil)
        if !known, !run.trigger.quiet { store.append(message(run, from: host), to: place.room) }
        if known, run.trigger.quiet { store.drop(run.id, from: place.room) }
        let all = store.messages(place), from = seats(place).first { $0.bot == bot.id }?.seen.flatMap { id in all.firstIndex { $0.id == id } }.map { $0 + 1 } ?? 0
        let later = all[from...].contains { $0.id != run.id && $0.date > run.date && $0.bot != bot.id && $0.notice != true && !$0.isQuiet }
        edit(bot.id, place) {
            if case .onServer(let t, _) = $0.phase, t.message == run.id { $0.phase = .idle }
            // It was told all that was here then; what came later it still has to hear.
            if !run.trigger.quiet, case .answered = run.phase, !later { $0.seen = run.id }
        }
        if let i = index(bot.id, place) { say(store.state.seats[i]) }
    }

    /// The server went on in this place: in the session there, or in a new one with the same conversation.
    private func adopt(_ p: BotWire.Moved, from host: UUID) -> Bool {
        guard let bot = bot(p.bot), bot.host == host, p.room == bot.id || channel(p.room) != nil else { return false }
        let place = BotPlace(room: p.room), seat = seats(place).first { $0.bot == bot.id }, before = seat?.session
        if bot.connection != nil {
            // A turn from here keeps its own.
            if case .talking? = seat?.phase {} else if let conversation = p.conversation { edit(bot.id, place) { ($0.conversation, $0.setup) = (conversation, p.setup) } }
            links.reload(bot.id, place)
            return true
        }
        // Something here is at it: that goes on as it is.
        if let seat, before != p.session, seat.running != nil { return false }
        let record = before.flatMap { manager.workspace.sessions[$0] }
        if let id = p.session, p.alive {
            manager.adopt(id, of: bot, on: host, cwd: p.cwd ?? "", conversation: p.conversation, name: title(bot, place), folder: sidebarFolder(on: host))
            edit(bot.id, place) { ($0.session, $0.setup, $0.carried) = (id, p.setup, nil) }
            scheduleIdle(id)
        } else if let conversation = p.conversation, record?.agentSessionId != conversation {
            edit(bot.id, place) { ($0.session, $0.setup, $0.carried) = (nil, p.setup, .copied(conversation)) }
        } else {
            edit(bot.id, place) { $0.setup = p.setup }
            return true
        }
        guard let before, before != p.session else { return true }
        forget(before)
        if manager.live[before] != nil || manager.isPendingRestore(before) { manager.close(before) }
        manager.forget(before)
        return true
    }

    func say(_ text: String, for t: BotTrigger) {
        let place = place(t)
        notice(text, in: place, bot: t.bot)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        changed()
    }

    /// What a seat has seen after `turn`: a quiet trigger's message isn't kept, so the one before it.
    private func seen(_ turn: BotSeat.Turn, _ seat: BotSeat) -> UUID? {
        let place = seat.place, all = store.messages(place)
        // Gone with a restart: a quiet one too.
        guard let at = all.firstIndex(where: { $0.id == turn.message }) else { return seat.seen }
        guard all[at].trigger?.quiet == true else { return turn.message }
        store.drop(turn.message, from: place.room)
        return all[..<at].last { $0.trigger?.quiet != true }?.id
    }

    private func isQuiet(_ turn: BotSeat.Turn, _ place: BotPlace) -> Bool {
        store.messages(place.room).contains { $0.id == turn.message && $0.trigger?.quiet == true }
    }

    func delete(channel id: UUID) {
        dropSeats { $0.place.room == id }
        store.change { s in
            s.channels.removeAll { $0.id == id }
            s.incoming.removeAll { $0.room == id }
            s.unread[id.uuidString] = nil
        }
        store.retire(room: id)
        changed()
    }

    private func dropSeats(_ which: (BotSeat) -> Bool) {
        let gone = store.state.seats.filter(which)
        store.change { s in s.seats.removeAll(where: which) }
        for seat in gone where bot(seat.bot)?.connection != nil {
            links.leave(seat.bot, seat.place)
            asksThere[seat.bot] = nil
            if case .onServer(_, let host) = seat.phase { servers.steer(host, "stop", seat.bot) }
            told[Self.note(seat.bot, seat.place)] = nil
            withdraw([Self.note(seat.bot, seat.place)])
        }
        for id in gone.compactMap(\.session) {
            forget(id)
            if manager.live[id] != nil || manager.isPendingRestore(id) { manager.close(id) }
            manager.forget(id)
        }
    }

    private func forget(_ session: UUID) {
        memos.removeValue(forKey: session)?.idle?.cancel()
        asks[session] = nil
    }

    // MARK: Talking

    func messages(_ place: BotPlace) -> [BotMessage] { store.messages(place) }
    /// What a chat shows: a quiet trigger's question only through what the bot has to say.
    func shownMessages(_ place: BotPlace) -> [BotMessage] { messages(place).filter { !$0.isQuiet } }

    /// What came in there is seen, if it is on screen.
    func seeShown(_ place: BotPlace) {
        guard isShown(place) else { return }
        getReady()
        markSeen(place)
        let ids = store.state.seats.filter { isShown($0.place) }.compactMap(\.session).filter { manager.live[$0]?.status.unread == true }
        guard !ids.isEmpty else { return }
        // Not inside the status change that brought it.
        DispatchQueue.main.async { [weak self] in
            for id in ids {
                self?.manager.apply(.viewed, to: id)
                self?.manager.removeNotification(id)
            }
        }
    }

    func markSeen(_ place: BotPlace) {
        guard unread(place.room) > 0 else { return }
        store.change { $0.unread[place.room.uuidString] = nil }
        // Read: what a connected agent said there leaves Notification Center too, a question once it is answered.
        withdraw(store.state.seats.filter { $0.place.room == place.room && bot($0.bot)?.connection != nil }.map { Self.note($0.bot, $0.place) }.filter { told[$0] == nil })
        changed()
    }

    /// `corral bot say --wait`: who hears of the answers to a message.
    private struct Waiting {
        let message: UUID, place: BotPlace
        let done: ([BotMessage]) -> Void
        let ended: () -> Void
    }
    private var waiting: [UUID: Waiting] = [:]

    /// `done` gets each bot's last word (or why there is none) once nobody is at `message` any more. Returns how to stop that.
    /// `ended`: `corral` was switched off meanwhile.
    func waitForAnswer(to message: UUID, in place: BotPlace, ended: @escaping () -> Void = {}, _ done: @escaping ([BotMessage]) -> Void) -> () -> Void {
        let id = UUID()
        waiting[id] = Waiting(message: message, place: place, done: done, ended: ended)
        checkWaiting()
        return { [weak self] in self?.waiting[id] = nil }
    }

    func stopWaiting() {
        let all = waiting.values
        waiting = [:]
        all.forEach { $0.ended() }
    }

    private func checkWaiting() {
        guard !waiting.isEmpty else { return }
        // Not inside the change: a reply may still be handed on.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let atWork = Set(self.store.state.seats.flatMap { ($0.queue + [$0.running].compactMap { $0 }).map(\.root) })
            for (id, w) in self.waiting where !atWork.contains(w.message) {
                self.waiting[id] = nil
                let all = self.messages(w.place)
                let later = all.firstIndex { $0.id == w.message }.map { all[($0 + 1)...].filter { $0.bot != nil || $0.notice == true } } ?? []
                w.done(later.enumerated().filter { i, m in !later[(i + 1)...].contains { $0.bot == m.bot } }.map(\.element))
            }
        }
    }

    /// The user says `text`, or `from` for them, or another person: posted, and handed to whoever answers there.
    @discardableResult
    func post(_ text: String, in place: BotPlace, from: String? = nil, author: BotAuthor? = nil, id: UUID = UUID()) -> UUID? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An iPhone's sent again: the answer to the first time got lost.
        guard !text.isEmpty, !store.state.deleted.contains(id), !store.messages(place.room).contains(where: { $0.id == id }) else { return nil }
        return post(BotMessage(id: id, text: text, thread: place.thread, from: from, author: author), in: place)
    }

    @discardableResult
    private func post(_ message: BotMessage, in place: BotPlace) -> UUID? {
        let text = message.text
        forgetHandoffs()
        let before = store.messages(place)
        store.append(message, to: place.room)
        let to: [UUID]
        if let channel = channel(place.room) {
            to = BotTalk.answering(text, in: channel, bots: bots, thread: place.thread == nil ? [] : before)
            if to.isEmpty { notice(BotTalk.nobody, in: place) }
        } else {
            to = [place.room]
        }
        for id in to { enqueue(id, place, .init(message: message.id)) }
        changed()
        return message.id
    }

    /// What can still be taken back there: it waits, and no bot has begun on it or read it along with a later one.
    func deletable(_ place: BotPlace) -> Set<UUID> {
        let seats = seats(place)
        let waiting = Set(seats.flatMap { $0.queue.map(\.message) })
        guard !waiting.isEmpty else { return [] }
        let all = store.messages(place), told = Set(seats.flatMap { [$0.seen, $0.current?.message] }.compactMap { $0 })
        let roots = Set(store.messages(place.room).compactMap(\.thread))
        let unread = all.lastIndex { told.contains($0.id) }.map { all[($0 + 1)...] } ?? all[...]
        return Set(unread.filter { waiting.contains($0.id) && $0.bot == nil && $0.notice != true && !roots.contains($0.id) }.map(\.id))
    }

    /// Takes a waiting message back, with its files. Returns why not: a bot may have begun on it a moment ago.
    func delete(_ id: UUID, in place: BotPlace) -> String? {
        guard let message = messages(place).first(where: { $0.id == id }), deletable(place).contains(id) else { return "A bot has already started on it." }
        let asked = seats(place).filter { $0.queue.contains { $0.message == id } }.map(\.bot)
        guard store.delete(id, from: place.room) else { return "The chat couldn’t be saved." }
        let rest = store.messages(place.room)
        let files = AttachedFile.split(message.text).files.filter { f in !rest.contains { $0.text.contains(f.id) } }
        store.change { s in s.incoming.removeAll { i in files.contains { $0.id == i.file } } }
        files.forEach(attachments.remove)
        changed()
        // It may have held up those behind it.
        DispatchQueue.main.async { [weak self] in asked.forEach { self?.pump($0, place) } }
        return nil
    }

    private func forgetHandoffs() {
        let roots = Set(store.state.seats.flatMap { ($0.queue + [$0.current].compactMap { $0 }).map(\.root) })
        handed = handed.filter { roots.contains($0.key) }
    }

    private func notice(_ text: String, in place: BotPlace, bot: UUID? = nil, date: Date = Date()) {
        // A trigger that fails again and again says so once.
        if let last = store.messages(place).last, last.notice == true, last.bot == bot, last.text == text { return }
        store.append(BotMessage(bot: bot, name: self.bot(bot)?.name, text: text, date: date, thread: place.thread, notice: true), to: place.room)
    }

    private func enqueue(_ bot: UUID, _ place: BotPlace, _ turn: BotSeat.Turn) {
        parcels.forgetFailures()
        edit(bot, place) { $0.queue.append(turn) }
        pump(bot, place)
    }

    /// Interrupts every bot at work there and drops what waits.
    func stop(_ place: BotPlace) {
        for seat in seats(place) where seat.running != nil || !seat.queue.isEmpty || work(seat) == .working {
            // Between turns it went on by itself, after a command ended.
            let goesOn = seat.running == nil && work(seat) == .working
            let seen = seat.running.map { self.seen($0, seat) } ?? seat.seen
            for t in seat.queue where isQuiet(t, place) { store.drop(t.message, from: place.room) }
            edit(seat.bot, place) { $0.queue = []; if $0.tidying == nil { $0.phase = .idle }; $0.seen = seen }
            if seat.running != nil || goesOn { notice("Stopped.", in: place, bot: seat.bot) }
            if bot(seat.bot)?.connection != nil {
                links.stop(seat.bot, place)
                if case .onServer(_, let host) = seat.phase {
                    bot(seat.bot).map { asks($0, nil) }
                    servers.steer(host, "stop", seat.bot)
                }
                triggers.turnEnded(seat.bot)
            }
            guard seat.running != nil || goesOn, let id = seat.session, let ls = manager.live[id] else { continue }
            forget(id)
            guard seat.hasStarted || goesOn, ls.launch == nil else {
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
                self.changed()
            }
            scheduleIdle(id)
        }
        changed()
        // Elsewhere they may have waited for this turn's end (a move).
        let stopped = seats(place).map(\.bot)
        DispatchQueue.main.async { [weak self] in stopped.forEach { self?.pumpWaiting($0) } }
    }

    /// Allow or deny `prompt`, if it is still the one that is up.
    @discardableResult
    func answer(_ seat: BotSeat, _ prompt: BotPrompt, allow: Bool) -> Bool {
        if bot(seat.bot)?.connection != nil { return answer(seat, prompt, allow ? .allow : .deny) }
        guard let id = seat.session, let now = self.seat(session: id), work(now) == .waiting(prompt), prompt.canAllow || !allow else { return false }
        return manager.answerPermission(id, allow: allow)
    }

    /// A connected agent's permission or question.
    @discardableResult
    func answer(_ seat: BotSeat, _ prompt: BotPrompt, _ answer: ACPClient.Answer) -> Bool {
        if case .onServer(_, let host) = seat.phase {
            guard asksThere[seat.bot] == prompt, let token = prompt.token, prompt.canAllow || answer != .allow, let bot = bot(seat.bot) else { return false }
            asks(bot, nil)
            var said: [String: Any] = ["token": token, "allow": answer == .allow]
            if case .pick(let n) = answer { said["pick"] = n }
            servers.steer(host, "answer", seat.bot, said)
            changed()
            return true
        }
        guard let ask = links.ask(seat.bot, seat.place), BotPrompt(ask) == prompt else { return false }
        return links.answer(seat.bot, ask, answer)
    }

    // MARK: Turns

    /// Gives the seat its next message once its session can take one.
    private func pump(_ botId: UUID, _ place: BotPlace) {
        guard !manager.terminating, let i = index(botId, place), let bot = bot(botId) else { return }
        let seat = store.state.seats[i]
        guard seat.running == nil, seat.tidying == nil, let turn = seat.queue.first else { return }
        let all = store.messages(place)
        guard let at = all.firstIndex(where: { $0.id == turn.message }) else {
            edit(botId, place) { $0.queue.removeFirst() }
            return pump(botId, place)
        }
        if let host = bot.host {
            guard isSaved(host) else {
                return fail(botId, place, "Its server was removed. Choose where it runs in its settings, then send it again.")
            }
        }
        // The message goes once it is back (`hostsChanged`), and has said what it did meanwhile.
        guard missing(bot) == nil else { return }
        // Files it is to work with: another bot's, or left on a server.
        guard !AttachedFile.split(all[at].text).files.contains(where: inbox.isComing) else { return }
        guard bot.host.map(servers.isReady) ?? true else { return }
        // What the message, and those before it, brought along goes there first.
        let own = AttachedFile.split(all[at].text).files
        let fresh = bot.connection != nil ? seat.conversation == nil
            : seat.session.map { manager.workspace.sessions[$0] == nil } ?? true || seat.setup.map { $0 != setup(bot, place) } ?? false
        switch parcels.ready(own, earlier: files(all, at: at, seat: seat, bot: bot, fresh: fresh).filter { !own.contains($0) }, at: .init(bot)) {
        case .ready: break
        case .wait: return
        // A connected agent gets what fits into the message (`talk`).
        case .failed(let why): if bot.connection == nil { return fail(botId, place, why) }
        }
        if let connection = bot.connection { return talk(bot, connection, seat, turn, all, at) }
        // Its folder can't be read yet: the message goes once its session is back.
        if let id = seat.session, manager.awaitsFolder(id) != nil { return }
        let setup = setup(bot, place)
        let renewed = seat.setup.map { $0 != setup } ?? false
        var session = seat.session.flatMap { manager.workspace.sessions[$0] != nil ? $0 : nil }
        if let id = session, renewed {
            // Set up otherwise now (access, model, job…): it goes on in a new process, with another agent or
            // folder in a new conversation.
            guard manager.live[id].map({ takesMessage($0.status) || $0.launch != nil }) ?? true, let home = home(bot, place) else { return }
            if manager.live[id] != nil || manager.isPendingRestore(id) { manager.close(id) }
            let record = manager.workspace.sessions[id]
            if home.directory != nil, record?.agent != bot.agent || record?.host != bot.host || (record?.agentCwd ?? record?.cwd) != home.directory {
                manager.forget(id)
                forget(id)
                session = nil
                // With its conversation it still knows what it saw.
                edit(botId, place) { $0.session = nil; if case .copied? = $0.carried {} else { $0.seen = nil } }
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
        let machine = bot.host.map(manager.serverName) ?? "this Mac"
        guard agents(on: bot.host).contains(bot.agent) else { return fail(botId, place, "\(bot.agent.displayName) isn't installed on \(machine).") }
        guard let home = home(bot, place) else { return }
        guard home.hooks else {
            return fail(botId, place, "\(bot.agent.displayName)'s status hooks are missing on \(machine), so Corral can't tell when it answers. "
                + "Install them in Settings › \(bot.host == nil ? "Agents" : "Servers"), then send it again.")
        }
        guard let directory = home.directory else {
            return fail(botId, place, "The folder it works in isn't on \(machine): \(workFolder(bot, place) ?? "")")
        }
        let start = launch(bot, place, home: home.path)
        // Corral made the bot's own folder; any other one's trust question goes to the user.
        let isOwn = directory == home.path
        let folder = sidebarFolder(on: bot.host)
        let model = bot.model.isEmpty ? manager.workspace.settings.model(for: bot.agent, named: nil) : bot.model
        if let id = session, manager.resume(id, prompt: (renewed ? start.changed : "") + self.text(all, at: at, seat: seat, bot: bot, fresh: false), extra: start.extra,
                                            vars: start.env, model: model, folder: folder) {
            if isOwn { manager.control.trusted.insert(id) }
            return begin(botId, place, id, setup)
        }
        if session == nil, case .copied(let conversation)? = index(botId, place).flatMap({ store.state.seats[$0].carried }),
           let input = bot.agent.resumeCommand(sessionId: conversation, model: model, extra: start.extra,
                                               prompt: start.changed + self.text(all, at: at, seat: seat, bot: bot, fresh: false)) {
            let id = manager.newSession(agent: bot.agent, cwd: directory, folder: .some(folder), input: input, agentSessionId: conversation, extra: start.extra,
                                        name: title(bot, place), select: false, host: .some(bot.host), vars: start.env, bot: bot.id)
            if isOwn { manager.control.trusted.insert(id) }
            return begin(botId, place, id, setup)
        }
        session = manager.newSession(agent: bot.agent, cwd: directory, folder: .some(folder), model: model,
                                     prompt: start.preamble + self.text(all, at: at, seat: seat, bot: bot, fresh: true), extra: start.extra,
                                     name: title(bot, place), select: false, host: .some(bot.host), vars: start.env, bot: bot.id)
        if let session, isOwn { manager.control.trusted.insert(session) }
        if let session { begin(botId, place, session, setup) }
    }

    private func introduction(_ bot: Bot, _ place: BotPlace) -> String {
        let channel = channel(place.room)
        return BotTalk.introduction(bot, channel, channel.map(members) ?? [], user: store.state.myName)
    }

    /// What a connected agent's conversation was told last (`BotSeat.setup`).
    private func mark(_ intro: String) -> String { SHA256.hash(data: Data(intro.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func talk(_ bot: Bot, _ connection: BotConnection, _ seat: BotSeat, _ turn: BotSeat.Turn, _ all: [BotMessage], _ at: Int) {
        let place = seat.place, intro = introduction(bot, place), mark = mark(intro), spot = BotParcels.Spot(bot)
        // It is still ending the turn that was stopped, or at work as the agent it was before (`linkChanged`).
        guard !links.isEnding(bot.id, place), !links.isElsewhere(bot, connection) else { return }
        edit(bot.id, place) {
            $0.phase = .talking(turn)
            $0.queue.removeFirst()
        }
        changed()
        links.say(bot, connection, in: place, conversation: seat.conversation, files: { [weak self] fresh in
            guard let self else { return [] }
            // One it was to get with a turn that failed too.
            let files = self.files(all, at: at, seat: seat, bot: bot, fresh: fresh).compactMap(self.attachments.find)
            return files.filter { $0.kind == .image || self.parcels.file($0, at: spot) == nil }
        }, left: { [weak self] left in
            guard let self, case let left = left.filter({ self.parcels.file($0, at: spot) == nil }), !left.isEmpty else { return }
            self.notice("\(bot.name) gets only the name of \(left.map { "“\($0.name)”" }.joined(separator: ", ")): it can't open files here, and only images and text can go along.",
                        in: place, bot: bot.id)
        }, text: { [weak self] fresh in
            guard let self else { return "" }
            return (fresh || seat.setup != mark ? intro : "") + self.text(all, at: at, seat: seat, bot: bot, fresh: fresh)
        }, told: { [weak self] conversation in
            guard let self, let now = self.bot(bot.id), now.host == bot.host, now.connection?.isSame(connection) == true else { return }
            self.edit(bot.id, place) { $0.conversation = conversation }
        }, done: { [weak self] end in
            guard let self, let now = self.seats(place).first(where: { $0.bot == bot.id }), now.phase == .talking(turn) else { return }
            self.triggers.turnEnded(bot.id)
            switch end {
            case .gone: break
            case .failed(let why): self.fail(bot.id, place, why)
            case .stopped: self.fail(bot.id, place, "Stopped.")
            case .answered(let text):
                let quiet = self.isQuiet(turn, place), seen = self.seen(turn, now)
                self.edit(bot.id, place) { $0.phase = .idle; $0.seen = seen; $0.setup = mark }
                if !text.isEmpty { self.say(text, now, turn) } else if !quiet { self.notice(BotTalk.finished, in: place, bot: bot.id) }
                self.changed()
                DispatchQueue.main.async { self.pumpWaiting(bot.id) }
            }
            self.notify(bot, place, end)
        })
    }

    /// Connected agents at work: their turns are lost when Corral quits or its connection drops.
    var talking: Int { store.state.seats.count { if case .talking = $0.phase { links.isWorking($0.bot, $0.place) } else { false } } }

    /// Something about a connected agent's turns changed.
    func linkChanged(_ bot: UUID) {
        if let b = self.bot(bot) {
            for seat in store.state.seats where seat.bot == bot {
                let ask = links.ask(bot, seat.place), key = Self.note(bot, seat.place)
                guard told[key] != ask?.token else { continue }
                told[key] = ask?.token
                if let ask { notify(b, seat.place, nil, BotPrompt(ask)) } else { withdraw([key]) }
            }
        }
        changed()
        DispatchQueue.main.async { [weak self] in self?.pumpWaiting(bot) }
    }

    /// What it asks in a turn its server has; nil: nothing any more.
    private func asks(_ bot: Bot, _ ask: BotPrompt?) {
        guard asksThere[bot.id] != ask else { return }
        asksThere[bot.id] = ask
        let place = BotPlace(room: bot.id), key = Self.note(bot.id, place)
        told[key] = ask?.token
        if let ask { notify(bot, place, nil, ask) } else { withdraw([key]) }
    }

    /// As its sessions tell for other bots. `end` nil: it asks.
    private static func note(_ bot: UUID, _ place: BotPlace) -> String { "bot-\(bot.uuidString)-\((place.thread ?? place.room).uuidString)" }

    private func withdraw(_ notes: [String]) { if manager.env.notifications, !notes.isEmpty { manager.env.notifier.withdraw(notes) } }

    /// On the iPhones. `ask`: it waits for the user.
    private func tellPhones(_ bot: UUID, _ place: BotPlace, _ text: String, ask: (kind: NotificationKind, token: String)? = nil, said: Bool = true) {
        guard let bot = self.bot(bot), !text.isEmpty, ask.map({ manager.push.settings.wants($0.kind) }) ?? manager.push.settings.bots,
              let prefix = manager.notePrefix(bot.host, phone: true) else { return }
        let headline = ask.map { $0.kind == .permission ? "Needs permission" : "Asks you" } ?? channel(place.room).map { "#\($0.name)" }
        let key = Self.note(bot.id, place)
        manager.push.offer(PushNote(title: prefix + bot.name, subtitle: headline ?? "", body: BotFiles.plain(text), room: place.room, thread: place.thread, bot: bot.id,
                                    about: PushNote.about(bot: bot.id, room: place.room, thread: place.thread)), bots: true, said: said && ask == nil, sound: true) { [weak self] untouched in
            guard let self else { return false }
            return if let ask { self.told[key] == ask.token } else { untouched || self.store.state.unread[place.room.uuidString, default: 0] > 0 }
        }
    }

    private func notify(_ bot: Bot, _ place: BotPlace, _ end: ACPClient.End?, _ ask: BotPrompt? = nil) {
        if end == nil, let ask { tellPhones(bot.id, place, ask.text, ask: (ask.answers == nil ? .permission : .question, ask.token ?? "")) }
        let prefs = manager.workspace.settings.notifications
        let kind: NotificationKind, body: String
        switch end {
        case nil: (kind, body) = (ask?.answers == nil ? .permission : .question, ask?.text ?? "")
        case .answered(let text): (kind, body) = (.finished, BotFiles.plain(text))
        case .failed(let why): (kind, body) = (.failed, why)
        case .stopped, .gone: return
        }
        guard manager.env.notifications, prefs[kind].on, prefs.whileActive || !manager.env.appIsActive(), !isShown(place), !body.isEmpty, body != BotTalk.silent,
              let prefix = manager.notePrefix(bot.host) else { return }
        let title = prefix + (kind == .permission ? "\(bot.name) needs permission" : kind == .question ? "\(bot.name) asks" : bot.name)
        var note = CorralNote(id: Self.note(bot.id, place), title: title, subtitle: channel(place.room).map { "#\($0.name)" } ?? "",
                              body: prefs.showDetails ? SessionManager.shown(body, limit: 200) : "", sound: prefs[kind].sound, session: nil, place: place)
        note.picture = MainActor.assumeIsolated { BotPictures.url(bot, store) }
        manager.env.notifier.post(note)
    }

    /// At its prompt: idle, or finished with a command still running in the background.
    private func takesMessage(_ s: LiveStatus) -> Bool {
        s.agent != .shell && ([.idle, .done, .error].contains(s.activity) || s.inBackground)
    }

    /// The folder it was given to work in there; nil: its own.
    private func workFolder(_ bot: Bot, _ place: BotPlace) -> String? {
        // A channel's folder is one on this Mac.
        (bot.host == nil ? channel(place.room)?.directory : nil) ?? bot.directory
    }

    // MARK: Files

    /// The bot's files for a start in `place`; nil: a server has them and is being asked, `pump` runs again
    /// with its answer.
    private func home(_ bot: Bot, _ place: BotPlace) -> Home? {
        if bot.host == nil, bot.unsent == nil {
            let path = store.home(bot).path, work = workFolder(bot, place) ?? path
            return Home(path: path, directory: SessionManager.isDirectory(work) ? work : nil, hooks: manager.integrations.installed(bot.agent))
        }
        switch files[bot.id] {
        case .ready(let home): return home
        case .asking: return nil
        case nil: break
        }
        // A turn still at work where it ran before may note something: it moves after that (`settle`).
        if case .moved? = bot.unsent, store.state.seats.contains(where: { $0.bot == bot.id && ($0.running != nil || $0.tidying != nil) }) { return nil }
        // Nor before it is known whether there is one.
        if case .moved(let from?, _)? = bot.unsent, !servers.isReady(from) { return nil }
        let ask = UUID()
        files[bot.id] = .asking(ask)
        fetch(bot, ask) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let home):
                self.carry(bot, home, ask) { arrived in
                    guard arrived else {
                        self.files[bot.id] = nil
                        return self.changed()
                    }
                    self.files[bot.id] = home.map { .ready($0) }
                    self.store.change { s in
                        if let i = s.bots.firstIndex(where: { $0.id == bot.id }) { s.bots[i].unsent = nil }
                    }
                    if case .moved(let from?, _)? = bot.unsent, from != bot.host { self.retire(BotHomes.name(bot), on: from) }
                    if self.reviewSoul(bot.id, BotPlace(room: bot.id)) { self.sendSoul(bot.id) }
                    self.pumpWaiting(bot.id)
                    self.files[bot.id] = nil
                    // Its triggers can go there now.
                    self.servers.changed()
                }
            case .failure(.away):
                // The message waits for it (`hostsChanged`).
                self.files[bot.id] = nil
                self.changed()
            case .failure(.said(let why)):
                self.files[bot.id] = nil
                for seat in self.waiting(bot.id) { self.fail(bot.id, seat.place, why) }
            }
        }
        return nil
    }

    func isSaved(_ host: UUID) -> Bool { manager.workspace.settings.hosts.contains { $0.id == host } }

    /// A server its next start needs that isn't connected: the one it runs on, or the one its files are on.
    private func missing(_ bot: Bot) -> UUID? {
        var needed = [bot.host]
        if case .moved(let from, _)? = bot.unsent { needed.insert(from, at: 0) }
        return needed.compactMap { $0 }.first { isSaved($0) && !manager.hosts.state($0).isConnected }
    }

    private func pumpWaiting(_ bot: UUID) {
        for seat in waiting(bot) { pump(bot, seat.place) }
    }

    private func waiting(_ bot: UUID) -> [BotSeat] {
        store.state.seats.filter { $0.bot == bot && $0.running == nil && !$0.queue.isEmpty }
    }

    private enum Problem: Error {
        case said(String)
        /// The connection went.
        case away
    }

    /// Brings its files to where it runs: from the server it ran on before, or what was changed here. The copy
    /// here follows. No home: it runs here now. Ends without an answer once `id` isn't what is being asked
    /// (the bot was changed or deleted meanwhile).
    private func fetch(_ bot: Bot, _ id: UUID, _ done: @escaping (Result<Home?, Problem>) -> Void) {
        if case .moved(let from?, let edited)? = bot.unsent, isSaved(from) {
            return ask(from, bot, id, [:]) { [weak self] result in
                switch result {
                case .success(let reply):
                    self?.store.keep((reply["files"] as? [String: String] ?? [:]).filter { !edited.contains($0.key) }, of: bot)
                    var bot = bot
                    bot.unsent = .moved(from: nil, edited: edited)
                    self?.fetch(bot, id, done)
                case .failure(.said(let why)): done(.failure(.said("Its memory is still on \(self?.manager.serverName(from) ?? "the other server"). \(why)")))
                case .failure(.away): done(.failure(.away))
                }
            }
        }
        // What it made of its soul in its last turn there, before that goes anywhere.
        if case .moved? = bot.unsent { reviewSoul(bot.id, BotPlace(room: bot.id)) }
        guard let host = bot.host else { return done(.success(nil)) }
        let sent = switch bot.unsent { case nil: [String](); case .edited(let files)?: files; case .moved?: BotHomes.files }
        ask(host, bot, id, Dictionary(uniqueKeysWithValues: sent.map { ($0, store.read($0, of: bot)) })) { [weak self] result in
            done(result.map { reply in
                self?.store.keep(reply["files"] as? [String: String] ?? [:], of: bot)
                let path = reply["path"] as? String ?? ""
                return Home(path: path, directory: bot.directory == nil ? path : reply["directory"] as? String, hooks: reply["hooks"] as? Bool ?? true)
            })
        }
    }

    /// Writes `put` into the bot's folder on `host`, also what isn't there at all, and answers with all of it.
    private func ask(_ host: UUID, _ bot: Bot, _ id: UUID, _ put: [String: String], again: Bool = true,
                     _ done: @escaping (Result<[String: Any], Problem>) -> Void) {
        let name = manager.serverName(host)
        guard manager.hosts.state(host).isConnected else { return done(.failure(.away)) }
        // It is in use there (again).
        store.change { $0.retired.removeAll { $0 == .init(host: host, name: BotHomes.name(bot)) } }
        var m: [String: Any] = ["t": "bot-home", "name": BotHomes.name(bot), "put": put, "agent": bot.agent.rawValue]
        m["directory"] = bot.directory
        manager.hosts.request(host, m) { [weak self] reply in
            guard let self, self.isAsking(bot.id, id) else { return }
            guard let reply else {
                // Lost with the connection, whose new state comes after this, or too late: once more.
                return DispatchQueue.main.asyncAfter(deadline: .now() + Self.askAgain) { [weak self] in
                    guard let self, self.isAsking(bot.id, id) else { return }
                    if !again, self.manager.hosts.state(host).isConnected { return done(.failure(.said("\(name) didn't answer. Send it again."))) }
                    self.ask(host, bot, id, put, again: false, done)
                }
            }
            guard reply["t"] as? String == "bot-home" else {
                return done(.failure(.said("\(name) couldn't open its files: \(reply["error"] as? String ?? "unknown error").")))
            }
            let there = reply["files"] as? [String: String] ?? [:]
            let missing = BotHomes.files.filter { there[$0] == nil && put[$0] == nil }
            guard !missing.isEmpty else { return done(.success(reply)) }
            self.ask(host, bot, id, Dictionary(uniqueKeysWithValues: missing.map { ($0, self.store.read($0, of: bot)) }), done)
        }
    }

    // MARK: Conversations that move

    private static let copying = DispatchQueue(label: "corral.bots.conversations", qos: .userInitiated)

    private var conversations: ConversationFiles {
        ConversationFiles(roots: localRoots, aside: store.root.appendingPathComponent("removed", isDirectory: true))
    }

    private var localRoots: Conversation.Roots {
        let r = manager.env.roots
        return Conversation.Roots(claude: r.claudeProjects.path, codex: Conversation.Roots.standard().codex, pi: r.piSessions.path)
    }

    private enum Copied {
        case there(String)
        case refused
        /// No answer: the connection, most likely.
        case lost
    }

    /// Copies the conversations the bot had elsewhere to where it runs now, one after the other (`BotSeat.carried`).
    /// One that can't be copied goes on from the chat's last messages. `done(false)`: a server went away meanwhile.
    private func carry(_ bot: Bot, _ home: Home?, _ ask: UUID, _ done: @escaping (Bool) -> Void) {
        guard ConversationFiles.travels(bot.agent) else { return done(true) }
        let moving = store.state.seats.filter { seat in
            guard seat.bot == bot.id, seat.carried == nil, let r = seat.session.flatMap({ manager.workspace.sessions[$0] }) else { return false }
            return r.host != bot.host && r.agent == bot.agent && r.agentSessionId != nil
        }
        func next(_ i: Int, again: Bool = true) {
            guard i < moving.count else { return done(true) }
            let seat = moving[i], record = seat.session.flatMap { manager.workspace.sessions[$0] }
            let folder = bot.host == nil ? workFolder(bot, seat.place) ?? store.home(bot).path : home?.directory
            guard let record, let id = record.agentSessionId, let folder else { return next(i + 1) }
            copy(bot, ask, id, from: record.host, folder: folder) { [weak self] copied in
                guard let self else { return }
                // Its channel may be gone meanwhile.
                guard self.index(bot.id, seat.place) != nil else { return next(i + 1) }
                switch copied {
                case .there(let id):
                    self.edit(bot.id, seat.place) { $0.carried = .copied(id) }
                    return next(i + 1)
                case .lost where again || self.missing(bot) != nil:
                    // The connection's new state comes after this.
                    return DispatchQueue.main.asyncAfter(deadline: .now() + Self.askAgain) { [weak self] in
                        guard let self, self.isAsking(bot.id, ask) else { return }
                        if self.missing(bot) != nil { done(false) } else { next(i, again: false) }
                    }
                case .lost, .refused:
                    self.edit(bot.id, seat.place) { $0.carried = .failed }
                    self.notice("Its conversation couldn't be brought along: it goes on from the last messages here.", in: seat.place, bot: bot.id)
                    next(i + 1)
                }
            }
        }
        next(0)
    }

    /// Part by part. Ends without an answer once `ask` isn't what is being asked.
    private func copy(_ bot: Bot, _ ask: UUID, _ id: String, from: UUID?, folder: String, _ done: @escaping (Copied) -> Void) {
        let agent = bot.agent, files = conversations
        if let from, !isSaved(from) { return done(.refused) }
        /// The files here, off the main thread.
        func here<T: Sendable>(_ work: @escaping @Sendable () throws -> T?, _ then: @escaping (T?) -> Void) {
            Self.copying.async { [weak self] in
                let result = Result { try work() }
                DispatchQueue.main.async {
                    guard let self, self.isAsking(bot.id, ask) else { return }
                    if case .success(let r) = result { then(r) } else { done(.refused) }
                }
            }
        }
        func request(_ host: UUID, _ m: [String: Any], _ reply: @escaping ([String: Any]) -> Void) {
            manager.hosts.request(host, ["t": "bot-home", "conversation": m], timeout: 30) { [weak self] r in
                guard let self, self.isAsking(bot.id, ask) else { return }
                guard let r else { return done(.lost) }
                if r["t"] as? String == "bot-home" { reply(r) } else { done(.refused) }
            }
        }
        func read(_ offset: Int64, _ got: @escaping (ConversationFiles.Part) -> Void) {
            guard let from else {
                return here({ files.read(agent, id: id, offset: offset) }) { if let part = $0 { got(part) } else { done(.refused) } }
            }
            request(from, ["agent": agent.rawValue, "id": id, "offset": offset]) { r in
                guard let data = (r["data"] as? String).flatMap({ Data(base64Encoded: $0) }), let name = r["name"] as? String,
                      let size = (r["size"] as? NSNumber)?.int64Value else { return done(.refused) }
                got(.init(data: data, size: size, name: name))
            }
        }
        /// `there`: its id once the last part is written.
        func write(_ part: ConversationFiles.Part, _ offset: Int64, last: Bool, _ then: @escaping (_ there: String?) -> Void) {
            guard let host = bot.host else {
                return here({ try files.write(agent, name: part.name, cwd: folder, offset: offset, data: part.data, last: last) }, then)
            }
            request(host, ["agent": agent.rawValue, "name": part.name, "cwd": folder, "offset": offset, "data": part.data.base64EncodedString(), "last": last]) { r in
                then(r["conversation"] as? String)
            }
        }
        /// `size`: as of the first part.
        func step(_ offset: Int64, _ size: Int64?) {
            read(offset) { part in
                var part = part
                guard !part.data.isEmpty else { return done(.refused) }
                let size = size ?? part.size
                part.data = part.data.prefix(Int(min(Int64(part.data.count), size - offset)))
                let end = offset + Int64(part.data.count)
                write(part, offset, last: end >= size) { there in
                    if end < size { step(end, size) } else { done(there.map(Copied.there) ?? .refused) }
                }
            }
        }
        step(0, nil)
    }

    // MARK: Soul

    /// A soul the bot changed is kept as its newest version, or undone here (true) when only the user may.
    @discardableResult
    private func reviewSoul(_ id: UUID, _ place: BotPlace) -> Bool {
        guard let bot = bot(id) else { return false }
        let now = store.read("SOUL.md", of: bot)
        guard let held = store.heldSoul(bot) else { store.keepSoul(now, of: bot); return false }
        guard now != held else { return false }
        defer { changed() }
        guard bot.soulRule == .never else {
            store.keepSoul(now, of: bot)
            notice("Its soul changed. The earlier one is in its settings.", in: place, bot: id)
            return false
        }
        store.setAside(now, "\(bot.folder)-SOUL.md")
        guard (try? store.writeSoul(held, of: bot)) != nil else { return false }
        notice("Its soul was changed, which its settings don't allow: undone.", in: place, bot: id)
        return true
    }

    /// The soul here goes to its server at once; until that has it, with the next start.
    private func sendSoul(_ id: UUID) {
        guard let bot = bot(id), let host = bot.host else { return }
        func mark(_ unsent: Bot.Unsent?) {
            store.change { s in if let i = s.bots.firstIndex(where: { $0.id == id }) { s.bots[i].unsent = unsent } }
        }
        let unsent = Self.unsent(bot, before: bot, edited: ["SOUL.md"]), text = store.read("SOUL.md", of: bot)
        mark(unsent)
        guard unsent == .edited(["SOUL.md"]) else { return }
        manager.hosts.request(host, ["t": "bot-home", "name": BotHomes.name(bot), "put": ["SOUL.md": text]]) { [weak self] reply in
            guard let self, reply?["t"] as? String == "bot-home", let now = self.bot(id), now.host == host, now.unsent == unsent,
                  self.store.read("SOUL.md", of: now) == text else { return }
            mark(nil)
        }
    }

    private func isAsking(_ bot: UUID, _ id: UUID) -> Bool { if case .asking(id)? = files[bot] { true } else { false } }

    /// Puts a bot's folder on `host` aside, now or once it connects.
    private func retire(_ name: String, on host: UUID) {
        let folder = BotStore.Retired(host: host, name: name)
        store.change { if !$0.retired.contains(folder) { $0.retired.append(folder) } }
        sendRetired()
    }

    private func sendRetired() {
        for folder in store.state.retired {
            guard isSaved(folder.host) else {
                store.change { $0.retired.removeAll { $0 == folder } }
                continue
            }
            guard manager.hosts.state(folder.host).isConnected else { continue }
            manager.hosts.request(folder.host, ["t": "bot-home", "name": folder.name, "retire": true]) { [weak self] reply in
                guard reply?["t"] as? String == "bot-home" else { return }
                self?.store.change { $0.retired.removeAll { $0 == folder } }
            }
        }
    }

    /// After a turn: what the bot noted on its server, for its form and in case it moves, and what became of its soul.
    private func copyBack(_ id: UUID, _ place: BotPlace) {
        guard let bot = bot(id) else { return }
        // Moved: the last word comes with its files (`fetch`).
        if case .moved? = bot.unsent { return }
        guard let host = bot.host else { reviewSoul(id, place); return }
        manager.hosts.request(host, ["t": "bot-home", "name": BotHomes.name(bot)]) { [weak self] reply in
            guard let self, let now = self.bot(id), now.host == host else { return }
            if case .moved? = now.unsent { return }
            let edited = now.unsent?.edited ?? []
            self.store.keep((reply?["files"] as? [String: String] ?? [:]).filter { !edited.contains($0.key) }, of: now)
            if self.reviewSoul(id, place) { self.sendSoul(id) }
        }
    }

    /// A server came or went: messages waiting for it go, turns lost with it end.
    private func hostsChanged() {
        servers.hostsChanged()
        links.hostsChanged()
        inbox.start()
        getReady()
        for seat in store.state.seats {
            guard case .onServer(_, let host) = seat.phase, !isSaved(host) else { continue }
            fail(seat.bot, seat.place, "Its server was removed.")
        }
        for seat in store.state.seats {
            guard case .resumed(_, let instance?, _) = seat.phase, let id = seat.session, let host = manager.workspace.sessions[id]?.host,
                  case .connected(let info) = manager.hosts.state(host), info.instance != instance else { continue }
            sessionRestarted(id)
        }
        if !store.state.retired.isEmpty { sendRetired() }
        let away = store.state.seats.filter { seat in
            seat.running == nil && !seat.queue.isEmpty && bot(seat.bot).map { $0.host != nil || $0.unsent != nil } == true
        }
        guard !away.isEmpty else { return }
        for seat in away { pump(seat.bot, seat.place) }
        changed()
    }

    /// Everything a session gets at its start except the memory: a change means it starts anew.
    private func setup(_ bot: Bot, _ place: BotPlace) -> String {
        let channel = channel(place.room)
        var parts: [String] = [bot.agent.rawValue, access(bot).rawValue, bot.model, bot.name, bot.host?.uuidString ?? ""]
        parts += [workFolder(bot, place) ?? "", store.read("SOUL.md", of: bot), bot.soulRule?.rawValue ?? ""]
        parts.append(bot.memoryEdited.map { "\($0.timeIntervalSince1970)" } ?? "")
        parts += [channel?.name ?? "", channel.map { members($0).map(\.name).joined(separator: "\n") } ?? ""]
        parts.append("\(manager.workspace.settings.control)")
        // Only then: nothing changes for the conversations of those who don't use it.
        if manager.workspace.settings.botsTell { parts.append("tells") }
        parts += [BotTalk.edition, store.state.myName ?? ""]
        return SHA256.hash(data: Data(parts.joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func begin(_ bot: UUID, _ place: BotPlace, _ session: UUID, _ setup: String) {
        forget(session)
        let turns = manager.live[session]?.status.turn ?? 0
        edit(bot, place) {
            $0.session = session
            $0.setup = setup
            $0.carried = nil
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
        let message = readable(all[at], for: bot)
        return BotTalk.turn(message, history: BotTalk.history(all[..<at], seen: seat.seen, bot: bot.id, fresh: fresh).map { readable($0, for: bot) },
                            channel: channel(seat.place.room), from: message.bot == nil ? nil : message.name, user: store.state.myName)
    }

    /// Files that came with the message at `at` and with those told along with it.
    private func files(_ all: [BotMessage], at: Int, seat: BotSeat, bot: Bot, fresh: Bool) -> [AttachedFile] {
        (BotTalk.history(all[..<at], seen: seat.seen, bot: bot.id, fresh: fresh).suffix(BotTalk.maxHistory) + [all[at]]).filter { $0.bot != bot.id }.flatMap { AttachedFile.split($0.text).files }
    }

    /// Its files as `bot` finds them where it runs; only the names of those that aren't there.
    private func readable(_ message: BotMessage, for bot: Bot) -> BotMessage {
        var m = message
        m.text = AttachedFile.renamed(m.text) { parcels.file($0, at: .init(bot))?.mention(agent: bot.connection == nil ? bot.agent.rawValue : nil) }
        return m
    }

    private func title(_ bot: Bot, _ place: BotPlace) -> String {
        bot.name + (channel(place.room).map { " · #\($0.name)" } ?? "") + (place.thread == nil ? "" : " · thread")
    }

    private func launch(_ bot: Bot, _ place: BotPlace, home: String) -> BotStart {
        let channel = channel(place.room)
        return BotStart(bot, access: access(bot), home: home, soul: store.read("SOUL.md", of: bot), memory: store.read("MEMORY.md", of: bot),
                        channel: channel, members: channel.map(members) ?? [], corral: manager.workspace.settings.control,
                        tells: manager.workspace.settings.botsTell, user: store.state.myName)
    }

    /// Bots' sessions sit in one folder per device: the sidebar hides it, the iPhone shows it folded. Never one
    /// of the user's with that name.
    private func sidebarFolder(on host: UUID?) -> UUID {
        let ws = manager.workspace
        for case .folder(let id, let children) in ws.tree {
            guard let f = ws.folders[id], f.host == host, f.name == Self.folderName, !children.isEmpty, ws.listed(children).isEmpty else { continue }
            return id
        }
        let made = manager.newFolder(name: Self.folderName, auto: true, host: host)
        manager.setExpanded(made, false)
        return made
    }

    // MARK: How turns end

    func note(_ msg: HookWire.Message) {
        // Another one while one is up.
        if msg.event.agent == .opencode, ["permission.asked", "permission.updated"].contains(msg.event.event), seat(session: msg.surface) != nil { newAsk(msg.surface) }
        if msg.event.event == "PermissionRequest", let s = manager.live[msg.surface]?.status, SessionManager.promptToken(s) != nil,
           seat(session: msg.surface) != nil { memos[msg.surface, default: Memo()].crowded = true }
        guard msg.event.event == "Stop", let text = msg.event.lastMessage, let seat = seat(session: msg.surface),
              seat.phase != .idle, seat.tidying == nil else { return }
        memos[msg.surface, default: Memo()].reply = text
    }

    private func statusChanged(_ id: UUID) {
        guard let seat = seat(session: id), let s = manager.live[id]?.status else { return }
        if s.activity != .needsInput {
            memos[id]?.crowded = false
            newAsk(id)
        }
        switch seat.phase {
        case .idle, .open:
            if case .open(let turn) = seat.phase { followUp(id, seat, turn, s) }
            pump(seat.bot, seat.place)
            if self.seat(session: id).flatMap(work) != drawn[id] { changed() }
            return
        case .tidying(let step): return tidyChanged(id, seat, step, s)
        // Over already, or its server's to end, whatever the session does here.
        case .ending, .onServer, .talking: return changed()
        case .starting, .working, .resumed: break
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
        case (.working(let turn), .working(.background)), (.resumed(let turn, _, _), .working(.background)):
            if let text = takeReply(id) { deliver(id, seat, turn, text, then: .open(turn)) }
        case (.working(let turn), .done), (.resumed(let turn, _, true), .done): finish(id, seat, turn, retry: true)
        case (.resumed(let turn, _, false), .done) where s.hooksSeen: finish(id, seat, turn, retry: true)
        // Its server reports again. Idle until then: only its look so far.
        case (.resumed(let turn, _, _), .working) where s.hooksSeen: edit(seat.bot, seat.place) { $0.phase = .working(turn) }
        case (.resumed(_, _, true), .idle) where s.hooksSeen: fail(seat.bot, seat.place, "Stopped.")
        case (.working, .error(let why)), (.resumed(_, _, true), .error(let why)): fail(seat.bot, seat.place, why ?? "Something went wrong.")
        case (.working, .idle): fail(seat.bot, seat.place, "Stopped.")
        default: break
        }
    }

    private func takeReply(_ id: UUID) -> String? {
        defer { memos[id]?.reply = nil }
        return memos[id]?.reply.map { manager.admitted($0, from: manager.workspace.sessions[id]?.host) }
    }

    /// The background command ended and the agent added something (or not).
    private func followUp(_ id: UUID, _ seat: BotSeat, _ turn: BotSeat.Turn, _ s: LiveStatus) {
        guard s.activity == .done || s.activity == .error || s.inBackground else { return }
        if !s.inBackground { edit(seat.bot, seat.place) { $0.phase = .idle } }
        if let text = takeReply(id) { say(text, seat, turn) }
    }

    /// A resume without the message (the server its session ran in went away): the turn is over.
    func sessionRestarted(_ id: UUID) {
        guard let seat = seat(session: id) else { return }
        if seat.tidying != nil { return tidyEnded(id) }
        guard seat.running != nil else { return }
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
        if let host = record.host {
            return manager.hosts.request(host, ["t": "conversation", "session": id.uuidString]) { reply in
                done(Conversation.lastAnswer((reply?["messages"] as? [[String: Any]])?.map {
                    Conversation.Message(role: $0["role"] as? String ?? "", text: $0["text"] as? String ?? "")
                }))
            }
        }
        switch record.agent {
        case .opencode:
            Task { @MainActor in
                done(Conversation.lastAnswer(await Conversation.openCode(id: sid, home: NSHomeDirectory(), environment: ShellEnvironment.full)))
            }
        default:
            let place = Conversation.locate(agent: record.agent.rawValue, path: nil, id: sid, roots: localRoots)
            done(Conversation.lastAnswer(place.flatMap { Conversation.read(agent: record.agent.rawValue, $0)?.messages }))
        }
    }

    private func deliver(_ id: UUID, _ seat: BotSeat, _ turn: BotSeat.Turn, _ raw: String, then next: BotSeat.Phase = .idle) {
        let quiet = isQuiet(turn, seat.place), seen = seen(turn, seat)
        edit(seat.bot, seat.place) { $0.phase = next; $0.seen = seen }
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !quiet { notice(BotTalk.finished, in: seat.place, bot: seat.bot) }
        } else {
            say(raw, seat, turn)
        }
        settle(id, seat)
    }

    private func say(_ raw: String, _ seat: BotSeat, _ turn: BotSeat.Turn, id: UUID = UUID(), date: Date = Date()) {
        let text = manager.cut(raw, of: bot(seat.bot)?.host).trimmingCharacters(in: .whitespacesAndNewlines), place = seat.place
        guard !text.isEmpty, text != BotTalk.silent else { return }
        let posted = bot(seat.bot).map { manager.isSandbox($0.host) ? text : inbox.take(text, from: $0, in: place) } ?? text
        let reply = BotMessage(id: id, bot: seat.bot, name: bot(seat.bot)?.name, text: posted, date: date, thread: place.thread)
        store.append(reply, to: place.room)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        if Self.isFresh(date) { tellPhones(seat.bot, place, text) }
        guard let channel = channel(place.room) else { return changed() }
        let next = BotTalk.handoffs(BotFiles.split(text).text, from: seat.bot, in: channel, bots: bots, left: BotTalk.maxHandoffs - handed[turn.root, default: 0])
        // A bot that asks first can't have one with full access do it unasked.
        let asks = bot(seat.bot).map { access($0) == .ask } ?? true
        // Nor does one in a sandbox start any outside of it.
        let home = bot(seat.bot)?.host, shut = manager.isSandbox(home)
        let held = next.to.compactMap { bot($0) }.filter { asks && access($0) == .full || shut && $0.host != home }
        if !held.isEmpty {
            let names = held.map { "@\($0.name)" }.joined(separator: ", ")
            let me = bot(seat.bot)?.name ?? "this bot", why = shut ? "\(me) is in a sandbox" : "full access, while \(me) asks first"
            notice("Not passed on to \(names): \(why). Mention \(names) yourself to go on.",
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

    /// `corral bot tell`: in its chat at once, wakes nobody. False: too often.
    func tell(_ text: String, from id: UUID, in place: BotPlace) -> Bool {
        guard let bot = bot(id), tells.take(id) else { return false }
        told(text, by: bot, in: place)
        return true
    }

    private func told(_ text: String, by bot: Bot, in place: BotPlace, id: UUID = UUID(), date: Date = Date()) {
        let text = manager.cut(text, of: bot.host)
        guard !store.messages(place).contains(where: { $0.id == id }) else { return }
        store.append(BotMessage(id: id, bot: bot.id, name: bot.name, text: manager.isSandbox(bot.host) ? text : inbox.take(text, from: bot, in: place), date: date, thread: place.thread), to: place.room)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        notify(bot, place, .answered(text))
        if Self.isFresh(date) { tellPhones(bot.id, place, text) }
        changed()
    }

    /// What a bot's relative paths start from, and all one that asks first may send files from.
    func sendingFolders(_ bot: Bot, _ place: BotPlace) -> [String] {
        if let c = bot.connection { return [c.folder] }
        if bot.host == nil {
            let own = store.home(bot).path
            return [workFolder(bot, place) ?? own, own]
        }
        // Its server adds its own folder there (`BotFiles.reply`).
        return seats(place).first { $0.bot == bot.id }?.session.flatMap { manager.workspace.sessions[$0]?.cwd }.map { [$0] } ?? []
    }

    /// A file is here now: the chat shows it, and a bot may have waited for it.
    func arrived() {
        changed()
        for seat in store.state.seats where seat.running == nil && !seat.queue.isEmpty { pump(seat.bot, seat.place) }
    }

    func didNotArrive(_ f: BotIncoming, _ why: String) {
        if bot(f.room) != nil || channel(f.room) != nil {
            notice("“\(f.name)” couldn't be sent: \(why).", in: BotPlace(room: f.room, thread: f.thread), bot: f.bot)
        }
        arrived()
    }

    /// An older one its server has told already.
    private static func isFresh(_ date: Date) -> Bool { -date.timeIntervalSinceNow < 60 }

    private func fail(_ bot: UUID, _ place: BotPlace, _ why: String) {
        guard let i = index(bot, place) else { return }
        let seat = store.state.seats[i]
        if let id = seat.session { forget(id) }
        // One it may not have got stays unseen: the next message brings it along.
        let failed = seat.running ?? seat.queue.first, seen = failed.map { self.seen($0, seat) }
        edit(bot, place) {
            if $0.hasStarted, let seen { $0.seen = seen }
            if $0.running != nil { $0.phase = .idle } else if !$0.queue.isEmpty { $0.queue.removeFirst() }
        }
        notice(why, in: place, bot: bot)
        if !isShown(place) { store.change { $0.unread[place.room.uuidString, default: 0] += 1 } }
        if why != "Stopped." { tellPhones(bot, place, why, said: false) }
        if let id = seat.session { settle(id, seat) } else { DispatchQueue.main.async { [weak self] in self?.pump(bot, place) } }
        changed()
    }

    /// After a turn: the next message, or closing once nobody writes for a while.
    private func settle(_ id: UUID, _ seat: BotSeat) {
        changed()
        copyBack(seat.bot, seat.place)
        triggers.turnEnded(seat.bot)
        // Not inside the status change that ended the turn. Its other places may have waited for this one (a move).
        DispatchQueue.main.async { [weak self] in self?.pumpWaiting(seat.bot) }
        scheduleIdle(id)
    }

    func scheduleIdle(_ id: UUID) {
        memos[id]?.idle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.memos[id]?.idle = nil
            guard let now = self.seat(session: id), let ls = self.manager.live[id] else { return }
            // In use: looked at again later.
            guard now.running == nil, now.tidying == nil, now.queue.isEmpty, self.manager.workspace.selected != id,
                  ![.working, .needsInput].contains(ls.status.activity) else { return self.scheduleIdle(id) }
            self.tidy(id, now, ls)
        }
        memos[id, default: Memo()].idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleClose, execute: work)
    }

    // MARK: Putting an idle conversation in order

    /// The last thing said there: nothing new since `BotSeat.tidied`, nothing to put in order. A quiet trigger that
    /// found nothing leaves none.
    private func lastSaid(_ place: BotPlace) -> UUID? { store.messages(place).last { $0.notice != true && !$0.isQuiet }?.id }

    /// Its memory is brought up to date, its conversation compacted, its session closed.
    private func tidy(_ id: UUID, _ seat: BotSeat, _ ls: LiveSession) {
        // It has moved: what it would note there now is lost.
        guard manager.workspace.sessions[id]?.host == bot(seat.bot)?.host, ls.launch == nil, takesMessage(ls.status), ls.status.activity != .error, ls.status.hooksSeen, !manager.control.quit.contains(id),
              let last = lastSaid(seat.place), last != seat.tidied else { return manager.close(id) }
        edit(seat.bot, seat.place) { $0.phase = .tidying(.memory(turns: ls.status.turn)) }
        limitTidy(id, tidyLimit)
        manager.typeText(BotTalk.tidy, into: id, submit: true) { [weak self] outcome in
            guard let self, let now = self.seat(session: id), case .memory? = now.tidying else { return }
            guard outcome == .sent else { return self.tidyEnded(id) }
            // Turns before its Return were someone else's.
            self.edit(now.bot, now.place) { $0.phase = .tidying(.memory(turns: self.manager.live[id]?.status.turn ?? 0)) }
        }
    }

    private func limitTidy(_ id: UUID, _ limit: TimeInterval) {
        memos[id]?.idle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.tidyEnded(id) }
        memos[id, default: Memo()].idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + limit, execute: work)
    }

    private func tidyChanged(_ id: UUID, _ seat: BotSeat, _ step: BotSeat.Tidy, _ s: LiveStatus) {
        defer { changed() }
        if manager.control.quit.contains(id) || s.activity == .exited || s.activity == .error { return tidyEnded(id) }
        switch step {
        case .memory(let turns):
            guard s.turn != turns, s.activity == .done || s.activity == .idle else { return }
            copyBack(seat.bot, seat.place)
            triggers.turnEnded(seat.bot)
            // Stopped from its terminal, or somebody wrote meanwhile: they come first.
            guard s.activity == .done, seat.queue.isEmpty else { return tidyEnded(id, clean: true) }
            let last = lastSaid(seat.place)
            edit(seat.bot, seat.place) { $0.phase = .tidying(.compacting(began: false)); $0.tidied = last }
            limitTidy(id, s.agent == .codex ? compactUnseen : compactStart)
            // Not inside the status change that ended the turn.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.seat(session: id)?.tidying == .compacting(began: false) else { return }
                // Its terminal was opened meanwhile: this could end up in what the user types there.
                guard self.manager.workspace.selected != id else { return self.tidyEnded(id, clean: true) }
                self.manager.typeText(BotTalk.compact, into: id, submit: true) { if $0 != .sent { self.tidyEnded(id) } }
            }
        case .compacting(began: false):
            guard s.activity == .working else { return }
            edit(seat.bot, seat.place) { $0.phase = .tidying(.compacting(began: true)) }
            limitTidy(id, tidyLimit)
        case .compacting(began: true):
            if s.activity != .working, s.activity != .needsInput { tidyEnded(id, clean: true) }
        }
    }

    /// Its session closes; `clean`: at its prompt, it can take what was written meanwhile. Else that resumes it.
    private func tidyEnded(_ id: UUID, clean: Bool = false) {
        // Heard late (a Return that never went in): the timer may be the next round's by now.
        guard seat(session: id)?.tidying != nil else { return }
        memos[id]?.idle?.cancel()
        // Not inside the status change that ended it, whose notification `mutes` still has to hold back.
        DispatchQueue.main.async { [weak self] in
            guard let self, let seat = self.seat(session: id), seat.tidying != nil else { return }
            self.forget(id)
            self.edit(seat.bot, seat.place) { $0.phase = .idle }
            if self.manager.live[id] != nil {
                // Its terminal is being used.
                if seat.queue.isEmpty, self.manager.workspace.selected == id { self.scheduleIdle(id) }
                else if seat.queue.isEmpty || !clean { self.manager.close(id) }
            }
            // Its other places may have waited for this one (a move).
            self.pumpWaiting(seat.bot)
            self.changed()
        }
    }

    /// A session closed under a running turn, or with a message waiting for it.
    private func sessionsChanged() {
        for seat in store.state.seats {
            if seat.tidying != nil {
                if let id = seat.session, manager.live[id] == nil { tidyEnded(id) }
                continue
            }
            if seat.running == nil, !seat.queue.isEmpty, let id = seat.session, manager.live[id] == nil, !manager.isPendingRestore(id) {
                DispatchQueue.main.async { [weak self] in self?.pump(seat.bot, seat.place) }
            }
            guard seat.running != nil, let id = seat.session, manager.live[id] == nil, !manager.isPendingRestore(id) else { continue }
            // Its server tells what became of it.
            if case .onServer = seat.phase { continue }
            fail(seat.bot, seat.place, "Its session was closed.")
        }
    }

    /// At launch, before sessions restore: turns whose agent didn't outlive Corral won't end by themselves.
    func start(alive: Set<UUID>) {
        // Put in order again once they are quiet. No agent got what was written meanwhile: it goes now.
        let tidied = store.state.seats.filter { $0.tidying != nil }
        for seat in tidied { edit(seat.bot, seat.place) { $0.phase = .idle } }
        for seat in store.state.seats where seat.running != nil || !seat.queue.isEmpty {
            if tidied.contains(where: { $0.bot == seat.bot && $0.place == seat.place }) { continue }
            // Its server says what became of it.
            if case .onServer = seat.phase { continue }
            // On a server it goes on without Corral; whether it still does shows with the connection.
            let record = seat.session.flatMap { manager.workspace.sessions[$0] }, away = record?.host != nil && record?.closedAt == nil
            if seat.running == nil, bot(seat.bot)?.host != nil { continue }
            if let turn = seat.running, let id = seat.session, away || alive.contains(id) {
                // Counted and read by the last run.
                let started = seat.hasStarted
                // Not connected in all of the last run: still the one before it.
                let instance: String? = if case .resumed(_, let i?, _) = seat.phase { i } else { record?.hostInstance }
                edit(seat.bot, seat.place) {
                    $0.phase = away ? .resumed(turn, instance: instance, started: started) : started ? .working(turn) : .starting(turn, turns: -1)
                }
                continue
            }
            edit(seat.bot, seat.place) { $0.phase = .idle; $0.queue = [] }
            notice("Interrupted when Corral quit. Send it again to go on.", in: seat.place, bot: seat.bot)
            store.change { $0.unread[seat.place.room.uuidString, default: 0] += 1 }
        }
        triggers.start()
        inbox.start()
        // Once they are attached: a turn may have ended as Corral quit, and open ones close when nobody writes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            for id in self.store.state.seats.compactMap(\.session) where self.manager.live[id] != nil {
                self.statusChanged(id)
                self.scheduleIdle(id)
                if let seat = self.seat(session: id), seat.running != nil, !seat.hasStarted { self.watchStart(seat.bot, seat.place, id) }
            }
            for seat in tidied { self.pumpWaiting(seat.bot) }
        }
    }

    /// No notification for what the user is looking at, or for a turn that says nothing.
    func mutes(_ kind: NotificationKind, session id: UUID) -> Bool {
        guard let seat = seat(session: id) else { return false }
        if seat.tidying != nil, kind == .finished || kind == .failed { return true }
        return isShown(seat.place) || (kind == .finished && memos[id]?.reply?.trimmingCharacters(in: .whitespacesAndNewlines) == BotTalk.silent)
    }
}
