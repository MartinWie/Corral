import AppKit
import CorralCore

/// The Settings pages, in nav order: General first, the rest alphabetical.
enum SettingsPane: String, CaseIterable {
    case general, agents, applications, bots, iphone, notifications, servers, sessions, shortcuts, skills, terminal

    var title: String {
        switch self {
        case .general: return "General"
        case .notifications: return "Notifications"
        case .agents: return "Agents"
        case .applications: return "Applications"
        case .bots: return "Bots"
        case .iphone: return "Mobile"
        case .skills: return "Skills"
        case .servers: return "Servers"
        case .sessions: return "Sessions"
        case .shortcuts: return "Shortcuts"
        case .terminal: return "Terminal"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .notifications: return "bell.badge"
        case .agents: return "sparkles"
        case .applications: return "square.grid.2x2"
        case .bots: return "bubble.left.and.bubble.right"
        case .iphone: return "iphone"
        case .skills: return "puzzlepiece.extension"
        case .servers: return "server.rack"
        case .sessions: return "clock.arrow.circlepath"
        case .shortcuts: return "keyboard"
        case .terminal: return "terminal"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "Choose how Corral behaves on this Mac."
        case .notifications: return "Choose when Corral notifies you. Click a notification to open its session."
        case .agents: return "Choose where new sessions start, which models they use and how agents report their status."
        case .applications: return "Start these programs from the Applications button or the Session menu. You can give each one a shortcut in Shortcuts."
        case .bots: return "Bots are agents you chat with, alone or in channels. You find them at the top of the sidebar."
        case .iphone: return "Use your sessions and bots from an iPhone. It connects to this Mac and your servers over SSH."
        case .skills: return "Skills teach your agents new tasks. Turn them on for each agent, on this Mac and on your servers."
        case .sessions: return "Choose what keeps running in the background and how long closed sessions stay."
        case .servers: return "Run sessions on other Macs and Linux computers. Corral connects with your SSH settings and keys."
        case .shortcuts: return ShortcutSettingsView.introText
        case .terminal: return "Corral's terminals use Ghostty and your Ghostty settings."
        }
    }
}

