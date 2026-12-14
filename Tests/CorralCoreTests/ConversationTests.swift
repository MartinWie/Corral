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

        let link = project.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(Conversation.tail(Conversation.Place(root: roots.claude, parts: ["-repo", "link.jsonl"])) == nil, "links aren't followed")

        let day = dir.appendingPathComponent("codex/2026/12/01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Data().write(to: day.appendingPathComponent("rollout-2026-12-01T10-00-00-\(id).jsonl"))
        #expect(Conversation.locate(agent: "codex", path: nil, id: id, roots: roots)?.parts.prefix(3) == ["2026", "12", "01"])
    }
}
