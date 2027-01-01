import CorralWire
import Dispatch
import GhosttyVt
import Observation
import Synchronization
import SwiftUI

/// A session's terminal as libghostty-vt sees it, drawn as one styled text line per row. Parsing and
/// building rows run on the screen's own queue (`VTEngine`); the main actor only takes finished rows.
/// No scrollback: the server sends the screen only.
@Observable
final class TerminalScreen {
    /// What a server may ask for (a bigger grid is clamped).
    nonisolated static let maxCols: UInt16 = 1000, maxRows: UInt16 = 500

    /// A row and its generation: views compare the number, not the text.
    nonisolated struct Row: Equatable, Identifiable, Sendable {
        var text = AttributedString()
        var gen = 0
        /// Each once in a grid. A row that scrolls keeps its own, so its view moves and isn't drawn again.
        var id: Int
        static func == (a: Row, b: Row) -> Bool { a.gen == b.gen }
    }

    nonisolated static func blank(_ rows: UInt16) -> [Row] { (0..<Int(rows)).map { Row(id: $0) } }

    private(set) var cols: UInt16
    private(set) var rows: UInt16
    private(set) var grid: [Row]
    private(set) var background: Color
    var lines: [AttributedString] { grid.map(\.text) }

    /// Draws the cursor (only where the phone may type).
    var showsCursor = false {
        didSet { if showsCursor != oldValue { engine.showCursor(showsCursor) } }
    }

    /// Off while the conversation covers it: output is still parsed, nothing is drawn.
    var visible = true {
        didSet { if visible != oldValue { engine.setVisible(visible) } }
    }

    @ObservationIgnored private let engine: VTEngine

    /// `dark` picks the default colors before any output (no flash of the other scheme).
    init?(cols: UInt16, rows: UInt16, dark: Bool = true) {
        let cols = min(max(cols, 1), Self.maxCols), rows = min(max(rows, 1), Self.maxRows)
        guard let engine = VTEngine(cols: cols, rows: rows) else { return nil }
        self.cols = cols
        self.rows = rows
        self.engine = engine
        grid = Self.blank(rows)
        background = Color(dark ? Scheme.darkBackground : Scheme.lightBackground)
        // Set before any work reaches the queue. In order (main queue FIFO); the engine draws again
        // only after a frame was taken, so a busy main thread gets fewer frames, not a backlog.
        engine.deliver = { [weak self] frame in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.apply(frame)
                    self.engine.shown()
                }
            }
        }
        engine.setScheme(dark: dark)
    }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        engine.feed(data)
    }

    /// Returns once output fed so far is mostly parsed: the link reads on only then, so a flood fills
    /// the SSH window and the server's backlog limit applies instead of this queue growing.
    func caughtUp() async { await engine.caughtUp() }
    var unparsed: Int { engine.unparsed }
    static var maxPending: Int { VTEngine.maxPending }

    /// Light or dark defaults (Corral's light theme on the Mac, a near-black dark one). Colors a
    /// program sets itself stay.
    func setScheme(dark: Bool) { engine.setScheme(dark: dark) }

    nonisolated enum Key: CaseIterable, Sendable {
        case escape, tab, backTab, up, down, left, right, enter, backspace, interrupt
    }

    /// What the key sends, as of all output fed so far (cursor keys, kitty keyboard): encoded on the
    /// terminal's queue, handed to `then` on the main actor in call order (main never waits on a flood).
    func encode(_ key: Key, then: @escaping @MainActor @Sendable (Data) -> Void) { engine.encode(key, then: then) }

    /// A message for the program (`TypedMessage`): several lines as one bracketed paste when the
    /// program asked for that, else line breaks as Return.
    func encode(text: String, then: @escaping @MainActor @Sendable (Data) -> Void) { engine.encode(text: text, then: then) }

    func bytes(for key: Key) async -> Data {
        await withCheckedContinuation { c in encode(key) { c.resume(returning: $0) } }
    }

    func bytes(forText text: String) async -> Data {
        await withCheckedContinuation { c in encode(text: text) { c.resume(returning: $0) } }
    }

    /// The session's grid changed on the Mac (the server's `size` push, in order with its output).
    func resize(cols: UInt16, rows: UInt16) { engine.resize(cols: cols, rows: rows) }

    /// Size and rows arrive together: the old rows stay until the new ones are in (no blank frame
    /// while the Mac's window is dragged).
    private func apply(_ frame: VTEngine.Frame) {
        if frame.cols != cols { cols = frame.cols }
        var next = grid
        if next.count != Int(frame.rows) {
            rows = frame.rows
            next = Self.blank(rows)
        }
        for (y, row) in frame.changed where y < next.count { next[y] = row }
        if next.count != grid.count || !frame.changed.isEmpty { grid = next }
        if let bg = frame.background { background = Color(bg) }
    }
}

