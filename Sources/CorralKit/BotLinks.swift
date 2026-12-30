import CorralCore
import Foundation

/// The bots that are agents of their own (`Bot.connection`): one connection each, opened with its chat or a message and
/// closed once nobody looks or writes for a while. Each chat, channel and thread is a conversation of the agent's.
final class BotLinks {
    /// An answer may still come while everything goes away.
    private weak var bots: BotManager?
    private var manager: SessionManager? { bots?.manager }

    private final class Link {
        let client: ACPClient
        let connection: BotConnection
        /// The server as it was then; nil: this Mac.
        let host: RemoteHost?
        var turns: [BotPlace: Turn] = [:]
        /// Those opened on this connection.
        var conversations: [BotPlace: Conversation] = [:]
        /// Being loaded before there is a message; those that came meanwhile.
        var opening: [BotPlace: [() -> Void]] = [:]
        /// Loaded early once: a chat on screen asks again and again.
        var warmed: Set<BotPlace> = []
        var idle: DispatchWorkItem?
        /// Its server went on in one of them: replaced once it isn't busy.
        var isStale = false
        let since = Date()
        var used = Date()

        init(_ client: ACPClient, _ connection: BotConnection, _ host: RemoteHost?) { (self.client, self.connection, self.host) = (client, connection, host) }
        var isBusy: Bool { !turns.isEmpty || client.isAnswering }
        var hasEnded: Bool { if case .ended = client.state { true } else { false } }
    }

    private struct Conversation {
        let id: String
        /// It was told nothing yet.
        var isNew: Bool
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
    /// One that didn't start isn't tried again before, unless there is a message for it.
    var warmAgain: TimeInterval = 60
    /// An agent that doesn't stop by then is disconnected.
    var stopLimit: TimeInterval = 15

    /// What an agent on this Mac is looked for and started with.
    var environment: () -> [String: String] = { ShellEnvironment.full }

    init(_ bots: BotManager) { self.bots = bots }

    private func client(_ command: String, on host: UUID?) -> ACPClient? {
        // No script of the user's: `corral` takes it for a bot.
        guard let host else {
            return ACPClient(["/bin/sh", "-c", command], environment: environment().merging([CorralCLI.sessionVariable: UUID().uuidString]) { $1 })
        }
        guard let manager, let h = saved(host) else { return nil }
        return ACPClient(h.command(running: "export \(CorralCLI.sessionVariable)=\(UUID().uuidString); " + command), environment: manager.hosts.environment(for: h), askpass: h.askpassHost)
    }

    /// Runs `script` where a connected agent is, for what it prints; nil: its server is gone.
    func reader(_ script: String, on host: UUID?) -> ((TimeInterval) async -> (status: Int32, data: Data?))? {
        guard let host else { return { [environment = environment()] in await BotConnection.output(["/bin/sh", "-c", script], environment: environment, askpass: nil, timeout: $0) } }
        guard let manager, let h = saved(host) else { return nil }
        let environment = manager.hosts.environment(for: h)
        return { await BotConnection.output(h.command(running: script), environment: environment, askpass: h.askpassHost, timeout: $0) }
    }

    private func link(_ bot: Bot, _ connection: BotConnection) -> Link? {
        if let known = links[bot.id] {
            // Set otherwise now: taken up once it is done with what it is at.
            if !known.hasEnded, isSame(known, bot, connection), known.isBusy || known.connection == connection && !known.isStale { return known }
            drop(bot.id)
        }
        guard let client = client(connection.command, on: bot.host) else { return nil }
        let link = Link(client, connection, bot.host.flatMap(saved))
        links[bot.id] = link
        client.onChange = { [weak self] in self?.bots?.linkChanged(bot.id) }
        return link
    }

    private func isSame(_ link: Link, _ bot: Bot, _ connection: BotConnection) -> Bool { link.connection.isSame(connection) && link.host?.id == bot.host && isThere(link) }

    private func saved(_ host: UUID) -> RemoteHost? { manager?.workspace.settings.hosts.first { $0.id == host } }

