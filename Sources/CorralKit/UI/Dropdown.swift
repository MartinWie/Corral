import AppKit
import Carbon.HIToolbox

// Dropdowns and text fields share one box: same fill, border and height; the open or edited one has the
// accent border. The list opens under the box, as wide as it.

/// Colors of a field: Settings' own on its card, the system's in dialogs.
struct FieldColors {
    var fill, hover, line, text, soft, accent: NSColor
    var panel, panelLine, rowHover, rowOn: NSColor

    static func of(_ view: NSView) -> FieldColors {
        isPage(view) ? card : system
    }

    /// On a page of Settings, not in a dialog.
    static func isPage(_ view: NSView) -> Bool {
        var v: NSView? = view
        while let at = v, !(at is SettingsPage) { v = at.superview }
        return v != nil
    }

    static var card: FieldColors {
        let r = Theme.ramp(.card), t = Theme.tokens
        return FieldColors(fill: r.selected, hover: r.pressed, line: r.hairlineStrong, text: r.primary, soft: r.secondary, accent: t.accent,
                           panel: t.cardElevated, panelLine: r.hairlineStrong, rowHover: r.selected, rowOn: t.accent.withAlphaComponent(0.2))
    }

    static var system: FieldColors {
        let ink = NSColor.labelColor
        return FieldColors(fill: ink.withAlphaComponent(0.06), hover: ink.withAlphaComponent(0.1), line: ink.withAlphaComponent(0.18),
                           text: ink, soft: .secondaryLabelColor, accent: .controlAccentColor, panel: .controlBackgroundColor,
                           panelLine: ink.withAlphaComponent(0.18), rowHover: ink.withAlphaComponent(0.09),
                           rowOn: NSColor.controlAccentColor.withAlphaComponent(0.2))
    }
}

enum FieldBox {
    static let height: CGFloat = 28
    /// Every dropdown and text field at the end of a Settings row.
    static let width: CGFloat = 220
    static let padding: CGFloat = 10
    static let chevronWidth: CGFloat = 26
    static let font = NSFont.systemFont(ofSize: 12.5)

    static func draw(_ bounds: NSRect, _ c: FieldColors, hovered: Bool, active: Bool) {
        let line: CGFloat = active ? 2 : 1
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: line / 2, dy: line / 2), xRadius: 7, yRadius: 7)
        path.lineWidth = line
        (hovered ? c.hover : c.fill).setFill()
        path.fill()
        (active ? c.accent : c.line).setStroke()
        path.stroke()
    }

    static func chevron(_ bounds: NSRect, _ c: FieldColors, open: Bool) {
        symbol(open ? "chevron.up" : "chevron.down", 9.5, open ? c.accent : c.soft,
               at: NSPoint(x: bounds.maxX - chevronWidth / 2 - 1, y: bounds.midY))
    }

    static func symbol(_ name: String, _ size: CGFloat, _ color: NSColor, at p: NSPoint) {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        draw(image, color, in: NSRect(x: p.x - image.size.width / 2, y: p.y - image.size.height / 2, width: image.size.width, height: image.size.height))
    }

    /// Template images take `color`.
    static func draw(_ image: NSImage, _ color: NSColor, in rect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        if image.isTemplate {
            color.setFill()
            rect.fill(using: .sourceIn)
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    static func text(_ s: String, _ color: NSColor, in rect: NSRect) {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        let t = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
        let h = ceil(t.size().height)
        t.draw(with: NSRect(x: rect.minX, y: rect.midY - h / 2, width: max(0, rect.width), height: h),
               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Where a line of text goes in a field's box (a text cell adds 2 pt of its own at both ends).
    static func line(_ rect: NSRect, font: NSFont?, trailing: CGFloat) -> NSRect {
        let h = ceil((font ?? Self.font).boundingRectForFont.height)
        return NSRect(x: rect.minX + padding - 2, y: rect.minY + ((rect.height - h) / 2).rounded(), width: max(0, rect.width - padding + 2 - trailing), height: h)
    }

    /// What all the text fields have in common; `themed` is called when the theme changes.
    @MainActor static func dress(_ f: NSTextField, _ themed: Selector) {
        f.isBezeled = false
        f.isBordered = false
        f.drawsBackground = false
        f.isEditable = true
        f.isSelectable = true
        f.focusRingType = .none
        f.font = font
        f.cell?.usesSingleLineMode = true
        f.cell?.isScrollable = true
        NotificationCenter.default.addObserver(f, selector: themed, name: .corralThemeDidChange, object: nil)
    }

    @MainActor static func recolor(_ f: NSTextField) {
        f.textColor = FieldColors.of(f).text
        f.needsDisplay = true
    }

    static func width(_ s: String) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: font]).width) }
}

