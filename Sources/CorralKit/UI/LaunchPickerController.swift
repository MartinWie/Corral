import AppKit
import CorralCore

/// New Session… (and a new-session shortcut set to ask): each agent on each place it can start, this Mac
/// and the saved servers, narrowed by typing ("pi het"); ↩ starts it. Looks like Search.
/// Run… (⌘R) adds the applications, the open sessions and the menu's commands. A new agent session with
/// nowhere to start asks for its folder here too (`askFolder`): recent ones, a typed path, or Finder's panel.
final class LaunchPickerController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSWindowDelegate {
    struct Option: Equatable {
        enum Kind: Equatable {
            /// host nil: this Mac.
            case agent(AgentKind, host: UUID?)
            case app(String)
            case session(UUID)
            /// A menu item: its action's name, tag and title (several share an action and tag).
            case command(String, tag: Int, title: String)
            case folder(String)
            /// A typed path where nothing is yet: made (with missing parents) when chosen.
            case create(String)
            /// Choose Folder…: the open panel.
            case browse
        }

        var kind: Kind
        var title: String
        var detail: String
        /// `TerminalApp.icon`, else `symbol`.
        var icon: String?
        var symbol = "terminal"

        var words: String { "\(title) \(detail)".lowercased() }
        var agent: AgentKind? { if case .agent(let a, _) = kind { a } else { nil } }
        var host: UUID? { if case .agent(_, let h) = kind { h } else { nil } }

        static func agent(_ a: AgentKind, host: UUID?, place: String, status: String) -> Option {
            Option(kind: .agent(a, host: host), title: a.displayName,
                   detail: (["on \(place)", status].filter { !$0.isEmpty }).joined(separator: " · "),
                   icon: a == .shell ? nil : "builtin:\(a.rawValue)", symbol: GlyphCache.agentSymbol(a))
        }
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

    /// The folder question: which agent, landing in which sidebar folder.
    struct FolderAsk: Equatable {
        var agent: AgentKind
        var folder: UUID??
    }
    private(set) var folderAsk: FolderAsk?
    private var recent: [String] = []
    private weak var parent: NSWindow?
    /// Starts it in the path; true: also the agent's default from now on.
    var onFolder: (FolderAsk, String, Bool) -> Void = { _, _, _ in }
    let keepDefault = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let footer = NSView()
    private let footerRule = HairlineView()
    private let footerHint = NSTextField(labelWithString: "⌥↩ start and keep")
    private var scrollToSurface: NSLayoutConstraint!
    private var scrollToFooter: NSLayoutConstraint!
    static let footerHeight: CGFloat = 36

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
    /// `last`: each host's last hello, for one that isn't connected now.
    static func options(installed: Set<AgentKind>, hosts: [(RemoteHost, HostState)], only: AgentKind?,
                        last: [UUID: HostInfo] = [:]) -> [Option] {
        let agents = AgentKind.allCases.filter { only == nil || $0 == only }
        var out: [Option] = []
        for a in agents where installed.contains(a) { out.append(.agent(a, host: nil, place: thisMac, status: "")) }
        for (host, state) in hosts {
            let status: String
            switch state {
            case .connected: status = "Connected"
            case .connecting: status = "Connecting…"
            default: status = "Not connected"
            }
            // A shell always; agents only where their command is there (unknown: all).
            for a in agents where HostManager.mayRun(a, state, last: last[host.id]) {
                out.append(.agent(a, host: host.id, place: host.name, status: status))
            }
        }
        return out
    }

