import AppKit

/// Settings search (⌘F): a field at the top of the section list. While it has text, a results list (each
/// match's row title over its section) takes the list's place: one list across every page, so a match on
/// another page shows without leaving the one open, and no page has to re-lay out its rows around hidden
/// ones. ↑↓ choose a match, ↩ or a click opens its page and puts the keyboard ring on the row; esc clears
/// the search and gives the keys back to the section list.
@MainActor
final class SettingsSearch: NSObject, NSSearchFieldDelegate {
    struct Entry {
        let pane: SettingsPane
        let section: String
        let title: String
        let caption: String
        weak var row: NSView?
    }

    let field = NSSearchField()
    let results = SettingsSearchResults()
    private(set) var matches: [Entry] = []
    private(set) var selected = 0
    private weak var owner: SettingsWindowController?
    static let limit = 50

    init(_ owner: SettingsWindowController) {
        self.owner = owner
        super.init()
        field.placeholderString = "Search"
        field.controlSize = .regular
        field.sendsSearchStringImmediately = true
        field.delegate = self
        field.target = self
        field.action = #selector(searchChanged(_:))
        field.isHidden = true
        field.translatesAutoresizingMaskIntoConstraints = false
        field.setAccessibilityLabel("Search settings")
        results.isHidden = true
        results.onClick = { [weak self] i in self?.open(i) }
    }

    var active: Bool { !field.isHidden }
    var query: String { field.stringValue }

    /// ⌘F: shows the field (again) with its text selected.
    func begin() {
        guard let window = owner?.window else { return }
        field.isHidden = false
        window.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// Esc: no search, the section list has the keys.
    func end() {
        dismiss()
        owner?.keyboard.reset()
    }

    /// Clears and hides the field; the section list shows again.
    func dismiss() {
        guard active else { return }
        field.stringValue = ""
        field.isHidden = true
        update()
    }

    /// The field's own clear button.
    @objc private func searchChanged(_ sender: Any?) { update() }

    func controlTextDidChange(_ obj: Notification) { update() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1)
        case #selector(NSResponder.moveUp(_:)): move(-1)
        case #selector(NSResponder.insertNewline(_:)): open(selected)
        case #selector(NSResponder.cancelOperation(_:)): end()
        default: return false
        }
        return true
    }

    /// Matches for the field's text; the section list shows again once it's empty.
    func update() {
        let q = query
        matches = q.trimmingCharacters(in: .whitespaces).isEmpty ? [] : Array(Self.rank(entries(), q).prefix(Self.limit))
        selected = 0
        let searching = !q.isEmpty
        owner?.nav.isHidden = searching
        results.isHidden = !searching
        results.show(matches, selected: selected, query: q)
    }

    private func move(_ delta: Int) {
        guard !matches.isEmpty else { return }
        selected = min(max(selected + delta, 0), matches.count - 1)
        results.select(selected)
    }

    /// Opens the match's page with the ring on its row; the search ends.
    func open(_ index: Int) {
        guard matches.indices.contains(index), let owner else { return }
        let match = matches[index]
        dismiss()
        owner.keyboard.jump(to: match.pane, row: match.row)
    }

    // MARK: Index

    /// Every shown row of every page, with its section. Built on each search: a few hundred labels at most.
    func entries() -> [Entry] {
        guard let owner else { return [] }
        var out: [Entry] = []
        for pane in owner.keyboard.visiblePanes {
            guard let page = owner.pages[pane] else { continue }
            let sections = Dictionary(page.sectionLabels.map { (ObjectIdentifier($0.0), $0.1) }, uniquingKeysWith: { a, _ in a })
            var section = pane.title
            func add(_ row: NSView) {
                guard !row.isHidden else { return }
                let (title, caption) = Self.text(of: row)
                guard !title.isEmpty else { return }
                out.append(Entry(pane: pane, section: section, title: title, caption: caption, row: row))
            }
            func walk(_ v: NSView) {
                guard !v.isHidden else { return }
                if let label = v as? NSTextField, let title = sections[ObjectIdentifier(label)] {
                    section = title
                } else if let list = v as? SettingsList {
                    list.rows.forEach(add)
                } else if let group = v as? SettingsGroupView {
                    section = group.accessibilityLabel() ?? section
                    group.subviews.forEach(add)
                } else {
                    for child in (v as? NSStackView)?.arrangedSubviews ?? v.subviews { walk(child) }
                }
            }
            page.stack.arrangedSubviews.forEach(walk)
        }
        return out
    }

    /// A row's title and the rest of its text: a `SettingsRow`'s labels, else its labels in order.
    static func text(of row: NSView) -> (String, String) {
        if let r = row as? SettingsRow { return (r.titleLabel.stringValue, r.captionLabel.isHidden ? "" : r.captionLabel.stringValue) }
        var labels: [String] = []
        func walk(_ v: NSView) {
            guard !v.isHidden else { return }
            if let f = v as? NSTextField, !f.isEditable, !f.stringValue.isEmpty { labels.append(f.stringValue); return }
            v.subviews.forEach(walk)
        }
        walk(row)
        return (labels.first ?? "", labels.dropFirst().joined(separator: " "))
    }

    // MARK: Matching

    /// Case and accents don't count ("resume" finds "Résumé").
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Entries holding every word of `query` (in title, caption, section or page title), best first: title
    /// starts with the query, a title word starts with it, the title has every word, then the rest. Ties
    /// keep page and row order.
    static func rank(_ entries: [Entry], _ query: String) -> [Entry] {
        let q = fold(query).trimmingCharacters(in: .whitespaces)
        let words = q.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        func tier(_ e: Entry) -> Int? {
            let title = fold(e.title)
            let all = [title, fold(e.caption), fold(e.section), fold(e.pane.title)].joined(separator: " ")
            guard words.allSatisfy(all.contains) else { return nil }
            if title.hasPrefix(q) { return 0 }
            let titleWords = title.split { !$0.isLetter && !$0.isNumber }
            if titleWords.contains(where: { $0.hasPrefix(words[0]) }) && words.allSatisfy(title.contains) { return 1 }
            if words.allSatisfy(title.contains) { return 2 }
            return 3
        }
        return entries.enumerated()
            .compactMap { i, e in tier(e).map { (tier: $0, i: i, e: e) } }
            .sorted { ($0.tier, $0.i) < ($1.tier, $1.i) }
            .map(\.e)
    }
}

