import AppKit
import CorralCore

/// Notifications on the paired iPhones (Settings › Notifications › iPhone). This Mac sends them while it is awake and
/// the user is away from it; servers do while it isn't (`PushOrder`).
final class PushDelivery {
    unowned let manager: SessionManager
    private let queue: PushQueue

    /// Until the user has left, or it is news no more.
    private struct Waiting {
        /// Of the look planned next: an older one comes to nothing.
        var id = UUID()
        var note: PushNote
        var bots: Bool
        var sound: Bool
        /// For those the chat is shared with too, who haven't got it yet.
        var said: Bool
        let since = Date()
        /// `untouched`: nobody was at the Mac since, so nobody read it there.
        var isNews: (_ untouched: Bool) -> Bool
    }
    private var waiting: [String: Waiting] = [:]
    enum Last: Equatable { case sent(Date), failed(String) }
    /// How each phone's latest note went.
    private(set) var last: [UUID: Last] = [:]
    /// What each server has (nil: this Mac's own).
    private var sent: [UUID?: PushOrder] = [:]
    /// Servers without curl.
    private(set) var unable: Set<UUID> = []
    private let sync = Coalesced()

    /// While it sleeps servers send, and just after it what they did meanwhile comes in.
    private enum Power { case awake, asleep, woke(UUID) }
    private var power = Power.awake
    private var observers: [NSObjectProtocol] = []
    static var settle: TimeInterval = 8

    init(_ manager: SessionManager) {
        self.manager = manager
        queue = PushQueue(manager.env.pushSender)
    }