    /// `recent` folders matching `query`; a typed path that exists first, one that doesn't offered to be made
    /// (in a folder that exists, so a typo higher up isn't made too) after the recent ones it starts;
    /// Choose Folder… always last.
    static func folderOptions(recent: [String], query: String, home: String,
                              isDirectory: (String) -> Bool = SessionManager.isDirectory,
                              exists: (String) -> Bool = { (try? FileManager.default.attributesOfItem(atPath: $0)) != nil }) -> [Option] {
        func option(_ path: String) -> Option {
            let name = path == home ? "Home" : (path as NSString).lastPathComponent
            return Option(kind: .folder(path), title: name, detail: RelativeTime.abbreviatePath(path), symbol: "folder")
        }
        let q = query
        var out: [Option] = []
        // A path: absolute, `~` or `~/…` (`~user` stays filter text).
        if q.hasPrefix("/") || q == "~" || q.hasPrefix("~/") {
            let path = ((q.hasPrefix("~") ? home + q.dropFirst() : q) as NSString).standardizingPath
            let isDir = isDirectory(path)
            if isDir { out.append(option(path)) }
            out += recent.filter { $0 != path && $0.lowercased().hasPrefix(path.lowercased()) }.map(option)
            if !isDir, isDirectory((path as NSString).deletingLastPathComponent), !exists(path) {
                out.append(Option(kind: .create(path), title: "New Folder “\((path as NSString).lastPathComponent)”",
                                  detail: RelativeTime.abbreviatePath(path), symbol: "folder.badge.plus"))
            }
        } else {
            out = ranked(recent.map(option), query: q)
        }
        return out + [Option(kind: .browse, title: "Choose Folder…", detail: "Any folder, in Finder's panel", symbol: "ellipsis.circle")]
    }

    /// Every typed word starts a word of the option's agent or place.
    static func matches(_ o: Option, query: String) -> Bool {
        let words = o.words.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        return query.lowercased().split(whereSeparator: \.isWhitespace).allSatisfy { q in words.contains { $0.hasPrefix(q) } }
    }

    /// Applications, open sessions (not `current`) and the menu's enabled commands.
    static func extras(_ m: SessionManager, menu: NSMenu?, current: UUID?) -> [Option] {
        var out = m.shownApplications.filter { $0.agent == nil }.map {
            Option(kind: .app($0.id), title: $0.name, detail: "Start on \(thisMac) · \($0.command)", icon: $0.icon)
        }
        for id in m.workspace.listedSessionsInOrder where id != current {
            guard let r = m.workspace.sessions[id] else { continue }
            let place = r.host.map { m.serverName($0) } ?? RelativeTime.compactPath(r.cwd)
            out.append(Option(kind: .session(id), title: m.title(of: r, m.status(id) ?? LiveStatus()), detail: "Switch to · \(place)",
                              icon: m.appIcon(for: r), symbol: GlyphCache.agentSymbol(r.agent)))
        }
        for top in menu?.items ?? [] {
            guard let sub = top.submenu else { continue }
            sub.update()
            for item in sub.items where !item.isSeparatorItem && !item.isHidden && item.isEnabled && !item.isAlternate && !item.hasSubmenu {
                guard let action = item.action, !skipped.contains(action) else { continue }
                var title = item.title
                if title.hasSuffix("…") { title.removeLast() }
                let key = KeyCombo(item: item).map { " · \($0.display)" } ?? ""
                out.append(Option(kind: .command(NSStringFromSelector(action), tag: item.tag, title: item.title), title: title,
                                  detail: top.title + key, symbol: "command"))
            }
        }
        return out
    }

    /// Already offered as agents and applications, or no use from here.
    static let skipped: Set<Selector> = [
        #selector(MainWindowController.newShell(_:)), #selector(MainWindowController.newClaude(_:)),
        #selector(MainWindowController.newCodex(_:)), #selector(MainWindowController.newOpenCode(_:)), #selector(MainWindowController.newPi(_:)),
        #selector(MainWindowController.newSessionPicker(_:)), #selector(MainWindowController.showRunner(_:)),
        ShortcutStore.appAction,
    ]

