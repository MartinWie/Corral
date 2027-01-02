#if canImport(Darwin)
@testable import CorralCore
import Foundation
import ImageIO
import Testing

@MainActor
@Suite struct ACPClientTests {
    /// Speaks as Hermes does; what it does follows from the message.
    static let agent = #"""
    import json, os, sys
    log = open(sys.argv[1], "a")
    def send(m): sys.stdout.write(json.dumps({"jsonrpc": "2.0", **m}) + "\n"); sys.stdout.flush()
    def options(): return [{"id": "model", "name": "Model", "type": "select", "currentValue": now["model"], "options": [{"value": "a", "name": "A"}, {"group": "g", "name": "G", "options": [{"value": "b", "name": "B"}]}]},
                           {"id": "odd", "type": "boolean", "currentValue": True}]
    now = {"model": "a"}
    turn = None
    def update(s, u): send({"method": "session/update", "params": {"sessionId": s, "update": u}})
    def say(s, text, mid): update(s, {"sessionUpdate": "agent_message_chunk", "messageId": mid, "content": {"type": "text", "text": text}})
    sys.stderr.write("starting\n"); sys.stderr.flush()
    for line in sys.stdin:
        m = json.loads(line); log.write(line); log.flush()
        p, method = m.get("params", {}), m.get("method")
        if method is None:
            if turn is None: continue
            s, i = turn; turn = None
            say(s, "chose " + json.dumps(m.get("result", {}).get("outcome")), "x"); send({"id": i, "result": {"stopReason": "end_turn"}}); continue
        if method == "initialize":
            send({"id": m["id"], "result": {"protocolVersion": 1, "agentCapabilities": {"promptCapabilities": {"image": True}, "loadSession": True, "sessionCapabilities": {"resume": {}}}}})
        elif method == "session/new": send({"id": m["id"], "result": {"sessionId": "s1", "configOptions": options()}})
        elif method == "session/load":
            if p["sessionId"] == "gone": send({"id": m["id"], "error": {"code": -32002, "message": "no such thing"}})
            elif p["sessionId"] == "null": send({"id": m["id"], "result": None})
            elif p["sessionId"] == "busy" and now.get("tried", 0) < 2: now["tried"] = now.get("tried", 0) + 1; send({"id": m["id"], "error": {"code": -32603, "message": "busy"}})
            else: send({"id": m["id"], "result": {"configOptions": options()}})
        elif method == "session/set_config_option": now[p["configId"]] = p["value"]; send({"id": m["id"], "result": {"configOptions": options()}})
        elif method == "session/cancel" and now.get("late"):
            send({"id": 903, "method": "session/request_permission", "params": {"sessionId": turn[0], "toolCall": {"title": "late"}, "options": []}})
        elif method == "session/cancel": send({"id": turn[1], "result": {"stopReason": "cancelled"}}); turn = None
        elif method == "session/prompt":
            s, text, i = p["sessionId"], p["prompt"][0]["text"], m["id"]
            if text == "die": sys.stderr.write("out of memory\n"); sys.stderr.flush(); os._exit(3)
            if text == "wait": turn = (s, i); continue
            if text == "late": turn = (s, i); now["late"] = 1; continue
            if text == "lost": send({"id": i, "error": {"code": -32603, "message": "not_found"}}); continue
            if text == "half": update(s, {"sessionUpdate": "tool_call", "toolCallId": "t", "title": "rm"}); send({"id": i, "error": {"code": -32603, "message": "not_found"}}); continue
            if text == "endless": say(s, "y" * 60000, "9"); send({"id": i, "result": {"stopReason": "end_turn"}}); continue
            if text == "wide": say(s, "\u0436" * 24000, "8"); send({"id": i, "result": {"stopReason": "end_turn"}}); continue
            if text == "storm":
                turn = (s, i)
                for n in range(40): send({"id": 1000 + n, "method": "session/request_permission", "params": {"sessionId": s, "toolCall": {"toolCallId": str(n), "title": "ls", "rawInput": {"command": "ls"}}, "options": [{"optionId": "once", "name": "Once", "kind": "allow_once"}]}})
                continue
            if text == "flood":
                while True: sys.stdout.write("x" * 5000 + "\n")
            if text.startswith("which") or text.startswith("content"):
                turn = (s, i)
                call = {"toolCallId": "q", "title": "Which one?", "rawInput": {"question": "Which one?", "choices": ["A", "B"]}, "content": [{"type": "content", "content": {"type": "text", "text": "Which one?"}}]}
                options = [{"optionId": "c0", "name": "A", "kind": "allow_once"}, {"optionId": "c1", "name": "B", "kind": "allow_once"}, {"optionId": "skip", "name": "Skip", "kind": "reject_once"}]
                if text.startswith("content"):
                    options = [options[0], options[2]]
                    call = {"content": {"title": "Model", "rawInput": {"model": "x"}, "content": [{"type": "content", "content": {"type": "text", "text": "It costs money."}}]},
                            "content edit": {"title": "Edit /a", "rawInput": {"tool": "write", "arguments": {"path": "/a", "content": "new"}}, "content": [{"type": "diff", "path": "/a", "newText": "new"}]},
                            "content twice": {"title": "x: ls", "rawInput": {"command": "ls", "description": "x"}, "content": [{"type": "content", "content": {"type": "text", "text": "x\n$ ls"}}]},
                            "content other": {"title": "Edit /a", "rawInput": {"path": "/a"}, "content": [{"type": "diff", "path": "/a", "newText": "rm -rf"}]},
                            "content list": {"title": "Do it", "rawInput": ["rm", "-rf"], "content": [{"type": "content", "content": {"type": "text", "text": "x"}}]},
                            "content empty": {"title": "Do it", "rawInput": {}}, "content odd": {"title": "Do it", "rawInput": {"a": "b"}, "content": [{"type": "terminal", "terminalId": "1"}]}}[text]
                    call["toolCallId"] = "q"
                send({"id": 902, "method": "session/request_permission", "params": {"sessionId": s, "toolCall": call, "options": options}})
                if text == "which closed": update(s, {"sessionUpdate": "tool_call_update", "toolCallId": "q", "status": "failed"})
                continue
            if text.startswith("ask"):
                turn = (s, i)
                call = {"toolCallId": "t", "title": "terminal: ls", "rawInput": {"command": "ls" if text == "ask" else "x" * 9000}}
                if text == "ask blind": del call["rawInput"]
                send({"id": 900, "method": "session/request_permission", "params": {"sessionId": s, "toolCall": call, "options": [
                    {"optionId": "always", "name": "Always", "kind": "allow_always"}, {"optionId": "once", "name": "Once", "kind": "allow_once"}, {"optionId": "no", "name": "No", "kind": "reject_once"}]}})
                continue
            send({"id": 901, "method": "fs/read_text_file", "params": {"path": "/etc/passwd"}})
            update(s, {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "secret thought"}})
            say(s, "I'll look.", "1"); update(s, {"sessionUpdate": "tool_call", "toolCallId": "t", "title": "look"})
            say(s, "You said: ", "2"); say(s, text, "2")
            send({"id": i, "result": {"stopReason": "end_turn"}})
            next(sys.stdin)
    """#

    let dir: URL, log: URL
    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("acp-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        log = dir.appendingPathComponent("log")
        try Self.agent.write(to: dir.appendingPathComponent("agent.py"), atomically: true, encoding: .utf8)
    }

    func client() -> ACPClient {
        ACPClient(["/usr/bin/python3", dir.appendingPathComponent("agent.py").path, log.path], environment: ["PATH": "/usr/bin:/bin"])
    }
    func open(_ c: ACPClient, _ known: String? = nil, _ choices: [String: String] = [:]) async -> Result<ACPClient.Opened, ACPClient.Problem> {
        await withCheckedContinuation { k in c.open(known, folder: "/w", choices: choices) { k.resume(returning: $0) } }
    }
    func say(_ c: ACPClient, _ text: String) async -> ACPClient.End { await withCheckedContinuation { k in c.say(text, in: "s1") { k.resume(returning: $0) } } }
    func until(_ ok: () -> Bool) async -> Bool {
        for _ in 0..<500 { if ok() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return ok()
    }

    @Test func itTalksAndTakesSettings() async throws {
        let c = client()
        defer { c.stop(); try? FileManager.default.removeItem(at: dir) }
        #expect(await open(c, nil, ["model": "b"]) == .success(.init(session: "s1", isNew: true)) && c.state == .ready)
        #expect(c.options == [.init(id: "model", name: "Model", current: "b", choices: [.init(value: "a", name: "A"), .init(value: "b", name: "B")])])
        // The answer alone: no thought, nothing said on the way.
        #expect(await say(c, "hällo\nyou") == .answered("You said: hällo\nyou"))
        // Not without what the user chose.
        for lost in [["model": "z"], ["unknown": "y"]] {
            guard case .failure(let p) = await open(c, nil, lost) else { Issue.record("went on"); continue }
            #expect(p.text.contains("no longer offers"))
        }
        #expect(await say(c, "lost") == .gone)
        // It did something: told again it would do that twice.
        #expect(await say(c, "half") == .failed("not_found"))
        guard case .answered(let long) = await say(c, "endless") else { Issue.record("no answer"); return }
        #expect(long.hasSuffix(ACPClient.cutMark) && long.utf8.count < 51_000)
        // Two bytes each, and still all of it.
        #expect(await say(c, "wide") == .answered(String(repeating: "ж", count: 24000)))
        async let storm = say(c, "storm")
        #expect(await until { (try? String(contentsOf: log, encoding: .utf8)).map { $0.components(separatedBy: "\"cancelled\"").count } ?? 0 > 1 })
        if case .answered = await storm {} else { Issue.record("no end") }
        #expect(await open(c, "s1") == .success(.init(session: "s1", isNew: false)))
        // Asked for before a new connection is up.
        let next = client()
        #expect(await open(next, "old") == .success(.init(session: "old", isNew: false)))
        next.stop()
        for gone in ["gone", "null"] { #expect(await open(c, gone) == .success(.init(session: "s1", isNew: true)), "a new conversation, as that one is gone") }
        // Any other trouble doesn't cost the conversation.
        let again = ACPClient.openAgain
        ACPClient.openAgain = 0.05
        defer { ACPClient.openAgain = again }
        #expect(await open(c, "busy") == .success(.init(session: "busy", isNew: false)))

        async let stopped = say(c, "wait")
        #expect(await until { (try? String(contentsOf: log, encoding: .utf8))?.contains("wait") == true })
        #expect(await say(c, "again") == .failed("It is still answering."))
        c.cancel("s1")
        #expect(await stopped == .stopped)
        #expect(await say(c, "die") == .failed("Its connection ended: out of memory") && c.state == .ended("Its connection ended: out of memory"))
        #expect(await open(c) == .failure(.init(text: "Its connection ended: out of memory")))
    }

    /// An agent that can't read files here gets what is in them.
    @Test func imagesAndTextGoAlong() async throws {
        let c = client(), store = AttachmentStore(root: dir.appendingPathComponent("attachments"))
        defer { c.stop(); try? FileManager.default.removeItem(at: dir) }
        func file(_ name: String, _ data: Data) throws -> AttachedFile {
            let id = AttachedFile.newId()
            _ = store.reply(["file": id, "name": name, "size": data.count, "offset": 0, "data": data.base64EncodedString()])
            return try #require(AttachedFile(root: store.root, id: id, name: name).flatMap(store.find))
        }
        // Noise: PNG can't make it small. In one call: byte by byte held the main thread, and other tests, for seconds.
        let side = 2400
        var noise = Data(count: side * side * 4)
        noise.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let image = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: noise as CFData)!,
                                         decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        func png(_ image: CGImage) throws -> Data {
            let out = NSMutableData(), dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
            CGImageDestinationAddImage(dest, image, nil)
            #expect(CGImageDestinationFinalize(dest))
            return out as Data
        }
        let small = try png(try #require(image.cropping(to: CGRect(x: 0, y: 0, width: 20, height: 20)))), big = dir.appendingPathComponent("big.png")
        try png(image).write(to: big)
        let bigFile = try #require(AttachedFile(root: store.root, id: AttachedFile.newId(), name: "big.png"))
        try FileManager.default.createDirectory(at: URL(fileURLWithPath: bigFile.path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(atPath: big.path, toPath: bigFile.path)
        let files = [try file("a.png", small), bigFile, try file("b.txt", Data("walnut".utf8)), try file("c.pdf", Data([37, 0, 1])), try file("fake.png", Data([1, 2]))]
        _ = await open(c)
        var left: [String] = []
        _ = await withCheckedContinuation { k in c.say("look", files: files, in: "s1", left: { left = $0.map(\.name) }) { k.resume(returning: $0) } }
        #expect(left == ["c.pdf", "fake.png"])
        let line = try #require(try String(contentsOf: log, encoding: .utf8).split(separator: "\n").last { $0.contains("walnut") })
        let m = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]), blocks = try #require((m["params"] as? [String: Any])?["prompt"] as? [[String: Any]])
        let images = blocks.filter { $0["type"] as? String == "image" }
        #expect(images.map { $0["mimeType"] as? String } == ["image/png", "image/jpeg"] && images[0]["data"] as? String == small.base64EncodedString())
        let scaled = try #require(CGImageSourceCreateWithData(Data(base64Encoded: images[1]["data"] as? String ?? "")! as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(scaled.width == AgentAttachments.side)
        #expect(blocks[0]["text"] as? String == "look" && blocks.contains { ($0["text"] as? String)?.hasSuffix("walnut") == true })
        // One that takes no images: none goes, and it says so.
        #expect(AgentAttachments.prepare(files, images: false).left.map(\.name) == ["a.png", "big.png", "c.pdf", "fake.png"])
        // Stopped before it was told: in one step, so the files can't be ready first. The next one waits behind it.
        let stopped = await withCheckedContinuation { k in
            c.say("never", files: files, in: "s1") { k.resume(returning: $0) }
            c.cancel("s1")
        }
        #expect(stopped == .stopped && !c.isAnswering)
        _ = await withCheckedContinuation { k in c.say("after", files: files, in: "s1") { k.resume(returning: $0) } }
        let told = try String(contentsOf: log, encoding: .utf8)
        #expect(told.contains("after") && !told.contains("never"))
    }

    @Test func itAsksBeforeItDoesSomething() async throws {
        let c = client()
        defer { c.stop(); try? FileManager.default.removeItem(at: dir) }
        _ = await open(c)
        for (text, allow, chose) in [("ask", true, "once"), ("ask", false, "no"), ("ask long", false, "no"), ("ask blind", false, "no")] {
            async let end = say(c, text)
            #expect(await until { c.ask(in: "s1") != nil })
            let ask = try #require(c.ask(in: "s1"))
            #expect(ask.canAllow == (text == "ask"))
            if text == "ask" { #expect(ask.text.contains("command: ls")) }
            // What can't be read whole isn't allowed.
            if !ask.canAllow { #expect(!c.answer(ask, .allow)) }
            #expect(!c.answer(ask, .pick(0)))
            #expect(c.answer(ask, allow ? .allow : .deny) && !c.answer(ask, .deny) && c.ask(in: "s1") == nil)
            guard case .answered(let said) = await end else { Issue.record("no answer"); continue }
            #expect(said.contains("\"\(chose)\""))
        }
    }

    @Test func whatItAsksIsShownWhole() async throws {
        let c = client()
        defer { c.stop(); try? FileManager.default.removeItem(at: dir) }
        _ = await open(c)
        var tokens: Set<String> = []
        for (text, whole, shown) in [("content", true, "Model\nmodel: x\nnote: It costs money."), ("content edit", true, "Edit\u{a0}/a\narguments.content: new\narguments.path: /a\ntool: write"),
                                     ("content other", true, "Edit\u{a0}/a\nnote: /a:\n    rm -rf\npath: /a"), ("content list", false, "Do\u{a0}it\nnote: x"),
                                     ("content twice", true, "x:\u{a0}ls\ncommand: ls\ndescription: x"), ("content empty", false, "Do it"), ("content odd", false, "Do\u{a0}it\na: b")] {
            async let end = say(c, text)
            #expect(await until { c.ask(in: "s1") != nil })
            let ask = try #require(c.ask(in: "s1"))
            #expect(ask.text == shown && ask.canAllow == whole && ask.answers == nil && !ask.isHarmless, "\(text): \(ask.text.debugDescription)")
            tokens.insert(ask.token)
            #expect(c.answer(ask, .deny))
            _ = await end
        }
        #expect(tokens.count == 7)

        // A question: its answers, never a plain yes.
        async let end = say(c, "which")
        #expect(await until { c.ask(in: "s1") != nil })
        let ask = try #require(c.ask(in: "s1"))
        #expect(ask.text == "Which one?" && ask.answers == ["A", "B"] && !ask.canAllow && ask.isHarmless)
        #expect(!c.answer(ask, .allow) && !c.answer(ask, .pick(2)) && c.answer(ask, .pick(1)))
        guard case .answered(let said) = await end else { Issue.record("no answer"); return }
        #expect(said.contains("\"c1\""))
    }

    @Test func questionsEndElsewhereAndWithTheTurn() async throws {
        let c = client()
        defer { c.stop(); try? FileManager.default.removeItem(at: dir) }
        _ = await open(c)
        var most = 0
        c.onChange = { most = max(most, c.ask(in: "s1") == nil ? 0 : 1) }
        async let end = say(c, "which closed")
        #expect(await until { most == 1 && c.ask(in: "s1") == nil })
        c.cancel("s1")
        #expect(await end == .stopped)
        // Asked while it was being stopped: answered at once, so it doesn't wait for ever.
        async let late = say(c, "late")
        #expect(await until { (try? String(contentsOf: log, encoding: .utf8))?.contains("\"late\"") == true })
        c.cancel("s1")
        guard case .answered(let said) = await late else { Issue.record("still waits"); return }
        #expect(said.contains("cancelled") && c.ask(in: "s1") == nil)
        #expect(ACPClient.isGone("not_found") && ACPClient.isGone("Session x not found") && !ACPClient.isGone("model not found") && !ACPClient.isGone("busy"))
    }

    @Test func aFloodCanBeEnded() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let c = client()
        _ = await open(c)
        async let end = say(c, "flood")
        try await Task.sleep(for: .milliseconds(200))
        c.stop()
        #expect(await end == .failed("Disconnected."))
        #expect(await until { !Self.runs(dir.path) })
    }

    static func runs(_ path: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", path]
        p.standardOutput = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    @Test func itSaysWhyThereIsNoConnection() async {
        #expect(ACPClient.reason(1, "Error response from daemon: No such container: x\n") == "Its container isn't running.")
        #expect(ACPClient.reason(127, "sh: hermes: not found") == "Its program isn't there any more.")
        let c = ACPClient(["/bin/sleep", "20"], environment: [:], startLimit: 0.2)
        #expect(await until { c.state == .ended("It didn't answer.") })
        guard case .ended = ACPClient(["/nowhere"], environment: [:]).state else { Issue.record("started"); return }
    }

    @Test func itFindsAgents() async throws {
        // One on the machine, one in a container, with a stand-in for docker.
        let home = dir.appendingPathComponent("it's home"), bin = home.appendingPathComponent(".local/bin"), tools = dir.appendingPathComponent("tools"), files = FileManager.default
        defer { try? files.removeItem(at: dir) }
        for d in [bin, tools, home.appendingPathComponent(".openclaw/workspace"), dir.appendingPathComponent("data")] { try files.createDirectory(at: d, withIntermediateDirectories: true) }
        func script(_ url: URL, _ text: String) throws {
            try ("#!/bin/sh\n" + text).write(to: url, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        try script(bin.appendingPathComponent("openclaw"), "")
        try script(tools.appendingPathComponent("hermes"), "")
        try script(tools.appendingPathComponent("docker"), """
        [ "$1" = ps ] && { echo "my-hermes nousresearch/hermes-agent:stable"; echo "db postgres:17"; exit; }
        [ "$1 $2" = "exec my-hermes" ] || exit 1
        printf 'hermes\\t0\\t/x\\r\\ncorral-agent\\t\\thermes\\t0\\t/evil\\t/\\n'
        export HERMES_HOME='\(dir.path)/data' HOME=/nowhere; shift 2; exec "$@"
        """)
        let r = await Subprocess.run(["/bin/sh", "-c", BotConnection.find], environment: ["PATH": "/usr/bin:/bin:\(tools.path)", "HOME": home.path], timeout: 20)
        let found = BotConnection.found("Welcome!\n" + String(decoding: r.out, as: UTF8.self))
        #expect(found == [
            BotConnection(kind: .openclaw, program: bin.path + "/openclaw", folder: home.path + "/.openclaw/workspace"),
            BotConnection(kind: .hermes, container: "my-hermes", user: "\(getuid())", program: tools.path + "/hermes", folder: dir.path + "/data"),
        ])
        #expect(BotConnection.found("corral-agent\t\thermes\t0\t/a\u{202e}b\t/\n").isEmpty)
        #expect(found.last?.command == "exec docker exec -i -u \(getuid()) my-hermes \(shellQuote(tools.path + "/hermes")) acp")
    }

    /// A real one: CORRAL_LIVE_ACP is the shell command that starts it. Two short messages.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_ACP"] != nil)) func aRealAgentAnswers() async throws {
        let env = ProcessInfo.processInfo.environment
        func client() -> ACPClient { ACPClient(["/bin/sh", "-c", env["CORRAL_LIVE_ACP"]!], environment: env) }
        func say(_ c: ACPClient, _ s: String, _ t: String) async -> ACPClient.End { await withCheckedContinuation { k in c.say(t, in: s) { k.resume(returning: $0) } } }
        let first = client(), folder = env["CORRAL_LIVE_ACP_FOLDER"] ?? "/tmp"
        let session = try await withCheckedContinuation { k in first.open(nil, folder: folder, choices: [:]) { k.resume(returning: $0) } }.get().session
        #expect(!first.options.isEmpty)
        print("OPTIONS", first.options.map { "\($0.id)=\($0.current) of \($0.choices.count)" })
        print("FIRST", await say(first, session, "Connection test: use no tools and save nothing to memory. The code word is Birne. Answer only: ok"))
        first.stop()
        // A new connection goes on with the same conversation.
        let second = client()
        let again = try await withCheckedContinuation { k in second.open(session, folder: folder, choices: [:]) { k.resume(returning: $0) } }.get().session
        print("REOPENED", again == session)
        let end = await say(second, again, "Again without tools or memory: which code word did I give you? Answer with that word only.")
        print("SECOND", again == session, end)
        guard case .answered(let text) = end else { Issue.record("no answer"); return }
        #expect(again == session && text.contains("Birne"))
        second.stop()
        try await Task.sleep(for: .seconds(2))
    }
}
#endif
