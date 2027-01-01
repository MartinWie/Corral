import AppKit
import CorralCore

// MARK: - Window and surface

/// Borderless, key-capable floating panel; the surface draws its own rounded frame.
final class SearchPanel: NSPanel {
    var onCancel: (() -> Void)?
    /// The query field: typing keys go back to it after a click into the details' text (selecting
    /// to copy), so ←, ↑↓, ↩ and esc keep working. ⌘ shortcuts (⌘C) stay with the selection.
    weak var queryField: NSTextField?

    convenience init(title: String, size: NSSize) {
        self.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        self.title = title
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = true
        isMovableByWindowBackground = true
        animationBehavior = .none
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !event.modifierFlags.contains(.command), let field = queryField,
           field.currentEditor() == nil || firstResponder !== field.currentEditor() {
            makeFirstResponder(field)
            let end = (field.stringValue as NSString).length
            field.currentEditor()?.selectedRange = NSRange(location: end, length: 0)
        }
        super.sendEvent(event)
    }
}

/// The panel's drawn frame: elevated fill, r14 continuous, a 1 device-pixel strong hairline. Never masks;
/// content insets keep everything clear of the corners. The window shadow follows its alpha.
final class PanelSurfaceView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
    }

    required init?(coder: NSCoder) { fatalError() }

    /// No masksToBounds (§3.15): content insets keep everything clear of the corners. AppKit clips a
    /// window's content view by default.
    override var clipsToBounds: Bool {
        get { false }
        set { super.clipsToBounds = false }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let t = Theme.tokens
        layer?.backgroundColor = t.elevated.cgColor
        layer?.borderColor = t.ramp(.elevated).hairlineStrong.cgColor
        layer?.borderWidth = 1 / (window?.backingScaleFactor ?? 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }
}

/// 1 pt hairline on the elevated surface.
final class HairlineView: NSView {
    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = Theme.ramp(.elevated).hairline.cgColor }
}

/// ⓧ in the query field: `xmark.circle.fill` with the x knocked out in the surface color
/// (palette [mark, disc]); the disc goes from tertiary to secondary on hover.
final class ClearButton: NSButton {
    private(set) var hovered = false
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        refusesFirstResponder = true
        setAccessibilityLabel("Clear search")
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: 20).isActive = true
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let t = Theme.tokens
        let r = t.ramp(.elevated)
        image = GlyphCache.image("xmark.circle.fill", size: 14, weight: .regular,
                                 colors: [t.elevated, hovered ? r.secondary : r.tertiary])
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, .activeAlways)
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ h: Bool) {
        guard h != hovered else { return }
        hovered = h
        refresh()
    }
}

// MARK: - Scope chips

/// Capsule scope picker, API-compatible with the NSSegmentedControl it replaced (`selectedSegment`,
/// target/action). One owned indicator layer glides between chips (M27); hover gets a `hover` plate.
final class ScopeChips: NSControl {
    static let height: CGFloat = 22
    static let padding: CGFloat = 9
    static let spacing: CGFloat = 2
    static let font = NSFont.systemFont(ofSize: 12, weight: .medium)

    let labels: [String]
    private(set) var chips: [ScopeChip] = []
    let indicator = CALayer()
    let hoverPlate = CALayer()
    private let textWidths: [CGFloat]
    private var selected = 0
    private(set) var hoveredSegment: Int? { didSet { if hoveredSegment != oldValue { updateHoverPlate() } } }
    private weak var actionTarget: AnyObject?
    private var actionSelector: Selector?
    private var tracking: NSTrackingArea?

