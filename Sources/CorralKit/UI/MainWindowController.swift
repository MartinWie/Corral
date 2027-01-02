import AppKit
import CorralCore

/// Split view whose divider is a 1 pt gap: the chrome drawn by the split view's layer shows through.
final class CorralSplitView: NSSplitView {
    override var dividerThickness: CGFloat { 1 }
    override var dividerColor: NSColor { .clear }
    override func drawDivider(in rect: NSRect) {}
}

/// Main window: sidebar (sessions) + terminal card on one themed chrome surface.
/// Menu and toolbar actions land here.
final class MainWindowController: NSWindowController, NSWindowDelegate, NSPopoverDelegate, SessionUI, SidebarDelegate {
    let manager: SessionManager
    let split = NSSplitViewController()
    let sidebar: SidebarViewController
    let container: TerminalContainerViewController
    lazy var searchPanel = SearchPanelController(manager: manager)
    private(set) lazy var toolbarDelegate = ToolbarDelegate(owner: self)
    var attentionView: AttentionToolbarView { toolbarDelegate.attention }
    var sidebarItem: NSSplitViewItem? { split.splitViewItems.first { $0.viewController === sidebar } }
    /// nil until the first occlusion/hide notification, so that one always reaches the sidebar.
    private(set) var loopsPaused: Bool?
    private var appearanceObservation: NSKeyValueObservation?

    static let sidebarWidth = (min: CGFloat(220), default: CGFloat(260), max: CGFloat(420))
    /// Tests that rely on saved frames use names of their own.
    static var autosavePrefix = "Corral"
    static var splitAutosaveName: String { autosavePrefix + "Split" }
    /// The split view saves its subviews' frames by position, so each side keeps its own: the left
    /// layout's frames on a right sidebar would give the card the sidebar's width.
    static func splitAutosaveName(sidebarOnRight: Bool) -> String {
        sidebarOnRight ? splitAutosaveName + "Right" : splitAutosaveName
    }
    static var frameAutosaveName: String { autosavePrefix + "Main" }

