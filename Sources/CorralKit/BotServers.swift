import CorralCore
import Foundation

/// Bots that run on a server have their triggers set off there, also while this Mac is away (`BotDesk`). Here: each
/// server is told what it needs to know of them, and what it did meanwhile comes into their chats.
final class BotServers {
    unowned let bots: BotManager
    private var manager: SessionManager { bots.manager }

    /// Where the talk with one server stands. It is asked first: only then does it take new orders.
    private enum Link {
        /// `again`: something more happened meanwhile.
        case pulling(UUID, again: Bool)
        /// `sent`: what it has; nil: not known.
        case idle(sent: Sent?)
        case setting(UUID, Sent, again: Bool)
    }

    private struct Sent: Equatable {
        var orders: [BotOrder]
        var kin: [String]
        var zone: String
        var offset: Int
    }

    private var links: [UUID: Link] = [:]
    /// The chats each server has a copy of, for the iPhones there; `at`: asked, not answered yet.
    private struct Copied {
        var chats: [UUID: BotCopy] = [:]
        var all: [UUID] = []
        var readers: [BotReader] = []
        var at: UUID?
        var again = false
        /// Pictures sent, or that can't be drawn: once each.
        var drawn: Set<String> = []
    }
    /// In one request: it has to fit a frame.
    private static let chatsAtOnce = 6, picturesAtOnce = 12
    private var copied: [UUID: Copied] = [:]
    /// Servers whose news of this connection are in.
    private var heard: Set<UUID> = []
    private let settle = Coalesced()
    /// Changes this close together are told once.
    static var delay: TimeInterval = 1
    /// It couldn't take them yet: asked again after this long.
    static var retry: TimeInterval = 2

    init(_ bots: BotManager) { self.bots = bots }

    /// Something of the bots, their chats or sessions changed.
    func changed() {
        guard !manager.workspace.settings.hosts.isEmpty else { return }
        settle.run(after: Self.delay) { [weak self, weak manager = manager] in
            guard let self, manager != nil else { return }
            self.hostsChanged()
            self.syncGuests()
            for host in self.links.keys { self.tell(host) }
        }
    }

    /// A bot moved, came or went: the keys of those it is shared with follow. A server that is away gets them as it connects.
    private func syncGuests() {
        let settings = manager.workspace.settings, theirs = settings.phones.filter { $0.access == .chats }
        for host in settings.hosts.map(\.id) where manager.hosts.state(host).isConnected {
            let there = Set(theirs.filter { $0.installed.contains(host.uuidString) }.map(\.id))
            if there != manager.guests(on: host) { manager.syncPhoneKeys(host: host) }
        }
    }

    /// Who may see what changed: at once, as Corral may quit next. One in the middle of something else hears after it.
    func readersChanged() {
        for (host, link) in links { if case .idle(.some) = link { copy(to: host) } }
    }

    /// A server came or went.
    func hostsChanged() {
        let saved = manager.workspace.settings.hosts.map(\.id)
        for host in links.keys where !saved.contains(host) || !manager.hosts.state(host).isConnected {
            links[host] = nil
            copied[host] = nil
            heard.remove(host)
        }
        for host in saved where links[host] == nil && manager.hosts.state(host).info?.features.contains(BotWire.feature) == true { pull(host) }
    }

    /// What the server did in a bot's session is known: before that, a message could land in the middle of a turn there.
    func isReady(_ host: UUID) -> Bool { heard.contains(host) || manager.hosts.state(host).info?.features.contains(BotWire.feature) != true }

    /// It knows every bot that runs there, so they answer without this Mac.
    func isSetUp(_ host: UUID) -> Bool {
        guard case .idle(let sent?)? = links[host] else { return false }
        return Set(sent.orders.map(\.bot.id)) == Set(bots.bots.filter { $0.host == host }.map(\.id))
    }

    /// Removed from Corral: its triggers go, or they would go off there for good.
    func removed(_ host: UUID) { request(host, "forget") { _ in } }

    /// Stops or answers what a connected agent does there.
    func steer(_ host: UUID, _ op: String, _ bot: UUID, _ fields: [String: Any] = [:]) {
        request(host, op, fields.merging(["bot": bot.uuidString]) { $1 }) { [weak self] reply in
            // It didn't get through, or is about something else by now: what is there is asked anew.
            if reply == nil { self?.pushed(host) }
        }
    }

