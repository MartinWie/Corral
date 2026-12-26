import CorralCore
import Foundation

/// The bots that are agents of their own (`Bot.connection`): one connection each, opened with a message and closed
/// once nobody writes for a while. Each chat, channel and thread is a conversation of the agent's.
final class BotLinks {
    unowned let bots: BotManager
    private var manager: SessionManager { bots.manager }

    private final class Link {
        let client: ACPClient
        let connection: BotConnection, host: UUID?
        var turns: [BotPlace: Turn] = [:]
        /// Those opened on this connection.
        var conversations: [BotPlace: String] = [:]
        var idle: DispatchWorkItem?

        init(_ client: ACPClient, _ connection: BotConnection, _ host: UUID?) { (self.client, self.connection, self.host) = (client, connection, host) }
        var isBusy: Bool { !turns.isEmpty || conversations.values.contains(where: client.isAnswering) }
        var hasEnded: Bool { if case .ended = client.state { true } else { false } }
    }

    private struct Turn {
        let id = UUID()
        /// It has the message.
        var said = false
    }

    private var links: [UUID: Link] = [:]
    /// Clients of open forms.
    private var looks: [UUID: ACPClient] = [:]
    var idleClose: TimeInterval = 10 * 60
    /// An agent that doesn't stop by then is disconnected.
    var stopLimit: TimeInterval = 15

    /// What an agent on this Mac is looked for and started with.
    var environment: () -> [String: String] = {
        ProcessInfo.processInfo.environment.merging(["PATH": ShellEnvironment.value("PATH") ?? ""]) { $1.isEmpty ? $0 : $1 }
    }

    init(_ bots: BotManager) { self.bots = bots }

    private func client(_ command: String, on host: UUID?) -> ACPClient? {
        guard let host else {
            return ACPClient(["/bin/sh", "-c", command], environment: environment())
        }
        guard let h = manager.workspace.settings.hosts.first(where: { $0.id == host }) else { return nil }
        return ACPClient(h.command(running: command), environment: manager.hosts.environment(for: h), askpass: h.askpassHost)
    }

    private func link(_ bot: Bot, _ connection: BotConnection) -> Link? {
        if let known = links[bot.id] {
            // Set otherwise now: taken up once it is done with what it is at.
            if !known.hasEnded, known.isBusy || known.connection == connection && known.host == bot.host { return known }
            drop(bot.id)
        }
        guard let client = client(connection.command, on: bot.host) else { return nil }
        let link = Link(client, connection, bot.host)
        links[bot.id] = link
        client.onChange = { [weak self] in self?.bots.linkChanged(bot.id) }
        return link
    }

    /// `text` gets whether the conversation is a new one. `done` comes once, unless `stop` came first.
    func say(_ bot: Bot, _ connection: BotConnection, in place: BotPlace, conversation: String?, text: @escaping (Bool) -> String,
             done: @escaping (ACPClient.End, String?) -> Void) {
        guard let link = link(bot, connection) else { return done(.failed("Its server was removed."), conversation) }
        link.idle?.cancel()
        let turn = Turn()
        link.turns[place] = turn
        func end(_ e: ACPClient.End, _ conversation: String?) {
            guard link.turns[place]?.id == turn.id else { return bots.linkChanged(bot.id) }
            link.turns[place] = nil
            scheduleIdle(bot.id, link)
            done(e, conversation)
        }
        func say(_ id: String, fresh: Bool) {
            guard link.turns[place]?.id == turn.id else { return }
            link.turns[place]!.said = true
            bots.linkChanged(bot.id)
            link.client.say(text(fresh), in: id) { end($0, id) }
        }
        if let open = link.conversations[place] { return say(open, fresh: false) }
        link.client.open(conversation, folder: connection.folder, choices: connection.options) { r in
            switch r {
            case .failure(let p): end(.failed(p.text), conversation)
            case .success(let open):
                link.conversations[place] = open.session
                say(open.session, fresh: open.isNew)
            }
        }
    }

    /// Still at the turn that was stopped.
    func isEnding(_ bot: UUID, _ place: BotPlace) -> Bool {
        guard let link = links[bot], link.turns[place] == nil, let id = link.conversations[place] else { return false }
        return link.client.isAnswering(id)
    }

    func stop(_ bot: UUID, _ place: BotPlace) {
        guard let link = links[bot], let turn = link.turns.removeValue(forKey: place) else { return }
        scheduleIdle(bot, link)
        guard turn.said, let id = link.conversations[place] else { return }
        link.client.cancel(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + stopLimit) { [weak self, weak link] in
            guard let self, let link, self.links[bot] === link, self.isEnding(bot, place) else { return }
            self.drop(bot)
            self.bots.linkChanged(bot)
        }
    }

    func hasStarted(_ bot: UUID, _ place: BotPlace) -> Bool { links[bot]?.turns[place]?.said == true }

    func ask(_ bot: UUID, _ place: BotPlace) -> ACPClient.Ask? {
        guard let link = links[bot], link.turns[place] != nil else { return nil }
        return link.conversations[place].flatMap(link.client.ask)
    }

    func answer(_ bot: UUID, _ ask: ACPClient.Ask, allow: Bool) -> Bool { links[bot]?.client.answer(ask, allow: allow) ?? false }

    func drop(_ bot: UUID) {
        guard let link = links.removeValue(forKey: bot) else { return }
        link.idle?.cancel()
        link.client.onChange = {}
        link.client.stop()
    }

    private func scheduleIdle(_ bot: UUID, _ link: Link) {
        link.idle?.cancel()
        let work = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.links[bot] === link else { return }
            if link.isBusy { self.scheduleIdle(bot, link) } else { self.drop(bot) }
        }
        link.idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + idleClose, execute: work)
    }

    // MARK: For the form

    /// The agents of that kind on a machine; nil: it can't be asked.
    func find(_ kind: BotConnection.Kind, on host: UUID?, _ done: @escaping ([BotConnection]?) -> Void) {
        var env = environment()
        var argv = ["/bin/sh", "-c", BotConnection.find], askpass: UUID?
        if let host {
            guard let h = manager.workspace.settings.hosts.first(where: { $0.id == host }) else { return done(nil) }
            (argv, env, askpass) = (h.command(running: BotConnection.find), manager.hosts.environment(for: h), h.askpassHost)
        }
        BotConnection.search(argv, environment: env, askpass: askpass) { found in done(found.map { $0.filter { $0.kind == kind } }) }
    }

    /// Connects once to see the settings an agent offers. Returns how to end that early.
    func look(_ connection: BotConnection, on host: UUID?, _ done: @escaping (Result<[BotConnection.Option], ACPClient.Problem>) -> Void) -> () -> Void {
        guard let client = client(connection.command, on: host) else {
            done(.failure(.init(text: "Its server was removed.")))
            return {}
        }
        let id = UUID()
        looks[id] = client
        client.open(nil, folder: connection.folder, choices: [:]) { [weak self] r in
            guard self?.looks.removeValue(forKey: id) != nil else { return }
            done(r.map { _ in client.options })
            client.stop()
        }
        return { [weak self] in self?.looks.removeValue(forKey: id)?.stop() }
    }
}
