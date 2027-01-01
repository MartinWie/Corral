import Foundation
import Testing
@testable import CorralCore

struct ConversationTests {
    private func lines(_ objects: [[String: Any]]) -> Data {
        objects.reduce(Data()) { $0 + (try! JSONSerialization.data(withJSONObject: $1)) + Data([0x0A]) }
    }

    /// Read by hand, as the formatter has it; other forms still go to that.
    @Test func timesAreReadAsTheFormatterReadsThem() {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // Every day for 140 years, at another time each.
        for day in 0..<51_000 {
            let s = f.string(from: Date(timeIntervalSince1970: Double(day) * 86_400 + Double(day * 7919 % 86_400) + Double(day % 1000) / 1000))
            guard let expected = f.date(from: s)?.timeIntervalSince1970, let read = Conversation.timestamp(s), abs(read - expected) < 0.0005 else {
                Issue.record("\(s)")
                return
            }
        }
        for s in ["2026-12-01T10:00:00Z", "2026-12-01T10:00:00.000+02:00", "2026-02-29T10:00:00.000Z", "2026-12-01T10:00:00.12Z", "2026-13-01T10:00:00.000Z", "2026-12-01 10:00:00.000Z", "nonsense", ""] {
            #expect(Conversation.timestamp(s) == (f.date(from: s) ?? ISO8601DateFormatter().date(from: s))?.timeIntervalSince1970, "\(s)")
        }
    }

