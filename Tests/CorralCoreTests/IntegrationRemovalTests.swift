import Foundation
import Testing
@testable import CorralCore
import CorralWire

/// A PI extension Corral shipped, from Tests/Fixtures (shared with CorralKitTests).
func piFixture(_ name: String = "pi-hook-874.ts") -> String {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures").appendingPathComponent(name)
    return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
}

/// Removing the status hooks takes out only Corral's parts and keeps a backup of Claude's settings.
struct IntegrationRemovalTests {
    func dir() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("corral-rm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func claudeKeepsEverythingButCorralsHooks() throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let settings = d.appendingPathComponent("settings.json")
        // The user's own Stop hook, one in a group Corral shares, and an unrelated setting.
        let mine = ["type": "command", "command": "say done"]
        let user: [String: Any] = ["model": "opus", "hooks": ["Stop": [["hooks": [mine]]]]]
        try JSONSerialization.data(withJSONObject: user).write(to: settings)
        _ = try Integrations.installClaude(settingsURL: settings)
        #expect(Integrations.status(paths: .init(claudeSettings: settings, opencodePluginDir: d, piExtensionDir: d)).claude)

        let backup = try #require(try Integrations.uninstallClaude(settingsURL: settings))
        #expect(FileManager.default.fileExists(atPath: backup.path))
        let after = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(after["model"] as? String == "opus")
        let hooks = try #require(after["hooks"] as? [String: Any])
        #expect(Array(hooks.keys) == ["Stop"])
        let stop = try #require(hooks["Stop"] as? [[String: Any]])
        #expect((stop.first?["hooks"] as? [[String: String]]) == [mine])
        #expect(!Integrations.status(paths: .init(claudeSettings: settings, opencodePluginDir: d, piExtensionDir: d)).claude)
        // Nothing left to remove: no rewrite, no backup.
        #expect(try Integrations.uninstallClaude(settingsURL: settings) == nil)
        // Only Corral's hooks: the hooks key goes entirely.
        try Data("{}".utf8).write(to: settings)
        _ = try Integrations.installClaude(settingsURL: settings)
        _ = try Integrations.uninstallClaude(settingsURL: settings)
        let bare = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any])
        #expect(bare.isEmpty)
    }

    @Test func claudeRefusesSettingsItDoesntUnderstand() throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let settings = d.appendingPathComponent("settings.json")
        try Data(#"{"hooks": [1, 2]}"#.utf8).write(to: settings)
        #expect(throws: Integrations.InstallError.self) { try Integrations.uninstallClaude(settingsURL: settings) }
        #expect(try String(contentsOf: settings, encoding: .utf8) == #"{"hooks": [1, 2]}"#)
    }

    /// The first PI extension Corral shipped (874 bytes), byte for byte.
    static var oldPi: String { piFixture() }


    @Test func piUpgradesOnlyTheExactShippedHookOnRequest() throws {
        let home = try dir()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = home.appendingPathComponent(".pi/agent/extensions")
        let file = dir.appendingPathComponent("corral.ts")
        let env = ["HOME": home.path]
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let old = Self.oldPi
        try Data(old.utf8).write(to: file)
        #expect(Integrations.piHook(extensionDir: dir) == .older)
        #expect(throws: Integrations.InstallError.self) { try Integrations.installPi(extensionDir: dir) }
        try Integrations.updateHost(remove: false, environment: env)
        #expect(try Data(contentsOf: file) == Data(old.utf8))
        let legacy = dir.appendingPathComponent("corral-watch.ts")
        try Data("user watcher".utf8).write(to: legacy)
        #expect(throws: Integrations.InstallError.self) { try Integrations.updateHost(remove: false, upgradePi: true, environment: env) }
        #expect(try Data(contentsOf: file) == Data(old.utf8))
        #expect(try Data(contentsOf: legacy) == Data("user watcher".utf8))
        try FileManager.default.removeItem(at: legacy)
        try Integrations.updateHost(remove: false, upgradePi: true, environment: env)
        #expect(Integrations.piHook(extensionDir: dir) == .current)
        try Integrations.installPi(extensionDir: dir)
        let custom = Data(old.replacingOccurrences(of: "agent_start", with: "agent_other").utf8)
        try custom.write(to: file)
        #expect(Integrations.piHook(extensionDir: dir) == .custom)
        #expect(throws: Integrations.InstallError.self) { try Integrations.updateHost(remove: false, upgradePi: true, environment: env) }
        #expect(throws: Integrations.InstallError.self) { try Integrations.uninstallPi(extensionDir: dir) }
        #expect(try Data(contentsOf: file) == custom)
    }

    @Test func corralsOwnOlderPiHookIsUpdatedWithoutAsking() throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let ext = d.appendingPathComponent("extensions"), file = ext.appendingPathComponent("corral.ts")
        // Nothing there: nothing is installed (that stays the user's choice).
        #expect(!Integrations.upgradeOlderPi(extensionDir: ext))
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try FileManager.default.createDirectory(at: ext, withIntermediateDirectories: true)
        try Data(Self.oldPi.utf8).write(to: file)
        // The user's own watcher blocks it, untouched.
        let watcher = ext.appendingPathComponent("corral-watch.ts")
        try Data("user watcher".utf8).write(to: watcher)
        #expect(!Integrations.upgradeOlderPi(extensionDir: ext))
        #expect(try Data(contentsOf: file) == Data(Self.oldPi.utf8))
        try FileManager.default.removeItem(at: watcher)
        // Corral's older file: replaced, and no backup of it is left behind.
        #expect(Integrations.upgradeOlderPi(extensionDir: ext))
        #expect(Integrations.piHook(extensionDir: ext) == .current)
        #expect(try FileManager.default.contentsOfDirectory(atPath: ext.path) == ["corral.ts"])
        #expect(!Integrations.upgradeOlderPi(extensionDir: ext))
        // An edited one is the user's.
        let edited = Data(Self.oldPi.replacingOccurrences(of: "agent_start", with: "agent_other").utf8)
        try edited.write(to: file)
        #expect(!Integrations.upgradeOlderPi(extensionDir: ext))
        #expect(try Data(contentsOf: file) == edited)
    }

    /// Every PI extension Corral shipped, oldest first; the last is `piExtension`. A change to it appends
    /// the new hash here, which makes the one before it older: it must then be in `olderPiHashes`, or
    /// installed copies stop updating themselves and count as the user's.
    static let shippedPi = [
        "fac65a0fffd2744fe3efc35bbd9fced015f9ac7709cf48a11bbbcb24075cc5cf",
        "4745a95db31a89e032a93ab754514a9b26e8ae1631281578e1e7d17b879d1b98",
        "5b75b4c01dca7b50425eef10434f765e6f31ca0afd57426f7a7d05117cf83dc0",
        "469172e33286f6979c7a5936a8c4e522a3432d1ad278ab5c76b0855ee844353f",
        "cb93aa4c91ec10195cfadcca32bee2f9890b62fd907ddcc6fa0e6eaacddff1f7",
    ]

    @Test func everyShippedPiExtensionIsRecorded() {
        #expect(SHA256Digest.hex(Array(Integrations.piExtension.utf8)) == Self.shippedPi.last)
        #expect(Integrations.olderPiHashes == Set(Self.shippedPi.dropLast()))
        #expect(SHA256Digest.hex(Array(Self.oldPi.utf8)) == Self.shippedPi.first)
    }

    /// As `shippedPi`, for the OpenCode plugin.
    static let shippedOpenCode = [
        "6f4ba066227351377074b9f1188e723a05613df9b1a9a08caeaaa1b248740d7f",
        "6eee8e690cab7665401079aa8ae04bddf24e6121046ba7f1a2597abffe316396",
    ]

    @Test func corralsOwnOlderOpenCodePluginIsUpdated() throws {
        #expect(SHA256Digest.hex(Array(Integrations.opencodePlugin.utf8)) == Self.shippedOpenCode.last)
        #expect(Integrations.olderOpenCodeHashes == Set(Self.shippedOpenCode.dropLast()))
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let file = d.appendingPathComponent("corral.js")
        #expect(!Integrations.upgradeOlderOpenCode(pluginDir: d) && !FileManager.default.fileExists(atPath: file.path))
        // As first shipped: an abort was an error.
        let old = Integrations.opencodePlugin.replacingOccurrences(of: """
                case "session.error":
                  // The user stopped it: the idle that follows says so.
                  if (p.error?.name === "MessageAbortedError") break
                case "session.idle":

        """, with: """
                case "session.idle":
                case "session.error":

        """)
        try Data(old.utf8).write(to: file)
        #expect(Integrations.upgradeOlderOpenCode(pluginDir: d))
        #expect(try String(contentsOf: file, encoding: .utf8) == Integrations.opencodePlugin)
        // An edited one is the user's.
        try Data((old + "// mine").utf8).write(to: file)
        #expect(!Integrations.upgradeOlderOpenCode(pluginDir: d))
    }

    @Test func pluginsAreRemovedOnlyWhenTheyAreCorrals() throws {
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let oc = d.appendingPathComponent("plugins"), pi = d.appendingPathComponent("extensions")
        try Integrations.installOpenCode(pluginDir: oc)
        try Integrations.installPi(extensionDir: pi)
        try Integrations.uninstallOpenCode(pluginDir: oc)
        try Integrations.uninstallPi(extensionDir: pi)
        #expect(!FileManager.default.fileExists(atPath: oc.appendingPathComponent("corral.js").path))
        #expect(!FileManager.default.fileExists(atPath: pi.appendingPathComponent("corral.ts").path))
        // Already gone: fine. Someone else's corral.js: left alone.
        try Integrations.uninstallOpenCode(pluginDir: oc)
        try Data("export const Mine = 1\n".utf8).write(to: oc.appendingPathComponent("corral.js"))
        #expect(throws: Integrations.InstallError.self) { try Integrations.uninstallOpenCode(pluginDir: oc) }
        #expect(FileManager.default.fileExists(atPath: oc.appendingPathComponent("corral.js").path))
    }

    @Test func removedHooksSurviveASaveAndOldFilesDecode() throws {
        var ws = Workspace()
        ws.settings.hooksRemoved = [.claude]
        let d = try dir()
        defer { try? FileManager.default.removeItem(at: d) }
        let store = WorkspaceStore(url: d.appendingPathComponent("state.json"))
        try store.save(ws)
        #expect(store.load().settings.hooksRemoved == [.claude])
        try Data(#"{"settings": {"keepAwake": true}}"#.utf8).write(to: store.url)
        #expect(store.load().settings.hooksRemoved.isEmpty && store.load().settings.keepAwake)
    }
}