    /// Its server is still saved, at the same address.
    private func isThere(_ link: Link) -> Bool { link.host.map { saved($0.id)?.reaches(like: $0) == true } ?? true }

    /// Servers came, went or moved. `woke`: the network did too, and what was connected may be dead without a word.
    /// A turn there goes on, or ends by itself.
    func hostsChanged(woke: Bool = false) {
        for (bot, link) in links where !link.isBusy {
            guard let host = link.host, woke || !isThere(link) || manager?.hosts.state(host.id).isConnected != true else { continue }
            drop(bot)
        }
    }

    /// It still talks with the agent this bot was until now.
    func isElsewhere(_ bot: Bot, _ connection: BotConnection) -> Bool {
        links[bot.id].map { !$0.hasEnded && $0.isBusy && !isSame($0, bot, connection) } ?? false
    }

    /// Its chat is on screen: an agent takes seconds to start, so it does before there is a message.
    func warm(_ bot: Bot, _ connection: BotConnection, in place: BotPlace, conversation: String?) {
        if let known = links[bot.id], known.hasEnded, -known.since.timeIntervalSinceNow < warmAgain { return }
        guard !isEnding(bot.id, place), !isElsewhere(bot, connection), let link = link(bot, connection) else { return }
        scheduleIdle(bot.id, link)
        // A new one starts with its first message.
        guard let conversation, link.turns[place] == nil, link.conversations[place] == nil, link.warmed.insert(place).inserted else { return }
        link.opening[place] = []
        link.client.open(conversation, orNew: false, folder: connection.folder, choices: connection.options, tries: 1) { [weak link] r in
            guard let link, let waiting = link.opening.removeValue(forKey: place) else { return }
            // Else the message tries again, and says why it fails.
            if case .success(let c) = r { link.conversations[place] = Conversation(id: c.session, isNew: c.isNew) }
            waiting.forEach { $0() }
        }
    }

    /// `text` gets whether the conversation is a new one; `told` its id, once the message goes there. `done` comes once,
    /// unless `stop` came first.
    func say(_ bot: Bot, _ connection: BotConnection, in place: BotPlace, conversation: String?, files: @escaping (Bool) -> [AttachedFile], left: @escaping ([AttachedFile]) -> Void, text: @escaping (Bool) -> String,
             told: @escaping (String) -> Void, done: @escaping (ACPClient.End) -> Void) {
        guard let link = link(bot, connection) else { return done(.failed("Its server was removed.")) }
        let turn = Turn()
        link.turns[place] = turn
        func end(_ e: ACPClient.End) {
            guard link.turns[place]?.id == turn.id else { bots?.linkChanged(bot.id); return }
            link.turns[place] = nil
            scheduleIdle(bot.id, link)
            done(e)
        }
        func say(again: Bool) {
            guard link.turns[place]?.id == turn.id, let c = link.conversations[place] else { return }
            link.turns[place]!.said = true
            link.conversations[place]!.isNew = false
            told(c.id)
            bots?.linkChanged(bot.id)
            link.client.say(text(c.isNew), files: files(c.isNew), in: c.id, left: left) { e in
                guard e == .gone else { return end(e) }
                // Lost meanwhile: once more, in a new one.
                if link.conversations[place]?.id == c.id { link.conversations[place] = nil }
                guard link.turns[place]?.id == turn.id, !again else { return end(.failed("It doesn't find its conversation.")) }
                link.turns[place]!.said = false
                open(nil, again: true)
            }
        }
        func open(_ known: String?, again: Bool) {
            link.client.open(known, folder: connection.folder, choices: connection.options) { [weak bots] r in
                switch r {
                case .failure(let p): end(.failed(p.text))
                case .success(let new):
                    // Stopped meanwhile, or the bot left: only the turn that asked for it has a use for it.
                    guard link.turns[place]?.id == turn.id else { bots?.linkChanged(bot.id); return }
                    link.conversations[place] = Conversation(id: new.session, isNew: new.isNew)
                    say(again: again)
                }
            }
        }
        func start() {
            guard link.turns[place]?.id == turn.id else { return }
            if link.conversations[place] != nil { say(again: false) } else { open(conversation, again: false) }
        }
        if link.opening[place] != nil { link.opening[place]!.append(start) } else { start() }
    }

