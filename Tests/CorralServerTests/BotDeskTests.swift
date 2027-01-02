import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A server with bots' triggers, and a `claude` that is a script: it reports its turns through the real hook.
@Suite(.serialized)
struct BotDeskTests {
    final class Box {
        let home: URL, owner = UUID().uuidString
        private(set) var server: SessionServer
        var bot = Bot(name: "Scout", folder: "scout", host: UUID())
        private let id = UInt32.random(in: 0...UInt32.max)

        init() throws {
            home = URL(fileURLWithPath: PiPaths.canonical(NSTemporaryDirectory())).appendingPathComponent("bd-\(id)", isDirectory: true)
            let fm = FileManager.default, claude = home.appendingPathComponent(".local/bin/claude")
            try fm.createDirectory(at: claude.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
            try Data(ScriptedClaude.script.utf8).write(to: claude)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
            // A login shell sets its own PATH.
            try Data("PATH=\"$HOME/.local/bin:/usr/bin:/bin\"; export PATH\n".utf8).write(to: home.appendingPathComponent(".profile"))
            _ = try Integrations.installClaude(settingsURL: home.appendingPathComponent(".claude/settings.json"))
            server = try Self.start(home, id)
            _ = server.botHomes.reply(["name": BotHomes.name(bot), "put": ["SOUL.md": "You are Scout.", "MEMORY.md": ""]], home: home.path,
                                      conversations: .standard(["HOME": home.path])) { _ in true }
        }

        private static func start(_ home: URL, _ id: UInt32) throws -> SessionServer {
            let path = NSTemporaryDirectory() + "bd-\(id).sock"
            let s = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path), controlPath: ServerWire.controlPath(forSocket: path))
            s.home = home.path
            s.environment = ["HOME": home.path, "PATH": home.path + "/.local/bin:/usr/bin:/bin", "SHELL": "/bin/sh"]
            s.loginShell = "/bin/sh"
            s.hookBinary = ServerBinary.path?.deletingLastPathComponent().appendingPathComponent("corral-hook").path
            s.skills = SkillFolders(home: home.path, off: home.path + "/off")
            s.botHomes = BotHomes(root: home.appendingPathComponent("homes", isDirectory: true))
            s.botOrders = home.appendingPathComponent("homes/.triggers.json")
            s.attachments = AttachmentStore(root: home.appendingPathComponent("attachments", isDirectory: true))
            s.sync { (s.desk.restartDelay, s.desk.readRetry) = (0.2, 0.1) }
            try s.start()
            return s
        }

        func restart() throws {
            server.stop()
            server = try Self.start(home, id)
        }

        func stop() {
            server.stop()
            try? FileManager.default.removeItem(at: home)
        }

        var log: String { (try? String(contentsOf: home.appendingPathComponent("log"), encoding: .utf8)) ?? "" }
        func touch(_ name: String) { FileManager.default.createFile(atPath: home.appendingPathComponent(name).path, contents: nil) }

        func trigger(_ prompt: String, _ when: BotTrigger.When = .call, name: String = "Go", quiet: Bool = false, last: Date = Date()) -> BotTrigger {
            BotTrigger(bot: bot.id, name: name, prompt: prompt, when: when, quiet: quiet, last: last)
        }

        func order(_ triggers: [BotTrigger], control: Bool = true) -> BotOrder {
            BotOrder(bot: bot, access: .full, model: nil, control: control, triggers: triggers, places: [
                .init(room: bot.id, title: "Scout", setup: "s1", history: [BotMessage(text: "Earlier words.")]),
            ])
        }

        /// The Mac: subscribed.
        func mac() throws -> TestClient {
            let c = try TestClient(path: server.path)
            _ = c.waitReply(c.request(["t": "subscribe"]))
            return c
        }

        func ask(_ c: TestClient, _ op: String, _ fields: [String: Any] = [:]) -> [String: Any] {
            c.waitReply(c.request(fields.merging(["t": "bots", "op": op, "owner": owner]) { $1 })) ?? [:]
        }

        func set(_ c: TestClient, _ orders: [BotOrder], kin: [UUID] = []) -> [String: Any] {
            ask(c, "set", ["orders": BotWire.object(orders)!, "kin": kin.map(\.uuidString), "zone": "Europe/Berlin", "offset": 3600])
        }

        func pull(_ c: TestClient) -> BotWire.News? { BotWire.value(BotWire.News.self, ask(c, "pull")["news"]) }
        func call(_ name: String = "Go", _ input: String? = nil, caller: UUID? = nil) -> String? {
            server.sync { server.desk.call("scout", name, input: input, caller: caller) }
        }

