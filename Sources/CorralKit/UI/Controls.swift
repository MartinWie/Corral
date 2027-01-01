import AppKit

/// Borderless icon button: tertiary symbol, primary + hover fill on hover, pressed fill when down.
final class GhostButton: NSButton {
    var surface: Surface = .chrome { didSet { refreshImage() } }
    var symbol: String { didSet { refreshImage() } }
    var symbolSize: CGFloat { didSet { refreshImage() } }
    var symbolWeight: NSFont.Weight = .medium { didSet { refreshImage() } }
    private(set) var hovered = false
    private var tracking: NSTrackingArea?

    init(symbol: String, size: CGFloat = 13, frame: NSRect = NSRect(x: 0, y: 0, width: 24, height: 24),
         target: AnyObject? = nil, action: Selector? = nil) {
        self.symbol = symbol
        self.symbolSize = size
        super.init(frame: frame)
        isBordered = false
        bezelStyle = .regularSquare
        title = ""
        imagePosition = .imageOnly
        self.target = target
        self.action = action
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: frame.width).isActive = true
        heightAnchor.constraint(equalToConstant: frame.height).isActive = true
        refreshImage()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    /// Takes an entry out of a list in Settings.
    static func remove(_ target: AnyObject, _ action: Selector) -> GhostButton {
        let b = GhostButton(symbol: "minus.circle", size: 12, frame: NSRect(x: 0, y: 0, width: 20, height: 20), target: target, action: action)
        b.surface = .card
        b.toolTip = "Remove"
        return b
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { refreshImage() } }

    override var wantsUpdateLayer: Bool { true }

    override var isEnabled: Bool { didSet { refreshImage() } }

    private func refreshImage() {
        let r = Theme.ramp(surface)
        let color = !isEnabled ? r.quaternary : (hovered ? r.primary : r.tertiary)
        image = GlyphCache.image(symbol, size: symbolSize, weight: symbolWeight, colors: [color])
        needsDisplay = true
    }

    override func updateLayer() {
        let r = Theme.ramp(surface)
        let fill: NSColor? = !isEnabled ? nil : (isHighlighted ? r.pressed : (hovered ? r.hover : nil))
        layer?.backgroundColor = fill?.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    func setHovered(_ h: Bool) {
        guard hovered != h else { return }
        hovered = h
        refreshImage()
    }
}

/// Primary call to action: accent fill, rounded 7.
final class ProminentButton: NSButton {
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, target: AnyObject? = nil, action: Selector? = nil) {
        super.init(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 30).isActive = true
        refreshTitle()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    override var title: String { didSet { refreshTitle() } }

    @objc private func themeChanged() { MainActor.assumeIsolated { refreshTitle() } }

    private func refreshTitle() {
        let t = Theme.tokens
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: t.onAccent,
        ])
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let s = attributedTitle.size()
        return NSSize(width: ceil(s.width) + 28, height: 30)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let t = Theme.tokens
        var c = RGB(t.accent)
        if isHighlighted {
            c = ColorMath.mix(c, t.isChromeDark ? RGB(0, 0, 0) : RGB(1, 1, 1), 0.10)
        } else if hovered {
            c = ColorMath.mix(c, t.isChromeDark ? RGB(1, 1, 1) : RGB(0, 0, 0), t.isChromeDark ? 0.08 : 0.06)
        }
        layer?.backgroundColor = c.color.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
}

/// Keyboard shortcut chip, e.g. ⌘K.
final class KeyCap: NSView {
    private let label = NSTextField(labelWithString: "")
    let edge = CALayer()
    private let edgeInset: CGFloat
    var surface: Surface = .chrome { didSet { needsDisplay = true } }
    /// Set by a tile, whose own fill is the keycap's usual one.
    private(set) var colors: (plate: NSColor, edge: NSColor)?

    /// Kept natively so per-row change checks don't read back (and compare) a bridged string.
    var stringValue: String = "" {
        didSet {
            guard stringValue != oldValue else { return }
            label.stringValue = stringValue
            isHidden = stringValue.isEmpty
        }
    }