    init(labels: [String]) {
        self.labels = labels
        textWidths = labels.map { ceil(($0 as NSString).size(withAttributes: [.font: Self.font]).width) }
        super.init(frame: NSRect(x: 0, y: 0, width: 10, height: Self.height))
        wantsLayer = true
        for l in [hoverPlate, indicator] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "backgroundColor": NSNull(),
                         "hidden": NSNull(), "opacity": NSNull(), "cornerRadius": NSNull()]
            l.cornerCurve = .continuous
            l.zPosition = -1
            layer?.addSublayer(l)
        }
        hoverPlate.isHidden = true
        for (i, text) in labels.enumerated() {
            let chip = ScopeChip(title: text)
            chip.onPress = { [weak self] in self?.choose(i) }
            chips.append(chip)
            addSubview(chip)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        refreshSelection(animated: false)
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var target: AnyObject? {
        get { actionTarget }
        set { actionTarget = newValue }
    }

    override var action: Selector? {
        get { actionSelector }
        set { actionSelector = newValue }
    }

    var segmentCount: Int { labels.count }

    func label(forSegment i: Int) -> String? { labels.indices.contains(i) ? labels[i] : nil }

    var selectedSegment: Int {
        get { selected }
        set { select(newValue, animated: Motion.full && Motion.shouldAnimate(self)) }
    }

    /// Programmatic selection; no action is sent.
    func select(_ i: Int, animated: Bool) {
        let v = min(max(i, 0), labels.count - 1)
        guard v != selected else { return }
        selected = v
        refreshSelection(animated: animated)
    }

    /// A user choice (click, ⇥, VoiceOver): selects and sends the action when it changed.
    func choose(_ i: Int) {
        guard labels.indices.contains(i), i != selected else { return }
        selectedSegment = i
        sendAction(action, to: target)
    }

    /// ⇥ / ⇧⇥: the next or previous scope, wrapping around.
    func cycle(_ step: Int) {
        let n = labels.count
        choose(((selected + step) % n + n) % n)
    }

    override var intrinsicContentSize: NSSize {
        let w = textWidths.reduce(0) { $0 + $1 + 2 * Self.padding } + Self.spacing * CGFloat(max(0, labels.count - 1))
        return NSSize(width: w, height: Self.height)
    }

    func chipFrame(_ i: Int) -> NSRect {
        var x: CGFloat = 0
        for j in 0..<i { x += textWidths[j] + 2 * Self.padding + Self.spacing }
        return NSRect(x: x, y: ((bounds.height - Self.height) / 2).rounded(), width: textWidths[i] + 2 * Self.padding,
                      height: Self.height)
    }

    func segment(at point: NSPoint) -> Int? {
        labels.indices.first { chipFrame($0).insetBy(dx: -Self.spacing / 2, dy: -4).contains(point) }
    }

    override func layout() {
        super.layout()
        for (i, chip) in chips.enumerated() { chip.frame = chipFrame(i) }
        Motion.quiet {
            indicator.frame = chipFrame(selected)
            indicator.cornerRadius = Self.height / 2
            hoverPlate.cornerRadius = Self.height / 2
            if let h = hoveredSegment { hoverPlate.frame = chipFrame(h) }
        }
    }

    /// Moves the indicator; the glide starts from wherever an interrupted glide currently is.
    private func refreshSelection(animated: Bool) {
        let current = indicator.presentation() ?? indicator
        let fromPosition = current.position, fromBounds = current.bounds
        Motion.quiet { indicator.frame = chipFrame(selected) }
        if animated {
            indicator.add(Motion.spring("position", from: NSValue(point: fromPosition), to: NSValue(point: indicator.position)),
                          forKey: "glide.position")
            indicator.add(Motion.spring("bounds", from: NSValue(rect: fromBounds), to: NSValue(rect: indicator.bounds)),
                          forKey: "glide.bounds")
        }
        for (i, chip) in chips.enumerated() { chip.isSelected = i == selected }
        updateHoverPlate()
    }

    private func updateHoverPlate() {
        Motion.quiet {
            if let h = hoveredSegment, h != selected {
                hoverPlate.frame = chipFrame(h)
                hoverPlate.isHidden = false
            } else {
                hoverPlate.isHidden = true
            }
        }
    }

    func refreshColors() {
        let r = Theme.ramp(.elevated)
        Motion.quiet {
            indicator.backgroundColor = r.selected.cgColor
            hoverPlate.backgroundColor = r.hover.cgColor
        }
        for chip in chips { chip.refresh() }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        if let i = segment(at: convert(event.locationInWindow, from: nil)) { choose(i) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, moves: true, .activeAlways)
    }

    override func mouseMoved(with event: NSEvent) { hoveredSegment = segment(at: convert(event.locationInWindow, from: nil)) }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { hoveredSegment = nil }

    override func accessibilityChildren() -> [Any]? { chips }
}