    /// Still at the turn that was stopped.
    func isEnding(_ bot: UUID, _ place: BotPlace) -> Bool {
        guard let link = links[bot], link.turns[place] == nil, let c = link.conversations[place] else { return false }
        return link.client.turn(in: c.id) != nil
    }

    func stop(_ bot: UUID, _ place: BotPlace) {
        guard let link = links[bot], let turn = link.turns.removeValue(forKey: place) else { return }
        scheduleIdle(bot, link)
        guard turn.said, let id = link.conversations[place]?.id, let its = link.client.turn(in: id) else { return }
        link.client.cancel(id)
        endStopped(bot, link, id, its)
    }

    /// Not while it is at something in another chat: that would end too.
    private func endStopped(_ bot: UUID, _ link: Link, _ conversation: String, _ turn: UUID) {
        DispatchQueue.main.asyncAfter(deadline: .now() + stopLimit) { [weak self, weak link] in
            guard let self, let link, self.links[bot] === link, link.client.turn(in: conversation) == turn else { return }
            guard link.turns.isEmpty else { return self.endStopped(bot, link, conversation, turn) }
            self.drop(bot)
            self.bots?.linkChanged(bot)
        }
    }

    /// Its server went on in that conversation: it is loaded anew.
    func reload(_ bot: UUID, _ place: BotPlace) {
        guard let link = links[bot] else { return }
        // Not in the middle of a turn, also one in another chat.
        if link.isBusy { link.isStale = true } else { drop(bot) }
    }

    /// The bot is no longer there.
    func leave(_ bot: UUID, _ place: BotPlace) {
        stop(bot, place)
        links[bot]?.conversations[place] = nil
        links[bot]?.opening[place] = nil
    }

    /// At something, not waiting for the user.
    func isWorking(_ bot: UUID, _ place: BotPlace) -> Bool { links[bot]?.turns[place] != nil && ask(bot, place) == nil }

    func hasStarted(_ bot: UUID, _ place: BotPlace) -> Bool { links[bot]?.turns[place]?.said == true }

    func ask(_ bot: UUID, _ place: BotPlace) -> ACPClient.Ask? {
        guard let link = links[bot], link.turns[place] != nil else { return nil }
        return link.conversations[place].flatMap { link.client.ask(in: $0.id) }
    }

    func answer(_ bot: UUID, _ ask: ACPClient.Ask, _ answer: ACPClient.Answer) -> Bool { links[bot]?.client.answer(ask, answer) ?? false }

    func drop(_ bot: UUID) {
        guard let link = links.removeValue(forKey: bot) else { return }
        link.idle?.cancel()
        link.client.onChange = {}
        link.client.stop()
    }

    private func scheduleIdle(_ bot: UUID, _ link: Link) {
        link.used = Date()
        if link.idle == nil { checkIdle(bot, link, after: idleClose) }
    }

    /// One look at a time, however often it is used.
    private func checkIdle(_ bot: UUID, _ link: Link, after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.links[bot] === link else { return }
            let left = self.idleClose + link.used.timeIntervalSinceNow
            if left > 0 { return self.checkIdle(bot, link, after: left) }
            let isOpen = ([BotPlace(room: bot)] + link.conversations.keys).contains { self.bots?.isRead($0, within: self.idleClose) == true }
            if link.isBusy || !link.opening.isEmpty || isOpen { self.checkIdle(bot, link, after: self.idleClose) } else { self.drop(bot) }
        }
        link.idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: For the form

    /// The agents of that kind on a machine; nil: it can't be asked.
    func find(_ kind: BotConnection.Kind, on host: UUID?, _ done: @escaping ([BotConnection]?) -> Void) {
        var env = environment()
        var argv = ["/bin/sh", "-c", BotConnection.find], askpass: UUID?
        if let host {
            guard let manager, let h = manager.workspace.settings.hosts.first(where: { $0.id == host }) else { return done(nil) }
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
