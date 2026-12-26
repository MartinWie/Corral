import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

/// Agents of their own as bots, with a script that speaks as Hermes does.
@MainActor
@Suite struct BotLinksTests {
    let f = Fixture.withHooks()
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
    for line in sys.stdin:
        m = json.loads(line); p, method, i = m.get("params", {}), m.get("method"), m.get("id")
        if method is None:
            note("chose " + json.dumps(m["result"]["outcome"]))
            if turn: send({"method": "session/update", "params": {"sessionId": turn[0], "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "did it"}}}}); send({"id": turn[1], "result": {"stopReason": "end_turn"}}); turn = None
        elif method == "initialize": send({"id": i, "result": {"protocolVersion": 1, "agentCapabilities": {"loadSession": True}}})
        elif method == "session/new":
            n = len(os.listdir(home)); s = "s%d" % n; open(home + "/" + s, "w"); note("new " + s); send({"id": i, "result": {"sessionId": s, "configOptions": options()}})
        elif method == "session/load": note("load " + p["sessionId"]); send({"id": i, "result": {"configOptions": options()} if os.path.exists(home + "/" + p["sessionId"]) else None})
        elif method == "session/set_config_option": now = p["value"]; note("set " + now); send({"id": i, "result": {"configOptions": options()}})
        elif method == "session/cancel": note("cancel"); send({"id": turn[1], "result": {"stopReason": "cancelled"}}); turn = None
        elif method == "session/prompt":
            s, text = p["sessionId"], p["prompt"][0]["text"]; note(s + " told " + text)
            if "fail" in text: sys.stderr.write("no model\n"); sys.stderr.flush(); os._exit(1)
            if "ask" in text or "wait" in text:
                turn = (s, i)
                if "ask" in text: send({"id": 77, "method": "session/request_permission", "params": {"sessionId": s, "toolCall": {"toolCallId": "t", "title": "terminal", "rawInput": {"command": "ls"}}, "options": [{"optionId": "y", "name": "Once", "kind": "allow_once"}, {"optionId": "n", "name": "No", "kind": "reject_once"}]}})
                continue
            send({"method": "session/update", "params": {"sessionId": s, "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "re: " + text.split("\n")[-1]}}}})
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
        // The chosen setting first, no introduction, and nothing that reads as one of its commands.
        let first = log.filter { !$0.isEmpty }
        #expect(first.count == 5 && first[0] == "start acp" && first[2] == "set high" && first[3].hasSuffix("told hello") && first[4].hasSuffix("told The user:|/reset"), "\(first)")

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

    @Test func itAsksAndStops() async throws {
        defer { f.cleanup() }
        let b = try hermes(), place = BotPlace(room: b.id)
        bots.post("ask", in: place)
        await waitUntil { bots.activity(b.id) == .needsInput }
        guard case .waiting(let prompt)? = work(place) else { Issue.record("no prompt"); return }
        #expect(prompt.canAllow && prompt.text.contains("command: ls"))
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
        bots.links.idleClose = 0.05
        bots.post("one", in: place)
        await waitUntil { texts(place).last == "re: one" }
        try await Task.sleep(for: .milliseconds(300))
        bots.post("two", in: place)
        await waitUntil { texts(place).last == "re: two" }
        #expect(log.count { $0 == "start acp" } == 2)
        bots.delete(bot: b.id)
        #expect(FileManager.default.fileExists(atPath: connection.program))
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
        #expect(b.name == "Hermes" && b.connection?.options == ["effort": "high"] && BotMark.symbol(b) == "bird.fill")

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
