import CorralCore
import Foundation

/// The agents of their own that live on this machine (Hermes, OpenClaw), talked with while their Mac is away: a
/// connection each, closed when unused. One turn at a time, in the bot's own chat (`BotRun.Phase.talking`).
final class DeskTalks {
    private final class Link {
        let client: ACPClient, connection: BotConnection
        /// Opened on this connection.
        var conversation: String?
        var idle: DispatchWorkItem?
        init(_ client: ACPClient, _ connection: BotConnection) { (self.client, self.connection) = (client, connection) }
        var hasEnded: Bool { if case .ended = client.state { true } else { false } }
        var opening = false
        /// The Mac went on with the conversation: this copy of it isn't used again.
        var stale = false
        /// Also a turn that was stopped and hasn't let go.
        var isBusy: Bool { opening || client.isAnswering }
    }

    private unowned let desk: BotDesk
    private var links: [UUID: Link] = [:]
    /// What was told, by bot.
    private var asked: [UUID: String] = [:]
    /// An agent that doesn't stop by then is disconnected.
    var stopLimit: TimeInterval = 15

    init(_ desk: BotDesk) { self.desk = desk }

    /// The server ends.
    func stop() { for bot in links.keys { drop(bot, now: true) } }

    /// Their bots are gone.
    func forget(_ bots: [UUID]) { for bot in bots { drop(bot) } }

    private func drop(_ bot: UUID, now: Bool = false) {
        asked[bot] = nil
        guard let link = links.removeValue(forKey: bot) else { return }
        link.idle?.cancel()
        link.client.onChange = {}
        link.client.stop(now: now)
    }

    private func link(_ bot: UUID, _ connection: BotConnection) -> Link {
        if let known = links[bot] {
            if !known.hasEnded, !known.stale, known.connection == connection { return known }
            drop(bot)
        }
        let server = desk.server
        // No session of the user's: `corral` takes it for a bot.
        let env = server.agentEnvironment.merging(["HOME": server.home, "PATH": server.searchPath, CorralCLI.sessionVariable: UUID().uuidString]) { $1 }
        let link = Link(ACPClient(["/bin/sh", "-c", connection.command], environment: env, queue: server.queue), connection)
        links[bot] = link
        link.client.onChange = { [weak self, weak link] in if let link { self?.changed(bot, link) } }
        return link
    }

    /// The next message; `pump` calls again once the agent let go of a stopped turn.
    func say(_ owner: String, _ run: BotRun, _ order: BotOrder, _ place: BotOrder.Place, _ connection: BotConnection) {
        let bot = order.bot
        guard links[bot.id]?.isBusy != true else { return }
        let intro = BotTalk.introduction(bot, nil, [], user: order.user)
        var message = run.message(), pictures: [AttachedFile] = []
        let all = desk.said(before: run, owner)
        desk.edit(owner, run: run.id) { $0.phase = .talking(began: false, ask: nil) }
        desk.save()
        desk.tell(owner)
        let link = self.link(bot.id, connection)
        link.idle?.cancel()
        link.idle = nil
        func isOn() -> Bool { desk.started && desk.state.owners[owner]?.runs.first { $0.id == run.id }?.isRunning == true }
        func end(_ phase: BotRun.Phase) {
            rest(bot.id, link)
            guard isOn() else { return desk.pump(owner, run.bot, run.room) }
            desk.end(owner, run.id, phase)
        }
        func tell(_ session: String, isNew: Bool, again: Bool) {
            let history = isNew ? BotTalk.brief(BotTalk.history(all[...], seen: nil, bot: bot.id, fresh: true)) : place.history
            let text = (isNew || place.renewed ? intro : "") + BotTalk.turn(message, history: history, channel: nil, from: nil, user: order.user)
            desk.edit(owner, run: run.id) { $0.phase = .talking(began: true, ask: nil) }
            // Known from now on, also if the turn fails.
            desk.edit(owner, bot.id, run.room, touch: true) { $0.conversation = session }
            desk.save()
            desk.tell(owner)
            link.client.say(text, files: pictures, in: session) { [weak self] e in
                guard let self else { return }
                switch e {
                case .gone:
                    link.conversation = nil
                    guard isOn(), !again else { return end(.failed("It doesn't find its conversation.", Date())) }
                    open(nil, again: true)
                case .stopped: end(.failed(BotDesk.stopped, Date()))
                case .failed(let why): end(.failed(why, Date()))
                case .answered(let text):
                    if isOn() { self.desk.edit(owner, bot.id, run.room, touch: true) { ($0.renewed, $0.history) = (false, []) } }
                    end(.answered(.init(text: BotTalk.clip(text, BotDesk.maxAnswer))))
                }
            }
        }
        func open(_ known: String?, again: Bool) {
            link.opening = true
            link.client.open(known, folder: connection.folder, choices: connection.options) { r in
                link.opening = false
                switch r {
                case .failure(let p): end(.failed(p.text, Date()))
                case .success(let new):
                    link.conversation = new.session
                    guard isOn() else { return end(.failed(BotDesk.stopped, Date())) }
                    tell(new.session, isNew: new.isNew, again: again)
                }
            }
        }
        func begin() { if let known = link.conversation, known == place.conversation { tell(known, isNew: false, again: false) } else { open(place.conversation, again: false) } }
        guard !AttachedFile.split(message.text).files.isEmpty else { return begin() }
        // Nothing else is said to it meanwhile.
        link.opening = true
        handOver(message, connection) { r in
            link.opening = false
            guard isOn() else { return end(.failed(BotDesk.stopped, Date())) }
            switch r {
            case .failure(let why): end(.failed(why.localizedDescription, Date()))
            case .success(let m):
                pictures = AttachedFile.split(message.text).files.filter { $0.kind == .image }.compactMap(self.desk.server.attachments.find)
                message = m
                begin()
            }
        }
    }