/// The terminal itself, only touched on `queue`: output is written as it comes; a draw follows on the
/// queue's next turn, at most one per `frameInterval` and one in flight to the main actor, and redoes
/// only dirty rows.
nonisolated private final class VTEngine: @unchecked Sendable {
    static let frameInterval: Duration = .milliseconds(33)
    /// Across all screens: a new screen's rows never compare equal to an old one's.
    private static let gen = Atomic<Int>(0)

    struct Frame: Sendable {
        var cols: UInt16
        var rows: UInt16
        var changed: [(Int, TerminalScreen.Row)]
        var background: GhosttyColorRgb?
    }

    /// Set once, before the first call below.
    var deliver: (@Sendable (Frame) -> Void)?
    /// Fed but not parsed yet; past this the reader waits.
    static let maxPending = 256 << 10

    private let queue = DispatchQueue(label: "corral.vt", qos: .userInitiated)
    private let pending = Atomic<Int>(0)
    private let vt: Handles
    private var cols: UInt16
    private var rows: UInt16
    /// What the main actor has, and what each row was made from.
    private var grid: [(runs: [Run], row: TerminalScreen.Row)]
    private var showsCursor = false
    private var visible = true
    private var drawQueued = false
    private var inFlight = 0
    private var lastDraw = ContinuousClock.now - .seconds(1)
    private var forceFull = false
    private var resized = false
    private var cursorRow: Int?
    private var shownBackground: GhosttyColorRgb?

    init?(cols: UInt16, rows: UInt16) {
        guard let vt = Handles(cols: cols, rows: rows) else { return nil }
        self.vt = vt
        self.cols = cols
        self.rows = rows
        grid = TerminalScreen.blank(rows).map { ([], $0) }
    }

    func feed(_ data: Data) {
        pending.wrappingAdd(data.count, ordering: .relaxed)
        queue.async { [self] in
            data.withUnsafeBytes { raw in
                ghostty_terminal_vt_write(vt.terminal, raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
            }
            pending.wrappingSubtract(data.count, ordering: .relaxed)
            queueDraw()
        }
    }

    var unparsed: Int { pending.load(ordering: .relaxed) }

    func caughtUp() async {
        guard unparsed > Self.maxPending else { return }
        await withCheckedContinuation { c in queue.async { c.resume() } }
    }

    func showCursor(_ on: Bool) {
        queue.async { [self] in
            showsCursor = on
            redrawAll()
        }
    }

    func setVisible(_ on: Bool) {
        queue.async { [self] in
            visible = on
            if on { redrawAll() }
        }
    }

    func setScheme(dark: Bool) {
        queue.async { [self] in
            if dark {
                var fg = Scheme.darkForeground, bg = Scheme.darkBackground
                ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg)
                ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg)
                ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, nil)
            } else {
                var fg = Scheme.lightForeground, bg = Scheme.lightBackground
                ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &fg)
                ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &bg)
                var palette = [GhosttyColorRgb](repeating: GhosttyColorRgb(), count: 256)
                palette.withUnsafeMutableBytes { _ = ghostty_terminal_get(vt.terminal, GHOSTTY_TERMINAL_DATA_COLOR_PALETTE_DEFAULT, $0.baseAddress) }
                for (i, c) in Scheme.lightANSI.enumerated() { palette[i] = c }
                palette.withUnsafeMutableBytes { _ = ghostty_terminal_set(vt.terminal, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, $0.baseAddress) }
            }
            redrawAll()
        }
    }

    /// After output queued before it (the modes it set count).
    func encode(_ key: TerminalScreen.Key, then: @escaping @MainActor @Sendable (Data) -> Void) {
        queue.async { [self] in
            let data = encode(key)
            DispatchQueue.main.async { MainActor.assumeIsolated { then(data) } }
        }
    }

    func encode(text: String, then: @escaping @MainActor @Sendable (Data) -> Void) {
        queue.async { [self] in
            var mode = GhosttyTerminalModeConfig(mode: ghostty_mode_new(2004, false), value: false)
            ghostty_terminal_get(vt.terminal, GHOSTTY_TERMINAL_DATA_MODE, &mode)
            let data = Data(TypedMessage.payload(TypedMessage.clean(text), bracketedPaste: mode.value).utf8)
            DispatchQueue.main.async { MainActor.assumeIsolated { then(data) } }
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        let cols = min(cols, TerminalScreen.maxCols), rows = min(rows, TerminalScreen.maxRows)
        queue.async { [self] in
            guard cols > 0, rows > 0, cols != self.cols || rows != self.rows,
                  ghostty_terminal_resize(vt.terminal, cols, rows, 1, 1) == GHOSTTY_SUCCESS else { return }
            self.cols = cols
            self.rows = rows
            grid = TerminalScreen.blank(rows).map { ([], $0) }
            resized = true
            redrawAll()
        }
    }

    /// The main actor took a frame.
    func shown() {
        queue.async { [self] in
            inFlight -= 1
            guard inFlight == 0, drawQueued else { return }
            drawQueued = false
            queueDraw()
        }
    }

    private func encode(_ key: TerminalScreen.Key) -> Data {
        // No text: the encoder makes \r, \t and 0x7F from the key itself (control text isn't allowed).
        let (code, mods): (GhosttyKey, GhosttyMods) = switch key {
        case .escape: (GHOSTTY_KEY_ESCAPE, 0)
        case .tab: (GHOSTTY_KEY_TAB, 0)
        case .backTab: (GHOSTTY_KEY_TAB, GhosttyMods(GHOSTTY_MODS_SHIFT))
        case .up: (GHOSTTY_KEY_ARROW_UP, 0)
        case .down: (GHOSTTY_KEY_ARROW_DOWN, 0)
        case .left: (GHOSTTY_KEY_ARROW_LEFT, 0)
        case .right: (GHOSTTY_KEY_ARROW_RIGHT, 0)
        case .enter: (GHOSTTY_KEY_ENTER, 0)
        case .backspace: (GHOSTTY_KEY_BACKSPACE, 0)
        case .interrupt: (GHOSTTY_KEY_C, GhosttyMods(GHOSTTY_MODS_CTRL))
        }
        ghostty_key_encoder_setopt_from_terminal(vt.encoder, vt.terminal)
        ghostty_key_event_set_action(vt.event, GHOSTTY_KEY_ACTION_PRESS)
        ghostty_key_event_set_key(vt.event, code)
        ghostty_key_event_set_mods(vt.event, mods)
        ghostty_key_event_set_consumed_mods(vt.event, 0)
        ghostty_key_event_set_unshifted_codepoint(vt.event, key == .interrupt ? 0x63 : 0)
        ghostty_key_event_set_utf8(vt.event, "", 0)
        var buffer = [CChar](repeating: 0, count: 64)
        var length = 0
        guard ghostty_key_encoder_encode(vt.encoder, vt.event, &buffer, buffer.count, &length) == GHOSTTY_SUCCESS else { return Data() }
        return Data(buffer.prefix(length).map { UInt8(bitPattern: $0) })
    }

    private func redrawAll() {
        forceFull = true
        queueDraw()
    }

    /// The first output after a pause draws on the queue's next turn (typing echoes at once); a flood
    /// at most once per frame, and not while the main actor still has one to take.
    private func queueDraw() {
        guard visible, !drawQueued else { return }
        drawQueued = true
        guard inFlight == 0 else { return }
        let wait = Self.frameInterval - (ContinuousClock.now - lastDraw)
        if wait > .zero {
            let (s, atto) = wait.components
            queue.asyncAfter(deadline: .now() + Double(s) + Double(atto) / 1e18) { [self] in draw() }
        } else {
            queue.async { [self] in draw() }
        }
    }

    private func draw() {
        drawQueued = false
        guard visible else { return }
        lastDraw = .now
        guard ghostty_render_state_update(vt.state, vt.terminal) == GHOSTTY_SUCCESS else { return }
        var dirty = GHOSTTY_RENDER_STATE_DIRTY_FALSE
        ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty)
        if forceFull { dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL }
        forceFull = false

        // The cursor's row and the one it left are redrawn even when their text didn't change.
        var cursor: (x: Int, y: Int)?
        if showsCursor {
            var visible = false, inView = false
            ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VISIBLE, &visible)
            ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_HAS_VALUE, &inView)
            if visible && inView {
                var x: UInt16 = 0, y: UInt16 = 0
                ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_X, &x)
                ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_CURSOR_VIEWPORT_Y, &y)
                cursor = (Int(x), Int(y))
            }
        }
        let cursorRows = Set([cursorRow, cursor?.y].compactMap { $0 })
        cursorRow = cursor?.y
        guard dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE || !cursorRows.isEmpty || resized else { return }

        var colors = GhosttyRenderStateColors()
        colors.size = MemoryLayout<GhosttyRenderStateColors>.size
        ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors)
        var frame = Frame(cols: cols, rows: rows, changed: [], background: nil)
        if colors.background != shownBackground {
            shownBackground = colors.background
            frame.background = colors.background
        }

        var iterator = vt.rowIterator
        ghostty_render_state_get(vt.state, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &iterator)
        var y = 0, changed: [(y: Int, runs: [Run])] = []
        while ghostty_render_state_row_iterator_next(iterator), y < grid.count {
            defer { y += 1 }
            var rowDirty = false
            ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_DIRTY, &rowDirty)
            guard rowDirty || dirty == GHOSTTY_RENDER_STATE_DIRTY_FULL || cursorRows.contains(y) else { continue }
            var cells = vt.cells
            ghostty_render_state_row_get(iterator, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &cells)
            let new = line(cells, colors: colors, cursor: cursor?.y == y ? cursor?.x : nil)
            if new != grid[y].runs { changed.append((y, new)) }
        }
        frame.changed = place(changed)
        ghostty_render_state_clean(vt.state)
        guard !frame.changed.isEmpty || frame.background != nil || resized, let deliver else { return }
        resized = false
        inFlight += 1
        deliver(frame)
    }

    /// What scrolled takes its row along; the new ones take those left over.
    private func place(_ changed: [(y: Int, runs: [Run])]) -> [(Int, TerminalScreen.Row)] {
        var left = Dictionary(uniqueKeysWithValues: changed.map { (grid[$0.y].row.id, grid[$0.y].row) })
        let known = Dictionary(changed.map { (grid[$0.y].runs, grid[$0.y].row.id) }) { a, _ in a }
        let moved = changed.map { c in known[c.runs].flatMap { left.removeValue(forKey: $0) } }
        var ids = left.keys.makeIterator()
        return zip(changed, moved).map { c, row in
            let row = row ?? TerminalScreen.Row(text: Self.text(c.runs), gen: Self.gen.wrappingAdd(1, ordering: .relaxed).newValue, id: ids.next()!)
            grid[c.y] = (c.runs, row)
            return (c.y, row)
        }
    }

    private struct Run: Hashable {
        var text: String
        var look: Look
    }

    private struct Look: Hashable {
        var fg: GhosttyColorRgb
        var bg: GhosttyColorRgb?
        var bold = false, italic = false, underline = false, strike = false, faint = false
    }

    private static func text(_ runs: [Run]) -> AttributedString {
        var out = AttributedString()
        for run in runs {
            let look = run.look
            var part = AttributedString(run.text)
            part.foregroundColor = Color(look.fg).opacity(look.faint ? 0.6 : 1)
            if let bg = look.bg { part.backgroundColor = Color(bg) }
            // Intents keep the view's font size; a font here would replace it.
            var intent: InlinePresentationIntent = []
            if look.bold { intent.insert(.stronglyEmphasized) }
            if look.italic { intent.insert(.emphasized) }
            if !intent.isEmpty { part.inlinePresentationIntent = intent }
            if look.underline { part.underlineStyle = .single }
            if look.strike { part.strikethroughStyle = .single }
            out += part
        }
        return out
    }

    /// One row, cut into runs of the same look.
    private func line(_ cells: GhosttyRenderStateRowCells?, colors: GhosttyRenderStateColors, cursor: Int?) -> [Run] {
        var out: [Run] = []
        var run = ""
        var runLook: Look?
        var codepoints = [UInt32](repeating: 0, count: 16)
        func flush() {
            guard let look = runLook, !run.isEmpty else { return }
            out.append(Run(text: run, look: look))
            run = ""
        }
        var x = -1
        while ghostty_render_state_row_cells_next(cells) {
            x += 1
            var raw: GhosttyCell = 0
            ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw)
            var wide = GHOSTTY_CELL_WIDE_NARROW
            ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide)
            if wide == GHOSTTY_CELL_WIDE_SPACER_TAIL || wide == GHOSTTY_CELL_WIDE_SPACER_HEAD { continue }

            var look = Look(fg: colors.foreground)
            var fg = GhosttyColorRgb()
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &fg) == GHOSTTY_SUCCESS {
                look.fg = fg
            }
            var bg = GhosttyColorRgb()
            if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &bg) == GHOSTTY_SUCCESS {
                look.bg = bg
            }
            var styled = false
            ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &styled)
            if styled {
                var style = GhosttyStyle()
                style.size = MemoryLayout<GhosttyStyle>.size
                if ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style) == GHOSTTY_SUCCESS {
                    look.bold = style.bold
                    look.italic = style.italic
                    look.faint = style.faint
                    look.strike = style.strikethrough
                    look.underline = style.underline != 0
                    if style.inverse {
                        let fg = look.fg
                        look.fg = look.bg ?? colors.background
                        look.bg = fg
                    }
                    if style.invisible { look.fg = look.bg ?? colors.background }
                }
            }
            if x == cursor {
                let fg = look.fg
                look.fg = look.bg ?? colors.background
                look.bg = colors.cursor_has_value ? colors.cursor : fg
            }

            var count: UInt32 = 0
            ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_LEN, &count)
            if look != runLook {
                flush()
                runLook = look
            }
            if count == 0 {
                run.unicodeScalars.append(" ")
            } else {
                if Int(count) > codepoints.count { codepoints = [UInt32](repeating: 0, count: Int(count)) }
                codepoints.withUnsafeMutableBufferPointer {
                    _ = ghostty_render_state_row_cells_get(cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, $0.baseAddress)
                }
                for i in 0..<Int(count) {
                    if let u = Unicode.Scalar(codepoints[i]) { run.unicodeScalars.append(u) }
                }
            }
        }
        flush()
        return out
    }
}