// MARK: - A choice

/// A popup button in Corral's look. Its menu is the model as ever; only the drawing and the open list differ.
final class Dropdown: NSPopUpButton {
    private var hovered = false
    private var tracking: NSTrackingArea?
    private(set) var list: DropList?

    override class var cellClass: AnyClass? {
        get { DropdownCell.self }
        set {}
    }

    convenience init() { self.init(frame: .zero, pullsDown: false) }

    override init(frame: NSRect, pullsDown: Bool) {
        super.init(frame: frame, pullsDown: pullsDown)
        focusRingType = .none
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var firstBaselineOffsetFromTop: CGFloat { (FieldBox.height + FieldBox.font.capHeight) / 2 }
    override var baselineOffsetFromBottom: CGFloat { (FieldBox.height - FieldBox.font.capHeight) / 2 }

    /// As wide as its longest choice.
    override var intrinsicContentSize: NSSize {
        let widest = itemArray.map { FieldBox.width($0.title) + ($0.image.map { $0.size.width + 6 } ?? 0) }.max() ?? 0
        return NSSize(width: min(max(widest + FieldBox.padding + FieldBox.chevronWidth, 90), 320), height: FieldBox.height)
    }

    /// Settings pages draw a ring of their own.
    private var hasFocus: Bool { window?.firstResponder === self && window?.isKeyWindow == true && !FieldColors.isPage(self) }

    override func becomeFirstResponder() -> Bool {
        defer { needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        defer { needsDisplay = true }
        return super.resignFirstResponder()
    }

    override func draw(_ dirty: NSRect) {
        let c = FieldColors.of(self)
        if !isEnabled { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        FieldBox.draw(bounds, c, hovered: hovered && isEnabled, active: list != nil || hasFocus)
        var x = FieldBox.padding
        let item = pullsDown ? itemArray.first : selectedItem
        if let image = item?.image {
            FieldBox.draw(image, c.soft, in: NSRect(x: x, y: bounds.midY - image.size.height / 2, width: image.size.width, height: image.size.height))
            x += image.size.width + 6
        }
        let room = NSRect(x: x, y: 0, width: bounds.width - x - FieldBox.chevronWidth, height: bounds.height)
        FieldBox.text(item?.title ?? "", c.text, in: room)
        FieldBox.chevron(bounds, c, open: list != nil)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, .activeInActiveApp)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window !== self.window { list?.close() }
        hovered = false
    }

    override func viewDidHide() {
        super.viewDidHide()
        list?.close()
    }

    // MARK: The list

    override func performClick(_ sender: Any?) { openList() }

    /// A press opens it; released over a choice (press, drag, release) it takes that one.
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        openList()
        guard let list, let window else { return }
        while let e = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let at = window.convertPoint(toScreen: e.locationInWindow)
            if e.type == .leftMouseUp { list.released(at: at); break }
            list.hover(at: at)
        }
    }

    func openList() {
        guard isEnabled, list == nil else { return }
        let shown = itemArray.enumerated().filter { !$0.element.isHidden && !(pullsDown && $0.offset == 0) }
        let rows = shown.map { i, item in
            DropList.Row(title: item.title, image: item.image, indent: item.indentationLevel, isOn: !pullsDown && i == indexOfSelectedItem,
                         isEnabled: item.isEnabled, isSeparator: item.isSeparatorItem)
        }
        let items = shown.map(\.element)
        list = DropList(under: self, rows: rows, typing: false, pick: { [weak self] in self?.choose(items[$0]) },
                        closed: { [weak self] in self?.list = nil; self?.needsDisplay = true })
        list?.open()
        needsDisplay = true
    }

