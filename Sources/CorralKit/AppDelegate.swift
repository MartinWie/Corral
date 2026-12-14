import AppKit
import CorralCore
import UserNotifications

public final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let makeTerminals: () -> TerminalFactory?
    private let makeEnvironment: () -> ManagerEnvironment
    private(set) var terminals: TerminalFactory!
    private(set) var manager: SessionManager!
    private(set) var main: MainWindowController!
    /// The coral in the menu bar (not in tests or benches).
    private(set) var statusBar: StatusBar?
    /// Set once the user chose how to quit (the menu's End item, or the question answered).
    private var quitDecided = false
    /// Quit and End Background Sessions was chosen: they end once nothing cancels the quit.
    private var endOnQuit = false
    /// The main menu `launch` installed.
    private(set) var mainMenu: NSMenu?
    private(set) lazy var settings: SettingsWindowController = {
        let s = SettingsWindowController(manager: manager, shortcuts: shortcuts, updater: updater)
        s.restartApp = { [weak self] in self?.restartCorral() }
        return s
    }()
    /// The user's shortcuts over the menu's built-in ones.
    let shortcuts: ShortcutStore
    /// Nil without an update feed (dev builds): no Check for Updates item, no Updates section.
    let updater: AppUpdater?
    /// Session › Import from claude-sessions is only offered when that tracker is installed.
    var trackerAvailable: () -> Bool = { TrackerCLI.defaultBinary != nil }
    /// Shows an alert and returns the button pressed (injectable for tests).
    var runAlert: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    private var bench: BenchRunner?
    /// CORRAL_BENCH=<out.json>: run the benchmark against throwaway state, then quit.
    var benchOutput = ProcessInfo.processInfo.environment["CORRAL_BENCH"]
    var configureBench: (BenchRunner) -> Void = { _ in }
    var onBenchFinished: () -> Void = { NSApp.terminate(nil) }

    /// `makeTerminals` returns nil when the terminal engine can't start.
    public init(makeTerminals: @escaping () -> TerminalFactory?,
                environment: @escaping () -> ManagerEnvironment = { .app() },
                shortcutDefaults: UserDefaults = .standard,
                updater: AppUpdater? = nil) {
        self.makeTerminals = makeTerminals
        self.updater = updater
        self.makeEnvironment = environment
        self.shortcuts = ShortcutStore(defaults: shortcutDefaults)
        super.init()
        shortcuts.onChange = { [weak self] store in
            // Terminals pick up the moved keys' unbinds; nothing to reload when the set is unchanged.
            guard store.ghosttyUnbinds != GhosttyDefaults.unbinds else { return }
            GhosttyDefaults.unbinds = store.ghosttyUnbinds
            self?.manager?.reloadTerminalConfig()
        }
    }

    /// Another Corral on the same support folder (a second copy, e.g. opened from the DMG): both would
    /// write state.json and bind the hook socket. Returns how to bring that one forward.
    var otherInstance: () -> (() -> Void)? = {
        guard ProcessInfo.processInfo.environment["CORRAL_SUPPORT_DIR"] == nil, let id = Bundle.main.bundleIdentifier,
              let other = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                  .first(where: { $0 != NSRunningApplication.current }) else { return nil }
        return { other.activate() }
    }
    var quit: () -> Void = { NSApp.terminate(nil) }

    /// Quit, then open again once this process is gone (the single-instance check would hand over to it
    /// otherwise). Only when the quit goes through: a cancelled one drops the request.
    func restartCorral() {
        relaunchOnQuit = true
        quit()
    }
    private(set) var relaunchOnQuit = false
    /// `update`: Sparkle replaces the app after it quits; opened once the bundle's build changed (60 s at most).
    var openAgain: (_ update: Bool) -> Void = { update in
        let bundle = Bundle.main.bundlePath
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        var script = "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done\n"
        if update {
            let plist = shellQuote(bundle + "/Contents/Info.plist")
            script += "n=0; while [ $n -lt 300 ]; do v=$(/usr/libexec/PlistBuddy -c 'Print CFBundleVersion' \(plist) "
                + "2>/dev/null); [ -n \"$v\" ] && [ \"$v\" != \(shellQuote(build)) ] && break; n=$((n+1)); sleep 0.2; done\n"
        }
        // A test copy keeps its support folder (and, like any second copy, needs -n).
        let env = ProcessInfo.processInfo.environment["CORRAL_SUPPORT_DIR"]
            .map { "-n --env " + shellQuote("CORRAL_SUPPORT_DIR=" + $0) + " " } ?? ""
        // LaunchServices may not have seen the old process go yet.
        script += "sleep 0.3; exec /usr/bin/open \(env)\(shellQuote(bundle))"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        try? p.run()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        if benchOutput == nil, let activateOther = otherInstance() {
            activateOther()
            quit()
            return
        }
        launch()
    }

    /// Tests launch without showing a window.
    func launch(showWindow: Bool = true, terminateOnFailure: Bool = true) {
        // The menu first: the terminal engine's config needs the unbinds of customized shortcuts.
        let menu = buildMenu()
        GhosttyDefaults.unbinds = shortcuts.ghosttyUnbinds
        guard let terminals = makeTerminals() else {
            let alert = NSAlert("libghostty failed to start", "Check the Ghostty config for errors (Console.app, process Corral).")
            _ = runAlert(alert)
            if terminateOnFailure { NSApp.terminate(nil) }
            return
        }
        self.terminals = terminals
        Motion.observeAccessibility()
        Theme.update(background: terminals.backgroundColor, foreground: terminals.foregroundColor,
                     windowTheme: terminals.windowTheme)
        manager = SessionManager(terminals: terminals, env: benchOutput == nil ? makeEnvironment() : BenchRunner.environment())
        AppIcons.folder = manager.iconsFolder
        main = MainWindowController(manager: manager)
        NSApp.mainMenu = menu
        mainMenu = menu
        showInstalledAgents(in: menu)
        refreshAppItems(in: menu)
        manager.observe { [weak self, weak menu] change in
            // Agents installed here, or servers added or removed (they offer every agent).
            switch change {
            case .integrations, .hosts: if let self, let menu { self.showInstalledAgents(in: menu) }
            case .settings: if let self, let menu { self.refreshAppItems(in: menu) }
            default: break
            }
        }
        if manager.env.notifications {
            UNUserNotificationCenter.current().delegate = self
            UNUserNotificationCenter.current().setNotificationCategories(Notifier.categories)
        }
        manager.start()
        // Installed skill copies follow this version's text, the command's link the app's location.
        if benchOutput == nil, let home = manager.env.skillHome {
            AgentSkill.refreshInstalled(home: home, claudeDir: manager.env.integrationPaths.claudeSettings.deletingLastPathComponent())
        }
        if let benchOutput {
            // A fixed size, whatever the displays and the real window's saved frame (shared defaults
            // domain: never written by a bench), so numbers compare across runs and releases.
            main.window?.setFrameAutosaveName("")
            let origin = NSScreen.main?.visibleFrame.origin ?? .zero
            main.window?.setFrame(NSRect(origin: origin, size: BenchRunner.windowSize), display: false)
            // Invisible but on screen, so terminals render like in normal use; never takes focus.
            main.window?.alphaValue = 0
            main.window?.ignoresMouseEvents = true
            main.window?.orderFrontRegardless()
            let runner = BenchRunner(manager: manager, window: main, output: URL(fileURLWithPath: benchOutput))
            configureBench(runner)
            bench = runner
            runner.run { [weak self] in self?.onBenchFinished() }
            return
        }
        guard showWindow else { return }
        statusBar = makeStatusBar()
        main.showWindow(nil)
        NSApp.activate()
    }

    private func makeStatusBar() -> StatusBar {
        let bar = StatusBar(manager: manager)
        bar.onOpen = { [weak self] in self?.main.showWindow(nil); NSApp.activate() }
        bar.onReveal = { [weak self] id in self?.openNotification(session: id) }
        bar.onNewSession = { [weak self] in
            self?.main.showWindow(nil)
            NSApp.activate()
            self?.main.newSessionPicker(nil)
        }
        bar.onSettings = { [weak self] in NSApp.activate(); self?.showSettings(nil) }
        bar.onQuit = { [weak self] ending in ending ? self?.quitEndingSessions(nil) : NSApp.terminate(nil) }
        return bar
    }

    /// ⌥⌘Q (and the menu bar's item): ends this Mac's background sessions, then quits. Their agents
    /// resume at the next start.
    @objc func quitEndingSessions(_ sender: Any?) {
        guard let manager else { return NSApp.terminate(nil) }
        let n = manager.serverSessionsLive.count
        if n > 0 {
            let alert = NSAlert("End \(n) session\(n == 1 ? "" : "s") and quit?", ServerRestart.afterRestart, buttons: ["End and Quit", "Cancel"])
            guard runAlert(alert) == .alertFirstButtonReturn else { return }
            endOnQuit = true
        }
        quitDecided = true
        NSApp.terminate(nil)
    }

    /// An agent installed or removed while Corral was in the background shows up in the menus.
    public func applicationDidBecomeActive(_ notification: Notification) {
        manager?.refreshInstalledAgents()
    }

    /// New-session items only for installed agents. They stay in the menu (hidden), so a custom
    /// shortcut for one survives until the agent is installed. Runs after `ShortcutStore.register`,
    /// which leaves out items hidden at that point: Settings › Shortcuts keeps listing these, greyed.
    func showInstalledAgents(in menu: NSMenu) {
        let installed = manager?.offeredAgents ?? Set(AgentKind.allCases)
        for item in menu.items.flatMap({ $0.submenu?.items ?? [] }) {
            if let agent = AgentKind.startedBy(item.action) { item.isHidden = !installed.contains(agent) }
        }
    }

    /// The window in front (tests pin it).
    var keyWindow: () -> NSWindow? = { NSApp.keyWindow }

    /// ⌘W while Settings is in front: the main window isn't in the responder chain then, so Close
    /// Session lands here (see `FrontWindow`).
    @objc(closeSession:) func closeFrontWindow(_ sender: Any?) {
        if !FrontWindow.close(key: keyWindow(), main: main?.window) { NSSound.beep() }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        main.showWindow(nil)
        return true
    }

    /// The quit question's "end them" box: two buttons side by side instead of three stacked. Ending
    /// isn't remembered, so "Don't ask again" steps aside while it's ticked.
    final class QuitChoice: NSObject {
        let view: NSView
        let box: NSButton
        weak var suppression: NSButton?
        var ends: Bool { box.state == .on }

        init(sessions n: Int) {
            box = NSButton(checkboxWithTitle: n == 1 ? "End it" : "End them", target: nil, action: nil)
            box.state = .off
            box.sizeToFit()
            // Under the box's title, as macOS sets a checkbox's explanation.
            let note = NSTextField(wrappingLabelWithString: ServerRestart.afterRestart)
            note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            note.textColor = .secondaryLabelColor
            let width: CGFloat = 230, indent: CGFloat = 20
            note.frame.size = note.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width - indent, height: 200))
            view = NSView(frame: NSRect(x: 0, y: 0, width: width, height: box.frame.height + 2 + note.frame.height))
            box.frame.origin = NSPoint(x: 0, y: note.frame.height + 2)
            note.frame.origin = NSPoint(x: indent, y: 0)
            view.addSubview(box)
            view.addSubview(note)
            super.init()
            box.target = self
            box.action = #selector(toggled)
        }

        @objc func toggled() {
            suppression?.isEnabled = !ends
            if ends { suppression?.state = .off }
        }
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard bench == nil, let manager else { return .terminateNow }
        let kept = manager.serverSessionsLive.count
        // An update always restarts everything, so its server is the new one too: Update or Later only.
        if let updater, updater.installing || updater.installsOnQuit {
            if !quitDecided, kept > 0 || manager.busyStoppedByQuit > 0 {
                let alert = NSAlert("Update Corral now?", "Your sessions restart with it. \(ServerRestart.afterRestart)", buttons: ["Update", "Later"])
                guard runAlert(alert) == .alertFirstButtonReturn else { return cancelQuit() }
            }
            if kept > 0 { manager.endBackgroundSessionsForQuit() }
            return .terminateNow
        }
        if !quitDecided, kept > 0, manager.workspace.settings.askOnQuit {
            let end = QuitChoice(sessions: kept)
            let alert = NSAlert("Quit Corral?", "\(kept) session\(kept == 1 ? " keeps" : "s keep") running in the background.", buttons: ["Quit", "Cancel"])
            alert.accessoryView = end.view
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Don't ask again"
            end.suppression = alert.suppressionButton
            guard runAlert(alert) == .alertFirstButtonReturn else { return cancelQuit() }
            endOnQuit = end.ends
            if !endOnQuit, alert.suppressionButton?.state == .on { manager.setAskOnQuit(false) }
        }
        // Background sessions end only once the quit is certain.
        func quit() -> NSApplication.TerminateReply {
            if endOnQuit { manager.endBackgroundSessionsForQuit() }
            return .terminateNow
        }
        let busy = manager.busyStoppedByQuit
        guard busy > 0 else { return quit() }
        let alert = NSAlert("Quit Corral?", "\(busy) agent\(busy == 1 ? " is" : "s are") working. \(busy == 1 ? "It continues" : "They continue") when Corral opens.", buttons: ["Quit", "Cancel"])
        guard runAlert(alert) == .alertFirstButtonReturn else { return cancelQuit() }
        return quit()
    }

    private func cancelQuit() -> NSApplication.TerminateReply {
        relaunchOnQuit = false
        quitDecided = false
        endOnQuit = false
        return .terminateCancel
    }

    public func applicationWillTerminate(_ notification: Notification) {
        manager?.prepareForTermination()
        if relaunchOnQuit { openAgain(updater.map { $0.installsOnQuit || $0.installing } ?? false) }
    }

    // MARK: Notifications

    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        // Called on Notification Center's queue, not necessarily main.
        let info = response.notification.request.content.userInfo
        let id = (info["session"] as? String).flatMap(UUID.init)
        let prompt = info["prompt"] as? String
        let action = response.actionIdentifier
        DispatchQueue.main.async { [weak self] in
            guard let self, let manager = self.manager,
                  manager.respondToNotification(action: action, session: id, prompt: prompt) else { return }
            self.openNotification(session: id)
        }
        completionHandler()
    }

    /// A clicked notification brings Corral forward on its session (the test one just on the window).
    func openNotification(session id: UUID?) {
        guard let main, let manager else { return }
        main.showWindow(nil)
        NSApp.activate()
        if let id { manager.reveal(id) }
    }

    /// Corral in front: still a banner (Settings › Notifications decides whether one is posted at all).
    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    // MARK: Integrations

    @objc func installIntegrations(_ sender: Any?) {
        let paths = manager.env.integrationPaths
        manager.refreshIntegrations()
        let upgrade = manager.integrations.piHook == .older
        let plan = manager.missingIntegrations + (upgrade ? [.pi] : [])
        guard !plan.isEmpty else {
            let done = NSAlert(manager.integrations.piHook == .custom ? "Existing PI extension left unchanged. See Settings › Agents." : "All agent integrations are installed.")
            _ = runAlert(done)
            return
        }
        let alert = NSAlert(upgrade ? "Update status hooks?" : "Install status hooks?",
                            Self.integrationText(plan) + (upgrade ? " The older Corral PI extension will be updated." : ""),
                            buttons: [upgrade ? "Update" : "Install", "Cancel"])
        guard runAlert(alert) == .alertFirstButtonReturn else { return }
        var errors: [String] = []
        do { if plan.contains(.claude) { _ = try Integrations.installClaude(settingsURL: paths.claudeSettings) } } catch { errors.append("Claude: \(error.localizedDescription)") }
        do { if plan.contains(.opencode) { try Integrations.installOpenCode(pluginDir: paths.opencodePluginDir) } } catch { errors.append("OpenCode: \(error.localizedDescription)") }
        do { if plan.contains(.codex) { try Integrations.updateCodex(hooksURL: paths.codexHooks) } } catch { errors.append("Codex: \(error.localizedDescription)") }
        do { if plan.contains(.pi) { try Integrations.installPi(extensionDir: paths.piExtensionDir, upgrade: upgrade) } } catch { errors.append("PI: \(error.localizedDescription)") }
        for agent in plan { manager.setHooksRemoved(agent, false) }
        manager.refreshIntegrations()
        if !errors.isEmpty {
            let e = NSAlert("Some integrations failed", errors.joined(separator: "\n"))
            _ = runAlert(e)
        }
    }

    /// The install prompt's text: what the hooks do, no file paths (Settings › Agents lists those).
    static func integrationText(_ agents: [AgentKind]) -> String {
        let names = agents.map(\.displayName)
        let list = names.count < 2 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        return "Corral adds status hooks to \(list), so the sidebar shows when an agent is working, waiting "
            + "for input or done. They do nothing outside Corral."
            + (agents.contains(.claude) ? " Your Claude Code settings are backed up first." : "")
            + (agents.contains(.codex) ? " Review the Corral hooks in Codex with /hooks." : "")
            + "\n\nRunning agents pick them up on their next start."
    }

    @objc func openGhosttyConfig(_ sender: Any?) {
        let path = terminals.configPath
        if !path.isEmpty { manager.env.openURL(URL(fileURLWithPath: path)) }
    }

    @objc func reloadGhosttyConfig(_ sender: Any?) { manager.reloadTerminalConfig() }

    // MARK: Menu

    func buildMenu() -> NSMenu {
        let bar = NSMenu()
        func menu(_ title: String, _ items: [NSMenuItem]) {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            top.submenu = m
            bar.addItem(top)
        }
        func arrow(_ key: Int) -> String { String(Character(UnicodeScalar(UInt16(key))!)) }
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [.command], tag: Int = 0) -> NSMenuItem {
            let mi = NSMenuItem(title: title, action: action, keyEquivalent: key)
            mi.keyEquivalentModifierMask = mods
            mi.tag = tag
            return mi
        }

        var appItems = [item("About Corral", #selector(showAbout(_:)))]
        if updater != nil { appItems.append(item("Check for Updates…", #selector(checkForUpdates(_:)))) }
        menu("Corral", appItems + [
            .separator(),
            item("Settings…", #selector(showSettings(_:)), ","),
            .separator(),
            item("Open Ghostty Config", #selector(openGhosttyConfig(_:)), ",", [.command, .option]),
            item("Reload Ghostty Config", #selector(reloadGhosttyConfig(_:)), ",", [.command, .shift]),
            .separator(),
            item("Hide Corral", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            .separator(),
            item("Quit Corral", #selector(NSApplication.terminate(_:)), "q"),
            {
                let end = item("Quit and End Background Sessions…", #selector(AppDelegate.quitEndingSessions(_:)), "q", [.command, .option])
                end.isAlternate = true
                return end
            }(),
        ])
        menu("Session", [
            item("New Shell", #selector(MainWindowController.newShell(_:)), "t"),
            item("New Claude Session", #selector(MainWindowController.newClaude(_:)), "c", [.command, .control]),
            item("New OpenCode Session", #selector(MainWindowController.newOpenCode(_:)), "o", [.command, .control]),
            item("New Codex Session", #selector(MainWindowController.newCodex(_:)), "x", [.command, .control]),
            item("New PI Session", #selector(MainWindowController.newPi(_:)), "p", [.command, .control]),
            item("New Session…", #selector(MainWindowController.newSessionPicker(_:)), "n", [.command, .option]),
            item("New Session in Directory…", #selector(MainWindowController.newInDirectory(_:)), "t", [.command, .option]),
            item("New Folder", #selector(MainWindowController.newFolder(_:)), "n", [.command, .shift]),
            item("Run…", #selector(MainWindowController.showRunner(_:)), "r"),
            .separator(),
            item("Rename Session…", #selector(MainWindowController.renameSession(_:)), "r", [.command, .shift]),
            item("Close Session", #selector(MainWindowController.closeSession(_:)), "w"),
            item("Reopen Closed Session", #selector(MainWindowController.reopenClosed(_:)), "t", [.command, .shift]),
            .separator(),
            // Always in the menu (a custom shortcut for it survives), shown only with the tracker installed.
            item("Import from claude-sessions…", #selector(importFromTracker(_:))),
        ])
        if !trackerAvailable(), let session = bar.items.last?.submenu {
            session.items.suffix(2).forEach { $0.isHidden = true }
        }
        menu("Edit", [
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSResponder.selectAll(_:)), "a"),
            .separator(),
            item("Find in Scrollback…", #selector(MainWindowController.findInTerminal(_:)), "f"),
            item("Clear Screen", #selector(MainWindowController.clearTerminal(_:)), "k", [.command, .shift]),
        ])
        var goItems: [NSMenuItem] = [
            item("Search All Sessions…", #selector(MainWindowController.searchSessions(_:)), "k"),
            item("Next Session Needing Input", #selector(MainWindowController.nextAttention(_:)), "i"),
            .separator(),
            item("Next Session", #selector(MainWindowController.nextSession(_:)), "]", [.command, .shift]),
            item("Previous Session", #selector(MainWindowController.previousSession(_:)), "[", [.command, .shift]),
            item("Focus Sidebar", #selector(MainWindowController.focusSidebar(_:)), "e", [.command, .shift]),
            .separator(),
            // On the card first; ↑ / ↓ go on to the previous / next session in the sidebar.
            item("Focus Up", #selector(MainWindowController.focusUp(_:)), arrow(NSUpArrowFunctionKey), [.command, .option]),
            item("Focus Down", #selector(MainWindowController.focusDown(_:)), arrow(NSDownArrowFunctionKey), [.command, .option]),
            item("Focus Left", #selector(MainWindowController.focusLeft(_:)), arrow(NSLeftArrowFunctionKey), [.command, .option]),
            item("Focus Right", #selector(MainWindowController.focusRight(_:)), arrow(NSRightArrowFunctionKey), [.command, .option]),
            .separator(),
        ]
        for n in 1...9 {
            goItems.append(item(n == 9 ? "Last Session" : "Session \(n)", #selector(MainWindowController.selectSessionByNumber(_:)), "\(n)", tag: n))
        }
        menu("Go", goItems)
        menu("View", [
            item("Split Right", #selector(MainWindowController.splitRight(_:)), "d"),
            item("Split Down", #selector(MainWindowController.splitDown(_:)), "d", [.command, .shift]),
            item("Next Pane", #selector(MainWindowController.nextPane(_:)), "]"),
            item("Previous Pane", #selector(MainWindowController.previousPane(_:)), "["),
            .separator(),
            item("Toggle Sidebar", #selector(MainWindowController.toggleSidebarAction(_:)), "s", [.command, .control]),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let windowMenu = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        let wm = NSMenu(title: "Window")
        wm.addItem(item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"))
        wm.addItem(item("Zoom", #selector(NSWindow.performZoom(_:))))
        wm.addItem(item("Show Main Window", #selector(showMain(_:)), "1", [.command, .option]))
        windowMenu.submenu = wm
        bar.addItem(windowMenu)
        NSApp.windowsMenu = wm
        menu("Help", [item("Keyboard Shortcuts", #selector(MainWindowController.showShortcuts(_:)), "/")])
        NSApp.helpMenu = bar.items.last?.submenu
        shortcuts.register(bar)
        return bar
    }

    @objc func showMain(_ sender: Any?) { main.showWindow(nil) }

    @objc func checkForUpdates(_ sender: Any?) { updater?.checkForUpdates() }

    /// Takes over sessions from the Ghostty restore tracker (`claude-sessions`).
    @objc func importFromTracker(_ sender: Any?) {
        guard let binary = manager.env.trackerBinary else {
            let a = NSAlert("claude-sessions not found", "Expected ~/.local/bin/claude-sessions.")
            _ = runAlert(a)
            return
        }
        TrackerCLI.list(binary: binary) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                let a = NSAlert("Couldn't read claude-sessions", error.localizedDescription)
                _ = self.runAlert(a)
            case .success(let rows):
                let plan = TrackerImport.plan(rows, known: self.manager.knownAgentSessionIds)
                let a = NSAlert(plan.isEmpty ? "Nothing to take over yet" : "Take over \(plan.actions.count) session\(plan.actions.count == 1 ? "" : "s") from Ghostty?", TrackerImport.summary(plan))
                if plan.isEmpty {
                    _ = self.runAlert(a)
                    return
                }
                a.addButton(withTitle: "Take Over")
                a.addButton(withTitle: "Cancel")
                guard self.runAlert(a) == .alertFirstButtonReturn else { return }
                let ids = self.manager.importTracked(plan)
                TrackerCLI.forget(binary: binary, ids: ids) { result in
                    if case .failure(let error) = result {
                        let f = NSAlert("Imported, but claude-sessions still lists them", "Run `claude-sessions forget \(ids.joined(separator: " "))` so Ghostty won't reopen them.\n\n\(error.localizedDescription)")
                        _ = self.runAlert(f)
                    }
                }
            }
        }
    }
    private var about: AboutWindowController?
    @objc func showAbout(_ sender: Any?) {
        let c = about ?? AboutWindowController()
        about = c
        NSApp.activate(ignoringOtherApps: true)
        c.showWindow(sender)
    }

    @objc func showSettings(_ sender: Any?) { settings.present() }
    @objc func showApplicationsSettings(_ sender: Any?) { settings.present(pane: .applications) }

    private var appItemsShown: ([TerminalApp], [String])?

    /// Session menu: one item per application, after New Folder (their shortcuts live with these items).
    /// Uninstalled ones stay in it hidden, as the agents' do, so their shortcuts are kept.
    func refreshAppItems(in menu: NSMenu) {
        let apps = manager.applications.filter { $0.agent == nil }
        let shown = Self.sessionMenuApps(manager).map(\.id)
        guard appItemsShown.map({ $0.0 != apps || $0.1 != shown }) ?? true,
              let session = menu.items.first(where: { $0.submenu?.items.contains { $0.action == #selector(MainWindowController.newFolder(_:)) } == true })?.submenu,
              let anchor = session.items.firstIndex(where: { $0.action == #selector(MainWindowController.newFolder(_:)) }) else { return }
        appItemsShown = (apps, shown)
        for item in session.items where item.action == ShortcutStore.appAction || item.representedObject as? String == "apps" {
            session.removeItem(item)
        }
        var at = anchor + 1
        if !shown.isEmpty {
            let gap = NSMenuItem.separator()
            gap.representedObject = "apps"
            session.insertItem(gap, at: at)
            at += 1
        }
        for app in apps {
            let item = NSMenuItem(title: "Start \(app.name)", action: ShortcutStore.appAction, keyEquivalent: "")
            item.tag = app.tag
            item.isHidden = !shown.contains(app.id)
            session.insertItem(item, at: at)
            at += 1
        }
        shortcuts.refreshApps()
    }

    /// Agents have theirs already: New <Agent> Session.
    static func sessionMenuApps(_ m: SessionManager) -> [TerminalApp] { m.shownApplications.filter { $0.agent == nil } }

    /// Settings › Shortcuts (Customize… in the ⌘/ sheet).
    @objc func customizeShortcuts(_ sender: Any?) {
        main?.shortcutsPopover?.performClose(nil)
        settings.present(pane: .shortcuts)
    }
}
