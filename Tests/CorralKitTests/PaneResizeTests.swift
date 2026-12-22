import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Move Divider Left / Right / Up / Down (⌃⌘ arrows) from the focused terminal.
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

    @Test func theDividerGoesWhereTheArrowPointsFromEitherSide() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        w.splitRight(nil)
        let pane = try #require(m.panes.values.first?.terminal)
        #expect(m.focusedTerminal(id) === pane)
        let (s, first) = try split(of: pane)
        #expect(s.isVertical && s.bounds.width > 2 * PaneResize.minimum)
        for _ in 0..<2 {
            let start = first()
            w.moveDividerLeft(nil)
            #expect(first() < start - 1)
            w.moveDividerRight(nil)
            #expect(abs(first() - start) < 1.5)
            w.nextPane(nil)
        }
        // No stacked split here.
        #expect(!w.container.moveDivider(.up))
        #expect(!w.container.moveDivider(.down))
    }

    @Test func aNestedPaneResizesInBothDirections() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        w.splitRight(nil)
        w.splitDown(nil)
        let (inner, height) = try split(of: try #require(f.manager.focusedTerminal(id)))
        #expect(!inner.isVertical)
        let outer = try #require(inner.superview as? NSSplitView)
        let width = { outer.subviews[0].frame.width }
        let (h, x) = (height(), width())
        w.moveDividerUp(nil)
        #expect(height() < h - 1)
        #expect(width() == x)
        let up = height()
        w.moveDividerLeft(nil)
        #expect(width() < x - 1)
        #expect(height() == up)
        w.moveDividerDown(nil)
        #expect(height() > up + 1)

        for _ in 0..<40 { w.moveDividerUp(nil) }
        #expect(abs(height() - PaneResize.minimum) < 1)
    }

    @Test func aPaneDraggedBelowTheMinimumIsNotPushedBack() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        w.splitRight(nil)
        let (s, first) = try split(of: try #require(f.manager.focusedTerminal(id)))
        s.setPosition(40, ofDividerAt: 0)
        w.moveDividerLeft(nil)
        #expect(first() == 40)
        w.moveDividerRight(nil)
        #expect(first() > 41)
    }

    @Test func aCardWithoutSplitsIgnoresTheKeys() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        #expect(!w.container.moveDivider(.right))
        #expect(!(f.manager.live[id]!.terminal.view.superview is PaneCell))
    }

    @Test func theKeysAreListedAndCanBeChanged() {
        _ = NSApplication.shared
        let menu = AppDelegate(makeTerminals: { FakeFactory() }).buildMenu()
        let rows = ShortcutList.sections(from: menu).flatMap(\.rows)
        let suite = "corral-pane-resize-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        store.register(menu)
        for (name, keys) in [("Up", "⌃⌘↑"), ("Down", "⌃⌘↓"), ("Left", "⌃⌘←"), ("Right", "⌃⌘→")] {
            #expect(rows.contains(.init(name: "Move Divider \(name)", keys: keys)), "\(name)")
            #expect(store.actions.contains { $0.id == "moveDivider\(name):" }, "\(name)")
        }
    }
}
