import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// `corral-server hooks install|remove`: Corral's reporters on a host, only for agents that ran there.
struct HostHooksTests {
    func run(_ args: [String], home: URL) throws -> Int32 {
        let binary: URL = try #require(ServerBinary.path)
        let p = Process()
        p.executableURL = binary
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        env["CLAUDE_CONFIG_DIR"] = nil
        env["PI_CODING_AGENT_DIR"] = "~/pi-config"
        p.environment = env
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    @Test func onlyWhereClaudeRan() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = home.appendingPathComponent(".claude/settings.json")
        #expect(try run(["hooks", "install"], home: home) == 0)
        #expect(!FileManager.default.fileExists(atPath: settings.deletingLastPathComponent().path))

        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"model":"opus"}"#.utf8).write(to: settings)
        #expect(try run(["hooks", "install"], home: home) == 0)
        let added = try String(contentsOf: settings, encoding: .utf8)
        #expect(added.contains("CORRAL_HOOK") && added.contains("opus"))
        #expect(try run(["hooks", "remove"], home: home) == 0)
        let removed = try String(contentsOf: settings, encoding: .utf8)
        #expect(!removed.contains("CORRAL_HOOK") && removed.contains("opus"))
    }

    @Test func piAndOpenCodeToo() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hh-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let pi = home.appendingPathComponent("pi-config/extensions/corral.ts")
        let oc = home.appendingPathComponent(".config/opencode/plugin/corral.js")
        let theirs = home.appendingPathComponent("pi-config/extensions/other.ts")
        try FileManager.default.createDirectory(at: theirs.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: oc.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("theirs".utf8).write(to: theirs)
        #expect(try run(["hooks", "install"], home: home) == 0)
        #expect(try String(contentsOf: pi, encoding: .utf8) == Integrations.piExtension)
        #expect(try String(contentsOf: oc, encoding: .utf8) == Integrations.opencodePlugin)
        #expect(try run(["hooks", "remove"], home: home) == 0)
        #expect(!FileManager.default.fileExists(atPath: pi.path) && !FileManager.default.fileExists(atPath: oc.path))
        #expect(FileManager.default.fileExists(atPath: theirs.path))
    }
}
