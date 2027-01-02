import AppKit
import Synchronization
import Testing
@testable import CorralCore
@testable import CorralKit

extension Fixture {
    /// Started, with Claude's status hooks in its settings.
    static func withHooks(_ configure: ((inout ManagerEnvironment) -> Void)? = nil) -> Fixture {
        let f = Fixture(start: true, configure: configure)
        _ = try? Integrations.installClaude(settingsURL: f.env.integrationPaths.claudeSettings)
        f.manager.refreshIntegrations()
        // Fake terminals leave no process behind.
        f.manager.bots.restartDelay = 0
        return f
    }
}

@MainActor
@Suite struct BotManagerTests {
    let f = Fixture.withHooks()
    var m: SessionManager { f.manager }
    var bots: BotManager { f.manager.bots }

    func bot(_ name: String, _ change: (inout Bot) -> Void = { _ in }) throws -> Bot {
        var b = Bot(name: name)
        change(&b)
        try bots.save(b, soul: "You are \(name).")
        return bots.bot(b.id)!
    }

    func hook(_ id: UUID, _ event: String, text: String? = nil) {
        var e = HookEvent(agent: .claude, event: event)
        e.sessionId = m.workspace.sessions[id]?.agentSessionId
        e.lastMessage = text
        if event == "PermissionRequest" { e.tool = "Bash"; e.toolInput = #"{"command":"\#(text ?? "ls")"}"# }
        m.handleHook(HookWire.Message(surface: id, event: e))
    }

    /// The seat's session takes its message and ends the turn with `text`.
    func answer(_ b: Bot, _ place: BotPlace, _ text: String) async throws {
        // On a busy machine the turn before may still be ending.
        await waitUntil { bots.seats(place).contains { $0.bot == b.id && $0.running != nil && $0.session != nil } }
        let id = try #require(bots.seats(place).first { $0.bot == b.id }?.session)
        m.launchReady(id)
        await sent(id)
        hook(id, "UserPromptSubmit")
        #expect(bots.seat(session: id)?.hasStarted == true, "\(String(describing: bots.seat(session: id)?.phase)) \(texts(place).suffix(2))")
        let turn = bots.seat(session: id)?.running
        hook(id, "Stop", text: text)
        await waitUntil { bots.seat(session: id)?.running != turn }
        await settle()
    }

    /// Corral typed `text` into its terminal, maybe among more.
    func typed(_ text: String, _ id: UUID) -> Bool {
        let keys = SessionManager.textBinding(text).dropFirst("text:".count)
        return f.terminal(id)?.bindings.contains { $0.contains(keys) } == true
    }
    /// Its Return went in.
    func sent(_ id: UUID) async { await waitUntil { m.live[id]?.typing.isEmpty ?? true } }
    func settle() async { try? await Task.sleep(for: .milliseconds(30)) }
    func texts(_ p: BotPlace) -> [String] { bots.messages(p).map(\.text) }

    @Test func aDirectChatRunsInOneSession() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        let before = f.selected
        bots.post("hi there", in: place)
        let id = try #require(bots.seats(place).first?.session), launch = try #require(f.terminal(id)?.launch)
        let command = launch.command ?? ""
        #expect(command.contains("--dangerously-skip-permissions") && command.contains("hi there") && command.contains("You are Scout."))
        #expect(launch.cwd == bots.store.home(b).path)
        #expect(f.selected == before)
        #expect(m.workspace.sessions[id]?.bot == b.id && m.workspace.sessions[id]?.customName == "Scout")
        // Written meanwhile: waits for the turn's end, then goes into the same session.
        bots.post("second", in: place)
        #expect(bots.seats(place).first?.queue.count == 1)
        try await answer(b, place, "hello")
        #expect(texts(place) == ["hi there", "second", "hello"])
        #expect(f.terminal(id)?.bindings.contains("text:second") == true)
        #expect(bots.unread(b.id) == 1)
        bots.markSeen(place)
        #expect(bots.unread(b.id) == 0)
        try await answer(b, place, "again")
        #expect(texts(place).last == "again")
        #expect(f.factory.made.count { $0.sessionId == id } == 1)
    }

