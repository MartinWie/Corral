import CorralCore
import Dispatch
import Foundation

/// The bots that run on this machine (`BotOrder`): sets off their triggers, and answers them while Corral on their
/// Mac is away. While it is connected it does that itself; one it doesn't take (it sleeps) is done here too. What
/// happened here stays until that Mac has it (`BotRun`). Runs on the server's queue.
final class BotDesk: TriggerOwner {
    /// One Mac's bots here.
    struct Owner: Codable {
        var orders: [BotOrder] = []
        var runs: [BotRun] = []
        /// Its bots' sessions and those started from them: they may not call triggers.
        var kin: Set<UUID> = []
        /// Its time zone, which the triggers' times are in; `offset` where this machine doesn't know it.
        var zone = ""
        var offset = 0
    }

    struct State: Codable {
        var owners: [String: Owner] = [:]
        /// Grows with every change a Mac has to hear of.
        var count = 0
    }

    unowned let server: SessionServer
    private let file: URL?
    var state = State()
    private lazy var runner = TriggerRunner(self, queue: server.queue)
    /// Closing messages, from the hook that ended the turn.
    private var replies: [UUID: String] = [:]
    private var tells = BotTells()
    /// Runs whose start is being prepared, or whose answer is being read.
    var busy: Set<UUID> = []
    private struct Seat: Hashable { let bot: UUID, room: UUID }
    /// Where the old session is ending: the next one starts after that.
    private var resting: Set<Seat> = []
    /// Sessions started here that no Mac has taken over: closed once nobody needs them.
    var own: [UUID: DispatchWorkItem?] = [:]
    /// Sessions whose folder question is being answered.
    private var confirming: Set<UUID> = []
    private var saving: DispatchWorkItem?
    static let saveDelay: TimeInterval = 5
    /// Nothing put off runs after `stop`: the server may be gone by then.
    var started = false

    /// A connected Mac gets this long to take one.
    var offerTime: TimeInterval = 30
    var restartDelay: TimeInterval = 3
    /// After an interrupt.
    var stopGrace: TimeInterval = 5
    /// A connected Mac stops its own turns; one that sleeps doesn't.
    var macStops: TimeInterval = 3
    /// Turns nobody here began, by session: answered once each.
    private var alone: [UUID: Int] = [:]
    /// How the iPhones last saw a bot's session.
    private var looks: [UUID: Phase] = [:]
    private var savingCopies = false
    /// An agent that hasn't begun by then won't (a login it waits for).
    var startLimit: TimeInterval = 5 * 60
    /// A session started here closes after this long without a turn; the next one resumes it.
    var idleClose: TimeInterval = 30 * 60
    /// PI and OpenCode may still be writing the closing message when they report the end.
    var readRetry: TimeInterval = 0.6
    static let trustChecks: [TimeInterval] = [1, 3, 6]
    /// Calls of one trigger that may wait for their bot.
    static let maxCalls = 20
    /// Ended runs kept for a Mac that stays away: the oldest go.
    static let maxEnded = 500, maxKept = 2 << 20
    /// The same for each other person who writes here: theirs never push out the user's.
    static let maxTheirEnded = 100, maxTheirKept = 512 << 10
    /// Of them at a time: well within a frame, whatever JSON makes of it.
    static let maxNews = 1 << 20
    static let offerPerson: TimeInterval = 8
    static let maxAnswer = 100_000

    /// Hermes and OpenClaw on this machine.
    private(set) lazy var talks = DeskTalks(self)
    /// The chats, for the iPhones (`BotDesk+Phones`).
    var copies: BotCopies

    init(_ server: SessionServer, file: URL?) {
        self.server = server
        self.file = file
        copies = BotCopies(file: file?.deletingLastPathComponent().appendingPathComponent(".chats.json"))
        guard let file, let data = try? Data(contentsOf: file) else { return }
        if let s = try? JSONDecoder().decode(State.self, from: data) {
            state = s
        } else {
            // Put aside: the Mac sends its orders again.
            try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
        }
    }

    /// A bot's: its Mac lists it with the bot.
    func has(_ session: UUID) -> Bool { bot(at: session) != nil || running(session) != nil }
    func runs(_ owner: String) -> [BotRun] { state.owners[owner]?.runs ?? [] }
    func tickNow(_ now: Date) { runner.tick(now: now) }

    /// Any trigger needs the server to stay.
    var isNeeded: Bool { state.owners.values.contains { o in o.orders.contains { !$0.triggers.isEmpty } || o.runs.contains(where: \.isPending) } }

