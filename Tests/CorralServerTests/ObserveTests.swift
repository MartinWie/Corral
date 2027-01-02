import CorralCore
@testable import CorralServer
import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
import Testing

/// `observe`, `meta`, `answer` and `restrict`: what the iPhone app uses.
@Suite(.serialized)
struct ObserveTests {
    let base = SessionServerTests()

    func statuses(_ c: TestClient, _ id: UUID) -> [[String: Any]] {
        c.pushed("status").filter { $0["session"] as? String == id.uuidString }
    }

    /// Observers get each session's status from its hooks and typing, meta from the app, and the
    /// session's end; a session they never saw shows up as it starts.
    @Test func observersFollowStatusAndMeta() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        let phone = try TestClient(path: s.path)
        let first = try #require(phone.waitReply(phone.request(["t": "observe"])))
        let listed = try #require((first["sessions"] as? [[String: Any]])?.first)
        #expect(listed["session"] as? String == id.uuidString && listed["activity"] as? String == "idle")

        #expect(EventClient.send(SessionServerTests.hookLine(id, "UserPromptSubmit"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "working" })
        #expect(statuses(phone, id).last?["agent"] as? String == "claude")

        let ask = #"{"tool_name":"Bash","tool_input":{"command":"ls"}}"#
        #expect(EventClient.send(SessionServerTests.hookLine(id, "PermissionRequest", payload: ask), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["need"] as? String == "permission" })
        #expect(statuses(phone, id).last?["prompt"] is String)
        // The whole tool input, not only the summary.
        #expect(statuses(phone, id).last?["input"] as? String == #"{"command":"ls"}"#)

