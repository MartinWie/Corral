@testable import CorralCore
import Foundation
import Testing

@Suite struct ConversationFilesTests {
    let root = URL(fileURLWithPath: PiPaths.canonical(NSTemporaryDirectory())).appendingPathComponent("cf-\(UUID().uuidString)")
    var files: ConversationFiles {
        .init(roots: .init(claude: root.appendingPathComponent("claude").path, codex: "/none", pi: root.appendingPathComponent("pi").path),
              aside: root.appendingPathComponent("aside"))
    }

    func put(_ path: String, _ data: Data) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    @Test func aClaudeConversationGoesInParts() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased(), all = Data((0..<(ConversationFiles.part + 1000)).map { UInt8(truncatingIfNeeded: $0) })
        try put("claude/-old/\(id).jsonl", all)
        let one = try #require(files.read(.claude, id: id, offset: 0)), two = try #require(files.read(.claude, id: id, offset: Int64(ConversationFiles.part)))
        #expect(one.size == Int64(all.count) && one.data + two.data == all && one.name == "\(id).jsonl")
        let cwd = root.path + "/new place.x"
        #expect(try files.write(.claude, name: one.name, cwd: cwd, offset: 0, data: one.data, last: false) == nil)
        // Not in order: refused, nothing half written is found.
        #expect(throws: ConversationFiles.Refused.self) { try files.write(.claude, name: one.name, cwd: cwd, offset: 5, data: two.data, last: true) }
        #expect(try files.write(.claude, name: one.name, cwd: cwd, offset: Int64(one.data.count), data: two.data, last: true) == id)
        let folder = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        #expect(try Data(contentsOf: root.appendingPathComponent("claude/\(folder)/\(id).jsonl")) == all)
        // Back again: the older one is kept aside.
        #expect(try files.write(.claude, name: one.name, cwd: cwd, offset: 0, data: Data("x".utf8), last: true) == id)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("aside").path).count == 1)
    }

    @Test func aPiConversationWorksInItsNewFolder() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let name = "2026-01-01_a.jsonl"
        try put("pi/--old--/\(name)", Data("{\"type\":\"session\",\"version\":3,\"id\":\"a\",\"cwd\":\"/old\"}\n{\"type\":\"message\"}\n".utf8))
        let old = root.appendingPathComponent("pi/--old--/\(name)").path
        let part = try #require(files.read(.pi, id: old, offset: 0)), cwd = root.path + "/b"
        let id = try #require(try files.write(.pi, name: part.name, cwd: cwd, offset: 0, data: part.data, last: true))
        #expect(id.hasPrefix(root.path + "/pi/--") && id != old && id.hasSuffix("-b--/\(name)"))
        let lines = try String(contentsOfFile: id, encoding: .utf8).split(separator: "\n")
        let header = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        #expect(header?["cwd"] as? String == cwd && header?["id"] as? String == "a" && lines[1] == "{\"type\":\"message\"}")
        #expect(throws: ConversationFiles.Refused.self) { try files.write(.pi, name: name, cwd: cwd, offset: 0, data: Data("no\n".utf8), last: true) }
        // The one in place stays when a new one is no good.
        #expect(FileManager.default.fileExists(atPath: id))
    }

    @Test func refusesWhatIsNoConversation() {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString
        for name in ["../\(id).jsonl", "x.jsonl", "\(id).txt", ".\(id).jsonl", ""] {
            #expect(throws: ConversationFiles.Refused.self, "\(name)") { try files.write(.claude, name: name, cwd: "/w", offset: 0, data: Data(), last: true) }
        }
        #expect(throws: ConversationFiles.Refused.self) { try files.write(.codex, name: "\(id).jsonl", cwd: "/w", offset: 0, data: Data(), last: true) }
        #expect(throws: ConversationFiles.Refused.self) {
            try files.write(.claude, name: "\(id).jsonl", cwd: "/" + String(repeating: "w", count: 220), offset: 0, data: Data(), last: true)
        }
        #expect(files.read(.claude, id: id, offset: 0) == nil && files.read(.codex, id: id, offset: 0) == nil && files.read(.claude, id: "../x", offset: 0) == nil)
        #expect(throws: ConversationFiles.Refused.self) { try files.reply(["agent": "claude"]) }
        #expect(throws: ConversationFiles.Refused.self) { try files.reply(["agent": "claude", "offset": 0, "data": "%%"]) }
    }
}
