import Foundation
import Testing
@testable import CorralCore

struct ConversationTests {
    private func lines(_ objects: [[String: Any]]) -> Data {
        objects.reduce(Data()) { $0 + (try! JSONSerialization.data(withJSONObject: $1)) + Data([0x0A]) }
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
        #expect(stuck.messages?.isEmpty == true && stuck.start > 0 && stuck.start < stuck.size - 10_000)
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
}
