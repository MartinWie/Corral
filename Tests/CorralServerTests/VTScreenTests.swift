import Foundation
@testable import CorralServer
import Testing

struct VTScreenTests {
    /// A snapshot carries only the colors a program set: the user's Ghostty palette stays in the pane.
    @Test func snapshotKeepsTheConfiguredPalette() throws {
        let screen = try #require(VTScreen(cols: 40, rows: 5))
        screen.write(Data("\u{1B}[31mred\u{1B}[0m plain\r\n".utf8))
        var snap = String(decoding: screen.snapshot(), as: UTF8.self)
        #expect(!snap.contains("\u{1B}]4;"), "no palette when nothing set one")
        #expect(snap.contains("red"))

        // A program's own color survives a reattach; the rest of the palette isn't sent.
        screen.write(Data("\u{1B}]4;5;rgb:12/34/56\u{1B}\\".utf8))
        snap = String(decoding: screen.snapshot(), as: UTF8.self)
        #expect(snap.components(separatedBy: "\u{1B}]4;").count == 2)
        #expect(snap.hasPrefix("\u{1B}]4;5;rgb:12/34/56\u{1B}\\"))
        // Reset by the program: gone again.
        screen.write(Data("\u{1B}]104;5\u{1B}\\".utf8))
        #expect(!String(decoding: screen.snapshot(), as: UTF8.self).contains("\u{1B}]4;"))
        // A background a program set survives too; none set, none sent.
        #expect(!String(decoding: screen.snapshot(), as: UTF8.self).contains("\u{1B}]11;"))
        screen.write(Data("\u{1B}]11;rgb:01/02/03\u{1B}\\".utf8))
        #expect(String(decoding: screen.snapshot(), as: UTF8.self).hasPrefix("\u{1B}]11;rgb:01/02/03\u{1B}\\"))
    }

    /// A phone's snapshot: the screen without scrollback, the cursor where it was.
    @Test func viewportSnapshotLeavesScrollbackOut() throws {
        let screen = try #require(VTScreen(cols: 40, rows: 10))
        screen.write(Data((0..<300).map { "line \($0)\r\n" }.joined().utf8))
        screen.write(Data("\u{1B}[1;31mred\u{1B}[4;7H".utf8))
        let full = screen.snapshot(), view = screen.snapshot(viewport: true)
        #expect(view.count * 10 < full.count)
        #expect(!String(decoding: view, as: UTF8.self).contains("line 100\r"))
        let copy = try #require(VTScreen(cols: 40, rows: 10))
        copy.write(Data("\u{1B}c".utf8) + view)
        for s in [screen, copy] { s.write(Data("Y".utf8)) }
        // text() has the scrollback too: the copy is the original's last rows.
        let rows = copy.text().split(separator: "\n", omittingEmptySubsequences: false)
        #expect(rows.count >= 9 && rows.first == "line 291")
        #expect(screen.text().split(separator: "\n", omittingEmptySubsequences: false).suffix(rows.count).elementsEqual(rows))
    }
}