/// One scope chip: its label plus the radio-button accessibility element. Clicks go to `ScopeChips`.
final class ScopeChip: NSView {
    let label = NSTextField(labelWithString: "")
    var isSelected = false { didSet { if isSelected != oldValue { refresh() } } }
    var onPress: (() -> Void)?

    init(title: String) {
        super.init(frame: .zero)
        label.stringValue = title
        label.font = ScopeChips.font
        label.alignment = .center
        label.setAccessibilityElement(false)
        addSubview(label)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        let r = Theme.ramp(.elevated)
        label.textColor = isSelected ? r.primary : r.secondary
    }

    override func layout() {
        super.layout()
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: 0, y: ((bounds.height - h) / 2).rounded(), width: bounds.width, height: h)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { label.stringValue }
    override func accessibilityValue() -> Any? { NSNumber(value: isSelected) }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}

// MARK: - Results

/// Results list: tracks the hovered row for the pill hover fill; never takes focus from the field.
final class SearchResultsTable: NSTableView {
    private(set) var hoveredRow = -1
    private var tracking: NSTrackingArea?

    private weak var observedClip: NSClipView?

    /// One column in `scroll`, without a header; the row views draw the selection.
    func setUp(in scroll: NSScrollView, width: CGFloat) {
        let column = NSTableColumn(identifier: .init("row"))
        column.resizingMask = .autoresizingMask
        column.width = width
        addTableColumn(column)
        headerView = nil
        style = .plain
        backgroundColor = .clear
        gridStyleMask = []
        intercellSpacing = NSSize(width: 0, height: 2)
        rowSizeStyle = .custom
        selectionHighlightStyle = .none
        focusRingType = .none
        refusesFirstResponder = true
        scroll.documentView = self
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
    }

    /// Its scroll view is set up: a scroll moves another row under a resting pointer.
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // Never removed by name: AppKit's own table observers would go too.
        guard let clip = superview as? NSClipView, clip !== observedClip else { return }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
    }

    @objc private func scrolled() { refreshHover() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, moves: true, .activeAlways)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        setHovered(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(-1)
    }

    override func reloadData() {
        hoveredRow = -1
        super.reloadData()
    }

    func setHovered(_ row: Int) {
        let next = row >= 0 && row < numberOfRows ? row : -1
        guard next != hoveredRow else { return }
        if hoveredRow >= 0, hoveredRow < numberOfRows {
            (rowView(atRow: hoveredRow, makeIfNecessary: false) as? SearchRowView)?.hovered = false
        }
        hoveredRow = next
        if next >= 0 { (rowView(atRow: next, makeIfNecessary: false) as? SearchRowView)?.hovered = true }
    }

    /// After a scroll the pointer sits over a different row without moving.
    /// The pointer in window coordinates; tests pin it (the real one is wherever the mouse is).
    var pointerInWindow: (() -> NSPoint)?

    func refreshHover() {
        guard let window else { return setHovered(-1) }
        let p = convert(pointerInWindow?() ?? window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(visibleRect.contains(p) ? row(at: p) : -1)
    }
}