    init(_ text: String = "", surface: Surface = .chrome, edgeInset: CGFloat = 0) {
        self.surface = surface
        self.edgeInset = edgeInset
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        layer?.cornerCurve = .continuous
        edge.actions = ["backgroundColor": NSNull(), "frame": NSNull(), "position": NSNull(), "bounds": NSNull()]
        layer?.addSublayer(edge)
        label.font = Fonts.keycap
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -5),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),
        ])
        label.stringValue = text
        isHidden = text.isEmpty
        stringValue = text
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { needsDisplay = true } }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(surface)
        layer?.backgroundColor = (colors?.plate ?? r.sunken).cgColor
        edge.backgroundColor = (colors?.edge ?? r.hairline).cgColor
        label.textColor = r.secondary
    }

    override func layout() {
        super.layout()
        Motion.quiet { edge.frame = CGRect(x: edgeInset, y: 0, width: max(0, bounds.width - 2 * edgeInset), height: 1) }
    }

    /// Crossfades with the tile's hover and press.
    func setColors(plate: NSColor, edge edgeColor: NSColor, animated: Bool, duration: Double) {
        guard colors.map({ $0 != (plate, edgeColor) }) ?? true else { return }
        if animated, let l = layer {
            for (layer, color) in [(l, plate), (edge, edgeColor)] {
                layer.add(Motion.basic("backgroundColor", from: (layer.presentation() ?? layer).backgroundColor, to: color.cgColor, duration: duration), forKey: "cap.color")
            }
        }
        colors = (plate, edgeColor)
        Motion.quiet {
            layer?.backgroundColor = plate.cgColor
            edge.backgroundColor = edgeColor.cgColor
        }
    }
}

/// Capsule count badge (amber by default) with an optional pulsing halo.
final class BadgeView: NSView {
    let halo = CALayer()
    let plate = CALayer()
    let text = CATextLayer()
    var fill: NSColor = .systemOrange { didSet { needsDisplay = true } }
    var textColor: NSColor = .black { didSet { needsDisplay = true } }

    var stringValue: String {
        get { (text.string as? String) ?? "" }
        set {
            Motion.quiet { text.string = newValue }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for l in [halo, plate, text] {
            l.actions = ["position": NSNull(), "bounds": NSNull(), "frame": NSNull(), "contents": NSNull(),
                         "backgroundColor": NSNull(), "foregroundColor": NSNull(), "string": NSNull(), "opacity": NSNull()]
            layer?.addSublayer(l)
        }
        halo.opacity = 0
        text.font = Fonts.badge
        text.fontSize = 10
        text.alignmentMode = .center
        text.contentsScale = 2
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        let w = (stringValue as NSString).size(withAttributes: [.font: Fonts.badge]).width
        return NSSize(width: max(16, ceil(w) + 10), height: 16)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        plate.backgroundColor = fill.cgColor
        halo.backgroundColor = fill.withAlphaComponent(0.4).cgColor
        text.foregroundColor = textColor.cgColor
    }

    override func layout() {
        super.layout()
        Motion.quiet {
            plate.frame = bounds
            plate.cornerRadius = bounds.height / 2
            halo.frame = bounds
            halo.cornerRadius = bounds.height / 2
            let h = Fonts.badge.ascender - Fonts.badge.descender
            text.frame = CGRect(x: 0, y: (bounds.height - h) / 2 - 0.5, width: bounds.width, height: h)
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        text.contentsScale = window?.backingScaleFactor ?? 2
    }
}

/// Small layer-backed symbol view (no NSImageView overhead).
final class GlyphView: NSView {
    var symbol: String = "sparkle" { didSet { if oldValue != symbol { needsDisplay = true } } }
    var size: CGFloat = 11 { didSet { needsDisplay = true } }
    var color: NSColor = .secondaryLabelColor { didSet { needsDisplay = true } }
    var weight: NSFont.Weight = .medium

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.contentsGravity = .resizeAspect
        layer?.actions = ["contents": NSNull()]
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    /// Drawn instead of `symbol` (an application's icon), in its own colors.
    var image: NSImage? { didSet { if oldValue !== image { needsDisplay = true } } }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        if let image {
            var cg: CGImage?
            effectiveAppearance.performAsCurrentDrawingAppearance {
                var rect = NSRect(origin: .zero, size: image.size)
                cg = image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform(scale: scale)])
            }
            layer?.contents = cg
            layer?.contentsScale = scale
            return
        }
        layer?.contents = GlyphCache.cgImage(symbol, size: size, weight: weight, colors: [color], scale: scale)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if image != nil { needsDisplay = true }
    }
}