    /// Once at startup: the user leaving, and the Mac's sleep.
    func observe() {
        guard observers.isEmpty else { return }
        let nc = NSWorkspace.shared.notificationCenter
        let on = { [weak self] (center: NotificationCenter, name: Notification.Name, body: @escaping (PushDelivery) -> Void) in
            self?.observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in self.map(body) })
        }
        on(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked")) { $0.lookAll() }
        on(nc, NSWorkspace.screensDidSleepNotification) { $0.lookAll() }
        on(nc, NSWorkspace.willSleepNotification) { $0.willSleep() }
        on(nc, NSWorkspace.didWakeNotification) { $0.didWake() }
    }

    var settings: PushSettings { manager.workspace.settings.notifications.push }
    private var phones: [PairedPhone] {
        manager.workspace.settings.phones.filter { $0.push != nil && $0.expires.map { $0 > Date() } ?? true }
    }

    private func targets(bots: Bool) -> [UUID: PushTarget] {
        Dictionary(phones.compactMap { p in p.push.flatMap { p.access == .chats || bots && p.access != .full ? nil : (p.id, $0) } }) { $1 }
    }

    /// The people who see what a note is about: its chat is shared with them, and a thread began since then.
    private func guests(of note: PushNote) -> [UUID: PushTarget] {
        guard let room = note.room else { return [:] }
        let began = note.thread.map { t in manager.bots.store.messages(room).first { $0.id == t }?.date ?? .distantPast }
        return Dictionary(phones.compactMap { p in
            guard let since = p.rooms?[room], began.map({ $0 >= since }) ?? true else { return nil }
            return p.push.map { (p.id, $0) }
        }) { $1 }
    }

    var isOn: Bool { settings.on && settings.url != nil && !phones.isEmpty }

    /// `isNews`: still worth telling. `said`: a bot's message, for the people its chat is shared with too; whether the user
    /// sits at this Mac is nothing to them.
    func offer(_ note: PushNote, bots: Bool = false, said: Bool = false, sound: Bool, isNews: @escaping (_ untouched: Bool) -> Bool) {
        waiting[note.collapse] = nil
        elsewhere = elsewhere.filter { -$0.value.date.timeIntervalSinceNow < Self.remembered }
        if elsewhere[note.collapse]?.mark == note.mark {
            // Only this once: the next with the same words is another.
            elsewhere[note.collapse] = nil
            return
        }
        guard isOn else { return }
        let w = Waiting(note: note, bots: bots, sound: sound, said: said, isNews: isNews)
        waiting[note.collapse] = w
        look(note.collapse, w.id)
    }

    /// A server told the phones already.
    func toldElsewhere(_ collapse: String, _ mark: String?) {
        // What waited was this one: nothing else comes of it. A newer one still waits.
        if let w = waiting[collapse], mark == nil || w.note.mark == mark {
            waiting[collapse] = nil
            return
        }
        elsewhere[collapse] = (Date(), mark ?? "")
    }

    /// What servers told lately (`PushNote.mark`): it may reach this Mac only afterwards.
    private var elsewhere: [String: (date: Date, mark: String)] = [:]
    static let remembered: TimeInterval = 10 * 60
    /// Asked once per note.
    func wasTold(_ collapse: String) -> Bool { elsewhere.removeValue(forKey: collapse).map { -$0.date.timeIntervalSinceNow < Self.remembered } ?? false }

    private func lookAll() {
        for key in Array(waiting.keys) {
            let id = UUID()
            waiting[key]?.id = id
            look(key, id)
        }
    }

    private func look(_ key: String, _ id: UUID) {
        guard let w = waiting[key], w.id == id, !manager.terminating else { return }
        guard case .awake = power else { return }
        if w.said {
            waiting[key]!.said = false
            send(w.note, to: guests(of: w.note), sound: w.sound)
        }
        let idle = manager.env.userIdle(), age = -w.since.timeIntervalSinceNow
        if settings.always || idle >= Presence.limit {
            waiting[key] = nil
            // New ones are news by themselves; others may have been read or answered.
            if age < 1 || w.isNews(idle >= age) { send(w.note, bots: w.bots, sound: w.sound) }
            return
        }
        // Someone is there: a prompt they leave open is told once they go, for a while.
        guard age < Presence.patience, age < 1 || w.isNews(idle >= age) else { return waiting[key] = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + (Self.pause ?? Presence.next(idle))) { [weak self] in self?.look(key, id) }
    }

    /// Whether a server may leave a note to this Mac. Not in a sleeping Mac's short wakes: it would wait here till morning.
    var takes: Bool { if case .asleep = power { false } else { true } }

    /// Tests: between two looks.
    static var pause: TimeInterval?

    func willSleep() {
        // Closed the lid on it: told now, or nobody would be.
        for (key, w) in waiting {
            if w.said {
                waiting[key]!.said = false
                send(w.note, to: guests(of: w.note), sound: w.sound)
            }
            guard w.isNews(manager.env.userIdle() >= -w.since.timeIntervalSinceNow) else { continue }
            waiting[key] = nil
            send(w.note, bots: w.bots, sound: w.sound)
        }
        power = .asleep
        queue.finish(within: 3)
    }

    func didWake() {
        let id = UUID()
        power = .woke(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settle) { [weak self] in
            guard let self, case .woke(id) = self.power else { return }
            self.power = .awake
            self.lookAll()
        }
    }

    private func send(_ note: PushNote, bots: Bool, sound: Bool) { send(note, to: targets(bots: bots), sound: sound) }

    private func send(_ note: PushNote, to targets: [UUID: PushTarget], sound: Bool) {
        guard isOn, let relay = settings.url, !targets.isEmpty else { return }
        var note = note
        if !settings.details { note.body = note.room == nil ? "" : "New message" }
        queue.send(note, to: targets, relay: relay, sound: sound, on: .main) { [weak self] in self?.over($0, $1, $2) }
    }

    private func over(_ phone: UUID, _ target: PushTarget, _ outcome: PushSender.Outcome) {
        switch outcome {
        case .sent: last[phone] = .sent(Date())
        case .failed(let why): last[phone] = .failed(why)
        case .gone:
            last[phone] = nil
            // It may have a new address by now.
            if manager.workspace.settings.phones.first(where: { $0.id == phone })?.push == target { manager.setPush(nil, phone: phone) }
        }
        last = last.filter { e in manager.workspace.settings.phones.contains { $0.id == e.key } }
        manager.emit(.settings)
    }

    /// Send Test: to every phone that wants notes, wherever the user is.
    func test() {
        send(PushNote(title: "Corral", subtitle: "Notifications are on", body: "Tap one to open its session.", about: "corral-test"), bots: false, sound: true)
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

    /// Leaving Settings while still connected: it forgets the phones, whose keys it knew.
    func removing(_ hosts: Set<UUID>) {
        for host in hosts {
            manager.hosts.request(host, ["t": PushOrder.feature, "owner": manager.bots.store.owner.uuidString]) { _ in }
        }
    }

    private func order(_ host: UUID?) -> PushOrder? {
        guard isOn, let relay = settings.url else { return nil }
        func listed(_ which: (PairedPhone) -> Bool) -> [PushOrder.Phone] {
            phones.filter(which).compactMap { p in p.push.map { .init(id: p.id, target: $0, full: p.access == .full, expires: p.expires, rooms: p.rooms.map { Set($0.keys) }) } }
        }
        // Only people a bot there writes to, and no more of their chats than those.
        let here = manager.bots.bots.filter { $0.host == host }.map(\.id)
        let rooms = Set(here + manager.bots.channels.filter { !$0.members.filter(here.contains).isEmpty }.map(\.id))
        let guests = listed { $0.access == .chats }.compactMap { p -> PushOrder.Phone? in
            var p = p
            p.rooms = p.rooms?.intersection(rooms)
            return p.rooms?.isEmpty == false ? p : nil
        }
        return PushOrder(relay: relay, settings: settings, machine: host?.uuidString ?? PairingInfo.Machine.thisMac,
                         phones: listed { $0.access != .chats }, guests: guests.isEmpty ? nil : guests)
    }

    private func tellServers() {
        let hosts = manager.workspace.settings.phoneHosts.map(\.id)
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
        guard manager.hosts.state(host).isConnected, !manager.isSandbox(host) else { return }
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
        guard let i = phones.firstIndex(where: { $0.id == id }) else { return }
        // The same iPhone, paired again: told once.
        let twice = phones.indices.filter { $0 != i && target != nil && phones[$0].push?.token == target?.token }
        guard phones[i].push != target || !twice.isEmpty else { return }
        for j in twice { phones[j].push = nil }
        phones[i].push = target
        if let target, phones[i].pushStale != target.key { phones[i].pushStale = nil }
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
        // It keeps working with the old key until it has a new one.
        if workspace.settings.phones.first(where: { $0.id == phone })?.pushStale == target.key {
            setPush(target, phone: phone)
            return ["ok": true, "state": "renew"]
        }
        setPush(target, phone: phone)
        let s = push.settings
        return ["ok": true, "state": !s.on ? "macOff" : s.url == nil ? "noRelay" : "on"]
    }

    /// What the phones hear of a session's change; bots' answers come from their chats (`BotManager`).
    func pushNote(_ kind: NotificationKind, session id: UUID, record: SessionRecord, status: LiveStatus, unlessTold: Bool = false) {
        let seat = bots.seat(session: id)
        guard push.settings.wants(kind), seat == nil || kind == .permission || kind == .question,
              let prefix = notePrefix(record.host, phone: true) else { return }
        let base = Self.note(kind, session: id, record: record, status: status, sound: true)
        var note = PushNote(title: base.title, subtitle: base.subtitle, body: base.body)
        if let seat {
            (note.title, note.room, note.thread, note.bot) = (bots.bot(seat.bot)?.name ?? base.title, seat.place.room, seat.place.thread, seat.bot)
        } else if record.host != nil || record.serverHosted == true {
            // The phone shows only what a server runs.
            (note.machine, note.session) = (record.host?.uuidString ?? PairingInfo.Machine.thisMac, id)
        }
        note.title = prefix + note.title
        note.collapse = seat.map { PushNote.about(bot: $0.bot, room: $0.place.room, thread: $0.place.thread) } ?? id.uuidString
        if unlessTold, push.wasTold(note.collapse) { return }
        let since = status.since, activity = status.activity
        push.offer(note, bots: seat != nil, sound: kind == .permission || kind == .question || kind == .failed) { [weak self] untouched in
            guard let now = self?.live[id]?.status else { return false }
            return now.activity == activity && now.since == since && (activity == .needsInput || now.unread || untouched)
        }
    }
}