    /// It has news.
    func pushed(_ host: UUID) {
        switch links[host] {
        case .pulling(let id, _): links[host] = .pulling(id, again: true)
        case .setting(let id, let sent, _): links[host] = .setting(id, sent, again: true)
        case .idle: pull(host)
        case nil: break
        }
    }

    private func request(_ host: UUID, _ op: String, _ fields: [String: Any] = [:], _ done: @escaping ([String: Any]?) -> Void) {
        manager.hosts.request(host, fields.merging(["t": BotWire.feature, "op": op, "owner": bots.store.owner.uuidString]) { $1 }) { reply in
            done(reply?["t"] as? String == BotWire.feature ? reply : nil)
        }
    }

    private func pull(_ host: UUID) {
        let id = UUID()
        links[host] = .pulling(id, again: false)
        request(host, "pull") { [weak self] reply in
            guard let self, case .pulling(id, let again)? = self.links[host], !self.manager.terminating else { return }
            guard let news = BotWire.value(BotWire.News.self, reply?["news"]) else {
                self.later(host)
                // What is written there doesn't wait for a server that can't say.
                return self.ready(host)
            }
            self.bots.take(news, from: host)
            self.ready(host)
            // One it is just starting isn't here yet.
            func isTaken(_ r: BotRun) -> Bool { !r.isPending || r.phase == .taken }
            let running = news.runs.contains(where: \.isRunning)
            guard !news.runs.isEmpty || !news.places.isEmpty || news.seen != nil else {
                self.links[host] = .idle(sent: nil)
                return again ? self.pull(host) : self.tell(host)
            }
            self.request(host, "done", ["runs": news.runs.filter(isTaken).map(\.id.uuidString), "count": news.count]) { [weak self] _ in
                guard let self, case .pulling(id, let again)? = self.links[host] else { return }
                self.links[host] = .idle(sent: nil)
                // It says so once that run is over.
                if again { self.pull(host) } else if !running { self.tell(host) }
            }
        }
    }

    private func ready(_ host: UUID) { if heard.insert(host).inserted { bots.pumpAll(on: host) } }

    /// Asked again after a moment, if nothing else did.
    private func later(_ host: UUID) {
        links[host] = .idle(sent: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.retry) { [weak self] in
            guard let self, case .idle(nil)? = self.links[host] else { return }
            self.pull(host)
        }
    }

    private func tell(_ host: UUID) {
        guard case .idle(let sent)? = links[host] else {
            if case .setting(let id, let s, _)? = links[host] { links[host] = .setting(id, s, again: true) }
            return
        }
        let zone = TimeZone.current
        let new = Sent(orders: orders(host), kin: manager.botKin(on: host).map(\.uuidString).sorted(), zone: zone.identifier, offset: zone.secondsFromGMT())
        guard new != sent, let list = BotWire.object(new.orders) else { return copy(to: host) }
        let id = UUID()
        links[host] = .setting(id, new, again: false)
        request(host, "set", ["orders": list, "kin": new.kin, "zone": new.zone, "offset": new.offset]) { [weak self] reply in
            guard let self, case .setting(id, _, let again)? = self.links[host] else { return }
            guard let reply, reply["behind"] as? Bool != true else { return self.later(host) }
            self.links[host] = .idle(sent: new)
            if again { self.pull(host) } else { self.copy(to: host) }
        }
    }

    /// Its bots' chats, for the user's iPhones while this Mac is away. After its news are in: they are part of them.
    private func copy(to host: UUID, pictures: [String] = []) {
        guard manager.hosts.state(host).info?.features.contains(BotCopy.feature) == true else { return }
        guard copied[host]?.at == nil else { return copied[host]!.again = true }
        var was = copied[host] ?? Copied()
        let list = bots.bots.filter { $0.host == host }.map(bots.copy), all = list.map(\.bot), readers = manager.botReaders(on: host)
        let changed = list.filter { was.chats[$0.bot] != $0 }, new = changed.prefix(Self.chatsAtOnce), rest = changed.count > new.count
        guard !new.isEmpty || !pictures.isEmpty || all != was.all || readers != was.readers else { return }
        let id = UUID()
        was.at = id
        // One that comes back into use is sent again.
        was.drawn = was.drawn.intersection(list.map(\.picture)).union(pictures)
        copied[host] = was
        let pngs = MainActor.assumeIsolated {
            Dictionary(pictures.compactMap { p in BotPictures.png(p, bots.store, side: SessionManager.phonePictureSide).map { (p, $0.base64EncodedString()) } }) { $1 }
        }
        request(host, "chats", ["chats": BotWire.object(Array(new)) ?? [], "all": all.map(\.uuidString), "readers": BotWire.object(readers) ?? [], "pictures": pngs]) { [weak self] reply in
            guard let self, var c = self.copied[host], c.at == id else { return }
            let again = c.again
            (c.at, c.again) = (nil, false)
            guard let reply else { return self.copied[host] = c }
            c.chats = c.chats.filter { all.contains($0.key) }
            for n in new { c.chats[n.bot] = n }
            (c.all, c.readers) = (all, readers)
            self.copied[host] = c
            let want = (reply["want"] as? [String] ?? []).filter { !c.drawn.contains($0) }.prefix(Self.picturesAtOnce)
            if !want.isEmpty || rest || again { self.copy(to: host, pictures: Array(want)) }
        }
    }

