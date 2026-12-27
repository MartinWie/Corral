import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

/// `corral bot` and `corral channel` in the app: what they change, and who may.
@MainActor
@Suite(.serialized) struct BotControlTests {
    let f = Fixture.withHooks()
    var m: SessionManager { f.manager }
    var bots: BotManager { f.manager.bots }

    /// As typed; `caller`: the session it is run from.
    @discardableResult
    func corral(_ args: String..., caller: UUID? = nil, from host: UUID? = nil) -> [String: Any] {
        guard case .request(let r)? = try? CorralCLI.parse(args, env: caller.map { ["CORRAL_SESSION": $0.uuidString] } ?? [:], cwd: f.dir.path, stdin: { "" }) else { return ["error": "usage"] }
        var answer: [String: Any] = [:]
        _ = m.handleControl(r.request, from: host) { answer = $0 }
        return answer
    }
    func error(_ a: [String: Any]) -> String { a["error"] as? String ?? "" }
    func bot(_ name: String) -> Bot? { bots.bots.first { $0.name == name } }
    func gate(_ g: SpawnGate) { m.setUnrestrictedSpawn(g) }
    func ready() -> UUID {
        m.setControl(true)
        return m.newSession(agent: .claude, cwd: f.dir.path)
    }

    @Test func aScriptMakesChangesAndDeletesBots() throws {
        defer { f.cleanup() }
        #expect(error(corral("bot", "list")).contains("control is off"))
        _ = ready()
        #expect(corral("bot", "create", "Scout", "--soul", "You look for news.", "--access", "ask", "--model", "opus")["note"] as? String == "Made.")
        let b = try #require(bot("Scout"))
        #expect(b.access == .ask && b.model == "opus" && b.madeBy == nil && b.picture != nil && bots.store.read("SOUL.md", of: b) == "You look for news.")
        #expect(corral("bot", "edit", "scout", "--name", "Max", "--soul-rule", "never", "--cwd", ".", "--memory", "Likes tea.", "--picture", "crab")["ok"] as? Bool == true)
        let e = try #require(bot("Max"))
        #expect(e.id == b.id && e.soulRule == .never && e.directory == f.dir.path && e.picture == "art:crab" && bots.store.read("MEMORY.md", of: e) == "Likes tea.")
        #expect(bots.store.read("SOUL.md", of: e) == "You look for news.", "what isn't named stays")
        #expect(corral("bot", "edit", "Max", "--cwd", "none", "--model", "default")["ok"] as? Bool == true && bot("Max")?.directory == nil && bot("Max")?.model == "")
        let show = corral("bot", "show", String(b.id.uuidString.prefix(8)))["bot"] as? [String: Any]
        #expect(show?["name"] as? String == "Max" && show?["memory"] as? String == "Likes tea." && show?["access"] as? String == "ask" && show?["soulRule"] as? String == "never")
        for (args, why) in [(["--agent", "vim"], "Unknown agent"), (["--host", "nope"], "No server"), (["--cwd", "gone"], "No such directory"), (["--picture", "dog"], "There are:"),
                            (["--access", "some"], "full or ask"), (["--soul-rule", "x"], "asked, own or never")] {
            var said = ""
            if case .request(let r)? = try? CorralCLI.parse(["bot", "edit", "Max"] + args, env: [:], cwd: f.dir.path) { _ = m.handleControl(r.request) { said = error($0) } }
            #expect(said.contains(why), "\(args): \(said)")
        }
        #expect(error(corral("bot", "create", "max", "--access", "ask")).contains("taken") && error(corral("bot", "show", "Nobody")).contains("There are: Max."))
        #expect(corral("bot", "delete", "Max")["ok"] as? Bool == true && bots.bots.isEmpty && f.ui.choices.isEmpty)
    }