/// libghostty-vt's handles, freed together.
nonisolated private final class Handles {
    var terminal: GhosttyTerminal?
    var state: GhosttyRenderState?
    var rowIterator: GhosttyRenderStateRowIterator?
    var cells: GhosttyRenderStateRowCells?
    var encoder: GhosttyKeyEncoder?
    var event: GhosttyKeyEvent?

    init?(cols: UInt16, rows: UInt16) {
        guard ghostty_terminal_new(nil, &terminal, cols, rows) == GHOSTTY_SUCCESS,
              ghostty_render_state_new(nil, &state) == GHOSTTY_SUCCESS,
              ghostty_render_state_row_iterator_new(nil, &rowIterator) == GHOSTTY_SUCCESS,
              ghostty_render_state_row_cells_new(nil, &cells) == GHOSTTY_SUCCESS,
              ghostty_key_encoder_new(nil, &encoder) == GHOSTTY_SUCCESS,
              ghostty_key_event_new(nil, &event) == GHOSTTY_SUCCESS else { return nil }
        var none = 0
        ghostty_terminal_set(terminal, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &none)
    }

    deinit {
        ghostty_key_event_free(event)
        ghostty_key_encoder_free(encoder)
        ghostty_render_state_row_cells_free(cells)
        ghostty_render_state_row_iterator_free(rowIterator)
        ghostty_render_state_free(state)
        ghostty_terminal_free(terminal)
    }
}