    /// The menu may have been filled again while the list was open: then nothing is chosen.
    private func choose(_ item: NSMenuItem) {
        guard item.menu === menu, index(of: item) >= 0 else { return }
        select(item)
        needsDisplay = true
        if let own = item.action { NSApp.sendAction(own, to: item.target, from: item) } else if let action { NSApp.sendAction(action, to: target, from: self) }
    }
}

/// Accessibility and the keyboard reach a button through its cell.
final class DropdownCell: NSPopUpButtonCell {
    private var dropdown: Dropdown? { controlView as? Dropdown }
    override func performClick(_ sender: Any?) { dropdown?.openList() }
    override func accessibilityPerformPress() -> Bool { dropdown?.openList(); return dropdown != nil }
    override func accessibilityPerformShowMenu() -> Bool { accessibilityPerformPress() }
}

// MARK: - Text

/// A text field in the same box as the dropdowns.
class BoxField: NSTextField {
    private var hovered = false
    private var tracking: NSTrackingArea?
    /// Room at the end for something drawn there.
    var trailing: CGFloat { FieldBox.padding }

    override class var cellClass: AnyClass? {
        get { BoxFieldCell.self }
        set {}
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        FieldBox.dress(self, #selector(themeChanged))
    }

    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { recolor() } }

    private func recolor() { FieldBox.recolor(self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
        recolor()
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: FieldBox.height) }
    override var firstBaselineOffsetFromTop: CGFloat { (FieldBox.height + FieldBox.font.capHeight) / 2 }
    override var baselineOffsetFromBottom: CGFloat { (FieldBox.height - FieldBox.font.capHeight) / 2 }

    var isActive: Bool { currentEditor() != nil }

    override func draw(_ dirty: NSRect) {
        // AppKit dims the text itself.
        let context = NSGraphicsContext.current?.cgContext
        context?.saveGState()
        if !isEnabled { context?.setAlpha(0.45) }
        FieldBox.draw(bounds, FieldColors.of(self), hovered: hovered && isEnabled && !isActive, active: isActive)
        context?.restoreGState()
        super.draw(dirty)
    }

    override func becomeFirstResponder() -> Bool {
        defer { needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, .activeInActiveApp)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
}

final class BoxFieldCell: NSTextFieldCell {
    /// One line sits in the middle; several fill the box.
    private func inner(_ rect: NSRect) -> NSRect {
        let trailing = (controlView as? BoxField)?.trailing ?? FieldBox.padding
        return usesSingleLineMode ? FieldBox.line(rect, font: font, trailing: trailing)
            : NSRect(x: rect.minX + FieldBox.padding - 2, y: rect.minY + 6, width: max(0, rect.width - 2 * FieldBox.padding + 4), height: max(0, rect.height - 12))
    }

    override func drawingRect(forBounds rect: NSRect) -> NSRect { inner(rect) }

    override func edit(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: inner(rect), in: view, editor: editor, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
        super.select(withFrame: inner(rect), in: view, editor: editor, delegate: delegate, start: start, length: length)
    }
}

/// A search field: the magnifier and the clear button keep their places from AppKit.
final class BoxSearchField: NSSearchField {
    private final class Cell: NSSearchFieldCell {
        override func searchTextRect(forBounds rect: NSRect) -> NSRect {
            var r = super.searchTextRect(forBounds: rect)
            let line = FieldBox.line(rect, font: font, trailing: 0)
            (r.origin.y, r.size.height) = (line.minY, line.height)
            return r
        }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override init(frame: NSRect) {
        super.init(frame: frame)
        controlSize = .small
        FieldBox.dress(self, #selector(themeChanged))
    }

    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func themeChanged() { MainActor.assumeIsolated { FieldBox.recolor(self) } }
    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        FieldBox.recolor(self)
    }

    override func becomeFirstResponder() -> Bool {
        defer { needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: FieldBox.height) }