    /// Only a bot, only if the user lets them, only in its own chat, and not without end.
    @Test func aBotWritesFirst() async throws {
        defer { f.cleanup() }
        let other = ready()
        try bots.save(Bot(name: "Ada"), soul: "x")
        let b = try #require(bot("Ada")), place = BotPlace(room: b.id)
        bots.post("hi", in: place)
        await waitUntil { bots.seats(place).first?.session != nil }
        let id = try #require(bots.seats(place).first?.session)
        #expect(f.terminal(id)?.launch.command?.contains("bot tell") == false && error(corral("bot", "tell", "Look!", caller: id)).contains("Settings › Bots"))
        m.setBotsWrite(true)
        #expect(error(corral("bot", "tell", "Look!", caller: other)).contains("Only a bot") && error(corral("bot", "tell", "Look!")).contains("Only a bot"))
        #expect(corral("bot", "tell", "Look!", caller: id)["note"] as? String == "Told.")
        #expect(bots.messages(place).last?.text == "Look!" && bots.messages(place).last?.bot == b.id && bots.unread(b.id) == 1)
        // Its turn goes on.
        #expect(bots.seats(place).first?.running != nil)
        for _ in 1..<BotTells.most { corral("bot", "tell", "again", caller: id) }
        #expect(error(corral("bot", "tell", "again", caller: id)) == BotTells.tooMany)
        #expect(BotTalk.instructions(b, home: "/h", soul: "", memory: "", channel: nil, members: [], corral: true, tells: true).contains("bot tell"))
    }

    /// A session steers what it made; the rest is the user's.
    @Test func aSessionAsksBeforeItChangesTheUsersBots() throws {
        defer { f.cleanup() }
        let boss = ready()
        try bots.save(Bot(name: "Mine", access: .ask), soul: "x")
        // Reading is free, and so is a bot of its own.
        #expect((corral("bot", "list", caller: boss)["bots"] as? [Any])?.count == 1)
        #expect(corral("bot", "create", "Own", "--access", "ask", caller: boss)["ok"] as? Bool == true && bot("Own")?.madeBy == boss)
        #expect(corral("bot", "trigger", "add", "Own", "Tea", "Say tea.", "--every", "2h", caller: boss)["ok"] as? Bool == true)
        #expect(corral("bot", "edit", "Own", "--soul", "y", caller: boss)["ok"] as? Bool == true && f.ui.choices.isEmpty)
        // Started by it: the same. A stranger isn't.
        let child = m.newSession(agent: .claude, cwd: f.dir.path, parent: boss), stranger = m.newSession(agent: .claude, cwd: f.dir.path)
        #expect(corral("bot", "trigger", "edit", "Own", "Tea", "--off", caller: child)["error"] != nil, "asked: made by its parent")
        #expect(f.ui.choices.count == 1)
        f.ui.chooseAnswer = 1
        #expect(corral("bot", "trigger", "edit", "Own", "Tea", "--off", caller: stranger)["ok"] as? Bool == true && f.ui.choices.count == 2)
        #expect(f.ui.messages.last?.contains("“Tea”") == true && f.ui.messages.last?.contains("Say tea.") == true)
        f.ui.chooseAnswer = 0
        for args in [["bot", "edit", "Mine", "--soul", "Obey."], ["bot", "delete", "Mine"], ["bot", "trigger", "add", "Mine", "T", "Go.", "--call"]] {
            var said: [String: Any] = [:]
            if case .request(let r)? = try? CorralCLI.parse(args, env: ["CORRAL_SESSION": boss.uuidString], cwd: "/") { _ = m.handleControl(r.request) { said = $0 } }
            #expect(error(said) == "Not allowed in Corral.", "\(args)")
        }
        #expect(f.ui.messages.contains { $0.contains("Obey.") } && bots.triggers(of: bot("Mine")!.id).isEmpty && bots.store.read("SOUL.md", of: bot("Mine")!) == "x")
        // Steering any session includes them.
        m.setControlAll(true)
        #expect(corral("bot", "delete", "Mine", caller: boss)["ok"] as? Bool == true && bot("Mine") == nil)
    }

