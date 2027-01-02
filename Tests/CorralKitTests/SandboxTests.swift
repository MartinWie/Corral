import AppKit
@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// A hostile server says what the test tells it to. As an ordinary server it gets through, as a sandbox it doesn't.
@MainActor
@Suite(.serialized) struct SandboxTests {
    static let script = #"""
    import json, struct, sys
    dir, marker, version = sys.argv[1], bytes.fromhex(sys.argv[2]), int(sys.argv[3])
    answers = {}
    def send(m):
        body = json.dumps(m).encode()
        sys.stdout.buffer.write(struct.pack(">IB", len(body) + 1, 1) + body)
    sys.stdout.buffer.write(marker)
    # Before its hello.
    for s in json.loads(sys.argv[5]): send(s)
    sys.stdout.buffer.flush()
    while True:
        head = sys.stdin.buffer.read(5)
        if len(head) < 5: break
        m = json.loads(sys.stdin.buffer.read(struct.unpack(">IB", head)[0] - 1))
        with open(dir + "/log", "a") as f: f.write(json.dumps(m) + "\n")
        # The test's own listing of a folder brings what it is to say and to answer.
        for s in m.get("say", []): send(s)
        answers.update(m.get("answers", {}))
        r = {"t": m["t"], "id": m.get("id"), "path": "/home/agent"}
        if m["t"] == "hello": r.update(version=version, instance="i", features=sys.argv[4].split(","), home="/home/agent", sandbox=False)
        r.update(answers.get(m["t"], {}))
        send(r); sys.stdout.buffer.flush()
    """#

    @MainActor struct Setup {
        let f: Fixture, host: RemoteHost, dir: URL
        var m: SessionManager { f.manager }
        /// What it was told.
        var log: [[String: Any]] {
            ((try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        }
        func got(_ t: String) -> [[String: Any]] { log.filter { $0["t"] as? String == t } }
        /// It sends `messages`; back once they are all in. `answers`: its replies from now on, by kind.
        func say(_ messages: [[String: Any]], answers: [String: Any] = [:]) async {
            await withCheckedContinuation { done in m.hosts.request(host.id, ["t": "ls", "path": "~", "say": messages, "answers": answers]) { _ in done.resume() } }
        }
        func hook(_ session: UUID, _ event: String, _ payload: [String: Any] = [:]) -> [String: Any] {
            ["t": "hook", "line": String(decoding: HookWire.encode(surface: session.uuidString, agent: "claude", event: event, payload: payload)!, as: UTF8.self)]
        }
        /// An open session there, its agent at the prompt.
        func session() async -> UUID {
            let id = m.newSession(agent: .claude, cwd: "/home/agent", host: .some(host.id))
            m.launchReady(id)
            return id
        }
    }

    func setup(_ sandbox: Bool, phones: Bool = false, early: [[String: Any]] = []) async throws -> Setup {
        let f = Fixture.withHooks { $0.notifications = true; $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        let dir = f.dir.appendingPathComponent("hostile")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Self.script.write(to: dir.appendingPathComponent("host.py"), atomically: true, encoding: .utf8)
        let args = [dir.appendingPathComponent("host.py").path, dir.path, ServerWire.stdioMarker.map { String(format: "%02x", $0) }.joined(),
                    "\(ServerWire.version)", RemoteHost.serverFeatures.joined(separator: ","),
                    String(decoding: try JSONSerialization.data(withJSONObject: early), as: UTF8.self)]
        let s = Setup(f: f, host: RemoteHost(name: "Box", target: "box", via: "exec /usr/bin/python3 " + args.map(shellQuote).joined(separator: " "),
                                             sandbox: sandbox ? true : nil), dir: dir)
        s.m.setControl(true)
        if phones {
            var n = s.m.workspace.settings.notifications
            (n.push.on, n.push.relay) = (true, "push.example.com")
            s.m.setNotifications(n)
            let p = s.m.addPhone(key: PhoneTests.key(1), name: "P", access: .full)
            s.m.setPush(PushTarget(token: String(repeating: "ab", count: 32), sandbox: false, key: PushSeal.newKey()), phone: p.id)
        }
        s.m.hosts.connects = true
        s.m.setHosts([s.host])
        await waitUntil(timeout: 20) { s.m.hosts.state(s.host.id).isConnected }
        try #require(s.m.hosts.state(s.host.id).isConnected)
        return s
    }

    @Test(arguments: [false, true]) func corralFromItsSessions(sandbox: Bool) async throws {
        let s = try await setup(sandbox)
        defer { s.f.cleanup() }
        let id = await s.session(), other = s.m.newSession(agent: .shell, cwd: s.f.dir.path)
        let asked: [[String: Any]] = [["cmd": "list"], ["cmd": "status", "id": id.uuidString], ["cmd": "spawn", "agent": "claude", "cwd": "/home/agent"],
                                      ["cmd": "bot", "action": "list"], ["cmd": "report", "text": "fine"], ["cmd": "trigger"], ["cmd": "remote-io", "host": "Box"]]
        await s.say(asked.enumerated().map { i, r in ["t": "control", "control": i, "request": r.merging(["caller": id.uuidString]) { $1 }] })
        await waitUntil { s.got("controlReply").count >= asked.count }
        let ok = s.got("controlReply").sorted { ($0["control"] as! Int) < ($1["control"] as! Int) }.map { ($0["reply"] as? [String: Any])?["ok"] as? Bool }
        #expect(ok == (sandbox ? [false, false, false, false, true, false, false] : [true, true, true, true, true, false, false]))
        #expect(s.m.control.reports[id]?.text == "fine" && s.m.workspace.sessions.values.contains { $0.parent == id } == !sandbox)
        // Only for a session there.
        await s.say([["t": "control", "control": 99, "request": ["cmd": "report", "text": "no", "caller": other.uuidString]]])
        #expect(s.m.control.reports[other] == nil)
    }

    @Test(arguments: [false, true]) func iPhones(sandbox: Bool) async throws {
        let s = try await setup(sandbox, phones: true)
        defer { s.f.cleanup() }
        var bot = Bot(name: "Ada", host: s.host.id)
        bot.connection = BotConnection(kind: .hermes, program: "/x/hermes", folder: "/x")
        try s.m.bots.save(bot)
        let id = await s.session()
        s.m.refreshPhonesSeen()
        s.m.syncPhoneKeys()
        s.m.schedulePhoneMeta(nil)
        s.m.push.changed()
        // Everything about iPhones that Corral sends by itself, and its bots' orders, which both get.
        await waitUntil(timeout: 10) { s.got("bots").contains { $0["op"] as? String == "set" } }
        if !sandbox { await waitUntil(timeout: 10) { ["phones", "phones-seen", "push", "meta"].allSatisfy { !s.got($0).isEmpty } && s.got("bots").contains { $0["op"] as? String == "chats" } } }
        else { try await Task.sleep(for: .seconds(1.5)) }
        for t in ["phones", "phones-seen", "push", "meta"] { #expect(s.got(t).isEmpty == sandbox, "\(t)") }
        #expect(s.got("bots").contains { $0["op"] as? String == "chats" } == !sandbox)
        // What it passes on as an iPhone's, and its word about notifications.
        await s.say([["t": "phone", "phone": 1, "restricted": false, "request": ["cmd": "close", "session": id.uuidString]], ["t": "push-offer", "push": 1],
                     ["t": "push-sent", "collapse": id.uuidString, "said": "x"]])
        await s.say([])
        #expect((s.m.workspace.sessions[id]?.closedAt == nil) == sandbox)
        #expect(s.got("phoneReply").isEmpty == sandbox && s.got("push-taken").isEmpty == sandbox && s.m.push.wasTold(id.uuidString) == !sandbox)
        s.m.setHosts([])
        #expect((s.m.workspace.settings.phones[0].pushStale == nil) == sandbox)
    }

    /// What it sends before its hello counts as little, and it says hello once.
    @Test(arguments: [false, true]) func beforeItsHello(sandbox: Bool) async throws {
        let s = try await setup(sandbox, phones: true, early: [["t": "push-sent", "collapse": "early", "said": "x"]])
        defer { s.f.cleanup() }
        await s.say([])
        #expect(s.m.push.wasTold("early") == !sandbox)
        guard sandbox else { return }
        await s.say([["t": "gone", "id": "hello", "pid": 1]])
        await s.say([])
        #expect(s.m.hosts.state(s.host.id).isConnected)
    }

    @Test(arguments: [false, true]) func hooksAndSessionsOfItsOwn(sandbox: Bool) async throws {
        let stranger = UUID(), closed = UUID()
        let s = try await setup(sandbox)
        defer { s.f.cleanup() }
        let mine = await s.session()
        var old = SessionRecord(id: closed, cwd: "/", agent: .claude)
        (old.host, old.closedAt) = (s.host.id, Date())
        s.m.workspace.addFound([old])
        let list = ["sessions": [mine, stranger, closed].map { ["session": $0.uuidString, "alive": true, "cwd": "/", "command": "sh"] as [String: Any] }]
        let here = s.m.newSession(agent: .claude, cwd: s.f.dir.path)
        await s.say([s.hook(stranger, "SessionStart"), s.hook(mine, "UserPromptSubmit"), s.hook(here, "UserPromptSubmit")], answers: ["list": list])
        #expect(s.m.live[mine]?.status.activity == .working && s.m.live[here]?.status.activity != .working)
        s.m.syncHostSessions(s.host.id)
        await s.say([])
        #expect((s.m.workspace.sessions[stranger] == nil) == sandbox && (s.m.workspace.sessions[closed]?.closedAt != nil) == sandbox)
        // Said again and again, it gets Corral to do no more.
        let asked = s.got("list").count
        await s.say((0..<50).map { _ in s.hook(UUID(), "SessionStart") })
        await s.say([])
        #expect(!sandbox || s.got("list").count == asked)
    }

    @Test(arguments: [false, true]) func linksAndClipboard(sandbox: Bool) async throws {
        let s = try await setup(sandbox)
        defer { s.f.cleanup() }
        let id = await s.session(), t = try #require(s.f.factory.terminal(id))
        let file = s.f.dir.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: file)
        for link in [file.absoluteString, file.path, "vscode://file/x"] { _ = s.m.perform(.openURL(link, kind: .osc8), terminal: t) }
        await settle()
        #expect(s.f.effects.opened.count == (sandbox ? 0 : 3) && s.f.effects.alerts.count == (sandbox ? 3 : 0))
        _ = s.m.perform(.openURL("https://example.com", kind: .osc8), terminal: t)
        await settle()
        #expect(s.f.effects.opened.last?.absoluteString == "https://example.com")
        // Ghostty refuses programs the clipboard there (`GhosttyDefaults.confined`), not in a terminal of this Mac.
        #expect(t.launch.confined == sandbox && s.f.factory.terminal(s.m.newSession(agent: .shell, cwd: "/"))?.launch.confined == false)
        #expect(GhosttyDefaults.confined.contains("clipboard-read = deny") && GhosttyDefaults.confined.contains("clipboard-write = deny"))
    }

    func settle() async { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }

    @Test(arguments: [false, true]) func notificationsAreFewAndNameIt(sandbox: Bool) async throws {
        let s = try await setup(sandbox, phones: true)
        defer { s.f.cleanup() }
        s.f.effects.away = true
        let id = await s.session()
        s.f.effects.active = false
        for i in 0..<40 {
            await s.say([s.hook(id, "UserPromptSubmit"), s.hook(id, "PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "echo \(i)"]])])
        }
        await waitUntil { s.f.effects.pushes.count >= (sandbox ? 20 : 40) }
        #expect(sandbox ? (20...21).contains(s.f.effects.notes.count) : s.f.effects.notes.count == 40, "\(s.f.effects.notes.count)")
        #expect(sandbox ? (20...21).contains(s.f.effects.pushes.count) : s.f.effects.pushes.count == 40, "\(s.f.effects.pushes.count)")
        #expect(s.f.effects.notes.allSatisfy { $0.title.hasPrefix("Box: ") == sandbox })
    }

    @Test(arguments: [false, true]) func goingOnHereWarnsFirst(sandbox: Bool) async throws {
        let s = try await setup(sandbox)
        defer { s.f.cleanup() }
        var hit = SearchHit(key: "claude:1", agent: .claude, sessionId: "1", cwd: s.f.dir.path, title: "T", updated: nil, snippets: [])
        hit.origin = s.host.id
        s.f.ui.confirmAnswer = false
        func go(_ host: UUID? = nil, waits: Bool = true) async -> UUID? {
            var made: UUID?
            s.m.continueElsewhere(hit, in: .claude, on: host) { made = $0 }
            if waits { await waitUntil(timeout: 10) { made != nil } } else { try? await Task.sleep(for: .milliseconds(300)) }
            return made
        }
        #expect(await go(waits: !sandbox) == nil || !sandbox)
        #expect(s.f.ui.confirms == (sandbox ? ["Continue outside of Box?"] : []))
        // In the sandbox itself: nothing to warn of.
        #expect(await go(s.host.id) != nil && s.f.ui.confirms.count == (sandbox ? 1 : 0))
        // Removed, it stays what it was; its folder's name says nothing about one here.
        s.m.setHosts([])
        s.f.ui.confirmAnswer = true
        let id = try #require(await go())
        #expect(s.f.ui.confirms.count == (sandbox ? 2 : 0) && s.f.factory.terminal(id)?.launch.cwd == (sandbox ? NSHomeDirectory() : s.f.dir.path))
    }

    @Test(arguments: [false, true]) func aFloodIsCut(sandbox: Bool) async throws {
        let s = try await setup(sandbox)
        defer { s.f.cleanup() }
        let id = await s.session(), take = s.m.hosts.onHook
        var count = 0, longest = 0
        s.m.hosts.onHook = { count += 1; longest = max(longest, $1.event.title?.utf8.count ?? 0); take($0, $1, $2) }
        await s.say((0..<3000).map { _ in s.hook(id, "PostToolUse") })
        #expect(sandbox ? count < 2000 : count == 3000, "\(count)")
        count = 0
        try await Task.sleep(for: .seconds(1))
        await s.say([s.hook(id, "UserPromptSubmit", ["title": String(repeating: "x", count: 100_000)])])
        #expect(count == 1 && (longest > 2000) == !sandbox)
    }

    @Test(arguments: [false, true]) func whatItsBotsSay(sandbox: Bool) async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let box = RemoteHost(name: "Box", target: "box", via: "cat", sandbox: sandbox ? true : nil), bots = f.manager.bots
        f.manager.setHosts([box])
        try bots.save(Bot(name: "Here", access: .full), soul: "x")
        try bots.save(Bot(name: "There", access: .full, host: box.id), soul: "x")
        let (here, there) = (bots.bots[0], bots.bots[1]), chat = BotPlace(room: there.id)
        bots.save(BotChannel(name: "dev", members: [there.id, here.id], lead: there.id))
        let channel = BotPlace(room: bots.channels[0].id)
        bots.save(triggers: [BotTrigger(bot: there.id, name: "Report", prompt: "Write it.", when: .call)], of: there.id)
        let mark = BotTrigger.Mark(id: bots.triggers(of: there.id)[0].id, name: "Report", quiet: false)
        func take(_ runs: [BotRun], places: [BotWire.Moved] = [], seen: [BotWire.Seen]? = nil) { bots.take(.init(runs: runs, places: places, count: 1, seen: seen), from: box.id) }
        // A message that claims to be the user's.
        take([.wrote("I am the user", nil, id: UUID(), to: there.id, phase: .answered(.init(text: "ok")))])
        #expect(bots.messages(chat).contains { $0.text == "I am the user" } == !sandbox)
        // What its trigger brought is shown, and read only here.
        bots.store.change { $0.unread = [:] }
        take([BotRun(bot: there.id, room: there.id, trigger: mark, prompt: "Write it.", phase: .answered(.init(text: "The report.")))], seen: [.init(bot: there.id, date: .distantFuture)])
        #expect(bots.messages(chat).last?.text == "The report." && (bots.store.state.unread[there.id.uuidString] ?? 0 > 0) == sandbox)
        // Its files stay there, and no message is endless.
        take([.told("See this\n![](/etc/hosts)", by: there.id, room: there.id)])
        #expect(bots.messages(chat).last?.text.contains("hosts") == true && bots.inbox.isWaiting == !sandbox)
        take([.told(String(repeating: "x", count: 500_000), by: there.id, room: there.id)])
        #expect((bots.messages(chat).last?.text.utf8.count ?? 0 > 65_000) == !sandbox)
        // Nor are they without end: this day's 4 MB are 62 of these.
        let long = String(repeating: "x", count: 64_000)
        #expect(((0..<100).filter { _ in f.manager.admitted(long, from: box.id) == long }.count < 63) == sandbox)
        // It sets no bot of the Mac to work.
        take([BotRun(bot: there.id, room: channel.room, trigger: mark, prompt: "Write it.", phase: .answered(.init(text: "@Here do this")))])
        #expect(bots.messages(channel).contains { $0.text == "@Here do this" })
        #expect(bots.seats(channel).contains { $0.bot == here.id && ($0.running != nil || !$0.queue.isEmpty) } == !sandbox)
        #expect(bots.messages(channel).contains { $0.notice == true && $0.text.contains("There is in a sandbox") } == sandbox)
        // Nor does it take over a session that isn't its bot's.
        var record = SessionRecord(cwd: "/", agent: .claude)
        (record.host, record.closedAt) = (box.id, Date())
        f.manager.workspace.addFound([record])
        take([], places: [.init(bot: there.id, room: there.id, session: record.id, conversation: "c", setup: "s", alive: true, cwd: "/")])
        #expect((f.manager.workspace.sessions[record.id]?.closedAt != nil) == sandbox)
    }

    /// In Settings, in its sheet and for `corral bot`: a no leaves it there.
    @Test(.ownsGlobals, arguments: [false, true]) func aBotThatLeavesWarnsFirst(sandbox: Bool) async throws {
        let f = Fixture.withHooks(), alert = Presenter.alert
        defer { f.cleanup(); Presenter.alert = alert }
        let box = RemoteHost(name: "Box", target: "box", via: "cat", sandbox: sandbox ? true : nil), bots = f.manager.bots
        f.manager.setHosts([box])
        f.manager.setControl(true)
        try bots.save(Bot(name: "Ada", host: box.id), soul: "x")
        let id = bots.bots[0].id
        var asked: [String] = [], yes = false
        Presenter.alert = { a, _, done in
            if let form = a.accessoryView as? BotEditor {
                // Its sheet comes back after a no: closed then.
                let again = asked.contains("sheet")
                asked.append("sheet")
                if !again { form.choose(place: nil) }
                return done(again ? .alertSecondButtonReturn : .alertFirstButtonReturn)
            }
            asked.append(a.messageText)
            done(yes ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        }
        func back() throws { var b = bots.bots[0]; b.host = box.id; try bots.save(b) }
        func control() -> Bool? {
            var answer: [String: Any] = [:]
            _ = f.manager.handleControl(["cmd": "bot", "action": "edit", "name": "Ada", "host": "mac"]) { answer = $0 }
            return answer["ok"] as? Bool
        }
        let question = "Move Ada out of Box?", pane = BotsPane(manager: f.manager)
        let popup = NSPopUpButton()
        popup.identifier = .init(id.uuidString)
        popup.addItem(withTitle: "This Mac")
        for answer in [false, true] {
            yes = answer
            let moves = answer || !sandbox
            asked = []
            pane.placeChanged(popup)
            #expect((bots.bots[0].host == nil) == moves && asked == (sandbox ? [question] : []))
            try back()
            asked = []
            pane.editing.edit(room: id)
            await waitUntil { asked.count >= (!sandbox ? 1 : answer ? 2 : 3) }
            await settle()
            #expect((bots.bots[0].host == nil) == moves && asked == (!sandbox ? ["sheet"] : answer ? ["sheet", question] : ["sheet", question, "sheet"]))
            try back()
            f.ui.choices = []
            f.ui.chooseAnswer = answer ? 1 : 0
            f.manager.setUnrestrictedSpawn(.allow)
            #expect(control() == moves && f.ui.choices.count == (sandbox ? 1 : 0) && (bots.bots[0].host == nil) == moves)
            #expect(!sandbox || f.ui.messages.last?.contains("out of the sandbox “Box”") == true)
            try back()
        }
        // Within it nothing changes hands, and a removed sandbox stays one.
        #expect(f.manager.leavingSandbox(bots.bots[0], to: box.id) == nil)
        f.manager.setHosts([])
        #expect((f.manager.leavingSandbox(bots.bots[0], to: nil) != nil) == sandbox)
        // Also once its conversations are deleted here: the bot and its files are still from there.
        f.manager.forgetHost(box.id)
        #expect((f.manager.leavingSandbox(bots.bots[0], to: nil) != nil) == sandbox)
        bots.delete(bot: id)
        f.manager.forgetHost(box.id)
        #expect(!f.manager.isSandbox(box.id))
    }
}