    /// The bots there, once their files are.
    private func orders(_ host: UUID) -> [BotOrder] {
        // One of its own is only written to there: its triggers go off here.
        let talks = manager.hosts.state(host).info?.features.contains(BotCopy.feature) == true
        return bots.bots.filter { $0.host == host && ($0.connection == nil || talks) }.compactMap { bot in
            if bot.connection != nil { return bots.order(bot, []) }
            let triggers = bots.triggers(of: bot.id).filter { $0.on && $0.problem == nil }
            if bot.unsent != nil { bots.sendFiles(bot) }
            if case .moved? = bot.unsent { return nil }
            return bots.order(bot, triggers)
        }
    }
}

extension SessionManager {
    /// iPhones that may write to the bots there: the user's with their key on that server, and those with shared chats, for
    /// these only.
    func botReaders(on host: UUID) -> [BotReader] {
        let guests = holdsGuests(host) ? guestRooms(on: host) : [:]
        return workspace.settings.phones.compactMap { p in
            if p.access == .full, p.installed.contains(host.uuidString) { return BotReader(phone: p.id, author: author(p.id)) }
            return guests[p.id].map { rooms in
                let seen = bots.store.state.seenBy[p.id.uuidString] ?? [:]
                return BotReader(phone: p.id, author: author(p.id), rooms: rooms, seen: Dictionary(rooms.keys.compactMap { r in seen[r.uuidString].map { (r, $0) } }) { a, _ in a })
            }
        }
    }

    /// Chats of the bots there by the iPhone they are shared with, each from then on. Channels need this Mac.
    func guestRooms(on host: UUID) -> [UUID: [UUID: Date]] {
        let there = Set(bots.bots.filter { $0.host == host }.map(\.id))
        guard !there.isEmpty else { return [:] }
        return workspace.settings.phones.reduce(into: [:]) { out, p in
            if let rooms = p.rooms?.filter({ there.contains($0.key) }), !rooms.isEmpty { out[p.id] = rooms }
        }
    }

    /// Whose key belongs there for shared chats only: a server that can't hold them to these gets none.
    func guests(on host: UUID) -> Set<UUID> { holdsGuests(host) ? Set(guestRooms(on: host).keys) : [] }

    private func holdsGuests(_ host: UUID) -> Bool { hosts.state(host).info?.features.contains(BotReader.feature) == true }

    /// Open sessions there that are bots', or were started from one.
    func botKin(on host: UUID) -> [UUID] { workspace.openSessionsInOrder.filter { workspace.sessions[$0]?.host == host && isBots($0) } }

    /// A session a server started for one of its bots: listed as the bot's and shown here, if it still runs.
    func adopt(_ id: UUID, of bot: Bot, on host: UUID, cwd: String, conversation: String?, name: String, folder: UUID) {
        if live[id] != nil || isPendingRestore(id) { return }
        if workspace.sessions[id] != nil {
            if workspace.sessions[id]?.closedAt != nil { workspace.reopen(id, in: .some(folder)) }
        } else {
            var record = SessionRecord(id: id, cwd: cwd, agent: bot.agent, agentSessionId: conversation)
            record.host = host
            record.bot = bot.id
            record.customName = name
            record.agentCwd = cwd
            workspace.addSession(record, in: folder, at: nil)
        }
        workspace.sessions[id]?.agentSessionId = conversation ?? workspace.sessions[id]?.agentSessionId
        noteInstance(id, on: host)
        guard let record = workspace.sessions[id] else { return }
        spawn(record, input: nil, resuming: true, attachOnly: true)
        detectForeground(id)
        emit(.structure)
        scheduleSave()
    }
}