    func start() {
        for (owner, o) in state.owners {
            for r in o.runs {
                switch r.phase {
                case .offered, .taken: edit(owner, run: r.id) { $0.phase = .waiting }
                case .running, .talking: end(owner, r.id, .failed("Interrupted: Corral's server restarted.", Date()))
                case .waiting, .answered, .failed: break
                }
            }
        }
        save()
        started = true
        runner.start()
        pumpAll()
    }

    /// Later on the server's queue, unless it stopped by then.
    func after(_ delay: TimeInterval, _ body: @escaping (BotDesk) -> Void) {
        server.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.started else { return }
            body(self)
        }
    }

    func stop() {
        started = false
        if saving != nil { save() }
        copies.save()
        talks.stop()
        runner.stop()
        own.values.forEach { $0?.cancel() }
        own = [:]
    }

    /// A command looked at every minute changes only when that was.
    private func saveSoon() {
        guard saving == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saving = work
        server.queue.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Not for every message: it is written whole.
    func saveCopies() {
        guard !savingCopies else { return }
        savingCopies = true
        after(Self.saveDelay) {
            $0.savingCopies = false
            $0.copies.save()
        }
    }

    func save() {
        saving?.cancel()
        saving = nil
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { Diag.log("corral-server: saving the bots' triggers failed") }
    }

    // MARK: State

    func order(_ owner: String, _ bot: UUID) -> BotOrder? { state.owners[owner]?.orders.first { $0.bot.id == bot } }
    private func owner(of bot: UUID) -> String? { state.owners.first { $0.value.orders.contains { $0.bot.id == bot } }?.key }
    private func run(_ owner: String, _ id: UUID) -> BotRun? { state.owners[owner]?.runs.first { $0.id == id } }

    func edit(_ owner: String, run id: UUID, _ body: (inout BotRun) -> Void) {
        guard let i = state.owners[owner]?.runs.firstIndex(where: { $0.id == id }) else { return }
        body(&state.owners[owner]!.runs[i])
    }

    /// `touch`: its Mac has to hear of it.
    func edit(_ owner: String, _ bot: UUID, _ room: UUID, touch: Bool, _ body: (inout BotOrder.Place) -> Void) {
        guard let i = state.owners[owner]?.orders.firstIndex(where: { $0.bot.id == bot }),
              let p = state.owners[owner]!.orders[i].places.firstIndex(where: { $0.room == room }) else { return }
        body(&state.owners[owner]!.orders[i].places[p])
        guard touch else { return }
        state.count += 1
        state.owners[owner]!.orders[i].places[p].touched = state.count
    }

    /// The run a session is at.
    func running(_ session: UUID) -> (owner: String, run: BotRun, turns: Int, began: Bool)? {
        for (owner, o) in state.owners {
            for r in o.runs { if case .running(session, let turns, let began) = r.phase { return (owner, r, turns, began) } }
        }
        return nil
    }

    private func bot(at session: UUID) -> UUID? {
        state.owners.values.lazy.flatMap(\.orders).first { $0.sessions.contains(session) || $0.places.contains { $0.session == session } }?.bot.id
    }

    // MARK: Triggers

    var triggers: [BotTrigger] { state.owners.values.flatMap { $0.orders.flatMap(\.triggers) } }

    func edit(trigger id: UUID, _ body: (inout BotTrigger) -> Void) {
        for (owner, o) in state.owners {
            for (i, order) in o.orders.enumerated() {
                guard let t = order.triggers.firstIndex(where: { $0.id == id }) else { continue }
                body(&state.owners[owner]!.orders[i].triggers[t])
                return saveSoon()
            }
        }
    }

    private func pending(_ t: BotTrigger) -> Int { state.owners.values.reduce(0) { $0 + $1.runs.count { $0.trigger.id == t.id && $0.isPending } } }
    func isPending(_ t: BotTrigger) -> Bool { pending(t) > 0 }

    func isAtWork(_ bot: UUID) -> Bool {
        state.owners.values.contains { o in
            o.runs.contains { $0.isRunning && $0.bot == bot }
                || o.orders.contains { $0.bot.id == bot && ($0.sessions + $0.places.compactMap(\.session)).contains(where: isWorking) }
        }
    }

    /// In a turn: a command it left running in the background is none.
    func isWorking(_ session: UUID) -> Bool { server.board.statuses[session].map { $0.activity == .working && !$0.inBackground } ?? false }

    func calendar(_ t: BotTrigger) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        if let o = owner(of: t.bot).flatMap({ state.owners[$0] }), let zone = TimeZone(identifier: o.zone) ?? TimeZone(secondsFromGMT: o.offset) { c.timeZone = zone }
        return c
    }

    var home: String { server.home }
    var commandEnvironment: [String: String] { server.agentEnvironment.merging(["PATH": server.searchPath, "HOME": server.home]) { $1 } }

    func setOff(_ t: BotTrigger, data: String?) { if !isPending(t) { say(t, data: data) } }

    func failed(_ t: BotTrigger, _ why: String) {
        guard let owner = owner(of: t.bot), let r = made(t, data: nil, .failed(why, Date()), owner) else { return }
        state.owners[owner]!.runs.append(r)
        trim(owner)
        save()
        tell(owner)
    }

    private func made(_ t: BotTrigger, data: String?, _ phase: BotRun.Phase, _ owner: String) -> BotRun? {
        guard let place = order(owner, t.bot)?.place(t) else { return nil }
        return BotRun(bot: t.bot, room: place.room, trigger: .init(id: t.id, name: t.name, quiet: t.quiet, data: data.map { String($0.prefix(BotTalk.maxMessage)) }),
                      prompt: t.prompt, phase: phase)
    }

    private func say(_ t: BotTrigger, data: String?) {
        guard let owner = owner(of: t.bot) else { return }
        guard let r = made(t, data: data, .waiting, owner) else { return }
        add(r, owner)
    }

    /// To do: its Mac's if that is connected, else done here.
    func add(_ r: BotRun, _ owner: String) {
        let connected = server.botClient(owner) != nil
        var r = r
        r.phase = connected ? .offered : .waiting
        state.owners[owner]!.runs.append(r)
        save()
        guard connected else { return pump(owner, r.bot, r.room) }
        tell(owner)
        // Someone is waiting: a Mac that sleeps with its connection open doesn't hold it up for long.
        after(r.person == nil ? offerTime : min(offerTime, Self.offerPerson)) { $0.untaken(owner) { $0.id == r.id } }
    }

    /// Its Mac didn't take them, or left: done here.
    func untaken(_ owner: String, _ which: (BotRun) -> Bool) {
        let left = (state.owners[owner]?.runs ?? []).filter { ($0.phase == .offered || $0.phase == .taken) && which($0) }
        guard !left.isEmpty else { return }
        for r in left { edit(owner, run: r.id) { $0.phase = .waiting } }
        save()
        for r in left { pump(owner, r.bot, r.room) }
    }

    /// `corral trigger` here. Why not, or nil.
    func call(_ botName: String, _ name: String, input: String?, caller: UUID?) -> String? {
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(Bot.cleanName(b)) == .orderedSame }
        guard state.owners.values.contains(where: { $0.orders.contains(where: \.control) }) else {
            return "No bot on this server has a trigger for a command, or command line control is off in Corral › Settings › Agents."
        }
        if let caller, own[caller] != nil || bot(at: caller) != nil || state.owners.values.contains(where: { $0.kin.contains(caller) }) {
            return "Bots can't set off triggers. In a channel, mention the other bot with @."
        }
        let orders = state.owners.values.flatMap(\.orders).filter(\.control)
        guard let order = orders.first(where: { same($0.bot.name, botName) }) else { return "No bot named “\(botName)” has a trigger on this server." }
        let callable = order.triggers.filter { $0.when == .call }
        guard let t = callable.first(where: { same($0.name, name) }) else {
            return "\(order.bot.name) has no trigger “\(name)” for a command that is on."
                + (callable.isEmpty ? "" : " It has: \(callable.map(\.name).joined(separator: ", ")).")
        }
        guard (input ?? "").count <= BotTalk.maxMessage else { return "That is too much input: at most \(BotTalk.maxMessage) characters." }
        guard pending(t) < Self.maxCalls else { return "\(order.bot.name) still has \(Self.maxCalls) calls of “\(t.name)” to answer." }
        say(t, data: input)
        return nil
    }

    /// Whether `tell` is for this machine: its Mac has it from here, as it may sleep with its connection still up.
    func knows(_ session: UUID) -> Bool { bot(at: session) != nil || running(session) != nil }

    /// `corral bot tell`: kept for its chat, and on the phones. Why not, or nil.
    func tell(_ text: String, caller: UUID?) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let caller, let bot = bot(at: caller) ?? running(caller)?.run.bot, let owner = owner(of: bot), let order = order(owner, bot) else {
            return "Only a bot can use it, from its own session."
        }
        guard order.tells == true, order.control else { return "Bots may not write first here (Settings › Bots). Put it in your final message." }
        guard !text.isEmpty else { return "Nothing to tell." }
        guard text.count <= BotTalk.maxMessage else { return "That is too long: at most \(BotTalk.maxMessage) characters." }
        guard tells.take(bot) else { return BotTells.tooMany }
        let place = order.places.first { $0.session == caller } ?? order.places.first { $0.room == running(caller)?.run.room }, room = place?.room ?? bot
        state.owners[owner]!.runs.append(.told(text, by: bot, room: room))
        trim(owner)
        state.count += 1
        save()
        tell(owner)
        server.pushDesk.wrote(order.bot, text, room: room, channel: place?.channel?.name, owner: owner)
        return nil
    }

    // MARK: The Mac

    /// News for the Mac, and for iPhones showing these chats.
    func tell(_ owner: String) {
        server.botClient(owner)?.send(ServerWire.json(["t": BotWire.feature]))
        server.tellPhones()
    }

    func left(_ owner: String) { if server.botClient(owner) == nil { untaken(owner) { _ in true } } }

    /// `bots {op, owner, …}` from the app.
    func request(_ m: [String: Any], owner: String) -> [String: Any] {
        switch m["op"] as? String {
        case "pull":
            return ["t": BotWire.feature, "news": BotWire.object(news(owner)) ?? NSNull()]
        case "done":
            let ids = Set((m["runs"] as? [String] ?? []).compactMap(UUID.init(uuidString:))), count = m["count"] as? Int ?? 0
            copies.sawTold(owner, count)
            guard state.owners[owner] != nil else { return ["t": BotWire.feature] }
            // In its chat now: the copy has them until the Mac sends it anew.
            keep(state.owners[owner]!.runs.filter { ids.contains($0.id) }, owner)
            state.owners[owner]!.runs.removeAll { r in
                guard ids.contains(r.id) else { return false }
                if r.isRunning { return false }
                return r.phase != .waiting
            }
            // Only kept for where it went on (`set`).
            defer {
                state.owners[owner]!.orders.removeAll { $0.gone == true && !$0.places.contains { $0.touched != nil } }
                save()
                server.botsChanged()
            }
            for i in state.owners[owner]!.orders.indices {
                for p in state.owners[owner]!.orders[i].places.indices where (state.owners[owner]!.orders[i].places[p].touched ?? .max) <= count {
                    state.owners[owner]!.orders[i].places[p].touched = nil
                }
            }
            return ["t": BotWire.feature]
        case "set":
            guard let orders = BotWire.value([BotOrder].self, m["orders"]) else { return ["t": "error", "error": "not bots"] }
            return set(orders, owner, m) ? ["t": BotWire.feature, "behind": true] : ["t": BotWire.feature]
        case "chats":
            return copy(m, owner)
        case "stop", "answer":
            // Of a turn with a connected agent; the Mac steers the others in their sessions.
            guard let id = (m["bot"] as? String).flatMap(UUID.init(uuidString:)), order(owner, id)?.bot.connection != nil else { return ["t": "error", "error": "not at work"] }
            if m["op"] as? String == "stop" { halt(id, owner, byMac: true) } else if !talks.answer(id, token: m["token"] as? String, allow: m["allow"] as? Bool == true, pick: m["pick"] as? Int) {
                return ["t": "error", "error": "not asked"]
            }
            return ["t": BotWire.feature]
        case "forget":
            server.pushDesk.set(nil, owner: owner)
            copies.forget(owner)
            // Its Mac removed this server: nothing goes off here any more, and what it started ends.
            guard let gone = state.owners.removeValue(forKey: owner) else { return ["t": BotWire.feature] }
            let rooms = Set(gone.orders.flatMap { $0.places.compactMap(\.session) } + gone.runs.compactMap { if case .running(let s, _, _) = $0.phase { s } else { nil } })
            for id in rooms where own[id] != nil { close(id) }
            talks.forget(gone.orders.map(\.bot.id))
            save()
            runner.refresh()
            server.botsChanged()
            return ["t": BotWire.feature]
        default:
            return ["t": "error", "error": "unknown message"]
        }
    }

    private func news(_ owner: String) -> BotWire.News {
        guard let o = state.owners[owner] else { return .init(runs: [], places: [], count: state.count, seen: copies.seen(owner)) }
        talks.letGo(o.orders.map(\.bot.id))
        // Not begun: the Mac does them, in order with what else waits there.
        for r in o.runs where r.phase == .offered || r.phase == .waiting && !busy.contains(r.id) { edit(owner, run: r.id) { $0.phase = .taken } }
        let places = o.orders.flatMap { order in
            order.places.filter { $0.touched != nil }.map { p in
                let s = p.session.flatMap { server.sessions[$0] }
                return BotWire.Moved(bot: order.bot.id, room: p.room, session: p.session, conversation: p.conversation, setup: p.setup, alive: s != nil, cwd: s?.cwd)
            }
        }
        // It waits for their end now, whatever that is.
        for r in o.runs where r.isRunning { edit(owner, run: r.id) { $0.told = true } }
        // Its to keep or close from now on.
        for p in places { if let id = p.session { own.removeValue(forKey: id)??.cancel() } }
        save()
        var size = 0, first = true
        let runs = state.owners[owner]!.runs.prefix { r in
            if case .answered(let a) = r.phase { size += a.text.utf8.count }
            size += (r.trigger.data?.utf8.count ?? 0) + r.prompt.utf8.count
            // One always: nothing behind it would ever get there.
            defer { first = false }
            return first || size < Self.maxNews
        }
        // Taken, but its Mac may be gone before it kept them.
        let taken = Set(runs.filter { $0.phase == .taken }.map(\.id))
        if !taken.isEmpty { after(offerTime) { $0.untaken(owner) { taken.contains($0.id) } } }
        return .init(runs: Array(runs), places: places, count: state.count, seen: copies.seen(owner))
    }

    /// True: its Mac doesn't know yet where the server went on. Triggers and access change all the same; those places stay as they are here.
    private func set(_ orders: [BotOrder], _ owner: String, _ m: [String: Any]) -> Bool {
        // One it knows to be running says itself when it is over: asking till then would never end.
        func isNews(_ r: BotRun) -> Bool {
            switch r.phase {
            case .offered: false
            case .running, .talking: r.told != true
            default: true
            }
        }
        var behind = state.owners[owner]?.runs.contains(where: isNews) ?? false
        var orders = orders
        for was in state.owners[owner]?.orders ?? [] {
            let runs = state.owners[owner]!.runs.filter { $0.bot == was.bot.id && $0.phase != .offered }
            let ours = was.places.filter { p in p.touched != nil || runs.contains { $0.room == p.room } }
            guard !ours.isEmpty else { continue }
            if ours.contains(where: { $0.touched != nil }) { behind = true }
            if let i = orders.firstIndex(where: { $0.bot.id == was.bot.id }) {
                orders[i].places = orders[i].places.filter { p in !ours.contains { $0.room == p.room } } + ours
            } else {
                var rest = was
                (rest.triggers, rest.places, rest.gone) = ([], ours, true)
                orders.append(rest)
            }
        }
        let old = Dictionary((state.owners[owner]?.orders ?? []).flatMap(\.triggers).map { ($0.id, $0) }) { $1 }
        var o = state.owners[owner] ?? Owner()
        o.orders = orders.map { order in
            var order = order
            order.triggers = order.triggers.map { t in
                var t = t
                t.last = min(t.last, Date())
                // It went on here meanwhile.
                if let was = old[t.id], was.when == t.when { (t.last, t.seen) = (max(was.last, t.last), was.seen) }
                return t
            }
            return order
        }
        let left = o.orders.filter { $0.gone == true && $0.bot.connection != nil }.map(\.bot.id)
        o.kin = Set((m["kin"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
        (o.zone, o.offset) = (m["zone"] as? String ?? "", m["offset"] as? Int ?? 0)
        state.owners[owner] = o.orders.isEmpty && o.runs.isEmpty ? nil : o
        // Nobody could answer what it asks any more.
        for bot in left { halt(bot, owner, byMac: true) }
        save()
        runner.refresh()
        server.botsChanged()
        return behind
    }

    func trim(_ owner: String) {
        // The newest that fit: all of it is written anew with each change.
        var old: Set<UUID> = []
        for (who, runs) in Dictionary(grouping: state.owners[owner]!.runs.reversed().filter { !$0.isPending }, by: { $0.person?.author?.id }) {
            let (most, kept) = who == nil ? (Self.maxEnded, Self.maxKept) : (Self.maxTheirEnded, Self.maxTheirKept)
            var size = 0
            for (n, r) in runs.enumerated() {
                if case .answered(let a) = r.phase { size += a.text.utf8.count }
                size += (r.trigger.data?.utf8.count ?? 0) + r.prompt.utf8.count
                if n > 0, n >= most || size > kept { old.insert(r.id) }
            }
        }
        guard !old.isEmpty else { return }
        state.owners[owner]!.runs.removeAll { old.contains($0.id) }
    }

    // MARK: Turns

    private func pumpAll() {
        for (owner, o) in state.owners { for r in o.runs where r.phase == .waiting { pump(owner, r.bot, r.room) } }
    }

    /// At its prompt: idle, or finished with a command still running in the background.
    private func takesMessage(_ s: LiveStatus) -> Bool {
        s.agent != .shell && ([.idle, .done, .error].contains(s.activity) || s.inBackground)
    }

    /// Gives the room its next run once its session can take one.
    func pump(_ owner: String, _ bot: UUID, _ room: UUID) {
        guard started, !resting.contains(Seat(bot: bot, room: room)), let runs = state.owners[owner]?.runs.filter({ $0.bot == bot && $0.room == room }),
              !runs.contains(where: { $0.isRunning || busy.contains($0.id) }),
              let next = runs.first(where: { $0.phase == .waiting }) else { return }
        guard let order = order(owner, bot), let place = order.places.first(where: { $0.room == room }) else {
            return end(owner, next.id, .failed(next.person == nil ? "Its triggers were changed before it could answer." : "This bot left its server before it could answer.", Date()))
        }
        if let connection = order.bot.connection { return talks.say(owner, next, order, place, connection) }
        guard let id = place.session, let s = server.sessions[id], let status = server.board.statuses[id] else { return prepare(owner, next, order, place) }
        // Its agent ended and left a shell, or it is set up otherwise now: it goes on in a new process.
        if status.agent == .shell || place.renewed && takesMessage(status) {
            return restart(owner, bot, room, s)
        }
        // At something else: its next change asks again.
        guard takesMessage(status) else { return }
        type(owner, next, place, s)
    }

    /// Its session ends; what waits goes on in a new one once that let go of the conversation.
    func restart(_ owner: String, _ bot: UUID, _ room: UUID, _ s: Session) {
        own.removeValue(forKey: s.id)??.cancel()
        resting.insert(Seat(bot: bot, room: room))
        server.end(s)
        after(restartDelay) {
            $0.resting.remove(Seat(bot: bot, room: room))
            $0.pump(owner, bot, room)
        }
    }

    private func type(_ owner: String, _ run: BotRun, _ place: BotOrder.Place, _ s: Session) {
        let id = s.id, order = order(owner, run.bot), agent = order?.bot.agent.rawValue ?? ""
        let text = TypedMessage.clean(BotTalk.turn(readable(run.message(), agent), history: place.history, channel: place.channel, from: nil, user: order?.user))
        begin(owner, run, id, turns: server.board.statuses[id]?.turn ?? 0)
        s.input(Data(TypedMessage.payload(text, bracketedPaste: true).utf8))
        after(TypedMessage.submitDelay) { [weak s] `self` in
            guard let s, self.server.sessions[id] === s, let now = self.running(id), now.run.id == run.id, let status = self.server.board.statuses[id] else { return }
            // Its Return would answer what came up since.
            guard status.activity != .needsInput else {
                return self.end(owner, run.id, .failed("A prompt came up in its terminal as the message went in: it is in the input there, not sent.", Date()))
            }
            // Turns before its Return were someone else's.
            self.edit(owner, run: run.id) { $0.phase = .running(session: id, turns: status.turn, began: false) }
            s.input(Data([0x0d]))
            self.server.typed(Data([0x0d]), into: id)
        }
    }

    /// What its start needs, looked up off the queue that pumps the terminals.
    private func prepare(_ owner: String, _ run: BotRun, _ order: BotOrder, _ place: BotOrder.Place) {
        busy.insert(run.id)
        let homes = server.botHomes, home = server.home, skills = server.skills, bot = order.bot, path = server.searchPath
        let roots = Conversation.Roots.standard(server.agentEnvironment), queue = server.queue
        server.skillQueue.async { [weak self] in
            var ask: [String: Any] = ["name": BotHomes.name(bot), "agent": bot.agent.rawValue]
            ask["directory"] = bot.directory
            let reply = homes.reply(ask, home: home, conversations: roots) { Integrations.hostHooks($0, skills) }
            let present = AgentCommands.present(home: home, path: path).contains(bot.agent.rawValue)
            // Codex, Claude and PI keep it in a file; one that is gone can't be resumed.
            let conversation = place.conversation.flatMap { id in
                bot.agent == .opencode || Conversation.locate(agent: bot.agent.rawValue, path: nil, id: id, roots: roots) != nil ? id : nil
            }
            queue.async {
                guard let self, self.started else { return }
                self.busy.remove(run.id)
                // Its Mac came back and took it.
                guard self.run(owner, run.id)?.phase == .waiting else { return self.pump(owner, run.bot, run.room) }
                self.start(owner, run, order, place, home: reply, present: present, conversation: conversation)
            }
        }
    }

    private func start(_ owner: String, _ run: BotRun, _ order: BotOrder, _ place: BotOrder.Place, home: [String: Any], present: Bool, conversation: String?) {
        let bot = order.bot
        func fail(_ why: String) { end(owner, run.id, .failed(why, Date())) }
        guard let path = home["path"] as? String, let files = home["files"] as? [String: String], let soul = files["SOUL.md"] else {
            return fail("Its files aren't on its server: \(home["error"] as? String ?? "open Corral once while it is connected.")")
        }
        guard present else { return fail("\(bot.agent.displayName) isn't installed on its server.") }
        guard home["hooks"] as? Bool != false else {
            return fail("\(bot.agent.displayName)'s status hooks are missing on its server, so Corral can't tell when it answers. Install them in Settings › Servers.")
        }
        guard let directory = bot.directory == nil ? path : home["directory"] as? String else {
            return fail("The folder it works in isn't on its server: \(bot.directory ?? "")")
        }
        let start = BotStart(bot, access: order.access, home: path, soul: soul, memory: files["MEMORY.md"] ?? "", channel: place.channel,
                             members: place.members, corral: order.control, tells: order.tells == true, user: order.user)
        let text = BotTalk.turn(readable(run.message(), bot.agent.rawValue), history: place.history, channel: place.channel, from: nil, user: order.user)
        let fresh = bot.agent == .claude ? UUID().uuidString.lowercased() : nil
        let input = conversation.flatMap { bot.agent.resumeCommand(sessionId: $0, model: order.model, extra: start.extra, prompt: (place.renewed ? start.changed : "") + text) }
            ?? bot.agent.startInput(sessionId: fresh, model: order.model, prompt: start.preamble + text, extra: start.extra)
        guard let input else { return fail("\(bot.agent.displayName) can't be started.") }
        do {
            let id = try server.open(command: AgentLaunch.remoteCommand(input: AgentLaunch.followingTerminal(input, extra: start.extra, onHost: true)), env: start.env, cwd: directory)
            let known = conversation ?? fresh
            server.board.setMeta(["name": place.title, "agent": bot.agent.rawValue, "folder": "Bots", "conversation": known ?? "",
                                  "bot": bot.name, "botId": bot.id.uuidString, "room": place.room.uuidString], for: id)
            server.pushDesk.told(id, by: owner)
            own.updateValue(nil, forKey: id)
            edit(owner, bot.id, place.room, touch: true) { ($0.session, $0.conversation, $0.renewed) = (id, known, false) }
            begin(owner, run, id, turns: 0)
            // Corral made its own folder; any other one's trust question is the user's.
            if bot.agent == .claude, directory == path { checkTrust(id) }
        } catch { fail("Its session couldn't start: \(error)") }
    }

    private func begin(_ owner: String, _ run: BotRun, _ session: UUID, turns: Int) {
        replies[session] = nil
        if own[session] != nil { own.removeValue(forKey: session)??.cancel(); own.updateValue(nil, forKey: session) }
        edit(owner, run: run.id) { $0.phase = .running(session: session, turns: turns, began: false) }
        save()
        after(startLimit) { `self` in
            guard let now = self.running(session), now.run.id == run.id, !now.began,
                  self.server.board.statuses[session]?.activity != .needsInput else { return }
            self.end(owner, run.id, .failed("It didn't start. Its terminal may have waited for you, for a login for example: write to it to see.", Date()))
            if self.own[session] != nil { self.close(session) }
        }
    }

    func isRunning(_ session: UUID) -> Bool { running(session) != nil }

    func note(_ e: HookEvent, in session: UUID) {
        if e.event == "Stop", let text = e.lastMessage, bot(at: session) != nil { replies[session] = text }
    }

    /// Its status changed, or it ended.
    func changed(_ session: UUID) {
        guard !state.owners.isEmpty else { return }
        let status = server.board.statuses[session]
        if bot(at: session) != nil, looks[session] != status?.phase {
            looks[session] = status?.phase
            server.tellPhones()
        }
        if status?.activity == .done, let bot = bot(at: session) { runner.turnEnded(bot) }
        guard let now = running(session), !busy.contains(now.run.id) else {
            if let status, status.activity == .done, status.hooksSeen, running(session) == nil, alone[session] != status.turn {
                alone[session] = status.turn
                finishedAlone(session, replies.removeValue(forKey: session))
            }
            // Free again: the next one.
            return pumpAt(session)
        }
        let (owner, run) = (now.owner, now.run)
        guard let status else { return end(owner, run.id, .failed("Its session ended before answering.", Date())) }
        var began = now.began
        if !began, status.hooksSeen, status.turn != now.turns, status.activity == .working {
            began = true
            edit(owner, run: run.id) { $0.phase = .running(session: session, turns: now.turns, began: true) }
            // Told now.
            edit(owner, run.bot, run.room, touch: true) { $0.history = [] }
            save()
            tell(owner)
        }
        // Begun and over in one go.
        let over = began || status.hooksSeen && status.turn != now.turns
        switch status.phase {
        case .done where over, .working(.background) where began: finish(owner, run, session)
        case .idle where began: end(owner, run.id, .failed(status.agent == .shell ? "Its agent ended before answering." : "Stopped.", Date()))
        case .error(let why) where over: end(owner, run.id, .failed(why ?? "Something went wrong.", Date()))
        case .exited: end(owner, run.id, .failed("Its session ended before answering.", Date()))
        default: break
        }
    }

    private func pumpAt(_ session: UUID) {
        for (owner, o) in state.owners {
            for order in o.orders { for p in order.places where p.session == session { pump(owner, order.bot.id, p.room) } }
        }
    }

    private func finish(_ owner: String, _ run: BotRun, _ session: UUID) {
        if let text = replies.removeValue(forKey: session) { return answered(owner, run, session, text) }
        busy.insert(run.id)
        read(owner, run, session, again: true)
    }

    private func read(_ owner: String, _ run: BotRun, _ session: UUID, again: Bool) {
        server.lastAnswer(session) { [weak self] text in
            guard let self, self.started else { return }
            guard text == nil, again else {
                self.busy.remove(run.id)
                return self.answered(owner, run, session, text ?? "")
            }
            self.after(self.readRetry) { $0.read(owner, run, session, again: false) }
        }
    }

    private func answered(_ owner: String, _ run: BotRun, _ session: UUID, _ raw: String) {
        let text = BotTalk.clip(raw.trimmingCharacters(in: .whitespacesAndNewlines), Self.maxAnswer)
        edit(owner, run.bot, run.room, touch: true) { p in
            if p.session == session, let id = self.server.conversation(session).id { p.conversation = id }
            p.history = []
        }
        end(owner, run.id, .answered(.init(text: text)))
    }

    /// The run is over; a quiet one that found nothing leaves no trace.
    func end(_ owner: String, _ id: UUID, _ phase: BotRun.Phase) {
        guard let run = run(owner, id) else { return }
        var session: UUID?
        if case .running(let s, _, _) = run.phase { session = s }
        if case .answered(let a) = phase, run.trigger.quiet, a.text.isEmpty || a.text == BotTalk.silent {
            // Its Mac shows it as at work: that has to end there.
            if run.told == true { edit(owner, run: id) { $0.phase = .answered(.init(id: a.id, text: "", date: a.date)) } } else { state.owners[owner]!.runs.removeAll { $0.id == id } }
        } else {
            edit(owner, run: id) { $0.phase = phase }
            trim(owner)
            if let order = order(owner, run.bot) {
                let text = switch phase { case .answered(let a): a.text; case .failed(let why, _): why; default: "" }
                let channel = order.places.first { $0.room == run.room }?.channel?.name
                let said = if case .answered = phase { true } else { false }
                if !text.isEmpty, text != Self.stopped { server.pushDesk.wrote(order.bot, text, room: run.room, channel: channel, owner: owner, said: said) }
            }
        }
        state.count += 1
        save()
        runner.turnEnded(run.bot)
        tell(owner)
        if let session {
            replies[session] = nil
            alone[session] = server.board.statuses[session]?.turn
            closeLater(session)
        }
        // No session closes after a talk, which would look too.
        if case .talking = run.phase { server.botsChanged() }
        // Not inside the change that ended it.
        after(0) { $0.pump(owner, run.bot, run.room) }
    }

    // MARK: Its sessions

    private func closeLater(_ session: UUID) {
        guard own[session] != nil else { return }
        own[session]??.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started, self.own[session] != nil, self.running(session) == nil else { return }
            let status = self.server.board.statuses[session]
            // Someone looks at it or uses it, or a job of its runs.
            guard !self.server.isWatched(session), status?.inBackground != true, status.map(self.takesMessage) ?? true else { return self.closeLater(session) }
            self.close(session)
        }
        own[session] = work
        server.queue.asyncAfter(deadline: .now() + idleClose, execute: work)
    }

    private func close(_ session: UUID) {
        own.removeValue(forKey: session)??.cancel()
        if let s = server.sessions[session] { server.end(s) }
    }

    /// It ended: nothing of it stays.
    func gone(_ session: UUID) {
        own.removeValue(forKey: session)??.cancel()
        confirming.remove(session)
        alone[session] = nil
        changed(session)
        looks[session] = nil
        replies[session] = nil
    }

    /// Yes to Claude's question about the bot's own folder.
    private func checkTrust(_ id: UUID) {
        for delay in Self.trustChecks { after(delay) { $0.confirmTrust(id, look: 0) } }
    }

    private func confirmTrust(_ id: UUID, look: Int) {
        guard look > 0 || !confirming.contains(id) else { return }
        confirming.remove(id)
        guard let s = server.sessions[id], server.board.statuses[id]?.hooksSeen == false else { return }
        let screen = s.screen.text(viewport: true)
        guard TrustPrompt.shown(screen) else { return }
        switch TrustPrompt.step(screen, look: look) {
        case .confirm: return s.input(Data([0x0d]))
        case .giveUp: return
        case .down: s.input(Data("\u{1b}[B".utf8))
        case .look: break
        }
        confirming.insert(id)
        after(TrustPrompt.pause(look)) { $0.confirmTrust(id, look: look + 1) }
    }
}