/// Gradient overlay at a scroll edge (chrome → clear); never intercepts clicks.
final class EdgeFadeView: NSView {
    let gradient = CAGradientLayer()
    let top: Bool

    init(top: Bool) {
        self.top = top
        super.init(frame: .zero)
        wantsLayer = true
        gradient.actions = ["colors": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(gradient)
        translatesAutoresizingMaskIntoConstraints = false
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func refresh() {
        let c = Theme.tokens.chrome
        gradient.colors = [c.cgColor, c.withAlphaComponent(0).cgColor]
        // CA's y axis points up in a non-flipped view.
        gradient.startPoint = CGPoint(x: 0.5, y: top ? 1 : 0)
        gradient.endPoint = CGPoint(x: 0.5, y: top ? 0 : 1)
    }

    override func layout() {
        super.layout()
        Motion.quiet { gradient.frame = bounds }
    }
}

/// Text button on a card or the chrome: a soft fill instead of a bezel, brighter on hover and press, drawn the
/// same whether or not its window is key. `prominent`: the one main action (accent); `destructive`: the one that
/// removes something.
final class QuietButton: NSButton {
    enum Kind { case plain, prominent, destructive }
    var kind: Kind { didSet { refresh() } }
    var surface: Surface = .card { didSet { refresh() } }
    private var hovered = false
    private var tracking: NSTrackingArea?

    init(title: String, kind: Kind = .plain, target: AnyObject? = nil, action: Selector? = nil) {
        self.kind = kind
        super.init(frame: NSRect(x: 0, y: 0, width: 60, height: 24))
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        bezelStyle = .regularSquare
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        refresh()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    func wire(_ target: AnyObject, _ action: Selector) {
        self.target = target
        self.action = action
    }

    override var title: String { didSet { refresh() } }
    override var isEnabled: Bool { didSet { refresh() } }
    override var isHighlighted: Bool { didSet { needsDisplay = true } }

    @objc private func themeChanged() { MainActor.assumeIsolated { refresh() } }

    private func refresh() {
        let t = Theme.tokens
        let text: NSColor = switch kind {
        case .plain: Theme.ramp(surface).primary.withAlphaComponent(0.88)
        case .prominent: t.onAccent
        case .destructive: t.status.error.text
        }
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: text.withAlphaComponent(text.alphaComponent * (isEnabled ? 1 : 0.45)),
        ])
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let s = attributedTitle.size()
        return NSSize(width: ceil(s.width) + 22, height: 24)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let t = Theme.tokens
        let r = Theme.ramp(surface)
        let lift = !isEnabled ? 0.0 : isHighlighted ? 2 : hovered ? 1 : 0
        let fill: RGB = switch kind {
        case .plain: ColorMath.mix(RGB(r.surface), RGB(r.primary), 0.10 + 0.05 * lift)
        case .prominent: ColorMath.mix(RGB(t.accent), t.isChromeDark ? RGB(1, 1, 1) : RGB(0, 0, 0), 0.07 * lift)
        case .destructive: ColorMath.mix(RGB(r.surface), RGB(t.status.error.text), 0.12 + 0.06 * lift)
        }
        layer?.backgroundColor = fill.color.withAlphaComponent(isEnabled ? 1 : 0.5).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking, .activeInActiveApp)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovered = false
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
}

/// Tabs in one rounded track, the chosen one raised; an optional dot before a title (a server's link).
/// Drawn from the theme, so it matches the cards in light and dark.
final class PillTabs: NSView {
    struct Item: Equatable {
        var title: String
        /// A dot's color, nil: none.
        var dot: NSColor?
    }

