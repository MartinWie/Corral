import CorralCore
import Foundation
import Testing
@testable import CorralKit

/// Hooks from an earlier Corral that had fewer: asked about at launch, never for ones the user doesn't have.
@MainActor
struct HookUpdateTests {
    /// Claude's settings and Codex's hooks as an earlier version left them: one event each is missing.
    func older(_ f: Fixture) throws -> Integrations.Paths {
        let paths = f.env.integrationPaths
        try FileManager.default.createDirectory(at: paths.claudeSettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try Integrations.installClaude(settingsURL: paths.claudeSettings)
        try drop("PostToolUseFailure", from: paths.claudeSettings)
        return paths
    }

    func drop(_ event: String, from url: URL) throws {
        var root = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        var hooks = try #require(root["hooks"] as? [String: Any])
        #expect(hooks.removeValue(forKey: event) != nil)
        root["hooks"] = hooks
        try JSONSerialization.data(withJSONObject: root).write(to: url)
    }

    @Test func olderHooksAreOfferedAndUpdated() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let paths = try older(f)
        f.manager.refreshIntegrations()
        #expect(f.manager.integrations.older == [.claude])

        let before = try Data(contentsOf: paths.claudeSettings)
        f.ui.chooseAnswer = 1
        f.manager.offerHookUpdate()
        #expect(f.ui.choices == ["Update status hooks for Claude Code?"])
        #expect(try Data(contentsOf: paths.claudeSettings) == before)

        f.ui.chooseAnswer = 0
        f.manager.offerHookUpdate()
        #expect(f.manager.integrations.claude && f.manager.integrations.older.isEmpty)
        #expect(f.ui.confirms.isEmpty)
        f.manager.offerHookUpdate()
        #expect(f.ui.choices.count == 2)
    }

    @Test func neverInstalledOrRemovedHooksAreNot() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let settings = f.env.integrationPaths.claudeSettings
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}"#.utf8).write(to: settings)
        f.manager.refreshIntegrations()
        #expect(f.manager.missingIntegrations.contains(.claude))
        f.manager.offerHookUpdate()

        _ = try older(f)
        f.manager.setHooksRemoved(.claude, true)
        f.manager.refreshIntegrations()
        f.manager.offerHookUpdate()
        #expect(f.ui.choices.isEmpty)
    }

    @Test func codexHooksFromAnEarlierVersionCountAsOlder() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let paths = f.env.integrationPaths
        try FileManager.default.createDirectory(at: paths.codexHooks.deletingLastPathComponent(), withIntermediateDirectories: true)
        #expect(Integrations.status(paths: paths).older.isEmpty)
        try Integrations.updateCodex(hooksURL: paths.codexHooks)
        #expect(Integrations.status(paths: paths).older.isEmpty)
        try drop("Interrupt", from: paths.codexHooks)
        #expect(Integrations.status(paths: paths).older == [.codex])
    }
}