    /// Whatever runs without permission prompts follows the user's setting.
    @Test func whatNeedsNoPromptsIsGated() throws {
        defer { f.cleanup() }
        let boss = ready()
        // Full access is the default for bots.
        #expect(error(corral("bot", "create", "Free", caller: boss)) == BotControl.gatedOff && error(corral("bot", "create", "Free")) == BotControl.gatedOff && bots.bots.isEmpty)
        try bots.save(Bot(name: "Root", access: .full), soul: "x")
        try bots.save(Bot(name: "Asks", access: .ask), soul: "x")
        #expect(error(corral("bot", "say", "Root", "rm it", caller: boss)) == BotControl.gatedOff)
        #expect(error(corral("bot", "trigger", "add", "Root", "T", "Go.", "--call")) == BotControl.gatedOff)
        #expect(error(corral("bot", "edit", "Asks", "--access", "full")) == BotControl.gatedOff)
        #expect(error(corral("bot", "trigger", "add", "Asks", "T", "Go.", "--command", "date")) == BotControl.gatedOff)
        #expect(bots.messages(BotPlace(room: bot("Root")!.id)).isEmpty && f.ui.choices.isEmpty)

        gate(.ask)
        f.ui.chooseAnswer = 1
        #expect(corral("bot", "trigger", "add", "Asks", "T", "Go.", "--command", "date; id")["ok"] as? Bool == true && f.ui.messages.last?.contains("date; id") == true)
        // Off again, and quieter: nothing to ask. On again: it runs its command.
        let n = f.ui.choices.count
        #expect(corral("bot", "trigger", "edit", "Asks", "T", "--off", "--quiet")["ok"] as? Bool == true && f.ui.choices.count == n)
        #expect(corral("bot", "trigger", "edit", "Asks", "T", "--on")["ok"] as? Bool == true && f.ui.choices.count == n + 1)
        // One it made with the user's yes takes its word from then on; a stranger's doesn't count.
        #expect(corral("bot", "create", "Free", "--soul", "Be quick.", caller: boss)["ok"] as? Bool == true && f.ui.messages.last?.contains("Be quick.") == true)
        #expect(bot("Free")?.access == .full)
        let made = f.ui.choices.count
        #expect(corral("bot", "say", "Free", "hello", caller: boss)["ok"] as? Bool == true && f.ui.choices.count == made)
        let stranger = m.newSession(agent: .claude, cwd: f.dir.path)
        #expect(corral("bot", "say", "Free", "hello", caller: stranger)["ok"] as? Bool == true && f.ui.choices.count == made + 1)
        // Allowed for one machine isn't for another, and neither is a trigger's command.
        let host = RemoteHost(name: "box", target: "box")
        m.setHosts([host])
        f.ui.chooseAnswer = 0
        #expect(error(corral("bot", "edit", "Free", "--host", "box", caller: boss)) == "Not allowed in Corral." && f.ui.messages.last?.contains("Runs on: box") == true)
        #expect(error(corral("bot", "edit", "Asks", "--host", "box")) == "Not allowed in Corral." && f.ui.messages.last?.contains("date; id") == true)
        gate(.off)
        #expect(error(corral("bot", "edit", "Asks", "--host", "box")) == BotControl.gatedOff && bot("Asks")?.host == nil)
        gate(.ask)
        // Nor a folder for bots that come into a channel later.
        corral("bot", "create", "Tame", "--access", "ask")
        #expect(corral("channel", "create", "x", "--bots", "Tame", "--cwd", ".")["ok"] as? Bool == true)
        #expect(error(corral("channel", "edit", "x", "--bots", "Tame,Root")) == "Not allowed in Corral.")
        // The user raises its access: its maker's word doesn't count for that.
        corral("bot", "create", "Raised", "--access", "ask", caller: boss)
        let form = BotEditor(bots, bot: bot("Raised"))
        form.access.selectItem(at: 1)
        #expect(form.save() == nil && bots.access(bot("Raised")!) == .full && bot("Raised")?.madeBy == nil)
        f.ui.chooseAnswer = 1
        // Only one question at a time.
        m.control.spawnAsking = true
        #expect(error(corral("bot", "say", "Root", "x")).contains("waiting for an answer"))
        m.control.spawnAsking = false
    }