    /// Left alone: its memory first, then the conversation, then its session closes. Nothing of it shows in the chat.
    @Test func anIdleBotIsPutInOrder() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.idleClose = 0.05
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        func step() -> BotSeat.Tidy? { bots.seat(session: id)?.tidying }
        await waitUntil { typed("bring your MEMORY.md up to date", id) }
        await sent(id)
        #expect(bots.isAtWork(b.id) && bots.seats(place).first.map { bots.work($0) == nil } == true && bots.activity(b.id) == .idle)
        #expect(bots.mutes(.finished, session: id) && !bots.mutes(.permission, session: id))
        hook(id, "UserPromptSubmit")
        #expect(!typed("/compact", id))
        // It may have to ask: that shows.
        hook(id, "PermissionRequest", text: "x")
        #expect(bots.seats(place).first.map { if case .waiting = bots.work($0) { true } else { false } } == true)
        hook(id, "PostToolUse")
        hook(id, "Stop", text: BotTalk.silent)
        await waitUntil { typed("/compact", id) }
        await sent(id)
        #expect(step() == .compacting(began: false))
        compact(id, "PreCompact")
        #expect(step() == .compacting(began: true) && m.live[id] != nil)
        compact(id, "SessionStart")
        await waitUntil { m.live[id] == nil }
        #expect(texts(place) == ["one", "first"] && bots.seat(session: id)?.phase == .idle && m.workspace.sessions[id] != nil)