/// Result pill: r8 fill (hover, selected) plus a 2.5 pt accent bar inside the leading edge of the
/// selected pill. Owned layers, no implicit actions; text never inverts.
final class SearchRowView: NSTableRowView {
    static let reuse = NSUserInterfaceItemIdentifier("hitRow")
    let fill = CALayer()
    let bar = CALayer()
    var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private var shownSelected = false
    private var shownHovered = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for l in [fill, bar] {
            l.actions = ["backgroundColor": NSNull(), "frame": NSNull(), "position": NSNull(), "bounds": NSNull(),
                         "hidden": NSNull(), "opacity": NSNull()]
            l.zPosition = -1
            layer?.addSublayer(l)
        }
        fill.cornerRadius = 8
        fill.cornerCurve = .continuous
        bar.cornerRadius = 1.25
        bar.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
        bar.isHidden = true
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError() }

    override var isSelected: Bool { didSet { needsDisplay = true } }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovered = false
        shownHovered = false
        shownSelected = false
        fill.removeAllAnimations()
        layer?.removeAnimation(forKey: "present.fade")
        layer?.removeAnimation(forKey: "present.rise")
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
    override var wantsUpdateLayer: Bool { true }
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {}

    override func updateLayer() {
        let r = Theme.ramp(.elevated)
        // "None" keeps the hover RGB at alpha 0, so a hover fade never passes through black.
        let color = (isSelected ? r.selected : (hovered ? r.hover : r.hover.withAlphaComponent(0))).cgColor
        let hoverOnly = !isSelected && !shownSelected && hovered != shownHovered
        let from = fill.presentation()?.backgroundColor ?? fill.backgroundColor
        Motion.quiet {
            fill.backgroundColor = color
            bar.backgroundColor = Theme.tokens.accent.cgColor
            bar.isHidden = !isSelected
        }
        if hoverOnly, Motion.full, window != nil {
            fill.add(Motion.basic("backgroundColor", from: from, to: color, duration: hovered ? Motion.micro : 0.16),
                     forKey: "hover")
        } else if isSelected != shownSelected {
            fill.removeAnimation(forKey: "hover")   // selection (↑↓, click) is always instant
        }
        shownSelected = isSelected
        shownHovered = hovered
    }

    override func layout() {
        super.layout()
        // Row bounds include the 2 pt intercell spacing; the pill is exactly the row height.
        let pill = bounds.insetBy(dx: 0, dy: 1)
        let g = max(12, pill.height - 20)
        Motion.quiet {
            fill.frame = pill
            bar.frame = CGRect(x: pill.minX, y: pill.midY - g / 2, width: 2.5, height: g)
        }
    }
}

// MARK: - Hit cell