    /// Ranked: titles the first query word starts before the other matches, in list order otherwise.
    static func ranked(_ options: [Option], query: String) -> [Option] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return options }
        let first = q.lowercased().split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        let hits = options.filter { matches($0, query: q) }
        let inTitle = hits.filter { o in o.title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains { $0.hasPrefix(first) } }
        return inTitle + hits.filter { o in !inTitle.contains(o) }
    }

    /// Whether it lists more than agents (⌘R).
    private(set) var runner = false

    func present(over parent: NSWindow?, agent: AgentKind? = nil, runner: Bool = false, current: UUID? = nil) {
        guard let panel = window else { return }
        setFolderMode(nil)
        self.agent = agent
        self.runner = runner && agent == nil
        options = Self.options(installed: manager.installedAgents,
                               hosts: manager.workspace.settings.hosts.map { ($0, manager.hosts.state($0.id)) }, only: agent,
                               last: manager.hosts.lastInfo)
        if self.runner { options += Self.extras(manager, menu: NSApp.mainMenu, current: current) }
        field.stringValue = ""
        applyTheme()
        filter()
        show(panel, over: parent)
    }

    /// Where should a new `agent` session start: recent folders (the shown session's first), a typed path, or Choose Folder….
    func askFolder(over parent: NSWindow?, _ ask: FolderAsk, recent: [String], query: String = "") {
        guard let panel = window else { return }
        let agent = ask.agent
        setFolderMode(ask)
        self.agent = nil
        runner = false
        self.recent = recent
        self.parent = parent
        options = []
        keepDefault.title = "Set as the default folder"
        keepDefault.state = .off
        field.stringValue = query
        applyTheme()
        filter()
        show(panel, over: parent)
    }

    private func setFolderMode(_ ask: FolderAsk?) {
        folderAsk = ask
        footer.isHidden = ask == nil
        scrollToFooter.isActive = ask != nil
        scrollToSurface.isActive = ask == nil
        field.setAccessibilityLabel(ask == nil ? "Agent and place" : "Folder")
        table.setAccessibilityLabel(ask == nil ? "Places" : "Folders")
    }

    private func show(_ panel: NSWindow, over parent: NSWindow?) {
        panel.setFrameOrigin(SearchPanelController.origin(size: panel.frame.size, parent: parent?.frame,
                                                          screen: (parent?.screen ?? NSScreen.main)?.visibleFrame))
        Presenter.panel(panel)
        panel.makeFirstResponder(field)
    }

    func dismiss() { window?.orderOut(nil) }

    /// Servers changed or connected while it's up: places and statuses again, the typed filter kept.
    func refresh() {
        guard window?.isVisible == true, folderAsk == nil else { return }
        let selected = table.selectedRow >= 0 && table.selectedRow < shown.count ? shown[table.selectedRow] : nil
        let extras = options.filter { $0.agent == nil }
        options = Self.options(installed: manager.installedAgents,
                               hosts: manager.workspace.settings.hosts.map { ($0, manager.hosts.state($0.id)) }, only: agent,
                               last: manager.hosts.lastInfo) + extras
        filter()
        if let selected, let row = shown.firstIndex(where: { $0.kind == selected.kind }) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        }
    }

    func windowDidResignKey(_ notification: Notification) { dismiss() }

    func filter() {
        let q = field.stringValue.trimmingCharacters(in: .whitespaces)
        shown = folderAsk == nil ? Self.ranked(options, query: q)
            : Self.folderOptions(recent: recent, query: q, home: NSHomeDirectory())
        table.reloadData()
        if !shown.isEmpty {
            table.selectRowIndexes([0], byExtendingSelection: false)
            table.scrollRowToVisible(0)
        }
    }

    func choose(_ row: Int, keep: Bool = false) {
        guard row >= 0, row < shown.count else { return NSSound.beep() }
        let o = shown[row]
        dismiss()
        guard let ask = folderAsk else { return onChoose(o) }
        let keep = keep || keepDefault.state == .on
        switch o.kind {
        case .folder(let path): onFolder(ask, path, keep)
        case .create(let path):
            do {
                try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
                onFolder(ask, path, keep)
            } catch {
                let a = NSAlert("Couldn't make that folder", error.localizedDescription, buttons: ["OK"])
                let recent = recent, parent = parent, typed = field.stringValue
                Presenter.alert(a, parent) { [weak self] _ in self?.askFolder(over: parent, ask, recent: recent, query: typed) }
            }
        case .browse:
            let recent = recent, parent = parent
            Presenter.chooseDirectory(start: recent.first ?? NSHomeDirectory(), prompt: "Start Here",
                                      message: "Where should this \(ask.agent.displayName) session start?", window: parent) { [weak self] url in
                guard let self else { return }
                // Cancelled: back to the list.
                guard let url else { return self.askFolder(over: parent, ask, recent: recent) }
                self.onFolder(ask, url.path, keep)
            }
        default: break
        }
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
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            // ⌥↩: a folder kept as the default too.
            guard folderAsk != nil else { return false }
            choose(table.selectedRow, keep: true)
            return true
        case #selector(NSResponder.insertTab(_:)):
            // Tab: the selected folder's path into the field, to go on typing (a subfolder to make).
            guard folderAsk != nil else { return false }
            guard table.selectedRow >= 0, table.selectedRow < shown.count, let path = Self.completion(shown[table.selectedRow]) else {
                NSSound.beep()
                return true
            }
            field.stringValue = path
            textView.setSelectedRange(NSRange(location: (path as NSString).length, length: 0))
            filter()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
            return true
        default:
            return false
        }
    }

    /// What Tab puts in the field for a folder row: its path, `~` for home, ending in `/`.
    static func completion(_ o: Option, home: String = NSHomeDirectory()) -> String? {
        guard case .folder(let path) = o.kind else { return nil }
        let short = path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
        return short.hasSuffix("/") ? short : short + "/"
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

        keepDefault.controlSize = .small
        keepDefault.font = Fonts.caption
        keepDefault.refusesFirstResponder = true
        footerHint.font = Fonts.caption
        for v: NSView in [footerRule, keepDefault, footerHint] {
            v.translatesAutoresizingMaskIntoConstraints = false
            footer.addSubview(v)
        }
        for v: NSView in [field, headerRule, scroll, footer] {
            v.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(v)
        }
        scrollToSurface = scroll.bottomAnchor.constraint(equalTo: surface.bottomAnchor)
        scrollToFooter = scroll.bottomAnchor.constraint(equalTo: footer.topAnchor)
        footer.isHidden = true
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
            scrollToSurface,
            footer.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: surface.bottomAnchor),
            footer.heightAnchor.constraint(equalToConstant: Self.footerHeight),
            footerRule.topAnchor.constraint(equalTo: footer.topAnchor),
            footerRule.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            footerRule.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            footerRule.heightAnchor.constraint(equalToConstant: 1),
            keepDefault.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 18),
            keepDefault.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            footerHint.leadingAnchor.constraint(greaterThanOrEqualTo: keepDefault.trailingAnchor, constant: 12),
            footerHint.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -18),
            footerHint.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
        ])
    }

    func applyTheme() {
        let t = Theme.tokens, r = t.ramp(.elevated)
        window?.appearance = t.chromeAppearance
        surface.needsDisplay = true
        headerRule.needsDisplay = true
        footerRule.needsDisplay = true
        field.textColor = r.primary
        footerHint.textColor = r.tertiary
        keepDefault.attributedTitle = NSAttributedString(string: keepDefault.title, attributes: [.font: Fonts.caption, .foregroundColor: r.secondary])
        let prompt = folderAsk.map { "Where should \($0.agent.displayName) start? Filter or type a path…" } ?? agent.map { "Where should \($0.displayName) start?" }
            ?? (runner ? "Run: agent, application, session or command…" : "New session: agent and place…")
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
            glyph.image = o.icon.flatMap { AppIcons.image($0, size: 18, tint: r.secondary) }
            if glyph.image == nil { glyph.symbol = o.symbol }
            glyph.color = r.secondary
            title.stringValue = o.title
            title.textColor = r.primary
            detail.stringValue = o.detail
            detail.textColor = r.tertiary
            setAccessibilityLabel("\(o.title), \(o.detail)")
        }
    }
}
