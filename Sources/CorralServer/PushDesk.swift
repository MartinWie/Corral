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

    init(_ server: SessionServer, file: URL?, sender: PushSender) {
        self.server = server
        self.file = file
        queue = PushQueue(sender)
        if let file, let data = try? Data(contentsOf: file) { orders = (try? JSONDecoder().decode([String: PushOrder].self, from: data)) ?? [:] }
    }

    /// Its Mac's order; nil: none any more.
    func set(_ order: PushOrder?, owner: String) {
        guard orders[owner] != order else { return }
        orders[owner] = order
        save()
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
                self.offer(note, owner, bots: bot != nil, sound: needs || kind == .failed)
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
            var note = PushNote(title: bot ?? "", body: text)
            self.place(&note, meta)
            self.offer(note, owner, bots: true, sound: true)
        }
    }

    private func place(_ note: inout PushNote, _ meta: [String: String]) {
        (note.machine, note.session) = (nil, nil)
        note.room = meta["room"].flatMap(UUID.init(uuidString:))
        note.thread = meta["thread"].flatMap(UUID.init(uuidString:))
    }

    /// A bot wrote here while its Mac was away.
    func wrote(_ bot: String, _ text: String, room: UUID, channel: String?, owner: String) {
        guard orders[owner]?.settings.bots == true else { return }
        offer(PushNote(title: bot, subtitle: channel.map { "#\($0)" } ?? "", body: text, room: room), owner, bots: true, sound: true)
    }

    private func offer(_ note: PushNote, _ owner: String, bots: Bool, sound: Bool) {
        guard let mac = server.botClient(owner) else { return send(note, owner, bots: bots, sound: sound) }
        count += 1
        let n = count, work = DispatchWorkItem { [weak self] in
            self?.offers[n] = nil
            self?.send(note, owner, bots: bots, sound: sound)
        }
        offers[n] = work
        mac.send(ServerWire.json(["t": "push-offer", "push": n]))
        server.queue.asyncAfter(deadline: .now() + offerTime, execute: work)
    }

    func taken(_ n: Int) { offers.removeValue(forKey: n)?.cancel() }

    private func send(_ note: PushNote, _ owner: String, bots: Bool, sound: Bool) {
        // As it is ordered now.
        guard let order = orders[owner] else { return }
        var note = note
        if !order.settings.details { note.body = note.room == nil ? "" : "New message" }
        queue.send(note, to: order.targets(bots: bots), relay: order.relay, sound: sound, on: server.queue) { [weak self] phone, outcome in
            switch outcome {
            case .sent: break
            case .failed(let why): Diag.log("corral-server: a notification wasn't sent: \(why)")
            case .gone:
                guard var order = self?.orders[owner] else { return }
                order.phones.removeAll { $0.id == phone }
                self?.set(order, owner: owner)
            }
        }
    }
}
