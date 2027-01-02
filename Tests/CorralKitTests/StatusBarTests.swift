import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// The menu bar coral: its look follows the sessions, its menu answers prompts and quits.
@MainActor
struct StatusBarTests {
    func hook(_ event: String, message: String? = nil, tool: String? = nil) -> Signal {
        .hook(HookEvent(agent: .claude, event: event, message: message, tool: tool))
    }

    @Test func lookAndMenuFollowTheSessions() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let bar = StatusBar(manager: f.manager, places: false)
        #expect(bar.enabled && !bar.isShown && bar.currentLook == .idle)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let a = try #require(f.selected)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let b = try #require(f.selected)
        f.manager.apply(hook("UserPromptSubmit"), to: b)
        #expect(bar.currentLook == .working)
        f.manager.apply(hook("UserPromptSubmit"), to: a)
        f.manager.apply(hook("PermissionRequest", message: "Bash: ls", tool: "Bash"), to: a)
        #expect(bar.currentLook == .needs(1))
        #expect(StatusBar.toolTip(.needs(1)) == "Corral: 1 session needs you" && StatusBar.toolTip(.needs(2)).hasSuffix("2 sessions need you"))

        let items = bar.items()
        let titles = items.map(\.title)
        #expect(titles.contains("NEEDS YOU") && titles.contains("WORKING"))
        #expect(titles.last == "Quit Corral" && items.last?.keyEquivalent == "q", "no background sessions in the fixture: a plain quit")
        #expect(items.first?.view is StatusMenuHeaderView)
        // Allow (on the asking session's line) types the answer into it.
        let prompt = try #require(items.first { ($0.representedObject as? UUID) == a }?.view as? StatusMenuPromptView)
        prompt.allowClicked()
        #expect(f.terminal(a)?.bindings.last == "text:1")
        // A prompt that is gone: its session comes forward instead.
        var revealed: UUID?
        bar.onReveal = { revealed = $0 }
        prompt.allowClicked()
        #expect(revealed == a)
        let working = try #require(items.first { ($0.representedObject as? UUID) == b })
        #expect(working.attributedTitle?.string.contains("\tthis Mac") == true)
        let row = try #require(items.first { ($0.representedObject as? UUID) == b })
        bar.openSession(row)
        #expect(revealed == b)

        var calls: [String] = []
        bar.onOpen = { calls.append("open") }
        bar.onNewSession = { calls.append("new") }
        bar.onSettings = { calls.append("settings") }
        bar.onQuit = { calls.append($0 ? "end" : "quit") }
        bar.openCorral(nil); bar.newSession(nil); bar.openSettings(nil); bar.quit(nil); bar.quitEnding(nil)
        #expect(calls == ["open", "new", "settings", "quit", "end"])

        let menu = NSMenu()
        bar.menuNeedsUpdate(menu)
        #expect(menu.items.count == bar.items().count)
        f.manager.setMenuBarIcon(false)
        #expect(!bar.enabled && !f.manager.workspace.settings.menuBarIcon)
    }

    @Test func coralDraws() throws {
        let icons = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Resources/app/icons")
        for badge in [false, true] {
            let image = StatusBar.coral(badge: badge, from: icons)
            #expect(image.size == NSSize(width: 18, height: 18))
            let drawn = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil)), rep = NSBitmapImageRep(cgImage: drawn)
            func alpha(_ x: CGFloat, _ y: CGFloat) -> CGFloat { rep.colorAt(x: Int(x / 18 * CGFloat(drawn.width)), y: Int(y / 18 * CGFloat(drawn.height)))?.alphaComponent ?? -1 }
            // Its stem, the gap beside it, and the mark.
            #expect(alpha(9, 15) > 0.5 && alpha(1, 1) == 0)
            #expect((alpha(15, 14.4) == 1) == badge)
        }
        #expect(StatusBar.dot(.working).size.width == 8)
    }
}
