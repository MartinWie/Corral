import AppKit
import CorralCore

/// New Session… (and a new-session shortcut set to ask): each agent on each place it can start, this Mac
/// and the saved servers, narrowed by typing ("pi het"); ↩ starts it. Looks like Search.
final class LaunchPickerController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSWindowDelegate {
    struct Option: Equatable {
        var agent: AgentKind
        /// nil: this Mac.
        var host: UUID?
        var place: String
        var status: String

        var words: String { "\(agent.displayName) \(place)".lowercased() }
    }

    static let size = NSSize(width: 520, height: 340)
    static let headerHeight: CGFloat = 52
    static let thisMac = "This Mac"

    let manager: SessionManager
    let surface = PanelSurfaceView()
    let field = NSTextField()
    let table = SearchResultsTable()
    let scroll = NSScrollView()
    private let headerRule = HairlineView()
    private(set) var options: [Option] = []
    private(set) var shown: [Option] = []
    /// Only this agent's places (its shortcut asks where).
    private(set) var agent: AgentKind?
    /// Starts the chosen one (the window's folder decides where it lands in the sidebar).
    var onChoose: (Option) -> Void = { _ in }

    init(manager: SessionManager) {
        self.manager = manager
        let panel = SearchPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "New Session"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isMovableByWindowBackground = true
        panel.animationBehavior = .none
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        super.init(window: panel)
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss() }
        panel.queryField = field
        build()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Each agent on this Mac (where installed) and on every saved server, `only` one agent if given.
    static func options(installed: Set<AgentKind>, hosts: [(RemoteHost, HostState)], only: AgentKind?) -> [Option] {
        let agents = AgentKind.allCases.filter { only == nil || $0 == only }
        var out: [Option] = []
        for a in agents where installed.contains(a) { out.append(Option(agent: a, host: nil, place: thisMac, status: "")) }
        for (host, state) in hosts {
            let status: String
            switch state {
            case .connected: status = "Connected"
            case .connecting: status = "Connecting…"
            default: status = "Not connected"
            }
            // A shell always; agents only where their command is there (unknown: all).
            for a in agents where { if case .connected(let info) = state { info.has(a) } else { true } }() {
                out.append(Option(agent: a, host: host.id, place: host.name, status: status))
            }
        }
        return out
    }

    /// Every typed word starts a word of the option's agent or place.
    static func matches(_ o: Option, query: String) -> Bool {
        let words = o.words.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { q in words.contains { $0.hasPrefix(q) } }
    }

    func present(over parent: NSWindow?, agent: AgentKind? = nil) {
        guard let panel = window else { return }
        self.agent = agent
        options = Self.options(installed: manager.installedAgents,
                               hosts: manager.workspace.settings.hosts.map { ($0, manager.hosts.state($0.id)) }, only: agent)
        field.stringValue = ""
        applyTheme()
        filter()
        panel.setFrameOrigin(SearchPanelController.origin(size: panel.frame.size, parent: parent?.frame,
                                                          screen: (parent?.screen ?? NSScreen.main)?.visibleFrame))
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    func dismiss() { window?.orderOut(nil) }

    /// Servers changed or connected while it's up: places and statuses again, the typed filter kept.
    func refresh() {
        guard window?.isVisible == true else { return }
        let selected = table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow] : nil
        options = Self.options(installed: manager.installedAgents,
                               hosts: manager.workspace.settings.hosts.map { ($0, manager.hosts.state($0.id)) }, only: agent)
        filter()
        if let selected, let row = shown.firstIndex(where: { $0.agent == selected.agent && $0.host == selected.host }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    func windowDidResignKey(_ notification: Notification) { dismiss() }

    func filter() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        shown = q.isEmpty ? options : options.filter { Self.matches($0, query: q) }
        table.reloadData()
        if !shown.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    func choose(_ row: Int) {
        guard row >= 0, row < shown.count else { return NSSound.beep() }
        let o = shown[row]
        dismiss()
        onChoose(o)
    }

    @objc private func chooseClicked() { choose(table.clickedRow >= 0 ? table.clickedRow : table.selectedRow) }

    // MARK: Field

    func controlTextDidChange(_ obj: Notification) { filter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)):
            guard !shown.isEmpty else { return true }
            let step = sel == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            let row = min(max(table.selectedRow + step, 0), shown.count - 1)
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
            return true
        case #selector(NSResponder.insertNewline(_:)):
            choose(table.selectedRow)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { 44 }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        tableView.makeView(withIdentifier: SearchRowView.reuse, owner: nil) as? SearchRowView ?? {
            let v = SearchRowView()
            v.identifier = SearchRowView.reuse
            return v
        }()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: OptionCell.reuse, owner: nil) as? OptionCell ?? OptionCell()
        cell.configure(shown[row])
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
    }

    // MARK: Building

    private func build() {
        guard let panel = window else { return }
        panel.contentView = surface
        panel.initialFirstResponder = field
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Fonts.query
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Agent and place")

        let column = NSTableColumn(identifier: .init("option"))
        column.width = Self.size.width - 16
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.rowSizeStyle = .custom
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(chooseClicked)
        table.setAccessibilityLabel("Places")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)

        for v: NSView in [field, headerRule, scroll] {
            v.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(v)
        }
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 18),
            field.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -18),
            field.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: Self.headerHeight / 2),
            headerRule.topAnchor.constraint(equalTo: surface.topAnchor, constant: Self.headerHeight),
            headerRule.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),
            scroll.topAnchor.constraint(equalTo: headerRule.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
        ])
    }

    func applyTheme() {
        let t = Theme.tokens, r = t.ramp(.elevated)
        window?.appearance = t.chromeAppearance
        surface.needsDisplay = true
        headerRule.needsDisplay = true
        field.textColor = r.primary
        let prompt = agent.map { "Where should \($0.displayName) start?" } ?? "New session: agent and place…"
        field.placeholderAttributedString = NSAttributedString(string: prompt, attributes: [.font: Fonts.query, .foregroundColor: r.tertiary])
    }

    /// [agent glyph] Agent
    ///               on Place · status
    final class OptionCell: NSTableCellView {
        static let reuse = NSUserInterfaceItemIdentifier("launchOption")
        let glyph = GlyphView(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
        let title = NSTextField(labelWithString: "")
        let detail = NSTextField(labelWithString: "")

        override init(frame: NSRect) {
            super.init(frame: frame)
            identifier = Self.reuse
            title.font = Fonts.pageBody
            detail.font = Fonts.caption
            glyph.size = 14
            for v: NSView in [glyph, title, detail] {
                v.translatesAutoresizingMaskIntoConstraints = false
                addSubview(v)
            }
            NSLayoutConstraint.activate([
                glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
                glyph.widthAnchor.constraint(equalToConstant: 22),
                glyph.heightAnchor.constraint(equalToConstant: 22),
                title.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 10),
                title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 1),
                title.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
                detail.leadingAnchor.constraint(equalTo: title.leadingAnchor),
                detail.topAnchor.constraint(equalTo: centerYAnchor, constant: 2),
                detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            ])
        }

        required init?(coder: NSCoder) { fatalError() }

        func configure(_ o: Option) {
            let r = Theme.tokens.ramp(.elevated)
            glyph.symbol = GlyphCache.agentSymbol(o.agent)
            glyph.color = r.secondary
            title.stringValue = o.agent.displayName
            title.textColor = r.primary
            detail.stringValue = (["on \(o.place)", o.status].filter { !$0.isEmpty }).joined(separator: " · ")
            detail.textColor = r.tertiary
            setAccessibilityLabel("\(o.agent.displayName) on \(o.place)")
        }
    }
}