        // Opened again without a word: nothing new to put in order.
        m.reopen(id)
        m.launchReady(id)
        hook(id, "SessionStart")
        m.select(f.selected ?? id)
        let before = f.terminal(id)?.bindings.count
        bots.scheduleIdle(id)
        m.select(nil)
        await waitUntil { m.live[id] == nil }
        #expect(f.terminal(id)?.bindings.count == before)
    }

    /// Claude's events around `/compact`.
    func compact(_ id: UUID, _ event: String) {
        var e = HookEvent(agent: .claude, event: event)
        e.sessionId = m.workspace.sessions[id]?.agentSessionId
        if event == "PreCompact" { e.trigger = "manual" } else { e.source = "compact" }
        m.handleHook(HookWire.Message(surface: id, event: e))
    }

    @Test func aMessageGoesBeforeTheRestOfTheTidying() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.idleClose = 0.05
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        await sent(id)
        bots.idleClose = 60
        hook(id, "UserPromptSubmit")
        bots.post("two", in: place)
        #expect(bots.seats(place).first.map { bots.work($0) == .queued } == true && f.terminal(id)?.bindings.contains("text:two") == false)
        hook(id, "Stop", text: BotTalk.silent)
        await waitUntil { f.terminal(id)?.bindings.contains("text:two") == true }
        try await answer(b, place, "second")
        #expect(texts(place) == ["one", "first", "two", "second"] && !typed("/compact", id))
        #expect(bots.seat(session: id)?.tidied == nil)
    }

    /// Written while the memory was brought up to date, then Corral quit: no agent got it, so it goes on the next start.
    @Test func aMessageDuringTidyingOutlivesAQuit() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.idleClose = 0.05
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        await sent(id)
        hook(id, "UserPromptSubmit")
        bots.post("two", in: place)
        m.prepareForTermination()
        f.makeManager()
        m.bots.restartDelay = 0
        m.start()
        #expect(bots.seats(place).first?.tidying == nil)
        await waitUntil { bots.seats(place).first?.running != nil }
        try await answer(b, place, "second")
        #expect(texts(place) == ["one", "first", "two", "second"])
    }

    /// What bots on this Mac were at when Corral quit, and what wasn't read, is there again after the start.
    @Test(arguments: ["answered", "asking", "waiting for a job", "interrupted"]) func aRestartKeepsWhatBotsWereAt(_ state: String) async throws {
        let server = ServerModeTests.FakeServer(), shells = Mutex<[pid_t]>([99_999])
        let f = ServerModeTests().fixture(server) {
            $0.backgroundShells = { _ in state == "waiting for a job" ? shells.withLock { $0 } : [] }
            $0.watchExit = { _, _ in NSObject() }
            $0.backgroundGrace = 0.01
        }
        defer { f.cleanup(); self.f.cleanup() }
        _ = try? Integrations.installClaude(settingsURL: f.env.integrationPaths.claudeSettings)
        f.manager.refreshIntegrations()
        let b = Bot(name: "Scout"), place = BotPlace(room: b.id)
        try f.manager.bots.save(b, soul: "x")
        f.manager.bots.post("one", in: place)
        let id = try #require(f.manager.bots.seats(place).first?.session)
        f.manager.launchReady(id)
        func hook(_ event: String, _ text: String? = nil) {
            var e = HookEvent(agent: .claude, event: event)
            (e.sessionId, e.lastMessage) = (f.manager.workspace.sessions[id]?.agentSessionId, text)
            if event == "PermissionRequest" { (e.tool, e.message) = ("Bash", "Bash: ls") }
            f.manager.handleHook(HookWire.Message(surface: id, event: e))
        }
        func work() -> BotManager.Work? { f.manager.bots.seats(place).first.flatMap { f.manager.bots.work($0) } }
        func said() -> [String] { f.manager.bots.messages(place).map(\.text) }
        hook("UserPromptSubmit")
        switch state {
        case "answered", "waiting for a job": hook("Stop", "answer")
        case "asking": hook("PermissionRequest")
        default: break
        }
        if state != "interrupted" { server.alive = [id] }
        let before = (unread: f.manager.bots.unread(b.id), activity: f.manager.bots.activity(b.id))
        f.manager.prepareForTermination()
        f.makeManager()
        f.manager.start()
        await settle()
        switch state {
        case "answered": #expect(before.unread == 1 && f.manager.bots.unread(b.id) == 1 && f.manager.bots.activity(b.id) == .idle)
        case "asking": #expect(before.activity == .needsInput && f.manager.bots.activity(b.id) == .needsInput && work() == .asking("Bash: ls"))
        case "interrupted": #expect(before.unread == 0 && f.manager.bots.unread(b.id) == 1 && said().count == 2, "its question got no answer: news")
        default:
            #expect(before.activity == .background && f.manager.bots.activity(b.id) == .background && f.manager.bots.unread(b.id) == 1)
            // The job ends, and the agent has more to say.
            shells.withLock { $0 = [] }
            hook("PostToolUse")
            hook("Stop", "the job is done")
            await waitUntil { said().count == 3 }
            #expect(said() == ["one", "answer", "the job is done"] && f.manager.bots.unread(b.id) == 2 && work() == nil)
        }
    }

    /// The commands a turn left ended while Corral was closed: the turn's end applies.
    @Test func aHeldEndAppliesAfterARestart() async throws {
        let server = ServerModeTests.FakeServer(), shells = Mutex<[pid_t]>([99_999])
        let f = ServerModeTests().fixture(server) {
            $0.backgroundShells = { _ in shells.withLock { $0 } }
            $0.watchExit = { _, _ in NSObject() }
            $0.backgroundGrace = 0.01
        }
        defer { f.cleanup(); self.f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.launchReady(id)
        for e in ["UserPromptSubmit", "Stop"] { f.manager.handleHook(HookWire.Message(surface: id, event: HookEvent(agent: .claude, event: e))) }
        #expect(f.manager.live[id]?.status.inBackground == true)
        server.alive = [id]
        f.manager.prepareForTermination()
        shells.withLock { $0 = [] }
        f.makeManager()
        f.manager.start()
        #expect(f.manager.live[id]?.status.inBackground == true)
        await waitUntil { f.manager.live[id]?.status.activity == .done }
        #expect(f.manager.live[id]?.status.activity == .done && f.manager.backgroundHolds.isEmpty && f.manager.workspace.sessions[id]?.lastHeld == nil)
    }

    /// The user opened its terminal meanwhile: nothing more is typed there.
    @Test func tidyingLeavesAnOpenTerminalAlone() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.idleClose = 0.05
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        await sent(id)
        bots.idleClose = 60
        hook(id, "UserPromptSubmit")
        m.select(id)
        hook(id, "Stop", text: BotTalk.silent)
        await waitUntil { bots.seat(session: id)?.phase == .idle }
        #expect(m.live[id] != nil && !typed("/compact", id))
    }

    /// An agent that never begins to compact, or a session closed meanwhile, holds nothing up.
    @Test func tidyingEndsByItself() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        (bots.idleClose, bots.compactStart) = (0.05, 0.5)
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        await sent(id)
        hook(id, "UserPromptSubmit")
        hook(id, "Stop", text: BotTalk.silent)
        await waitUntil { m.live[id] == nil }
        #expect(bots.seat(session: id)?.phase == .idle)
        bots.post("two", in: place)
        try await answer(b, place, "second")
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        m.close(id)
        await waitUntil { bots.seat(session: id)?.phase == .idle }
        #expect(bots.seat(session: id)?.phase == .idle && texts(place) == ["one", "first", "two", "second"])
    }

    /// Its session closed before the Return after `/compact` was due, and is at work again when that comes up:
    /// the session still closes once it is idle.
    @Test func aLateKeyLeavesTheNextRoundAlone() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        (bots.idleClose, bots.compactStart) = (0.05, 0.01)
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        await sent(id)
        hook(id, "UserPromptSubmit")
        hook(id, "Stop", text: BotTalk.silent)
        await waitUntil { m.live[id] == nil }
        bots.idleClose = 1
        bots.post("two", in: place)
        await waitUntil { m.live[id] != nil && bots.seat(session: id)?.running != nil }
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        hook(id, "Stop", text: "second")
        await waitUntil { bots.seat(session: id)?.tidying != nil }
        #expect(texts(place) == ["one", "first", "two", "second"])
    }

    /// Its folder can't be read yet after a start: a message waits for its session instead of starting another.
    @Test func aMessageWaitsForABlockedFolder() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        try await answer(b, place, "first")
        let id = try #require(bots.seats(place).first?.session), home = bots.store.home(b).path
        let blocked = Mutex(true)
        m.prepareForTermination()
        f.env.folderBlocked = { $0 == home && blocked.withLock { $0 } }
        f.env.folderLookInterval = 0.01
        f.makeManager()
        m.bots.restartDelay = 0
        m.start()
        let sessions = m.workspace.sessions.count
        #expect(m.awaitsFolder(id) == home)
        bots.post("two", in: place)
        await settle()
        #expect(m.workspace.sessions.count == sessions && bots.seats(place).first?.session == id && bots.seats(place).first?.queue.count == 1)
        blocked.withLock { $0 = false }
        await waitUntil { m.live[id] != nil }
        m.launchReady(id)
        hook(id, "SessionStart")
        try await answer(b, place, "second")
        #expect(texts(place) == ["one", "first", "two", "second"] && m.workspace.sessions.count == sessions)
    }

    /// The phone lists the rooms, reads and writes in them, and answers the prompt it showed.
    @Test func thePhoneChatsWithBots() async throws {
        defer { f.cleanup() }
        var restricted = false, relay: UUID?
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any] {
            var got: [String: Any] = [:]
            m.phoneRequest(fields.merging(["cmd": cmd]) { a, _ in a }, from: relay, restricted: restricted) { got = $0 }
            return got
        }
        func refused(_ r: [String: Any]) -> Bool { r["ok"] as? Bool == false }
        m.setBotAccess(.ask)
        let a = try bot("Scout"), b = try bot("Helper"), room = a.id.uuidString
        let c = BotChannel(name: "team", members: [a.id, b.id], lead: a.id)
        bots.save(c)

        #expect(ask("bot-post", ["room": room, "text": " hi there "])["ok"] as? Bool == true)
        #expect(texts(BotPlace(room: a.id)) == ["hi there"])
        let id = try #require(bots.seats(BotPlace(room: a.id)).first?.session)
        let list = ask("bots"), rooms = try #require(list["rooms"] as? [[String: Any]])
        #expect(rooms.map { $0["name"] as? String } == ["Scout", "Helper", "team"] && rooms.map { $0["kind"] as? String } == ["bot", "bot", "channel"])
        #expect(rooms[0]["activity"] as? String == "working" && (rooms[0]["last"] as? [String: Any])?["name"] as? String == "You")
        #expect(list["sessions"] as? [String] == [id.uuidString])

        // Its prompt: only the one shown can be answered.
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        hook(id, "PermissionRequest", text: "ls -la")
        let chat = ask("bot-chat", ["room": room]), work = try #require((chat["work"] as? [[String: Any]])?.first)
        #expect(work["state"] as? String == "waiting" && (work["text"] as? String)?.contains("ls -la") == true && work["canAllow"] as? Bool == true)
        #expect(refused(ask("bot-answer", ["room": room, "prompt": "another", "allow": true])))
        #expect(ask("bot-answer", ["room": room, "prompt": work["prompt"]!, "allow": true])["ok"] as? Bool == true)
        #expect(refused(ask("bot-answer", ["room": room, "prompt": work["prompt"]!, "allow": true])), "once")

        hook(id, "Stop", text: "hello")
        await waitUntil { texts(BotPlace(room: a.id)).last == "hello" }
        #expect(bots.unread(a.id) == 1)
        let after = ask("bot-chat", ["room": room, "seen": true]), version = try #require(after["version"] as? String)
        #expect((after["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["hi there", "hello"] && bots.unread(a.id) == 0)
        #expect(ask("bot-chat", ["room": room, "since": version])["unchanged"] as? Bool == true)
        let one = ask("bot-chat", ["room": room, "count": 1])
        #expect((one["messages"] as? [[String: Any]])?.count == 1 && one["more"] as? Bool == true)

        // A quiet trigger's question shows nowhere.
        bots.store.append(BotMessage(text: "quiet", trigger: .init(id: UUID(), name: "t", quiet: true)), to: a.id, saved: false)
        #expect((ask("bot-chat", ["room": room])["messages"] as? [[String: Any]])?.last?["text"] as? String == "hello")
        #expect(((ask("bots")["rooms"] as? [[String: Any]])?[0]["last"] as? [String: Any])?["text"] as? String == "hello")
        // The end of a room not read yet.
        #expect(BotStore(root: bots.store.root).last(a.id)?.text == "hello")

        // A channel, with a thread.
        _ = ask("bot-post", ["room": c.id.uuidString, "text": "all"])
        let root = try #require(bots.messages(BotPlace(room: c.id)).first?.id)
        _ = ask("bot-post", ["room": c.id.uuidString, "thread": root.uuidString, "text": "in it"])
        #expect(texts(BotPlace(room: c.id, thread: root)) == ["all", "in it"])
        #expect((ask("bot-chat", ["room": c.id.uuidString])["messages"] as? [[String: Any]])?.first?["replies"] as? Int == 1)
        _ = ask("bot-stop", ["room": c.id.uuidString])
        #expect(bots.seats(BotPlace(room: c.id)).allSatisfy { $0.running == nil && $0.queue.isEmpty })

        #expect(refused(ask("bot-post", ["room": room, "text": "  "])) && refused(ask("bot-chat", ["room": UUID().uuidString])))
        #expect(refused(ask("bot-post", ["room": room, "thread": root.uuidString, "text": "x"])) && refused(ask("bot-dance", ["room": room])))
        #expect(refused(ask("bot-picture", ["picture": "file:../../secret"])))
        // Not for approve-only phones, nor through a server.
        let said = texts(BotPlace(room: a.id))
        restricted = true
        #expect(refused(ask("bots")) && refused(ask("bot-post", ["room": room, "text": "x"])))
        (restricted, relay) = (false, UUID())
        #expect(refused(ask("bots")) && refused(ask("bot-post", ["room": room, "text": "x"])))
        #expect(texts(BotPlace(room: a.id)) == said)
    }

    @Test func accessFollowsTheSettingAndTheBot() async throws {
        defer { f.cleanup() }
        m.setBotAccess(.ask)
        let a = try bot("Asks"), b = try bot("Free") { $0.access = .full }
        for x in [a, b] { bots.post("go", in: BotPlace(room: x.id)) }
        func command(_ x: Bot) -> String { bots.seats(BotPlace(room: x.id)).first?.session.flatMap { f.terminal($0)?.launch.command } ?? "" }
        #expect(!command(a).contains("--dangerously-skip-permissions") && command(a).contains("--permission-mode"))
        #expect(command(b).contains("--dangerously-skip-permissions"))
        #expect(bots.access(Bot(name: "p", agent: .pi, access: .ask)) == .full)
    }

    /// Answering the trust question reads as working, then the agent's start as idle: the turn hasn't begun.
    @Test func theTrustQuestionDoesNotEndTheTurn() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("hi", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.launchReady(id)
        m.apply(.userSubmitted, to: id)
        hook(id, "SessionStart")
        #expect(bots.seats(place).first?.hasStarted == false)
        try await answer(b, place, "hello")
        #expect(texts(place) == ["hi", "hello"])
    }

    @Test func withoutHooksItSaysSo() throws {
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.env.integrationPaths.claudeSettings)
        m.refreshIntegrations()
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("hi", in: place)
        #expect(bots.messages(place).last?.text.contains("status hooks are missing") == true)
        #expect(bots.seats(place).first.map { $0.running == nil && $0.queue.isEmpty } == true)
    }

    @Test func onlyItsOwnFolderIsTrustedUnasked() async throws {
        defer { f.cleanup() }
        let own = try bot("Own"), project = try bot("Project") { $0.directory = f.dir.path }
        for x in [own, project] { bots.post("go", in: BotPlace(room: x.id)) }
        func session(_ x: Bot) throws -> UUID { try #require(bots.seats(BotPlace(room: x.id)).first?.session) }
        #expect(m.control.trusted.contains(try session(own)))
        #expect(!m.control.trusted.contains(try session(project)))
    }

    @Test func channelsRouteThreadsAndHandOver() async throws {
        defer { f.cleanup() }
        let a = try bot("Ada"), b = try bot("Bob")
        let c = BotChannel(name: "dev", members: [a.id, b.id], lead: a.id)
        bots.save(c)
        let place = BotPlace(room: c.id)
        bots.post("who fixes it?", in: place)
        #expect(bots.seats(place).map(\.bot) == [a.id])
        try await answer(a, place, "@Bob please do")
        #expect(bots.seats(place).map(\.bot) == [a.id, b.id])
        let bobs = try #require(bots.seats(place).last?.session)
        #expect(f.terminal(bobs)?.launch.command?.contains("Ada (another bot) in #dev mentioned you") == true)
        try await answer(b, place, "NO_REPLY")
        #expect(texts(place) == ["who fixes it?", "@Bob please do"])
        // A thread is a session of its own; its last speaker answers.
        let thread = BotPlace(room: c.id, thread: bots.messages(place)[1].id)
        bots.post("@Bob how?", in: thread)
        try await answer(b, thread, "like so")
        bots.post("sure?", in: thread)
        #expect(bots.seats(thread).map(\.bot) == [b.id])
        #expect(bots.seats(thread).first?.session != bobs)
        #expect(texts(place).count == 2 && texts(thread).count == 4)
    }

    @Test func handoversStopAtTheLimit() async throws {
        defer { f.cleanup() }
        let a = try bot("Ada"), b = try bot("Bob")
        let c = BotChannel(name: "loop", members: [a.id, b.id], lead: a.id), place = BotPlace(room: c.id)
        bots.save(c)
        bots.post("start", in: place)
        for i in 0...BotTalk.maxHandoffs {
            try await answer(i % 2 == 0 ? a : b, place, i % 2 == 0 ? "@Bob you" : "@Ada you")
        }
        #expect(bots.seats(place).allSatisfy { $0.running == nil && $0.queue.isEmpty })
        #expect(bots.messages(place).last?.notice == true)
    }

    @Test func stopInterruptsAndDropsTheQueue() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        bots.post("two", in: place)
        bots.stop(place)
        #expect(f.terminal(id)?.bindings.contains("text:\\x1b") == true)
        #expect(bots.seats(place).first.map { $0.running == nil && $0.queue.isEmpty } == true)
        hook(id, "Stop", text: "late")
        await settle()
        #expect(texts(place) == ["one", "two", "Stopped."])
    }

    /// Claude sends no hook after an interrupt, and its screen may not say so either.
    @Test func afterStopTheNextMessageGetsThrough() async throws {
        defer { f.cleanup() }
        bots.stopGrace = 0.05
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        f.transcripts(try #require(m.workspace.sessions[id]?.agentSessionId))
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        bots.stop(place)
        bots.post("two", in: place)
        await waitUntil { bots.seats(place).first?.running != nil }
        #expect(f.terminal(id)?.launch.command?.contains("two") == true)
    }

    @Test func aCommandLeftRunningDoesNotHoldTheAnswer() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("start the server", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        func stop(_ text: String) {
            var e = HookEvent(agent: .claude, event: "Stop")
            e.lastMessage = text
            bots.note(HookWire.Message(surface: id, event: e))
            m.apply(.backgroundCommands, to: id)
        }
        stop("It runs.")
        #expect(texts(place).last == "It runs.")
        #expect(bots.seats(place).first?.running == nil)
        var changes = 0
        bots.observe { changes += 1 }
        func work() -> BotManager.Work? { bots.seats(place).first.flatMap(bots.work) }
        #expect(work() == .background && bots.activity(b.id) == .background)
        // It ends, and the agent adds to it.
        hook(id, "PostToolUse")
        #expect(work() == .working && bots.activity(b.id) == .working && changes == 1)
        hook(id, "PermissionRequest")
        #expect(bots.activity(b.id) == .needsInput && changes == 2)
        hook(id, "PostToolUse")
        hook(id, "Stop", text: "It crashed.")
        #expect(texts(place).last == "It crashed.")
        #expect(bots.seats(place).first?.phase == .idle && work() == nil && bots.activity(b.id) == .idle)
        // One that ends without a word, and Stop while it goes on by itself: nothing is left showing.
        hook(id, "PostToolUse")
        stop("Runs again.")
        #expect(work() == .background)
        changes = 0
        hook(id, "Stop")
        #expect(work() == nil && changes > 0)
        hook(id, "PostToolUse")
        #expect(work() == .working)
        bots.stop(place)
        changes = 0
        m.apply(.interrupted, to: id)
        #expect(work() == nil && changes > 0 && texts(place).last == "Stopped.")
        // At its prompt with one running: a message goes in.
        m.apply(.backgroundCommands, to: id)
        bots.post("and now?", in: place)
        #expect(bots.seats(place).first?.running != nil)
    }

    /// A message typed while a background command runs: Claude going on because that ended isn't its turn yet.
    @Test func workBeforeItsOwnTurnIsNotTheAnswer() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("start the server", in: place)
        let id = try #require(bots.seats(place).first?.session)
        try await answer(b, place, "It runs.")
        m.apply(.backgroundCommands, to: id)
        bots.post("and now?", in: place)
        #expect(bots.seats(place).first?.running != nil)
        hook(id, "PostToolUse")
        #expect(bots.seats(place).first?.hasStarted == false)
        hook(id, "Stop", text: "The server ended.")
        await settle()
        // Said all the same.
        #expect(bots.seats(place).first?.running != nil && texts(place).last == "The server ended.")
        try await answer(b, place, "Now this.")
        #expect(texts(place).last == "Now this." && bots.seats(place).first?.phase == .idle)
    }

    /// No hook ever comes (a login screen): the chat says where to look, once.
    @Test func anAgentThatNeverStartsIsNoticed() async throws {
        defer { f.cleanup() }
        bots.startNotice = 0.05
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("hi", in: place)
        await waitUntil { texts(place).count == 2 }
        #expect(texts(place).last?.hasPrefix("Hasn't started yet") == true)
        try await answer(b, place, "hello")
        #expect(texts(place).last == "hello")
    }

    /// Typed, but the agent is at its prompt and began nothing: the messages behind it get their turn.
    @Test func aMessageThatStartsNothingMakesWay() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        try await answer(b, place, "1")
        let usual = bots.startNotice
        bots.startNotice = 0.4
        bots.post("two", in: place)
        bots.startNotice = usual
        bots.post("three", in: place)
        await sent(id)
        hook(id, "Stop")
        await waitUntil { f.terminal(id)?.bindings.contains { $0.contains("three") } == true }
        #expect(texts(place).contains { $0.hasPrefix("No new turn began") })
        try await answer(b, place, "3")
        #expect(texts(place).last == "3" && bots.seats(place).first?.phase == .idle)
    }

    /// A prompt that comes up between the text and its Return: not answered, and the chat says so.
    @Test func aWithheldMessageEndsItsTurn() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        try await answer(b, place, "1")
        bots.post("two", in: place)
        hook(id, "PermissionRequest")
        await waitUntil { bots.seats(place).first?.running == nil }
        #expect(texts(place).last?.contains("not sent") == true && f.terminal(id)?.bindings.last == "text:two")
    }

    /// Seats saved before phases existed load (as idle); a phase survives a save.
    @Test func seatsLoadWithAndWithoutAPhase() throws {
        defer { f.cleanup() }
        let place = BotPlace(room: UUID())
        var seat = BotSeat(bot: UUID(), place: place)
        seat.phase = .open(.init(message: UUID()))
        let saved = try JSONEncoder().encode(seat)
        #expect(try JSONDecoder().decode(BotSeat.self, from: saved) == seat)
        var old = try #require(try JSONSerialization.jsonObject(with: saved) as? [String: Any])
        old["phase"] = nil
        old["running"] = ["message": UUID().uuidString, "root": UUID().uuidString, "started": true]
        #expect(try JSONDecoder().decode(BotSeat.self, from: JSONSerialization.data(withJSONObject: old)).phase == .idle)
    }

    @Test func changedAccessReachesAnOpenChat() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        f.transcripts(try #require(m.workspace.sessions[id]?.agentSessionId))
        try await answer(b, place, "ok")
        m.setBotAccess(.ask)
        bots.post("two", in: place)
        let command = f.terminal(id)?.launch.command ?? ""
        #expect(bots.seats(place).first?.session == id && command.contains("--resume"))
        #expect(!command.contains("--dangerously-skip-permissions") && command.contains("manual"))
        #expect(command.contains("Your instructions changed"))
        try await answer(b, place, "ok")
        // Another agent: a conversation of its own.
        var pi = b
        pi.agent = .pi
        try bots.save(pi, soul: "x")
        bots.post("three", in: place)
        #expect(bots.seats(place).first?.session != id)
    }

    @Test func aRestartedSessionEndsTheTurn() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.resumeAgain(try #require(m.workspace.sessions[id]), showing: LiveStatus())
        #expect(bots.seats(place).first?.running == nil)
        #expect(texts(place).last?.hasPrefix("Interrupted") == true)
    }

    @Test func reopenClosedSkipsBots() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        f.transcripts(try #require(m.workspace.sessions[id]?.agentSessionId))
        try await answer(b, place, "ok")
        m.close(id)
        #expect(!m.reopenLastClosed())
        m.forgetAllClosed()
        #expect(m.workspace.sessions[id] != nil)
    }

    @Test func aClosedSessionResumesWithTheNextMessage() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        try await answer(b, place, "ok")
        f.transcripts(try #require(m.workspace.sessions[id]?.agentSessionId))
        m.close(id)
        // Not among the closed sessions in the sidebar.
        #expect(m.workspace.closedSessions.contains { $0.id == id })
        #expect(m.workspace.recentlyClosed(perDevice: 10).records.isEmpty)
        bots.post("two", in: place)
        #expect(bots.seats(place).first?.session == id)
        let command = f.terminal(id)?.launch.command ?? ""
        #expect(command.contains("--resume") && command.contains("two"))
        // Closed under a running turn: said so, not stuck.
        m.close(id)
        #expect(bots.seats(place).first?.running == nil)
        #expect(texts(place).last == "Its session was closed.")
    }

    @Test func aTurnThatDiedWithCorralIsReported() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), place = BotPlace(room: b.id)
        bots.post("one", in: place)
        m.prepareForTermination()
        f.makeManager()
        m.start()
        #expect(bots.seats(place).first?.running == nil)
        #expect(texts(place).last?.hasPrefix("Interrupted when Corral quit") == true)
    }

    @Test func permissionPromptsShowAndCanBeAnswered() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout") { $0.access = .ask }, place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.launchReady(id)
        hook(id, "UserPromptSubmit")
        hook(id, "PermissionRequest")
        let seat = try #require(bots.seats(place).first)
        guard case .waiting(let old) = bots.work(seat) else { Issue.record("not waiting"); return }
        #expect(old.canAllow && old.text == "Bash\ncommand: ls")
        // Another one meanwhile: a click on the old one answers nothing, and which is on screen isn't known.
        hook(id, "PermissionRequest", text: "rm x")
        #expect(!bots.answer(seat, old, allow: true))
        guard case .waiting(let two) = bots.work(seat) else { Issue.record("not waiting"); return }
        #expect(!two.canAllow && !bots.answer(seat, two, allow: true) && f.terminal(id)?.bindings.contains("text:1") != true)
        m.apply(.userSubmitted, to: id)
        hook(id, "PermissionRequest", text: "pwd")
        guard case .waiting(let now) = bots.work(seat) else { Issue.record("not waiting"); return }
        #expect(bots.answer(seat, now, allow: true))
        #expect(f.terminal(id)?.bindings.last == "text:1")
        #expect(bots.work(try #require(bots.seats(place).first)) == .working)
    }

    @Test func askFirstDoesNotReachFullAccessUnasked() async throws {
        defer { f.cleanup() }
        let a = try bot("Ada") { $0.access = .ask }, b = try bot("Bob") { $0.access = .full }
        let c = BotChannel(name: "dev", members: [a.id, b.id], lead: a.id), place = BotPlace(room: c.id)
        bots.save(c)
        bots.post("look", in: place)
        try await answer(a, place, "@Bob run it")
        #expect(!bots.seats(place).contains { $0.bot == b.id && $0.running != nil })
        #expect(texts(place).last?.hasPrefix("Not passed on to @Bob") == true)
        // The other way round is fine, and so is the user's own word.
        bots.post("@Bob go on", in: place)
        try await answer(b, place, "@Ada check it")
        #expect(bots.seats(place).contains { $0.bot == a.id && $0.running != nil })
    }

    @Test func aStricterSpawnGateKeepsAskFirst() throws {
        defer { f.cleanup() }
        let b = try bot("Scout") { $0.access = .ask }, place = BotPlace(room: b.id)
        bots.post("one", in: place)
        let id = try #require(bots.seats(place).first?.session)
        m.setUnrestrictedSpawn(m.workspace.settings.unrestrictedSpawn == .off ? .ask : .off)
        m.setUnrestrictedSpawn(.off)
        #expect(m.workspace.sessions[id]?.extra?.contains("manual") == true)
    }

    @Test func deletingKeepsTheFiles() async throws {
        defer { f.cleanup() }
        let b = try bot("Scout"), other = try bot("Max")
        bots.save(BotChannel(name: "dev", members: [b.id, other.id], lead: b.id))
        bots.post("one", in: BotPlace(room: b.id))
        let id = try #require(bots.seats(BotPlace(room: b.id)).first?.session)
        #expect(bots.nameTaken("scout", except: nil) && !bots.nameTaken("scout", except: b.id) && bots.nameTaken("Everyone", except: nil))
        bots.delete(bot: b.id)
        #expect(m.live[id] == nil && bots.bots == [other])
        #expect(bots.channels.first?.members == [other.id] && bots.channels.first?.lead == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: bots.store.root.appendingPathComponent("removed").path).count == 3)
    }
}