/// One result: agent tile, title, place tag, compact meta (↩ keycap when selected), up to three snippet lines.
final class SearchHitCell: NSTableCellView {
    static let reuse = NSUserInterfaceItemIdentifier("hit")
    static let lineHeight: CGFloat = 16
    /// Snippet lines per result under the info line: the best passage (a prompt or answer when
    /// there is one); → shows every match.
    static let maxLines = 1
    private static let codeStrong = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .semibold)
    private static let snippetParagraph: NSParagraphStyle = {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        return p
    }()
    private static let monthDay: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMd")
        return f
    }()
    private static let fullDate: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    let tile = HitTileView()
    let titleLabel = NSTextField(labelWithString: "")
    let placeTag = PlaceTagView()
    let metaLabel = NSTextField(labelWithString: "")
    let returnKey = ReturnKeyView()
    let snippetView = SnippetView()
    private(set) var place: SearchPlace = .outside
    private(set) var snippetCount = 0
    var selected = false { didSet { if selected != oldValue { applySelection() } } }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 600, height: 44))
        wantsLayer = true
        titleLabel.font = Fonts.hitTitle
        titleLabel.lineBreakMode = .byTruncatingTail
        metaLabel.font = Fonts.hitMeta
        metaLabel.lineBreakMode = .byTruncatingTail
        returnKey.isHidden = true
        for v in [tile, titleLabel, placeTag, metaLabel, returnKey, snippetView] as [NSView] { addSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    /// Compatibility shim: "OPEN" / "CLOSED" / "" select the place tag.
    func configure(_ hit: SearchHit, badge text: String) {
        switch text.uppercased() {
        case "OPEN": configure(hit, place: .open)
        case "CLOSED": configure(hit, place: .closed)
        default: configure(hit, place: .outside)
        }
    }

    func configure(_ hit: SearchHit, place: SearchPlace, now: Date = Date()) {
        let r = Theme.ramp(.elevated)
        self.place = place
        tile.icon = hit.appIcon
        tile.symbol = GlyphCache.agentSymbol(hit.agent)
        tile.needsDisplay = true   // colors may have changed with the theme
        returnKey.needsDisplay = true
        tile.toolTip = hit.agent.displayName
        titleLabel.stringValue = hit.title.isEmpty ? "Untitled" : hit.title
        titleLabel.textColor = r.primary
        placeTag.place = place
        metaLabel.stringValue = Self.meta(hit, now: now)
        metaLabel.textColor = r.tertiary
        metaLabel.toolTip = Self.tooltip(hit)
        let lines = Self.lines(hit.snippets, limit: Self.maxLines)
        snippetView.lines = lines
        snippetView.isHidden = lines.isEmpty
        snippetCount = lines.count
        let tag = place == .outside ? "" : ", \(placeTag.text)"
        setAccessibilityLabel("\(titleLabel.stringValue)\(tag), \(metaLabel.stringValue)")
        setAccessibilityHelp(lines.map(\.string).joined(separator: "\n"))
        applySelection()
        needsLayout = true
    }

    private func applySelection() {
        returnKey.isHidden = !selected
        tile.emphasized = selected
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let w = bounds.width
        let titleH = ceil(titleLabel.intrinsicContentSize.height)
        let titleY: CGFloat = 8
        let mid = titleY + titleH / 2
        tile.frame = NSRect(x: 8, y: 8, width: 26, height: 26)
        // Text positions are alignment rects: labels draw with a small inset inside their frames.
        var right = w - 12
        if selected {
            let s = returnKey.intrinsicContentSize
            returnKey.frame = NSRect(x: right - s.width, y: (mid - s.height / 2).rounded(), width: s.width, height: s.height)
            right = returnKey.frame.minX
        }
        let tagW = placeTag.isHidden ? 0 : placeTag.preferredWidth
        let room = max(0, right - 12 - (tagW > 0 ? tagW + 6 : 0) - 42)
        let tw = min(ceil(titleLabel.intrinsicContentSize.width), room)
        titleLabel.frame = titleLabel.frame(forAlignmentRect: NSRect(x: 42, y: titleY, width: tw, height: titleH))
        placeTag.frame = NSRect(x: 42 + tw + 6, y: (mid - 7).rounded(), width: tagW, height: 14)
        // Info line under the title: when it ran, how often it matched, where.
        let mh = ceil(metaLabel.intrinsicContentSize.height)
        metaLabel.frame = metaLabel.frame(forAlignmentRect: NSRect(x: 42, y: 26, width: max(0, w - 42 - 12), height: mh))
        snippetView.frame = NSRect(x: 42 - SnippetView.inset, y: 42, width: max(0, w - 42 - 12 + SnippetView.inset),
                                   height: CGFloat(snippetCount) * Self.lineHeight)
    }

    // MARK: Text

    /// The info line: "Active 2d ago · Started 14 Oct · 18 matches · Documents/Code" (what tells
    /// sessions apart; → shows the matching messages themselves).
    static func meta(_ hit: SearchHit, now: Date = Date()) -> String {
        var parts: [String] = []
        if let u = hit.updated { parts.append("Active \(ago(u, now: now))") }
        if let c = hit.created, hit.updated.map({ $0.timeIntervalSince(c) > 3600 }) ?? true {
            parts.append("Started \(dayOrTime(c, now: now))")
        }
        if hit.matchCount > 0 { parts.append(hit.matchCount == 1 ? "1 match" : "\(hit.matchCount) matches") }
        let path = hit.server.map { "\($0) · " + (hit.cwd.isEmpty ? "~" : hit.cwd) } ?? RelativeTime.compactPath(hit.cwd, components: 2)
        if !path.isEmpty { parts.append(path) }
        return parts.joined(separator: " · ")
    }

    /// "now", "16m ago", "2d ago", past a week "on 14 Oct".
    static func ago(_ date: Date, now: Date = Date()) -> String {
        let w = when(date, now: now)
        if now.timeIntervalSince(date) > 7 * 86_400 { return "on \(w)" }
        return w == "now" ? "now" : "\(w) ago"
    }

    /// Today a time ("09:12"), else the day ("14 Oct").
    static func dayOrTime(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? timeOnly.string(from: date) : monthDay.string(from: date)
    }

    private static let timeOnly: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    static func when(_ date: Date, now: Date = Date()) -> String {
        now.timeIntervalSince(date) > 7 * 86_400 ? monthDay.string(from: date) : RelativeTime.short(since: date, now: now)
    }

    static func tooltip(_ hit: SearchHit) -> String {
        [hit.server.map { "\($0): " + (hit.cwd.isEmpty ? "~" : hit.cwd) } ?? RelativeTime.abbreviatePath(hit.cwd), hit.updated.map { fullDate.string(from: $0) } ?? ""].filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    /// One styled line per snippet. User prompts lead with an accent "›", commands with a tertiary "$"
    /// and set in mono; matches (FTS \u{1}…\u{2}) are semibold primary and tagged `.searchMatch`.
    static func lines(_ snippets: [SearchSnippet], limit: Int = .max) -> [NSAttributedString] {
        let t = Theme.tokens
        let r = t.ramp(.elevated)
        let para = snippetParagraph
        return snippets.prefix(limit).map { s in
            let code = s.role == "command"
            let base: [NSAttributedString.Key: Any] = [.font: code ? Fonts.hitCode : Fonts.hitSnippet,
                                                       .foregroundColor: r.secondary, .paragraphStyle: para]
            let strong: [NSAttributedString.Key: Any] = [.font: code ? codeStrong : Fonts.hitSnippetStrong,
                                                         .foregroundColor: r.primary, .paragraphStyle: para,
                                                         .searchMatch: true]
            let out = NSMutableAttributedString()
            switch s.role {
            case "user":
                out.append(NSAttributedString(string: "› ", attributes: [.font: Fonts.hitSnippetStrong,
                                                                        .foregroundColor: t.accent, .paragraphStyle: para]))
            case "command":
                out.append(NSAttributedString(string: "$ ", attributes: [.font: Fonts.hitCode,
                                                                        .foregroundColor: r.tertiary, .paragraphStyle: para]))
            default: break
            }
            SearchMarkup.append(s.text, to: out, base: base, strong: strong)
            return out
        }
    }

    /// All snippets as one string (lines joined by "\n"), styled as in the list.
    static func highlight(_ snippets: [SearchSnippet]) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for (i, line) in lines(snippets).enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n")) }
            out.append(line)
        }
        return out
    }
}

