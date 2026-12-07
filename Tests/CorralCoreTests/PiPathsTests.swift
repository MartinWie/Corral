#if canImport(Darwin)
@testable import CorralCore
import Foundation
import Testing

struct PiPathsTests {
    @Test func searchAndHookDiscoveryUseTheSelectedProfile() throws {
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        var env = ["PI_CODING_AGENT_DIR": "~/profile"]
        let hooks = Integrations.Paths.standard(home: home) { env[$0] }
        #expect(hooks.piExtensionDir.path == home.path + "/profile/extensions")
        #expect(!Integrations.toolPresent(.pi, paths: hooks))
        let agent = hooks.piExtensionDir.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: agent, withIntermediateDirectories: true)
        #expect(Integrations.toolPresent(.pi, paths: hooks))

        func roots() -> SearchIndex.Roots { .standard(home: home) { env[$0] } }
        #expect(!roots().piFlat && roots().piSessions.path == agent.path + "/sessions")
        try Data(#"{"sessionDir":"~/saved"}"#.utf8).write(to: agent.appendingPathComponent("settings.json"))
        #expect(roots().piFlat && roots().piSessions.path == home.path + "/saved")
        env["PI_CODING_AGENT_SESSION_DIR"] = home.path + "/override"
        #expect(roots().piFlat && roots().piSessions.path == home.path + "/override")
    }
}
#endif