/// The search's matches in the nav column: title over section, the chosen one marked like a selected section.
final class SettingsSearchResults: NSView {
    final class Item: NSView {
        let index: Int
        let titleLabel = NSTextField(labelWithString: "")
        let sectionLabel = NSTextField(labelWithString: "")
        var selected = false { didSet { refresh() } }
        var onClick: (() -> Void)?

        init(_ index: Int, title: String, section: String) {
            self.index = index
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = 7
            layer?.cornerCurve = .continuous
            translatesAutoresizingMaskIntoConstraints = false
            titleLabel.stringValue = title
            titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
            titleLabel.lineBreakMode = .byTruncatingTail
            sectionLabel.stringValue = section
            sectionLabel.font = .systemFont(ofSize: 11)
            sectionLabel.lineBreakMode = .byTruncatingTail
            for l in [titleLabel, sectionLabel] {
                l.translatesAutoresizingMaskIntoConstraints = false
                l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                addSubview(l)
            }
            NSLayoutConstraint.activate([
                titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 5),
                titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
                titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                sectionLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
                sectionLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
                sectionLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
                sectionLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            ])
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel("\(title), \(section)")
            refresh()
        }

        required init?(coder: NSCoder) { fatalError() }

        override func mouseDown(with event: NSEvent) { onClick?() }
        override func accessibilityPerformPress() -> Bool { onClick?(); return true }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() { refresh() }

        func refresh() {
            let r = Theme.ramp(.chrome)
            Motion.quiet { layer?.backgroundColor = (selected ? r.selected : .clear).cgColor }
            titleLabel.textColor = r.primary
            sectionLabel.textColor = r.secondary
            setAccessibilityValue(selected ? "selected" : nil)
        }
    }

    let scroll = NSScrollView()
    private let stack = FlippedStack()
    let emptyLabel = NSTextField(wrappingLabelWithString: "")
    private(set) var items: [Item] = []
    var onClick: ((Int) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.font = .systemFont(ofSize: 12)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(emptyLabel)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            // Its width from the column, never from its text (the caption rule of Settings rows).
            emptyLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            emptyLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            emptyLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Search results")
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ matches: [SettingsSearch.Entry], selected: Int, query: String) {
        items.forEach { $0.removeFromSuperview() }
        items = matches.enumerated().map { i, m in
            let item = Item(i, title: m.title, section: m.pane.title == m.section ? m.section : "\(m.pane.title) › \(m.section)")
            item.onClick = { [weak self] in self?.onClick?(i) }
            stack.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            return item
        }
        emptyLabel.stringValue = matches.isEmpty && !query.isEmpty ? "No settings match “\(query)”." : ""
        emptyLabel.isHidden = emptyLabel.stringValue.isEmpty
        select(selected)
    }

    func select(_ index: Int) {
        for item in items { item.selected = item.index == index }
        if items.indices.contains(index) { items[index].scrollToVisible(items[index].bounds) }
    }

    func applyTheme() {
        emptyLabel.textColor = Theme.ramp(.chrome).secondary
        items.forEach { $0.refresh() }
    }
}
