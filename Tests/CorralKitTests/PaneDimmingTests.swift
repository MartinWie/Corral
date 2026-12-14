import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Terminals on a split card that don't have keyboard focus are dimmed, as Ghostty's own app dims
/// unfocused splits (`unfocused-split-opacity`, `unfocused-split-fill`).
@MainActor
struct PaneDimmingTests {
    func setup() -> (Fixture, MainWindowController, UUID) {
        let f = Fixture()
        let w = MainWindowController(manager: f.manager)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = f.selected!
        f.manager.launchReady(id)
        return (f, w, id)
    }

    /// The overlay's alpha over `t`, nil when it isn't dimmed (or not on a split card).
    func dimmed(_ t: TerminalSurface?) -> CGFloat? {
        guard let overlay = (t?.view.superview as? PaneCell)?.overlay, !overlay.isHidden else { return nil }
        return overlay.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent }
    }

    @Test func opacityIsClampedLikeGhostty() {
        #expect(abs(PaneDimming().overlayAlpha - 0.3) < 0.0001)
        #expect(PaneDimming(opacity: 1).overlayAlpha == 0)
        #expect(PaneDimming(opacity: 3).overlayAlpha == 0)
        #expect(abs(PaneDimming(opacity: 0).overlayAlpha - 0.85) < 0.0001)
    }

    @Test func theUnfocusedPaneDimsAndTheDimFollowsFocus() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        let main = try #require(m.live[id]?.terminal)
        #expect(dimmed(main) == nil)  // alone on its card

        w.splitRight(nil)
        let pane = try #require(m.panes.values.first?.terminal)
        #expect(m.focusedTerminal(id) === pane)
        #expect(dimmed(pane) == nil)
        #expect(abs((dimmed(main) ?? 0) - 0.3) < 0.01)

        w.nextPane(nil)
        #expect(m.focusedTerminal(id) === main)
        #expect(dimmed(main) == nil)
        #expect(dimmed(pane) != nil)

        // The pane closes: the session is alone again and shows as it is.
        m.closePane(m.panes.keys.first!)
        #expect(dimmed(main) == nil)
        #expect(!(main.view.superview is PaneCell))
    }

    @Test func sessionsSideBySideDimLikePanes() throws {
        let (f, _, a) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        m.newSession(agent: .claude, cwd: f.dir.path)
        let b = f.selected!
        m.launchReady(b)
        m.showBeside(b, of: a)
        #expect(f.selected == b)
        #expect(dimmed(m.live[b]?.terminal) == nil)
        #expect(dimmed(m.live[a]?.terminal) != nil)

        // Selecting the other session on the card moves the dim.
        m.select(a)
        #expect(dimmed(m.live[a]?.terminal) == nil)
        #expect(dimmed(m.live[b]?.terminal) != nil)
    }

    @Test(.ownsGlobals) func theFillAndOpacityComeFromTheConfigAndFollowAReload() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        f.factory.backgroundColor = NSColor(srgbRed: 0, green: 0.17, blue: 0.21, alpha: 1)
        w.splitRight(nil)
        let main = try #require(m.live[id]?.terminal)
        let overlay = try #require((main.view.superview as? PaneCell)?.overlay)
        // No fill configured: the terminal background.
        let bg = try #require(overlay.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
        #expect(abs(bg.blueComponent - 0.21) < 0.01 && bg.redComponent < 0.01)

        f.factory.paneDimming = PaneDimming(opacity: 0.5, fill: .white)
        m.emit(.appearance)
        let white = try #require(overlay.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
        #expect(white.redComponent > 0.99 && white.blueComponent > 0.99)
        #expect(abs((dimmed(main) ?? 0) - 0.5) < 0.01)

        // 1 turns it off.
        f.factory.paneDimming = PaneDimming(opacity: 1)
        m.emit(.appearance)
        #expect(dimmed(main) == nil)
    }

    @Test func theOverlayNeverTakesTheMouse() throws {
        let (f, w, id) = setup()
        defer { f.cleanup() }
        let m = f.manager!
        w.splitRight(nil)
        let main = try #require(m.live[id]?.terminal)
        let cell = try #require(main.view.superview as? PaneCell)
        #expect(!cell.overlay.isHidden)
        let center = NSPoint(x: cell.frame.midX, y: cell.frame.midY)
        #expect(cell.hitTest(center) === main.view)
    }
}