    override func draw(_ dirty: NSRect) {
        FieldBox.draw(bounds, FieldColors.of(self), hovered: false, active: currentEditor() != nil)
        super.draw(dirty)
    }
}

final class BoxSecureField: NSSecureTextField {
    override class var cellClass: AnyClass? {
        get { BoxSecureCell.self }
        set {}
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        FieldBox.dress(self, #selector(themeChanged))
    }

    convenience init() { self.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func themeChanged() { MainActor.assumeIsolated { FieldBox.recolor(self) } }
    deinit { NotificationCenter.default.removeObserver(self) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        FieldBox.recolor(self)
    }

    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: FieldBox.height) }
    override var firstBaselineOffsetFromTop: CGFloat { (FieldBox.height + FieldBox.font.capHeight) / 2 }
    override var baselineOffsetFromBottom: CGFloat { (FieldBox.height - FieldBox.font.capHeight) / 2 }

    override func draw(_ dirty: NSRect) {
        FieldBox.draw(bounds, FieldColors.of(self), hovered: false, active: currentEditor() != nil)
        super.draw(dirty)
    }

    override func becomeFirstResponder() -> Bool {
        defer { needsDisplay = true }
        return super.becomeFirstResponder()
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        needsDisplay = true
    }
}

final class BoxSecureCell: NSSecureTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect { FieldBox.line(rect, font: font, trailing: FieldBox.padding) }

    override func edit(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, event: NSEvent?) {
        super.edit(withFrame: drawingRect(forBounds: rect), in: view, editor: editor, delegate: delegate, event: event)
    }

    override func select(withFrame rect: NSRect, in view: NSView, editor: NSText, delegate: Any?, start: Int, length: Int) {
        super.select(withFrame: drawingRect(forBounds: rect), in: view, editor: editor, delegate: delegate, start: start, length: length)
    }
}

/// A text field that also offers choices: the arrow or ↓ shows all, typing the ones that contain the text.
class ChoiceField: BoxField, NSTextFieldDelegate {
    private(set) var items: [String] = []
    private(set) var list: DropList?
    private var shown: [String] = []
    var onReturn: (() -> Void)?
    var isOpen: Bool { list != nil }
    override var trailing: CGFloat { FieldBox.chevronWidth }
    override var isActive: Bool { super.isActive || isOpen }

    override init(frame: NSRect) {
        super.init(frame: frame)
        delegate = self
        setAccessibilityRole(.comboBox)
    }

    required init?(coder: NSCoder) { fatalError() }

    func offer(_ next: [String]) {
        guard next != items else { return }
        items = next
        list?.close()
        needsDisplay = true
    }

    override func draw(_ dirty: NSRect) {
        super.draw(dirty)
        if !items.isEmpty { FieldBox.chevron(bounds, FieldColors.of(self), open: isOpen) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(arrow, cursor: .arrow)
    }

    var arrow: NSRect { NSRect(x: bounds.maxX - FieldBox.chevronWidth, y: 0, width: FieldBox.chevronWidth, height: bounds.height) }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled, !items.isEmpty, arrow.contains(convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
        window?.makeFirstResponder(self)
        openList()
    }

    override func viewWillMove(toWindow window: NSWindow?) {
        super.viewWillMove(toWindow: window)
        if window !== self.window { list?.close() }
    }

    override func viewDidHide() {
        super.viewDidHide()
        list?.close()
    }

    override func isAccessibilityExpanded() -> Bool { isOpen }
    override func accessibilityPerformShowMenu() -> Bool {
        openList()
        return isOpen
    }

    override func textDidChange(_ notification: Notification) {
        super.textDidChange(notification)
        openList(matching: currentEditor()?.string ?? stringValue)
    }

    override func textDidEndEditing(_ notification: Notification) {
        list?.close()
        super.textDidEndEditing(notification)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)) where !isOpen && !items.isEmpty: openList()
        case #selector(NSResponder.insertNewline(_:)) where onReturn != nil: onReturn?()
        default: return false
        }
        return true
    }

    func openList(matching text: String? = nil) {
        let typed = text?.trimmingCharacters(in: .whitespaces) ?? ""
        let next = typed.isEmpty ? items : items.filter { $0.localizedCaseInsensitiveContains(typed) && $0 != typed }
        guard isEnabled, !next.isEmpty, text == nil || !typed.isEmpty else { list?.close(); return }
        shown = next
        let rows = next.map { DropList.Row(title: $0, isOn: $0 == stringValue) }
        if let list { return list.show(rows) }
        list = DropList(under: self, rows: rows, typing: true, pick: { [weak self] in self?.choose($0) },
                        closed: { [weak self] in self?.list = nil; self?.needsDisplay = true })
        list?.open()
        needsDisplay = true
    }

    private func choose(_ i: Int) {
        guard shown.indices.contains(i) else { return }
        // The editor has the text while it is being edited.
        if let editor = currentEditor() { editor.string = shown[i]; editor.selectAll(nil) }
        stringValue = shown[i]
        if (cell as? NSTextFieldCell)?.sendsActionOnEndEditing == true, let action { NSApp.sendAction(action, to: target, from: self) }
    }
}