/// Settings (⌘,): a nav column on chrome and the selected page on a card, like the main window.
/// General (keep awake, search index), Notifications (which events, sounds), Agents (start directory, sidebar folder, status hooks per agent
/// kind), Servers (remote hosts), Shortcuts (customize every menu command), Terminal (Ghostty config, login shell).
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let manager: SessionManager
    let shortcuts: ShortcutStore?
    let root = SettingsRootView()
    let nav = SettingsNavView(panes: SettingsPane.allCases)
    let card = CardView()
    private(set) var pages: [SettingsPane: SettingsPage] = [:]
    private(set) var pane: SettingsPane = .general
    /// Arrow keys, Tab, Space/Return, Esc and ⌘1…9 / ⌘[ ⌘] (Settings' own keys).
    private(set) var keyboard: SettingsKeyboard!
    /// ⌘F: the search field above the section list and its results.
    private(set) var search: SettingsSearch!

    // General
    let keepAwakeSwitch = NSSwitch()
    private(set) var keepAwakeRow: SettingsRow!
    private(set) var keepRunningRow: SettingsRow!
    let keepDisplaySwitch = NSSwitch()
    private(set) var keepDisplayRow: SettingsRow!
    private(set) var searchRow: SettingsRow!
    let rebuildButton = QuietButton(title: "Rebuild Now", target: nil, action: nil)
    let updater: AppUpdater?
    let autoUpdateSwitch = NSSwitch()
    let checkNowButton = QuietButton(title: "Check Now", target: nil, action: nil)
    private(set) var updatesRow: SettingsRow?
    let diagnosticsSwitch = NSSwitch()
    let keepRunningSwitch = NSSwitch()
    let menuBarSwitch = NSSwitch()
    let undoClosePopup = Dropdown()
    let sidebarSidePopup = Dropdown()
    let appIconButton = QuietButton(title: "Choose…", target: nil, action: nil)
    let appIconView = NSImageView()
    static let undoCloseChoices: [(title: String, minutes: Int)] = [("Off", 0), ("1 minute", 1), ("5 minutes", 5),
                                                                   ("10 minutes", 10), ("30 minutes", 30)]
    let restartServerButton = QuietButton(title: "Restart", target: nil, action: nil)
    private(set) var serverRow: SettingsRow?
    /// Info.plist the version row reads (tests inject one).
    var appInfo: () -> [String: Any] = { Bundle.main.infoDictionary ?? [:] }

    // Agents
    var pathLabels: [AgentKind: NSTextField] = [:]
    var folderPopups: [AgentKind: NSPopUpButton] = [:]
    /// Clears the agent's start directory; hidden while none is set.
    var clearButtons: [AgentKind: GhostButton] = [:]
    var chooseButtons: [AgentKind: NSButton] = [:]
    private(set) var tiles: [AgentKind: SettingsTileView] = [:]
    /// Install button (hooks missing) and "Status hooks on" (installed), per agent with an integration.
    private(set) var installButtons: [AgentKind: NSButton] = [:]
    private(set) var installedLabels: [AgentKind: NSView] = [:]
    /// Next to "Status hooks on": takes the hooks out again.
    private(set) var removeButtons: [AgentKind: NSButton] = [:]
    private(set) var agentHeaders: [AgentKind: SettingsRow] = [:]
    /// Each agent's section, greyed out while the agent isn't installed.
    private(set) var agentLists: [AgentKind: SettingsList] = [:]
    /// Model per tier (`ModelTier.allCases` order) and the tier new sessions start on, per agent.
    private(set) var modelFields: [AgentKind: [ModelField]] = [:]
    private(set) var standardModelPopups: [AgentKind: NSPopUpButton] = [:]
    /// Command-line control is global; each agent has its own skill.
    let controlSwitch = NSSwitch()
    private(set) var skillButtons: [AgentSkill.Target: NSButton] = [:]
    private(set) var skillLabels: [AgentSkill.Target: NSView] = [:]
    private(set) var disableSkillButtons: [AgentSkill.Target: NSButton] = [:]
    /// Standing addition to the prompt of sessions `corral spawn` starts, and the measuring of sessions.
    let spawnNoteSwitch = NSSwitch()
    let spawnNoteField = BoxField()
    let measureSwitch = NSSwitch()
    let controlAllSwitch = NSSwitch()
    let remoteIOSwitch = NSSwitch()
    /// Sessions started through `corral`: closed some time after they finish, and quiet unless they fail or wait.
    let tidyPopup = Dropdown()
    let gatePopup = Dropdown()
    static let gateChoices: [(SpawnGate, String)] = [(.off, "Don't allow"), (.ask, "Ask each time"), (.allow, "Allow")]
    static let gateCaption = "Some uses of corral can run code without a permission prompt. Examples are \u{2011}\u{2011}command, \u{2011}\u{2011}env, "
        + "your own applications and messages to bots with full access."
    let quietSwitch = NSSwitch()
    static let tidyChoices: [(title: String, minutes: Int)] = [("Never", 0), ("After 5 minutes", 5), ("After 30 minutes", 30),
                                                               ("After 2 hours", 120)]
    /// Closed sessions kept (Settings › Sessions): for how long and how many; a value set some other way
    /// is listed too.
    let keepForPopup = Dropdown()
    let keepAtMostPopup = Dropdown()
    static let keepDaysChoices: [Int?] = [nil, 7, 30, 90, 365]
    static let keepCountChoices: [Int?] = [nil, 100, 250, 1000]
    private var keepDaysShown: [Int?] = []
    private var keepCountShown: [Int?] = []
    /// Per server, gigabytes of copied conversations (`AppSettings.mirrorLimitGB`).
    let copyLimitPopup = Dropdown()
    static let copyLimitChoices: [Int?] = [nil, 1, 4, 10, 25, 100]
    private var copyLimitShown: [Int?] = []

    static func daysTitle(_ days: Int?) -> String { days.map { $0 == 1 ? "1 day" : $0 == 365 ? "1 year" : "\($0) days" } ?? "Forever" }
    static func countTitle(_ count: Int?) -> String { count.map(String.init) ?? "No limit" }
    static func gigabytesTitle(_ gb: Int?) -> String { gb.map { "\($0) GB" } ?? "No limit" }

    private var folderIds: [UUID?] = []
    /// Folder list the popup menus were built from; menus are rebuilt only when it changes.
    private var folderSignature: [String]?

    // Notifications
    private(set) var notifications: NotificationsPane!
    private(set) var servers: ServersPane!
    private(set) var phones: PhonesPane!
    private(set) var applications: ApplicationsPane!
    private(set) var bots: BotsPane!
    private(set) var skills: SkillsPane!

    // Shortcuts
    private(set) var shortcutsView: ShortcutSettingsView?

    // Terminal
    private(set) var configRow: SettingsRow!
    private(set) var overridesRow: SettingsRow!
    private(set) var reloadRow: SettingsRow!
    let configButton = QuietButton(title: "Open", target: nil, action: nil)
    let overridesButton = QuietButton(title: "Open", target: nil, action: nil)
    let reloadButton = QuietButton(title: "Reload", target: nil, action: nil)
    let shellLabel = NSTextField(labelWithString: "")
    /// Ghostty's main config file (the terminal engine reports it); "" when there is none.
    var ghosttyConfigPath: () -> String
    var overridesURL = GhosttyDefaults.overridesURL

    /// Frame autosave name. The first present restores the saved frame (or centers), later ones keep it.
    var frameName = "CorralSettingsWindow"
    private(set) var positioned = false

    static let size = NSSize(width: 860, height: 620)
    static let minSize = NSSize(width: 770, height: 480)
    static let navWidth: CGFloat = 200
    static let cardInset: CGFloat = 10
    static let titleColumn: CGFloat = 110
    static let notSet = "Not set"
    static let notInstalled = "This agent isn't installed on this Mac."
    /// Agents that aren't installed: shown, but greyed out.
    static let unavailableAlpha: CGFloat = 0.45
    static let looseTitle = "Next to open session"
    static let agentDefaultModel = ModelField.standard
    /// In `ModelTier.allCases` order.
    static let modelTitles = ["Model for easy tasks", "Model for medium tasks", "Model for hard tasks"]
    static let controlCaption = "Any program you run can then use the corral command. It can start sessions, read them and answer "
        + "their permission prompts."
    static let controlAllCaption = "When off, a session can control only the sessions it started. Your own scripts can always control "
        + "every session. This setting prevents mix-ups. It doesn't protect you from harmful programs."
    static let tidyCaption = "This is for sessions that agents or scripts start. You can reopen them from Closed."
    static let quietCaption = "This is for sessions that agents or scripts start. Corral notifies you only when one fails or "
        + "has waited 5 minutes for your answer."
    static let spawnNoteCaption = "Corral adds the text below to the first prompt of every session that an agent or script starts."
    static let measureCaption = "The command corral stats then shows how many tokens each Claude Code session used, and where it "
        + "wasted some. Examples are repeated tool calls and files it read many times."
    static let terminalFootnote = "Fonts, colors, themes and key bindings come from your Ghostty settings. Corral's window "
        + "takes its colors from the terminal background."

    private static let smallFont = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
    private static let placeholderFont = NSFont.systemFont(ofSize: 12, weight: .regular)
    private static let menuImages = menuSymbols(["folder", "arrow.turn.down.right"])
    private static let folderImage = menuImages[0]
    private static let looseImage = menuImages[1]

    /// Template symbols, so the popup and its menu tint them for their own state (highlighted items invert).
    /// Each is centered on one shared canvas, so item titles start at the same x whatever the glyph's width.
    static func menuSymbols(_ names: [String]) -> [NSImage?] {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        let symbols = names.map { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?.withSymbolConfiguration(config) }
        let canvas = NSSize(width: ceil(symbols.compactMap { $0?.size.width }.max() ?? 14),
                            height: ceil(symbols.compactMap { $0?.size.height }.max() ?? 12))
        return symbols.map { symbol in
            guard let symbol else { return nil }
            let image = NSImage(size: canvas, flipped: false) { rect in
                let s = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
                return true
            }
            image.isTemplate = true
            return image
        }
    }

    init(manager: SessionManager, shortcuts: ShortcutStore? = nil, updater: AppUpdater? = nil) {
        self.manager = manager
        self.shortcuts = shortcuts
        self.updater = updater
        // Looked up without creating anything (libghostty's open path creates an empty file).
        ghosttyConfigPath = { GhosttyDefaults.editableConfigPath() }
        let window = SettingsWindow(contentRect: NSRect(origin: .zero, size: Self.size),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.title = "Settings"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentMinSize = Self.minSize
        window.contentView = root
        super.init(window: window)
        window.delegate = self
        keyboard = SettingsKeyboard(self)
        window.keyboard = keyboard
        search = SettingsSearch(self)
        build()
        manager.observe { [weak self] change in
            guard let self else { return }
            switch change {
            case .structure:
                // Closed: `present` refreshes (reads the agents' folders, too much for every session change).
                guard self.window?.isVisible == true else { return }
                self.refresh()
                self.servers.refresh()
            case .integrations:
                self.refreshIntegrations()
                self.applications.refresh()
            case .settings:
                self.refreshKeepAwake()
                self.refreshKeepClosed()
                self.refreshCopyLimit()
                self.refreshDiagnostics()
                self.notifications.refresh()
                self.applications.refresh()
                self.rebuildShortcutsIfChoicesChanged()
                if self.window?.isVisible == true { self.servers.refresh(); self.phones.refresh() }
            case .hosts:
                self.servers.refresh()
                self.phones.refresh()
                self.applications.refresh()
                if self.window?.isVisible == true, self.pane == .skills { self.skills.hostsDidChange() }
                self.rebuildShortcutsIfChoicesChanged()
                self.refresh()
            case .status, .background:
                if self.window?.isVisible == true { self.refreshKeepAwake() }
            default: break
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged),
                                               name: .corralThemeDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutsChanged),
                                               name: .corralShortcutsChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Captions that name a shortcut read the menu again.
    @objc private func shortcutsChanged() {
        MainActor.assumeIsolated {
            searchRow?.caption = Self.searchCaption()
            refreshTerminal()
            // Application items join the store's list after the page may have been built.
            rebuildShortcutsIfChoicesChanged()
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Layout

    private func build() {
        // The search field (hidden until ⌘F) above the section list; its results take the list's place.
        let column = NSStackView(views: [search.field, nav])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 8
        column.translatesAutoresizingMaskIntoConstraints = false
        let results = search.results
        for v in [column, results, card] as [NSView] { root.addSubview(v) }
        nav.onSelect = { [weak self] in self?.show($0, animated: true) }
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: root.topAnchor, constant: 52),
            column.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            column.widthAnchor.constraint(equalToConstant: Self.navWidth - 24),
            column.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -12),
            nav.widthAnchor.constraint(equalTo: column.widthAnchor),
            search.field.widthAnchor.constraint(equalTo: column.widthAnchor),
            results.topAnchor.constraint(equalTo: search.field.bottomAnchor, constant: 8),
            results.leadingAnchor.constraint(equalTo: column.leadingAnchor),
            results.widthAnchor.constraint(equalTo: column.widthAnchor),
            results.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            // Below the titlebar (like the main window's card below its toolbar): a scroll view under a
            // transparent titlebar gets macOS's titlebar edge blur.
            card.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor, constant: 2),
            card.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.navWidth),
            card.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.cardInset),
            card.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -Self.cardInset),
        ])
        pages[.general] = buildGeneral()
        pages[.sessions] = buildSessions()
        notifications = NotificationsPane(manager: manager)
        pages[.notifications] = notifications.page
        pages[.agents] = buildAgents()
        applications = ApplicationsPane(manager: manager)
        pages[.applications] = applications.page
        bots = BotsPane(manager: manager)
        pages[.bots] = bots.page
        servers = ServersPane(manager: manager)
        pages[.servers] = servers.page
        phones = PhonesPane(manager: manager)
        pages[.iphone] = phones.page
        skills = SkillsPane(manager: manager)
        skills.onRefresh = { [weak self] in
            // A toggle may finish after the user has switched back to Agents.
            if self?.pane == .agents { self?.refreshSkillButtons() }
        }
        pages[.skills] = skills.page
        if let shortcuts { pages[.shortcuts] = buildShortcuts(shortcuts) }
        pages[.terminal] = buildTerminal()
        for (p, page) in pages {
            card.addSubview(page)
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: card.topAnchor, constant: 1),
                page.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -1),
                page.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 1),
                page.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -1),
            ])
            page.isHidden = p != .general
        }
        for item in nav.items where pages[item.pane] == nil { item.isHidden = true }
        nav.select(.general)
        refresh()
        applyTheme(animated: false)
    }

    /// Small push button; `target` nil sends `action` up the responder chain.
    private func button(_ b: NSButton, _ action: Selector, target: AnyObject? = nil, chain: Bool = false) {
        b.target = chain ? nil : (target ?? self)
        b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private func buildSessions() -> SettingsPage {
        let page = SettingsPage(title: SettingsPane.sessions.title, subtitle: SettingsPane.sessions.subtitle)
        keepRunningSwitch.target = self
        keepRunningSwitch.action = #selector(keepRunningChanged(_:))
        keepRunningSwitch.controlSize = .small
        keepRunningSwitch.setAccessibilityLabel("Run sessions in the background")
        let keepRunning = SettingsRow(title: "Run sessions in the background", caption: Self.keepRunningCaption,
                                      accessory: keepRunningSwitch)
        keepRunningRow = keepRunning
        button(restartServerButton, #selector(restartServer(_:)))
        let serverRow = SettingsRow(title: "Background server", caption: Self.serverCaption(nil), accessory: restartServerButton)
        self.serverRow = serverRow
        undoClosePopup.addItems(withTitles: Self.undoCloseChoices.map(\.title))
        undoClosePopup.target = self
        undoClosePopup.action = #selector(undoCloseChanged(_:))
        undoClosePopup.setAccessibilityLabel("Time to undo a close")
        undoClosePopup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        let undoClose = SettingsRow(title: "Time to undo a close", caption: Self.undoCloseCaption, accessory: undoClosePopup)
        page.addSection("Background sessions", SettingsList([keepRunning, undoClose, serverRow]))

        for (popup, label, action) in [(keepForPopup, "Keep closed sessions for", #selector(keepClosedChanged(_:))),
                                       (keepAtMostPopup, "Closed sessions to keep at most", #selector(keepClosedChanged(_:))),
                                       (copyLimitPopup, "Copies of server conversations", #selector(copyLimitChanged(_:)))] {
            popup.target = self
            popup.action = action
            popup.setAccessibilityLabel(label)
            popup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        }
        let keepFor = SettingsRow(title: "Keep closed sessions for", accessory: keepForPopup)
        let keepAtMost = SettingsRow(title: "Keep at most", caption: Self.keepClosedCaption, accessory: keepAtMostPopup)
        page.addSection("Closed sessions", SettingsList([keepFor, keepAtMost]))
        refreshKeepClosed()

        let copies = SettingsRow(title: "Copies of server conversations", caption: Self.copyLimitCaption, accessory: copyLimitPopup)
        page.addSection("Servers", SettingsList([copies]))
        refreshCopyLimit()

        button(rebuildButton, #selector(rebuildIndex(_:)))
        searchRow = SettingsRow(title: "Search index", caption: Self.searchCaption(), accessory: rebuildButton)
        page.addSection("Search", SettingsList([searchRow]))

        return page
    }

    private func buildGeneral() -> SettingsPage {
        let page = SettingsPage(title: SettingsPane.general.title, subtitle: SettingsPane.general.subtitle)
        keepAwakeSwitch.target = self
        keepAwakeSwitch.action = #selector(keepAwakeChanged(_:))
        keepAwakeSwitch.controlSize = .small
        keepAwakeSwitch.setAccessibilityLabel("Keep Mac awake while agents work")
        keepAwakeRow = SettingsRow(title: "Keep Mac awake while agents work", caption: "", accessory: keepAwakeSwitch)
        keepDisplaySwitch.target = self
        keepDisplaySwitch.action = #selector(keepDisplayChanged(_:))
        keepDisplaySwitch.controlSize = .small
        keepDisplaySwitch.setAccessibilityLabel("Keep the display on too")
        keepDisplayRow = SettingsRow(title: "Keep the display on too", caption: Self.keepDisplayCaption,
                                     accessory: keepDisplaySwitch)
        page.addSection("Power", SettingsList([keepAwakeRow, keepDisplayRow]))

        menuBarSwitch.target = self
        menuBarSwitch.action = #selector(menuBarChanged(_:))
        menuBarSwitch.controlSize = .small
        menuBarSwitch.setAccessibilityLabel("Show Corral in the menu bar")
        sidebarSidePopup.addItems(withTitles: ["Left", "Right"])
        sidebarSidePopup.target = self
        sidebarSidePopup.action = #selector(sidebarSideChanged(_:))
        sidebarSidePopup.setAccessibilityLabel("Sidebar position")
        sidebarSidePopup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        button(appIconButton, #selector(chooseAppIcon(_:)))
        NSLayoutConstraint.activate([appIconView.widthAnchor.constraint(equalToConstant: 30), appIconView.heightAnchor.constraint(equalToConstant: 30)])
        let icon = NSStackView(views: [appIconView, appIconButton])
        icon.spacing = 8
        icon.setHuggingPriority(.required, for: .horizontal)
        page.addSection("Appearance", SettingsList([SettingsRow(title: "App icon", caption: "The Dock shows it while Corral is open.", accessory: icon),
                                                    SettingsRow(title: "Sidebar position", accessory: sidebarSidePopup),
                                                    SettingsRow(title: "Show Corral in the menu bar", accessory: menuBarSwitch)]))

        if updater != nil {
            autoUpdateSwitch.target = self
            autoUpdateSwitch.action = #selector(autoUpdateChanged(_:))
            autoUpdateSwitch.controlSize = .small
            autoUpdateSwitch.setAccessibilityLabel("Check for updates automatically")
            let auto = SettingsRow(title: "Check for updates automatically", caption: "", accessory: autoUpdateSwitch)
            updatesRow = auto
            button(checkNowButton, #selector(checkForUpdatesNow(_:)))
            let version = SettingsRow(title: "Corral " + UpdateText.version(appInfo()), accessory: checkNowButton)
            page.addSection("Updates", SettingsList([auto, version]))
        }

        diagnosticsSwitch.target = self
        diagnosticsSwitch.action = #selector(diagnosticsChanged(_:))
        diagnosticsSwitch.controlSize = .small
        diagnosticsSwitch.setAccessibilityLabel("Diagnostics")
        let diagnostics = SettingsRow(title: "Diagnostics", caption: Self.diagnosticsCaption, accessory: diagnosticsSwitch)
        page.addSection("Troubleshooting", SettingsList([diagnostics]))
        return page
    }

    private func installedStatus(_ text: String, action: NSButton, accessibility: String) -> NSStackView {
        let check = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil) ?? NSImage())
        check.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        // Keep the checkmarks and action columns aligned even when the other status is hidden.
        label.widthAnchor.constraint(greaterThanOrEqualToConstant: 94).isActive = true
        action.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        action.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true
        let status = NSStackView(views: [check, label, action])
        // Short captions leave extra space. Keep it in the caption, not inside a status row.
        status.setHuggingPriority(.required, for: .horizontal)
        status.spacing = 5
        status.setCustomSpacing(10, after: label)
        status.setAccessibilityElement(true)
        status.setAccessibilityLabel(accessibility)
        return status
    }

    private func buildAgents() -> SettingsPage {
        let page = SettingsPage(title: SettingsPane.agents.title, subtitle: SettingsPane.agents.subtitle)
        for (i, agent) in AgentKind.allCases.enumerated() {
            let tile = SettingsTileView(agent: agent, size: 28)
            tile.surface = .card
            tiles[agent] = tile
            var accessory: NSView?
            if agent != .shell {
                let install = QuietButton(title: "Install Hooks", target: nil, action: nil)
                button(install, #selector(installIntegration(_:)))
                install.tag = i
                install.setAccessibilityLabel("Install \(agent.displayName) status hooks")
                installButtons[agent] = install
                let remove = QuietButton(title: "Remove", kind: .destructive)
                button(remove, #selector(removeIntegration(_:)))
                remove.tag = i
                remove.setAccessibilityLabel("Remove \(agent.displayName) status hooks")
                removeButtons[agent] = remove
                let installed = installedStatus("Status hooks on", action: remove, accessibility: "\(agent.displayName) status hooks installed")
                installedLabels[agent] = installed
                let controls = NSStackView(views: [install, installed])
                controls.orientation = .vertical
                controls.alignment = .trailing
                controls.spacing = 5
                if let target = AgentSkill.Target(rawValue: agent.rawValue) {
                    let skill = QuietButton(title: "Install Skill")
                    button(skill, #selector(installSkill(_:)))
                    skill.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                    skill.widthAnchor.constraint(greaterThanOrEqualToConstant: install.intrinsicContentSize.width).isActive = true
                    skill.toolTip = "Teach \(target.title) to use corral and turn on command-line control."
                    skill.setAccessibilityLabel("Install the Corral skill for \(target.title) and turn on command-line control")
                    skillButtons[target] = skill
                    let disable = QuietButton(title: "Disable", kind: .destructive)
                    button(disable, #selector(disableSkill(_:)))
                    disable.setAccessibilityLabel("Disable the Corral skill for \(target.title)")
                    disableSkillButtons[target] = disable
                    let on = installedStatus("Corral skill on", action: disable, accessibility: "\(target.title) Corral skill installed")
                    on.toolTip = "The skill updates automatically when Corral launches."
                    skillLabels[target] = on
                    controls.addArrangedSubview(skill)
                    controls.addArrangedSubview(on)
                }
                accessory = controls
            }
            let header = SettingsRow(title: agent.displayName, caption: integrationCaption(agent), leading: tile, accessory: accessory)
            header.titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
            agentHeaders[agent] = header

            let path = NSTextField(labelWithString: "")
            path.font = Fonts.pageMono
            path.lineBreakMode = .byTruncatingHead
            path.cell?.usesSingleLineMode = true
            path.setContentHuggingPriority(.defaultHigh, for: .horizontal)
            path.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
            // Outline variant: GhostButton tints with one palette color, which would fill the .fill variant's x.
            let clear = GhostButton(symbol: "xmark.circle", size: 12, frame: NSRect(x: 0, y: 0, width: 16, height: 16),
                                    target: self, action: #selector(clearDirectory(_:)))
            clear.surface = .card
            clear.tag = i
            clear.toolTip = "Clear"
            clear.setAccessibilityLabel("Clear \(agent.displayName) start directory")
            let choose = QuietButton(title: "Choose…", target: nil, action: nil)
            button(choose, #selector(chooseDirectory(_:)))
            choose.tag = i
            choose.setAccessibilityLabel("Choose \(agent.displayName) start directory")
            let pathGroup = NSStackView(views: [path, clear, choose])
            pathGroup.orientation = .horizontal
            pathGroup.spacing = 6
            pathGroup.setCustomSpacing(10, after: clear)
            NSLayoutConstraint.activate([clear.widthAnchor.constraint(equalToConstant: 16), clear.heightAnchor.constraint(equalToConstant: 16)])
            let start = SettingsRow(title: "Start folder", accessory: pathGroup, titleWidth: Self.titleColumn)

            let popup = Dropdown()
            popup.tag = i
            popup.target = self
            popup.action = #selector(folderChanged(_:))
            popup.toolTip = "Sidebar folder for new \(agent.displayName) sessions"
            popup.setAccessibilityLabel("Sidebar folder for new \(agent.displayName) sessions")
            popup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
            let folder = SettingsRow(title: "Sidebar folder", accessory: popup, titleWidth: Self.titleColumn)

            pathLabels[agent] = path
            folderPopups[agent] = popup
            clearButtons[agent] = clear
            chooseButtons[agent] = choose
            var rows: [NSView] = [header, start, folder]
            if agent != .shell { rows += modelRows(agent, index: i) }
            let list = SettingsList(rows)
            agentLists[agent] = list
            list.setAccessibilityElement(true)
            list.setAccessibilityRole(.group)
            list.setAccessibilityLabel(agent.displayName)
            page.addSection(nil, list)
        }

        controlSwitch.target = self
        controlSwitch.action = #selector(controlChanged(_:))
        controlSwitch.controlSize = .small
        controlSwitch.setAccessibilityLabel("Let agents and scripts control Corral")
        let control = SettingsRow(title: "Let agents and scripts control Corral", caption: Self.controlCaption,
                                  accessory: controlSwitch)
        for (toggle, action, label) in [(spawnNoteSwitch, #selector(spawnNoteChanged(_:)), "Add instructions to started sessions"),
                                        (measureSwitch, #selector(measureChanged(_:)), "Measure token use"),
                                        (controlAllSwitch, #selector(controlAllChanged(_:)), "Let sessions control every session"),
                                        (remoteIOSwitch, #selector(remoteIOChanged(_:)), "Allow file copies and port forwarding"),
                                        (quietSwitch, #selector(quietChanged(_:)), "Fewer notifications from started sessions")] {
            toggle.target = self
            toggle.action = action
            toggle.controlSize = .small
            toggle.setAccessibilityLabel(label)
        }
        let note = SettingsRow(title: "Add instructions to started sessions", caption: Self.spawnNoteCaption,
                               accessory: spawnNoteSwitch)
        spawnNoteField.cell?.usesSingleLineMode = false
        spawnNoteField.cell?.isScrollable = false
        spawnNoteField.cell?.wraps = true
        spawnNoteField.target = self
        spawnNoteField.action = #selector(spawnNoteChanged(_:))
        (spawnNoteField.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
        spawnNoteField.setAccessibilityLabel("Instructions for started sessions")
        spawnNoteField.translatesAutoresizingMaskIntoConstraints = false
        // Its own row: the field's width comes from the row, its height is fixed (four lines).
        let noteText = NSView()
        noteText.translatesAutoresizingMaskIntoConstraints = false
        noteText.addSubview(spawnNoteField)
        NSLayoutConstraint.activate([
            spawnNoteField.topAnchor.constraint(equalTo: noteText.topAnchor, constant: 10),
            spawnNoteField.bottomAnchor.constraint(equalTo: noteText.bottomAnchor, constant: -10),
            spawnNoteField.leadingAnchor.constraint(equalTo: noteText.leadingAnchor, constant: SettingsRow.padding),
            spawnNoteField.trailingAnchor.constraint(equalTo: noteText.trailingAnchor, constant: -SettingsRow.padding),
            spawnNoteField.heightAnchor.constraint(equalToConstant: 64),
        ])
        let measure = SettingsRow(title: "Measure token use", caption: Self.measureCaption, accessory: measureSwitch)
        let all = SettingsRow(title: "Let sessions control every session", caption: Self.controlAllCaption, accessory: controlAllSwitch)
        tidyPopup.addItems(withTitles: Self.tidyChoices.map(\.title))
        tidyPopup.target = self
        tidyPopup.action = #selector(tidyChanged(_:))
        tidyPopup.setAccessibilityLabel("Close started sessions when done")
        tidyPopup.toolTip = "Corral also removes the folders it made for them, once they are empty."
        tidyPopup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        let tidy = SettingsRow(title: "Close started sessions when done", caption: Self.tidyCaption, accessory: tidyPopup)
        gatePopup.addItems(withTitles: Self.gateChoices.map(\.1))
        gatePopup.target = self
        gatePopup.action = #selector(gateChanged(_:))
        gatePopup.setAccessibilityLabel("Requests that skip permission prompts")
        gatePopup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        let gate = SettingsRow(title: SessionManager.gateTitle, caption: Self.gateCaption, accessory: gatePopup)
        let quiet = SettingsRow(title: "Fewer notifications from started sessions", caption: Self.quietCaption, accessory: quietSwitch)
        let remoteIO = SettingsRow(title: "Allow file copies and port forwarding",
                                   caption: "Programs on this Mac can then use corral cp and corral forward with your connected servers. Programs on a server can't use them.",
                                   accessory: remoteIOSwitch)
        page.addSection("Command line", SettingsList([control, remoteIO, all, gate, note, noteText, tidy, quiet, measure]))
        return page
    }

    /// A field per tier, and the tier sessions start on without one named.
    private func modelRows(_ agent: AgentKind, index: Int) -> [NSView] {
        let fields = ModelTier.allCases.enumerated().map { t, tier -> ModelField in
            let field = ModelField()
            field.tag = index * ModelTier.allCases.count + t
            field.target = self
            field.action = #selector(modelChanged(_:))
            (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = true
            field.toolTip = "\(agent.displayName) model for \(tier.rawValue) work"
            field.setAccessibilityLabel("\(agent.displayName) \(tier.rawValue) model")
            field.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
            return field
        }
        modelFields[agent] = fields
        let rows = zip(Self.modelTitles, fields).map { SettingsRow(title: $0, accessory: $1) }

        let popup = Dropdown()
        popup.addItems(withTitles: [Self.agentDefaultModel, "Easy tasks", "Medium tasks", "Hard tasks"])
        popup.tag = index
        popup.target = self
        popup.action = #selector(standardModelChanged(_:))
        popup.toolTip = "Model for new \(agent.displayName) sessions"
        popup.setAccessibilityLabel("Model for new \(agent.displayName) sessions")
        popup.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        standardModelPopups[agent] = popup
        return rows + [SettingsRow(title: "Model for new sessions", accessory: popup)]
    }

    static func searchCaption() -> String {
        "This lets you search all your conversations with "
            + (KeyHint.string(for: #selector(MainWindowController.searchSessions(_:))) ?? "Search All Sessions")
            + ". It updates itself. Rebuild it if results are missing or old."
    }

    func integrationCaption(_ agent: AgentKind) -> String {
        let paths = manager.env.integrationPaths
        switch agent {
        case .shell:
            return "This is your login shell, \(URL(fileURLWithPath: manager.env.loginShell).lastPathComponent)."
        case .claude:
            return "Hooks tell Corral when Claude Code works, needs you or is done. Corral adds them to "
                + "\(RelativeTime.abbreviatePath(paths.claudeSettings.path)) and makes a backup first."
        case .codex:
            return "Hooks tell Corral when Codex works, needs you or is done. Corral adds them to "
                + "\(RelativeTime.abbreviatePath(paths.codexHooks.path)). Then approve them in Codex with /hooks."
        case .opencode:
            return "A plugin tells Corral when OpenCode works, needs you or is done. Corral adds it to "
                + "\(RelativeTime.abbreviatePath(paths.opencodePluginDir.path))."
        case .pi:
            return "An extension tells Corral when PI works, needs you or is done. Corral adds it to "
                + "\(RelativeTime.abbreviatePath(paths.piExtensionDir.path))."
        }
    }

    private func buildShortcuts(_ store: ShortcutStore) -> SettingsPage {
        let m = manager
        let places = ShortcutSettingsView.Places(
            servers: m.workspace.settings.hosts.map { ($0.id, $0.name) },
            current: { agent in
                let d = m.workspace.defaults(for: agent)
                if d.askWhere == true { return .ask }
                return d.host.map { .server($0) } ?? .thisMac
            },
            set: { agent, place in
                var d = m.workspace.defaults(for: agent)
                switch place {
                case .thisMac: (d.host, d.askWhere) = (nil, nil)
                case .server(let id): (d.host, d.askWhere) = (id, nil)
                case .ask: (d.host, d.askWhere) = (nil, true)
                }
                m.setAgentDefaults(d, for: agent)
            })
        let view = ShortcutSettingsView(store: store, places: places)
        shortcutsView = view
        shortcutServers = shortcutKey()
        let page = SettingsPage(title: SettingsPane.shortcuts.title, subtitle: SettingsPane.shortcuts.subtitle,
                                accessory: view.restoreButton)
        page.add(view, after: 0)
        return page
    }

    /// The servers the Shortcuts page's choices were built with (id and name).
    private var shortcutServers: [String] = []

    /// What the Shortcuts page lists beyond the menu's fixed commands: servers and applications.
    private func shortcutKey() -> [String] {
        manager.workspace.settings.hosts.map { "\($0.id) \($0.name)" }
            + (shortcuts?.actions ?? []).filter { $0.id.hasPrefix(ShortcutStore.appPrefix) }.map { "\($0.id) \($0.title)" }
    }

    /// Servers or applications added, renamed or removed: the page is built again in place.
    private func rebuildShortcutsIfChoicesChanged() {
        guard let shortcuts, let old = pages[.shortcuts], shortcutKey() != shortcutServers,
              let card = old.superview else { return }
        let page = buildShortcuts(shortcuts)
        page.isHidden = old.isHidden
        card.addSubview(page)
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: card.topAnchor, constant: 1),
            page.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -1),
            page.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 1),
            page.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -1),
        ])
        old.removeFromSuperview()
        pages[.shortcuts] = page
        applyTheme(animated: false)
    }

    private func buildTerminal() -> SettingsPage {
        let page = SettingsPage(title: SettingsPane.terminal.title, subtitle: SettingsPane.terminal.subtitle)
        button(configButton, #selector(openConfig(_:)))
        button(overridesButton, #selector(openOverrides(_:)))
        button(reloadButton, #selector(reloadConfig(_:)))
        configRow = SettingsRow(title: "Ghostty settings", caption: "", accessory: configButton)
        overridesRow = SettingsRow(title: "Settings for Corral only", caption: "", accessory: overridesButton)
        reloadRow = SettingsRow(title: "Reload settings", caption: "", accessory: reloadButton)
        page.addSection("Ghostty", SettingsList([configRow, overridesRow, reloadRow]), footnote: Self.terminalFootnote)
        shellLabel.font = Fonts.pageMono
        shellLabel.isSelectable = true
        let zsh = URL(fileURLWithPath: manager.env.loginShell).lastPathComponent == "zsh"
        let shell = SettingsRow(title: "Login shell",
                                caption: zsh ? "Corral starts agents directly in this shell."
                                    : "Corral types the agent's command into this shell. With zsh, it can start agents directly.",
                                accessory: shellLabel)
        page.addSection("Shell", SettingsList([shell]))
        return page
    }

    // MARK: Pages

    /// Switches to `pane`: the new page fades in and settles a few points up.
    func show(_ new: SettingsPane, animated: Bool) {
        guard let next = pages[new] else { return }
        if pane == .shortcuts, new != .shortcuts { shortcutsView?.endRecording() }
        let old = pages[pane]
        pane = new
        nav.select(new)
        guard old !== next else { return }
        old?.isHidden = true
        next.isHidden = false
        window?.makeFirstResponder(nil)
        if new == .agents { listModels() }
        if new == .agents { refreshIntegrations() } // The Skills pane can change installed copies.
        if new == .terminal { refreshTerminal() }
        if new == .notifications { notifications.refreshPermission() }
        if new == .servers { servers.refresh(); servers.loadSuggestions() }
        if new == .iphone { phones.refresh(); phones.checkRemoteLogin(); manager.refreshPhonesSeen() }
        if new == .skills { skills.appeared() }
        if animated, Motion.shouldAnimate(next), let layer = next.layer {
            layer.add(Motion.basic("opacity", from: 0, to: 1, duration: Motion.base), forKey: "in")
            if Motion.full {
                layer.add(Motion.spring("transform.translation.y", from: next.isFlipped ? -8 : 8, to: 0, duration: 0.3), forKey: "settle")
            }
        }
    }

    // MARK: Presenting and state

    func present(pane: SettingsPane? = nil) {
        // Hooks may have been added or removed outside Corral.
        manager.refreshIntegrations()
        refresh()
        refreshTerminal()
        refreshServer()
        notifications.refreshPermission()
        applyTheme(animated: false)
        let before = self.pane
        if let pane { show(pane, animated: false) }
        if self.pane == .servers { servers.loadSuggestions() }
        // show() did it when it switched to the page.
        if self.pane == .agents, before == .agents { listModels() }
        if self.pane == .iphone, before == .iphone { phones.checkRemoteLogin(); manager.refreshPhonesSeen() }
        placeWindow()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(nil)
        keyboard.reset()
    }

    /// Once per launch: the saved frame, else centered. Later presents leave the window where it is.
    func placeWindow() {
        guard let window, !positioned else { return }
        positioned = true
        // `force`: without it AppKit ignores saved frames of windows it thinks can't take them.
        if !window.setFrameUsingName(frameName, force: true) { window.center() }
        window.setFrameAutosaveName(frameName)
    }

    // MARK: Menu commands
    // Open-target menu items reach the front window's controller first: in Settings they change section and
    // search (they are the main window's sessions, panes and scrollback otherwise).

    @objc func selectSessionByNumber(_ sender: Any?) { keyboard.section(number: (sender as? NSMenuItem)?.tag ?? 0) }
    @objc func nextPane(_ sender: Any?) { keyboard.section(step: 1) }
    @objc func previousPane(_ sender: Any?) { keyboard.section(step: -1) }
    @objc func findInTerminal(_ sender: Any?) { search.begin() }

    func windowWillClose(_ notification: Notification) {
        shortcutsView?.endRecording()
        search.dismiss()
        // A model name still being typed is kept.
        window?.makeFirstResponder(nil)
    }

    /// Back from System Settings: notifications may have been allowed or turned off there.
    func windowDidBecomeKey(_ notification: Notification) {
        if pane == .notifications { notifications.refreshPermission() }
        if pane == .servers { servers.refresh() }
    }

    /// In the Dock it isn't visible and misses the changes, as when closed.
    func windowDidDeminiaturize(_ notification: Notification) {
        refresh()
        servers.refresh()
    }

    /// Runs on every `.structure` emit while the window shows: menus are rebuilt only when the folder
    /// list changed, so session-only changes (create, close, move) build no menus.
    func refresh() {
        let ws = manager.workspace
        // Folders in sidebar order; nesting shows as menu indentation.
        var entries: [(title: String, id: UUID?, depth: Int)] = [(Self.looseTitle, nil, 0)]
        func walk(_ items: [TreeItem], depth: Int) {
            for item in items {
                if case .folder(let id, let children) = item {
                    entries.append((ws.folders[id]?.name ?? "Folder", id, depth))
                    walk(children, depth: depth + 1)
                }
            }
        }
        walk(ws.listed(ws.tree), depth: 0)
        let signature = entries.map { "\($0.id?.uuidString ?? "-")|\($0.depth)|\($0.title)" }
        let rebuild = signature != folderSignature
        folderSignature = signature
        folderIds = entries.map(\.id)
        let r = Theme.ramp(.card)
        for agent in AgentKind.allCases {
            let d = ws.defaults(for: agent)
            if let path = pathLabels[agent] {
                let text = d.directory.map(RelativeTime.abbreviatePath) ?? Self.notSet
                if path.stringValue != text { path.stringValue = text }
                let font = d.directory == nil ? Self.placeholderFont : Fonts.pageMono
                if path.font != font { path.font = font }
                if path.toolTip != d.directory { path.toolTip = d.directory }
                let color = Self.pathColor(set: d.directory != nil, r)
                if path.textColor != color { path.textColor = color }
            }
            if let clear = clearButtons[agent], clear.isHidden != (d.directory == nil) { clear.isHidden = d.directory == nil }
            guard let popup = folderPopups[agent] else { continue }
            if rebuild {
                // Items are added directly: addItem(withTitle:) would merge folders that share a name.
                let menu = NSMenu()
                for e in entries {
                    let item = NSMenuItem(title: e.title, action: nil, keyEquivalent: "")
                    item.indentationLevel = e.depth
                    item.image = e.id == nil ? Self.looseImage : Self.folderImage
                    menu.addItem(item)
                }
                popup.menu = menu
            }
            let index = folderIds.firstIndex { $0 == d.folder } ?? 0
            if popup.indexOfSelectedItem != index { popup.selectItem(at: index) }
        }
        for (agent, fields) in modelFields {
            let models = ws.settings.models(for: agent)
            for (field, tier) in zip(fields, ModelTier.allCases)
            where field.currentEditor() == nil && field.stringValue != models[tier] {
                field.stringValue = models[tier]
            }
            let index = models.standard.flatMap(ModelTier.allCases.firstIndex(of:)).map { $0 + 1 } ?? 0
            if standardModelPopups[agent]?.indexOfSelectedItem != index { standardModelPopups[agent]?.selectItem(at: index) }
        }
        refreshIntegrations()
        refreshKeepAwake()
        refreshDiagnostics()
        refreshUpdates()
    }

    func refreshUpdates() {
        guard let updater else { return }
        let state: NSControl.StateValue = updater.automaticallyChecks ? .on : .off
        if autoUpdateSwitch.state != state { autoUpdateSwitch.state = state }
        updatesRow?.caption = UpdateText.caption(lastCheck: updater.lastCheck)
    }

    /// Paths in `secondary`; "Not set" in `tertiary`: it is the row's only "no directory" signal, so it keeps
    /// ≥ 3:1 (quaternary is decoration only, §2.3) and stays quieter than a path through its font and tone.
    static func pathColor(set: Bool, _ r: Ramp) -> NSColor { set ? r.secondary : r.tertiary }

    func refreshIntegrations() {
        let status = manager.integrations
        for agent in AgentKind.allCases where agent != .shell {
            let on = status.installed(agent)
            let present = manager.env.agentPresent(agent, manager.env.integrationPaths)
            let installed = manager.installedAgents.contains(agent)
            installButtons[agent]?.isHidden = on || !present
            installedLabels[agent]?.isHidden = !on
            agentHeaders[agent]?.caption = present || on ? integrationCaption(agent)
                : installed ? "Start \(agent.displayName) once on this Mac. Then you can install its hooks here."
                : Self.notInstalled
            if agent == .pi, let button = installButtons[agent] {
                let older = status.piHook == .older
                button.title = older ? "Update Hooks" : "Install Hooks"
                button.setAccessibilityLabel(older ? "Update PI status hooks" : "Install PI status hooks")
                if older {
                    button.isHidden = false
                    agentHeaders[agent]?.caption = "The Corral extension for PI is out of date. Update it, then restart PI."
                } else if status.piHook == .custom {
                    button.isHidden = true
                    agentHeaders[agent]?.caption = "PI already has a file corral.ts that isn't from Corral. Move that file, then install the hooks here."
                }
            }
            // Not on this Mac: hidden (with hooks still in its config: dimmed, so they can be removed).
            agentLists[agent]?.isHidden = !installed && !on
            agentLists[agent]?.alphaValue = installed ? 1 : Self.unavailableAlpha
            // Clear stays usable: a start directory set before the agent went away can still be removed.
            var controls: [NSControl?] = [chooseButtons[agent], folderPopups[agent], standardModelPopups[agent]]
            controls += modelFields[agent] ?? []
            for control in controls { control?.isEnabled = installed }
        }
        let control: NSControl.StateValue = manager.workspace.settings.control ? .on : .off
        if controlSwitch.state != control { controlSwitch.state = control }
        let settings = manager.workspace.settings
        let noteOn: NSControl.StateValue = settings.spawnNoteOn ? .on : .off
        if spawnNoteSwitch.state != noteOn { spawnNoteSwitch.state = noteOn }
        if spawnNoteField.currentEditor() == nil, spawnNoteField.stringValue != settings.spawnNote {
            spawnNoteField.stringValue = settings.spawnNote
        }
        spawnNoteField.isEnabled = settings.spawnNoteOn
        remoteIOSwitch.isEnabled = settings.control
        gatePopup.isEnabled = settings.control
        bots.refresh()
        let gate = Self.gateChoices.firstIndex { $0.0 == settings.unrestrictedSpawn } ?? 0
        if gatePopup.indexOfSelectedItem != gate { gatePopup.selectItem(at: gate) }
        remoteIOSwitch.state = settings.allowRemoteIO ? .on : .off
        let all: NSControl.StateValue = settings.controlAll ? .on : .off
        if controlAllSwitch.state != all { controlAllSwitch.state = all }
        let tidy = Self.tidyChoices.firstIndex { $0.minutes == settings.tidyMinutes } ?? 0
        if tidyPopup.indexOfSelectedItem != tidy { tidyPopup.selectItem(at: tidy) }
        let quiet: NSControl.StateValue = settings.quietSpawned ? .on : .off
        if quietSwitch.state != quiet { quietSwitch.state = quiet }
        let measuring: NSControl.StateValue = settings.measure ? .on : .off
        if measureSwitch.state != measuring { measureSwitch.state = measuring }
        refreshSkillButtons()
        shortcutsView?.setUnavailable(Set(AgentKind.allCases.filter { !manager.offeredAgents.contains($0) }
            .map { NSStringFromSelector($0.newSessionAction) }))
    }

    private func refreshSkillButtons() {
        for (target, button) in skillButtons {
            let on = manager.env.skillHome.map { AgentSkill.isInstalled(target, home: $0, claudeDir: claudeDir, piDir: piDir) } ?? false
            button.isHidden = on
            skillLabels[target]?.isHidden = !on
            let busy = manager.skills.isChanging(.init(device: .mac, agent: target.rawValue, name: AgentSkill.name))
            button.isEnabled = manager.env.skillHome != nil && !busy
            disableSkillButtons[target]?.isEnabled = !busy
        }
    }

    static let keepAwakeCaption = "The Mac stays awake while a session or background job is working. It can sleep while they wait "
        + "for you, and when you close the lid."
    static let keepDisplayCaption = "The display doesn't turn off, lock or show a screen saver while an agent works."
    static let keepRunningCaption = "Your sessions keep running when Corral quits, updates or crashes. Sessions that are open now "
        + "change over when Corral restarts."
    static let diagnosticsCaption = "Turn this on to find the cause of display problems. Corral then writes repairs to the Console app "
        + "(search for “Corral”) and allows the command corral debug."

    /// The switch, and while it holds the Mac awake, how many agents are working.
    func refreshKeepAwake() {
        let on = manager.workspace.settings.keepAwake
        let state: NSControl.StateValue = on ? .on : .off
        if keepAwakeSwitch.state != state { keepAwakeSwitch.state = state }
        let display: NSControl.StateValue = manager.workspace.settings.keepDisplayOn ? .on : .off
        if keepDisplaySwitch.state != display { keepDisplaySwitch.state = display }
        keepDisplaySwitch.isEnabled = on
        keepDisplayRow?.alphaValue = on ? 1 : Self.unavailableAlpha
        var caption = Self.keepAwakeCaption
        if on, manager.isKeepingAwake {
            let n = manager.workingAgents
            caption = "Awake now: \(n) agent\(n == 1 ? " is" : "s are") working. " + caption
        }
        keepAwakeRow?.caption = caption
    }

    func refreshDiagnostics() {
        let on: NSControl.StateValue = manager.workspace.settings.diagnostics ? .on : .off
        if diagnosticsSwitch.state != on { diagnosticsSwitch.state = on }
        let keep: NSControl.StateValue = manager.workspace.settings.keepSessionsRunning ? .on : .off
        if keepRunningSwitch.state != keep { keepRunningSwitch.state = keep }
        let bar: NSControl.StateValue = manager.workspace.settings.menuBarIcon ? .on : .off
        if menuBarSwitch.state != bar { menuBarSwitch.state = bar }
        let icon = manager.workspace.settings.appIcon
        if appIconView.image == nil || appIconView.toolTip != DockIcon.name(icon) {
            appIconView.image = DockIcon.image(icon, side: 30) ?? DockIcon.shipped(30)
            appIconView.toolTip = DockIcon.name(icon)
        }
        let side = manager.workspace.settings.sidebarOnRight ? 1 : 0
        if sidebarSidePopup.indexOfSelectedItem != side { sidebarSidePopup.selectItem(at: side) }
        let minutes = manager.workspace.settings.undoCloseMinutes
        let undo = Self.undoCloseChoices.firstIndex { $0.minutes >= minutes } ?? Self.undoCloseChoices.count - 1
        if undoClosePopup.indexOfSelectedItem != undo { undoClosePopup.selectItem(at: undo) }
        undoClosePopup.isEnabled = keep == .on
        // Sessions start in the server through the zsh launch; another login shell can't use it (but can
        // still turn it off).
        let zsh = AgentLaunch.supportsDirect(shell: manager.env.loginShell)
        keepRunningSwitch.isEnabled = manager.env.serverBinary != nil && (zsh || keep == .on)
        keepRunningRow?.caption = zsh ? Self.keepRunningCaption : "This needs zsh as your login shell."
        if window?.isVisible == true { refreshServer() }
    }

    /// Asks the server (off the main thread), so only while the window shows.
    func refreshServer() {
        manager.serverState { [weak self] state in
            self?.serverRow?.caption = Self.serverCaption(state)
            self?.restartServerButton.isEnabled = state != nil
        }
    }

    static func serverCaption(_ state: (sessions: Int, memoryMB: Double)?) -> String {
        guard let state else { return "Not running. It starts with your first background session and stops one minute after the last one ends." }
        let n = state.sessions
        let running = "Running: \(n) session\(n == 1 ? "" : "s"), \(max(1, Int(state.memoryMB.rounded()))) MB."
        return n == 0 ? running : running + " If you restart it, \(n == 1 ? "this session starts" : "these sessions start") again. Agents continue their conversation."
    }

    /// Config paths can appear or go away while the window is closed: read when the page shows.
    func refreshTerminal() {
        let config = ghosttyConfigPath()
        let exists = !config.isEmpty && FileManager.default.fileExists(atPath: config)
        configRow?.caption = exists ? RelativeTime.abbreviatePath(config) : "You have no Ghostty settings file yet, so Ghostty's defaults apply."
        configButton.title = exists ? "Open" : "Create"
        let overrides = FileManager.default.fileExists(atPath: overridesURL.path)
        overridesRow?.caption = RelativeTime.abbreviatePath(overridesURL.path)
            + (overrides ? "\nIn Corral, this file overrides your Ghostty settings." : " (not created yet)\nIn Corral, this file overrides your Ghostty settings.")
        overridesButton.title = overrides ? "Open" : "Create"
        let hint = KeyHint.string(for: #selector(AppDelegate.reloadGhosttyConfig(_:))).map { " (\($0))" } ?? ""
        reloadRow?.caption = "Apply changes in these files to all open terminals\(hint)."
        shellLabel.stringValue = RelativeTime.abbreviatePath(manager.env.loginShell)
    }

    // MARK: Theme

    @objc private func themeChanged() { MainActor.assumeIsolated { applyTheme(animated: true) } }

    /// Recolors the window from `Theme.tokens`. Animated: one crossfade snapshot (M31), added before recoloring.
    func applyTheme(animated: Bool) {
        let t = Theme.tokens, r = t.ramp(.card)
        if animated, Motion.shouldAnimate(root), let layer = root.layer {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.25
            fade.timingFunction = Motion.std
            layer.add(fade, forKey: "theme")
        }
        window?.backgroundColor = t.chrome
        window?.appearance = t.chromeAppearance
        card.appearance = t.cardAppearance
        for page in pages.values { page.applyColors() }
        for (agent, path) in pathLabels {
            path.textColor = Self.pathColor(set: manager.workspace.defaults(for: agent).directory != nil, r)
        }
        for v in Array(installedLabels.values) + Array(skillLabels.values) {
            for sub in (v as? NSStackView)?.arrangedSubviews ?? [] {
                (sub as? NSTextField)?.textColor = t.status.done.fill
                (sub as? NSImageView)?.contentTintColor = t.status.done.fill
            }
        }
        for row in allRows { row.applyColors() }
        shellLabel.textColor = r.secondary
        notifications.applyTheme()
        servers.applyTheme()
        skills.applyTheme()
        shortcutsView?.applyTheme()
        root.needsDisplay = true
        card.needsDisplay = true
        for item in nav.items { item.refresh() }
        for tile in tiles.values { tile.needsDisplay = true }
        search.results.applyTheme()
        keyboard.render(scroll: false)
    }

    private var allRows: [SettingsRow] {
        pages.values.flatMap { $0.lists.flatMap { $0.rows.compactMap { $0 as? SettingsRow } } }
    }

    // MARK: Actions

    private func agent(_ sender: NSControl) -> AgentKind { AgentKind.allCases[sender.tag] }

    @objc func keepAwakeChanged(_ sender: NSSwitch) {
        manager.setKeepAwake(sender.state == .on)
    }

    @objc func keepDisplayChanged(_ sender: NSSwitch) {
        manager.setKeepDisplayOn(sender.state == .on)
    }

    /// Quits and opens Corral again (AppDelegate); open sessions then start in the server.
    var restartApp: () -> Void = {}

    @objc func menuBarChanged(_ sender: NSSwitch) { manager.setMenuBarIcon(sender.state == .on) }

    @objc func chooseAppIcon(_ sender: Any?) { DockIcon.choose(manager, on: window) }

    @objc func sidebarSideChanged(_ sender: NSPopUpButton) {
        manager.setSidebarOnRight(sender.indexOfSelectedItem == 1)
    }

    @objc func undoCloseChanged(_ sender: NSPopUpButton) {
        manager.setUndoCloseMinutes(Self.undoCloseChoices[max(0, sender.indexOfSelectedItem)].minutes)
    }

    @objc func keepRunningChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        manager.setKeepSessionsRunning(on)
        if on {
            guard manager.usesServer, manager.live.keys.contains(where: manager.endsWithApp) else { return }
            let alert = NSAlert("Restart Corral?", "Your open sessions then start again in the background. Agents continue their conversation. Shells start new.", buttons: ["Restart", "Later"])
            Presenter.alert(alert, window) { [weak self] response in
                if response == .alertFirstButtonReturn { self?.restartApp() }
            }
            return
        }
        let n = manager.serverSessionsLive.count
        guard !on, n > 0 else { return }
        // Off is for sessions started from now on; the ones already in the server are asked about.
        let it = n == 1 ? "it" : "them"
        let alert = NSAlert("\(n) session\(n == 1 ? " runs" : "s run") in the background",
                            "Keep \(it) running until you close \(it), or end \(it) now and continue in Corral. Agents continue their "
                                + "conversation. Shells start new.", buttons: ["Keep Running", "End and Continue in Corral"])
        Presenter.alert(alert, window) { [weak self] response in
            guard response == .alertSecondButtonReturn else { return }
            self?.manager.endServerSessions()
            self?.refreshServer()
        }
    }

    /// Asks the server for its sessions first: the caption's count can be stale.
    @objc func restartServer(_ sender: Any?) {
        manager.serverState { [weak self] state in self?.confirmRestart(sessions: state?.sessions ?? 0) }
    }

    private func confirmRestart(sessions n: Int) {
        let restart: () -> Void = { [weak self] in
            self?.manager.restartServer {
                // Again once the panes have started the next one (while the setting is on).
                self?.refreshServer()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self?.refreshServer() }
            }
        }
        guard n > 0 else { return restart() }
        let alert = NSAlert("Restart the background server?", ServerRestart.text(sessions: n), buttons: ["Restart", "Cancel"])
        Presenter.alert(alert, window) { response in
            if response == .alertFirstButtonReturn { restart() }
        }
    }

    @objc func diagnosticsChanged(_ sender: NSSwitch) {
        manager.setDiagnostics(sender.state == .on)
    }

    @objc func autoUpdateChanged(_ sender: NSSwitch) {
        updater?.automaticallyChecks = sender.state == .on
        refreshUpdates()
    }

    @objc func checkForUpdatesNow(_ sender: Any?) { updater?.checkForUpdates() }

    @objc func rebuildIndex(_ sender: Any?) {
        rebuildButton.title = "Rebuilding…"
        rebuildButton.isEnabled = false
        manager.refreshIndex([.claude, .opencode, .pi, .codex]) { [weak self] in
            self?.rebuildButton.title = "Rebuild Now"
            self?.rebuildButton.isEnabled = true
        }
    }

    private var piDir: URL { manager.env.integrationPaths.piExtensionDir.deletingLastPathComponent() }
    private var claudeDir: URL { manager.env.integrationPaths.claudeSettings.deletingLastPathComponent() }

    @objc func controlChanged(_ sender: NSSwitch) {
        manager.setControl(sender.state == .on)
    }

    /// The switch or the text; an emptied text goes back to the suggestion.
    @objc func spawnNoteChanged(_ sender: Any?) {
        let text = spawnNoteField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        manager.setSpawnNote(on: spawnNoteSwitch.state == .on, text: text.isEmpty ? AppSettings.defaultSpawnNote : text)
        refreshIntegrations()
    }

    @objc func remoteIOChanged(_ sender: NSSwitch) {
        manager.setAllowRemoteIO(sender.state == .on)
    }

    @objc func controlAllChanged(_ sender: NSSwitch) {
        manager.setControlAll(sender.state == .on)
    }

    @objc func gateChanged(_ sender: NSPopUpButton) {
        guard Self.gateChoices.indices.contains(sender.indexOfSelectedItem) else { return }
        manager.setUnrestrictedSpawn(Self.gateChoices[sender.indexOfSelectedItem].0)
    }

    static let undoCloseCaption = "An agent session on this Mac keeps running for this long after you close it. Undo Close brings it back."
    static let keepClosedCaption = "Corral removes the oldest sessions from the Closed list first. "
        + "Your conversations with agents stay on your Mac, and you can still search them."

    static let customTitle = "Custom…"

    /// Lists `choices` (plus `value` when set some other way), then Custom…, and selects `value`.
    private func fill(_ popup: NSPopUpButton, _ choices: [Int?], _ value: Int?, _ shown: inout [Int?], _ title: (Int?) -> String) {
        let list = choices.contains(value) ? choices : choices + [value]
        if list != shown {
            shown = list
            popup.removeAllItems()
            popup.addItems(withTitles: list.map(title))
            popup.menu?.addItem(.separator())
            popup.addItem(withTitle: Self.customTitle)
        }
        if let i = list.firstIndex(of: value), popup.indexOfSelectedItem != i { popup.selectItem(at: i) }
    }

    /// The popup's value: a listed one, or (Custom…) a number typed in; nil when cancelled.
    private func chosen(_ popup: NSPopUpButton, _ shown: [Int?], unit: String, done: @escaping (Int?) -> Void) -> Int?? {
        if shown.indices.contains(popup.indexOfSelectedItem) { return .some(shown[popup.indexOfSelectedItem]) }
        guard popup.titleOfSelectedItem == Self.customTitle else { return nil }
        let field = BoxField()
        field.placeholderString = unit
        field.frame = NSRect(x: 0, y: 0, width: 200, height: FieldBox.height)
        let alert = NSAlert(popup.accessibilityLabel() ?? "Custom", "Enter a whole number of \(unit).", buttons: ["OK", "Cancel"])
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        Presenter.alert(alert, window) { answer in
            let n = Int(field.stringValue.trimmingCharacters(in: .whitespaces)).flatMap { $0 > 0 ? $0 : nil }
            done(answer == .alertFirstButtonReturn ? n : nil)
        }
        return nil
    }

    func refreshKeepClosed() {
        let current = manager.workspace.settings.keepClosed
        fill(keepForPopup, Self.keepDaysChoices, current.days, &keepDaysShown, Self.daysTitle)
        fill(keepAtMostPopup, Self.keepCountChoices, current.count, &keepCountShown, Self.countTitle)
    }

    static let copyLimitCaption = "Corral copies them to this Mac, so that search and Continue Here work offline. At the limit "
        + "for a server, Corral stops copying. It deletes nothing."

    func refreshCopyLimit() {
        fill(copyLimitPopup, Self.copyLimitChoices, manager.workspace.settings.mirrorLimitGB, &copyLimitShown, Self.gigabytesTitle)
    }

    @objc func copyLimitChanged(_ sender: NSPopUpButton) {
        let apply: (Int?) -> Void = { [weak self] gb in self?.manager.setMirrorLimit(gigabytes: gb) }
        let typed: (Int?) -> Void = { [weak self] gb in
            if let gb { apply(gb) }
            self?.refreshCopyLimit()
        }
        if let gb = chosen(copyLimitPopup, copyLimitShown, unit: "gigabytes", done: typed) { apply(gb) }
    }

    /// Asks first when the choice forgets closed sessions now.
    @objc func keepClosedChanged(_ sender: NSPopUpButton) {
        let current = manager.workspace.settings.keepClosed
        let days = sender === keepForPopup
        let typed: (Int?) -> Void = { [weak self] n in
            guard let self else { return }
            guard let n else { return self.refreshKeepClosed() }
            self.applyKeepClosed(days ? KeepClosed(count: current.count, days: n) : KeepClosed(count: n, days: current.days))
        }
        let value = days ? chosen(keepForPopup, keepDaysShown, unit: "days", done: typed)
                         : chosen(keepAtMostPopup, keepCountShown, unit: "sessions", done: typed)
        guard let value else { return }
        applyKeepClosed(days ? KeepClosed(count: current.count, days: value) : KeepClosed(count: value, days: current.days))
    }

    private func applyKeepClosed(_ keep: KeepClosed) {
        let n = manager.workspace.pastKeeping(keep).count
        guard n > 0 else {
            manager.setKeepClosed(keep)
            return refreshKeepClosed()
        }
        let alert = NSAlert(n == 1 ? "Forget 1 closed session?" : "Forget \(n) closed sessions?",
                            "Corral removes them from the Closed list. Your conversations with agents stay on your Mac, and you can still search them.",
                            buttons: ["Forget", "Cancel"])
        Presenter.alert(alert, window) { [weak self] answer in
            guard let self else { return }
            if answer == .alertFirstButtonReturn { self.manager.setKeepClosed(keep) }
            self.refreshKeepClosed()
        }
    }

    @objc func tidyChanged(_ sender: NSPopUpButton) {
        manager.setTidyMinutes(Self.tidyChoices[max(0, sender.indexOfSelectedItem)].minutes)
    }

    @objc func quietChanged(_ sender: NSSwitch) {
        manager.setQuietSpawned(sender.state == .on)
    }

    @objc func measureChanged(_ sender: NSSwitch) {
        manager.setMeasure(sender.state == .on)
    }

    @objc func installSkill(_ sender: NSButton) {
        guard manager.env.skillHome != nil, let target = skillButtons.first(where: { $0.value === sender })?.key else { return }
        sender.isEnabled = false
        manager.skills.installCorralSkill(for: target) { [weak self, weak manager] error in
            if let error {
                manager?.env.alert("Couldn't install the \(target.title) skill", error)
            } else {
                manager?.setControl(true)
            }
            self?.refreshIntegrations()
        }
    }

    @objc func disableSkill(_ sender: NSButton) {
        guard let target = disableSkillButtons.first(where: { $0.value === sender })?.key else { return }
        sender.isEnabled = false
        manager.skills.setEnabled(.mac, agent: target.rawValue, name: AgentSkill.name, false) { [weak self] error in
            if let error { self?.manager.env.alert("Couldn't disable the \(target.title) skill", error) }
            self?.refreshIntegrations()
        }
    }

    private func listModels() {
        for (agent, fields) in modelFields where manager.installedAgents.contains(agent) {
            manager.loadModels(agent) { list in fields.forEach { $0.offerModels(list) } }
        }
    }

    @objc func modelChanged(_ sender: ModelField) {
        let tiers = ModelTier.allCases
        let agent = AgentKind.allCases[sender.tag / tiers.count]
        var models = manager.workspace.settings.models(for: agent)
        models[tiers[sender.tag % tiers.count]] = sender.model
        manager.setModels(models, for: agent)
    }

    @objc func standardModelChanged(_ sender: NSPopUpButton) {
        let agent = self.agent(sender)
        var models = manager.workspace.settings.models(for: agent)
        models.standard = sender.indexOfSelectedItem == 0 ? nil : ModelTier.allCases[sender.indexOfSelectedItem - 1]
        manager.setModels(models, for: agent)
    }

    @objc func installIntegration(_ sender: NSButton) {
        let kind = agent(sender)
        let paths = manager.env.integrationPaths
        do {
            switch kind {
            case .shell: return
            case .claude: _ = try Integrations.installClaude(settingsURL: paths.claudeSettings)
            case .codex: try Integrations.updateCodex(hooksURL: paths.codexHooks)
            case .opencode: try Integrations.installOpenCode(pluginDir: paths.opencodePluginDir)
            case .pi: try Integrations.installPi(extensionDir: paths.piExtensionDir, upgrade: manager.integrations.piHook == .older)
            }
            manager.setHooksRemoved(kind, false)
        } catch {
            manager.env.alert("Couldn't install the \(kind.displayName) hooks", error.localizedDescription)
        }
        manager.refreshIntegrations()
    }

    /// Asks first: without hooks the sidebar reads that agent's status from the terminal only.
    @objc func removeIntegration(_ sender: NSButton) {
        let kind = agent(sender)
        guard kind != .shell else { return }
        let alert = NSAlert("Remove the \(kind.displayName) status hooks?", Self.removeText(kind), buttons: ["Remove", "Cancel"])
        Presenter.alert(alert, window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn, let self else { return }
            let paths = self.manager.env.integrationPaths
            do {
                switch kind {
                case .shell: return
                case .claude: _ = try Integrations.uninstallClaude(settingsURL: paths.claudeSettings)
                case .codex: try Integrations.updateCodex(hooksURL: paths.codexHooks, remove: true)
                case .opencode: try Integrations.uninstallOpenCode(pluginDir: paths.opencodePluginDir)
                case .pi: try Integrations.uninstallPi(extensionDir: paths.piExtensionDir)
                }
                self.manager.setHooksRemoved(kind, true)
            } catch {
                self.manager.env.alert("Couldn't remove the \(kind.displayName) hooks", error.localizedDescription)
            }
            self.manager.refreshIntegrations()
        }
    }

    static func removeText(_ agent: AgentKind) -> String {
        "Without hooks, Corral guesses \(agent.displayName)'s status from the terminal. That is less exact. "
            + "Open sessions keep the hooks until they restart."
            + (agent == .claude ? " Corral makes a backup of your Claude Code settings first." : "")
    }

    @objc func openConfig(_ sender: Any?) {
        var path = ghosttyConfigPath()
        if path.isEmpty {
            path = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/ghostty/config").path
        }
        openCreating(URL(fileURLWithPath: path), header: "# Ghostty config: https://ghostty.org/docs/config\n")
    }

    @objc func openOverrides(_ sender: Any?) {
        openCreating(overridesURL, header: "# Ghostty settings for Corral only, loaded after your Ghostty config.\n"
            + "# Same format as Ghostty's config: https://ghostty.org/docs/config\n")
    }

    /// Opens `url` in the default editor, creating it (and its folder) with `header` first if needed.
    private func openCreating(_ url: URL, header: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            do {
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try header.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                manager.env.alert("Couldn't create \(RelativeTime.abbreviatePath(url.path))", error.localizedDescription)
                return
            }
        }
        manager.env.openURL(url)
        refreshTerminal()
    }

    @objc func reloadConfig(_ sender: Any?) { manager.reloadTerminalConfig() }

    @objc func chooseDirectory(_ sender: NSButton) {
        let kind = agent(sender)
        Presenter.chooseDirectory(start: manager.workspace.defaults(for: kind).directory, prompt: "Use as Default",
                                  message: "Directory new \(kind.displayName) sessions start in", window: window) { [weak self] url in
            guard let self, let url else { return }
            var d = self.manager.workspace.defaults(for: kind)
            d.directory = url.path
            self.manager.setAgentDefaults(d, for: kind)
        }
    }

    @objc func clearDirectory(_ sender: NSButton) {
        let kind = agent(sender)
        var d = manager.workspace.defaults(for: kind)
        d.directory = nil
        manager.setAgentDefaults(d, for: kind)
    }

    @objc func folderChanged(_ sender: NSPopUpButton) {
        let kind = agent(sender)
        var d = manager.workspace.defaults(for: kind)
        let i = sender.indexOfSelectedItem
        d.folder = i >= 0 && i < folderIds.count ? folderIds[i] : nil
        manager.setAgentDefaults(d, for: kind)
    }
}