/// The terminal's default colors per appearance; light is Corral's light theme on the Mac.
nonisolated enum Scheme {
    static let darkBackground = rgb(0x0B0B0C), darkForeground = rgb(0xE8E8EA)
    static let lightBackground = rgb(0xFFFFFF), lightForeground = rgb(0x1F2328)
    static let lightANSI = [0x24292F, 0xCF222E, 0x116329, 0x4D2D00, 0x0969DA, 0x8250DF, 0x1B7C83, 0x6E7781,
                            0x57606A, 0xA40E26, 0x1A7F37, 0x633C01, 0x218BFF, 0xA475F9, 0x3192AA, 0x8C959F].map { rgb($0) }

    static func rgb(_ v: Int) -> GhosttyColorRgb {
        GhosttyColorRgb(r: UInt8(v >> 16 & 0xFF), g: UInt8(v >> 8 & 0xFF), b: UInt8(v & 0xFF))
    }
}

nonisolated extension GhosttyColorRgb: @retroactive Hashable {
    public static func == (a: GhosttyColorRgb, b: GhosttyColorRgb) -> Bool { a.r == b.r && a.g == b.g && a.b == b.b }
    public func hash(into h: inout Hasher) { h.combine(UInt32(r) << 16 | UInt32(g) << 8 | UInt32(b)) }
}

nonisolated extension Color {
    init(_ c: GhosttyColorRgb) {
        self.init(red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}
