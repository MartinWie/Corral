import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

/// Agents of their own as bots, with a script that speaks as Hermes does.
@MainActor
@Suite struct BotLinksTests {
    let f = Fixture.withHooks { $0.notifications = true }
    var m: SessionManager { f.manager }
    var bots: BotManager { f.manager.bots }
    var home: URL { f.dir.appendingPathComponent("home") }
    var log: [String] { ((try? String(contentsOf: home.appendingPathComponent("log"), encoding: .utf8)) ?? "").components(separatedBy: "\n") }

    static let agent = #"""
    #!/usr/bin/python3
    import json, os, sys
    home = os.environ["HOME"]
    def note(t): open(home + "/log", "a").write(t.replace("\n", "|") + "\n")
    def send(m): sys.stdout.write(json.dumps({"jsonrpc": "2.0", **m}) + "\n"); sys.stdout.flush()
    def options(): return [{"id": "effort", "name": "Effort", "type": "select", "currentValue": now, "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]}]
    now, turn = "low", None
    note("start " + " ".join(sys.argv[1:]))
    note("caller " + str(len(os.environ.get("CORRAL_SESSION", ""))))
    slow = os.path.exists(home + "/slow")
    if os.path.exists(home + "/refuse"): sys.exit(1)
    for line in sys.stdin:
        m = json.loads(line); p, method, i = m.get("params", {}), m.get("method"), m.get("id")
        if method is None:
            note("chose " + json.dumps(m["result"]["outcome"]))
            if turn: send({"method": "session/update", "params": {"sessionId": turn[0], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "did it"}}}}); send({"id": turn[1], "result": {"stopReason": "end_turn"}}); turn = None
        elif method == "initialize": send({"id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
        elif method == "session/new":
            if slow: import time; time.sleep(0.4)
            n = len(os.listdir(home)); s = "s%d" % n; open(home + "/" + s, "w"); note("new " + s); send({"id": i, "result": {"sessionId": s, "configOptions": options()}})
        elif method == "session/load":
            if slow: import time; time.sleep(0.4)
            note("load " + p["sessionId"]); send({"id": i, "result": {"configOptions": options()} if os.path.exists(home + "/" + p["sessionId"]) else None})
        elif method == "session/set_config_option": now = p["value"]; note("set " + now); send({"id": i, "result": {"configOptions": options()}})
        elif method == "session/cancel": note("cancel"); send({"id": turn[1], "result": {"stopReason": "cancelled"}}); turn = None
        elif method == "session/prompt":
            s, text = p["sessionId"], p["prompt"][0]["text"]; note(s + " told " + text)
            last = text.split("\n")[-1]
            if "fail" in last: sys.stderr.write("no model\n"); sys.stderr.flush(); os._exit(1)
            if "lost" in last and not os.path.exists(home + "/lost"): open(home + "/lost", "w"); send({"id": i, "error": {"code": 1, "message": "not_found"}}); continue
            if "ask" in last or "wait" in last:
                turn = (s, i)
                if "ask" in last: send({"id": 77, "method": "session/request_permission", "params": {"sessionId": s, "toolCall": {"toolCallId": "t", "title": "terminal", "rawInput": {"question": "Which?"} if "which" in last else {"command": "ls\u200b"}}, "options": [{"optionId": "y", "name": "Once", "kind": "allow_once"}, {"optionId": "n", "name": "No", "kind": "reject_once"}]}})
                continue
            send({"method": "session/update", "params": {"sessionId": s, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "re: " + last}}}})
            send({"id": i, "result": {"stopReason": "end_turn"}})
    """#

    init() throws {
        let bin = home.appendingPathComponent(".local/bin"), files = FileManager.default
        for d in [bin, home.appendingPathComponent(".hermes")] { try files.createDirectory(at: d, withIntermediateDirectories: true) }
        let program = bin.appendingPathComponent("hermes")
        try Self.agent.write(to: program, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: program.path)
        // Neither this Mac's agents nor its Docker.
        let env = ["PATH": "/usr/bin:/bin", "HOME": home.path]
        bots.links.environment = { env }
    }

    var connection: BotConnection { BotConnection(kind: .hermes, program: home.path + "/.local/bin/hermes", folder: home.path + "/.hermes") }
    func hermes(_ name: String = "Cora", _ change: (inout Bot) -> Void = { _ in }) throws -> Bot {
        var b = Bot(name: name)
        b.connection = connection
        change(&b)
        try bots.save(b)
        return bots.bot(b.id)!
    }
    func texts(_ p: BotPlace) -> [String] { bots.messages(p).map(\.text) }
    func work(_ p: BotPlace) -> BotManager.Work? { bots.seats(p).first.flatMap(bots.work) }

    @Test func itAnswersInOneConversation() async throws {
        defer { f.cleanup() }
        let b = try hermes { $0.connection?.options = ["effort": "high"] }, place = BotPlace(room: b.id)
        #expect(b.unsent == nil && bots.describe(b) == "Hermes" && bots.access(b) == .full)
        bots.post("hello", in: place)
        #expect(bots.activity(b.id) == .working)
        await waitUntil { texts(place).count == 2 && work(place) == nil }
        bots.post("/reset", in: place)
        await waitUntil { texts(place).count == 4 }
        #expect(texts(place) == ["hello", "re: hello", "/reset", "re: /reset"])
        #expect(m.workspace.sessions.isEmpty && bots.unread(b.id) == 2)
        // The chosen setting first, where it is once, and nothing that reads as one of its commands.
        let first = log.filter { !$0.isEmpty && $0 != "caller 36" }
        #expect(log.contains("caller 36"))
        #expect(first.count == 5 && first[0] == "start acp" && first[2] == "set high" && first[3].contains("told You are in a chat") && first[3].hasSuffix("|hello") && first[4].hasSuffix("told The user:|/reset"), "\(first)")

        // Disconnected meanwhile: the same conversation again.
        bots.links.drop(b.id)
        bots.post("still there?", in: place)
        await waitUntil { texts(place).count == 6 }
        let session = try #require(bots.seats(place).first?.conversation)
        #expect(log.contains("load \(session)") && log.contains("\(session) told still there?"))

        // It lost that one: a new one gets what was said.
        try FileManager.default.removeItem(at: home.appendingPathComponent(session))
        bots.links.drop(b.id)
        bots.post("and now?", in: place)
        await waitUntil { texts(place).count == 8 }
        #expect(log.last { $0.contains("told") }?.contains("Said here before") == true)

        // What it may not have got comes with the next message.
        bots.post("fail", in: place)
        await waitUntil { texts(place).last?.contains("no model") == true }
        bots.post("again", in: place)
        await waitUntil { texts(place).last == "re: again" }
        #expect(log.last { $0.contains("told") }?.contains("> fail") == true)
    }

    /// Files go into its container; what can't go there is said, unless it fits into the message.
    @Test func filesGoIntoItsContainer() async throws {
        defer { f.cleanup() }
        let docker = home.appendingPathComponent("bin/docker"), old = BotManager.askAgain
        defer { BotManager.askAgain = old }
        try FileManager.default.createDirectory(at: docker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        # Stands in for Docker: the container is this machine, with a folder of its own for what is put there.
        [ -f "$HOME/broken" ] && exit 1
        shift
        while :; do case $1 in -i) shift;; -u) shift 2;; *) break;; esac; done
        shift
        [ "$1" = sh ] && exec sh -c "$3" sh "$HOME/box" "$6" "$7" "$8"
        exec "$@"
        """#.utf8).write(to: docker)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
        let env = ["PATH": home.path + "/bin:/usr/bin:/bin", "HOME": home.path]
        bots.links.environment = { env }
        let b = try hermes {
            $0.connection?.container = "box"
            $0.connection?.user = "10"
        }, place = BotPlace(room: b.id)
        func attach(_ name: String, _ data: Data) throws -> AttachedFile {
            let file = try #require(AttachedFile(root: bots.attachments.root, id: AttachedFile.newId(), name: name))
            try bots.attachments.adopt(data, as: file)
            return file
        }
        let files = [try attach("plan.pdf", Data([1, 0, 2])), try attach("notes.txt", Data("Buy milk.".utf8))]
        bots.post(AttachedFile.message(files.map { $0.mention(agent: nil) }, "read"), in: place)
        await waitUntil { texts(place).last == "re: read" }
        let told = try #require(log.last { $0.contains("told") })
        for f in files {
            #expect(told.contains("\"/tmp/corral-10/attachments/\(f.id)/\(f.name)\""), "\(told)")
            #expect(try Data(contentsOf: home.appendingPathComponent("box/\(f.id)/\(f.name)")) == Data(contentsOf: URL(fileURLWithPath: f.path)))
        }
        #expect(!texts(place).contains { $0.contains("gets only the name") })
        FileManager.default.createFile(atPath: home.path + "/broken", contents: nil)
        let more = try attach("more.pdf", Data([1, 0, 2]))
        bots.post(AttachedFile.message([more.mention(agent: nil)], "and this"), in: place)
        await waitUntil { texts(place).last == "re: [more.pdf] and this" }
        #expect(texts(place).contains { $0.contains("gets only the name of “more.pdf”") } && log.last { $0.contains("told") }?.contains("[more.pdf] and this") == true, "\(texts(place))")
    }

    @Test func itAsksAndStops() async throws {
        defer { f.cleanup() }
        let b = try hermes(), place = BotPlace(room: b.id)
        bots.post("ask", in: place)
        await waitUntil { bots.activity(b.id) == .needsInput }
        guard case .waiting(let prompt)? = work(place) else { Issue.record("no prompt"); return }
        #expect(prompt.canAllow && prompt.answers == nil && prompt.text.contains("command: ls\u{FFFD}"))
        #expect(bots.talking == 0)
        let seat = try #require(bots.seats(place).first)
        #expect(!bots.answer(seat, BotPrompt(text: prompt.text, token: "old", canAllow: true), allow: true))
        #expect(bots.answer(seat, prompt, allow: true))
        await waitUntil { texts(place).last == "did it" }
        #expect(log.contains { $0.contains(#""optionId": "y""#) })

        // Stopped: the next message waits until it has let go.
        bots.post("wait", in: place)
        await waitUntil { log.contains { $0.hasSuffix("told wait") } }
        bots.post("next", in: place)
        #expect(bots.seats(place).first?.queue.count == 1)
        bots.stop(place)
        #expect(texts(place).last == "Stopped." && work(place) == nil)
        bots.post("go on", in: place)
        await waitUntil { texts(place).last == "re: go on" }
        #expect(log.contains("cancel"))

        // Nobody writes: disconnected, and connected again with the next message.
        // A question has answers instead.
        bots.post("ask which", in: place)
        await waitUntil { bots.activity(b.id) == .needsInput }
        guard case .waiting(let question)? = work(place) else { Issue.record("no question"); return }
        #expect(question.answers == ["Once"] && !question.canAllow && !bots.answer(seat, question, .pick(1)))
        #expect(m.phoneBots(["cmd": "bot-chat", "room": b.id.uuidString], from: nil)?.description.contains("Once") == true)
        #expect(bots.answer(seat, question, .pick(0)))
        await waitUntil { work(place) == nil }

        // It lost the conversation: a new one that hears what was said.
        bots.post("lost", in: place)
        await waitUntil { texts(place).last == "re: lost" }
        #expect(log.last { $0.contains("told") }?.contains("Said here before") == true)

        bots.links.drop(b.id)
        bots.links.idleClose = 0.05
        bots.post("one", in: place)
        await waitUntil { texts(place).last == "re: one" }
        try await Task.sleep(for: .milliseconds(300))
        bots.post("two", in: place)
        await waitUntil { texts(place).last == "re: two" }
        #expect(log.count { $0 == "start acp" } == 3, "\(log)")
        bots.delete(bot: b.id)
        #expect(FileManager.default.fileExists(atPath: connection.program))
    }

    @Test func itIsReadyBeforeThereIsAMessage() async throws {
        defer { f.cleanup() }
        let b = try hermes(), place = BotPlace(room: b.id), files = FileManager.default
        func starts() -> Int { log.count { $0 == "start acp" } }
        // Nothing said yet: connected, but no empty conversation.
        bots.opened(place)
        await waitUntil { starts() == 1 }
        bots.post("one", in: place)
        await waitUntil { texts(place).last == "re: one" }
        #expect(starts() == 1 && log.count { $0.hasPrefix("new ") } == 1)

        // Opened on a phone: the conversation is there before the message.
        bots.links.drop(b.id)
        _ = m.phoneBots(["cmd": "bot-chat", "room": b.id.uuidString, "seen": true], from: nil)
        await waitUntil { log.contains { $0.hasPrefix("load ") } }
        #expect(texts(place).count == 2)
        bots.post("two", in: place)
        await waitUntil { texts(place).last == "re: two" }
        // A message while it loads waits for that.
        bots.links.drop(b.id)
        files.createFile(atPath: home.path + "/slow", contents: nil)
        bots.opened(place)
        bots.opened(place)
        bots.post("three", in: place)
        await waitUntil { texts(place).last == "re: three" }
        #expect(starts() == 3 && log.count { $0.hasPrefix("load ") } == 2 && log.count { $0.hasPrefix("new ") } == 1, "\(log)")
        // Stopped before it was told: it never hears of it.
        bots.links.drop(b.id)
        bots.opened(place)
        bots.post("never", in: place)
        bots.stop(place)
        bots.post("four", in: place)
        await waitUntil { texts(place).last == "re: four" }
        #expect(!log.contains { $0.hasSuffix("told never") })

        // Open on the Mac it stays, as long as someone is there.
        f.effects.active = true
        bots.links.drop(b.id)
        bots.links.idleClose = 0.1
        bots.onScreen = { .chat(place) }
        let before = starts()
        bots.seeShown(place)
        await waitUntil { starts() == before + 1 }
        try await Task.sleep(for: .milliseconds(1200))
        bots.post("five", in: place)
        await waitUntil { texts(place).last == "re: five" }
        #expect(starts() == before + 1)
        f.effects.idle = 500
        try await Task.sleep(for: .milliseconds(400))
        // Whatever else goes on: nobody looks.
        bots.seeShown(place)
        try await Task.sleep(for: .milliseconds(200))
        #expect(starts() == before + 1)
        bots.post("six", in: place)
        await waitUntil { texts(place).last == "re: six" }
        #expect(starts() == before + 2)

        // It lost the conversation: looking makes no new one, the next message does.
        try await Task.sleep(for: .milliseconds(400))
        let made = log.count { $0.hasPrefix("new ") }
        try files.removeItem(at: home.appendingPathComponent(try #require(bots.seats(place).first?.conversation)))
        bots.opened(place)
        await waitUntil { starts() == before + 3 }
        try await Task.sleep(for: .milliseconds(700))
        #expect(log.count { $0.hasPrefix("new ") } == made)
        bots.post("seven", in: place)
        await waitUntil { texts(place).last == "re: seven" }
        #expect(log.count { $0.hasPrefix("new ") } == made + 1)
        let last = starts()

        // One that doesn't start isn't tried over and over, and only a message says why.
        try await Task.sleep(for: .milliseconds(400))
        bots.links.idleClose = 600
        files.createFile(atPath: home.path + "/refuse", contents: nil)
        for _ in 0..<5 {
            bots.opened(place)
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(starts() == last + 1 && texts(place).last == "re: seven")
    }

    @Test func itJoinsChannelsAndHasTriggers() async throws {
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box", via: "cat")
        m.setHosts([host])
        let b = try hermes(), other = try hermes("Max")
        let channel = BotChannel(name: "team", members: [b.id, other.id], lead: b.id), place = BotPlace(room: channel.id)
        bots.save(channel)
        bots.post("hi", in: place)
        await waitUntil { texts(place).last == "re: hi" }
        #expect(log.last { $0.contains("told") }?.contains("You are in the channel #team in the app Corral, as “Cora”") == true)
        // The bots' own server does nothing with it: its triggers go off here.
        var away = b
        away.host = host.id
        try bots.save(away)
        let t = BotTrigger(bot: b.id, name: "Look", prompt: "x", when: .call)
        bots.save(triggers: [t], of: b.id)
        #expect(bots.triggers.triggers.map(\.id) == [t.id] && !bots.hasTriggers(on: host.id) && bots.bot(b.id)?.unsent == nil)
        // Another agent doesn't know that conversation.
        #expect(bots.seats(place).first { $0.bot == b.id }?.conversation == nil)
    }

    @Test func whatChangesMidTurn() async throws {
        defer { f.cleanup() }
        f.effects.active = false
        let b = try hermes(), channel = BotChannel(name: "team", members: [b.id], lead: b.id), place = BotPlace(room: channel.id), chat = BotPlace(room: b.id)
        bots.save(channel)
        m.setKeepAwake(true)
        // Stopped while its conversation is made: the next message still brings who it is there.
        try Data().write(to: home.appendingPathComponent("slow"))
        bots.post("hello", in: place)
        #expect(bots.talking == 1 && m.isKeepingAwake)
        await waitUntil { log.contains { $0.hasPrefix("start") } }
        bots.stop(place)
        #expect(bots.talking == 0 && !m.isKeepingAwake)
        bots.post("again", in: place)
        await waitUntil { texts(place).last == "re: again" }
        #expect(log.last { $0.contains("told") }?.contains("You are in the channel #team") == true)

        // It asks, twice the same: the user hears of each, and it leaves once it is answered. A click leads there.
        for n in 1...2 {
            bots.post("ask", in: chat)
            await waitUntil { bots.activity(b.id) == .needsInput }
            let note = try #require(f.effects.notes.last)
            #expect(f.effects.notes.count { $0.title == "Cora needs permission" } == n && Notifier.request(note).content.userInfo["room"] as? String == b.id.uuidString)
            guard case .waiting(let p)? = work(chat) else { Issue.record("no prompt"); return }
            #expect(bots.answer(bots.seats(chat)[0], p, allow: false) && f.effects.withdrawn.contains(note.id))
            await waitUntil { work(chat) == nil }
        }

        // The conversation is known while its turn runs, and lost only with another agent; what comes meanwhile waits for that one.
        bots.post("wait", in: chat)
        await waitUntil { log.last { !$0.isEmpty }?.hasSuffix("told wait") == true }
        #expect(bots.seats(chat).first?.conversation != nil)
        let two = home.appendingPathComponent(".local/bin/hermes2")
        try FileManager.default.copyItem(atPath: connection.program, toPath: two.path)
        var other = bots.bot(b.id)!
        other.connection?.program = two.path
        try bots.save(other)
        #expect(bots.seats(chat).first?.conversation == nil)
        bots.post("who?", in: place)
        #expect(bots.seats(place).first?.queue.count == 1)
        bots.stop(chat)
        await waitUntil { texts(place).last == "re: who?" }
        #expect(log.count { $0 == "start acp" } == 2 && bots.seats(chat).first?.conversation == nil)

        // Out of the channel: it stops there.
        bots.post("wait", in: place)
        await waitUntil { log.last { !$0.isEmpty }?.hasSuffix("wait") == true }
        var left = channel
        left.members = []
        bots.save(left)
        await waitUntil { log.last { !$0.isEmpty } == "cancel" }
        #expect(bots.talking == 0)
    }

    /// Looking for a connected agent, starting it and reading its files: on the host, by its own way in.
    @Test func whatRunsOnAHostGoesThroughItsWayIn() async throws {
        defer { f.cleanup() }
        let log = home.appendingPathComponent("way-in")
        let host = RemoteHost(name: "box", target: "box", via: "printf '%s\\n' \"$3\" >> \(shellQuote(log.path)); exit 1")
        m.setHosts([host])
        func ran(_ script: String) -> Bool { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains(script) }
        let marker = home.appendingPathComponent("ran-here").path
        let read = try #require(bots.links.reader("touch \(shellQuote(marker))", on: host.id))
        #expect(await read(5).status == 1)
        #expect(ran("ran-here"))
        let client = try #require(bots.links.client("touch \(shellQuote(marker)); exec agent", on: host.id))
        client.open(nil, orNew: true, folder: "/", choices: [:], tries: 1) { _ in }
        await waitUntil { ran("exec agent") }
        #expect(ran("exec agent") && !FileManager.default.fileExists(atPath: marker))
    }

    @Test func aServerGetsNothingOfThisMac() async throws {
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box", via: "cat")
        m.setHosts([host])
        m.setControl(true)
        m.setUnrestrictedSpawn(.allow)
        _ = try hermes { $0.host = host.id }
        func add(_ when: BotTrigger.When, from: UUID?) -> [String: Any] {
            var reply: [String: Any] = [:]
            _ = m.handleControl(["cmd": "bot", "action": "trigger-add", "name": "Cora", "trigger": "t\(bots.triggers.triggers.count)", "prompt": "x", "when": BotWire.object(when) as Any], from: from) { reply = $0 }
            return reply
        }
        for when in [BotTrigger.When.output(command: "id", minutes: 15), .file("/etc")] {
            let r = add(when, from: host.id)
            #expect((r["error"] as? String)?.contains("run on the user's Mac") == true, "\(r)")
        }
        #expect(bots.triggers.triggers.isEmpty)
        #expect(add(.call, from: host.id)["ok"] as? Bool == true)
    }

    @Test(.ownsGlobals) func theFormsFindAndSetIt() async throws {
        defer { f.cleanup() }
        let kinds = BotKindForm()
        #expect(kinds.chosen == nil && kinds.buttons.map(\.title) == ["Corral", "Hermes", "OpenClaw"])
        kinds.picked(kinds.buttons[1])
        #expect(kinds.chosen == .hermes)

        let form = ConnectedBotEditor(bots, bot: nil, kind: .hermes)
        #expect(form.save()?.contains("No Hermes is chosen") == true && form.status.stringValue.contains("Looking for Hermes on This Mac"))
        await waitUntil { form.agent.isEnabled }
        #expect(form.found == [connection] && form.status.stringValue.isEmpty)
        form.show(page: ConnectedBotEditor.settingsPage)
        form.tabChanged()
        await waitUntil { form.popups["effort"] != nil }
        let popup = try #require(form.popups["effort"])
        #expect(popup.itemTitles == ["As in Hermes (Low)", "Low", "High"] && popup.indexOfSelectedItem == 0)
        popup.selectItem(at: 2)
        #expect(form.save() == nil)
        let b = try #require(bots.bots.first)
        #expect(b.name == "Hermes" && b.connection?.options == ["effort": "high"] && BotMark.symbol(b) == "builtin:hermes")

        // Through its sheet: what is chosen there is saved with it.
        Presenter.alert = { alert, _, done in
            guard let form = alert.accessoryView as? ConnectedBotEditor else { return done(.alertSecondButtonReturn) }
            Task { @MainActor in
                form.show(page: ConnectedBotEditor.settingsPage)
                form.tabChanged()
                await waitUntil { form.popups["effort"] != nil }
                form.popups["effort"]?.selectItem(at: 1)
                done(.alertFirstButtonReturn)
            }
        }
        let sheets = BotEditing(bots, window: { nil })
        sheets.edit(room: b.id)
        await waitUntil { bots.bot(b.id)?.connection?.options == ["effort": "low"] }
        #expect(bots.bot(b.id)?.connection?.options == ["effort": "low"] && sheets.bots === bots)
        try bots.save(b)

        // One it no longer offers goes with the next save.
        var old = b
        old.connection?.options = ["effort": "max", "gone": "x"]
        let fix = ConnectedBotEditor(bots, bot: old, kind: .hermes)
        await waitUntil { fix.status.stringValue.isEmpty }
        fix.show(page: ConnectedBotEditor.settingsPage)
        fix.tabChanged()
        await waitUntil { fix.popups["effort"] != nil }
        // Asked once per form.
        let looks = log.count { $0.hasPrefix("new") }
        fix.agentChanged()
        #expect(fix.popups["effort"] != nil && log.count { $0.hasPrefix("new") } == looks)
        #expect(fix.save() == nil && bots.bot(b.id)?.connection?.options == [:])
        try bots.save(b)

        // Opened again without looking at its settings: they stay. And so while it can't be found.
        try FileManager.default.removeItem(atPath: connection.program)
        let again = ConnectedBotEditor(bots, bot: b, kind: .hermes)
        await waitUntil { again.status.stringValue.contains("isn't running") }
        again.name.stringValue = "Cora"
        #expect(again.save() == nil && bots.bot(b.id)?.connection?.options == ["effort": "high"] && bots.bot(b.id)?.name == "Cora")

        let none = ConnectedBotEditor(bots, bot: nil, kind: .openclaw)
        await waitUntil { none.status.stringValue.contains("No OpenClaw found") }
        #expect(none.save() != nil)

        // Its own settings aren't the command's to change.
        m.setControl(true)
        var reply: [String: Any] = [:]
        _ = m.handleControl(["cmd": "bot", "action": "edit", "name": "Cora", "soul": "x"]) { reply = $0 }
        #expect((reply["error"] as? String)?.contains("settings of its own") == true)

        let page = BotsPage(bots)
        page.open(BotPlace(room: b.id), focus: false)
        #expect(page.header.toggle.isHidden && !page.header.mark.isHidden && page.header.mark.toolTip == "Hermes")
    }
}