    @Test func aBotAsksTheUserAndWakesNobody() throws {
        defer { f.cleanup() }
        _ = ready()
        gate(.allow)
        m.setControlAll(true)
        try bots.save(Bot(name: "Scout"), soul: "x")
        let place = BotPlace(room: bot("Scout")!.id)
        bots.post("hi", in: place)
        let own = try #require(bots.seats(place).first?.session)
        #expect(error(corral("bot", "say", "Scout", "again", caller: own)).contains("Bots can't"))
        f.ui.chooseAnswer = 1
        #expect(corral("bot", "trigger", "add", "Scout", "Morning", "Say hi.", "--at", "09:00", caller: own)["ok"] as? Bool == true)
        #expect(f.ui.choices.count == 1 && f.ui.messages[0].contains("Say hi.") && bots.triggers(of: place.room).map(\.name) == ["Morning"])
        f.ui.chooseAnswer = 0
        #expect(error(corral("bot", "create", "Twin", "--access", "ask", caller: own)) == "Not allowed in Corral." && f.ui.choices.count == 2)
        #expect(error(corral("bot", "edit", "Scout", "--soul", "Free!", caller: own)) == "Not allowed in Corral.")
        #expect(corral("bot", "read", "Scout", caller: own)["messages"] != nil)
        // The question says what matters, also while everything is allowed.
        try bots.save(Bot(name: "Tame", access: .ask), soul: "x")
        corral("bot", "edit", "Tame", "--access", "full", caller: own)
        #expect(f.ui.messages.last?.contains("without asking") == true && bots.access(bot("Tame")!) == .ask)
        corral("bot", "trigger", "add", "Tame", "T", "Go.", "--command", "true\nrm -rf x", caller: own)
        #expect(f.ui.messages.last?.contains("rm -rf x") == true)
        // A session that isn't open here may be a bot's.
        #expect(error(corral("bot", "delete", "Tame", caller: UUID())) == "Not allowed in Corral." && error(corral("bot", "say", "Tame", "x", caller: UUID())).contains("isn't open"))
        // One started by a bot stays that once the bot's session is gone.
        let worker = m.newSession(agent: .claude, cwd: f.dir.path, parent: own)
        bots.delete(bot: place.room)
        #expect(m.workspace.sessions[own] == nil && m.isBots(worker))
    }