/// 26 pt agent tile: `sunken` (or `pressed` on the selected pill) with the monochrome agent glyph.
final class HitTileView: NSView {
    var icon: String? { didSet { if icon != oldValue { needsDisplay = true } } }
    var symbol = "terminal" { didSet { if symbol != oldValue { needsDisplay = true } } }
    var emphasized = false { didSet { if emphasized != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        layerContentsPlacement = .center
    }

    convenience init() { self.init(frame: NSRect(x: 0, y: 0, width: 26, height: 26)) }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.elevated)
        let scale = window?.backingScaleFactor ?? 2
        layer?.backgroundColor = (emphasized ? r.pressed : r.sunken).cgColor
        layer?.contentsScale = scale
        layer?.contentsGravity = .center
        let image = icon.flatMap { AppIcons.image($0, size: 16, tint: r.secondary) }
            ?? GlyphCache.image(symbol, size: 12, weight: .medium, colors: [r.secondary])
        layer?.contents = image?.layerContents(forContentsScale: scale)
    }
}

/// ↩ on the selected pill: an r4 `pressed` plate, one overlay step above the `selected` pill, so it reads
/// raised in dark and light alike (a KeyCap's `sunken` fill reads as a hole on the pill in dark).
final class ReturnKeyView: NSView {
    let label = NSTextField(labelWithString: KeyHint.format("\r", []))

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        label.font = Fonts.keycap
        label.alignment = .center
        label.setAccessibilityElement(false)
        addSubview(label)
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError() }

    var stringValue: String { label.stringValue }

    /// Same metrics as `KeyCap`: 5 pt sides, 2 pt top and bottom.
    override var intrinsicContentSize: NSSize {
        let s = label.intrinsicContentSize
        return NSSize(width: ceil(s.width) + 10, height: ceil(s.height) + 4)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.elevated)
        layer?.backgroundColor = r.pressed.cgColor
        label.textColor = r.secondary
    }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: 5, dy: 2)
    }
}