// MARK: - The open list

/// The choices under a field, in a panel of their own that never takes the keyboard from the window.
final class DropList: NSObject {
    struct Row: Equatable {
        var title: String
        var image: NSImage?
        var indent = 0
        var isOn = false
        var isEnabled = true
        var isSeparator = false
        var canPick: Bool { isEnabled && !isSeparator }
    }

    /// At most one is open; other key handlers leave the keys to it.
    private(set) static weak var current: DropList?
    static let rowHeight: CGFloat = 28
    static let margin: CGFloat = 5
    static let mostRows: CGFloat = 13.5

    let panel: NSPanel
    let view: DropListView
    private weak var owner: NSView?
    /// The owner is being typed in: only the keys that move in the list are taken.
    private let typing: Bool
    private let pick: (Int) -> Void
    private let closed: () -> Void
    private let scroll = NSScrollView()
    private var monitor: Any?
    private var typed = ""
    private var typedAt = 0.0

    init(under owner: NSView, rows: [Row], typing: Bool, pick: @escaping (Int) -> Void, closed: @escaping () -> Void) {
        self.owner = owner
        self.typing = typing
        self.pick = pick
        self.closed = closed
        let colors = FieldColors.of(owner)
        view = DropListView(rows: rows, colors: colors)
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        super.init()
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Dialogs run modally.
        panel.worksWhenModal = true
        panel.appearance = owner.effectiveAppearance
        let back = DropListBack(colors)
        scroll.documentView = view
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.autoresizingMask = [.width, .height]
        back.addSubview(scroll)
        panel.contentView = back
        view.onPick = { [weak self] in self?.take($0) }
        if !typing { view.highlighted = rows.firstIndex(where: \.isOn) }
    }