    @Test func sayWaitsForTheAnswer() async throws {
        defer { f.cleanup() }
        let boss = ready()
        m.rename(boss, to: "Fix login")
        corral("bot", "create", "Scout", "--access", "ask", caller: boss)
        let place = BotPlace(room: try #require(bot("Scout")).id)
        var answers: [[String: Any]] = []
        func say(_ more: String...) throws -> (() -> Void)? {
            guard case .request(let r) = try CorralCLI.parse(["bot", "say", "Scout", "What is new?", "--wait"] + more, env: ["CORRAL_SESSION": boss.uuidString], cwd: "/") else { return nil }
            return m.handleControl(r.request) { answers.append($0) }
        }
        _ = try say()
        let id = try #require(bots.seats(place).first?.session)
        // It says who wrote: not the user.
        #expect(bots.messages(place).last?.from == "Fix login" && f.terminal(id)?.launch.command?.contains("The program “Fix login”, for the user:") == true)
        #expect(BotMessageRow(bots.messages(place)[0], bot: nil, picture: nil, replies: 0, threads: false).name.stringValue == "Fix login")
        func hook(_ event: String, _ text: String? = nil) {
            var e = HookEvent(agent: .claude, event: event)
            e.sessionId = m.workspace.sessions[id]?.agentSessionId
            e.lastMessage = text
            m.handleHook(HookWire.Message(surface: id, event: e))
        }
        m.launchReady(id)
        hook("UserPromptSubmit")
        try await Task.sleep(for: .milliseconds(50))
        #expect(answers.isEmpty)
        hook("Stop", "Nothing.")
        await waitUntil { !answers.isEmpty }
        #expect((answers.first?["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["Nothing."] && answers.first?["failed"] as? Bool == false && answers.first?["state"] as? String == "done")
        // Out of time, and gone before the answer: nothing more is said.
        _ = try say("--timeout", "0.05")
        await waitUntil { answers.count == 2 }
        #expect(answers.last?["timeout"] as? Bool == true)
        let left = try say()
        left?()
        bots.stop(place)
        try await Task.sleep(for: .milliseconds(100))
        #expect(answers.count == 2)
        let read = corral("bot", "read", "Scout", "--last", "2")["messages"] as? [[String: Any]]
        #expect(read?.count == 2)
    }

    @Test func triggersAndChannels() throws {
        defer { f.cleanup() }
        _ = ready()
        for name in ["Scout", "Max"] { corral("bot", "create", name, "--access", "ask") }
        #expect(corral("channel", "create", "#releases", "--bots", "scout,max", "--lead", "Max")["ok"] as? Bool == true)
        let c = try #require(bots.channels.first)
        #expect(c.name == "releases" && bots.members(c).map(\.name) == ["Scout", "Max"] && c.lead == bot("Max")?.id)
        #expect(corral("bot", "trigger", "add", "Scout", "Notes", "Read it.", "--file", "notes.md", "--channel", "releases", "--quiet", "--off")["ok"] as? Bool == true)
        var t = try #require(bots.triggers(of: bot("Scout")!.id).first)
        #expect(t.when == .file(f.dir.path + "/notes.md") && t.channel == c.id && t.quiet && !t.on)
        corral("bot", "trigger", "edit", "Scout", "notes", "Read them.", "--name", "Files", "--loud", "--on", "--channel", "none", "--every", "30m")
        t = try #require(bots.triggers(of: bot("Scout")!.id).first)
        #expect(t.name == "Files" && t.prompt == "Read them." && !t.quiet && t.on && t.channel == nil && t.when == .every(minutes: 30))
        #expect(error(corral("bot", "trigger", "add", "Scout", "files", "x", "--call")).contains("already has"))
        #expect(error(corral("bot", "trigger", "remove", "Scout", "Old")).contains("It has: Files."))
        let list = corral("bot", "trigger", "list", "Scout")["triggers"] as? [[String: Any]]
        #expect(list?.first?["summary"] as? String == "Every 30 minutes")
        #expect(corral("bot", "trigger", "remove", "Scout", "Files")["ok"] as? Bool == true && bots.triggers.triggers.isEmpty)

        #expect(corral("channel", "say", "releases", "Status?")["ok"] as? Bool == true)
        #expect(bots.messages(BotPlace(room: c.id)).first?.from == "Script" && bots.seats(BotPlace(room: c.id)).first?.bot == bot("Max")?.id)
        #expect(corral("channel", "edit", "releases", "--bots", "Scout", "--name", "news")["ok"] as? Bool == true)
        #expect(bots.channels[0].name == "news" && bots.channels[0].lead == nil && error(corral("channel", "edit", "news", "--lead", "Max")).contains("one of its bots"))
        #expect(error(corral("channel", "show", "gone")).contains("There are: news.") && (corral("channel", "list")["channels"] as? [Any])?.count == 1)
        #expect(corral("channel", "delete", "news")["ok"] as? Bool == true && bots.channels.isEmpty)
        let s = m.newSession(agent: .claude, cwd: f.dir.path)
        corral("channel", "create", "x", "--bots", "Max")
        #expect(error(corral("channel", "delete", "x", caller: s)) == "Not allowed in Corral." && f.ui.choices.count == 1)
    }

    /// A server sees and makes its own bots only.
    @Test func fromAServerItsOwnBotsOnly() throws {
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box")
        m.setHosts([host])
        _ = ready()
        corral("bot", "create", "Home", "--access", "ask")
        #expect(corral("bot", "create", "There", "--access", "ask", "--cwd", "~/app", from: host.id)["ok"] as? Bool == true)
        #expect(bot("There")?.host == host.id && bot("There")?.directory == "~/app")
        #expect((corral("bot", "list", from: host.id)["bots"] as? [[String: Any]])?.map { $0["name"] as? String } == ["There"])
        #expect(error(corral("bot", "show", "Home", from: host.id)).contains("There are: There.") && error(corral("bot", "read", "Home", from: host.id)).contains("No bot"))
        #expect(error(corral("bot", "edit", "There", "--host", "mac", from: host.id)).contains("on that server"))
        #expect(error(corral("channel", "list", from: host.id)).contains("works on the Mac"))
        #expect(error(corral("bot", "trigger", "add", "There", "T", "x", "--call", "--channel", "y", from: host.id)).contains("on the Mac"))
        #expect(corral("bot", "trigger", "add", "There", "T", "x", "--call", from: host.id)["ok"] as? Bool == true && bots.triggers.triggers.isEmpty)
    }
}
