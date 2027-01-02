import CorralCore
import Dispatch
import Foundation

/// Notifies iPhones of what happens in the sessions here while their Mac is away (`PushOrder`). A connected Mac is
/// offered each note first: it knows whether the user is there. One that doesn't take it sleeps. Runs on the server's queue.
final class PushDesk {
    private unowned let server: SessionServer
    private let file: URL?
    private(set) var orders: [String: PushOrder] = [:]
    /// Whose Mac told about a session.
    private var owners: [UUID: String] = [:]
    private var offers: [Int: DispatchWorkItem] = [:]
    private var count = 0
    private let queue: PushQueue
    /// A connected Mac gets this long to take one.
    var offerTime: TimeInterval = 10
    /// A prompt of a session that is to stay quiet waits this long first.
    var quietWait: TimeInterval = 5 * 60

    /// A Mac that just went may be back at once (its network changed, Corral restarted).
    var grace: TimeInterval = 30
    private var leftAt: [String: Date] = [:]
    /// What was told while its Mac wasn't connected (`PushNote.collapse`, the newest): it hears so when it is back.
    private var away: [String: [Told]] = [:]
    private typealias Told = (collapse: String, mark: String)
    static let maxAway = 100
    /// Seconds nobody touched this machine, for sessions of its own app.
    var userIdle: () -> TimeInterval = { Presence.idle() }

    init(_ server: SessionServer, file: URL?, sender: PushSender) {
        self.server = server
        self.file = file
        queue = PushQueue(sender)
        if let file, let data = try? Data(contentsOf: file) { orders = (try? JSONDecoder().decode([String: PushOrder].self, from: data)) ?? [:] }
    }

    /// Its Mac's order; nil: none any more.
    func set(_ order: PushOrder?, owner: String) {
        for note in away.removeValue(forKey: owner) ?? [] { sayTold(note, owner) }
        change(order, owner)
    }

    private func change(_ order: PushOrder?, _ owner: String) {
        guard orders[owner] != order else { return }
        orders[owner] = order
        if order == nil { leftAt[owner] = nil }
        save()
    }

    /// A phone has it, or will have it from here: word for its Mac, now or once that is back.
    private func keep(_ note: Told, for owner: String) {
        guard server.botClient(owner) == nil else { return sayTold(note, owner) }
        guard orders[owner] != nil else { return }
        away[owner] = ((away[owner] ?? []).filter { $0.collapse != note.collapse } + [note]).suffix(Self.maxAway)
    }

    private func sayTold(_ note: Told, _ owner: String) {
        server.botClient(owner)?.send(ServerWire.json(["t": "push-sent", "collapse": note.collapse, "said": note.mark]))
    }

