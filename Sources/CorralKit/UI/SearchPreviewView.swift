import AppKit
import CorralCore

/// → on a search result: the session at a glance, in place of the result list. Title and where it
/// lives, a few numbers (when it started and ran last, how many prompts), then what can be done with
/// it as a list: ↑↓ choose, ↩ runs, ⌘1… continue in another agent, ← or esc goes back.
final class SearchPreviewView: NSView {
    let scroll = NSScrollView()
    private let content = FlippedStack()
    let backButton = NSButton()
    let titleLabel = NSTextField(wrappingLabelWithString: "")
    let placeTag = PlaceTagView()
    /// "Claude Code · ~/Documents/Code".
    let contextLabel = NSTextField(labelWithString: "")
    let actionsHeader = NSTextField(labelWithString: "")
    /// "Session <id>", selectable (copy by hand).
    let idLabel = NSTextField(labelWithString: "")
    private(set) var factRows: [(String, String)] = []
    private(set) var stats: [StatTile] = []
    private(set) var items: [Item] = []
    private(set) var rows: [ActionRow] = []
    private(set) var selection = 0
    private(set) var hitKey: String?
    private var tagWidth: NSLayoutConstraint!
    var onAction: ((Action) -> Void)?
    var onBack: (() -> Void)?
    /// The chosen action changed (the footer names it).
    var onSelect: (() -> Void)?

    /// An agent to continue in, and where: a saved server, or nil for this Mac.
    struct Continuation: Equatable {
        var agent: AgentKind
        var host: UUID?
    }

    enum Action: Equatable {
        case open
        case continueIn(Continuation)
        case newTerminal
        case reveal
        case copyId
    }