        // Return typed by another client: answered.
        c.send(ServerWire.input(session: id, bytes: Data("\r".utf8)))
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "working" })
        #expect(statuses(phone, id).last?["prompt"] == nil && statuses(phone, id).last?["input"] == nil)

        // Esc in a working Claude session: its "Interrupted" notice ends the turn (no Stop hook comes).
        c.send(ServerWire.input(session: id, bytes: Data("printf 'Interrupted \\302\\267 What should Claude do instead?\\n'\r".utf8)))
        // It read working before too: wait for the new turn, or Esc belongs to the last one.
        let turn = s.sync { s.board.statuses[id]?.turn }
        #expect(EventClient.send(SessionServerTests.hookLine(id, "UserPromptSubmit"), to: hooks))
        #expect(phone.until { _ in s.sync { s.board.statuses[id]?.turn } != turn })
        c.send(ServerWire.input(session: id, bytes: Data([0x1b])))
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "idle" })
        #expect(EventClient.send(SessionServerTests.hookLine(id, "UserPromptSubmit"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "working" })

        let stray = UUID().uuidString
        let metaReply = c.waitReply(c.request(["t": "meta", "sessions": [
            ["session": id.uuidString, "title": "Fix login", "folder": "Job", "bogus": "x", "agent": 3],
            ["session": stray, "title": "x"]]]))
        #expect(metaReply?["unknown"] as? [String] == [stray])
        #expect(phone.until { _ in (statuses(phone, id).last?["meta"] as? [String: String])?["title"] == "Fix login" })
        #expect(statuses(phone, id).last?["meta"] as? [String: String] == ["title": "Fix login", "folder": "Job"])

        // An attached observer learns the new grid; the client that resized doesn't get it back.
        let attached = try #require(phone.waitReply(phone.request(["t": "attach", "session": id.uuidString])))
        #expect(attached["cols"] is Int && attached["rows"] is Int)
        _ = c.waitReply(c.request(["t": "resize", "session": id.uuidString, "cols": 91, "rows": 17]))
        #expect(phone.until { _ in phone.pushed("size").contains { $0["cols"] as? Int == 91 && $0["rows"] as? Int == 17 } })
        #expect(c.pushed("size").isEmpty)

        _ = c.waitReply(c.request(["t": "close", "session": id.uuidString]))
        #expect(phone.until { _ in phone.pushed("exited").contains { $0["session"] as? String == id.uuidString } })
        #expect(s.sync { s.board.statuses.isEmpty && s.board.metas.isEmpty })
    }

    /// `answer` types Allow or Deny only for the prompt it names, while that one is up.
    @Test func answerNeedsTheCurrentPrompt() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        let phone = try TestClient(path: s.path)
        _ = phone.waitReply(phone.request(["t": "observe"]))
        #expect(EventClient.send(SessionServerTests.hookLine(id, "PermissionRequest", payload: #"{"tool_name":"Bash"}"#), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["prompt"] is String })
        let prompt = try #require(statuses(phone, id).last?["prompt"] as? String)

        let stale = phone.waitReply(phone.request(["t": "answer", "session": id.uuidString, "prompt": UUID().uuidString, "allow": true]))
        #expect(stale?["t"] as? String == "error")
        let ok = phone.waitReply(phone.request(["t": "answer", "session": id.uuidString, "prompt": prompt, "allow": true]))
        #expect(ok?["t"] as? String == "answered")
        // The shell got the "1".
        #expect(c.until { _ in c.output(id).contains("1") })
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "working" })
        // Answered once: the same prompt can't be answered again.
        #expect(phone.waitReply(phone.request(["t": "answer", "session": id.uuidString, "prompt": prompt, "allow": false]))?["t"] as? String == "error")
    }

    @Test func piConfirmationRequiresCurrentSelectorAndReviewedText() throws {
        let server = try base.hookServer()
        defer { server.stop() }
        let hooks = try #require(server.hookPath)
        let c = try TestClient(path: server.path)
        let phone = try TestClient(path: server.path)
        _ = phone.waitReply(phone.request(["t": "restrict"]))
        _ = phone.waitReply(phone.request(["t": "observe"]))
        let border = String(repeating: "─", count: 80)
        let rows = [border, "", " Publish", " bash: example", "", " → Yes", "   No", "",
                    " ↑↓ navigate  enter select  escape/ctrl+c cancel", "", border]
        let review = "Publish\nbash: example"
        let digest = SHA256Digest.hex(Array(review.utf8))
        let first = String(repeating: "1", count: 30) + ":" + digest
        #expect(PiConfirmation.request(lines: rows, token: first)?.text == review)
        var no = rows
        no[5] = "   Yes"
        no[6] = " → No"
        #expect(PiConfirmation.request(lines: no, token: first)?.yesSelected == false)
        #expect(PiConfirmation.request(lines: Array(rows.dropFirst()), token: first) == nil)
        #expect(PiConfirmation.request(lines: rows.map { $0 == " → Yes" ? " Yes" : $0 }, token: first) == nil)
        // A raw PTY echoes the exact private CSI back to the attached test client.
        let command = "stty raw -echo; printf '%s' '" + rows.joined(separator: "\r\n")
            + "\r\n'; cat"
        let spawn = c.request(["t": "spawn", "path": "/bin/sh", "args": ["-c", command],
                               "env": ["PATH": "/usr/bin:/bin"], "cwd": NSTemporaryDirectory(), "cols": 80, "rows": 24])
        let reply = try #require(c.waitReply(spawn))
        let id = try #require((reply["session"] as? String).flatMap(UUID.init(uuidString:)))
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        func viewport() -> String { server.sync { server.sessions[id]?.screen.text(viewport: true) ?? "" } }
        try #require(c.until { _ in viewport().contains("↑↓ navigate") }, "\(viewport().debugDescription)")
        func answer(_ prompt: String, _ text: String, allow: Bool) -> String? {
            phone.waitReply(phone.request(["t": "answer", "session": id.uuidString, "prompt": prompt,
                                           "reviewed": text, "allow": allow]))?["t"] as? String
        }
        func last() -> [String: Any] { statuses(phone, id).last ?? [:] }
        /// The hook, then the prompt as the server offers it once its own screen matches the token.
        func announce(_ token: String) {
            let before = last()["promptGeneration"] as? String
            let line = Data((#"{"surface":"\#(id.uuidString)","agent":"pi","event":"needs_input","payload":{"message":"Publish","notification_type":"confirm:\#(token)"}}"# + "\n").utf8)
            #expect(EventClient.send(line, to: hooks))
            #expect(phone.until { _ in (last()["promptGeneration"] as? String).map { $0 != before } ?? false })
            #expect(last()["terminalPrompt"] as? Bool == true)
        }
        func offered(_ token: String) -> Bool {
            phone.until { _ in
                let e = last()
                return e["prompt"] as? String == token && e["request"] as? String == review && e["need"] as? String == "permission"
                    && e["choices"] as? [String] == ["Yes", "No"]
            }
        }
        // The next prompt has the same heading but its PTY redraw hasn't arrived yet: nothing to answer.
        let next = String(repeating: "3", count: 30) + ":" + SHA256Digest.hex(Array("Publish\nbash: different".utf8))
        announce(next)
        Thread.sleep(forTimeInterval: 0.2)
        phone.until(timeout: 0.1) { _ in false }
        #expect(last()["prompt"] == nil && last()["request"] == nil)
        #expect(answer(next, review, allow: true) == "error")
        for allow in [true, false] {
            let nonce = String(repeating: allow ? "1" : "2", count: 30)
            let token = nonce + ":" + digest
            announce(token)
            try #require(offered(token), "\(last())")
            #expect(last()["canAllow"] == nil)
            #expect(answer(token, "Publish", allow: allow) == "error")
            #expect(answer(UUID().uuidString, review, allow: allow) == "error")
            try #require(answer(token, review, allow: allow) == "answered", "\(viewport().debugDescription)")
            #expect(answer(token, review, allow: allow) == "error")
            #expect(phone.until { _ in last()["prompt"] == nil })
            // Pi may still refuse the answer, so only its hooks end the prompt.
            #expect(last()["activity"] as? String == "needsInput")
            let sequence = "\u{1b}[?7501;\(nonce);\(allow ? 1 : 0)z"
            #expect(c.until { _ in c.output(id).contains(sequence) })
        }
        // No selected on the Mac: Yes is refused even with a fresh token, No still answers.
        c.send(ServerWire.input(session: id, bytes: Data("\u{1b}[6;1H\u{1b}[2K   Yes\u{1b}[7;1H\u{1b}[2K → No".utf8)))
        try #require(c.until { _ in viewport().contains("→ No") }, "\(viewport().debugDescription)")
        let declined = String(repeating: "4", count: 30) + ":" + digest
        announce(declined)
        #expect(phone.until { _ in last()["prompt"] as? String == declined && last()["canAllow"] as? Bool == false })
        #expect(answer(declined, review, allow: true) == "error")
        #expect(answer(declined, review, allow: false) == "answered")
    }

    /// A Claude background job's scripts run in Claude's daemon: the app says when, for as long as it is there.
    @Test func whatTheAppSeesWorkingIsAtWork() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let app = try TestClient(path: s.path), phone = try TestClient(path: s.path)
        let id = try base.spawnShell(app)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        _ = phone.waitReply(phone.request(["t": "observe"]))
        func says(_ activity: String) -> Bool { phone.until { _ in statuses(phone, id).last?["activity"] as? String == activity } }
        func tell(_ value: String) { _ = app.waitReply(app.request(["t": "meta", "sessions": [["session": id.uuidString, "atWork": value]]])) }
        #expect(EventClient.send(SessionServerTests.hookLine(id, "UserPromptSubmit"), to: hooks))
        #expect(EventClient.send(SessionServerTests.hookLine(id, "Stop"), to: hooks))
        #expect(says("done"))
        tell("1")
        #expect(says("working"))
        // A prompt still shows.
        #expect(EventClient.send(SessionServerTests.hookLine(id, "PermissionRequest"), to: hooks))
        #expect(says("needsInput"))
        #expect(EventClient.send(SessionServerTests.hookLine(id, "Stop"), to: hooks))
        #expect(says("working"))
        tell("")
        #expect(says("done"))
        // The app goes: nobody would say when the job ends.
        tell("1")
        #expect(says("working"))
        _ = app.waitReply(app.request(["t": "unsubscribe"]))
        #expect(says("done"))
    }

    /// A Claude turn that ends with a command still running in the background: at work for a phone too,
    /// done once the command ended and Claude stayed quiet, or as soon as it goes on by itself.
    @Test func aBackgroundCommandKeepsTheSessionAtWork() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        s.backgroundGrace = 0.05
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        let phone = try TestClient(path: s.path)
        _ = phone.waitReply(phone.request(["t": "observe"]))
        // This process stands in for Claude: its child looks like one of its Bash tool's shells.
        func hook(_ event: String, payload: String = "{}") -> Data {
            var e = try! JSONSerialization.jsonObject(with: SessionServerTests.hookLine(id, event, payload: payload)) as! [String: Any]
            e["pid"] = Int(getpid())
            return try! JSONSerialization.data(withJSONObject: e) + Data("\n".utf8)
        }
        func command() throws -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "sleep 30; true # /tmp/x/shell-snapshots/snapshot-zsh-1.sh"]
            try p.run()
            // macOS' sh starts another shell in its place: for a moment it has no arguments.
            for _ in 0..<200 where !ProcessInspector.claudeBackgroundShells(agent: getpid()).contains(p.processIdentifier) { usleep(10_000) }
            return p
        }
        let first = try command()
        defer { first.terminate() }
        #expect(EventClient.send(hook("UserPromptSubmit"), to: hooks) && EventClient.send(hook("Stop"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["detail"] as? String == "Background command" })
        #expect(statuses(phone, id).last?["activity"] as? String == "working")
        #expect(!statuses(phone, id).contains { $0["activity"] as? String == "done" })
        // Claude compacting the idle session changes nothing: the end stays held.
        #expect(EventClient.send(hook("PreCompact", payload: #"{"trigger":"auto"}"#), to: hooks))
        Thread.sleep(forTimeInterval: 0.1)
        #expect(s.sync { s.board.statuses[id]?.inBackground } == true)
        first.terminate()
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "done" })

        let second = try command()
        defer { second.terminate() }
        #expect(EventClient.send(hook("Stop"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["detail"] as? String == "Background command" })
        #expect(EventClient.send(hook("PostToolUse"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last.map { $0["activity"] as? String == "working" && $0["detail"] == nil } == true })
        second.terminate()
        // The late exit ends nothing.
        #expect(EventClient.send(hook("PermissionRequest"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "needsInput" })
        Thread.sleep(forTimeInterval: 0.2)
        #expect(s.sync { s.board.statuses[id]?.activity } == .needsInput)
    }

    /// Claude's question reaches observers whole; `choose` types its picks one key at a time, once.
    @Test func chooseAnswersTheQuestionUpNow() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        let phone = try TestClient(path: s.path)
        _ = phone.waitReply(phone.request(["t": "observe"]))
        let input = #"{"questions":[{"question":"Color?","header":"Color","options":[{"label":"Red"},{"label":"Blue"}]},"#
            + #"{"question":"Sizes?","header":"Sizes","multiSelect":true,"options":[{"label":"S"},{"label":"M"},{"label":"L"}]}]}"#
        #expect(EventClient.send(SessionServerTests.hookLine(id, "PermissionRequest",
                                                              payload: #"{"tool_name":"AskUserQuestion","tool_input":"# + input + "}"), to: hooks))
        #expect(phone.until { _ in statuses(phone, id).last?["questionId"] is String })
        let entry = try #require(statuses(phone, id).last)
        let question = try #require(entry["questionId"] as? String)
        #expect((entry["question"] as? String)?.contains("Sizes?") == true && entry["prompt"] == nil)

        func choose(_ q: String, _ picks: [[Int]]) -> String? {
            phone.waitReply(phone.request(["t": "choose", "session": id.uuidString, "question": q, "picks": picks]))?["t"] as? String
        }
        #expect(choose(UUID().uuidString, [[1], [0, 2]]) == "error")
        #expect(choose(question, [[1]]) == "error", "every question needs its pick")
        // The shell's prompt first: keys typed before its line editor runs may be lost on a slow machine.
        #expect(c.until { _ in !c.output(id).isEmpty })
        #expect(choose(question, [[1], [0, 2]]) == "chosen")
        // Typed as keys: "2", then "1" and "3", → to the review, "1" to submit (digits only: shells echo → differently).
        #expect(c.until { _ in c.output(id).filter(\.isNumber).contains("2131") })
        #expect(phone.until { _ in statuses(phone, id).last?["activity"] as? String == "working" })
        #expect(statuses(phone, id).last?["questionId"] == nil)
        #expect(choose(question, [[1], [0, 2]]) == "error", "answered once")
    }

    /// A restricted connection watches and answers; it can't type, start, close, resize or lift it.
    /// A phone's `app` request reaches the subscribed app (marked restricted for approve-only ones) and its
    /// answer comes back as the reply; without an app, or when it leaves, the phone hears why.
    @Test func phoneRequestsGoThroughTheApp() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let phone = try TestClient(path: s.path)
        #expect(phone.waitReply(phone.request(["t": "app", "request": ["cmd": "search"]]))?["t"] as? String == "error")
        // Only Corral's own connection gets them, not any subscriber.
        let other = try TestClient(path: s.path)
        #expect(other.waitReply(other.request(["t": "subscribe"]))?["t"] as? String == "subscribed")
        // Told apart from a refusal: the phone keeps its bots.
        let nobody = try #require(phone.waitReply(phone.request(["t": "app", "request": ["cmd": "bots"]])))
        #expect(nobody["t"] as? String == "error" && nobody["closed"] as? Bool == true)
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "hello", "client": "app"]))
        #expect(app.waitReply(app.request(["t": "subscribe"]))?["t"] as? String == "subscribed")
        #expect(phone.waitReply(phone.request(["t": "restrict"]))?["t"] as? String == "restricted")
        let asked = phone.request(["t": "app", "request": ["cmd": "search", "query": "x"]])
        app.until { _ in !app.pushed("phone").isEmpty }
        let forwarded = try #require(app.pushed("phone").first)
        #expect((forwarded["request"] as? [String: Any])?["query"] as? String == "x" && forwarded["restricted"] as? Bool == true)
        // Not one paired here: it has no name.
        #expect(forwarded["by"] as? String == "")
        app.send(ServerWire.json(["t": "phoneReply", "phone": forwarded["phone"] as Any, "reply": ["ok": true, "results": [["key": "k"]]]]))
        let answer = try #require(phone.waitReply(asked))
        #expect(answer["t"] as? String == "app" && (answer["results"] as? [[String: Any]])?.first?["key"] as? String == "k")
        // Refused by the app: an error reply. The app leaving fails what it still had.
        let refused = phone.request(["t": "app", "request": ["cmd": "new"]])
        app.until { _ in app.pushed("phone").count == 2 }
        app.send(ServerWire.json(["t": "phoneReply", "phone": app.pushed("phone")[1]["phone"] as Any, "reply": ["ok": false, "error": "no"]]))
        let no = phone.waitReply(refused)
        #expect(no?["error"] as? String == "no" && no?["closed"] == nil)
        let pending = phone.request(["t": "app", "request": ["cmd": "places"]])
        app.until { _ in app.pushed("phone").count == 3 }
        #expect(app.waitReply(app.request(["t": "unsubscribe"]))?["t"] as? String == "unsubscribed")
        let left = phone.waitReply(pending)
        #expect(left?["t"] as? String == "error" && left?["closed"] as? Bool == true)
    }

    /// A connection with shared chats: Corral's `app` requests, marked so, and nothing of the machine or its sessions.
    @Test func sharedChatsReachNothingElse() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpg-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let guest = UUID()
        try ("restrict ecdsa-sha2-nistp256 AAAA " + AuthorizedKeys.comment(guest) + "\n").write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        let s = try base.hookServer()
        s.home = home
        defer { s.stop() }
        defer { try? FileManager.default.removeItem(atPath: s.phoneSeen.path) }
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "hello", "client": "app"]))
        _ = app.waitReply(app.request(["t": "subscribe"]))
        let id = try base.spawnShell(app)
        let phone = try TestClient(path: s.path)
        phone.send(ServerWire.json(["t": "seen", "phone": guest.uuidString]))
        #expect(phone.waitReply(phone.request(["t": "restrict", "to": "chats"]))?["to"] as? String == "chats")
        // Not lifted, nor widened to watching.
        #expect(phone.waitReply(phone.request(["t": "restrict", "to": "watching"]))?["to"] as? String == "chats")
        #expect(phone.waitReply(phone.request(["t": "restrict", "to": "everything"]))?["to"] as? String == "chats")
        let hello = try #require(phone.waitReply(phone.request(["t": "hello"])))
        #expect(hello["reach"] as? String == "chats" && hello["restricted"] as? Bool == true && hello["sessions"] == nil && hello["home"] == nil && hello["agents"] == nil)
        for t in ["list", "observe", "attach", "text", "answer", "choose", "conversation", "conversation-image", "spawn", "media", "media-read", "bot-file", "phones", "phones-check", "subscribe", "kill", "input", "meta"] {
            #expect(phone.waitReply(phone.request(["t": t, "session": id.uuidString, "path": "/etc/hosts"]))?["t"] as? String == "error", "\(t)")
        }
        let asked = phone.request(["t": "app", "request": ["cmd": "bots"]])
        app.until { _ in !app.pushed("phone").isEmpty }
        let forwarded = try #require(app.pushed("phone").first)
        #expect(forwarded["reach"] as? String == "chats" && forwarded["restricted"] as? Bool == true)
        #expect((forwarded["by"] as? String).flatMap(UUID.init(uuidString:)) == guest)
        app.send(ServerWire.json(["t": "phoneReply", "phone": forwarded["phone"] as Any, "reply": ["ok": true]]))
        #expect(phone.waitReply(asked)?["t"] as? String == "app")
        // Files only where its Mac left its list or a bot shared with it runs.
        let part: [String: Any] = ["t": AttachedFile.feature, "file": "0123456789ab", "name": "a", "size": 2, "offset": 0, "data": "AA=="]
        #expect((phone.waitReply(phone.request(part))?["error"] as? String)?.contains("need the Mac") == true)
        // Chats of a bot that runs here, by another Mac: answered here.
        let bot = Bot(name: "Scout"), copy = BotCopy(bot, picture: "p", shown: [], unread: 0)
        s.sync { _ = s.desk.copy(["chats": BotWire.object([copy])!, "all": [bot.id.uuidString], "readers": BotWire.object([BotReader(phone: guest, author: nil, rooms: [bot.id: Date()])])!], "o") }
        let here = phone.waitReply(phone.request(["t": "app", "request": ["cmd": "bots"]]))
        #expect((here?["rooms"] as? [[String: Any]])?.map { $0["name"] as? String } == ["Scout"] && app.pushed("phone").count == 1)
        #expect(phone.waitReply(phone.request(part))?["have"] as? Int == 1)
        s.sync { _ = s.desk.copy(["chats": BotWire.object([copy])!, "all": [bot.id.uuidString], "readers": BotWire.object([BotReader]())!], "o") }
        #expect(phone.waitReply(phone.request(part))?["t"] as? String == "error")
        let code = PairingInfo(phone: guest, machines: []).qr
        #expect(app.waitReply(app.request(["t": "machines-set", "lists": [["phone": guest.uuidString, "code": code, "known": ["mac"]]]]))?["t"] as? String == "machines-set")
        #expect(phone.waitReply(phone.request(part))?["have"] as? Int == 1)
        // It hears that a chat changed, never of a session's end.
        app.send(ServerWire.json(["t": "bots-changed"]))
        #expect(phone.until { _ in !phone.pushed("bots-changed").isEmpty })
        _ = app.waitReply(app.request(["t": "close", "session": id.uuidString]))
        #expect(app.until { _ in !app.pushed("exited").isEmpty })
        _ = phone.waitReply(phone.request(["t": "ping"]))
        #expect(phone.pushed("exited").isEmpty)
        // Its line says the same: it stays. Changed, it is out, and one let in by the old line doesn't get back.
        func check() { _ = app.waitReply(app.request(["t": "phones-check"])) }
        check()
        #expect(s.sync { s.phoneClients(guest) } == 1)
        let keys = home + "/.ssh/authorized_keys", tail = " ecdsa-sha2-nistp256 AAAA " + AuthorizedKeys.comment(guest) + "\n"
        try ("restrict,command=\"/x/corral-server chats --phone 1\"" + tail).write(toFile: keys, atomically: true, encoding: .utf8)
        check()
        #expect(s.sync { s.phoneClients(guest) } == 0)
        func connect(_ reach: String) throws -> TestClient {
            let c = try TestClient(path: s.path)
            c.send(ServerWire.json(["t": "seen", "phone": guest.uuidString, "reach": reach]))
            _ = c.waitReply(c.request(["t": "ping"]))
            return c
        }
        let late = try connect("everything")
        #expect(s.sync { s.phoneClients(guest) } == 0)
        // Its key ends while it is connected.
        let f = DateFormatter()
        (f.locale, f.dateFormat) = (Locale(identifier: "en_US_POSIX"), "yyyyMMddHHmm")
        func over(_ date: Date) throws { try ("restrict,command=\"/x/corral-server chats --phone 1\",expiry-time=\"\(f.string(from: date))\"" + tail).write(toFile: keys, atomically: true, encoding: .utf8) }
        try over(Date(timeIntervalSinceNow: -120))
        // Over, or gone: an ssh connection it kept open gets it nothing.
        let last = try connect("chats")
        #expect(last.waitReply(last.request(["t": "ping"])) == nil && s.sync { s.phoneClients(guest) } == 0)
        try "".write(toFile: keys, atomically: true, encoding: .utf8)
        let gone = try connect("everything")
        #expect(gone.waitReply(gone.request(["t": "list"])) == nil)
        withExtendedLifetime(late) {}
    }

    /// Without Corral connected a server lists its agents and starts a session itself; the Mac's own server doesn't.
    @Test func sessionsStartWithoutTheMac() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("work"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try base.hookServer()
        s.home = home.path
        defer { s.stop() }
        let phone = try TestClient(path: s.path)
        func ask(_ request: [String: Any]) -> [String: Any]? { phone.waitReply(phone.request(["t": "app", "request": request])) }
        let box = UUID().uuidString
        #expect((ask(["cmd": "places", "machine": box])?["agents"] as? [String])?.last == "shell")
        #expect(ask(["cmd": "new", "agent": "shell", "cwd": "~", "machine": "mac"])?["t"] as? String == "error")
        #expect(ask(["cmd": "new", "agent": "shell", "cwd": "~/none", "machine": box])?["t"] as? String == "error")
        #expect(ask(["cmd": "new", "agent": "nope", "cwd": "~", "machine": box])?["t"] as? String == "error")
        #expect(ask(["cmd": "search", "machine": box])?["t"] as? String == "error")
        let started = ask(["cmd": "new", "agent": "shell", "cwd": "~/work", "machine": box])?["session"] as? String
        let id = try #require(UUID(uuidString: started ?? ""))
        #expect(s.sync { s.sessions[id]?.cwd } == home.appendingPathComponent("work").path && s.sync { s.board.metas[id]?["agent"] } == "shell")
        #expect((ask(["cmd": "places", "machine": box])?["dirs"] as? [String]) == [home.appendingPathComponent("work").path])
        // One that only watches starts nothing.
        _ = phone.waitReply(phone.request(["t": "restrict"]))
        #expect(ask(["cmd": "new", "agent": "shell", "cwd": "~", "machine": box])?["t"] as? String == "error")
    }

    /// `conversation`: the transcript the session's hooks named, beneath the agent's folder only; asking
    /// with the size it had answers `unchanged`.
    @Test func conversationReadsTheReportedTranscript() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try base.hookServer()
        defer { s.stop() }
        s.sync { s.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"] }
        let project = home.appendingPathComponent(".claude/projects/-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("t.jsonl")
        try Data(#"{"type":"user","message":{"content":"Fix it"}}"#.utf8 + [0x0A]).write(to: file)
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        let hooks = ServerWire.hookPath(forSocket: s.path)
        #expect(EventClient.send(SessionServerTests.hookLine(id, "UserPromptSubmit", payload: #"{"transcript_path":"\#(file.path)"}"#), to: hooks))
        #expect(c.until { _ in s.sync { s.board.transcripts[id] } != nil })
        let phone = try TestClient(path: s.path)
        #expect(phone.waitReply(phone.request(["t": "restrict"]))?["t"] as? String == "restricted")
        let reply = try #require(phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString])))
        #expect((reply["messages"] as? [[String: Any]])?.first?["text"] as? String == "Fix it" && reply["agent"] as? String == "claude")
        let again = phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString, "since": reply["size"] as Any]))
        #expect(again?["unchanged"] as? Bool == true)
        // The first look after opening: a byte less brings the messages of an unchanged file too.
        let size = try #require(reply["size"] as? Int), opened = phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString, "since": size - 1]))
        #expect((opened?["messages"] as? [Any])?.count == 1 && opened?["size"] as? Int == size)
        // An image of the conversation, and what still waits: full access only for the first.
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg=="
        let h = try FileHandle(forWritingTo: file)
        try h.seekToEnd()
        let added = [#"{"type":"user","message":{"content":[{"type":"tool_result","content":[{"type":"image","source":{"data":"\#(png)"}}]}]}}"#,
                     #"{"type":"queue-operation","operation":"enqueue","timestamp":"2020-01-01T00:00:00Z","content":"left by an ended one"}"#,
                     #"{"type":"queue-operation","operation":"enqueue","content":"next"}"#]
        try h.write(contentsOf: Data((added.joined(separator: "\n") + "\n").utf8))
        try h.close()
        let news = try #require(phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString, "since": reply["size"] as Any])))
        #expect((news["queued"] as? [[String: Any]])?.map { $0["text"] as? String } == ["next"])
        let shown = try #require((news["messages"] as? [[String: Any]])?.last)
        #expect(shown["images"] as? [[Int]] == [[2, 1]] && (news["messages"] as? [Any])?.count == 2)
        // Only what is new for a phone that names the file it has.
        for (name, count) in [("t.jsonl", 1), ("before-a-clear.jsonl", 2)] {
            let new = phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString, "since": reply["size"] as Any, "file": name]))
            #expect((new?["messages"] as? [Any])?.count == count && new?["queued"] != nil)
        }
        var ask: [String: Any] = ["t": "conversation-image", "session": id.uuidString, "file": "t.jsonl", "at": shown["at"] as Any, "n": 0]
        #expect(phone.waitReply(phone.request(ask))?["t"] as? String == "error")
        #expect(c.waitReply(c.request(ask))?["data"] as? String == png)
        ask["file"] = "other.jsonl"
        #expect(c.waitReply(c.request(ask))?["t"] as? String == "error")
        #expect(EventClient.send(SessionServerTests.hookLine(id, "Stop", payload: #"{"transcript_path":"/etc/hosts"}"#), to: hooks))
        #expect(c.until { _ in s.sync { s.board.transcripts[id] } == "/etc/hosts" })
        let refused = phone.waitReply(phone.request(["t": "conversation", "session": id.uuidString]))
        #expect((refused?["messages"] as? [Any])?.isEmpty == true)
    }

    /// Resumed in another folder than its transcript is in (a worktree it had moved to): found all the same, and read
    /// from where its hooks say once Claude writes there. One that is nowhere isn't an empty conversation.
    @Test func aResumedConversationIsFoundInItsOwnFolder() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try base.hookServer()
        defer { s.stop() }
        s.sync { s.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin"] }
        let projects = home.appendingPathComponent(".claude/projects"), talk = UUID().uuidString.lowercased()
        func file(_ folder: String, says text: String) throws -> URL {
            let dir = projects.appendingPathComponent(folder), file = dir.appendingPathComponent(talk + ".jsonl")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((#"{"type":"user","message":{"content":"\#(text)"}}"# + "\n").utf8).write(to: file)
            return file
        }
        let old = try file("-repo-worktrees-a", says: "From the worktree"), named = projects.appendingPathComponent("-repo/\(talk).jsonl")
        let c = try TestClient(path: s.path), id = try base.spawnShell(c)
        func ask() -> [String: Any] { c.waitReply(c.request(["t": "conversation", "session": id.uuidString])) ?? [:] }
        func texts(_ r: [String: Any]) -> [String] { (r["messages"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String } }
        #expect(ask()["missing"] == nil, "nothing was said there")
        let start = #"{"session_id":"\#(talk)","source":"resume","transcript_path":"\#(named.path)"}"#
        #expect(EventClient.send(SessionServerTests.hookLine(id, "SessionStart", payload: start), to: ServerWire.hookPath(forSocket: s.path)))
        #expect(c.until { _ in s.sync { s.board.transcripts[id] } != nil })
        #expect(texts(ask()) == ["From the worktree"] && texts(ask()) == ["From the worktree"])
        _ = try file("-repo", says: "Said here")
        #expect(texts(ask()) == ["Said here"])
        for f in [old, named] { try FileManager.default.removeItem(at: f) }
        let none = ask()
        #expect(none["missing"] as? Bool == true && texts(none).isEmpty && none["note"] is String)
    }

    @Test func restrictedConnectionsOnlyWatch() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = try base.spawnShell(c)
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        let phone = try TestClient(path: s.path)
        #expect(phone.waitReply(phone.request(["t": "hello"]))?["restricted"] as? Bool == false)
        #expect(phone.waitReply(phone.request(["t": "restrict"]))?["t"] as? String == "restricted")
        #expect(phone.waitReply(phone.request(["t": "hello"]))?["restricted"] as? Bool == true)
        for refused: [String: Any] in [
            ["t": "spawn", "path": "/bin/sh", "cwd": NSTemporaryDirectory()],
            ["t": "close", "session": id.uuidString],
            ["t": "resize", "session": id.uuidString, "cols": 10, "rows": 5],
            ["t": "interrupt", "session": id.uuidString],
            ["t": "meta", "sessions": [["session": id.uuidString, "title": "x"]]],
            ["t": "subscribe"], ["t": "ls", "path": "/"], ["t": "quit"],
        ] {
            #expect(phone.waitReply(phone.request(refused))?["t"] as? String == "error", "\(refused)")
        }
        #expect(phone.waitReply(phone.request(["t": "attach", "session": id.uuidString]))?["t"] as? String == "attached")
        #expect(phone.waitReply(phone.request(["t": "observe"]))?["t"] as? String == "observing")
        phone.send(ServerWire.input(session: id, bytes: Data("echo PHONE-TYPED\n".utf8)))
        c.send(ServerWire.input(session: id, bytes: Data("echo APP-TYPED\n".utf8)))
        #expect(c.until { _ in c.output(id).contains("APP-TYPED\r\n") })
        #expect(!c.output(id).contains("PHONE-TYPED"))
        #expect(s.sync { s.sessions[id] != nil })
    }

    /// The iPhone's media view: images and videos made in the session's folder since it started, nothing
    /// outside it, of another type, behind a symlink or in a hidden folder; full connections only.
    @Test func mediaShowsOnlyTheSessionsImagesAndVideos() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("media-\(UUID().uuidString)").path
        let outside = dir + "-outside"
        defer { try? fm.removeItem(atPath: dir); try? fm.removeItem(atPath: outside) }
        for d in [dir + "/out/deep", dir + "/.git", dir + "/node_modules", dir + "/a/b/c/d/e/f/g", outside] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        func put(_ path: String, _ bytes: Int = 10) { fm.createFile(atPath: path, contents: Data(repeating: 7, count: bytes)) }
        put(dir + "/old.png")
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: dir + "/old.png")
        let s = try base.hookServer()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = try #require(c.waitReply(c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"], "env": ["PATH": "/usr/bin:/bin"],
                                                     "cwd": dir, "cols": 80, "rows": 24]))?["session"] as? String)
        put(dir + "/chart.png", 3 << 20)
        put(dir + "/out/deep/demo.MP4")
        put(dir + "/notes.txt")
        put(dir + "/.git/hidden.png")
        put(dir + "/node_modules/dep.png")
        put(outside + "/secret.png")
        put(dir + "/a/b/c/d/e/f/g/too-deep.png")
        put(dir + "/a/b/c/d/e/f/deepest.png")
        try fm.createDirectory(atPath: dir + "/build/Demo.app", withIntermediateDirectories: true)
        put(dir + "/build/Demo.app/icon.png")
        try fm.createSymbolicLink(atPath: dir + "/link.png", withDestinationPath: outside + "/secret.png")
        try fm.createSymbolicLink(atPath: dir + "/escape", withDestinationPath: outside)
        try fm.linkItem(atPath: outside + "/secret.png", toPath: dir + "/hard.png")

        let list = try #require(c.waitReply(c.request(["t": "media", "session": id])))
        let files = (list["files"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String }
        #expect(Set(files) == ["chart.png", "out/deep/demo.MP4", "a/b/c/d/e/f/deepest.png"], "\(files)")
        #expect((list["files"] as? [[String: Any]])?.first { $0["path"] as? String == "out/deep/demo.MP4" }?["kind"] as? String == "video")

        // Read in parts: the whole file, its size and time.
        var got = Data(), offset = 0, size = -1
        while size < 0 || offset < size {
            let r = try #require(c.waitReply(c.request(["t": "media-read", "session": id, "path": "chart.png", "offset": offset])))
            let data = try #require((r["data"] as? String).flatMap { Data(base64Encoded: $0) })
            size = r["size"] as? Int ?? 0
            #expect(data.count <= SessionMedia.maxRead && !data.isEmpty)
            got += data
            offset += data.count
        }
        #expect(got == Data(repeating: 7, count: 3 << 20))
        #expect(c.waitReply(c.request(["t": "media-read", "session": id, "path": "a/b/c/d/e/f/deepest.png", "offset": 0]))?["t"] as? String == "media-read")
        // What the list wouldn't show can't be read either: old, too deep, linked, hidden, skipped, outside.
        for refused in ["notes.txt", "link.png", "hard.png", "old.png", "escape/secret.png", ".git/hidden.png", "node_modules/dep.png",
                        "a/b/c/d/e/f/g/too-deep.png", "build/Demo.app/icon.png", "../\((outside as NSString).lastPathComponent)/secret.png",
                        outside + "/secret.png", "missing.png", ""] {
            #expect(c.waitReply(c.request(["t": "media-read", "session": id, "path": refused, "offset": 0]))?["t"] as? String == "error", "\(refused)")
        }
        #expect(c.waitReply(c.request(["t": "media", "session": UUID().uuidString]))?["t"] as? String == "error")

        #if canImport(ImageIO)
        // The grid's previews: a small JPEG made here, by the same rules.
        let png = dir + "/out/real.png"
        let pixels = [UInt8](repeating: 200, count: 400 * 300 * 4)
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: 400, height: 300, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 1600,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let dest = try #require(CGImageDestinationCreateWithURL(URL(fileURLWithPath: png) as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        let thumb = c.waitReply(c.request(["t": "media-thumb", "session": id, "path": "out/real.png", "pixels": 64]))
        let jpeg = Data(base64Encoded: thumb?["data"] as? String ?? "") ?? Data()
        let made = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        #expect(jpeg.starts(with: [0xFF, 0xD8]) && max(made.width, made.height) == 64, "\(jpeg.count)")
        for refused in ["link.png", "chart.png", "out/deep/demo.MP4", "hard.png"] {
            #expect(c.waitReply(c.request(["t": "media-thumb", "session": id, "path": refused]))?["t"] as? String == "error", "\(refused)")
        }
        #endif
        // A session in home, above it or in / shows nothing: everything recent there isn't the agent's.
        s.home = dir + "/out"
        let homeSession = try #require(c.waitReply(c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"], "env": ["PATH": "/usr/bin:/bin"],
                                                              "cwd": dir + "/out", "cols": 80, "rows": 24]))?["session"] as? String)
        let rootSession = try #require(c.waitReply(c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"], "env": ["PATH": "/usr/bin:/bin"],
                                                              "cwd": "/", "cols": 80, "rows": 24]))?["session"] as? String)
        for broad in [homeSession, rootSession, id] {
            let r = c.waitReply(c.request(["t": "media", "session": broad]))
            #expect(r?["note"] is String && (r?["files"] as? [Any])?.isEmpty == true)
        }

        let phone = try TestClient(path: s.path)
        _ = phone.waitReply(phone.request(["t": "restrict"]))
        #expect(phone.waitReply(phone.request(["t": "media", "session": id]))?["t"] as? String == "error")
        #expect(phone.waitReply(phone.request(["t": "media-read", "session": id, "path": "chart.png", "offset": 0]))?["t"] as? String == "error")
    }

    /// A file for a message comes in parts; the answer names it the way the session's agent reads it.
    @Test func filesForMessagesComeInParts() throws {
        let s = try base.hookServer()
        defer { s.stop() }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("attach-\(UUID().uuidString)/attachments")
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        s.attachments = AttachmentStore(root: root)
        let c = try TestClient(path: s.path), id = AttachedFile.newId(), data = Data(repeating: 9, count: 300_000)
        #expect((c.waitReply(c.request(["t": "hello"]))?["features"] as? [String])?.contains(AttachedFile.feature) == true)
        let session = try #require(c.waitReply(c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"], "env": ["PATH": "/usr/bin:/bin"],
                                                          "cwd": "/", "cols": 80, "rows": 24]))?["session"] as? String)
        func put(_ c: TestClient, _ from: Int, _ to: Int) -> [String: Any]? {
            c.waitReply(c.request(["t": "attach-file", "file": id, "name": "shot.png", "size": data.count, "session": session,
                                   "offset": from, "data": data[from..<to].base64EncodedString()]))
        }
        #expect(put(c, 0, 200_000)?["have"] as? Int == 200_000)
        let done = try #require(put(c, 200_000, 300_000)), path = try #require(done["path"] as? String)
        #expect(done["mention"] as? String == "\"\(path)\"" && FileManager.default.contents(atPath: path) == data)
        let phone = try TestClient(path: s.path)
        _ = phone.waitReply(phone.request(["t": "restrict"]))
        #expect(put(phone, 0, 10)?["t"] as? String == "error")
    }

    /// The board keeps the reducer's whole state, also when observers see no change: `/compact` comes back
    /// to what the session was, as in the app.
    @Test func boardFollowsTheReducerThroughCompaction() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        var reference = LiveStatus()
        func hook(_ name: String, _ set: (inout HookEvent) -> Void = { _ in }) {
            var e = HookEvent(agent: .claude, event: name)
            set(&e)
            board.apply(.hook(e), to: id)
            StatusReducer.reduce(&reference, .hook(e), focused: false)
        }
        hook("SessionStart")
        hook("UserPromptSubmit")
        hook("PreCompact") { $0.trigger = "manual" }
        hook("SessionStart") { $0.source = "compact" }
        var kept = board.statuses[id]
        kept?.since = reference.since
        #expect(kept == reference)
    }

    /// Pi's own keys may be text in an input field: only its hooks end the prompt.
    @Test func piInputStaysUpUntilTheHookEndsIt() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        for tag in ["confirm", "confirm:" + String(repeating: ";", count: 30), "confirm:123", "input"] {
            board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: tag)), to: id)
            #expect(board.piConfirmation(id) == nil)
            let previous = board.entry(id)?["promptGeneration"] as? String
            board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: tag)), to: id)
            #expect(previous != nil && previous != board.entry(id)?["promptGeneration"] as? String)
            for key in ["1", "y", "n", "\r"] {
                board.typed(Data(key.utf8), into: id)
                #expect(board.statuses[id]?.activity == .needsInput)
            }
        }
        board.apply(.hook(HookEvent(agent: .pi, event: "agent_start")), to: id)
        #expect(board.statuses[id]?.activity == .working)
    }

    /// Key releases and terminal reports keep a phone's confirmation; a real key on the Mac ends it.
    @Test func piConfirmationSurvivesTerminalReports() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        let token = String(repeating: "1", count: 30) + ":" + String(repeating: "a", count: 64)
        board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: "confirm:" + token)), to: id)
        #expect(board.piConfirmation(id) == token)
        for report in ["\u{1b}[1;1:3B", "\u{1b}[13;1:3u", "\u{1b}[I", "\u{1b}[O", "\u{1b}[<35;10;5M", "\u{1b}[<0;1;1m",
                       "\u{1b}[?1;2c", "\u{1b}[>1;10;0c", "\u{1b}[?2026;2$y", "\u{1b}[?7u", "\u{1b}[?997;1n",
                       "\u{1b}]11;rgb:0000/0000/0000\u{1b}\\", "\u{1b}]10;rgb:ffff/ffff/ffff\u{7}", "\u{1b}P1+r544e=787465726d\u{1b}\\"] {
            board.typed(Data(report.utf8), into: id)
            #expect(board.piConfirmation(id) == token, "\(report.debugDescription)")
        }
        for key in ["\u{1b}[B", "\u{1b}[1;1:2B", "a", "\u{1b}[1;1:3Bx", "\u{1b}]", "\u{1b}P"] {
            board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: "confirm:" + token)), to: id)
            board.typed(Data(key.utf8), into: id)
            #expect(board.piConfirmation(id) == nil, "\(key.debugDescription)")
            #expect(board.statuses[id]?.activity == .needsInput)
        }
    }

    /// A rule of box lines inside the request isn't mistaken for the selector's top border.
    @Test func piConfirmationFindsItsBorderPastARule() {
        let border = String(repeating: "─", count: 80)
        let rows = [border, "", " Apply", " ──────────", "", " one", " two", " three", " four", "", " → Yes", "   No", "",
                    " ↑↓ navigate  enter select  esc cancel", "", border]
        let body = "Apply\n──────────\n\none\ntwo\nthree\nfour"
        let token = String(repeating: "1", count: 30) + ":" + SHA256Digest.hex(Array(body.utf8))
        #expect(PiConfirmation.request(lines: ["older output", border] + rows, token: token)?.text == body)
        #expect(PiConfirmation.request(lines: Array(rows.dropFirst()), token: token) == nil)
    }

    /// Every agent's prompts carry a generation: new per prompt, gone when nothing waits. Pi's confirmation
    /// is offered only once reviewed, and its prompts always show in the terminal.
    @Test func promptsCarryAGeneration() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        func generation() -> String? { board.entry(id)?["promptGeneration"] as? String }
        #expect(generation() == nil)
        var e = HookEvent(agent: .claude, event: "PermissionRequest")
        e.tool = "Bash"
        board.apply(.hook(e), to: id)
        let first = generation()
        #expect(first != nil && board.entry(id)?["terminalPrompt"] == nil)
        board.apply(.hook(e), to: id)
        #expect(generation() != nil && generation() != first)
        board.typed(Data("1".utf8), into: id)
        #expect(generation() == nil)

        // A nested run's question doesn't take the place of the prompt that is up.
        board.apply(.hook(HookEvent(agent: .claude, event: "UserPromptSubmit", sessionId: "own")), to: id)
        e.toolInput = #"{"command":"git push"}"#
        board.apply(.hook(e), to: id)
        let own = generation()
        var nested = HookEvent(agent: .claude, event: "PermissionRequest", sessionId: "nested")
        nested.tool = "AskUserQuestion"
        nested.toolInput = "{}"
        board.apply(.hook(nested), to: id)
        #expect(own != nil && generation() == own && board.question(id) == nil)
        #expect(board.entry(id)?["input"] as? String == e.toolInput)

        let pi = UUID()
        board.open(pi)
        let token = String(repeating: "1", count: 30) + ":" + String(repeating: "a", count: 64)
        board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: "confirm:" + token)), to: pi)
        #expect(board.entry(pi)?["terminalPrompt"] as? Bool == true && board.entry(pi)?["prompt"] == nil)
        // Read until found, at most `maxPiReviews` times for a body that never matches.
        #expect(board.piReviewDue(pi) == token)
        #expect(!board.review(pi, token: "stale", PiConfirmation(text: "Run it", yesSelected: true)))
        #expect(!board.review(pi, token: token, nil))
        #expect(board.review(pi, token: token, PiConfirmation(text: "Run it", yesSelected: false)))
        #expect(board.piReviewDue(pi) == nil)
        let offered = board.entry(pi) ?? [:]
        #expect(offered["prompt"] as? String == token && offered["request"] as? String == "Run it")
        #expect(offered["need"] as? String == "permission" && offered["canAllow"] as? Bool == false)
        let unseen = String(repeating: "2", count: 30) + ":" + String(repeating: "b", count: 64)
        board.apply(.hook(HookEvent(agent: .pi, event: "needs_input", notificationType: "confirm:" + unseen)), to: pi)
        for _ in 0..<StatusBoard.maxPiReviews { board.review(pi, token: unseen, nil) }
        #expect(board.piReviewDue(pi) == nil && board.piConfirmation(pi) == unseen && board.entry(pi)?["prompt"] == nil)
    }

    /// Two agents ask: the phone sees the one the terminal shows, then the other, each with its own request.
    @Test func thePhoneSeesTheNextPromptOnceTheFirstIsAnswered() throws {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        func ask(_ agent: String, _ tool: String, _ input: String) {
            var e = HookEvent(agent: .claude, event: "PermissionRequest", sessionId: "own")
            (e.tool, e.toolInput, e.subagent) = (tool, input, agent)
            board.apply(.hook(e), to: id)
        }
        func shown(_ key: String) -> String? { board.entry(id)?[key] as? String }
        ask("a1", "Bash", "first")
        let first = (shown("prompt"), shown("promptGeneration"))
        ask("a2", "Bash", "second")
        ask("a3", "AskUserQuestion", "third")
        #expect(first.0 != nil && shown("prompt") == first.0 && shown("promptGeneration") == first.1 && shown("input") == "first")
        _ = board.takeChanged()
        board.typed(Data("1".utf8), into: id)
        #expect(shown("input") == "second" && shown("prompt") != nil && shown("prompt") != first.0 && shown("promptGeneration") != first.1)
        #expect(board.takeChanged() == [id])
        board.typed(Data("1".utf8), into: id)
        #expect(board.question(id)?.json == "third" && shown("prompt") == nil)
    }

    /// Keys that answer a prompt: Return, a menu digit, Esc also in the kitty protocol's form; a paste
    /// with a newline and Ctrl-C don't.
    @Test func typedKeysAnswerPrompts() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        func ask() {
            var e = HookEvent(agent: .claude, event: "PermissionRequest")
            e.tool = "Bash"
            board.apply(.hook(e), to: id)
        }
        func activity() -> Activity? { board.statuses[id]?.activity }
        ask()
        board.typed(Data("\u{1b}[200~a\rb\u{1b}[201~".utf8), into: id)
        board.typed(Data([0x03]), into: id)
        #expect(activity() == .needsInput && board.prompt(id) != nil)
        board.typed(Data("1".utf8), into: id)
        #expect(activity() == .working && board.prompt(id) == nil)
        // A digit while working is text, not an answer.
        board.typed(Data("2".utf8), into: id)
        #expect(activity() == .working)
        ask()
        board.typed(Data("\u{1b}[27u".utf8), into: id)
        #expect(activity() == .idle)
        ask()
        board.typed(Data("\u{1b}[13u".utf8), into: id)
        #expect(activity() == .working)
        #expect(!board.setMeta(["title": "x"], for: UUID()))
        board.remove(id)
        #expect(board.takeChanged().isEmpty)
    }

    /// The bridge relays nothing until the server confirmed `restrict`: a server from before it answers
    /// with an error. Pushes around the confirmation reach stdout.
    @Test func theBridgeWaitsForTheRestriction() throws {
        func pair() -> (Int32, Int32) {
            var fds: [Int32] = [0, 0]
            _ = socketpair(AF_UNIX, Sys.stream, 0, &fds)
            return (fds[0], fds[1])
        }
        func put(_ fd: Int32, _ d: Data) { _ = d.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } }
        let (a, b) = pair()
        defer { close(a); close(b) }
        put(b, ServerWire.json(["t": "error", "id": "restrict", "error": "unknown message"]))
        #expect(StdioBridge.restrict(a, timeout: 2000) == .refused)

        let (c, d) = pair()
        defer { close(c); close(d) }
        let push = ServerWire.json(["t": "exited", "session": UUID().uuidString])
        let after = ServerWire.json(["t": "exited", "session": UUID().uuidString])
        put(d, push + ServerWire.json(["t": "restricted", "id": "restrict"]) + after)
        #expect(StdioBridge.restrict(c, timeout: 2000) == .restricted(push + after))

        // One that knows only the older restriction would let shared chats watch every session.
        let (g, h) = pair()
        defer { close(g); close(h) }
        put(h, ServerWire.json(["t": "restricted", "id": "restrict"]))
        #expect(StdioBridge.restrict(g, to: .chats, timeout: 2000) == .refused)
        put(h, ServerWire.json(["t": "restricted", "id": "restrict", "to": "chats"]))
        #expect(StdioBridge.restrict(g, to: .chats, timeout: 2000) == .restricted(Data()))

        let (e, f) = pair()
        defer { close(e); close(f) }
        #expect(StdioBridge.restrict(e, timeout: 200) == .failed, "no answer: try again, not refused")

        // Refused: the client still learns why, as the reply to its first request.
        let (input, client) = pair(), (output, reader) = pair()
        defer { for fd in [input, client, output, reader] { close(fd) } }
        // The phone's hello (id 1, a number), split across writes.
        let hello = ServerWire.json(["t": "hello", "id": 7])
        put(client, hello.prefix(3))
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { put(client, hello.dropFirst(3)) }
        #expect(StdioBridge.refuse("old server", input: input, output: output, timeout: 10_000) == 2)
        var got = [UInt8](repeating: 0, count: 4096)
        let n = read(reader, &got, got.count)
        let bytes = Data(got[0..<max(n, 0)])
        #expect(bytes.starts(with: ServerWire.stdioMarker))
        let reply = ServerWire.parseJSON(Data(bytes.dropFirst(ServerWire.stdioMarker.count + 5)))
        #expect(reply?["t"] as? String == "error" && reply?["id"] as? Int == 7 && reply?["error"] as? String == "old server")
    }

    /// An iPhone line's bridge reports the phone first; the app reads when each was last seen, a phone can't.
    /// Only phones with a line here count, only as a connection's first request.
    @Test func phonesReportWhenTheyConnected() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cps-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let (id, other, late) = (UUID(), UUID(), UUID())
        let lines = [id, late].map { "restrict ecdsa-sha2-nistp256 AAAA " + AuthorizedKeys.comment($0) }
        try (lines.joined(separator: "\n") + "\n").write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        let s = try base.hookServer()
        s.home = home
        defer { s.stop() }
        defer { try? FileManager.default.removeItem(atPath: s.phoneSeen.path) }
        let phone = try TestClient(path: s.path)
        phone.send(ServerWire.json(["t": "seen", "phone": id.uuidString]))
        #expect(phone.waitReply(phone.request(["t": "restrict"]))?["t"] as? String == "restricted")
        #expect(phone.waitReply(phone.request(["t": "phones-seen"]))?["t"] as? String == "error")
        #expect(phone.waitReply(phone.request(["t": "seen", "phone": late.uuidString]))?["t"] as? String == "error")
        let stranger = try TestClient(path: s.path)
        stranger.send(ServerWire.json(["t": "seen", "phone": other.uuidString]))
        #expect(stranger.waitReply(stranger.request(["t": "ping"])) == nil)
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "hello"]))
        app.send(ServerWire.json(["t": "seen", "phone": late.uuidString]))
        let reply = app.waitReply(app.request(["t": "phones-seen"]))
        let seen = reply?["seen"] as? [String: Double]
        #expect(seen?[id.uuidString].map { abs($0 - Date().timeIntervalSince1970) < 60 } == true)
        #expect(seen?.count == 1 && (reply?["now"] as? Double) != nil)
        // A phone's own (full) connection may not change keys, even subscribed.
        let full = try TestClient(path: s.path)
        full.send(ServerWire.json(["t": "seen", "phone": late.uuidString]))
        _ = full.waitReply(full.request(["t": "subscribe"]))
        #expect(full.waitReply(full.request(["t": "phones", "remove": [id.uuidString]]))?["t"] as? String == "error")
        // Kept across runs, newest only past the cap, and gone with the phone.
        let again = PhoneSeen(socket: s.path)
        #expect(again.all[id] != nil)
        again.forget([id])
        #expect(again.all[id] == nil && again.all[late] != nil)
        again.record(id)
        let first = again.all[id]
        again.record(id, at: Date().addingTimeInterval(5))
        #expect(again.all[id] == first)
        for i in 0..<PhoneSeen.maxPhones { again.record(UUID(), at: Date(timeIntervalSinceNow: Double(i) + 1)) }
        #expect(again.all.count == PhoneSeen.maxPhones && again.all[id] == nil)
    }

    /// The app hands its server each phone's current code; a phone gets only its own, approve-only too, and
    /// can't set any. Codes that don't belong to the phone they're filed under are refused.
    @Test func phonesFetchTheirOwnMachines() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpm-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home + "/.ssh", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let (a, b) = (UUID(), UUID())
        let lines = [a, b].map { "restrict ecdsa-sha2-nistp256 AAAA " + AuthorizedKeys.comment($0) }
        try (lines.joined(separator: "\n") + "\n").write(toFile: home + "/.ssh/authorized_keys", atomically: true, encoding: .utf8)
        let s = try base.hookServer()
        s.home = home
        defer { s.stop() }
        defer { try? FileManager.default.removeItem(atPath: s.phoneSeen.path) }
        defer { try? FileManager.default.removeItem(atPath: s.phoneMachines.path) }
        let box = PairingInfo.Machine(id: UUID().uuidString, name: "Box", user: "u", port: 22, addresses: ["100.64.0.2"], hostKeys: ["SHA256:y"])
        let codeA = PairingInfo(phone: a, machines: [box]).qr
        let app = try TestClient(path: s.path)
        #expect((app.waitReply(app.request(["t": "hello"]))?["features"] as? [String])?.contains("machines") == true)
        #expect(app.waitReply(app.request(["t": "machines-set", "lists": [["phone": b.uuidString, "code": codeA, "known": [String]()]]]))?["t"] as? String == "error")
        #expect(app.waitReply(app.request(["t": "machines-set", "lists": [["phone": a.uuidString, "code": codeA, "known": ["mac", box.id]]]]))?["t"] as? String == "machines-set")
        // Not a phone: nothing.
        #expect(app.waitReply(app.request(["t": "machines"]))?["code"] == nil)

        let phoneA = try TestClient(path: s.path)
        phoneA.send(ServerWire.json(["t": "seen", "phone": a.uuidString]))
        _ = phoneA.waitReply(phoneA.request(["t": "restrict"]))
        let r = phoneA.waitReply(phoneA.request(["t": "machines"]))
        #expect(r?["code"] as? String == codeA && r?["known"] as? [String] == ["mac", box.id])
        #expect(phoneA.waitReply(phoneA.request(["t": "machines-set", "lists": [[String: Any]]()]))?["t"] as? String == "error")

        let phoneB = try TestClient(path: s.path)
        phoneB.send(ServerWire.json(["t": "seen", "phone": b.uuidString]))
        #expect(phoneB.waitReply(phoneB.request(["t": "machines"]))?["code"] == nil)
        #expect(phoneB.waitReply(phoneB.request(["t": "machines-set", "lists": [[String: Any]]()]))?["t"] as? String == "error")
        // Kept for a server started later (a phone's connection when none ran).
        #expect(PhoneMachines(socket: s.path).all[a]?.code == codeA)
    }

    /// The app's connection writes and removes iPhone lines in this user's authorized_keys, running this
    /// server's binary; nobody else may.
    @Test func theAppSetsIPhoneKeys() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cph-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let s = try base.hookServer()
        defer { s.stop() }
        s.sync { s.home = home; s.executable = URL(fileURLWithPath: "/opt/corral/bin/corral-server") }
        let key = try #require(PhoneKey(point: Data([0x04] + [UInt8](repeating: 9, count: 64))))
        let phone = PairedPhone(name: "P", key: key)
        let request: [String: Any] = ["t": "phones", "set": [phone.grant.wire]]
        let other = try TestClient(path: s.path)
        #expect(other.waitReply(other.request(request))?["t"] as? String == "error")
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        #expect(app.waitReply(app.request(request))?["installed"] as? [String] == [phone.id.uuidString])
        let text = try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8)
        #expect(text.hasPrefix(#"restrict,command="/opt/corral/bin/corral-server stdio --phone \#(phone.id.uuidString.lowercased()) --approve-only""#))
        #expect(text.contains("from="))
        // A server the Mac reaches over the internet takes the phone from any address.
        let anywhere: [String: Any] = ["t": "phones", "set": [phone.grant(on: .anywhere).wire]]
        #expect(app.waitReply(app.request(anywhere))?["installed"] as? [String] == [phone.id.uuidString])
        let open = try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8)
        #expect(!open.contains("from=") && open.contains("--approve-only") && open.split(separator: "\n").count == 1)
        #expect(app.waitReply(app.request(["t": "phones", "set": [["id": phone.id.uuidString, "key": "ssh-rsa AAAA"]]]))?["t"] as? String == "error")
        #expect(app.waitReply(app.request(["t": "phones", "remove": [phone.id.uuidString]]))?["installed"] as? [String] == [])
    }
}
