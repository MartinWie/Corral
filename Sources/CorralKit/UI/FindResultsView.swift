import AppKit
import CorralCore

/// Below the find bar in an agent session: the conversation's matching messages, newest on top. Agents on
/// the alternate screen keep their history out of the terminal, so the screen alone can't be searched.
/// Drawn like the bar: elevated card fill, strong hairline, float shadow.
final class FindResultsView: NSView {
    static let width: CGFloat = 440
    static let maxHeight: CGFloat = 360
    static let radius: CGFloat = 10

    private let scroll = NSScrollView()
    private let list = FlippedStack()
    private let footer = NSTextField(labelWithString: "")
    /// The footer collapses while it has nothing to say.
    private var footerGone: NSLayoutConstraint!
    private(set) var rows: [Row] = []
    private(set) var selected = -1
    /// A row clicked: its index.
    var onSelect: ((Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        translatesAutoresizingMaskIntoConstraints = false
        isHidden = true
        setAccessibilityRole(.list)
        setAccessibilityLabel("Matches in the conversation")

        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.documentView = list
        scroll.translatesAutoresizingMaskIntoConstraints = false
        footer.font = Fonts.findCount
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(footer)
        // Sized by its rows through constraints, never a forced layout (that runs the whole window's pass).
        let fit = scroll.heightAnchor.constraint(equalTo: list.heightAnchor)
        fit.priority = .defaultHigh - 1
        footerGone = footer.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            heightAnchor.constraint(lessThanOrEqualToConstant: Self.maxHeight),
            fit, footerGone,
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
        ])
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func themeChanged() { MainActor.assumeIsolated { applyTheme() } }

    func applyTheme() {
        appearance = Theme.tokens.cardAppearance
        footer.textColor = Theme.ramp(.card).tertiary
        rows.forEach { $0.applyTheme() }
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let l = layer else { return }
        let t = Theme.tokens
        l.backgroundColor = t.cardElevated.cgColor
        l.cornerRadius = Self.radius
        l.cornerCurve = .continuous
        l.masksToBounds = false
        l.borderWidth = 1
        l.borderColor = t.ramp(.card).hairlineStrong.cgColor
        l.shadowColor = NSColor.black.cgColor
        l.shadowOpacity = Float(t.isCardDark ? 0.30 : 0.12)
        l.shadowRadius = 10
        l.shadowOffset = CGSize(width: 0, height: -3)
    }

    /// `total`: all matches, of which `matches` are the newest. Empty: hidden.
    func show(_ matches: [SearchSnippet], total: Int) {
        rows.forEach { $0.removeFromSuperview() }
        rows = matches.enumerated().map { i, m in
            let row = Row(m)
            row.onClick = { [weak self] in self?.onSelect?(i) }
            return row
        }
        for row in rows {
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -12).isActive = true
        }
        footer.stringValue = total > matches.count ? "The newest \(matches.count) of \(total) messages" : ""
        footer.isHidden = footer.stringValue.isEmpty
        footerGone.isActive = footer.isHidden
        selected = -1
        isHidden = rows.isEmpty
        scroll.contentView.scroll(to: .zero)
    }

    func hide() { show([], total: 0) }

    func select(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        if rows.indices.contains(selected) { rows[selected].isSelected = false }
        selected = index
        rows[index].isSelected = true
        // Once laid out (rows just made have no frames yet).
        let row = rows[index]
        DispatchQueue.main.async { [weak row] in row.map { $0.scrollToVisible($0.bounds) } }
    }

    /// One message: who and when, then its text with the matches strong.
    final class Row: NSView {
        let snippet: SearchSnippet
        let meta = NSTextField(labelWithString: "")
        let text = NSTextField(wrappingLabelWithString: "")
        var onClick: (() -> Void)?
        var isSelected = false { didSet { needsDisplay = true } }

        init(_ snippet: SearchSnippet) {
            self.snippet = snippet
            super.init(frame: .zero)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
            translatesAutoresizingMaskIntoConstraints = false
            meta.font = Fonts.findCount
            text.maximumNumberOfLines = 4
            text.lineBreakMode = .byWordWrapping
            text.cell?.truncatesLastVisibleLine = true
            text.isSelectable = false
            for v in [meta, text] {
                v.translatesAutoresizingMaskIntoConstraints = false
                addSubview(v)
            }
            NSLayoutConstraint.activate([
                meta.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                meta.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                meta.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                text.topAnchor.constraint(equalTo: meta.bottomAnchor, constant: 2),
                text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
                text.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
                text.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            applyTheme()
        }

        required init?(coder: NSCoder) { fatalError() }

        override func accessibilityPerformPress() -> Bool {
            onClick?()
            return onClick != nil
        }

        static func who(_ role: String) -> String {
            switch role {
            case "user": return "You"
            case "assistant": return "Agent"
            case "command": return "Command"
            default: return "Output"
            }
        }

        func applyTheme() {
            meta.textColor = Theme.ramp(.card).tertiary
            meta.stringValue = ([Self.who(snippet.role)] + [snippet.date.map { SearchHitCell.when($0) }].compactMap { $0 })
                .joined(separator: " · ")
            // The list's single-line style, wrapped here.
            let line = NSMutableAttributedString(attributedString: SearchHitCell.lines([snippet]).first ?? NSAttributedString())
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byWordWrapping
            para.lineSpacing = 2
            line.addAttribute(.paragraphStyle, value: para, range: NSRange(location: 0, length: line.length))
            text.attributedStringValue = line
            setAccessibilityLabel("\(meta.stringValue): \(text.stringValue)")
            needsDisplay = true
        }

        override var wantsUpdateLayer: Bool { true }

        override func updateLayer() {
            let t = Theme.tokens
            layer?.cornerRadius = 6
            layer?.backgroundColor = isSelected ? t.accent.withAlphaComponent(t.isCardDark ? 0.22 : 0.14).cgColor : nil
        }

        override func mouseDown(with event: NSEvent) { onClick?() }
    }
}