    struct Item: Equatable {
        let action: Action
        let title: String
        let detail: String?
        let symbol: String
        /// "⌘1"… for the agents to continue in.
        let key: String?
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 6
        content.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 14, right: 12)
        content.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = content
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            // Pinned on three sides (not just its width): an ambiguous document view keeps AppKit
            // re-laying out the panel, and a window fade's completion never fires.
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        backButton.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Back")?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
        backButton.isBordered = false
        backButton.imagePosition = .imageOnly
        backButton.target = self
        backButton.action = #selector(backClicked)
        backButton.toolTip = "Back to the results (←)"
        backButton.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .semibold)
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.truncatesLastVisibleLine = true
        titleLabel.isSelectable = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        contextLabel.font = Fonts.caption
        contextLabel.lineBreakMode = .byTruncatingMiddle
        contextLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        idLabel.font = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular)
        idLabel.lineBreakMode = .byTruncatingMiddle
        idLabel.isSelectable = true
        idLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tagWidth = placeTag.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([tagWidth, placeTag.heightAnchor.constraint(equalToConstant: 14)])
        setAccessibilityLabel("Session details")
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Fills the view for `hit`; `detail` nil leaves the numbers the index has to count as "–" (it
    /// answers right after). `searched`: a query is typed (its matches are counted).
    func show(_ hit: SearchHit, place: SearchPlace, detail: SearchDetail?, searched: Bool, continueIn: [Continuation] = [],
              now: Date = Date()) {
        let r = Theme.ramp(.elevated)
        let sameHit = hitKey == hit.key
        hitKey = hit.key
        content.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let inner: CGFloat = -24

        titleLabel.stringValue = hit.title.isEmpty ? "Untitled" : hit.title
        titleLabel.textColor = r.primary
        backButton.contentTintColor = r.tertiary
        placeTag.place = place
        tagWidth.constant = placeTag.preferredWidth
        let titleRow = NSStackView(views: [backButton, titleLabel] + (placeTag.isHidden ? [] : [placeTag]))
        titleRow.orientation = .horizontal
        titleRow.alignment = .firstBaseline
        titleRow.spacing = 6
        content.addArrangedSubview(titleRow)
        titleRow.widthAnchor.constraint(equalTo: content.widthAnchor, constant: inner).isActive = true

        factRows = Self.factList(hit, detail: detail, now: now)
        contextLabel.stringValue = factRows.filter { $0.0 != "Session" }.map(\.1).joined(separator: "  ·  ")
        contextLabel.textColor = r.tertiary
        content.addArrangedSubview(contextLabel)
        contextLabel.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: inner - 20).isActive = true
        content.setCustomSpacing(12, after: contextLabel)

        stats = Self.statList(hit, detail: detail, searched: searched, now: now).map { StatTile(value: $0.1, label: $0.0) }
        let tiles = NSStackView(views: stats)
        tiles.orientation = .horizontal
        tiles.distribution = .fillEqually
        tiles.spacing = 8
        content.addArrangedSubview(tiles)
        tiles.widthAnchor.constraint(equalTo: content.widthAnchor, constant: inner).isActive = true
        content.setCustomSpacing(16, after: tiles)

        actionsHeader.attributedStringValue = Fonts.sectionString("Actions", color: r.tertiary)
        content.addArrangedSubview(actionsHeader)
        let newItems = Self.itemList(hit, place: place, continueIn: continueIn)
        if !sameHit || newItems != items { selection = 0 }
        items = newItems
        rows = items.enumerated().map { i, item in
            let row = ActionRow(item)
            row.onClick = { [weak self] in self?.run(i) }
            return row
        }
        for row in rows {
            content.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: content.widthAnchor, constant: inner).isActive = true
        }
        content.setCustomSpacing(2, after: actionsHeader)
        rows.dropLast().forEach { content.setCustomSpacing(2, after: $0) }
        updateSelection()

        if let id = factRows.first(where: { $0.0 == "Session" })?.1 {
            if let last = rows.last { content.setCustomSpacing(14, after: last) }
            idLabel.stringValue = "Session \(id)"
            idLabel.textColor = r.quaternary
            content.addArrangedSubview(idLabel)
            idLabel.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: inner).isActive = true
        }
        content.layoutSubtreeIfNeeded()
        if !sameHit { scroll.contentView.scroll(to: .zero) }
        setAccessibilityLabel("Details: \(titleLabel.stringValue)")
    }

    // MARK: Actions

    func moveSelection(_ d: Int) {
        guard !items.isEmpty else { return }
        selection = max(0, min(items.count - 1, selection + d))
        updateSelection()
        if rows.indices.contains(selection) { rows[selection].scrollToVisible(rows[selection].bounds.insetBy(dx: 0, dy: -8)) }
    }

    func runSelected() { run(selection) }

    func run(_ index: Int) {
        guard items.indices.contains(index) else { return }
        selection = index
        updateSelection()
        onAction?(items[index].action)
    }

    /// A short note in place of a row's detail ("Copied"), then the detail again.
    func confirm(_ action: Action, _ note: String) {
        guard let i = items.firstIndex(where: { $0.action == action }), rows.indices.contains(i) else { return }
        let row = rows[i]
        row.note(note)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak row] in row?.note(nil) }
    }

    private func updateSelection() {
        for (i, row) in rows.enumerated() { row.selected = i == selection }
        onSelect?()
    }

    @objc private func backClicked() { onBack?() }

    /// ⌘1… continue in the agents offered, in order.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let n = event.charactersIgnoringModifiers.flatMap(Int.init), n >= 1 else { return super.performKeyEquivalent(with: event) }
        let agents = items.indices.filter { if case .continueIn = items[$0].action { return true } else { return false } }
        guard n <= agents.count else { return false }
        run(agents[n - 1])
        return true
    }

    // MARK: Content

    /// The context line's facts, as (key, value): agent, directory, session id.
    static func factList(_ hit: SearchHit, detail: SearchDetail?, now: Date) -> [(String, String)] {
        var rows: [(String, String)] = [("Agent", hit.agent.displayName)]
        if let server = hit.server {
            rows.append(("Server", server))
            rows.append(("Directory", hit.cwd.isEmpty ? "~" : hit.cwd))
        } else if !hit.cwd.isEmpty { rows.append(("Directory", RelativeTime.abbreviatePath(hit.cwd))) }
        if !hit.sessionId.isEmpty { rows.append(("Session", hit.sessionId)) }
        return rows
    }

    /// The numbers, as (label, value); "–" for what the index hasn't counted yet.
    static func statList(_ hit: SearchHit, detail: SearchDetail?, searched: Bool, now: Date) -> [(String, String)] {
        let started = detail?.created ?? hit.created, last = detail?.updated ?? hit.updated
        var out = [("Started", started.map { SearchHitCell.ago($0, now: now) } ?? "–"),
                   ("Last active", last.map { SearchHitCell.ago($0, now: now) } ?? "–")]
        if hit.agent != .shell {
            out.append(("Prompts", detail.map { String($0.prompts) } ?? "–"))
            out.append(searched ? ("Matches", String(hit.matchCount)) : ("Replies", detail.map { String($0.replies) } ?? "–"))
        }
        return out
    }

    /// What can be done with the session, the usual first (↩ in the list does the same).
    /// A server's session says where each runs: on it, or on this Mac.
    static func itemList(_ hit: SearchHit, place: SearchPlace, continueIn: [Continuation]) -> [Item] {
        let there = hit.server.map { " on \($0)" } ?? ""
        var open: (String, String) = switch place {
        case .open: ("Show session", "It's open in Corral")
        case .closed: ("Reopen session\(there)", "Back from Closed, where it left off")
        case .outside: ("Resume session\(there)", "Picks up the conversation in a new session")
        }
        if let server = hit.server, hit.hostId == nil, place != .open {
            open = ("Continue on this Mac", "\(server) is gone: a new session here, told what this one was about")
        }
        var items = [Item(action: .open, title: open.0, detail: open.1, symbol: place == .outside ? "play.circle" : "arrow.up.forward.circle", key: nil)]
        for (i, c) in continueIn.enumerated() {
            let place = c.host == nil ? "this Mac" : hit.server ?? "its server"
            items.append(Item(action: .continueIn(c), title: "Continue in \(c.agent.displayName)" + (hit.server == nil ? "" : " on \(place)"),
                              detail: "A new session on \(place), told what this one was about", symbol: "arrow.triangle.branch",
                              key: i < 9 ? "⌘\(i + 1)" : nil))
        }
        var isDir: ObjCBool = false
        if let server = hit.server {
            // Its directory is on the server: a terminal there, nothing to show in Finder.
            if hit.hostId != nil {
                items.append(Item(action: .newTerminal, title: "New terminal on \(server)", detail: hit.cwd.isEmpty ? "~" : hit.cwd,
                                  symbol: "terminal", key: nil))
            }
        } else if !hit.cwd.isEmpty, FileManager.default.fileExists(atPath: hit.cwd, isDirectory: &isDir), isDir.boolValue {
            let dir = RelativeTime.abbreviatePath(hit.cwd)
            items.append(Item(action: .newTerminal, title: "New terminal here", detail: dir, symbol: "terminal", key: nil))
            items.append(Item(action: .reveal, title: "Show in Finder", detail: dir, symbol: "folder", key: nil))
        }
        // Corral's own id isn't one the agent knows.
        if hit.agent != .shell, !hit.sessionId.isEmpty, hit.corralSessionId == nil {
            items.append(Item(action: .copyId, title: "Copy session ID", detail: hit.sessionId, symbol: "doc.on.doc", key: nil))
        }
        return items
    }

    /// One number: the value large, what it counts below.
    final class StatTile: NSView {
        let valueLabel = NSTextField(labelWithString: "")
        let label = NSTextField(labelWithString: "")

        init(value: String, label text: String) {
            super.init(frame: .zero)
            let r = Theme.ramp(.elevated)
            wantsLayer = true
            layer?.cornerRadius = 8
            layer?.cornerCurve = .continuous
            layer?.backgroundColor = r.sunken.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = r.hairline.cgColor
            valueLabel.stringValue = value
            valueLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            valueLabel.textColor = r.primary
            valueLabel.lineBreakMode = .byTruncatingTail
            label.stringValue = text
            label.font = Fonts.caption
            label.textColor = r.tertiary
            for v in [valueLabel, label] {
                v.translatesAutoresizingMaskIntoConstraints = false
                v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                addSubview(v)
            }
            NSLayoutConstraint.activate([
                valueLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
                valueLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                valueLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                label.topAnchor.constraint(equalTo: valueLabel.bottomAnchor, constant: 1),
                label.leadingAnchor.constraint(equalTo: valueLabel.leadingAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            ])
            setAccessibilityElement(true)
            setAccessibilityLabel("\(text): \(value)")
        }

        required init?(coder: NSCoder) { fatalError() }
    }

    /// One action: symbol, title, a detail line, its key (and ↩ while selected).
    final class ActionRow: NSView {
        let item: Item
        let icon = NSImageView()
        let titleLabel = NSTextField(labelWithString: "")
        let detailLabel = NSTextField(labelWithString: "")
        let keyLabel = NSTextField(labelWithString: "")
        private let fill = CALayer()
        private let bar = CALayer()
        var onClick: (() -> Void)?
        var selected = false { didSet { if selected != oldValue { refresh() } } }

        init(_ item: Item) {
            self.item = item
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
            wantsLayer = true
            for l in [fill, bar] {
                l.actions = ["backgroundColor": NSNull(), "frame": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
                layer?.addSublayer(l)
            }
            fill.cornerRadius = 8
            fill.cornerCurve = .continuous
            bar.cornerRadius = 1.25
            bar.maskedCorners = [.layerMaxXMinYCorner, .layerMaxXMaxYCorner]
            icon.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
            titleLabel.stringValue = item.title
            titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
            detailLabel.font = Fonts.caption
            detailLabel.lineBreakMode = .byTruncatingMiddle
            keyLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            keyLabel.alignment = .right
            for v in [icon, titleLabel, detailLabel, keyLabel] {
                v.translatesAutoresizingMaskIntoConstraints = false
                addSubview(v)
            }
            for v in [titleLabel, detailLabel] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
            keyLabel.setContentHuggingPriority(.required, for: .horizontal)
            keyLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
            let hasDetail = item.detail != nil
            NSLayoutConstraint.activate([
                heightAnchor.constraint(equalToConstant: hasDetail ? 40 : 30),
                icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 20),
                titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: keyLabel.leadingAnchor, constant: -8),
                detailLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: keyLabel.leadingAnchor, constant: -8),
                keyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
                keyLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            ] + (hasDetail ? [
                titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
                detailLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 0),
            ] : [titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)]))
            detailLabel.isHidden = !hasDetail
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel(item.title)
            refresh()
        }

        required init?(coder: NSCoder) { fatalError() }

        override func accessibilityPerformPress() -> Bool {
            onClick?()
            return onClick != nil
        }

        /// Shows `text` in place of the detail; nil brings the detail back.
        func note(_ text: String?) {
            detailLabel.stringValue = text ?? item.detail ?? ""
            detailLabel.textColor = text == nil ? Theme.ramp(.elevated).tertiary : Theme.tokens.accent
        }

        private func refresh() {
            let r = Theme.ramp(.elevated)
            titleLabel.textColor = r.primary
            icon.contentTintColor = selected ? Theme.tokens.accent : r.secondary
            note(nil)
            keyLabel.stringValue = [item.key, selected ? "↩" : nil].compactMap { $0 }.joined(separator: "  ")
            keyLabel.textColor = r.tertiary
            Motion.quiet {
                fill.backgroundColor = selected ? r.selected.cgColor : NSColor.clear.cgColor
                bar.backgroundColor = Theme.tokens.accent.cgColor
                bar.isHidden = !selected
            }
            setAccessibilitySelected(selected)
        }

        override func layout() {
            super.layout()
            Motion.quiet {
                fill.frame = bounds
                bar.frame = CGRect(x: 0, y: bounds.midY - 9, width: 2.5, height: 18)
            }
        }

        override func mouseDown(with event: NSEvent) {}
        override func mouseUp(with event: NSEvent) {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
        }
    }
}

/// Snippet text marks matches as \u{1}…\u{2} (SearchIndex.snippet); this styles them.
enum SearchMarkup {
    static func append(_ text: String, to out: NSMutableAttributedString,
                       base: [NSAttributedString.Key: Any], strong: [NSAttributedString.Key: Any]) {
        var inMatch = false
        var buf = ""
        func flush() {
            if !buf.isEmpty { out.append(NSAttributedString(string: buf, attributes: inMatch ? strong : base)) }
            buf = ""
        }
        for ch in text {
            switch ch {
            case "\u{1}": flush(); inMatch = true
            case "\u{2}": flush(); inMatch = false
            case "\n": buf.append(" ")
            default: buf.append(ch)
            }
        }
        flush()
    }
}

/// Stack that lays out top-down inside a scroll view.
final class FlippedStack: NSStackView {
    override var isFlipped: Bool { true }
}