    private func save() {
        guard let file else { return }
        do {
            if orders.isEmpty {
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
                return
            }
            // It holds the phones' keys: never readable by others, not even for a moment.
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let next = file.appendingPathExtension("new")
            try? FileManager.default.removeItem(at: next)
            guard FileManager.default.createFile(atPath: next.path, contents: try JSONEncoder().encode(orders), attributes: [.posixPermissions: 0o600]),
                  rename(next.path, file.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
        } catch { Diag.log("corral-server: saving the phones' notifications failed") }
    }

    func left(_ owner: String) { if orders[owner] != nil, server.botClient(owner) == nil { leftAt[owner] = Date() } }

    func told(_ session: UUID, by owner: String) { owners[session] = owner }
    func gone(_ session: UUID) { owners[session] = nil }

    func stop() {
        offers.values.forEach { $0.cancel() }
        offers = [:]
    }

    /// A session's status changed.
    func changed(_ id: UUID, _ before: LiveStatus, _ after: LiveStatus) {
        guard let owner = owners[id], let order = orders[owner], let kind = NotificationKind(before: before, after: after) else { return }
        let meta = server.board.metas[id] ?? [:], bot = meta["bot"], needs = kind == .permission || kind == .question
        guard meta["hidden"] == nil, meta["mute"] == nil, bot != nil && !needs ? order.settings.bots : order.settings.wants(kind) else { return }
        guard bot != nil, kind == .finished else {
            let post = { [weak self] (status: LiveStatus) in
                guard let self else { return }
                var note = PushNote(title: bot ?? meta["name"] ?? meta["title"] ?? status.title ?? status.agent.displayName, subtitle: kind.headline(status),
                                    body: status.detail ?? (status.cwd as NSString?)?.lastPathComponent ?? "", machine: order.machine, session: id)
                if bot != nil { self.place(&note, meta) }
                self.offer(note, owner, bots: bot != nil, sound: needs || kind == .failed) { [weak self] in
                    guard let now = self?.server.board.statuses[id] else { return false }
                    return now.activity == status.activity && now.since == status.since
                }
            }
            guard meta["quiet"] != nil, kind != .failed else { return post(after) }
            guard needs else { return }
            return server.queue.asyncAfter(deadline: .now() + quietWait) { [weak self] in
                guard let now = self?.server.board.statuses[id], now.activity == .needsInput, now.since == after.since else { return }
                post(now)
            }
        }
        // A trigger's answer is told with its run.
        guard !server.desk.isRunning(id) else { return }
        server.lastAnswer(id) { [weak self] text in
            guard let self, let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text != BotTalk.silent else { return }
            var note = PushNote(title: bot ?? "", body: BotFiles.plain(text))
            self.place(&note, meta)
            self.offer(note, owner, bots: true, said: true, sound: true) { true }
        }
    }

    private func place(_ note: inout PushNote, _ meta: [String: String]) {
        (note.machine, note.session) = (nil, nil)
        note.room = meta["room"].flatMap(UUID.init(uuidString:))
        note.thread = meta["thread"].flatMap(UUID.init(uuidString:))
        if let bot = meta["botId"].flatMap(UUID.init(uuidString:)), let room = note.room { (note.bot, note.collapse) = (bot, PushNote.about(bot: bot, room: room, thread: note.thread)) }
    }

    /// A bot wrote here. `said` false: why it couldn't, which is the user's alone to know.
    func wrote(_ bot: Bot, _ text: String, room: UUID, channel: String?, owner: String, said: Bool = true) {
        guard orders[owner]?.settings.bots == true, text != BotTalk.silent else { return }
        offer(PushNote(title: bot.name, subtitle: channel.map { "#\($0)" } ?? "", body: BotFiles.plain(text), room: room, bot: bot.id, about: PushNote.about(bot: bot.id, room: room, thread: nil)),
              owner, bots: true, said: said, sound: true) { true }
    }

    /// `isNews`: still worth telling, if it had to wait.
    private func offer(_ note: PushNote, _ owner: String, bots: Bool, said: Bool = false, sound: Bool, isNews: @escaping () -> Bool) {
        let send = { [weak self] in
            var heard = false
            self?.deliver(note, owner, bots: bots, said: said, sound: sound, since: Date(), isNews: isNews) { [weak self] in
                // Its Mac doesn't tell the phones again. Once: the next with the same words is another.
                if !heard { self?.keep((note.collapse, note.mark), for: owner) }
                heard = true
            }
        }
        guard let mac = server.botClient(owner) else {
            guard let left = leftAt[owner], case let wait = grace + left.timeIntervalSinceNow, wait > 0 else { send(); return }
            return server.queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                guard let self, isNews() else { return }
                self.leftAt[owner] = nil
                if self.server.botClient(owner) == nil { send() } else { self.offer(note, owner, bots: bots, said: said, sound: sound, isNews: isNews) }
            }
        }
        count += 1
        let n = count, work = DispatchWorkItem { [weak self] in
            self?.offers[n] = nil
            send()
        }
        offers[n] = work
        mac.send(ServerWire.json(["t": "push-offer", "push": n]))
        server.queue.asyncAfter(deadline: .now() + offerTime, execute: work)
    }

    /// On the Mac itself, with Corral closed: once the user has left it. `told`: it need not come from the Mac.
    private func deliver(_ note: PushNote, _ owner: String, bots: Bool, said: Bool, sound: Bool, since: Date, isNews: @escaping () -> Bool, told: @escaping () -> Void) {
        guard let order = orders[owner] else { return }
        // Whether the user sits here is nothing to those a chat is shared with.
        if said { send(note, owner, to: order.guests(of: note), sound: sound, told: told) }
        let idle = userIdle()
        guard order.machine == PairingInfo.Machine.thisMac, !order.settings.always, idle < Presence.limit else {
            return send(note, owner, to: order.targets(bots: bots), sound: sound, told: told)
        }
        guard -since.timeIntervalSinceNow < Presence.patience else { return }
        // It waits here: not in a Corral that hangs too.
        if server.botClient(owner) != nil { told() }
        server.queue.asyncAfter(deadline: .now() + Presence.next(idle)) { [weak self] in
            if isNews() { self?.deliver(note, owner, bots: bots, said: false, sound: sound, since: since, isNews: isNews, told: told) }
        }
    }

    func taken(_ n: Int) { offers.removeValue(forKey: n)?.cancel() }

    private func send(_ note: PushNote, _ owner: String, to targets: [UUID: PushTarget], sound: Bool, told: @escaping () -> Void) {
        // As it is ordered now.
        guard let order = orders[owner], !targets.isEmpty else { return }
        var note = note
        if !order.settings.details { note.body = note.room == nil ? "" : "New message" }
        queue.send(note, to: targets, relay: order.relay, sound: sound, on: server.queue) { [weak self] phone, target, outcome in
            switch outcome {
            case .sent: told()
            case .failed(let why): Diag.log("corral-server: a notification wasn't sent: \(why)")
            case .gone:
                guard var order = self?.orders[owner] else { return }
                order.phones.removeAll { $0.id == phone && $0.target == target }
                order.guests?.removeAll { $0.id == phone && $0.target == target }
                self?.change(order, owner)
            }
        }
    }
}
