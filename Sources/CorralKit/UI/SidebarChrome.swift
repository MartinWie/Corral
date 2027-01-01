import AppKit
import CorralCore

private enum ChromeFonts {
    static let chip = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
    static let link = NSFont.systemFont(ofSize: 11, weight: .semibold)
}

/// Renders into a bitmap at `scale` (layer contents; never in configure paths).
private func renderImage(size: NSSize, scale: CGFloat, _ draw: (NSRect) -> Void) -> CGImage? {
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width * scale)),
                                     pixelsHigh: Int(ceil(size.height * scale)), bitsPerSample: 8, samplesPerPixel: 4,
                                     hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                     bitsPerPixel: 0) else { return nil }
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(NSRect(origin: .zero, size: size))
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage
}

// MARK: - State chips (the list's filter)

/// One chip: a glyph and how many; chosen ones (and All) by name.
final class StateChip: NSButton {
    /// nil: All.
    let listState: ListState?
    let glyph = NSView()
    let label = NSTextField(labelWithString: "")
    private(set) var count = 0
    private(set) var isOn = false
    private var hovered = false
    private var tracking: NSTrackingArea?
    private static let height: CGFloat = 22, pad: CGFloat = 7, glyphSize: CGFloat = 10, gap: CGFloat = 3

    init(_ state: ListState?) {
        listState = state
        super.init(frame: NSRect(x: 0, y: 0, width: 36, height: Self.height))
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
        wantsLayer = true
        layer?.cornerRadius = Self.height / 2
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        glyph.wantsLayer = true
        glyph.layer?.contentsGravity = .center
        glyph.layer?.actions = SidebarFX.quietActions
        label.wantsLayer = true
        addSubview(glyph)
        addSubview(label)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var showsGlyph: Bool { listState != nil && !isOn }

    private var textWidth: CGFloat { ceil(label.attributedStringValue.size().width) }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(Self.pad * 2 + (showsGlyph ? Self.glyphSize + Self.gap : 0) + textWidth), height: Self.height)
    }

    override func layout() {
        super.layout()
        // A text field insets its text by 2 pt on each side.
        let size = NSSize(width: textWidth + 4, height: label.intrinsicContentSize.height)
        glyph.frame = NSRect(x: Self.pad, y: (bounds.height - Self.glyphSize) / 2, width: Self.glyphSize, height: Self.glyphSize)
        label.frame = NSRect(x: Self.pad - 2 + (showsGlyph ? Self.glyphSize + Self.gap : 0), y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height)
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) && !isHidden ? self : nil }

    func update(count n: Int, on: Bool, animated: Bool) {
        let before = count
        guard n != count || on != isOn || label.stringValue.isEmpty else { return }
        (count, isOn) = (n, on)
        applyTheme()
        let name = listState?.title ?? "All"
        toolTip = name
        setAccessibilityLabel("\(name), \(n)")
        setAccessibilityValue(on ? "Chosen" : "")
        guard animated, n != before, SidebarFX.canAnimate(self) else { return }
        if let l = label.layer { SidebarFX.push(l, up: n > before) }
        if listState == .needsYou, n > before, Motion.full, let g = glyph.layer { SidebarFX.bump(g, peak: 1.3) }
    }

    func applyTheme() {
        let r = Theme.ramp(.chrome), tint = Self.color(listState), strong = isOn || calls
        let text = NSMutableAttributedString()
        if isOn || listState == nil {
            text.append(NSAttributedString(string: (listState?.title ?? "All") + " ", attributes: [.font: Fonts.chip, .foregroundColor: strong ? tint : r.secondary]))
        }
        text.append(NSAttributedString(string: "\(count)", attributes: [.font: Fonts.chip, .foregroundColor: strong ? tint : r.tertiary]))
        label.attributedStringValue = text
        let scale = window?.backingScaleFactor ?? 2
        Motion.quiet {
            glyph.isHidden = !showsGlyph
            glyph.layer?.contents = listState.flatMap { Self.glyphImage($0, color: tint, scale: scale) }
            glyph.layer?.contentsScale = scale
        }
        invalidateIntrinsicContentSize()
        needsLayout = true
        needsDisplay = true
    }

    /// Something waits for the user: in its color also while not chosen.
    private var calls: Bool { listState == .needsYou && count > 0 }

    static func color(_ s: ListState?) -> NSColor {
        let t = Theme.tokens
        return switch s {
        case nil: Theme.ramp(.chrome).primary
        case .needsYou: t.status.needsInput.text
        case .working: t.status.working.text
        case .done: t.status.done.text
        case .error: t.status.error.text
        case .idle: Theme.ramp(.chrome).tertiary
        }
    }

    private static var glyphs: [String: CGImage] = [:]

    /// Cached 9 pt glyphs; the working arc is drawn (ring track + 110° arc), the rest are filled symbols
    /// in palette mode [inner mark, shape] so the ?, ✓ and ! read as cut-outs in the bar color.
    static func glyphImage(_ s: ListState, color: NSColor, scale: CGFloat) -> CGImage? {
        let ink = Theme.tokens.chrome
        let key = "\(s.rawValue)-\(RGB(color).hex)-\(RGB(ink).hex)-\(scale)"
        if let hit = glyphs[key] { return hit }
        func symbol(_ name: String, _ colors: [NSColor]) -> CGImage? {
            GlyphCache.cgImage(name, size: 9, weight: .semibold, colors: colors, scale: scale)
        }
        let img: CGImage? = switch s {
        case .working:
            renderImage(size: NSSize(width: 9, height: 9), scale: scale) { r in
                let ring = NSBezierPath(ovalIn: r.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 1.5
                color.withAlphaComponent(0.3).setStroke()
                ring.stroke()
                let arc = NSBezierPath()
                arc.appendArc(withCenter: NSPoint(x: r.midX, y: r.midY), radius: r.width / 2 - 1, startAngle: 90, endAngle: -20,
                              clockwise: true)
                arc.lineWidth = 1.5
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }
        case .needsYou: symbol("questionmark.bubble.fill", [ink, color])
        case .done: symbol("checkmark.circle.fill", [ink, color])
        case .error: symbol("exclamationmark.triangle.fill", [ink, color])
        case .idle: symbol("moon.zzz.fill", [color, color])
        }
        if glyphs.count > 64 { glyphs.removeAll() }
        glyphs[key] = img
        return img
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.chrome), tint = Self.color(listState)
        let rest = isOn ? tint.withAlphaComponent(0.18) : (calls ? tint.withAlphaComponent(0.1) : r.hover)
        layer?.backgroundColor = (isHighlighted || (hovered && !isOn) ? r.pressed : rest).cgColor
        layer?.borderWidth = isOn || calls ? 1 : 0
        layer?.borderColor = tint.withAlphaComponent(0.45).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
}

