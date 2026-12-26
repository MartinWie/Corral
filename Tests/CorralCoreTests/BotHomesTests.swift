@testable import CorralCore
import Foundation
import Testing

@Suite struct BotHomesTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bh-\(UUID().uuidString)")

    func ask(_ m: [String: Any]) -> [String: Any] { BotHomes(root: root).reply(m, home: root.path, conversations: .init(claude: root.appendingPathComponent("claude").path, codex: "/none", pi: root.appendingPathComponent("pi").path)) { $0 == .claude } }

    @Test func keepsWhatItReplaces() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ask(["name": "ada-1", "put": ["SOUL.md": "one"], "agent": "claude", "directory": "/"])
        #expect(first["files"] as? [String: String] == ["SOUL.md": "one"] && first["hooks"] as? Bool == true)
        #expect(first["directory"] as? String == "/" && first["path"] as? String == root.appendingPathComponent("ada-1").path)
        let second = ask(["name": "ada-1", "put": ["SOUL.md": "two", "MEMORY.md": ""], "agent": "pi", "directory": "/not/there"])
        #expect(second["files"] as? [String: String] == ["SOUL.md": "two", "MEMORY.md": ""])
        #expect(second["hooks"] as? Bool == false && second["directory"] == nil)
        _ = ask(["name": "ada-1", "put": ["SOUL.md": "two"]])
        let removed = root.appendingPathComponent(".removed")
        let kept = try FileManager.default.contentsOfDirectory(at: removed, includingPropertiesForKeys: nil)
        #expect(try kept.map { try String(contentsOf: $0, encoding: .utf8) } == ["one"])
        #expect(ask(["name": "ada-1", "retire": true])["t"] as? String == "bot-home")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("ada-1").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: removed.path).count == 2)
    }

    /// Half a file would replace the app's whole copy.
    @Test func aTooLargeFileIsRefusedNotCut() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        _ = ask(["name": "ada", "put": ["SOUL.md": "x", "MEMORY.md": ""]])
        try Data(repeating: 97, count: BotHomes.maxFile + 1).write(to: root.appendingPathComponent("ada/MEMORY.md"))
        let r = ask(["name": "ada"])
        #expect(r["t"] as? String == "error" && r["files"] == nil && (r["error"] as? String)?.hasPrefix("MEMORY.md is larger") == true)
    }

    /// Saved before servers and pictures: nothing is lost over a key that wasn't there.
    @Test func anOlderBotsFileOpens() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(#"{"bots":[],"channels":[],"seats":[],"unread":{"a":1}}"#.utf8).write(to: root.appendingPathComponent("bots.json"))
        let store = BotStore(root: root)
        #expect(!store.unreadable && store.state.unread == ["a": 1] && store.state.retired.isEmpty)
    }

    @Test func staysInItsFolder() {
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["", "../x", "a/b", ".removed", "ä", String(repeating: "a", count: 121)] {
            #expect(ask(["name": name])["t"] as? String == "error", "\(name)")
        }
        #expect(ask(["name": "ada", "put": ["../x": "y"]])["t"] as? String == "error")
        #expect(ask(["name": "ada", "put": ["SOUL.md": String(repeating: "x", count: BotHomes.maxFile + 1)]])["t"] as? String == "error")
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }
}