    var items: [Item] = [] { didSet { if items != oldValue { rebuild() } } }
    var selected = 0 { didSet { guard selected != oldValue else { return }; buttons.enumerated().forEach { $0.element.isOn = $0.offset == selected } } }
    var onSelect: (Int) -> Void = { _ in }
    var surface: Surface = .card { didSet { refresh() } }
    private let stack = NSStackView()
    private(set) var buttons: [Tab] = []
    private let size: CGFloat

    init(small: Bool = false) {
        size = small ? 11 : 12
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = small ? 9 : 7
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        stack.spacing = small ? 4 : 2
        stack.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        setContentHuggingPriority(.required, for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.radioGroup)
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { refresh() } }

    private func rebuild() {
        buttons.forEach { $0.removeFromSuperview() }
        buttons = items.enumerated().map { i, item in
            let b = Tab(item: item, size: size, radius: (layer?.cornerRadius ?? 7) - 2)
            b.target = self
            b.action = #selector(clicked(_:))
            b.tag = i
            b.isOn = i == selected
            b.surface = surface
            stack.addArrangedSubview(b)
            return b
        }
        refresh()
    }

    @objc private func clicked(_ sender: Tab) {
        guard sender.tag != selected else { return }
        selected = sender.tag
        onSelect(sender.tag)
    }

    private func refresh() {
        let r = Theme.ramp(surface)
        layer?.backgroundColor = ColorMath.mix(RGB(r.surface), RGB(r.primary), 0.07).color.cgColor
        buttons.forEach { $0.surface = surface }
    }

    final class Tab: NSButton {
        let item: Item
        let size: CGFloat
        var isOn = false { didSet { refresh() } }
        var surface: Surface = .card { didSet { refresh() } }
        private var hovered = false
        private var tracking: NSTrackingArea?

        init(item: Item, size: CGFloat, radius: CGFloat) {
            self.item = item
            self.size = size
            super.init(frame: .zero)
            isBordered = false
            bezelStyle = .regularSquare
            wantsLayer = true
            layer?.cornerRadius = radius
            layer?.cornerCurve = .continuous
            setButtonType(.momentaryChange)
            setAccessibilityRole(.radioButton)
            setAccessibilityLabel(item.title)
            refresh()
        }

        required init?(coder: NSCoder) { fatalError() }

        override func accessibilityValue() -> Any? { isOn ? 1 : 0 }

        private func refresh() {
            let r = Theme.ramp(surface)
            let text = NSMutableAttributedString()
            if let dot = item.dot {
                text.append(NSAttributedString(string: "● ", attributes: [.font: NSFont.systemFont(ofSize: size - 4), .foregroundColor: dot,
                                                                         .baselineOffset: 1]))
            }
            text.append(NSAttributedString(string: item.title, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: isOn ? .semibold : .regular),
                .foregroundColor: isOn ? r.primary : r.secondary,
            ]))
            attributedTitle = text
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }

        override var intrinsicContentSize: NSSize {
            let s = attributedTitle.size()
            return NSSize(width: ceil(s.width) + (size < 12 ? 18 : 24), height: size < 12 ? 18 : 22)
        }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            let r = Theme.ramp(surface)
            let mix = isOn ? 0.17 : hovered ? 0.06 : 0
            layer?.backgroundColor = mix == 0 ? NSColor.clear.cgColor : ColorMath.mix(RGB(r.surface), RGB(r.primary), mix).color.cgColor
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            tracking = trackHover(tracking, .activeInActiveApp)
        }

        override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    }
}