    func open() {
        guard let window = owner?.window else { return closed() }
        Self.current?.close()
        Self.current = self
        place()
        let center = NotificationCenter.default
        for name in [NSWindow.didResignKeyNotification, NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.willCloseNotification] {
            center.addObserver(self, selector: #selector(away), name: name, object: window)
        }
        for name in [NSApplication.didResignActiveNotification, NSMenu.didBeginTrackingNotification] { center.addObserver(self, selector: #selector(away), name: name, object: nil) }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]) { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) == true } ? nil : e
        }
        Presenter.list(panel, window)
        if let i = view.highlighted { view.scrollToVisible(view.rect(i)) }
    }

    @objc private func away() { MainActor.assumeIsolated { close() } }

    func close() {
        guard Self.current === self else { return }
        Self.current = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        NotificationCenter.default.removeObserver(self)
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        closed()
    }

    /// Other rows, as the text above changes.
    func show(_ rows: [Row]) {
        view.set(rows)
        place()
    }

    /// Under the field, or above it where the screen has more room.
    private func place() {
        guard let owner, let window = owner.window else { return }
        let field = window.convertToScreen(owner.convert(owner.bounds, to: nil))
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame ?? field.insetBy(dx: 0, dy: -600)
        let wanted = min(view.height, Self.mostRows * Self.rowHeight)
        let below = field.minY - screen.minY - 8, above = screen.maxY - field.maxY - 8
        let up = below < wanted && above > below
        let height = max(Self.rowHeight + 2 * Self.margin, min(wanted, up ? above : below))
        let width = min(max(field.width, view.widest), max(field.width, 420))
        let x = max(screen.minX + 4, min(field.maxX - width, screen.maxX - width - 4))
        panel.setFrame(NSRect(x: x, y: up ? field.maxY + 4 : field.minY - 4 - height, width: width, height: height), display: false)
        scroll.frame = panel.contentView?.bounds ?? .zero
        view.frame = NSRect(x: 0, y: 0, width: width, height: view.height)
        panel.invalidateShadow()
    }

    private func take(_ i: Int) {
        guard view.rows.indices.contains(i), view.rows[i].canPick else { return }
        close()
        pick(i)
    }

    func hover(at screen: NSPoint) { view.highlighted = row(at: screen) }
    func released(at screen: NSPoint) { row(at: screen).map(take) }

    private func row(at screen: NSPoint) -> Int? {
        guard panel.frame.contains(screen) else { return nil }
        return view.row(at: view.convert(panel.convertPoint(fromScreen: screen), from: nil))
    }

    // MARK: Keys and clicks

    /// true: the event was the list's.
    func handle(_ e: NSEvent) -> Bool {
        guard e.type == .keyDown else {
            // Fingers resting on the trackpad scroll by nothing.
            if e.window === panel || e.type == .scrollWheel && e.scrollingDeltaX == 0 && e.scrollingDeltaY == 0 { return false }
            let onOwner = owner.map { o in e.window === o.window && o.bounds.contains(o.convert(e.locationInWindow, from: nil)) } ?? false
            close()
            // A second click on the box, or on the arrow of one that is typed in, only closes it.
            let onArrow = (owner as? ChoiceField).map { $0.arrow.contains($0.convert(e.locationInWindow, from: nil)) } ?? true
            return onOwner && onArrow && e.type == .leftMouseDown
        }
        let modifiers = e.modifierFlags.intersection([.command, .control, .option])
        guard modifiers.isEmpty else { close(); return false }
        switch Int(e.keyCode) {
        case kVK_DownArrow: view.move(1)
        case kVK_UpArrow: view.move(-1)
        case kVK_Escape: close()
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // What was typed counts, unless the arrow keys chose a row.
            guard let i = view.highlighted, !typing || view.isChosen else { close(); return !typing }
            take(i)
        case kVK_Tab: close(); return false
        case _ where typing: return false
        case kVK_Space where typed.isEmpty || e.timestamp - typedAt > 1: view.highlighted.map(take)
        case kVK_Home, kVK_PageUp: view.highlighted = nil; view.move(1)
        case kVK_End, kVK_PageDown: view.highlighted = nil; view.move(-1)
        default:
            // Arrow and function keys come as characters of a private range.
            guard let s = e.characters, !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7f && !(0xF700...0xF8FF).contains($0.value) }) else { break }
            jump(s, at: e.timestamp)
        }
        return true
    }

    /// Typing goes to the choice that starts with it.
    private func jump(_ s: String, at time: Double) {
        typed = time - typedAt > 1 ? s : typed + s
        typedAt = time
        guard let i = view.rows.firstIndex(where: { $0.canPick && $0.title.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil })
        else { return }
        view.highlighted = i
        view.scrollToVisible(view.rect(i))
    }
}

private final class DropListBack: NSView {
    private let colors: FieldColors
    init(_ colors: FieldColors) {
        self.colors = colors
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        layer?.backgroundColor = colors.panel.cgColor
        layer?.borderColor = colors.panelLine.cgColor
    }
}

final class DropListView: NSView {
    private(set) var rows: [DropList.Row]
    var highlighted: Int? { didSet { if highlighted != oldValue { needsDisplay = true; announce() } } }
    /// `highlighted` comes from the arrow keys, not from the pointer passing by.
    private(set) var isChosen = false
    var onPick: ((Int) -> Void)?
    /// Kept: VoiceOver may come back to one.
    private var elements: [DropListElement]?
    private let colors: FieldColors
    private var tracking: NSTrackingArea?
    private static let separatorHeight: CGFloat = 9

    init(rows: [DropList.Row], colors: FieldColors) {
        self.rows = rows
        self.colors = colors
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.menu)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func set(_ next: [DropList.Row]) {
        rows = next
        elements = nil
        highlighted = nil
        needsDisplay = true
    }