/// Open: a filled Ø6 dot + "open" in secondary. Closed: a hollow ring + "closed" in tertiary.
/// Not in Corral: hidden (green stays reserved for done).
final class PlaceTagView: NSView {
    private static let widths: [String: CGFloat] = Dictionary(uniqueKeysWithValues: ["open", "closed"].map {
        ($0, ceil(($0 as NSString).size(withAttributes: [.font: Fonts.monoSmall]).width))
    })
    let dot = CALayer()
    let label = NSTextField(labelWithString: "")
    var place: SearchPlace = .outside { didSet { refresh() } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        dot.actions = ["backgroundColor": NSNull(), "borderColor": NSNull(), "borderWidth": NSNull(), "frame": NSNull(),
                       "position": NSNull(), "bounds": NSNull()]
        dot.cornerRadius = 3
        layer?.addSublayer(dot)
        label.font = Fonts.monoSmall
        addSubview(label)
        refresh()
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var text: String { place == .open ? "open" : (place == .closed ? "closed" : "") }

    /// Dot 6 + gap 4 + label.
    var preferredWidth: CGFloat { place == .outside ? 0 : 10 + (Self.widths[text] ?? 30) }

    private func refresh() {
        isHidden = place == .outside
        label.stringValue = text
        needsDisplay = true
        needsLayout = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.elevated)
        Motion.quiet {
            if place == .open {
                dot.backgroundColor = r.secondary.cgColor
                dot.borderWidth = 0
            } else {
                dot.backgroundColor = nil
                dot.borderWidth = 1.25
                dot.borderColor = r.tertiary.cgColor
            }
        }
        label.textColor = place == .open ? r.secondary : r.tertiary
    }

    override func layout() {
        super.layout()
        Motion.quiet { dot.frame = CGRect(x: 0, y: ((bounds.height - 6) / 2).rounded(), width: 6, height: 6) }
        let h = ceil(label.intrinsicContentSize.height)
        label.frame = label.frame(forAlignmentRect: NSRect(x: 10, y: ((bounds.height - h) / 2).rounded(),
                                                           width: max(0, bounds.width - 10), height: h))
    }
}

/// Snippet lines, drawn directly: each line truncates at its tail, and matches get a rounded accent
/// wash (α 0.22 dark / 0.16 light) behind semibold primary text. Never yellow, never amber.
final class SnippetView: NSView {
    /// Leading room so a wash around a line's first character is not clipped.
    static let inset: CGFloat = 2
    private static let ellipsis = ceil(("…" as NSString).size(withAttributes: [.font: Fonts.hitSnippet]).width)

    var lines: [NSAttributedString] = [] { didSet { needsDisplay = true } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    convenience init() { self.init(frame: .zero) }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func isAccessibilityElement() -> Bool { false }

    /// Wash rects (in this view) for every match of every line, clamped to the visible part of the line.
    func matchRects() -> [NSRect] {
        let width = bounds.width - Self.inset
        var rects: [NSRect] = []
        for (i, line) in lines.enumerated() {
            let full = line.size().width
            let limit = full > width ? width - Self.ellipsis : width
            let y = CGFloat(i) * SearchHitCell.lineHeight
            line.enumerateAttribute(.searchMatch, in: NSRange(location: 0, length: line.length)) { value, range, _ in
                guard value != nil else { return }
                let x0 = line.attributedSubstring(from: NSRange(location: 0, length: range.location)).size().width
                guard x0 < limit else { return }
                let x1 = min(x0 + line.attributedSubstring(from: range).size().width, limit)
                rects.append(NSRect(x: Self.inset + x0 - 2, y: y + 1, width: x1 - x0 + 4, height: SearchHitCell.lineHeight - 1))
            }
        }
        return rects
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = Theme.tokens
        t.accent.withAlphaComponent(t.isChromeDark ? 0.22 : 0.16).setFill()
        for r in matchRects() { NSBezierPath(roundedRect: r, xRadius: 3.5, yRadius: 3.5).fill() }
        let width = bounds.width - Self.inset
        for (i, line) in lines.enumerated() {
            let rect = NSRect(x: Self.inset, y: CGFloat(i) * SearchHitCell.lineHeight, width: width,
                              height: SearchHitCell.lineHeight + 4)
            line.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }
}
