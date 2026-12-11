import CorralNative
import Foundation

/// A session's terminal state, kept by libghostty-vt from every byte the session prints: what a client
/// attaching later is shown first (`snapshot`), and the screen's text (search, `corral output`).
/// Not thread-safe: the server uses it from its one queue.
final class VTScreen {
    private var terminal: GhosttyTerminal?
    private(set) var cols: UInt16
    private(set) var rows: UInt16

    /// Scrollback kept per session (libghostty-vt counts bytes of its page memory).
    static let scrollbackBytes = 8 << 20

    init?(cols: UInt16, rows: UInt16) {
        self.cols = max(cols, 1)
        self.rows = max(rows, 1)
        guard ghostty_terminal_new(nil, &terminal, self.cols, self.rows) == GHOSTTY_SUCCESS, terminal != nil else { return nil }
        var limit = Self.scrollbackBytes
        _ = ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &limit)
    }

    deinit { ghostty_terminal_free(terminal) }

    func write(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            ghostty_terminal_vt_write(terminal, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0, cols != self.cols || rows != self.rows else { return }
        self.cols = cols
        self.rows = rows
        _ = ghostty_terminal_resize(terminal, cols, rows, 8, 16)
    }

    /// The screen as plain text, trailing blank lines trimmed.
    func text() -> String {
        String(decoding: format(GHOSTTY_FORMATTER_FORMAT_PLAIN, extras: false), as: UTF8.self)
    }

    /// Scrollback and screen as terminal sequences with what a fresh terminal needs to look the same:
    /// styles, cursor, modes, colors programs set, working directory. A client clears its screen, then
    /// writes this.
    func snapshot() -> Data {
        changedPalette() + format(GHOSTTY_FORMATTER_FORMAT_VT, extras: true)
    }

    /// OSC 4 for the palette entries a program set (one set to Ghostty's default value reads as unset), and
    /// OSC 10/11/12 for a foreground, background or cursor it set (this terminal has no defaults for those).
    /// Not the whole palette: this terminal's is Ghostty's default, and sent as-is it replaced the palette of
    /// the user's Ghostty config in every pane.
    func changedPalette() -> Data {
        guard let terminal else { return Data() }
        var current = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
        var defaults = current
        guard current.withUnsafeMutableBytes({ ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE, $0.baseAddress) }) == GHOSTTY_SUCCESS,
              defaults.withUnsafeMutableBytes({ ghostty_terminal_get(terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, $0.baseAddress) }) == GHOSTTY_SUCCESS
        else { return Data() }
        func rgb(_ c: GhosttyColorRgb) -> String { "rgb:" + [c.r, c.g, c.b].map { String(format: "%02x", $0) }.joined(separator: "/") }
        var out = ""
        for i in 0..<256 where (current[i].r, current[i].g, current[i].b) != (defaults[i].r, defaults[i].g, defaults[i].b) {
            out += "\u{1B}]4;\(i);\(rgb(current[i]))\u{1B}\\"
        }
        for (data, osc) in [(GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND, 10), (GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND, 11),
                            (GHOSTTY_TERMINAL_DATA_COLOR_CURSOR, 12)] {
            var c = GhosttyColorRgb()
            if ghostty_terminal_get(terminal, data, &c) == GHOSTTY_SUCCESS { out += "\u{1B}]\(osc);\(rgb(c))\u{1B}\\" }
        }
        return Data(out.utf8)
    }

    private func format(_ emit: GhosttyFormatterFormat, extras: Bool) -> Data {
        var options = GhosttyFormatterTerminalOptions()
        options.size = MemoryLayout<GhosttyFormatterTerminalOptions>.size
        options.emit = emit
        options.trim = !extras
        options.extra.size = MemoryLayout<GhosttyFormatterTerminalExtra>.size
        options.extra.screen.size = MemoryLayout<GhosttyFormatterScreenExtra>.size
        if extras {
            options.extra.modes = true
            options.extra.scrolling_region = true
            options.extra.tabstops = true
            options.extra.pwd = true
            options.extra.keyboard = true
            options.extra.screen.cursor = true
            options.extra.screen.style = true
            options.extra.screen.hyperlink = true
            options.extra.screen.kitty_keyboard = true
            options.extra.screen.charsets = true
        }
        var formatter: GhosttyFormatter?
        guard ghostty_formatter_terminal_new(nil, &formatter, terminal, options) == GHOSTTY_SUCCESS else { return Data() }
        defer { ghostty_formatter_free(formatter) }
        var ptr: UnsafeMutablePointer<UInt8>?
        var len = 0
        guard ghostty_formatter_format_alloc(formatter, nil, &ptr, &len) == GHOSTTY_SUCCESS, let ptr else { return Data() }
        defer { ghostty_free(nil, ptr, len) }
        return Data(bytes: ptr, count: len)
    }
}
