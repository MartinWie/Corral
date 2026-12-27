import AppKit
import CorralCore

/// Notifications on the paired iPhones (Settings › Notifications › iPhone). This Mac sends them while it is awake and
/// the user is away from it; servers do while it isn't (`PushOrder`).
final class PushDelivery {
    unowned let manager: SessionManager
    private let queue: PushQueue
    /// Seen at the Mac meanwhile, or not: looked at once more after `recheck`. By what they are about.
    private var waiting: [String: DispatchWorkItem] = [:]
    enum Last: Equatable { case sent(Date), failed(String) }
    /// How each phone's latest note went.
    private(set) var last: [UUID: Last] = [:]
    /// What each server has (nil: this Mac's own).
    private var sent: [UUID?: PushOrder] = [:]
    /// Servers without curl.
    private(set) var unable: Set<UUID> = []
    private let sync = Coalesced()

    static var recheck: TimeInterval = 90

    init(_ manager: SessionManager) {
        self.manager = manager
        queue = PushQueue(manager.env.pushSender)
    }

    var settings: PushSettings { manager.workspace.settings.notifications.push }
    private var phones: [PairedPhone] { manager.workspace.settings.phones }

    private func targets(bots: Bool) -> [UUID: PushTarget] {
        Dictionary(phones.compactMap { p in p.push.flatMap { bots && p.access != .full ? nil : (p.id, $0) } }) { $1 }
    }

    var isOn: Bool { settings.on && settings.url != nil && phones.contains { $0.push != nil } }

    /// `seen`: on the Mac's screen now. `isNews`: still worth telling a moment later.
    func offer(_ note: PushNote, bots: Bool = false, sound: Bool, seen: Bool, isNews: @escaping () -> Bool) {
        guard isOn else { return }
        waiting.removeValue(forKey: note.collapse)?.cancel()
        if settings.always || manager.env.userAway() { return send(note, bots: bots, sound: sound) }
        guard !seen else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.waiting[note.collapse] = nil
            guard !self.manager.terminating, isNews(), self.manager.env.userAway() else { return }
            self.send(note, bots: bots, sound: sound)
        }
        waiting[note.collapse] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.recheck, execute: work)
    }

    private func send(_ note: PushNote, bots: Bool, sound: Bool) {
        guard isOn, let relay = settings.url else { return }
        var note = note
        if !settings.details { note.body = note.room == nil ? "" : "New message" }
        queue.send(note, to: targets(bots: bots), relay: relay, sound: sound, on: .main) { [weak self] in self?.over($0, $1) }
    }

    private func over(_ phone: UUID, _ outcome: PushSender.Outcome) {
        switch outcome {
        case .sent: last[phone] = .sent(Date())
        case .failed(let why): last[phone] = .failed(why)
        case .gone:
            last[phone] = nil
            manager.setPush(nil, phone: phone)
        }
        manager.emit(.settings)
    }

    /// Send Test: to every phone that wants notes, wherever the user is.
    func test() {
        send(PushNote(title: "Corral", subtitle: "Notifications are on", body: "Tap one to open its session."), bots: false, sound: true)
    }

    // MARK: Servers

    /// Settings, phones or servers changed.
    func changed() { sync.run(after: 0.3) { [weak self] in self?.tellServers() } }

    /// A connection is new: what is there isn't known.
    func connected(_ host: UUID?) {
        sent[host] = nil
        if let host { unable.remove(host) }
        // One that had an order hears that it has none now, so it is told either way.
        tell(host)
    }

    private func order(_ host: UUID?) -> PushOrder? {
        guard isOn, let relay = settings.url else { return nil }
        return PushOrder(relay: relay, settings: settings, machine: host?.uuidString ?? PairingInfo.Machine.thisMac,
                         phones: phones.compactMap { p in p.push.map { .init(id: p.id, target: $0, full: p.access == .full) } })
    }

    private func tellServers() {
        let hosts = manager.workspace.settings.hosts.map(\.id)
        sent = sent.filter { $0.key.map(hosts.contains) ?? true }
        for host in [nil] + hosts.map(Optional.some) where sent[host] != order(host) { tell(host) }
    }

    private func tell(_ host: UUID?) {
        let order = order(host)
        var m: [String: Any] = ["t": PushOrder.feature, "owner": manager.bots.store.owner.uuidString]
        m["order"] = order.flatMap(BotWire.object)
        guard let host else {
            // On the standing connection: that is the one it offers notes to.
            guard let sub = manager.subscription else { return }
            sub.send(m)
            sent[nil] = order
            return
        }
        guard manager.hosts.state(host).info?.features.contains(PushOrder.feature) == true else { return }
        sent[host] = order
        manager.hosts.request(host, m) { [weak self] reply in
            guard let self else { return }
            guard reply?["t"] as? String == PushOrder.feature else { return self.sent[host] = nil }
            if reply?["can"] as? Bool == false { self.unable.insert(host) } else { self.unable.remove(host) }
        }
    }
}

