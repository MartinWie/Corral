import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Settings › Applications: what they start, their icons, menu items, shortcuts and the Settings page.
@MainActor
struct ApplicationsTests {
    @Test func defaultsAndSaving() throws {
        #expect(AppSettings().applications.map(\.id) == ["claude", "pi", "opencode", "codex", "vim", "nvim", "grok"])
        let old = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))
        #expect(old.applications == TerminalApp.defaults && TerminalApp.defaults.nextTag == 7)

        let f = Fixture()
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        var htop = TerminalApp(name: "htop", command: "htop", icon: "text:📈", tag: m.applications.nextTag)
        m.saveApplication(htop)
        htop.name = "Top"
        m.saveApplication(htop)
        #expect(m.applications.count == 8 && m.applications.last?.name == "Top")
        m.removeApplication("vim")
        m.removeApplication("claude")
        #expect(m.application("vim") == nil)
        m.restoreDefaultApplications()
        #expect(m.applications.map(\.id) == TerminalApp.defaults.map(\.id) + [htop.id])
        // An app saved with a default's tag (older builds) gets its own when the defaults come back.
        m.removeApplication("grok")
        m.saveApplication(TerminalApp(id: "mine", name: "Mine", command: "mine", icon: "text:M", tag: 6))
        m.restoreDefaultApplications()
        #expect(Set(m.applications.map(\.tag)).count == m.applications.count)
    }

    @Test func launchingStartsTheAgentOrTheCommand() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        let claude = m.launch(try #require(m.application("claude")))
        let record = try #require(m.workspace.sessions[claude])
        #expect(record.agent == .claude && record.app == "claude")
        #expect(f.terminal(claude)?.launch.command?.contains("claude") == true)
        #expect(m.appIcon(for: record) == "builtin:claude")

        var app = try #require(m.application("vim"))
        app.directory = "/"
        let vim = m.launch(app)
        let v = try #require(m.workspace.sessions[vim])
        #expect(v.cwd == "/" && f.terminal(vim)?.launch.cwd == "/")
        #expect(v.agent == .shell && v.app == "vim" && v.displayTitle == "Vim")
        let launch = try #require(f.terminal(vim)?.launch)
        #expect(launch.initialInput?.contains("vim") == true || launch.command?.contains("vim") == true)
        #expect(m.appIcon(for: v) == "builtin:vim")
        // A plain shell has none; one running an agent shows that agent's.
        var shell = SessionRecord(cwd: "/")
        #expect(m.appIcon(for: shell) == nil && m.appIcon(for: shell, agent: .pi) == "builtin:pi")
        shell.app = "gone"
        #expect(m.appIcon(for: shell) == nil)
        // The idle app logo gives way to the spinner while working.
        let row = SessionRowView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        row.configure(.make(title: "Vim", status: LiveStatus(), agent: .shell, icon: m.appIcon(for: v), cwd: "/"), session: vim, animated: false)
        #expect(row.icon.look == .logo("builtin:vim", quiet: false))
        var working = LiveStatus()
        working.activity = .working
        row.configure(.make(title: "Vim", status: working, agent: .shell, icon: m.appIcon(for: v), cwd: "/"), session: vim, animated: false)
        #expect(row.icon.look == .working && row.icon.look?.parts == .ring)
    }

    @Test func iconsDrawAndPickedImagesAreKept() throws {
        for name in AppIcons.builtins { #expect(AppIcons.image("builtin:\(name)", size: 16)?.cgImage(forProposedRect: nil, context: nil, hints: nil) != nil) }
        #expect(AppIcons.image("symbol:terminal", size: 16) != nil && AppIcons.image("text:🦊", size: 16) != nil)
        #expect(AppIcons.image("builtin:nope", size: 16) == nil && AppIcons.image("bogus", size: 16) == nil)
        #expect(AppIcons.image("image:../x.png", size: 16) == nil)

        let f = Fixture()
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        let png = f.dir.appendingPathComponent("pick.png")
        let src = AppIcons.image("builtin:vim", size: 32)!
        let rep = NSBitmapImageRep(data: src.tiffRepresentation!)!
        try rep.representation(using: .png, properties: [:])!.write(to: png)
        let icon = try #require(m.importIcon(png))
        let file = m.iconsFolder.appendingPathComponent(String(icon.dropFirst(6)))
        #expect(FileManager.default.fileExists(atPath: file.path) && FileManager.default.fileExists(atPath: png.path))
        AppIcons.folder = m.iconsFolder
        #expect(AppIcons.image(icon, size: 16) != nil)
        let text = f.dir.appendingPathComponent("not.png")
        try Data("hello".utf8).write(to: text)
        #expect(m.importIcon(text) == nil)
        // Used by an app: kept; replaced: gone.
        var app = TerminalApp(name: "Mine", command: "mine", icon: icon, tag: 50)
        m.saveApplication(app)
        m.removeIconFile(icon)
        #expect(FileManager.default.fileExists(atPath: file.path))
        app.icon = "text:M"
        m.saveApplication(app)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func menuItemsCarryShortcuts() {
        let suite = scratchSuite("corral-apps")
        defer { removeSuite(suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let id = ShortcutStore.appPrefix + "4"
        defaults.set([id: KeyCombo(key: "v", mods: [.command, .option]).encoded], forKey: ShortcutStore.defaultsKey)
        let store = ShortcutStore(defaults: defaults)
        let bar = NSMenu(), top = NSMenuItem(title: "Session", action: nil, keyEquivalent: ""), session = NSMenu(title: "Session")
        top.submenu = session
        bar.addItem(top)
        session.addItem(NSMenuItem(title: "New Folder", action: #selector(MainWindowController.newFolder(_:)), keyEquivalent: ""))
        store.register(bar)
        // Not in the menu yet (the workspace loads later): its shortcut waits.
        #expect(store.overrides[id] != nil)
        let vim = NSMenuItem(title: "Start Vim", action: ShortcutStore.appAction, keyEquivalent: "")
        vim.tag = 4
        session.addItem(vim)
        store.refreshApps()
        #expect(store.action(id)?.title == "Start Vim" && vim.keyEquivalent == "v")
        let popup = MainWindowController.applicationsMenu(TerminalApp.defaults, target: self as AnyObject)
        #expect(popup.items.count == TerminalApp.defaults.count + 2 && popup.items.last?.title == "Manage Applications…")
        #expect(popup.items.first?.image != nil)
        session.removeItem(vim)
        store.refreshApps()
        #expect(store.overrides[id] == nil && store.action(id) == nil)
    }

    /// A shortcut given to Start Claude Code (before agents lost their Start items) moves to New Claude Session.
    @Test func agentStartShortcutsMoveToNewSession() {
        let suite = scratchSuite("corral-apps-agents")
        defer { removeSuite(suite) }
        let defaults = UserDefaults(suiteName: suite)!
        let combo = KeyCombo(key: "k", mods: [.command, .option])
        defaults.set([ShortcutStore.appPrefix + "1": combo.encoded], forKey: ShortcutStore.defaultsKey)
        let store = ShortcutStore(defaults: defaults)
        let bar = NSMenu(), top = NSMenuItem(title: "Session", action: nil, keyEquivalent: ""), session = NSMenu(title: "Session")
        top.submenu = session
        bar.addItem(top)
        let claude = NSMenuItem(title: "New Claude Session", action: #selector(MainWindowController.newClaude(_:)), keyEquivalent: "c")
        claude.keyEquivalentModifierMask = [.command, .control]
        session.addItem(claude)
        store.register(bar)
        store.refreshApps()
        #expect(store.overrides[ShortcutStore.appPrefix + "1"] == nil)
        #expect(claude.keyEquivalent == "k" && claude.keyEquivalentModifierMask == [.command, .option])
    }

    @Test(.ownsGlobals) func settingsPageAddsEditsAndRemoves() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let pane = ApplicationsPane(manager: f.manager)
        #expect(pane.list.rows.count == 7 && pane.restoreButton.isHidden)
        var fill: (AppForm) -> Void = { _ in }
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        Presenter.alert = { _, _, done in
            if let form = pane.form { fill(form) }
            done(answer)
        }
        fill = { form in
            form.name.stringValue = "Lazygit"
            form.command.stringValue = "lazygit"
            form.iconText.stringValue = "🌿"
            form.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: form.iconText))
        }
        pane.addClicked(nil)
        let added = try #require(f.manager.applications.last)
        #expect(added.name == "Lazygit" && added.icon == "text:🌿" && added.tag == 7 && pane.list.rows.count == 8)
        // An empty command isn't saved; Cancel keeps it as it was.
        fill = { $0.command.stringValue = "" }
        let edit = NSButton()
        edit.tag = 7
        pane.editClicked(edit)
        #expect(f.manager.applications.last == added)
        fill = { form in
            form.iconText.stringValue = "hammer"
            form.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: form.iconText))
            form.iconMenu.selectItem(at: 3)
            form.iconChosen(form.iconMenu)
        }
        answer = .alertSecondButtonReturn
        pane.editClicked(edit)
        #expect(f.manager.applications.last == added)
        answer = .alertFirstButtonReturn
        pane.editClicked(edit)
        #expect(f.manager.applications.last?.icon == "builtin:vim")
        // Agents start as themselves: no command to edit.
        fill = { #expect(!$0.command.isEnabled) }
        edit.tag = 1
        pane.editClicked(edit)
        fill = { _ in }
        pane.removeClicked(edit)
        #expect(f.manager.application("claude") == nil && !pane.restoreButton.isHidden)
        pane.restoreClicked(nil)
        #expect(f.manager.application("claude") != nil && pane.list.rows.count == 8)
    }

    /// A shell session's reported command (OSC 7577) starts again on restore, only for trusted programs.
    @Test func reportedCommandsResumeWhenTrusted() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let shell = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let agent = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let nvim = ProgramResume.Command(argv: ["nvim", "-S", "it's.vim"], cwd: f.dir.path)
        func report(_ c: ProgramResume.Command?, _ id: UUID) {
            let line = ProgramResume.hookLine(session: id, c)!
            f.manager.handleHook(HookWire.decode(line: line)!)
        }
        report(nvim, shell)
        report(nvim, agent)
        #expect(f.manager.workspace.sessions[shell]?.resume == nvim && f.manager.workspace.sessions[agent]?.resume == nil)
        #expect(f.manager.live[shell]?.status.hooksSeen == false, "not a status signal")
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        f.makeManager()
        f.manager.start()
        f.manager.restore(shell)
        let launch = try #require(f.terminal(shell)?.launch)
        let line = #"/usr/bin/env -- nvim -S 'it'\''s.vim'"#
        #expect(launch.initialInput?.contains(line) == true || launch.command?.contains(line) == true, "\(launch)")
        #expect(launch.cwd == f.dir.path)

        // Not trusted, or its directory gone: a plain shell.
        let m: SessionManager = f.manager
        m.setResumePrograms(["vim", " vim", "a/b", ""])
        #expect(m.workspace.settings.resumePrograms == ["vim"])
        let r = try #require(m.workspace.sessions[shell])
        #expect(m.resumable(r) == nil)
        m.setResumePrograms(["nvim"])
        var gone = r
        gone.resume?.cwd = "/nonexistent-corral"
        #expect(m.resumable(r) == nvim && m.resumable(gone) == nil)
        // Only a bare name, and no argument that runs commands.
        for argv in [["/tmp/x/nvim"], ["nvim", "-c", "!sh"], ["nvim", "--cmd", "x"], ["nvim", "+!sh"]] {
            var risky = r
            risky.resume = .init(argv: argv)
            #expect(m.resumable(risky) == nil, "\(argv)")
        }
        report(nil, shell)
        #expect(m.workspace.sessions[shell]?.resume == nil)
    }

    /// Shipped applications show once installed; the user's always. Agents get no Start item: New <Agent> Session is theirs.
    @Test(.ownsGlobals) func uninstalledShippedAppsHide() throws {
        var found: Set<String> = ["nvim"]
        let f = Fixture {
            $0.agentInstalled = { agent, _ in agent != .pi }
            $0.commandInstalled = { found.contains($0) }
        }
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        m.refreshInstalledAgents()
        #expect(m.shownApplications.map(\.id) == ["claude", "opencode", "codex", "nvim"])
        m.saveApplication(TerminalApp(id: "own", name: "Lazygit", command: "lazygit", icon: "symbol:terminal", tag: 7))
        found.insert("vim")
        m.refreshInstalledAgents()
        #expect(m.shownApplications.map(\.id) == ["claude", "opencode", "codex", "vim", "nvim", "own"])
        #expect(AppDelegate.sessionMenuApps(m).map(\.id) == ["vim", "nvim", "own"])
        let pane = ApplicationsPane(manager: m)
        #expect(pane.list.rows.count == 6)

        // The Applications button shows an agent's New Session shortcut.
        let bar = NSMenu(), top = NSMenuItem(title: "Session", action: nil, keyEquivalent: ""), session = NSMenu(title: "Session")
        top.submenu = session
        bar.addItem(top)
        let newClaude = NSMenuItem(title: "New Claude Session", action: #selector(MainWindowController.newClaude(_:)), keyEquivalent: "c")
        session.addItem(newClaude)
        #expect(MainWindowController.appItem(in: bar, app: try #require(m.application("claude"))) === newClaude)
        #expect(MainWindowController.appItem(in: bar, app: try #require(m.application("vim"))) == nil)

        // Start again after a restart: the program joins resumePrograms, unticked it leaves.
        Presenter.alert = { _, _, done in
            pane.form?.restarts.state = .off
            done(.alertFirstButtonReturn)
        }
        let edit = NSButton()
        edit.tag = 4
        pane.editClicked(edit)
        #expect(m.workspace.settings.resumePrograms == ["nvim"])
        Presenter.alert = { _, _, done in
            #expect(pane.form?.restarts.state == .off)
            pane.form?.restarts.state = .on
            done(.alertFirstButtonReturn)
        }
        edit.tag = 7
        pane.editClicked(edit)
        #expect(m.workspace.settings.resumePrograms == ["nvim", "lazygit"])
        // A changed command takes the old program out; removing the app takes its program out.
        Presenter.alert = { _, _, done in
            pane.form?.command.stringValue = "lazygit2"
            done(.alertFirstButtonReturn)
        }
        pane.editClicked(edit)
        #expect(m.workspace.settings.resumePrograms == ["nvim", "lazygit2"])
        m.removeApplication("own")
        #expect(m.workspace.settings.resumePrograms == ["nvim"])
        // An edited shipped app is the user's: shown whatever is installed.
        var pi = try #require(m.application("pi"))
        pi.command = "pi --verbose"
        m.saveApplication(pi)
        var grok = try #require(m.application("grok"))
        grok.command = "grok --fast"
        m.saveApplication(grok)
        #expect(m.shownApplications.contains { $0.id == "grok" } && m.shownApplications.contains { $0.id == "pi" })
        // Hidden ones are disabled in the menu (they stay in it, keeping their shortcuts).
        let w = MainWindowController(manager: m)
        let hidden = NSMenuItem(title: "Start Vim", action: ShortcutStore.appAction, keyEquivalent: "")
        hidden.tag = 4
        #expect(w.validateMenuItem(hidden))
        found.remove("vim")
        m.refreshInstalledAgents()
        #expect(!w.validateMenuItem(hidden))
        // One typed in before the checkbox (no application of its own) shows, and can go.
        pane.refresh()
        let before = pane.list.rows.count
        m.setResumePrograms(["nvim", "htop"])
        pane.refresh()
        #expect(pane.otherResumes == ["htop"] && pane.list.rows.count == before + 1)
        let gone = NSButton()
        gone.tag = 0
        pane.removeResumeClicked(gone)
        #expect(m.workspace.settings.resumePrograms == ["nvim"] && pane.list.rows.count == before)
        #expect(TerminalApp.program(of: "/usr/bin/vim x") == nil && TerminalApp.program(of: " htop -d 5") == "htop")
    }

    /// Run… (⌘R): agents, applications, other open sessions and enabled menu commands, best matches first.
    @Test func runnerListsEverythingItCanRun() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        m.newSession(agent: .shell, cwd: f.dir.path)
        let a = try #require(m.workspace.selected)
        m.rename(a, to: "Release notes")
        m.newSession(agent: .shell, cwd: f.dir.path)
        let current = try #require(m.workspace.selected)
        let menu = NSMenu()
        let session = NSMenuItem(title: "Session", action: nil, keyEquivalent: "")
        session.submenu = NSMenu(title: "Session")
        session.submenu?.autoenablesItems = false
        let rename = NSMenuItem(title: "Rename Session…", action: #selector(MainWindowController.renameSession(_:)), keyEquivalent: "r")
        session.submenu?.items = [rename,
                                  NSMenuItem(title: "Run…", action: #selector(MainWindowController.showRunner(_:)), keyEquivalent: "r")]
        menu.addItem(session)
        let extras = LaunchPickerController.extras(m, menu: menu, current: current)
        #expect(extras.contains { $0.kind == .app("vim") && $0.icon == "builtin:vim" })
        #expect(!extras.contains { $0.kind == .app("claude") }, "agents are offered as agents")
        #expect(extras.contains { $0.kind == .session(a) && $0.title == "Release notes" })
        #expect(!extras.contains { $0.kind == .session(current) })
        let commands = extras.filter { if case .command = $0.kind { true } else { false } }
        #expect(commands.map(\.title) == ["Rename Session"], "\(commands)")
        #expect(commands.first?.detail == "Session · ⌘R", "\(commands)")
        // Title matches rank before detail-only ones.
        let ranked = LaunchPickerController.ranked(extras, query: "re")
        #expect(ranked.first?.title == "Release notes" || ranked.first?.title == "Rename Session")
        #expect(LaunchPickerController.ranked(extras, query: "nvim").first?.kind == .app("nvim"))
    }
}
