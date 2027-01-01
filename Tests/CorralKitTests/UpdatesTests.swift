import AppKit
import Testing
@testable import CorralKit

final class FakeUpdater: AppUpdater {
    var automaticallyChecks = true
    var lastCheck: Date?
    var checks = 0
    var installing = false
    func checkForUpdates() { checks += 1 }
}

@MainActor
struct UpdatesTests {
    /// The update window shows every release since the installed one: headings bold and larger, each
    /// point its own spaced paragraph with a hanging bullet, `code` in monospace.
    @Test func releaseNotesCoverEveryVersionSinceTheInstalledOne() throws {
        let font = NSFont.systemFont(ofSize: 12)
        let text = NSAttributedString(string: "Corral 0.2.10\nTen.\n• a point that wraps\n• `corral debug` shows more\n\nCorral 0.2.9\nCorral no longer nags.\n\nCorral 0.2.8\nEight.",
                                      attributes: [.font: font])
        let notes = try #require(UpdateText.releaseNotes(text, since: "0.2.8"))
        #expect(notes.string == "Corral 0.2.10\nTen.\n•\ta point that wraps\n•\tcorral debug shows more\nCorral 0.2.9\nCorral no longer nags.")
        let s = notes.string as NSString
        func fontAt(_ at: String) throws -> NSFont { try #require(notes.attribute(.font, at: s.range(of: at).location, effectiveRange: nil) as? NSFont) }
        func style(_ at: String) throws -> NSParagraphStyle {
            try #require(notes.attribute(.paragraphStyle, at: s.range(of: at).location, effectiveRange: nil) as? NSParagraphStyle)
        }
        #expect(try fontAt("Corral 0.2.10").fontDescriptor.symbolicTraits.contains(.bold) && fontAt("Corral 0.2.10").pointSize > 12)
        #expect(try !fontAt("Ten.").fontDescriptor.symbolicTraits.contains(.bold))
        #expect(try fontAt("corral debug").fontDescriptor.symbolicTraits.contains(.monoSpace))
        #expect(try style("•\ta point").headIndent > 0 && style("•\ta point").paragraphSpacing > 0)
        #expect(try style("Corral 0.2.9").paragraphSpacingBefore > 0 && style("Corral 0.2.10").paragraphSpacingBefore == 0)
        #expect(UpdateText.releaseNotes(text, since: "0.2.9")?.string == "Corral 0.2.10\nTen.\n•\ta point that wraps\n•\tcorral debug shows more")
        // A test build that already has the newest version's number, or none: the newest notes, not the whole history.
        for installed in ["0.2.10", "0.3.0", "dev"] {
            #expect(UpdateText.releaseNotes(text, since: installed)?.string == "Corral 0.2.10\nTen.\n•\ta point that wraps\n•\tcorral debug shows more")
        }
        let only = NSAttributedString(string: "Corral 0.2.10\nTen.", attributes: [.font: font])
        #expect(UpdateText.releaseNotes(only, since: "0.2.10")?.string == "Corral 0.2.10\nTen.")
        // Markdown dashes too; an unbalanced backtick stays as it is.
        let dashed = NSAttributedString(string: "Corral 0.3.0\n- one `tick\n- two", attributes: [.font: font])
        #expect(UpdateText.releaseNotes(dashed, since: "0.2.0")?.string == "Corral 0.3.0\n•\tone `tick\n•\ttwo")
        #expect(UpdateText.releaseNotes(NSAttributedString(string: "Plain notes."), since: "0.1.0") == nil)
        // Headings inside a version stand out from its points and sentences.
        let parts = try #require(UpdateText.releaseNotes(NSAttributedString(string: "Corral 0.5.0\nChat with bots.\n\nBots\n• one", attributes: [.font: font]), since: "0.3.0"))
        func bold(_ at: String) -> Bool {
            (parts.attribute(.font, at: (parts.string as NSString).range(of: at).location, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true
        }
        #expect(bold("Bots") && !bold("Chat with") && !bold("one"))
    }

    @Test func menuOffersCheckForUpdatesOnlyWithAnUpdater() throws {
        _ = NSApplication.shared  // buildMenu sets NSApp's menus
        let plain = AppDelegate(makeTerminals: { FakeFactory() }).buildMenu()
        #expect(plain.items[0].submenu?.items.contains { $0.title == "Check for Updates…" } == false)

        let updater = FakeUpdater()
        let app = AppDelegate(makeTerminals: { FakeFactory() }, updater: updater)
        let items = try #require(app.buildMenu().items[0].submenu?.items)
        #expect(items.map(\.title).prefix(2) == ["About Corral", "Check for Updates…"])
        app.checkForUpdates(nil)
        #expect(updater.checks == 1)
    }

    @Test func generalPageHasUpdatesOnlyWithAnUpdater() {
        let f = Fixture()
        defer { f.cleanup() }
        #expect(SettingsWindowController(manager: f.manager).updatesRow == nil)

        let updater = FakeUpdater()
        let w = SettingsWindowController(manager: f.manager, updater: updater)
        w.refresh()
        #expect(w.autoUpdateSwitch.state == .on)
        #expect(w.updatesRow?.caption == "Once a day, from GitHub. Last checked: never.")

        w.autoUpdateSwitch.state = .off
        w.autoUpdateChanged(w.autoUpdateSwitch)
        #expect(!updater.automaticallyChecks)
        updater.lastCheck = Date().addingTimeInterval(-3 * 3600)
        w.refresh()
        #expect(w.autoUpdateSwitch.state == .off)
        #expect(w.updatesRow?.caption == "Once a day, from GitHub. Last checked: 3h ago.")

        w.checkForUpdatesNow(nil)
        #expect(updater.checks == 1)
    }

    @Test func versionText() {
        #expect(UpdateText.version(["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "12"]) == "0.1.0 (12)")
        #expect(UpdateText.version(["CFBundleShortVersionString": "0.1.0"]) == "0.1.0")
        #expect(UpdateText.version([:]) == "?")
    }
}
