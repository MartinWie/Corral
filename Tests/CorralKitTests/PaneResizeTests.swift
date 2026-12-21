import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Grow Pane / Shrink Pane (⌃⌘→ / ⌃⌘←) move the divider of the split nearest the focused terminal.
@MainActor
struct PaneResizeTests {
    func setup() -> (Fixture, MainWindowController, UUID) {
        let f = Fixture()
        let w = MainWindowController(manager: f.manager)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = f.selected!
        f.manager.launchReady(id)
        return (f, w, id)
    }

    /// The split view directly holding `t`'s cell, and the length of its first side. The window is laid
    /// out first: a pending layout pass would rescale the dividers after a press.
    func split(of t: TerminalSurface) throws -> (NSSplitView, () -> CGFloat) {
        t.view.window?.layoutIfNeeded()
        let s = try #require(t.view.superview?.superview as? NSSplitView)
        return (s, { s.isVertical ? s.subviews[0].frame.width : s.subviews[0].frame.height })
    }

    @Test func growAndShrinkMoveTheFocusedPanesDivider() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        w.splitRight(nil)
        let pane = try #require(m.panes.values.first?.terminal)
        #expect(m.focusedTerminal(id) === pane)
        let (s, first) = try split(of: pane)
        #expect(s.isVertical && s.bounds.width > 2 * PaneResize.minimum)
        let start = first()

        // The pane is on the right: growing it moves the divider left.
        w.growPane(nil)
        #expect(first() < start - 1)
        w.shrinkPane(nil)
        w.shrinkPane(nil)
        #expect(first() > start + 1)

        // Focus on the left side: growing moves the divider right.
        w.nextPane(nil)
        #expect(m.focusedTerminal(id) === m.live[id]!.terminal)
        let before = first()
        w.growPane(nil)
        #expect(first() > before + 1)
    }

    @Test func theNearestSplitMovesAndTheMinimumHolds() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        w.splitRight(nil)
        w.splitDown(nil)
        let lower = try #require(m.focusedTerminal(id))
        let (s, first) = try split(of: lower)
        #expect(!s.isVertical)  // the stack the down split made, not the side-by-side one
        let outer = try #require(s.superview as? NSSplitView)
        let outerFirst = outer.subviews[0].frame.width
        let start = first()
        w.growPane(nil)
        #expect(first() < start - 1)
        #expect(outer.subviews[0].frame.width == outerFirst)

        for _ in 0..<40 { w.growPane(nil) }
        #expect(abs(first() - PaneResize.minimum) < 1)
    }

    @Test func aCardWithoutSplitsIgnoresTheKeys() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        #expect(!w.container.resizeFocusedPane(grow: true))
        #expect(!(f.manager.live[id]!.terminal.view.superview is PaneCell))
    }

    @Test func resizeItemsAreListedInTheShortcutsSheet() {
        _ = NSApplication.shared
        let rows = ShortcutList.sections(from: AppDelegate(makeTerminals: { FakeFactory() }).buildMenu()).flatMap(\.rows)
        for (name, keys) in [("Grow Pane", "⌃⌘→"), ("Shrink Pane", "⌃⌘←")] {
            #expect(rows.contains(.init(name: name, keys: keys)), "\(name)")
        }
    }
}