    /// Its files where the agent can open them: in its container, if it has one.
    private func handOver(_ message: BotMessage, _ connection: BotConnection, _ done: @escaping (Result<BotMessage, BotFiles.Refusal>) -> Void) {
        guard connection.container != nil else { return done(.success(desk.readable(message, ""))) }
        let files = AttachedFile.split(message.text).files.compactMap(desk.server.attachments.find), env = desk.commandEnvironment, queue = desk.server.queue
        let scripts = files.map { f in (f.name, AttachmentStore.size(f.path).flatMap { connection.placing(f, size: $0) }) }
        Task.detached {
            var why: BotFiles.Refusal?
            for (name, script) in scripts where why == nil {
                guard let script, case .printed = await WatchedCommand.run(script, environment: env, timeout: Self.placeLimit) else {
                    why = BotFiles.Refusal("“\(name)” couldn't be put into its container. Send it again.")
                    break
                }
            }
            let failed = why
            queue.async {
                if let failed { return done(.failure(failed)) }
                var m = message
                m.text = AttachedFile.renamed(m.text) { f in files.contains { $0.id == f.id } ? connection.inside(f)?.mention(agent: nil) : nil }
                done(.success(m))
            }
        }
    }
    static let placeLimit: TimeInterval = 120

    func ask(_ bot: UUID) -> BotPrompt? { links[bot].flatMap { l in l.conversation.flatMap(l.client.ask).map(BotPrompt.init) } }

    /// False: it isn't up any more.
    func answer(_ bot: UUID, token: String?, allow: Bool, pick: Int?) -> Bool {
        guard let link = links[bot], let ask = link.conversation.flatMap(link.client.ask), ask.token == token else { return false }
        return link.client.answer(ask, pick.map { .pick($0) } ?? (allow ? .allow : .deny))
    }

    /// Before its run ends.
    func cancel(_ bot: UUID) {
        guard let link = links[bot], let session = link.conversation, let turn = link.client.turn(in: session) else { return }
        link.client.cancel(session)
        desk.after(stopLimit) { [weak self, weak link] _ in
            guard let self, let link, self.links[bot] === link, link.client.turn(in: session) == turn else { return }
            self.drop(bot)
            self.desk.pumpTalks(bot)
        }
    }

    private func changed(_ bot: UUID, _ link: Link) {
        guard links[bot] === link else { return }
        let ask = ask(bot)
        if asked[bot] != ask?.token {
            asked[bot] = ask?.token
            desk.asks(bot, ask)
        }
        guard !link.isBusy else { return }
        // Not inside the client's own call.
        desk.after(0) { [weak self, weak link] in
            if let self, let link, link.stale, !link.isBusy, self.links[bot] === link { self.drop(bot) }
            $0.pumpTalks(bot)
        }
    }

    /// The Mac goes on with these conversations: one kept open here wouldn't know what is said there.
    func letGo(_ bots: [UUID]) {
        for bot in bots {
            guard let link = links[bot] else { continue }
            if link.isBusy { link.stale = true } else { drop(bot) }
        }
    }

    private func rest(_ bot: UUID, _ link: Link) {
        link.idle?.cancel()
        let work = DispatchWorkItem { [weak self, weak link] in
            guard let self, let link, self.links[bot] === link else { return }
            if link.isBusy { self.rest(bot, link) } else { self.drop(bot) }
        }
        link.idle = work
        desk.server.queue.asyncAfter(deadline: .now() + desk.idleClose, execute: work)
    }
}

extension BotDesk {
    /// Its chat up to that message.
    func said(before run: BotRun, _ owner: String) -> [BotMessage] {
        guard let chat = copies[owner]?.chats.first(where: { $0.bot == run.bot }) else { return [] }
        return Array(lines(chat, owner).prefix { $0.id != run.id })
    }

    func pumpTalks(_ bot: UUID) {
        for (owner, o) in state.owners where o.orders.contains(where: { $0.bot.id == bot }) { pump(owner, bot, bot) }
    }

    /// Up or answered: the Mac hears of it, and with that away the iPhones.
    func asks(_ bot: UUID, _ ask: BotPrompt?) {
        for (owner, o) in state.owners {
            guard let r = o.runs.first(where: { $0.bot == bot && $0.isRunning }), case .talking(true, _) = r.phase, let order = order(owner, bot) else { continue }
            edit(owner, run: r.id) {
                $0.phase = .talking(began: true, ask: ask)
                $0.told = nil
            }
            state.count += 1
            save()
            tell(owner)
            if let ask { server.pushDesk.wrote(order.bot, (ask.answers == nil ? "Needs permission: " : "Asks: ") + ask.text, room: bot, channel: nil, owner: owner, said: false) }
        }
    }
}