/// Above the list: All, then the states with sessions in them. A click adds or takes one away. A narrow sidebar drops the
/// quiet ones from the end, never a chosen one.
final class SidebarFilterBar: NSView {
    static let height: CGFloat = 30
    let all = StateChip(nil)
    let chips = ListState.allCases.map { StateChip($0) }
    var onChange: ((Set<ListState>) -> Void)?
    private(set) var chosen: Set<ListState> = []
    private let stack = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        stack.orientation = .horizontal
        stack.spacing = 4
        stack.alignment = .centerY
        stack.distribution = .gravityAreas
        stack.setClippingResistancePriority(.defaultLow, for: .horizontal)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        stack.translatesAutoresizingMaskIntoConstraints = false
        for c in [all] + chips {
            c.target = self
            c.action = #selector(clicked(_:))
            stack.addView(c, in: .leading)
        }
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Show sessions by state")
    }

    required init?(coder: NSCoder) { fatalError() }

    func chip(_ s: ListState) -> StateChip { chips.first { $0.listState == s }! }

    func update(_ counts: [ListState: Int], chosen: Set<ListState>, animated: Bool) {
        self.chosen = chosen
        all.update(count: counts.values.reduce(0, +), on: chosen.isEmpty, animated: animated)
        for (i, c) in chips.enumerated() {
            guard let s = c.listState else { continue }
            let n = counts[s, default: 0], on = chosen.contains(s)
            c.update(count: n, on: on, animated: animated)
            // Also hides it: `isHidden` set by hand would come back with the next priority.
            let priority: NSStackView.VisibilityPriority = on ? .mustHold : (n == 0 ? .notVisible : .init(900 - Float(i) * 100))
            if stack.visibilityPriority(for: c) != priority { stack.setVisibilityPriority(priority, for: c) }
        }
    }

    func applyTheme() { ([all] + chips).forEach { $0.applyTheme() } }

    @objc func clicked(_ sender: StateChip) { onChange?(sender.listState.map { chosen.symmetricDifference([$0]) } ?? []) }
}

// MARK: - Bottom bar