    @Test func eachAgentsMessagesAndToolCalls() throws {
        let claude = Conversation.parse(agent: "claude", lines([
            ["type": "user", "message": ["content": "Fix the login test"], "timestamp": "2026-12-01T10:00:00.000Z"],
            ["type": "user", "message": ["content": "<system-reminder>noise</system-reminder>"]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Looking."],
                                                          ["type": "tool_use", "name": "Bash", "input": ["command": "swift test\nmore"]]]]],
            ["type": "assistant", "isSidechain": true, "message": ["content": [["type": "text", "text": "subagent"]]]],
        ]))
        #expect(claude.map(\.role) == ["user", "assistant", "tool"])
        #expect(claude[2].text == "Bash swift test" && claude[0].ts == 1_796_119_200)

        let pi = Conversation.parse(agent: "pi", lines([
            ["type": "message", "message": ["role": "user", "content": [["type": "text", "text": "hi"]]]],
            ["type": "message", "message": ["role": "assistant", "content": [["type": "toolCall", "name": "read", "arguments": ["path": "/a"]],
                                                                             ["type": "text", "text": "done"]]]],
            ["type": "message", "message": ["role": "toolResult", "content": "file dump"]],
        ]))
        #expect(pi.map(\.text) == ["hi", "Read /a", "done"])

        let rollout = try Data(contentsOf: #require(Bundle.module.url(forResource: "Codex-0.177.1/rollout", withExtension: "jsonl")))
        let codex = Conversation.parse(agent: "codex", rollout)
        #expect(codex.first?.role == "user" && codex.contains { $0.role == "assistant" })
        #expect(Conversation.parse(agent: "codex", lines([["type": "event_msg", "payload": ["type": "exec_command_begin", "command": ["bash", "-lc", "ls"]]]])).first?.text == "Run ls")

        let export = try JSONSerialization.data(withJSONObject: ["info": [:], "messages": [
            ["info": ["role": "user", "time": ["created": 1_700_000_000_000.0]], "parts": [["type": "text", "text": "go"]]],
            ["info": ["role": "assistant"], "parts": [["type": "step-start"], ["type": "tool", "tool": "bash", "state": ["input": ["command": "make"]]],
                                                     ["type": "text", "text": "built"]]],
        ]])
        let open = Conversation.parseOpenCode(Data("log line\n".utf8) + export)
        #expect(open.map(\.text) == ["go", "Bash make", "built"] && open[0].ts == 1_700_000_000)
    }

    /// Claude's questions show with their answers (`toolUseResult.answers`, matched by the call's id).
    @Test func questionsCarryTheirAnswers() {
        let ask: [String: Any] = ["type": "tool_use", "id": "toolu_1", "name": "AskUserQuestion", "input": ["questions": [
            ["question": "Pick a color", "header": "Color", "options": [["label": "Red"], ["label": "Blue"]]],
            ["question": "Pick sizes", "header": "Sizes", "multiSelect": true, "options": [["label": "S"], ["label": "L"]]],
        ]]]
        let parsed = Conversation.parse(agent: "claude", lines([
            ["type": "assistant", "message": ["content": [ask]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "toolu_1", "content": "answered"]]],
             "toolUseResult": ["answers": ["Pick a color": "Blue", "Pick sizes": "S, L"]]],
            ["type": "assistant", "message": ["content": [["type": "text", "text": "Blue it is."]]]],
        ]))
        #expect(parsed.map(\.role) == ["question", "assistant"])
        #expect(parsed[0].asked == [.init(header: "Color", question: "Pick a color", answer: "Blue"),
                                   .init(header: "Sizes", question: "Pick sizes", answer: "S, L")])
        #expect((parsed[0].wire["asked"] as? [[String: Any]])?.last?["answer"] as? String == "S, L")
        // Still waiting: no answer yet.
        let open = Conversation.parse(agent: "claude", lines([["type": "assistant", "message": ["content": [ask]]]]))
        #expect(open.first?.asked?.allSatisfy { $0.answer == nil } == true)
    }

    /// Pages: each message knows where its line starts; a page ends where the next one's first message starts.
    @Test func transcriptsReadInPages() {
        let objects: [[String: Any]] = (0..<(Conversation.maxMessages + 5)).map {
            ["type": "user", "message": ["content": "message \($0)"]]
        }
        let data = lines(objects)
        let last = Conversation.page(agent: "claude", data, start: 0)
        #expect(last.messages.count == Conversation.maxMessages && last.messages.first?.text == "message 5")
        #expect(last.start > 0 && last.start == last.messages.first?.at)
        let before = data.prefix(Int(last.start))
        let first = Conversation.page(agent: "claude", before, start: 0)
        #expect(first.messages.map(\.text) == (0..<5).map { "message \($0)" } && first.start == 0)
        #expect(first.messages[1].at == Int64(data.firstIndex(of: 0x0A)! + 1))
    }

    /// A look for news is short; OpenCode's export, which has no pages, is long but bounded.
    @Test func newsIsShortAndAnExportBounded() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try lines((0..<300).map { ["type": "user", "message": ["content": "\($0)"]] }).write(to: dir.appendingPathComponent("t.jsonl"))
        let place = Conversation.Place(root: dir.path, parts: ["t.jsonl"])
        #expect(Conversation.read(agent: "claude", place)?.messages?.count == Conversation.maxMessages)
        let news = try #require(Conversation.read(agent: "claude", place, since: 5))
        #expect(news.messages?.count == Conversation.maxNews && news.messages?.last?.text == "299" && news.start == news.messages?.first?.at)
        func export(_ n: Int, _ text: String) throws -> [Conversation.Message] {
            Conversation.parseOpenCode(try JSONSerialization.data(withJSONObject: ["messages": (0..<n).map {
                ["info": ["role": "user"], "parts": [["type": "text", "text": "\($0) \(text)"]]]
            }]))
        }
        #expect(try export(900, "x").count == 900)
        let long = try export(400, String(repeating: "x", count: 7000))
        #expect(long.count < 160 && long.count > 100 && long.last?.text.hasPrefix("399 ") == true)
    }

    /// A phone that says what it has gets only what is new, and has the same in the end as one that reads it all.
    @Test func newsHoldOnlyWhatIsNew() throws {
        let (dir, place) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.jsonl")
        func say(_ s: String) -> [String: Any] { ["type": "assistant", "message": ["content": [["type": "text", "text": s], ["type": "tool_use", "name": "Bash", "input": ["command": s]]]]] }
        let asks: [String: Any] = ["type": "assistant", "message": ["content": [["type": "tool_use", "id": "q", "name": "AskUserQuestion", "input": ["questions": [["question": "Which?"]]]]]]]
        let answer: [String: Any] = ["type": "user", "toolUseResult": ["answers": ["Which?": "This"]], "message": ["content": [["type": "tool_result", "tool_use_id": "q"]]]]
        let quiet: [String: Any] = ["type": "x", "v": "output"]
        var data = lines((0..<20).map { say("\($0)") })
        try data.write(to: file)
        var has = try #require(Conversation.read(agent: "claude", place)), sent: [Int] = []
        func look() throws {
            try data.write(to: file)
            let news = try #require(Conversation.read(agent: "claude", place, since: has.size, newOnly: true)), all = try #require(Conversation.read(agent: "claude", place))
            guard let new = news.messages else { return sent.append(0) }
            sent.append(new.count)
            // As the phone puts them together.
            #expect(news.start <= has.size)
            has = .init(messages: has.messages!.filter { $0.at! < news.start } + new, start: 0, size: news.size)
            #expect(has.messages == all.messages)
        }
        for next in [[say("new")], [quiet], [quiet, say("after output")], [asks], [say("meanwhile")], [answer], []] {
            data += lines(next)
            try look()
        }
        #expect(sent == [2, 0, 2, 1, 2, 3, 0])
        // Looked at in the middle of a line, and before its line break.
        let whole = lines([say("cut")])
        data += whole.prefix(30)
        try look()
        data += whole.dropFirst(30).dropLast()
        try look()
        data += whole.suffix(1) + lines([say("next")])
        try look()
        #expect(sent.suffix(3) == [0, 2, 4])
        // More than a page, or a file written anew: as before.
        data += lines((0..<100).map { say("\($0)") })
        try data.write(to: file)
        let many = try #require(Conversation.read(agent: "claude", place, since: has.size, newOnly: true))
        #expect(many.messages?.count == Conversation.maxNews && many.start > has.size)
        #expect(Conversation.read(agent: "claude", place, since: Int64(data.count) + 5, newOnly: true)?.messages?.count == Conversation.maxNews)
    }

    /// A line longer than the window (an image in a tool result) doesn't end the history.
    @Test func pagesStepOverLongLines() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let long: [String: Any] = ["type": "user", "toolUseResult": String(repeating: "x", count: 5000)]
        let place = Conversation.Place(root: dir.path, parts: ["t.jsonl"])
        for objects in [[["type": "user", "message": ["content": "first"]], long],
                        [["type": "user", "message": ["content": "first"]], long, ["type": "user", "message": ["content": "last"]]]] as [[[String: Any]]] {
            try lines(objects).write(to: dir.appendingPathComponent("t.jsonl"))
            var texts: [String] = [], end: Int64?
            for _ in 0..<10 {
                let page = try #require(Conversation.read(agent: "claude", place, before: end, window: 1000))
                texts = (page.messages ?? []).map(\.text) + texts
                #expect(page.start < end ?? page.size)
                end = page.start
                if page.start == 0 { break }
            }
            #expect(texts == (objects.count == 2 ? ["first"] : ["first", "last"]) && end == 0)
        }
        // More of them than one request reads: it still gets further back.
        try lines([["type": "user", "message": ["content": "first"]], ["type": "x", "v": String(repeating: "x", count: 40_000)]])
            .write(to: dir.appendingPathComponent("t.jsonl"))
        let stuck = try #require(Conversation.read(agent: "claude", place, window: 1000))
        #expect(stuck.messages?.isEmpty == true && stuck.start > 0 && stuck.start < stuck.size - 5_000)
        #expect(Conversation.read(agent: "claude", place, since: stuck.size)?.messages == nil)
        #expect(Conversation.read(agent: "claude", place, since: stuck.size - 1)?.messages != nil)
    }

    /// One line can hold several messages: a page never starts in the middle of one.
    @Test func pagesKeepLinesWhole() {
        let double: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": "a"], ["type": "text", "text": "b"]]]]
        let data = lines([double] + (1..<Conversation.maxMessages).map { ["type": "user", "message": ["content": "\($0)"]] })
        let page = Conversation.page(agent: "claude", data, start: 0)
        #expect(page.messages.count == Conversation.maxMessages + 1 && page.messages.first?.text == "a" && page.start == 0)
    }

    @Test func onlyTheAgentsOwnFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: dir) }
        let roots = Conversation.Roots(claude: dir.path + "/claude", codex: dir.path + "/codex", pi: dir.path + "/pi")
        let id = UUID().uuidString.lowercased()
        let project = dir.appendingPathComponent("claude/-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent(id + ".jsonl")
        try lines([["type": "user", "message": ["content": "first"]], ["type": "user", "message": ["content": "second"]]]).write(to: file)

        let byPath = try #require(Conversation.locate(agent: "claude", path: file.path, id: nil, roots: roots))
        #expect(byPath.parts == ["-repo", id + ".jsonl"])
        #expect(Conversation.locate(agent: "claude", path: nil, id: id, roots: roots) == byPath, "found by id")
        // Resumed in another folder: its hooks name a file there, which Claude hasn't written (yet).
        let there = roots.claude + "/-elsewhere/\(id).jsonl"
        #expect(Conversation.locate(agent: "claude", path: there, id: id, roots: roots) == byPath)
        #expect(Conversation.locate(agent: "claude", path: there, id: UUID().uuidString, roots: roots)?.path == there)
        #expect(Conversation.locate(agent: "claude", path: "/etc/passwd.jsonl", id: nil, roots: roots) == nil)
        #expect(Conversation.locate(agent: "claude", path: roots.claude + "/../x/a.jsonl", id: nil, roots: roots) == nil)
        #expect(Conversation.locate(agent: "pi", path: nil, id: roots.claude + "/-repo/\(id).jsonl", roots: roots) == nil)

        let whole = try #require(Conversation.tail(byPath))
        #expect(Conversation.parse(agent: "claude", whole.data).map(\.text) == ["first", "second"])
        let cut = try #require(Conversation.tail(byPath, window: Int(whole.size) - 5))
        #expect(Conversation.parse(agent: "claude", cut.data).map(\.text) == ["second"], "a cut first line is dropped")
        #expect(cut.start == Int64(whole.data.firstIndex(of: 0x0A)! + 1), "where the kept part starts")
        let earlier = try #require(Conversation.tail(byPath, before: cut.start))
        #expect(Conversation.parse(agent: "claude", earlier.data).map(\.text) == ["first"] && earlier.start == 0)

        let link = project.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(Conversation.tail(Conversation.Place(root: roots.claude, parts: ["-repo", "link.jsonl"])) == nil, "links aren't followed")

        let day = dir.appendingPathComponent("codex/2026/12/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Data().write(to: day.appendingPathComponent("rollout-2026-12-01T10-00-00-\(id).jsonl"))
        #expect(Conversation.locate(agent: "codex", path: nil, id: id, roots: roots)?.parts.prefix(3) == ["2026", "12", "01"])
    }

    private func scratch() throws -> (dir: URL, place: Conversation.Place) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("conv-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, Conversation.Place(root: dir.path, parts: ["t.jsonl"]))
    }

    /// What is typed while Claude works waits in its queue, then is read in the middle of the turn or begins the next one.
    @Test func waitingMessagesShowUntilTheyAreRead() throws {
        let (dir, place) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        func queue(_ operation: String, _ text: String? = nil) -> [String: Any] {
            var o: [String: Any] = ["type": "queue-operation", "operation": operation]
            o["content"] = text
            return o
        }
        func read(_ objects: [[String: Any]]) throws -> (said: [String], waiting: [String]) {
            try lines(objects).write(to: dir.appendingPathComponent("t.jsonl"))
            let page = try #require(Conversation.read(agent: "claude", place))
            return ((page.messages ?? []).map(\.text), page.queued.map(\.text))
        }
        var all: [[String: Any]] = [["type": "user", "message": ["content": "go"]],
                                    queue("enqueue", "<task-notification>a job</task-notification>"),
                                    queue("enqueue", "\n<pasted_content id=\"1\">\nalso this\n</pasted_content>"), queue("enqueue", "and that")]
        #expect(try read(all) == (["go"], ["also this", "and that"]))
        all += [queue("remove", "\n<pasted_content id=\"1\">\nalso this\n</pasted_content>"),
                ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "prompt", "prompt": "also this"]],
                ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "task-notification", "prompt": "a job"]],
                ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "prompt", "isMeta": true, "prompt": "another agent"]]]
        #expect(try read(all) == (["go", "also this"], ["and that"]))
        // Which one isn't said: the user's goes first.
        #expect(try read(all + [queue("dequeue"), ["type": "user", "message": ["content": "and that"]]]) == (["go", "also this", "and that"], []))
        #expect(try read(all + [queue("popAll", "and that")]) == (["go", "also this"], []))
        // An earlier page has none.
        #expect(Conversation.read(agent: "claude", place, before: 60)?.queued.isEmpty == true)
    }

    @Test func whatClaudeAddsIsToldApart() {
        let parsed = Conversation.parse(agent: "claude", lines([
            ["type": "user", "message": ["content": "<command-name>/model</command-name>\n<command-message>model</command-message>\n<command-args>opus</command-args>"]],
            ["type": "user", "message": ["content": "<bash-input> ls</bash-input>"]],
            ["type": "user", "message": ["content": "<bash-stdout>a</bash-stdout><bash-stderr></bash-stderr>"]],
            ["type": "system", "subtype": "compact_boundary", "content": "Conversation compacted"],
            ["type": "user", "isCompactSummary": true, "message": ["content": "This session is being continued"]],
            ["type": "user", "message": ["content": [["type": "text", "text": "[Request interrupted by user]"]]]],
            ["type": "user", "message": ["content": "See <pasted_content id=\"a1\">\nthis\n</pasted_content>"]],
        ]))
        #expect(parsed.map(\.role) == ["command", "command", "note", "note", "user"])
        #expect(parsed.map(\.text) == ["/model opus", "! ls", "Conversation compacted", "Interrupted", "See \nthis"])
        let answer = Conversation.Message(role: "assistant", text: "done")
        #expect(Conversation.lastAnswer([answer] + parsed.prefix(3)) == "done" && Conversation.lastAnswer([answer] + parsed) == nil)
    }

    @Test func toolCallsHaveAShortLine() {
        func short(_ name: String, _ input: [String: Any]) -> [String?] {
            let m = Conversation.tool(name, input, nil)
            return [m.text, m.title]
        }
        #expect(short("Bash", ["command": "swift test\nx", "description": "Run tests"]) == ["Bash swift test", "Run tests"])
        #expect(short("bash", ["command": "ls"]) == ["Bash ls", nil])
        #expect(short("Read", ["file_path": "/a/b/c.swift"]) == ["Read /a/b/c.swift", "Read c.swift"])
        #expect(short("Agent", ["description": "Find it", "prompt": "…"]) == ["Agent Find it", "Find it"])
        #expect(short("mcp__my_mail__send_draft", [:]) == ["My mail: send draft", nil])
    }

    /// Images the user sent and those tools returned, each read by its line and place in it; also from a line longer than the window.
    @Test func imagesAreFoundAndRead() throws {
        let (dir, place) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = Self.png, data = png.base64EncodedString()
        let claude: [String: Any] = ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": data]]
        try lines([
            ["type": "user", "message": ["content": [["type": "text", "text": "[Image #1] What is this?"], claude, claude]]],
            ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t", "content": [claude]]]], "toolUseResult": String(repeating: "x", count: 5000)],
            ["type": "attachment", "attachment": ["type": "queued_command", "commandMode": "prompt", "prompt": [["type": "text", "text": "[Image #2]"], claude]]],
        ]).write(to: dir.appendingPathComponent("t.jsonl"))
        let messages = try #require(Conversation.read(agent: "claude", place)?.messages)
        let size = try #require(ImageSize(2, 1))
        #expect(messages.map(\.role) == ["user", "image", "user"] && messages.map(\.text) == ["What is this?", "Image", ""])
        #expect(messages.map(\.images) == [[size, size], [size], [size]])
        #expect(messages[0].wire["images"] as? [[Int]] == [[2, 1], [2, 1]])
        for (m, n) in [(0, 1), (1, 0), (2, 0)] {
            #expect(Conversation.picture(agent: "claude", place, at: try #require(messages[m].at), n: n, side: nil) == png)
        }
        let at = try #require(messages[1].at)
        #expect(Conversation.picture(agent: "claude", place, at: at, n: 1, side: nil) == nil)
        #expect(Conversation.picture(agent: "claude", place, at: at + 1, n: 0, side: nil) == nil, "only from a line's start")
        #if canImport(ImageIO)
        #expect(ImageSize(header: try #require(Conversation.picture(agent: "claude", place, at: at, n: 0, side: 300))) == size)
        #endif
        // The last page's window ends inside the long line.
        #expect(Conversation.read(agent: "claude", place, before: messages[2].at, window: 1000)?.messages?.last?.role == "image")

        // News begin where the phone's end, also with a long line between.
        let news = try #require(Conversation.read(agent: "claude", place, since: at, window: 1000))
        #expect(news.start <= at && news.messages?.suffix(2).map(\.role) == ["image", "user"])
        // A few bytes that decode to gigabytes aren't sent.
        var huge = png
        huge.replaceSubrange(16..<24, with: [0, 1, 0, 0, 0, 1, 0, 0])
        try lines([["type": "user", "message": ["content": [["type": "image", "source": ["data": huge.base64EncodedString()]]]]]]).write(to: dir.appendingPathComponent("h.jsonl"))
        #expect(Conversation.picture(agent: "claude", .init(root: dir.path, parts: ["h.jsonl"]), at: 0, n: 0, side: nil) == nil)

        let pi: [String: Any] = ["type": "image", "data": data, "mimeType": "image/png"]
        let parsed = Conversation.parse(agent: "pi", lines([
            ["type": "message", "message": ["role": "toolResult", "toolName": "read", "content": [["type": "text", "text": "Read image file"], pi]]],
            ["type": "message", "message": ["role": "user", "content": [["type": "text", "text": "And this?"], pi]]],
            ["type": "compaction", "summary": "…"],
        ]))
        #expect(parsed.map(\.role) == ["image", "user", "note"] && parsed.prefix(2).allSatisfy { $0.images == [size] })
    }

    @Test func sizesComeFromAFilesFirstBytes() {
        func size(_ bytes: [UInt8]) -> [Int]? { ImageSize(header: Data(bytes + Array(repeating: 0, count: 30))).map { [$0.width, $0.height] } }
        #expect(ImageSize(header: Self.png) == ImageSize(2, 1))
        #expect(size(Array("GIF89a".utf8) + [0x40, 0x01, 0xF0, 0x00]) == [320, 240])
        // Past an APP0 and a table.
        #expect(size([0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 1, 2, 0xFF, 0xC4, 0, 3, 9, 0xFF, 0xC2, 0, 11, 8, 0x01, 0x00, 0x02, 0x00]) == [512, 256])
        #expect(size(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBPVP8X".utf8) + [10, 0, 0, 0, 0, 0, 0, 0, 0x3F, 0x01, 0, 0xEF, 0, 0]) == [320, 240])
        #expect(size(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBPVP8L".utf8) + [10, 0, 0, 0, 0x2F, 0x3F, 0xC1, 0x3B, 0]) == [320, 240])
        #expect(size(Array("%PDF".utf8)) == nil && ImageSize(header: Data()) == nil && ImageSize(header: Data([0xFF, 0xD8, 0xFF])) == nil)
    }

    /// 2×1 pixels.
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAADUlEQVR4nGP4zwAE/wEHAAH/4iOeWQAAAABJRU5ErkJggg==")!
}