    private func height(of row: DropList.Row) -> CGFloat { row.isSeparator ? Self.separatorHeight : DropList.rowHeight }
    var height: CGFloat { rows.reduce(2 * DropList.margin) { $0 + height(of: $1) } }
    private func indent(_ r: DropList.Row) -> CGFloat { CGFloat(r.indent) * 14 }
    var widest: CGFloat {
        rows.map { FieldBox.width($0.title) + indent($0) + ($0.image.map { $0.size.width + 6 } ?? 0) }.max().map { $0 + 2 * FieldBox.padding + 26 } ?? 0
    }

    func rect(_ i: Int) -> NSRect {
        NSRect(x: DropList.margin, y: rows[..<i].reduce(DropList.margin) { $0 + height(of: $1) }, width: bounds.width - 2 * DropList.margin, height: height(of: rows[i]))
    }

    func row(at p: NSPoint) -> Int? { rows.indices.first { rect($0).contains(p) && rows[$0].canPick } }

    /// The next choice that can be taken, stopping at the ends.
    func move(_ step: Int) {
        var i = highlighted ?? (step > 0 ? -1 : rows.count)
        repeat { i += step } while rows.indices.contains(i) && !rows[i].canPick
        guard rows.indices.contains(i) else { return }
        highlighted = i
        isChosen = true
        scrollToVisible(rect(i))
    }

    /// The panel isn't key, so VoiceOver doesn't follow it by itself.
    private func announce() {
        guard let i = highlighted, rows.indices.contains(i), let app = NSApp else { return }
        NSAccessibility.post(element: app, notification: .announcementRequested,
                             userInfo: [.announcement: rows[i].title, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    override func accessibilityChildren() -> [Any]? {
        if let elements { return elements }
        let new = rows.indices.filter { !rows[$0].isSeparator }.map { i in
            let e = DropListElement()
            e.setAccessibilityRole(.menuItem)
            e.setAccessibilityLabel(rows[i].title)
            e.setAccessibilityEnabled(rows[i].isEnabled)
            e.setAccessibilitySelected(rows[i].isOn)
            e.setAccessibilityParent(self)
            e.setAccessibilityFrameInParentSpace(rect(i))
            e.press = { [weak self] in self?.onPick?(i) }
            return e
        }
        elements = new
        return new
    }

    override func draw(_ dirty: NSRect) {
        for (i, row) in rows.enumerated() {
            let r = rect(i)
            guard r.intersects(dirty) else { continue }
            if row.isSeparator {
                colors.panelLine.setFill()
                NSRect(x: r.minX + 7, y: r.midY.rounded(), width: r.width - 14, height: 1).fill()
                continue
            }
            if row.isOn || i == highlighted {
                (row.isOn ? colors.rowOn : colors.rowHover).setFill()
                let box = NSBezierPath(roundedRect: r.insetBy(dx: 0, dy: 1), xRadius: 6, yRadius: 6)
                box.fill()
                if row.isOn, i == highlighted { colors.rowHover.setFill(); box.fill() }
            }
            var x = r.minX + FieldBox.padding - 1 + indent(row)
            if let image = row.image {
                FieldBox.draw(image, colors.soft, in: NSRect(x: x, y: r.midY - image.size.height / 2, width: image.size.width, height: image.size.height))
                x += image.size.width + 6
            }
            FieldBox.text(row.title, row.isEnabled ? colors.text : colors.soft, in: NSRect(x: x, y: r.minY, width: r.maxX - x - 26, height: r.height))
            if row.isOn { FieldBox.symbol("checkmark", 10.5, colors.accent, at: NSPoint(x: r.maxX - 14, y: r.midY)) }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, moves: true, .activeAlways)
    }

    override func mouseMoved(with event: NSEvent) {
        highlighted = row(at: convert(event.locationInWindow, from: nil))
        isChosen = false
    }
    override func mouseExited(with event: NSEvent) { highlighted = nil }
    override func mouseUp(with event: NSEvent) { row(at: convert(event.locationInWindow, from: nil)).map { onPick?($0) } }
}

private final class DropListElement: NSAccessibilityElement {
    var press: (() -> Void)?
    override func accessibilityPerformPress() -> Bool { press?(); return press != nil }
}