        /// What it did, without taking it.
        var runs: [BotRun] { server.sync { server.desk.runs(owner) } }
    }

    func answered(_ r: BotRun?) -> String? { if case .answered(let a)? = r?.phase { a.text } else { nil } }
    func failure(_ r: BotRun?) -> String? { if case .failed(let why, _)? = r?.phase { why } else { nil } }

    @Test func aTriggerGoesOffAndIsAnsweredWithNoMacAround() async throws {
        let b = try Box()
        defer { b.stop() }
        var c: TestClient? = try b.mac()
        // Due long ago, as after a night away.
        #expect(b.set(c!, [b.order([b.trigger("Report.", .every(minutes: 60), last: Date(timeIntervalSinceNow: -9000)), b.trigger("Look at it.", name: "Look")])])["behind"] == nil)
        c = nil
        #expect(await eventually(20) { answered(b.runs.first) != nil })
        let run = try #require(b.runs.first)
        #expect(answered(run) == "done with it" && run.trigger.name == "Go" && run.prompt == "Report.")
        // Who it is, what was said before, and that nobody wrote this.
        #expect(b.log.contains("> Earlier words.") && b.log.contains("the trigger “Go”") && b.log.contains("Report."))

        // Called there: typed into the session that is still open.
        #expect(b.call("Look", "a.txt") == nil)
        #expect(await eventually(20) { b.runs.count == 2 && answered(b.runs.last) != nil })
        #expect(b.log.contains("typed") && b.log.contains("> a.txt") && b.server.sync { b.server.sessions.count } == 1)

        // The Mac comes back: it hears of both, and only then gives new orders.
        let back = try b.mac()
        #expect(b.set(back, [])["behind"] as? Bool == true)
        let news = try #require(b.pull(back)), place = try #require(news.places.first)
        #expect(news.runs.map(\.trigger.data) == [nil, "a.txt"] && news.places.count == 1 && place.alive && place.setup == "s1")
        #expect(place.conversation.flatMap(UUID.init(uuidString:)) != nil && place.cwd?.hasPrefix(b.home.path) == true)
        _ = b.ask(back, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        #expect(b.pull(back) == BotWire.News(runs: [], places: [], count: news.count))
        #expect(b.set(back, [])["behind"] == nil && !b.server.sync { b.server.desk.isNeeded })
    }

    @Test func aConnectedMacDoesItUnlessItSleeps() async throws {
        let b = try Box()
        defer { b.stop() }
        let c = try b.mac()
        _ = b.set(c, [b.order([b.trigger("One.")])])
        #expect(b.call() == nil)
        #expect(c.until { _ in !c.pushed("bots").isEmpty })
        let news = try #require(b.pull(c))
        #expect(news.runs.map(\.phase) == [.taken] && news.places.isEmpty)
        _ = b.ask(c, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        #expect(b.runs.isEmpty && b.server.sync { b.server.sessions.isEmpty })
        // It says nothing: done here.
        b.server.sync { b.server.desk.offerTime = 0.2 }
        #expect(b.call() == nil)
        #expect(await eventually(20) { answered(b.runs.first) != nil })
        // One it took but never kept is done here too once it is gone.
        let again = try #require(b.pull(c))
        _ = b.ask(c, "done", ["runs": again.runs.map(\.id.uuidString), "count": again.count])
        b.server.sync { b.server.desk.offerTime = 30 }
        #expect(b.call("Go", "again") == nil && b.pull(c)?.runs.first?.phase == .taken)
        _ = c.waitReply(c.request(["t": "unsubscribe"]))
        #expect(await eventually(20) { answered(b.runs.first) != nil })
    }

    @Test func itWaitsForABusyBotAndResumesAClosedOne() async throws {
        let b = try Box()
        defer { b.stop() }
        var c: TestClient? = try b.mac()
        let order = b.order([b.trigger("WAIT here.")])
        _ = b.set(c!, [order])
        c = nil
        #expect(b.call() == nil && b.call("Go", "second") == nil)
        #expect(await eventually(20) { if case .running(_, _, true)? = b.runs.first?.phase { true } else { false } })
        #expect(b.runs.last?.phase == .waiting)
        // Taken over by the Mac: the one at work stays the server's.
        let mac = try b.mac(), news = try #require(b.pull(mac))
        #expect(news.runs.map { $0.phase == .taken } == [false, true] && news.places.first?.alive == true)
        _ = b.ask(mac, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        // Nothing new for it to fetch while the bot is at it.
        #expect(b.runs.count == 1 && b.set(mac, [order])["behind"] == nil)
        b.touch("go")
        #expect(await eventually(20) { answered(b.runs.first) == "done with it" })
        let session = try #require(b.server.sync { b.server.sessions.values.first })
        b.server.sync { b.server.end(session) }
        // A new process, the same conversation; what was said before isn't told again.
        _ = mac.waitReply(mac.request(["t": "unsubscribe"]))
        #expect(b.call("Go", "third") == nil)
        #expect(await eventually(20) { b.runs.count == 2 && answered(b.runs.last) != nil })
        #expect(b.log.contains("resumed \(news.places[0].conversation ?? "-")"))
        #expect(b.log.components(separatedBy: "Earlier words.").count == 2)
    }

    @Test func whatIsRunningEndsWithTheServerAndTheRestStays() async throws {
        let b = try Box()
        defer { b.stop() }
        let c = try b.mac()
        let file = b.home.appendingPathComponent("watched/deep/notes.txt")
        _ = b.set(c, [b.order([b.trigger("WAIT."), b.trigger("Read it.", .file("~/watched"), name: "Notes")])])
        _ = c.waitReply(c.request(["t": "unsubscribe"]))
        #expect(b.call() == nil)
        #expect(await eventually(20) { if case .running? = b.runs.first?.phase { true } else { false } })
        try b.restart()
        #expect(failure(b.runs.first)?.contains("restarted") == true && b.server.sync { b.server.desk.triggers.count } == 2)
        b.touch("go")
        // A folder that wasn't there when it was asked to watch it.
        let times = (TriggerRunner.quiet, TriggerRunner.gap, TriggerRunner.ownChange)
        (TriggerRunner.quiet, TriggerRunner.gap, TriggerRunner.ownChange) = (0.2, 0.2, 1)
        defer { (TriggerRunner.quiet, TriggerRunner.gap, TriggerRunner.ownChange) = times }
        b.server.sync { b.server.desk.edit(trigger: b.server.desk.triggers[1].id) { $0.last = .distantPast } }
        try await Task.sleep(for: .seconds(TriggerRunner.ownChange + 0.5))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("a".utf8).write(to: file)
        #expect(await eventually(20) { b.runs.contains { $0.trigger.name == "Notes" && answered($0) != nil } })
        #expect(b.runs.last?.trigger.data?.contains("/watched") == true)
        // Replaced, as a deploy does: the path counts, not the folder that was there.
        let n = b.runs.count, root = b.home.appendingPathComponent("watched")
        try await Task.sleep(for: .seconds(TriggerRunner.ownChange + 0.5))
        try FileManager.default.moveItem(at: root, to: b.home.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(await eventually(20) { b.runs.count > n && answered(b.runs.last) != nil })
        try await Task.sleep(for: .seconds(TriggerRunner.ownChange + 0.5))
        let m = b.runs.count
        try Data("b".utf8).write(to: root.appendingPathComponent("new.txt"))
        #expect(await eventually(20) { b.runs.count > m })
        #expect(b.runs.last?.trigger.data?.contains("/watched/new.txt") == true)
    }

    /// The Mac hears of a run while it goes on: its end isn't lost, whatever it says and however late the Mac's `done` is.
    @Test func theEndOfARunItKnowsIsTold() async throws {
        let b = try Box()
        defer { b.stop() }
        let c = try b.mac()
        _ = b.set(c, [b.order([b.trigger("WAIT."), b.trigger("WAIT, QUIET.", name: "Hush", quiet: true)])])
        _ = c.waitReply(c.request(["t": "unsubscribe"]))
        func isRunning(_ r: BotRun?) -> Bool { if case .running(_, _, true)? = r?.phase { true } else { false } }
        #expect(b.call("Hush") == nil)
        #expect(await eventually(20) { isRunning(b.runs.first) })
        let mac = try b.mac(), news = try #require(b.pull(mac))
        // Switched off meanwhile, and another bot with it: that counts at once, though this one is still at it.
        #expect(b.set(mac, [])["behind"] as? Bool == true && b.server.sync { b.server.desk.triggers.isEmpty })
        b.touch("go")
        #expect(await eventually(20) { answered(b.runs.first) == "" }, "nothing to tell, but its Mac waits for it")
        _ = b.ask(mac, "done", ["runs": [], "count": news.count])
        let end = try #require(b.pull(mac))
        #expect(end.runs.map(\.id) == news.runs.map(\.id) && end.places.first?.alive == true)
        _ = b.ask(mac, "done", ["runs": end.runs.map(\.id.uuidString), "count": end.count])
        #expect(b.runs.isEmpty && b.set(mac, [])["behind"] == nil)
    }

    /// Set up anew in a channel: the bot whose session ends doesn't hold up the other.
    @Test func botsInAChannelDontWaitForEachOther() async throws {
        let b = try Box()
        defer { b.stop() }
        let max = Bot(name: "Max", folder: "max", host: b.bot.host), room = UUID()
        _ = b.server.botHomes.reply(["name": BotHomes.name(max), "put": ["SOUL.md": "You are Max.", "MEMORY.md": ""]], home: b.home.path,
                                    conversations: .standard(["HOME": b.home.path])) { _ in true }
        func order(_ bot: Bot, renewed: Bool, session: UUID?) -> BotOrder {
            let t = BotTrigger(bot: bot.id, channel: room, name: "Go", prompt: "Report as \(bot.name).", when: .call)
            return BotOrder(bot: bot, access: .full, model: nil, control: true, triggers: [t],
                            places: [.init(room: room, title: bot.name, session: session, setup: "s", renewed: renewed)])
        }
        let c = try b.mac()
        _ = b.set(c, [order(b.bot, renewed: false, session: nil), order(max, renewed: false, session: nil)])
        _ = c.waitReply(c.request(["t": "unsubscribe"]))
        #expect(b.call() == nil)
        #expect(await eventually(20) { answered(b.runs.first) != nil })
        let mac = try b.mac(), news = try #require(b.pull(mac)), session = news.places.first?.session
        _ = b.ask(mac, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        #expect(session != nil && b.set(mac, [order(b.bot, renewed: true, session: session), order(max, renewed: false, session: nil)])["behind"] == nil)
        _ = mac.waitReply(mac.request(["t": "unsubscribe"]))
        #expect(b.call() == nil && b.server.sync { b.server.desk.call("Max", "Go", input: nil, caller: nil) } == nil)
        #expect(await eventually(20) { b.runs.count == 2 && b.runs.allSatisfy { answered($0) != nil } })

        // This server is removed from Corral: nothing goes off any more, and what it started ends.
        let gone = try b.mac()
        _ = b.ask(gone, "forget")
        #expect(b.server.sync { !b.server.desk.isNeeded && b.server.desk.triggers.isEmpty && b.server.sessions.isEmpty } && b.runs.isEmpty)
    }

    @Test func whatCannotStartSaysWhy() async throws {
        let b = try Box()
        defer { b.stop() }
        var c: TestClient? = try b.mac()
        b.bot.directory = "/no/such/folder"
        _ = b.set(c!, [b.order([b.trigger("Go on."), b.trigger("QUIET.", .every(minutes: 1), name: "Quiet", quiet: true)])])
        c = nil
        #expect(b.call() == nil)
        #expect(await eventually { failure(b.runs.first) != nil })
        #expect(failure(b.runs.first)?.contains("/no/such/folder") == true)
        // Bots don't wake themselves or each other; names are looked for as typed.
        let own = UUID(), mac = try b.mac(), news = try #require(b.pull(mac))
        _ = b.ask(mac, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        b.bot.directory = nil
        var order = b.order([b.trigger("Go on."), b.trigger("QUIET.", .every(minutes: 1), name: "Quiet", quiet: true)])
        order.places[0].session = own
        #expect(b.set(mac, [order], kin: [own])["behind"] == nil)
        #expect(b.call(caller: own)?.contains("Bots can't") == true && b.call("Nope")?.contains("It has: Go.") == true)
        #expect(b.call("Go", String(repeating: "x", count: BotTalk.maxMessage + 1))?.contains("too much") == true)
        #expect(b.server.sync { b.server.desk.call("Max", "Go", input: nil, caller: nil) }?.contains("No bot") == true)
        order.control = false
        _ = b.set(mac, [order])
        #expect(b.call()?.contains("control is off") == true)
        // Nothing to tell: nothing is left of it.
        _ = mac.waitReply(mac.request(["t": "unsubscribe"]))
        b.touch("ask-trust")
        b.server.sync { b.server.desk.tickNow(Date(timeIntervalSinceNow: 120)) }
        #expect(await eventually(20) { b.log.contains("QUIET.") && b.runs.isEmpty })
        // Its own folder: Claude's question about it is answered.
        #expect(b.log.contains("trusted"))
    }

    @Test func aCommandOnTheServerCallsIt() async throws {
        let b = try Box()
        defer { b.stop() }
        let c = try b.mac(), control = ServerWire.controlPath(forSocket: b.server.path)
        _ = b.set(c, [b.order([b.trigger("Review.")])])
        func call(_ name: String) -> [String: Any]? {
            try? ControlClient.request(["cmd": "trigger", "bot": "Scout", "name": name, "input": "x"], path: control, timeout: 5).get()
        }
        // Its answers come from the main queue.
        let ok = await Task.detached { call("Go")?["ok"] as? Bool }.value, no = await Task.detached { call("Other")?["error"] as? String }.value
        #expect(ok == true && no?.contains("no trigger “Other”") == true)
        #expect(b.runs.map(\.trigger.data) == ["x"])
        // Not for a connection that only watches.
        let phone = try TestClient(path: b.server.path)
        _ = phone.waitReply(phone.request(["t": "restrict"]))
        #expect(b.ask(phone, "pull")["t"] as? String == "error")
    }

    /// A note's text, as the phone reads it.
    func pushed(_ relay: Relay, _ key: Data) -> [PushNote] {
        #if canImport(CryptoKit)
        relay.all.compactMap { ($0["sealed"] as? String).flatMap { PushNote.open($0, key: key) } }
        #else
        []
        #endif
    }

    final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var got: [[String: Any]] = []
        var all: [[String: Any]] { lock.withLock { got } }
        func drop(_ n: Int) { lock.withLock { got.removeLast(n) } }
        var sender: PushSender {
            PushSender { [self] _, body in
                lock.withLock { got.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]) }
                return .success(200)
            }
        }
    }

    /// With the Mac away the server tells the phones; a connected Mac is asked first.
    @Test func phonesHearFromTheServerWhileTheMacIsAway() async throws {
        let b = try Box(), relay = Relay(), key = PushSeal.newKey()
        defer { b.stop() }
        b.server.sync { b.server.pushSender = relay.sender; b.server.pushDesk.offerTime = 0.4; b.server.pushDesk.grace = 0.3 }
        var settings = PushSettings()
        settings.on = true
        let watcher = PushOrder.Phone(id: UUID(), target: .init(token: String(repeating: "cd", count: 32), sandbox: false, key: key), full: false)
        let full = PushOrder.Phone(id: UUID(), target: .init(token: String(repeating: "ab", count: 32), sandbox: false, key: key), full: true)
        let order = PushOrder(relay: URL(string: "https://push.example.com")!, settings: settings, machine: "box", phones: [watcher, full])
        var c: TestClient? = try b.mac()
        func set(_ o: PushOrder?) -> [String: Any]? { c!.waitReply(c!.request(["t": "push", "owner": b.owner, "order": o.flatMap(BotWire.object) ?? NSNull()])) }
        #expect(set(order)?["t"] as? String == "push")
        var talks = b.order([b.trigger("Report.")])
        talks.tells = true
        _ = b.set(c!, [talks])
        let id = b.server.sync { () -> UUID in
            let id = try! b.server.open(command: "sleep 60", env: [:], cwd: b.home.path)
            return id
        }
        #expect(c!.waitReply(c!.request(["t": "meta", "owner": b.owner, "sessions": [["session": id.uuidString, "title": "Fix login"]]]))?["t"] as? String == "meta")
        func hook(_ event: String, _ message: String? = nil, _ tool: String? = nil) {
            b.server.sync { b.server.board.apply(.hook(HookEvent(agent: .claude, event: event, message: message, tool: tool)), to: id) }
        }
        // The Mac takes the first one …
        hook("UserPromptSubmit")
        hook("PermissionRequest", "Bash: ls", "Bash")
        #expect(c!.until { _ in !c!.pushed("push-offer").isEmpty })
        c!.send(ServerWire.json(["t": "push-taken", "push": c!.pushed("push-offer")[0]["push"] as? Int ?? 0]))
        try await Task.sleep(nanoseconds: 700_000_000)
        #expect(relay.all.isEmpty)
        // … and sleeps through the next.
        hook("PostToolUse")
        hook("PermissionRequest", "Bash: rm x", "Bash")
        #expect(await eventually(5) { relay.all.count == 2 })
        // It hears so when it wakes, and doesn't tell them again.
        #expect(c!.until { _ in c!.pushed("push-sent").first?["collapse"] as? String == id.uuidString })
        #expect(c!.pushed("push-sent").first?["said"] as? String == PushNote(title: "", body: "Bash: rm x").mark)
        #if canImport(CryptoKit)
        #expect(pushed(relay, key).allSatisfy { $0.title == "Fix login" && $0.session == id && $0.machine == "box" && $0.body == "Bash: rm x" })
        #endif
        // Finished turns weren't asked for.
        hook("Stop")
        // Gone: a trigger's answer goes at once, to the phone that may see bots.
        c = nil
        #expect(await eventually(5) { b.server.sync { b.server.botClient(b.owner) == nil } })
        #expect(b.call() == nil)
        #expect(await eventually(20) { relay.all.count == 3 })
        #expect(relay.all.last?["token"] as? String == full.target.token && relay.all.last?["collapse"] as? String == PushSeal.mark(PushNote.about(bot: b.bot.id, room: b.bot.id, thread: nil), key: key))
        // Nothing to say, or a failure: neither is for the people a chat is shared with, the first for nobody.
        var shared = order
        shared.guests = [.init(id: UUID(), target: .init(token: String(repeating: "ef", count: 32), sandbox: false, key: key), full: false, rooms: [b.bot.id])]
        b.server.sync {
            let desk = b.server.pushDesk
            desk.set(shared, owner: b.owner)
            desk.wrote(b.bot, BotTalk.silent, room: b.bot.id, channel: nil, owner: b.owner)
            desk.wrote(b.bot, "It broke in /a/b.", room: b.bot.id, channel: nil, owner: b.owner, said: false)
            desk.set(order, owner: b.owner)
        }
        #expect(await eventually(5) { relay.all.count == 4 })
        #expect(relay.all.last?["token"] as? String == full.target.token)
        relay.drop(1)
        // The bot writes by itself.
        let session = try #require(b.server.sync { b.server.sessions.keys.first { $0 != id } })
        func tell(_ text: String, _ caller: UUID?) -> String? { b.server.sync { b.server.desk.tell(text, caller: caller) } }
        #expect(tell("Disk is full", id) != nil && tell(" ", session) != nil && tell("Disk is full", session) == nil)
        #expect(await eventually(5) { relay.all.count == 4 })
        #expect(answered(b.runs.last) == "Disk is full")
        #if canImport(CryptoKit)
        #expect(pushed(relay, key).last?.body == "Disk is full" && pushed(relay, key).last?.title == "Scout")
        #endif
        // Its own session asks: started here, so no Mac told about it.
        b.server.sync {
            for (event, tool) in [("UserPromptSubmit", nil), ("PermissionRequest", "Bash")] {
                b.server.board.apply(.hook(HookEvent(agent: .claude, event: event, message: "Bash: rm y", tool: tool)), to: session)
            }
        }
        #expect(await eventually(5) { relay.all.count == 5 })
        #if canImport(CryptoKit)
        #expect(pushed(relay, key).last?.subtitle == "Claude Code needs permission" && pushed(relay, key).last?.room == b.bot.id)
        #endif
        // With its Mac connected too, which may sleep: kept for it here, not waiting for its answer.
        c = try b.mac()
        _ = set(order)
        #expect(b.server.sync { b.server.desk.knows(session) } && tell("Still full", session) == nil)
        #expect(c!.until { _ in !c!.pushed("bots").isEmpty } && b.pull(c!)?.runs.last?.isTold == true)
        c = nil
        #expect(await eventually(5) { b.server.sync { b.server.botClient(b.owner) == nil } })
        for _ in 2..<BotTells.most { #expect(tell("x", session) == nil) }
        #expect(tell("x", session) == BotTells.tooMany)
        // It keeps what it was told over a restart, and lets go when it is off.
        try b.restart()
        #expect(b.server.sync { b.server.pushDesk.orders[b.owner] } == order)
        c = try b.mac()
        _ = set(nil)
        #expect(b.server.sync { b.server.pushDesk.orders.isEmpty })
    }

    /// On the user's own Mac with Corral closed: only once they left it, and only what still waits.
    // MARK: iPhones

    /// The Mac's copy of Scout's chat, and an iPhone that may read it.
    func share(_ b: Box, _ c: TestClient, _ messages: [BotMessage], unread: Int = 0, phone: UUID, author: BotAuthor? = nil, _ extra: [String: Any] = [:]) -> [String: Any] {
        let copy = BotCopy(b.bot, picture: "art:crab", shown: messages, unread: unread)
        return b.ask(c, "chats", ["chats": BotWire.object([copy])!, "readers": BotWire.object([BotReader(phone: phone, author: author)])!, "all": [b.bot.id.uuidString]].merging(extra) { $1 })
    }

    func said(_ chat: [String: Any]?) -> [String] { (chat?["messages"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }
    func state(_ chat: [String: Any]?) -> String? { (chat?["work"] as? [[String: Any]])?.first?["state"] as? String }

    @Test func anIPhoneChatsWhileTheMacIsAway() async throws {
        let b = try Box(), phone = UUID()
        defer { b.stop() }
        var c: TestClient? = try b.mac()
        _ = b.set(c!, [b.order([])])
        let old = BotMessage(bot: b.bot.id, name: "Scout", text: "Hello from yesterday.", date: Date(timeIntervalSinceNow: -100))
        #expect(share(b, c!, [old], unread: 1, phone: phone)["want"] as? [String] == ["art:crab"])
        #expect(share(b, c!, [old], unread: 1, phone: phone, ["pictures": ["art:crab": Data([1, 2]).base64EncodedString()]])["want"] as? [String] == [])
        c = nil
        func ask(_ cmd: String, _ fields: [String: Any] = [:], by id: UUID? = phone) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, id, guest: false) }
        }
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        // Only the user's own iPhones, and only what is here.
        #expect(ask("bots", by: UUID()) == nil && ask("bots", by: nil) == nil && ask("places") == nil)
        #expect(ask("bot-chat", ["room": UUID().uuidString])?["ok"] as? Bool == false)
        #expect(ask("bot-chat", ["thread": UUID().uuidString])?["ok"] as? Bool == false)
        let room = try #require((ask("bots")?["rooms"] as? [[String: Any]])?.first)
        #expect(room["name"] as? String == "Scout" && room["unread"] as? Int == 1 && room["activity"] as? String == "idle")
        #expect(ask("bot-picture", ["picture": "art:crab"])?["png"] as? String == "AQI=")
        #expect(ask("bot-picture", ["picture": "art:shark"])?["ok"] as? Bool == false)

        // Written, sent twice as after a lost answer, answered once.
        let id = UUID().uuidString
        #expect(ask("bot-post", ["text": "WAIT Look at it.", "id": id])?["ok"] as? Bool == true)
        #expect(ask("bot-post", ["text": "WAIT Look at it.", "id": id])?["ok"] as? Bool == true)
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        #expect((ask("bots")?["rooms"] as? [[String: Any]])?.first?["activity"] as? String == "working")
        b.touch("go")
        #expect(await eventually(20) { said(ask("bot-chat")) == ["Hello from yesterday.", "WAIT Look at it.", "done with it"] })
        #expect(b.log.contains("> Earlier words.") && !b.log.contains("Nobody wrote this"))
        let chat = ask("bot-chat"), version = chat?["version"] as? String
        #expect(state(chat) == nil && ask("bot-chat", ["since": version as Any])?["unchanged"] as? Bool == true)
        #expect((ask("bots")?["rooms"] as? [[String: Any]])?.first?["unread"] as? Int == 2)
        _ = ask("bot-chat", ["seen": true])
        #expect((ask("bots")?["rooms"] as? [[String: Any]])?.first?["unread"] as? Int == 0)

        // Kept over a restart.
        try b.restart()
        #expect(said(ask("bot-chat")).count == 3)
        // The Mac is back: it hears of all of it, and until it sends its chat anew nothing is missing here.
        c = try b.mac()
        let news = try #require(b.pull(c!))
        #expect(news.runs.count == 1 && news.runs[0].person != nil && answered(news.runs[0]) == "done with it" && news.seen?.first?.bot == b.bot.id)
        let message = news.runs[0].message()
        #expect(message.id.uuidString == id && message.text == "WAIT Look at it." && message.trigger == nil)
        _ = b.ask(c!, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        #expect(b.runs.isEmpty && said(ask("bot-chat")).count == 3 && b.pull(c!)?.seen == nil)
        #expect(ask("bot-post", ["text": "WAIT Look at it.", "id": id])?["ok"] as? Bool == true)
        #expect(b.runs.isEmpty)
    }

    @Test func aConnectedMacTakesWhatAnIPhoneWrites() async throws {
        let b = try Box(), phone = UUID(), wife = BotAuthor(id: phone, name: "Kim")
        defer { b.stop() }
        b.server.sync { b.server.desk.offerTime = 0.6 }
        let c = try b.mac()
        _ = b.set(c, [b.order([])])
        _ = share(b, c, [], phone: phone, author: wife)
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, phone, guest: false) }
        }
        _ = ask("bot-post", ["text": "First."])
        #expect(b.runs.first?.phase == .offered)
        let news = try #require(b.pull(c))
        #expect(news.runs.first?.phase == .taken && news.runs.first?.message().author == wife)
        _ = b.ask(c, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        #expect(b.runs.isEmpty && said(ask("bot-chat")) == ["First."])
        // It sleeps through the next one: done here.
        _ = ask("bot-post", ["text": "Second."])
        #expect(await eventually(20) { said(ask("bot-chat")) == ["First.", "Second.", "done with it"] })
        #expect(b.log.contains("Kim") && b.log.contains("> Second."))
        // Its writer sees it as their own, not by name.
        #expect((ask("bot-chat")?["messages"] as? [[String: Any]])?.allSatisfy { $0["author"] == nil } == true)
    }

    static let docker = #"""
    #!/bin/sh
    # Stands in for Docker: the container is this machine, with a folder of its own for what is put there.
    [ -f "$HOME/broken" ] && exit 1
    shift
    while :; do case $1 in -i) shift;; -u) shift 2;; *) break;; esac; done
    shift
    [ "$1" = sh ] && exec sh -c "$3" sh "$HOME/box" "$6" "$7" "$8"
    exec "$@"
    """#

    /// What an iPhone sent along is found by an agent there, by one in a container too.
    @Test(arguments: [false, true]) func filesComeWithoutTheMac(contained: Bool) async throws {
        let b = try Box(), phone = UUID(), store = b.server.attachments
        defer { b.stop() }
        func log() -> String { ((try? String(contentsOf: b.home.appendingPathComponent(contained ? "hermes.log" : "log"), encoding: .utf8)) ?? "").replacingOccurrences(of: "\\/", with: "/") }
        if contained {
            for (name, script) in [("hermes", ScriptedHermes.script), ("docker", Self.docker)] {
                let url = b.home.appendingPathComponent(".local/bin/\(name)")
                try Data(script.utf8).write(to: url)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
            b.bot.connection = BotConnection(kind: .hermes, container: "box", user: "10", program: b.home.path + "/.local/bin/hermes", folder: b.home.path)
        }
        var c: TestClient? = try b.mac()
        _ = b.set(c!, [b.order([])])
        _ = share(b, c!, [], phone: phone)
        c = nil
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, phone, guest: false) }
        }
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        let file = try #require(AttachedFile(root: store.root, id: AttachedFile.newId(), name: "plan.pdf")), data = Data("%PDF \0 plan".utf8)
        try store.adopt(data, as: file)
        // Found by its id, whatever path it is said to have; one that never came goes by its name.
        let other = "\"/etc/attachments/\(file.id)/plan.pdf\" \"/etc/attachments/0123456789ab/gone.txt\""
        #expect(ask("bot-post", ["text": other + "\nRead it."])?["ok"] as? Bool == true)
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" }, "\(b.runs.map(\.phase)) \(b.server.searchPath)")
        let there = contained ? "\"/tmp/corral-10/attachments/\(file.id)/plan.pdf" : "@\"\(file.path)\""
        #expect(log().contains(contained ? "\\" + there : there) && log().contains("[gone.txt] Read it.") && !log().contains("/etc/"), "\(log())")
        if contained { #expect(try Data(contentsOf: b.home.appendingPathComponent("box/\(file.id)/plan.pdf")) == data) }
        // The iPhone sees it there, and can open it.
        let shown = try #require(((ask("bot-chat")?["messages"] as? [[String: Any]])?.first?["files"] as? [[String: Any]])?.first)
        #expect(shown["file"] as? String == file.id && shown["size"] as? Int64 == Int64(data.count))
        #expect(ask("bot-file", ["file": file.id, "offset": 0])?["data"] as? String == data.base64EncodedString())
        #expect(ask("bot-file", ["file": "0123456789ab", "offset": 0])?["ok"] as? Bool == false && ask("bot-file", ["file": file.id, "pixels": 90])?["ok"] as? Bool == false)
        guard contained else { return }
        // It can't be put there: said so, and the next message goes on.
        b.touch("broken")
        let more = try #require(AttachedFile(root: store.root, id: AttachedFile.newId(), name: "more.pdf"))
        try store.adopt(data, as: more)
        _ = ask("bot-post", ["text": "\(more.mention(agent: nil))\nAnd this?"])
        #expect(await eventually(20) { failure(b.runs.last)?.contains("more.pdf") == true })
        try FileManager.default.removeItem(at: b.home.appendingPathComponent("broken"))
        _ = ask("bot-post", ["text": "Go on."])
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" && answered(b.runs.last) != nil })
    }

    /// Chats shared with someone else: theirs from the sharing on, with nothing of the owner's or the server's.
    @Test func aGuestSeesOnlyWhatIsShared() async throws {
        let b = try Box(), kim = UUID(), mine = UUID(), since = Date(timeIntervalSinceNow: -50), secret = UUID()
        defer { b.stop() }
        var c: TestClient? = try b.mac()
        var order = b.order([])
        order.user = "Alex"
        _ = b.set(c!, [order])
        func line(_ text: String, _ age: Double, bot: Bool = true, notice: Bool? = nil) -> BotMessage {
            BotMessage(bot: bot ? b.bot.id : nil, name: bot ? "Scout" : nil, text: text, date: Date(timeIntervalSinceNow: -age), notice: notice)
        }
        let shown = [line("Private.", 100), line("Look here.", 40, bot: false), line("Sure.", 30), line("No folder /srv/secret there.", 20, notice: true), line("Stopped.", 10, notice: true)]
        let copy = BotCopy(b.bot, picture: "art:crab", shown: shown, unread: 2)
        var other = copy
        (other.bot, other.name, other.picture) = (secret, "Secret", "art:shark")
        func share(_ rooms: [UUID: Date]) {
            let readers = [BotReader(phone: mine, author: nil), BotReader(phone: kim, author: .init(id: kim, name: "Kim"), rooms: rooms)]
            _ = b.ask(c!, "chats", ["chats": BotWire.object([copy, other])!, "readers": BotWire.object(readers)!, "all": [b.bot.id.uuidString, secret.uuidString],
                                    "pictures": ["art:crab": "AQI=", "art:shark": "AQI="]])
        }
        share([b.bot.id: since])
        func ask(_ cmd: String, _ fields: [String: Any] = [:], by id: UUID? = nil, guest: Bool = true) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, id ?? kim, guest: guest) }
        }
        func room(_ r: [String: Any]?) -> [String: Any]? { (r?["rooms"] as? [[String: Any]])?.first }
        #expect(b.server.sync { b.server.desk.shares(with: kim) && !b.server.desk.shares(with: mine) && !b.server.desk.shares(with: UUID()) })
        let home = ask("bots")
        #expect((home?["rooms"] as? [Any])?.count == 1 && room(home)?["name"] as? String == "Scout" && room(home)?["about"] == nil && room(home)?["unread"] as? Int == 1)
        #expect((home?["sessions"] as? [Any])?.isEmpty == true && (ask("bots", by: mine, guest: false)?["rooms"] as? [Any])?.count == 2)
        let chat = ask("bot-chat")
        #expect(said(chat) == ["Look here.", "Sure.", "Something here needs Alex.", "Stopped."])
        #expect((chat?["messages"] as? [[String: Any]])?.first?["author"] as? String == "Alex" && !"\(chat ?? [:])\(home ?? [:])".contains("secret"))
        for (cmd, fields) in [("bot-chat", ["room": secret.uuidString]), ("bot-post", ["room": secret.uuidString, "text": "x"]), ("bot-stop", ["room": secret.uuidString]),
                              ("bot-picture", ["picture": "art:shark"]), ("bot-file", ["file": "x"]), ("bot-answer", ["prompt": "x", "allow": true])] {
            #expect(ask(cmd, fields)?["ok"] as? Bool == false, "\(cmd)")
        }
        #expect(ask("bot-picture", ["picture": "art:crab"])?["ok"] as? Bool == true && ask("places") == nil)
        // Held to them by either: the Mac's list, or how the connection was let in.
        #expect((ask("bots", guest: false)?["rooms"] as? [Any])?.count == 1 && ask("bots", by: mine) == nil)

        // Read by them, not by the user; the Mac hears whose it was.
        _ = ask("bot-chat", ["seen": true])
        #expect(room(ask("bots"))?["unread"] as? Int == 0 && room(ask("bots", by: mine, guest: false))?["unread"] as? Int == 2)
        #expect(b.pull(c!)?.seen?.map(\.by) == [kim])
        c = nil
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        // Written while the Mac is away: under their name, and without a session in the answer.
        #expect(ask("bot-post", ["text": "WAIT Hi."])?["ok"] as? Bool == true)
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        #expect((ask("bot-chat")?["work"] as? [[String: Any]])?.first?["session"] == nil && (ask("bot-chat")?["sessions"] as? [Any])?.isEmpty == true)
        b.touch("go")
        #expect(await eventually(20) { said(ask("bot-chat")).suffix(2) == ["WAIT Hi.", "done with it"] })
        #expect(b.log.contains("Kim") && room(ask("bots"))?["unread"] as? Int == 1)
        try b.restart()
        #expect(said(ask("bot-chat")).count == 6 && ask("bots", by: UUID()) == nil)

        // Too much of theirs neither pushes out what waits for the Mac nor stops the rest from getting there.
        let marks = "a" + String(repeating: "\u{301}", count: 200_000)
        #expect(marks.count == 1 && ask("bot-post", ["text": marks])?["ok"] as? Bool == false)
        let before = b.runs.count
        b.server.sync {
            let d = b.server.desk
            var answered = BotRun.wrote("Mine.", nil, id: UUID(), to: b.bot.id, phase: .answered(.init(text: "MEDIA:/srv/secret/plan.png")))
            answered.date = Date()
            d.state.owners[b.owner]!.runs.append(answered)
            for i in 0..<150 { d.state.owners[b.owner]!.runs.append(.wrote("\(i)", .init(id: kim, name: "Kim"), id: UUID(), to: b.bot.id, phase: .failed("Stopped.", Date()))) }
            d.trim(b.owner)
        }
        #expect(b.runs.count == BotDesk.maxTheirEnded + 1 && before == 1 && b.runs.contains { $0.prompt == "Mine." })
        let all = "\(ask("bot-chat", ["count": 500]) ?? [:])"
        #expect(all.contains("[plan.png]") && !all.contains("/srv"))
        c = try b.mac()
        let big = BotRun.wrote("Big.", nil, id: UUID(), to: b.bot.id, phase: .answered(.init(text: String(repeating: "x", count: BotDesk.maxNews + 1))))
        b.server.sync { b.server.desk.state.owners[b.owner]!.runs.insert(big, at: 0) }
        #expect(b.pull(c!)?.runs.map(\.id) == [big.id])

        // No longer shared.
        share([:])
        #expect(ask("bot-chat")?["ok"] as? Bool == false && (ask("bots")?["rooms"] as? [Any])?.isEmpty == true)
        #expect(b.server.sync { b.server.desk.copies[b.owner]?.guests?.count == 1 })
    }

    /// What a bot wants to do is the owner's to allow.
    @Test func aGuestAllowsNothing() async throws {
        let b = try Box(), kim = UUID()
        defer { b.stop() }
        let program = b.home.appendingPathComponent(".local/bin/hermes")
        try Data(ScriptedHermes.script.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        b.bot.connection = BotConnection(kind: .hermes, program: program.path, folder: b.home.path)
        var c: TestClient? = try b.mac()
        var order = b.order([])
        (order.places[0].renewed, order.user) = (true, "Alex")
        _ = b.set(c!, [order])
        _ = share(b, c!, [], phone: kim, author: .init(id: kim, name: "Kim"), ["readers": BotWire.object([BotReader(phone: kim, author: .init(id: kim, name: "Kim"), rooms: [b.bot.id: .distantPast])])!])
        c = nil
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, kim, guest: true) }
        }
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        _ = ask("bot-post", ["text": "ASK first."])
        #expect(await eventually(20) { state(ask("bot-chat")) == "owner" })
        let work = try #require((ask("bot-chat")?["work"] as? [[String: Any]])?.first)
        #expect(work["text"] as? String == "Alex" && work["prompt"] == nil && (ask("bots")?["rooms"] as? [[String: Any]])?.first?["activity"] as? String == "working")
        let token = try #require(b.server.sync { b.server.desk.talks.ask(b.bot.id)?.token })
        #expect(ask("bot-answer", ["prompt": token, "allow": true])?["ok"] as? Bool == false && state(ask("bot-chat")) == "owner")
        #expect(ask("bot-stop")?["ok"] as? Bool == true)
    }

    @Test func anIPhoneStopsATurn() async throws {
        let b = try Box(), phone = UUID()
        defer { b.stop() }
        b.server.sync { b.server.desk.stopGrace = 0.2 }
        var c: TestClient? = try b.mac()
        _ = b.set(c!, [b.order([])])
        _ = share(b, c!, [], phone: phone)
        c = nil
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, phone, guest: false) }
        }
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        _ = ask("bot-post", ["text": "WAIT for it."])
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        _ = ask("bot-post", ["text": "And this."])
        _ = ask("bot-stop")
        #expect(b.runs.allSatisfy { !$0.isPending } && failure(b.runs.first) == "Stopped.")
        // It didn't rest: its session ends, and the next message goes on in the same conversation.
        #expect(await eventually(10) { b.server.sync { b.server.sessions.isEmpty } })
        b.touch("go")
        _ = ask("bot-post", ["text": "Once more."])
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" })
        #expect(b.log.contains("resumed "))
    }

    /// Stopped before it began, at a question, and in a turn the Mac began; that one's answer also comes without the Mac.
    @Test func anIPhoneStopsWhatItSees() async throws {
        let b = try Box(), phone = UUID()
        defer { b.stop() }
        b.server.sync { (b.server.desk.stopGrace, b.server.desk.macStops, b.server.desk.restartDelay) = (0.2, 0.2, 0.1) }
        var c: TestClient? = try b.mac()
        let id = b.server.sync { try! b.server.open(command: "sleep 60", env: [:], cwd: b.home.path) }
        var there = b.order([])
        there.places[0].session = id
        _ = b.set(c!, [there])
        _ = share(b, c!, [], phone: phone)
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, phone, guest: false) }
        }
        func hook(_ event: String, _ message: String? = nil, _ tool: String? = nil) {
            b.server.sync {
                var e = HookEvent(agent: .claude, event: event, message: message, tool: tool)
                if event == "Stop" { e.lastMessage = message }
                b.server.desk.note(e, in: id)
                b.server.board.apply(.hook(e), to: id)
                b.server.desk.changed(id)
            }
        }
        // The Mac's own turn: the Mac is told to stop it.
        hook("UserPromptSubmit")
        #expect(state(ask("bot-chat")) == "working")
        _ = ask("bot-stop")
        #expect(c!.until { _ in c!.pushed(BotWire.feature).contains { $0["stop"] as? String == b.bot.id.uuidString } })
        hook("Stop", "ended there")
        #expect(said(ask("bot-chat")).isEmpty)
        // It leaves in the middle of one.
        hook("UserPromptSubmit")
        c = nil
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        hook("Stop", "ended alone")
        #expect(said(ask("bot-chat")) == ["ended alone"] && (ask("bots")?["rooms"] as? [[String: Any]])?.first?["unread"] as? Int == 1)
        // A command it started still runs, then it goes on by itself.
        func room() -> String? { (ask("bots")?["rooms"] as? [[String: Any]])?.first?["activity"] as? String }
        b.server.sync { b.server.board.apply(.backgroundCommands, to: id) }
        #expect(state(ask("bot-chat")) == "background" && room() == "background")
        hook("PostToolUse", nil, "Bash")
        #expect(state(ask("bot-chat")) == "working" && room() == "working")
        hook("Stop", "it ended too")
        #expect(state(ask("bot-chat")) == nil && room() == "idle")
        // A question of the Mac's turn: what is written waits for nobody.
        hook("UserPromptSubmit")
        hook("PermissionRequest", "Bash: rm x", "Bash")
        #expect(state(ask("bot-chat")) == "asking")
        _ = ask("bot-post", ["text": "Never mind that."])
        #expect(b.runs.last?.phase == .waiting)
        _ = ask("bot-stop")
        #expect(state(ask("bot-chat")) == nil && failure(b.runs.last) == "Stopped.")
        // Before it began: its session ends, as the message is on its way in.
        _ = ask("bot-post", ["text": "Quick."])
        _ = ask("bot-stop")
        #expect(b.runs.allSatisfy { !$0.isPending })
        _ = ask("bot-post", ["text": "And now this."])
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" })
        #expect(!b.log.contains("> Quick."))
    }

    /// Hermes lives on the server: talked with there while the Mac is away, in its own conversation.
    @Test func aConnectedAgentAnswersThere() async throws {
        let b = try Box(), phone = UUID()
        defer { b.stop() }
        let program = b.home.appendingPathComponent(".local/bin/hermes")
        try Data(ScriptedHermes.script.utf8).write(to: program)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        b.bot.connection = BotConnection(kind: .hermes, program: program.path, folder: b.home.path)
        func log() -> String { (try? String(contentsOf: b.home.appendingPathComponent("hermes.log"), encoding: .utf8)) ?? "" }
        func starts() -> Int { log().components(separatedBy: "started acp").count - 1 }
        var c: TestClient? = try b.mac()
        var order = b.order([])
        order.places[0].renewed = true
        _ = b.set(c!, [order])
        _ = share(b, c!, [BotMessage(text: "Hello from yesterday.", date: Date(timeIntervalSinceNow: -100))], phone: phone)
        c = nil
        func ask(_ cmd: String, _ fields: [String: Any] = [:]) -> [String: Any]? {
            b.server.sync { b.server.desk.phone(["cmd": cmd, "room": b.bot.id.uuidString].merging(fields) { $1 }, phone, guest: false) }
        }
        func post(_ text: String) { #expect(ask("bot-post", ["text": text])?["ok"] as? Bool == true) }
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        post("Look at it.")
        #expect(await eventually(20) { said(ask("bot-chat")) == ["Hello from yesterday.", "Look at it.", "done with it"] })
        #expect(log().contains("You are in a chat") && log().contains("Hello from yesterday.") && b.server.sync { b.server.sessions.isEmpty })

        // It asks: answered on the iPhone, once, and only what is up.
        post("ASK first.")
        #expect(await eventually(20) { state(ask("bot-chat")) == "waiting" })
        let work = try #require((ask("bot-chat")?["work"] as? [[String: Any]])?.first)
        #expect(work["canAllow"] as? Bool == true && (work["text"] as? String)?.contains("ls") == true)
        #expect((ask("bots")?["rooms"] as? [[String: Any]])?.first?["activity"] as? String == "needsInput")
        #expect(ask("bot-answer", ["prompt": "other", "allow": true])?["ok"] as? Bool == false)
        #expect(ask("bot-answer", ["prompt": work["prompt"] as Any, "allow": true])?["ok"] as? Bool == true)
        #expect(ask("bot-answer", ["prompt": work["prompt"] as Any, "allow": true])?["ok"] as? Bool == false)
        #expect(await eventually(20) { said(ask("bot-chat")).last == "did it" })
        // The same conversation, on the same connection, and told nothing twice.
        #expect(starts() == 1 && log().components(separatedBy: "You are in a chat").count == 2)

        // Stopped; the next one goes on.
        post("WAIT for it.")
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        _ = ask("bot-stop")
        #expect(failure(b.runs.last) == "Stopped.")
        post("Go on.")
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" && answered(b.runs.last) != nil })
        #expect(log().contains("cancel") && starts() == 1)

        // The Mac is back and goes on itself: nothing is kept open here.
        c = try b.mac()
        let news = try #require(b.pull(c!)), conversation = news.places.first?.conversation
        #expect(news.runs.count == 4 && conversation?.hasPrefix("c") == true && news.places.first?.session == nil)
        _ = b.ask(c!, "done", ["runs": news.runs.map(\.id.uuidString), "count": news.count])
        order.places[0].conversation = conversation
        (order.places[0].renewed, order.places[0].history) = (false, [])
        _ = b.set(c!, [order])
        c = nil
        #expect(await eventually { b.server.sync { b.server.botClient(b.owner) == nil } })
        post("Still there?")
        #expect(await eventually(20) { said(ask("bot-chat")).last == "done with it" && answered(b.runs.last) != nil })
        #expect(starts() == 2 && log().contains("load"))

        // The server ends in the middle of one: said so, and the agent isn't left running.
        post("WAIT again.")
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        let pid = pid_t(log().components(separatedBy: "\n").last { $0.hasPrefix("started") }?.split(separator: " ").last ?? "") ?? 0
        #expect(pid > 1 && kill(pid, 0) == 0)
        try b.restart()
        #expect(failure(b.runs.last)?.hasPrefix("Interrupted") == true)
        #expect(await eventually(2) { kill(pid, 0) != 0 })
        // Its Mac takes the bot away in the middle of one: that ends.
        post("WAIT more.")
        #expect(await eventually(20) { state(ask("bot-chat")) == "working" })
        c = try b.mac()
        let more = try #require(b.pull(c!))
        _ = b.ask(c!, "done", ["runs": more.runs.filter { !$0.isRunning }.map(\.id.uuidString), "count": more.count])
        _ = b.set(c!, [])
        #expect(b.runs.allSatisfy { !$0.isPending })
    }

    @Test func theMacsOwnServerWaitsForTheUserToLeave() async throws {
        let b = try Box(), relay = Relay()
        defer { b.stop() }
        final class Idle: @unchecked Sendable { var seconds: TimeInterval = 119.5 }
        let idle = Idle()
        var settings = PushSettings()
        settings.on = true
        let order = PushOrder(relay: URL(string: "https://push.example.com")!, settings: settings, machine: PairingInfo.Machine.thisMac,
                              phones: [.init(id: UUID(), target: .init(token: String(repeating: "ab", count: 32), sandbox: false, key: PushSeal.newKey()), full: true)])
        let id = b.server.sync { () -> UUID in
            b.server.pushSender = relay.sender
            b.server.pushDesk.userIdle = { idle.seconds }
            b.server.pushDesk.set(order, owner: b.owner)
            let id = try! b.server.open(command: "sleep 60", env: [:], cwd: b.home.path)
            b.server.pushDesk.told(id, by: b.owner)
            return id
        }
        func hook(_ event: String, _ tool: String? = nil) {
            b.server.sync { b.server.board.apply(.hook(HookEvent(agent: .claude, event: event, message: "Bash: ls", tool: tool)), to: id) }
        }
        hook("UserPromptSubmit")
        hook("PermissionRequest", "Bash")
        hook("PostToolUse")
        idle.seconds = 500
        try await Task.sleep(nanoseconds: 1_800_000_000)
        #expect(relay.all.isEmpty, "answered at the Mac")
        idle.seconds = 119.5
        hook("PermissionRequest", "Bash")
        idle.seconds = 500
        #expect(await eventually(5) { relay.all.count == 1 })
    }

    /// The Mac leaves out what it hears was told: it hears so only of notes a phone got, and of each once.
    @Test func theMacHearsOnlyOfNotesThatWentOut() async throws {
        let b = try Box()
        defer { b.stop() }
        final class Answers: @unchecked Sendable {
            private let lock = NSLock()
            private var code = 400, count = 0
            var tries: Int { lock.withLock { count } }
            func answer(_ code: Int) { lock.withLock { self.code = code } }
            func next() -> Int { lock.withLock { count += 1; return code } }
        }
        let relay = Answers()
        var settings = PushSettings()
        settings.on = true
        func phone(_ expires: Date? = nil) -> PushOrder.Phone {
            .init(id: UUID(), target: .init(token: String(repeating: "ab", count: 32), sandbox: false, key: PushSeal.newKey()), full: true, expires: expires)
        }
        func order(_ phones: PushOrder.Phone...) -> PushOrder { PushOrder(relay: URL(string: "https://push.example.com")!, settings: settings, machine: "box", phones: phones) }
        b.server.sync {
            b.server.pushSender = PushSender { _, _ in .success(relay.next()) }
            (b.server.pushDesk.offerTime, b.server.pushDesk.grace) = (0.1, 0)
        }
        func set(_ c: TestClient, _ o: PushOrder) { _ = c.waitReply(c.request(["t": "push", "owner": b.owner, "order": BotWire.object(o)!])) }
        func write(_ text: String) { b.server.sync { b.server.pushDesk.wrote(b.bot, text, room: b.bot.id, channel: nil, owner: b.owner) } }
        func said(_ c: TestClient) -> [String?] { c.pushed("push-sent").map { $0["said"] as? String } }
        func mark(_ text: String) -> String { PushNote(title: "", body: text).mark }

        // Connected, but it takes nothing (asleep, or the app hangs). The relay refuses, then nobody may hear it, then it goes out.
        var c: TestClient? = try b.mac()
        set(c!, order(phone()))
        write("refused")
        #expect(await eventually(5) { relay.tries == 1 })
        set(c!, order(phone(.distantPast)))
        write("for nobody")
        #expect(c!.until { _ in c!.pushed("push-offer").count == 2 })
        try await Task.sleep(nanoseconds: 300_000_000)
        relay.answer(200)
        set(c!, order(phone(), phone()))
        write("sent")
        #expect(c!.until { _ in !c!.pushed("push-sent").isEmpty })
        #expect(await eventually(5) { relay.tries == 3 })
        #expect(said(c!) == [mark("sent")])
        // Away: the same, once it is back.
        c = nil
        #expect(await eventually(5) { b.server.sync { b.server.botClient(b.owner) == nil } })
        relay.answer(400)
        write("refused again")
        #expect(await eventually(5) { relay.tries == 5 })
        let back = try b.mac()
        set(back, order(phone(), phone()))
        relay.answer(200)
        write("sent again")
        #expect(back.until { _ in !back.pushed("push-sent").isEmpty })
        #expect(said(back) == [mark("sent again")])
    }
}