/// 32 pt bar under the list: shortcuts on the left, applications and New Folder right.
final class SidebarBottomBar: NSView {
    let newFolderButton = GhostButton(symbol: "folder.badge.plus", size: 13, frame: NSRect(x: 0, y: 0, width: 24, height: 24),
                                      target: nil, action: #selector(MainWindowController.newFolder(_:)))
    /// The applications menu (Settings › Applications).
    let appsButton = GhostButton(symbol: "square.grid.2x2", size: 12, frame: NSRect(x: 0, y: 0, width: 24, height: 24),
                                 target: nil, action: #selector(MainWindowController.showApplicationsMenu(_:)))
    /// Opens the keyboard-shortcuts sheet (also ⌘/).
    let shortcutsButton = GhostButton(symbol: "keyboard", size: 12, frame: NSRect(x: 0, y: 0, width: 22, height: 22),
                                      target: nil, action: #selector(MainWindowController.showShortcuts(_:)))
    private let hairline = SidebarFX.ownedLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(hairline)
        newFolderButton.setAccessibilityLabel("New Folder")
        appsButton.setAccessibilityLabel("Applications")
        appsButton.toolTip = "Applications"
        appsButton.refusesFirstResponder = true
        shortcutsButton.setAccessibilityLabel("Keyboard Shortcuts")
        refreshTooltips()
        for v in [shortcutsButton, newFolderButton, appsButton] { addSubview(v) }
        NSLayoutConstraint.activate([
            shortcutsButton.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            shortcutsButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            appsButton.trailingAnchor.constraint(equalTo: newFolderButton.leadingAnchor, constant: -2),
            appsButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            newFolderButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            newFolderButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Tooltips name the menu's current shortcuts.
    func refreshTooltips() {
        newFolderButton.toolTip = KeyHint.string(for: #selector(MainWindowController.newFolder(_:))).map { "New Folder (\($0))" }
            ?? "New Folder"
        shortcutsButton.toolTip = KeyHint.string(for: #selector(MainWindowController.showShortcuts(_:)))
            .map { "Keyboard Shortcuts (\($0))" } ?? "Keyboard Shortcuts"
    }

    func applyTheme() { needsDisplay = true }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { Motion.quiet { hairline.backgroundColor = Theme.ramp(.chrome).hairline.cgColor } }

    override func layout() {
        super.layout()
        let flipped = layer?.contentsAreFlipped() ?? isFlipped
        Motion.quiet { hairline.frame = CGRect(x: 0, y: flipped ? 0 : bounds.height - 1, width: bounds.width, height: 1) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }
}

// MARK: - Attention edge chip (§3.10)

/// Amber capsule at the top or bottom scroll edge: "↑ 2 waiting". Click scrolls to the nearest one.
final class AttentionEdgeChip: NSView {
    enum Direction { case up, down }

    let direction: Direction
    let label = NSTextField(labelWithString: "")
    private let plate = SidebarFX.ownedLayer()
    private(set) var count = 0
    private var generation = 0
    private(set) var hiding = false
    var onClick: (() -> Void)?
    /// The list under the chip: wheel events over the chip scroll it instead of stalling.
    weak var scrollTarget: NSScrollView?
    private(set) var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }
    private(set) var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }
    private var tracking: NSTrackingArea?

    init(direction: Direction) {
        self.direction = direction
        super.init(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        wantsLayer = true
        plate.zPosition = -1
        plate.cornerCurve = .continuous
        plate.shadowColor = NSColor.black.cgColor
        plate.shadowRadius = 10
        layer?.addSublayer(plate)
        label.font = ChromeFonts.chip
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isHidden = true
        setAccessibilityRole(.button)
        toolTip = direction == .up ? "Scroll up to the next session waiting for input"
            : "Scroll down to the next session waiting for input"
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { needsDisplay = true } }

    var isShown: Bool { !isHidden && !hiding }

    static func text(_ n: Int, _ d: Direction) -> String { "\(d == .up ? "↑" : "↓") \(n) waiting" }

    func update(count n: Int, animated: Bool) {
        let old = count
        count = n
        let anim = animated && SidebarFX.canAnimate(self)
        if n > 0 {
            let text = Self.text(n, direction)
            if label.stringValue != text { label.stringValue = text }
            setAccessibilityLabel("\(n) waiting \(direction == .up ? "above" : "below")")
            if !isShown {
                show(animated: anim)
            } else if anim, n != old, let l = label.layer {
                SidebarFX.push(l, up: n > old)
            }
        } else if isShown {
            hide(animated: anim)
        }
    }

    private func show(animated: Bool) {
        generation += 1
        hiding = false
        layer?.removeAnimation(forKey: "sidebar.chip.out")
        isHidden = false
        guard animated, let layer else { return }
        layer.add(Motion.basic("opacity", from: 0, to: 1, duration: Motion.fast, timing: Motion.out), forKey: "sidebar.chip.in")
        if Motion.full {
            // Slides in from beyond its edge: up from below for ↓, down from above for ↑.
            let towardsTop = (direction == .up) != layer.contentsAreFlipped()
            layer.add(Motion.spring("transform.translation.y", from: towardsTop ? 6 : -6, to: 0), forKey: "sidebar.chip.move")
        }
    }

    private func hide(animated: Bool) {
        guard animated, let layer else {
            isHidden = true
            hiding = false
            return
        }
        hiding = true
        let generation = self.generation
        let fade = Motion.basic("opacity", from: layer.presentation()?.opacity ?? 1, to: 0, duration: Motion.fast, timing: Motion.exit)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation, self.hiding else { return }
                self.isHidden = true
                self.hiding = false
                self.layer?.removeAnimation(forKey: "sidebar.chip.out")
            }
        }
        layer.add(fade, forKey: "sidebar.chip.out")
        CATransaction.commit()
    }

    private func inside(_ event: NSEvent) -> Bool { bounds.contains(convert(event.locationInWindow, from: nil)) }

    /// Button semantics: press darkens, release inside fires, dragging out cancels.
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseDragged(with event: NSEvent) { pressed = inside(event) }

    override func mouseUp(with event: NSEvent) {
        let fire = pressed && inside(event)
        pressed = false
        if fire { onClick?() }
    }

    override func scrollWheel(with event: NSEvent) {
        if let scrollTarget { scrollTarget.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override var isHidden: Bool {
        didSet { if isHidden { hovered = false; pressed = false } }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }

    override var wantsUpdateLayer: Bool { true }

    /// Amber at rest; hover lifts it a step (OKLab L), press sinks it toward the ink.
    static func plateColor(_ t: ThemeTokens = Theme.tokens, hovered: Bool, pressed: Bool) -> NSColor {
        let amber = RGB(t.status.needsInput.fill)
        if pressed { return ColorMath.mix(amber, RGB(t.status.needsInput.onFill), 0.16).clamped.color }
        if hovered { return ColorMath.withLightness(amber, ColorMath.lightness(amber) + 0.035).clamped.color }
        return t.status.needsInput.fill
    }

    override func updateLayer() {
        let t = Theme.tokens
        Motion.quiet {
            plate.backgroundColor = Self.plateColor(t, hovered: hovered, pressed: pressed).cgColor
            plate.shadowOpacity = t.isChromeDark ? 0.30 : 0.12
        }
        label.textColor = t.status.needsInput.onFill
    }

    /// The plate's current fill (tests).
    var plateFill: CGColor? { plate.backgroundColor }

    override func layout() {
        super.layout()
        let flipped = layer?.contentsAreFlipped() ?? isFlipped
        Motion.quiet {
            plate.frame = bounds
            plate.cornerRadius = bounds.height / 2
            plate.shadowOffset = CGSize(width: 0, height: flipped ? 3 : -3)
            plate.shadowPath = CGPath(roundedRect: bounds, cornerWidth: bounds.height / 2, cornerHeight: bounds.height / 2,
                                      transform: nil)
        }
    }
}

// MARK: - Integrations banner (§3.12)

/// Borderless accent link with an underline on hover.
final class LinkButton: NSButton {
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, action: Selector?) {
        super.init(frame: .zero)
        self.title = title
        self.action = action
        target = nil
        isBordered = false
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        var attrs: [NSAttributedString.Key: Any] = [.font: ChromeFonts.link, .foregroundColor: Theme.tokens.accent]
        if hovered { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        attributedTitle = NSAttributedString(string: title, attributes: attrs)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovered = false; refresh() }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}

/// Sunken card above the bar while agent hooks are missing.
final class IntegrationsCard: NSView {
    let icon = GlyphView(frame: NSRect(x: 0, y: 0, width: 14, height: 14))
    let label = NSTextField(wrappingLabelWithString: "")
    let button = LinkButton(title: "Install Integrations…", action: #selector(AppDelegate.installIntegrations(_:)))
    private(set) var missing: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        icon.symbol = "puzzlepiece.extension"
        icon.size = 12
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.font = Fonts.caption
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        for v in [icon, label, button] as [NSView] { addSubview(v) }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            icon.widthAnchor.constraint(equalToConstant: 14),
            icon.heightAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            button.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            button.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 4),
            button.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { applyTheme() } }

    func update(missing names: [String]) {
        missing = names
        let text = "Exact agent status needs hooks for \(names.joined(separator: ", "))."
        if label.stringValue != text { label.stringValue = text }
    }

    func applyTheme() {
        let t = Theme.tokens
        icon.color = t.accent
        label.textColor = t.ramp(.chrome).secondary
        button.refresh()
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.chrome)
        layer?.backgroundColor = r.sunken.cgColor
        layer?.borderColor = r.hairline.cgColor
    }

    override func layout() {
        super.layout()
        // Wrapping labels need their width before they can report a height.
        let w = label.frame.width
        if w > 0, abs(label.preferredMaxLayoutWidth - w) > 0.5 {
            label.preferredMaxLayoutWidth = w
            needsLayout = true
        }
    }
}
