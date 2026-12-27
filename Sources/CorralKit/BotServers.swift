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
            for host in self.links.keys { self.tell(host) }
        }
    }

    /// A server came or went.
    func hostsChanged() {
        let saved = manager.workspace.settings.hosts.map(\.id)
        for host in links.keys where !saved.contains(host) || !manager.hosts.state(host).isConnected {
            links[host] = nil
            heard.remove(host)
        }
        for host in saved where links[host] == nil && manager.hosts.state(host).info?.features.contains(BotWire.feature) == true { pull(host) }
    }

    /// What the server did in a bot's session is known: before that, a message could land in the middle of a turn there.
    func isReady(_ host: UUID) -> Bool { heard.contains(host) || manager.hosts.state(host).info?.features.contains(BotWire.feature) != true }

    /// Removed from Corral: its triggers go, or they would go off there for good.
    func removed(_ host: UUID) { request(host, "forget") { _ in } }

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
            func isRunning(_ r: BotRun) -> Bool { if case .running = r.phase { true } else { false } }
            let running = news.runs.contains(where: isRunning)
            guard !news.runs.isEmpty || !news.places.isEmpty else {
                self.links[host] = .idle(sent: nil)
                return again ? self.pull(host) : self.tell(host)
            }
            self.request(host, "done", ["runs": news.runs.filter { !isRunning($0) }.map(\.id.uuidString), "count": news.count]) { [weak self] _ in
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
        guard new != sent, let list = BotWire.object(new.orders) else { return }
        let id = UUID()
        links[host] = .setting(id, new, again: false)
        request(host, "set", ["orders": list, "kin": new.kin, "zone": new.zone, "offset": new.offset]) { [weak self] reply in
            guard let self, case .setting(id, _, let again)? = self.links[host] else { return }
            guard let reply, reply["behind"] as? Bool != true else { return self.later(host) }
            self.links[host] = .idle(sent: new)
            if again { self.pull(host) }
        }
    }

    /// The bots there with a trigger that is on, or that may write first, once their files are there.
    private func orders(_ host: UUID) -> [BotOrder] {
        bots.bots.filter { $0.host == host && $0.connection == nil }.compactMap { bot in
            let triggers = bots.triggers(of: bot.id).filter { $0.on && $0.problem == nil }
            guard !triggers.isEmpty || manager.workspace.settings.botsTell && manager.workspace.settings.control else { return nil }
            if bot.unsent != nil { bots.sendFiles(bot) }
            if case .moved? = bot.unsent { return nil }
            return bots.order(bot, triggers)
        }
    }
}

extension SessionManager {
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