    init(manager: SessionManager) {
        self.manager = manager
        sidebar = SidebarViewController(manager: manager)
        container = TerminalContainerViewController(manager: manager)
        Theme.update(background: manager.terminals.backgroundColor, foreground: manager.terminals.foregroundColor,
                     windowTheme: manager.terminals.windowTheme)
        let t = Theme.tokens
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "Corral"
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unifiedCompact // not .unified: keeps terminal rows
        window.backgroundColor = t.chrome
        window.appearance = t.chromeAppearance // per window; never NSApp (GhosttyRuntime reads it)
        // Read now, autosave only at the end: with autosave on, assigning the content controller below
        // saves its tiny fitting frame over the user's.
        let savedFrame = UserDefaults.standard.string(forKey: "NSWindow Frame \(Self.frameAutosaveName)")
        window.tabbingMode = .disallowed
        super.init(window: window)
        window.delegate = self

        // Custom split view before the controller's view loads.
        let splitView = CorralSplitView()
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        split.splitView = splitView
        let sideItem = NSSplitViewItem(viewController: sidebar) // not sidebarWithViewController: no glass
        sideItem.canCollapse = true
        sideItem.minimumThickness = Self.sidebarWidth.min
        sideItem.maximumThickness = Self.sidebarWidth.max
        sideItem.holdingPriority = NSLayoutConstraint.Priority(260)
        sideItem.collapseBehavior = .preferResizingSiblingsWithFixedSplitView
        sideItem.titlebarSeparatorStyle = .none
        let mainItem = NSSplitViewItem(viewController: container)
        mainItem.titlebarSeparatorStyle = .none
        let onRight = manager.workspace.settings.sidebarOnRight
        for item in onRight ? [mainItem, sideItem] : [sideItem, mainItem] { split.addSplitViewItem(item) }
        let autosaveName = Self.splitAutosaveName(sidebarOnRight: onRight)
        let hasSavedSplit = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(autosaveName)") != nil
        splitView.autosaveName = autosaveName
        window.contentViewController = split
        window.minSize = NSSize(width: 720, height: 420) // after the content controller, which resets it
        split.view.wantsLayer = true // drawn chrome, so snapshots see it
        splitView.wantsLayer = true
        // contentViewController resizes the window to the content's fitting size (tiny): first launch
        // gets the default size; later launches restore the saved frame.
        if let savedFrame {
            window.setFrame(from: savedFrame)
        } else {
            window.setContentSize(NSSize(width: 1280, height: 820))
            window.center()
        }
        window.setFrameAutosaveName(Self.frameAutosaveName)
        if !hasSavedSplit {
            split.view.layoutSubtreeIfNeeded()
            setSidebarWidth(Self.sidebarWidth.default)
        }
        container.sidebarOnRight = onRight
        container.sidebarCollapsed = sideItem.isCollapsed
        container.focusFallback = { [weak self] in
            guard let self, !self.container.sidebarCollapsed else { return nil }
            return self.sidebar.outline
        }

        let toolbar = NSToolbar(identifier: "main")
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.delegate = toolbarDelegate
        window.toolbar = toolbar
        toolbarDelegate.refreshHints()
        NotificationCenter.default.addObserver(self, selector: #selector(shortcutsChanged),
                                               name: .corralShortcutsChanged, object: nil)

        sidebar.delegate = self
        manager.ui = self
        container.bots.onTerminal = { [weak self] in self?.showBotTerminal($0) }
        container.bots.onPlace = { [weak self] in self?.botPlaceChanged() }
        container.bots.header.toggle.target = self
        container.bots.header.toggle.action = #selector(toggleBotTerminal(_:))
        manager.observe { [weak self] change in
            guard let self else { return }
            switch change {
            case .selection:
                self.container.showSelected(focus: self.manager.selectionWantsFocus)
                self.updateTitle()
            case .structure:
                self.uncovering { self.container.sessionsChanged(focus: self.manager.isTerminal(self.window?.firstResponder)) }
                self.refreshAttention()
            case .status(let id):
                if id == self.manager.workspace.selected {
                    self.updateTitle()
                    self.container.sessionStatusChanged(id)
                }
                self.refreshAttention()
            case .background:
                self.uncovering { self.container.refreshBackground(self.manager.background) }
                self.refreshAttention()
            case .appearance:
                self.terminalAppearanceChanged()
            case .integrations:
                self.container.placeholder.showAgents(self.manager.installedAgents)
                self.toolbarDelegate.showInstalledAgents()
            case .hosts:
                // Agents on servers; the picker's places and statuses follow.
                self.toolbarDelegate.showInstalledAgents()
                if self.launchPickerLoaded { self.launchPicker.refresh() }
                self.container.sandboxChanged()
            case .settings:
                self.placeSidebar(onRight: self.manager.workspace.settings.sidebarOnRight)
            case .reveal:
                break
            case .panes(let id):
                self.uncovering { self.container.panesChanged(id) }
            case .focus:
                self.container.updatePaneDimming()
            }
        }
        applyChrome()
        attentionView.setCount(manager.needsInputCount, animated: false)
        observeSystem()
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    /// Runs `update`, which may take a closed or background page off the session behind it.
    private func uncovering(_ update: () -> Void) {
        let covered = container.coveringPage != nil
        update()
        updateTitle()
        if covered, showsSessions { manager.markSelectedViewed() }
    }

    /// The selected session while its card is what the window shows (no page covers it): commands act
    /// on nothing the user can't see.
    private var shownSelection: UUID? { showsSessions ? manager.workspace.selected : nil }
    var showsSessions: Bool { container.coveringPage == nil }
    /// The selected session's own page, until its folder can be read.
    private var isWaiting: Bool { if case .waiting? = container.coveringPage { true } else { false } }

    /// Native title and subtitle; written only when they change (status events are frequent and each
    /// write can relayout the titlebar).
    private func updateTitle() {
        guard let window, showsSessions || isWaiting || container.coveringPage == .bots else { return }
        let title: String, subtitle: String
        if container.coveringPage == .bots {
            title = container.bots.room.map(container.bots.name) ?? "Bots"
            subtitle = ""
        } else if let sel = manager.workspace.selected, let r = manager.workspace.sessions[sel] {
            let s = manager.status(sel) ?? LiveStatus()
            title = sidebar.displayTitle(r, s)
            subtitle = RelativeTime.abbreviatePath(s.cwd ?? r.cwd)
        } else {
            title = "Corral"
            subtitle = ""
        }
        if window.title != title { window.title = title }
        if window.subtitle != subtitle { window.subtitle = subtitle }
    }

    /// Toolbar attention count: the same number that feeds the Dock badge.
    func refreshAttention() {
        attentionView.setCount(manager.needsInputCount)
    }

    // MARK: Theme

    private func observeSystem() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(themeDidChange), name: .corralThemeDidChange, object: nil)
        nc.addObserver(self, selector: #selector(systemColorsChanged), name: NSColor.systemColorsDidChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        nc.addObserver(self, selector: #selector(occlusionChanged), name: NSApplication.didHideNotification, object: nil)
        nc.addObserver(self, selector: #selector(occlusionChanged), name: NSApplication.didUnhideNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(screensDidWake),
                                                          name: NSWorkspace.screensDidWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(splitResized), name: NSSplitView.didResizeSubviewsNotification, object: split.splitView)
        // "system" window-theme follows macOS light/dark.
        appearanceObservation = NSApp?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.systemAppearanceChanged() }
        }
    }

    /// Window chrome from the current tokens: background, per-window appearance, split layer, card.
    func applyChrome() {
        guard let window else { return }
        let t = Theme.tokens
        window.backgroundColor = t.chrome
        if window.appearance?.name != t.chromeAppearance?.name { window.appearance = t.chromeAppearance }
        Motion.quiet {
            split.view.layer?.backgroundColor = t.chrome.cgColor
            if split.splitView !== split.view { split.splitView.layer?.backgroundColor = t.chrome.cgColor }
        }
        container.applyBackground()
    }

    /// Ghostty config reload / CONFIG_CHANGE: new terminal colors or window-theme.
    func terminalAppearanceChanged() {
        let terminals = manager.terminals
        let changed = crossfadeTheme(animated: themeAnimates) {
            Theme.update(background: terminals.backgroundColor, foreground: terminals.foregroundColor,
                         windowTheme: terminals.windowTheme)
        }
        // A change already re-applied the chrome via .corralThemeDidChange.
        if !changed { applyChrome() }
    }

    private var themeAnimates: Bool {
        guard let content = window?.contentView else { return false }
        return Motion.shouldAnimate(content)
    }

    /// Layers the theme fade covers: the window content and the owned toolbar views, which live in the
    /// titlebar container (a sibling of the content view). The native title and traffic lights snap.
    var themeFadeLayers: [CALayer] {
        let d = toolbarDelegate
        let views: [NSView?] = [window?.contentView, d.sidebarButton, d.newButton, d.attention, d.searchButton]
        return views.compactMap { $0?.layer }
    }

    /// One-shot fade, added before the new tokens are applied; dropped when nothing changed.
    /// Returns whether the tokens changed.
    @discardableResult
    func crossfadeTheme(animated: Bool, _ change: () -> Bool) -> Bool {
        let layers = animated ? themeFadeLayers : []
        for layer in layers {
            let t = CATransition()
            t.type = .fade
            t.duration = 0.25
            t.timingFunction = Motion.std
            layer.add(t, forKey: kCATransition)
        }
        let changed = change()
        // Transitions are stored under kCATransition whatever key they were added with.
        if !changed { for layer in layers { layer.removeAnimation(forKey: kCATransition) } }
        return changed
    }

    @objc private func themeDidChange(_ n: Notification) { MainActor.assumeIsolated { applyChrome() } }

    @objc private func systemColorsChanged(_ n: Notification) {
        MainActor.assumeIsolated { _ = crossfadeTheme(animated: themeAnimates) { Theme.recompute() } }
    }

    /// KVO on `NSApp.effectiveAppearance`: only the "system" window-theme depends on it.
    func systemAppearanceChanged() {
        crossfadeTheme(animated: themeAnimates) { Theme.recompute() }
    }

    // MARK: Occlusion

    @objc private func occlusionChanged(_ n: Notification) {
        MainActor.assumeIsolated {
            let hidden = n.name == NSApplication.didHideNotification || (NSApp?.isHidden ?? false)
            let visible = !hidden && window?.occlusionState.contains(.visible) == true
            setLoopsPaused(!visible)
            container.setWindowVisible(visible)
        }
    }

    @objc private func screensDidWake(_ n: Notification) {
        MainActor.assumeIsolated { container.redrawShownTerminals() }
    }

    /// Removes (paused) or re-adds the status loops in the sidebar; the toolbar only drops one-shots.
    func setLoopsPaused(_ paused: Bool) {
        guard loopsPaused != paused else { return }
        loopsPaused = paused
        sidebar.setLoopsPaused(paused)
        attentionView.setLoopsPaused(paused)
    }

    // MARK: Sidebar

    @objc private func splitResized(_ n: Notification) {
        // Keeps the card margin in step when the divider is dragged closed or restored from autosave.
        MainActor.assumeIsolated {
            guard let item = sidebarItem, container.sidebarCollapsed != item.isCollapsed else { return }
            container.sidebarCollapsed = item.isCollapsed
            if item.isCollapsed { moveFocusOutOfSidebar() }
        }
    }

    /// A collapsed sidebar must not keep the keyboard: arrows and Return would switch sessions unseen.
    /// The terminal takes it; without one (closed or background preview, empty state) the content does,
    /// which leaves the window itself as first responder.
    private func moveFocusOutOfSidebar() {
        guard let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: sidebar.view)
        else { return }
        container.focusTerminal()
        if let r = window.firstResponder as? NSView, r.isDescendant(of: sidebar.view) {
            window.makeFirstResponder(container.view)
        }
    }

    /// The side the sidebar sits on now (Settings › General › Sidebar position).
    var sidebarOnRight: Bool { split.splitViewItems.last?.viewController === sidebar }

    /// Puts the divider so the sidebar is `width` wide, on whichever side it sits.
    private func setSidebarWidth(_ width: CGFloat) {
        let splitView = split.splitView
        splitView.setPosition(sidebarOnRight ? splitView.bounds.width - width - splitView.dividerThickness : width,
                              ofDividerAt: 0)
    }

    /// Moves the sidebar to the other side, keeping whether it is collapsed and where the keyboard is.
    /// It takes the width last saved for that side; with none saved, the width it has now.
    func placeSidebar(onRight: Bool) {
        guard let item = sidebarItem, onRight != sidebarOnRight else { return }
        let splitView = split.splitView
        let collapsed = item.isCollapsed
        let width = collapsed ? Self.sidebarWidth.default : sidebar.view.frame.width
        let autosaveName = Self.splitAutosaveName(sidebarOnRight: onRight)
        let hasSaved = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(autosaveName)") != nil
        let keyboard = (window?.firstResponder as? NSView)?.isDescendant(of: sidebar.view) == true
        splitView.autosaveName = nil // the move would save its in-between frames over the other side's
        split.removeSplitViewItem(item)
        split.insertSplitViewItem(item, at: onRight ? split.splitViewItems.count : 0)
        split.view.layoutSubtreeIfNeeded()
        splitView.autosaveName = autosaveName // AppKit puts back the frames saved for this side
        item.isCollapsed = collapsed // those carry a collapsed flag of their own
        split.view.layoutSubtreeIfNeeded()
        if !hasSaved, !collapsed { setSidebarWidth(width) }
        container.sidebarOnRight = onRight
        container.sidebarCollapsed = item.isCollapsed
        if keyboard { window?.makeFirstResponder(sidebar.outline) }
    }

    /// Instant collapse (exactly one terminal resize) under a 0.12 s crossfade of the split view.
    func setSidebarCollapsed(_ collapsed: Bool, fade: Bool) {
        guard let item = sidebarItem, item.isCollapsed != collapsed else { return }
        if collapsed { moveFocusOutOfSidebar() }
        CATransaction.begin()
        if fade, let layer = split.view.layer {
            let t = CATransition()
            t.type = .fade
            t.duration = Motion.fast
            t.timingFunction = Motion.std
            layer.add(t, forKey: kCATransition)
        }
        item.isCollapsed = collapsed // no animator(): no per-frame SIGWINCH
        container.sidebarCollapsed = collapsed
        split.view.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    // MARK: SessionUI

    func confirm(title: String, message: String, button: String, completion: @escaping (Bool) -> Void) {
        Presenter.alert(NSAlert(title, message, buttons: [button, "Cancel"]), window) { completion($0 == .alertFirstButtonReturn) }
    }

    func choose(title: String, message: String, buttons: [String], completion: @escaping (Int?) -> Void) {
        let alert = NSAlert(title, message)
        for b in buttons { alert.addButton(withTitle: b) }
        Presenter.alert(alert, window) { r in
            let i = r.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            completion(i >= 0 && i < buttons.count ? i : nil)
        }
    }

    func showSessionSearch() { searchPanel.present(over: window) }
    func toggleFullscreen() { window?.toggleFullScreen(nil) }
    var isWindowKey: Bool { window?.isKeyWindow ?? false }

    // MARK: Bots

    func showBots(_ place: BotPlace?, focus: Bool) {
        container.showBots(place, focus: focus)
        sidebar.syncSelection()
        updateTitle()
    }

    private func botPlaceChanged() {
        if container.coveringPage == .bots { manager.chatShown(container.bots.place?.room) }
        sidebar.syncSelection()
        updateTitle()
    }

    /// The header's switch: the chat's terminal, or a terminal's chat.
    @objc func toggleBotTerminal(_ sender: Any?) {
        if container.coveringPage == .bots { return container.bots.showTerminal() }
        guard let seat = manager.workspace.selected.flatMap(manager.bots.seat(session:)) else { return }
        showBots(seat.place, focus: true)
    }

    func showBotTerminal(_ id: UUID) {
        // Closed after a quiet while: it comes back with its terminal, and closes again when left alone.
        if manager.workspace.sessions[id]?.closedAt != nil { manager.reopen(id) } else { manager.select(id) }
        manager.bots.scheduleIdle(id)
    }

    /// Bots (⇧⌘B): the last chat shown, or back to the sessions.
    @objc func toggleBots(_ sender: Any?) {
        if container.coveringPage == .bots { leaveBots() } else { showBots(nil, focus: true) }
    }

    private func leaveBots() {
        guard let back = manager.previouslyShown() ?? manager.workspace.listedSessionsInOrder.first else {
            container.leaveBots()
            manager.chatShown(nil)
            sidebar.syncSelection()
            return updateTitle()
        }
        manager.select(back)
    }

    @objc func newBot(_ sender: Any?) { container.bots.newBot(sender) }
    @objc func newChannel(_ sender: Any?) { container.bots.newChannel(sender) }
    func sidebarEditRoom(_ room: UUID) { container.bots.editing.edit(room: room) }
    func sidebarDeleteRoom(_ room: UUID) { container.bots.editing.confirmDelete(room) }

    func cardBoxes(_ owner: UUID) -> [UUID: PaneBox]? { container.cardBoxes(owner) }
    func findAction(_ action: TerminalAction, terminal: TerminalSurface) { container.findAction(action, terminal: terminal) }

    func focus(terminal: TerminalSurface?) {
        if let terminal { window?.makeFirstResponder(terminal.view) }
    }

    // MARK: SidebarDelegate

    func sidebarShowClosed(_ id: UUID) {
        guard let r = manager.workspace.sessions[id] else { return }
        container.showClosed(r)
        window?.title = r.displayTitle
        window?.subtitle = "Closed"
    }

    func sidebarShowBackground(_ agent: BackgroundAgent) {
        container.showBackground(agent)
        window?.title = agent.name
        window?.subtitle = "Background agent"
    }

    func sidebarFocusTerminal() { container.focusTerminal() }

    // MARK: Window

    func windowDidBecomeKey(_ notification: Notification) {
        // Everything on the shown card is seen again (and leaves Notification Center).
        manager.markSelectedViewed()
        if let place = manager.bots.shown?.place { manager.bots.seeShown(place) }
        toolbarDelegate.refreshHints() // the main menu is built after the window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Closing the window hides it; sessions keep running. Quit with Cmd+Q.
        sender.orderOut(nil)
        return false
    }

    /// Full screen: the card goes edge to edge (margins, radius, border, shadow 0), instantly.
    func windowWillEnterFullScreen(_ notification: Notification) { container.setFullScreen(true) }
    func windowDidExitFullScreen(_ notification: Notification) { container.setFullScreen(false) }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { container.setFullScreen(false) }

    // MARK: Actions (menu, toolbar, sidebar bar)

    private var targetFolder: UUID?? {
        sidebar.selectedFolder.map { .some($0) }
    }

    @objc func newShell(_ sender: Any?) { startNew(.shell) }
    @objc func newClaude(_ sender: Any?) { startNew(.claude) }
    @objc func newOpenCode(_ sender: Any?) { startNew(.opencode) }
    @objc func newCodex(_ sender: Any?) { startNew(.codex) }
    @objc func newPi(_ sender: Any?) { startNew(.pi) }
    @objc func newSessionPicker(_ sender: Any?) { showLaunchPicker(agent: nil) }

    private var launchPickerLoaded = false
    lazy var launchPicker: LaunchPickerController = {
        launchPickerLoaded = true
        let p = LaunchPickerController(manager: manager)
        p.onChoose = { [weak self] o in self?.run(o) }
        p.onFolder = { [weak self] ask, path, keep in self?.start(ask, in: path, keep: keep) }
        return p
    }()

    func showLaunchPicker(agent: AgentKind?) { launchPicker.present(over: window, agent: agent) }

    /// Run… (⌘R): start an agent anywhere or an application, switch sessions, or any menu command.
    @objc func showRunner(_ sender: Any?) {
        launchPicker.present(over: window, runner: true, current: manager.workspace.selected)
    }

    func run(_ o: LaunchPickerController.Option) {
        switch o.kind {
        case .agent(let agent, let host):
            begin(agent, folder: targetFolder, host: .some(host), afterPicker: true)
        case .folder, .create, .browse: break
        case .app(let id):
            if let app = manager.application(id) { start(app) }
        case .session(let id):
            // Closed while the runner was up.
            guard manager.workspace.sessions[id]?.closedAt == nil, manager.workspace.sessions[id] != nil else { return NSSound.beep() }
            manager.select(id)
        case .command(let name, let tag, let title):
            let action = NSSelectorFromString(name)
            window?.makeKeyAndOrderFront(nil)
            for top in NSApp.mainMenu?.items ?? [] {
                guard let sub = top.submenu,
                      let item = sub.items.first(where: { $0.action == action && $0.tag == tag && $0.title == title }) else { continue }
                sub.update()
                guard item.isEnabled else { return NSSound.beep() }
                NSApp.sendAction(action, to: item.target, from: item)
                return
            }
        }
    }

    /// A new-session item: where its settings say (Settings › Shortcuts), asking when set to or when the
    /// agent runs only on servers.
    func startNew(_ agent: AgentKind) {
        let d = manager.workspace.defaults(for: agent), servers = manager.workspace.settings.hosts
        if d.askWhere == true, !servers.isEmpty { return showLaunchPicker(agent: agent) }
        if let h = d.host, servers.contains(where: { $0.id == h }) { return begin(agent, folder: targetFolder, host: .some(h)) }
        // This Mac, unless where it lands belongs to a server.
        if manager.installedAgents.contains(agent) || manager.startPlace(agent, folder: targetFolder, cwd: nil, host: nil).host != nil {
            return begin(agent, folder: targetFolder)
        }
        servers.isEmpty ? NSSound.beep() : showLaunchPicker(agent: agent)
    }

    /// Every new session the window starts: when nothing says where on this Mac, the launch picker asks
    /// first (recent folders, a typed path, Finder's panel), optionally keeping the answer as the agent's
    /// default. `afterPicker`: the picker just ordered out, so it asks once that settled.
    func begin(_ agent: AgentKind, folder: UUID??, host: UUID?? = nil, afterPicker: Bool = false) {
        guard manager.asksForDirectory(agent, folder: folder, host: host) else {
            manager.newSession(agent: agent, folder: folder, host: host)
            return
        }
        let ask = { [weak self] in
            guard let self else { return }
            self.launchPicker.askFolder(over: self.window, .init(agent: agent, folder: folder), recent: self.manager.recentDirectories())
        }
        if afterPicker { RunLoop.main.perform { MainActor.assumeIsolated(ask) } } else { ask() }
    }

    /// The folder question's answer: a path on this Mac.
    func start(_ ask: LaunchPickerController.FolderAsk, in path: String, keep: Bool) {
        if keep {
            var d = manager.workspace.defaults(for: ask.agent)
            d.directory = path
            manager.setAgentDefaults(d, for: ask.agent)
        }
        manager.newSession(agent: ask.agent, cwd: path, folder: ask.folder, host: .some(nil))
    }

    /// A new agent session in a sidebar folder's menu.
    func sidebarNewSession(_ agent: AgentKind, folder: UUID) { begin(agent, folder: .some(folder)) }

    /// An application's menu item (its tag names it): an agent's starts it as its shortcut does.
    @objc func launchApp(_ sender: Any?) {
        guard let tag = (sender as? NSMenuItem)?.tag, let app = manager.applications.first(where: { $0.tag == tag }) else { return }
        start(app)
    }

    private func start(_ app: TerminalApp) {
        if let agent = app.agent { return startNew(agent) }
        manager.launch(app, folder: targetFolder)
    }

    /// The sidebar's Applications button: every application, then the way to manage them.
    @objc func showApplicationsMenu(_ sender: Any?) {
        let menu = Self.applicationsMenu(manager.shownApplications, target: self)
        if let view = sender as? NSView {
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.maxY + 4), in: view)
        }
    }

    static func applicationsMenu(_ apps: [TerminalApp], target: AnyObject) -> NSMenu {
        let menu = NSMenu()
        for app in apps {
            let item = NSMenuItem(title: app.name, action: #selector(launchApp(_:)), keyEquivalent: "")
            item.tag = app.tag
            item.target = target
            item.image = AppIcons.image(app.icon, size: 16)
            if let main = NSApplication.shared.mainMenu.flatMap({ Self.appItem(in: $0, app: app) }) {
                item.keyEquivalent = main.keyEquivalent
                item.keyEquivalentModifierMask = main.keyEquivalentModifierMask
            }
            menu.addItem(item)
        }
        if !apps.isEmpty { menu.addItem(.separator()) }
        let manage = NSMenuItem(title: "Manage Applications…", action: #selector(AppDelegate.showApplicationsSettings(_:)), keyEquivalent: "")
        menu.addItem(manage)
        return menu
    }

    /// The main menu item whose shortcut starts `app`: its own, or New <Agent> Session for an agent.
    static func appItem(in menu: NSMenu, app: TerminalApp) -> NSMenuItem? {
        let action = app.agent?.newSessionAction ?? ShortcutStore.appAction
        for top in menu.items {
            if let hit = top.submenu?.items.first(where: { $0.action == action && (app.agent != nil || $0.tag == app.tag) }) { return hit }
        }
        return nil
    }

    @objc func newInDirectory(_ sender: Any?) {
        let agents = AgentKind.allCases.filter(manager.installedAgents.contains)
        let agentPicker = NSPopUpButton()
        for a in agents { agentPicker.addItem(withTitle: a.displayName) }
        Presenter.chooseDirectory(start: manager.currentDirectory ?? NSHomeDirectory(), prompt: "Open Here",
                                  accessory: agentPicker, window: window) { [weak self] url in
            guard let url, let self else { return }
            let agent = agents[max(0, agentPicker.indexOfSelectedItem)]
            self.manager.newSession(agent: agent, cwd: url.path, folder: self.targetFolder, host: .some(nil))
        }
    }

    @objc func newFolder(_ sender: Any?) {
        sidebar.promptNewFolder(in: sidebar.selectedFolder)
    }

    /// The window in front (tests pin it); see `FrontWindow`.
    var keyWindow: () -> NSWindow? = { NSApp.keyWindow }

    /// ⌘W closes the focused split pane, else the session.
    @objc func closeSession(_ sender: Any?) {
        if FrontWindow.close(key: keyWindow(), main: window) { return }
        // Never the open session behind a page: a closed one leaves the Closed list, else the page goes.
        if let page = container.coveringPage, !isWaiting {
            if case .closed = page, sidebar.forgetSelectedClosed() { return }
            if page == .bots {
                return container.bots.thread.place == nil ? leaveBots() : container.bots.closeThread(nil)
            }
            // Opened over a chat: no session is behind it.
            return manager.workspace.selected == nil ? leaveBots() : manager.select(manager.workspace.selected)
        }
        if let responder = window?.firstResponder as? NSView, let pane = manager.pane(containing: responder) {
            manager.requestClosePane(pane.id)
            return
        }
        guard let sel = manager.workspace.selected else { return }
        // A bot's terminal: back to its chat, the session closes by itself.
        if let seat = manager.bots.seat(session: sel) { return showBots(seat.place, focus: true) }
        manager.requestClose(sel)
    }

    // MARK: Split panes

    @objc func splitRight(_ sender: Any?) { splitSelected(.right) }
    @objc func splitDown(_ sender: Any?) { splitSelected(.down) }
    @objc func nextPane(_ sender: Any?) { if let sel = shownSelection { manager.focusPane(in: sel, offset: 1) } }
    @objc func previousPane(_ sender: Any?) { if let sel = shownSelection { manager.focusPane(in: sel, offset: -1) } }

    @objc func moveDividerUp(_ sender: Any?) { container.moveDivider(.up) }
    @objc func moveDividerDown(_ sender: Any?) { container.moveDivider(.down) }
    @objc func moveDividerLeft(_ sender: Any?) { container.moveDivider(.left) }
    @objc func moveDividerRight(_ sender: Any?) { container.moveDivider(.right) }

    @objc func focusUp(_ sender: Any?) { moveFocus(.toward(.up)) }
    @objc func focusDown(_ sender: Any?) { moveFocus(.toward(.down)) }
    @objc func focusLeft(_ sender: Any?) { moveFocus(.toward(.left)) }
    @objc func focusRight(_ sender: Any?) { moveFocus(.toward(.right)) }

    /// ⌥⌘ arrows from wherever the keyboard is: a pane, a session's terminal, or the sidebar (which
    /// then keeps the keyboard while the selection moves).
    private func moveFocus(_ target: SplitFocus) {
        guard let sel = shownSelection else { return }
        let responder = window?.firstResponder as? NSView
        let from = responder.flatMap { manager.pane(containing: $0)?.id }
        let inSidebar = responder.map { $0.isDescendant(of: sidebar.view) } ?? false
        manager.moveFocus(target, in: sel, from: from, focusTerminal: !inSidebar)
    }

    private func splitSelected(_ direction: SplitDirection) {
        guard let sel = shownSelection, manager.live[sel] != nil else { return }
        let from = (window?.firstResponder as? NSView).flatMap { manager.pane(containing: $0)?.id }
        manager.split(sel, from: from, direction: direction)
    }

    @objc func reopenClosed(_ sender: Any?) { manager.reopenLastClosed() }

    @objc func renameSession(_ sender: Any?) {
        if let sel = shownSelection { sidebar.promptRename(sel) }
    }

    @objc func searchSessions(_ sender: Any?) { showSessionSearch() }

    /// The keyboard-shortcuts sheet (⌘/ or the keyboard icon in the sidebar); toggles.
    @objc func showShortcuts(_ sender: Any?) {
        if let p = shortcutsPopover, p.isShown {
            p.performClose(nil)
            return
        }
        // A transient popover closes on mouse-down outside it, before the button's click lands: a
        // click on the button right after that close is the toggle, not a reopen.
        if ProcessInfo.processInfo.systemUptime - shortcutsClosedAt < 0.3 { return }
        let p = ShortcutsView.popover(menu: NSApp.mainMenu)
        p.delegate = self
        shortcutsPopover = p
        // Popover edges follow the anchor view's flipping: "above" is minY in a flipped view.
        let button = sidebar.bottomBar.shortcutsButton
        if !container.sidebarCollapsed, button.window != nil {
            Presenter.popover(p, button.bounds, button, button.isFlipped ? .minY : .maxY)
        } else if let content = window?.contentView {
            let y = content.isFlipped ? content.bounds.maxY - 24 : 24
            Presenter.popover(p, NSRect(x: 24, y: y, width: 1, height: 1), content, content.isFlipped ? .minY : .maxY)
        }
    }

    /// Customized shortcuts: every hint that reads the menu reads it again.
    @objc func shortcutsChanged() {
        MainActor.assumeIsolated {
            toolbarDelegate.refreshHints()
            container.placeholder.refreshHints()
            sidebar.shortcutsChanged()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === shortcutsPopover else { return }
        shortcutsClosedAt = ProcessInfo.processInfo.systemUptime
        shortcutsPopover = nil
    }

    private(set) var shortcutsPopover: NSPopover?
    private var shortcutsClosedAt: TimeInterval = 0
    @objc func nextAttention(_ sender: Any?) { manager.selectNextAttention() }
    @objc func nextSession(_ sender: Any?) { manager.selectRelative(1) }
    @objc func previousSession(_ sender: Any?) { manager.selectRelative(-1) }

    /// Cmd+1…8 pick a visible session; Cmd+9 is the last one (browser/Ghostty convention).
    @objc func selectSessionByNumber(_ sender: NSMenuItem) {
        manager.selectIndex(sender.tag >= 9 ? Int.max : sender.tag - 1)
    }

    @objc func focusSidebar(_ sender: Any?) {
        if sidebarItem?.isCollapsed == true { setSidebarCollapsed(false, fade: false) }
        sidebar.focus()
    }

    /// View › Sidebar on Right.
    @objc func toggleSidebarSide(_ sender: Any?) { manager.setSidebarOnRight(!sidebarOnRight) }

    @objc func toggleSidebarAction(_ sender: Any?) {
        guard let item = sidebarItem else { return }
        setSidebarCollapsed(!item.isCollapsed, fade: Motion.full && Motion.shouldAnimate(split.view))
    }

    /// Ghostty's Cmd+K moves here: Cmd+K is session search in Corral.
    @objc func clearTerminal(_ sender: Any?) {
        if let sel = shownSelection { manager.focusedTerminal(sel)?.perform(binding: "clear_screen") }
    }

    private var findTerminal: TerminalSurface? { shownSelection.flatMap { manager.focusedTerminal($0) } }

    @objc func findInTerminal(_ sender: Any?) {
        guard let t = findTerminal, manager.canFind(in: t) else { return }
        t.perform(binding: "start_search")
    }
}

/// Toolbar: sidebar toggle (navigational, so it sits before the native title), flexible space, then
/// new-session menu, attention and search. Every item is a borderless custom view (GhostButton /
/// AttentionToolbarView), so macOS 26 draws no glass capsules on the themed titlebar.
/// No sidebar tracking separator by default: without a sidebar-behavior split item (glass on 26) AppKit
/// lays the title out in front of it, so it cannot track the divider and would move the + with every
/// title change. `trackingID` still builds one if it is ever added back.
final class ToolbarDelegate: NSObject, NSToolbarDelegate {
    static let sidebarToggleID = NSToolbarItem.Identifier("sidebarToggle")
    static let trackingID = NSToolbarItem.Identifier("sidebarTracking")
    static let newID = NSToolbarItem.Identifier("new")
    static let attentionID = NSToolbarItem.Identifier("attention")
    static let searchID = NSToolbarItem.Identifier("search")
    static let buttonFrame = NSRect(x: 0, y: 0, width: 28, height: 24)

    weak var owner: MainWindowController?
    let sidebarButton: GhostButton
    let newButton: GhostButton
    let searchButton: GhostButton
    let attention: AttentionToolbarView
    let newMenu = NSMenu(title: "New")
    /// The + item's copy in the toolbar overflow (a menu has one parent, so it can't be `newMenu`).
    private(set) var overflowMenu: NSMenu?

    init(owner: MainWindowController? = nil) {
        self.owner = owner
        sidebarButton = GhostButton(symbol: "sidebar.left", size: 13, frame: Self.buttonFrame, target: owner,
                                    action: #selector(MainWindowController.toggleSidebarAction(_:)))
        newButton = GhostButton(symbol: "plus", size: 13, frame: Self.buttonFrame)
        searchButton = GhostButton(symbol: "magnifyingglass", size: 13, frame: Self.buttonFrame, target: owner,
                                   action: #selector(MainWindowController.searchSessions(_:)))
        attention = AttentionToolbarView(target: owner, action: #selector(MainWindowController.nextAttention(_:)))
        super.init()
        newButton.target = self
        newButton.action = #selector(showNewMenu(_:))
        // Pull-down feel: the menu opens on mouse-down. The button stays pressed while it is open; the cell's
        // tracking ends with the menu, which consumes the mouse-up.
        newButton.sendAction(on: [.leftMouseDown])
        for b in [sidebarButton, newButton, searchButton] { b.refusesFirstResponder = true }
        sidebarButton.setAccessibilityLabel("Toggle Sidebar")
        newButton.setAccessibilityLabel("New Session")
        searchButton.setAccessibilityLabel("Search All Sessions")
        let entries: [(String, Selector)?] = [
            ("New Shell", #selector(MainWindowController.newShell(_:))),
            ("New Claude Session", #selector(MainWindowController.newClaude(_:))),
            ("New OpenCode Session", #selector(MainWindowController.newOpenCode(_:))),
            ("New Codex Session", #selector(MainWindowController.newCodex(_:))),
            ("New PI Session", #selector(MainWindowController.newPi(_:))),
            nil,
            ("New Session in Directory…", #selector(MainWindowController.newInDirectory(_:))),
            ("New Folder", #selector(MainWindowController.newFolder(_:))),
            nil,
            ("New Bot…", #selector(MainWindowController.newBot(_:))),
            ("New Channel…", #selector(MainWindowController.newChannel(_:))),
        ]
        for e in entries {
            guard let (title, action) = e else {
                newMenu.addItem(.separator())
                continue
            }
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = owner
            newMenu.addItem(item)
        }
        refreshHints()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Self.sidebarToggleID, .flexibleSpace, Self.newID, Self.attentionID, Self.searchID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch id {
        case Self.sidebarToggleID:
            let item = makeItem(id, sidebarButton, label: "Sidebar", action: #selector(MainWindowController.toggleSidebarAction(_:)))
            item.isNavigational = true
            return item
        case Self.trackingID:
            guard let split = owner?.split.splitView else { return NSToolbarItem(itemIdentifier: id) }
            return NSTrackingSeparatorToolbarItem(identifier: id, splitView: split, dividerIndex: 0)
        case Self.newID:
            let item = makeItem(id, newButton, label: "New", action: nil)
            let form = NSMenuItem(title: "New", action: nil, keyEquivalent: "")
            overflowMenu = newMenu.copy() as? NSMenu
            form.submenu = overflowMenu
            item.menuFormRepresentation = form
            showInstalledAgents()
            return item
        case Self.attentionID:
            let item = makeItem(id, attention, label: "Next Needing Input", action: #selector(MainWindowController.nextAttention(_:)))
            item.visibilityPriority = .high
            return item
        case Self.searchID:
            let item = makeItem(id, searchButton, label: "Search", action: #selector(MainWindowController.searchSessions(_:)))
            item.visibilityPriority = .high
            return item
        default:
            return NSToolbarItem(itemIdentifier: id)
        }
    }

    private func makeItem(_ id: NSToolbarItem.Identifier, _ view: NSView, label: String, action: Selector?) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = view
        item.label = label
        item.paletteLabel = label
        item.isBordered = false
        if let action {
            let form = NSMenuItem(title: label, action: action, keyEquivalent: "")
            form.target = owner
            item.menuFormRepresentation = form
        }
        return item
    }

    /// The + button opens the new-session menu right below itself.
    @objc func showNewMenu(_ sender: NSView) {
        refreshHints()
        showInstalledAgents()
        let y = sender.isFlipped ? sender.bounds.maxY + 4 : -4
        newMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: sender)
    }

    /// New-session entries only for installed agents.
    func showInstalledAgents() {
        let installed = owner?.manager.offeredAgents ?? [.shell]
        for item in [newMenu, overflowMenu].compactMap({ $0 }).flatMap(\.items) {
            if let agent = AgentKind.startedBy(item.action) { item.isHidden = !installed.contains(agent) }
        }
    }

    /// Tooltips and menu shortcuts come from the real main menu (never hardcoded); nil without one.
    func refreshHints() {
        func hint(_ text: String, _ action: Selector) -> String {
            KeyHint.string(for: action).map { "\(text) (\($0))" } ?? text
        }
        sidebarButton.toolTip = hint("Toggle sidebar", #selector(MainWindowController.toggleSidebarAction(_:)))
        newButton.toolTip = "New session"
        searchButton.toolTip = hint("Search all sessions", #selector(MainWindowController.searchSessions(_:)))
        attention.toolTip = hint("Next needing input", #selector(MainWindowController.nextAttention(_:)))
        for item in newMenu.items {
            guard let action = item.action else { continue }
            let source = KeyHint.item(for: action)
            item.keyEquivalent = source?.keyEquivalent ?? ""
            item.keyEquivalentModifierMask = source?.keyEquivalentModifierMask ?? []
        }
    }
}

extension AgentKind {
    /// The menu command that starts a new session of this kind.
    var newSessionAction: Selector {
        switch self {
        case .shell: return #selector(MainWindowController.newShell(_:))
        case .claude: return #selector(MainWindowController.newClaude(_:))
        case .opencode: return #selector(MainWindowController.newOpenCode(_:))
        case .codex: return #selector(MainWindowController.newCodex(_:))
        case .pi: return #selector(MainWindowController.newPi(_:))
        }
    }

    /// The kind a new-session command starts.
    static func startedBy(_ action: Selector?) -> AgentKind? { allCases.first { $0.newSessionAction == action } }
}

extension MainWindowController: NSMenuItemValidation {
    /// Agents that aren't installed can't be started, also not through their (hidden) items' shortcuts.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleSidebarSide(_:)) { item.state = sidebarOnRight ? .on : .off }
        if item.action == ShortcutStore.appAction { return manager.shownApplications.contains { $0.tag == item.tag } }
        if item.action == #selector(findInTerminal(_:)) { return findTerminal.map { manager.canFind(in: $0) } ?? false }
        guard let agent = AgentKind.startedBy(item.action) else { return true }
        return manager.offeredAgents.contains(agent)
    }
}