extension SessionManager {
    /// The phone's own word (its app's switch), or gone from Apple.
    func setPush(_ target: PushTarget?, phone id: UUID) {
        var phones = workspace.settings.phones
        guard let i = phones.firstIndex(where: { $0.id == id }), phones[i].push != target else { return }
        phones[i].push = target
        setPhones(phones, removals: workspace.settings.phoneRemovals)
    }

    /// `push {token, sandbox, key}` from a phone, or `{off}`. Only through this Mac's own server: another could name any phone.
    func phonePush(_ request: [String: Any], phone: UUID?, from host: UUID?) -> [String: Any] {
        guard host == nil, let phone, workspace.settings.phones.contains(where: { $0.id == phone }) else {
            return ["ok": false, "error": "Notifications are set up over the connection to your Mac."]
        }
        if request["off"] as? Bool == true {
            setPush(nil, phone: phone)
            return ["ok": true, "state": "off"]
        }
        guard let target = PushTarget(wire: request) else { return ["ok": false, "error": "Corral on the Mac can't use this iPhone's address."] }
        setPush(target, phone: phone)
        let s = push.settings
        return ["ok": true, "state": !s.on ? "macOff" : s.url == nil ? "noRelay" : "on"]
    }

    /// What the phones hear of a session's change; bots' answers come from their chats (`BotManager`).
    func pushNote(_ kind: NotificationKind, session id: UUID, record: SessionRecord, status: LiveStatus) {
        let seat = bots.seat(session: id)
        guard push.settings.wants(kind), seat == nil || kind == .permission || kind == .question else { return }
        let base = Self.note(kind, session: id, record: record, status: status, sound: true)
        var note = PushNote(title: base.title, subtitle: base.subtitle, body: base.body)
        if let seat {
            (note.title, note.room, note.thread) = (bots.bot(seat.bot)?.name ?? base.title, seat.place.room, seat.place.thread)
        } else if record.host != nil || record.serverHosted == true {
            // The phone shows only what a server runs.
            (note.machine, note.session) = (record.host?.uuidString ?? PairingInfo.Machine.thisMac, id)
        }
        let since = status.since, activity = status.activity
        push.offer(note, bots: seat != nil, sound: kind == .permission || kind == .question || kind == .failed, seen: isFocused(id) || (seat.map { bots.isShown($0.place) } ?? false)) { [weak self] in
            guard let now = self?.live[id]?.status else { return false }
            return now.activity == activity && now.since == since && (activity == .needsInput || now.unread)
        }
    }
}

/// Whether someone is at this Mac.
enum Presence {
    static let idle: TimeInterval = 120

    static func isAway() -> Bool {
        if Motion.displaysAsleep { return true }
        if (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool == true { return true }
        // Any input at all.
        guard let any = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) > idle
    }
}
