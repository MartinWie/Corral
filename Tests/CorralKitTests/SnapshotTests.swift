import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Opt-in: CORRAL_SNAPSHOTS=<dir> renders the main window offscreen (light + dark) with sessions in
/// every state, for visual review without putting anything on screen.
@MainActor
@Suite(.serialized)
struct SnapshotTests {
    nonisolated static let dir = ProcessInfo.processInfo.environment["CORRAL_SNAPSHOTS"]

    /// Builds a realistic workspace: folders, agents in every state, closed sessions, a background job.
    static func populate(_ f: Fixture) {
        let m = f.manager!
        let infra = m.newFolder(name: "Photo Library", directory: f.dir.path)
        let cart = m.newFolder(name: "Garden Planner")
        func add(_ title: String, _ agent: AgentKind, in folder: UUID?, _ signals: [Signal]) {
            m.newSession(agent: agent, cwd: f.dir.path, folder: .some(folder))
            let id = m.workspace.selected!
            // Running sessions: the launch cover has its own gallery (ContainerTests.cardGallery).
            m.launchReady(id)
            m.rename(id, to: title)
            for s in signals { m.apply(s, to: id) }
        }
        f.effects.active = false
        add("APP-66947 replica conflicts", .claude, in: infra,
            [.hook(HookEvent(agent: .claude, event: "PermissionRequest", message: "Bash: ./gradlew test --tests Replica*"))])
        add("Library error rates", .claude, in: infra, [.hook(HookEvent(agent: .claude, event: "UserPromptSubmit"))])
        add("Thumb sizes for HEIC", .opencode, in: infra,
            [.hook(HookEvent(agent: .opencode, event: "session.status", status: "busy")),
             .hook(HookEvent(agent: .opencode, event: "session.idle"))])
        add("EXIF metadata import", .claude, in: cart, [])
        add("gradle build", .shell, in: cart, [.commandFinished(exitCode: 1, seconds: 42)])
        add("websocket refactor", .pi, in: nil, [.hook(HookEvent(agent: .pi, event: "agent_start"))])
        add("~/Documents/Code", .shell, in: nil, [])
        m.newSession(agent: .shell, cwd: f.dir.path, folder: .some(nil))
        let closed = m.workspace.selected!
        m.rename(closed, to: "Kafka consumer lag")
        m.close(closed)
        m.applyBackground([BackgroundAgent(id: "272cff61", sessionId: "272cff61-x", name: "EU/US/APAC/LATAM S3 migration",
                                           cwd: f.dir.path, state: "blocked", needs: "trigger reindex job")])
        m.select(m.workspace.openSessionsInOrder[1])
    }

    /// The galleries show running sessions; no launch cover or "Starting…" leaks into them.
    @Test func populatedWorkspaceHasNoLaunchingSessions() {
        let f = Fixture()
        defer { f.cleanup() }
        Self.populate(f)
        #expect(f.manager.launchingCount == 0)
    }

    static func render(_ view: NSView, to url: URL) {
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }

    /// The keyboard-shortcuts sheet from the real menu, on a popover-like background.
    @Test(.enabled(if: dir != nil)) func shortcutsSheet() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let menu = AppDelegate(makeTerminals: { FakeFactory() }).buildMenu()
        for (name, appearance, bg, fg) in [("dark", NSAppearance.Name.darkAqua, UInt32(0x1E1E2E), UInt32(0xCDD6F4)),
                                           ("light", .aqua, 0xFDF6E3, 0x657B83)] {
            Theme.update(background: RGB(hex: bg).color, foreground: RGB(hex: fg).color, windowTheme: nil)
            let sheet = ShortcutsView(sections: ShortcutList.sections(from: menu))
            let box = NSBox()
            box.boxType = .custom
            box.titlePosition = .noTitle
            box.borderWidth = 0
            box.cornerRadius = 10
            box.fillColor = .windowBackgroundColor
            box.contentViewMargins = .zero
            box.contentView = sheet
            box.appearance = NSAppearance(named: appearance)
            box.frame = NSRect(origin: .zero, size: sheet.fittingSize)
            Self.render(box, to: out.appendingPathComponent("shortcuts-\(name).png"))
        }
    }

    @Test(.enabled(if: dir != nil)) func about() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let c = AboutWindowController()
        let window = try #require(c.window)
        for (name, appearance) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)] {
            window.appearance = NSAppearance(named: appearance)
            let v = try #require(window.contentView?.superview)
            v.layoutSubtreeIfNeeded()
            let rep = try #require(v.bitmapImageRepForCachingDisplay(in: v.bounds))
            v.cacheDisplay(in: v.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("about-\(name).png"))
        }
    }

    /// Settings › Agents at its smallest and a tall window.
    @Test(.enabled(if: dir != nil)) func agentSettings() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let f = Fixture()
        defer { f.cleanup() }
        let c = SettingsWindowController(manager: f.manager), window = try #require(c.window)
        f.manager.setModels(AgentModels(easy: "openai-codex/gpt-5.2-codex-fast", medium: "openai/gpt-5.2"), for: .pi)
        c.refresh()
        c.show(.agents, animated: false)
        for (name, size) in [("small", SettingsWindowController.minSize), ("tall", NSSize(width: 820, height: 1500))] {
            window.setContentSize(size)
            let v = try #require(window.contentView)
            v.layoutSubtreeIfNeeded()
            let rep = try #require(v.bitmapImageRepForCachingDisplay(in: v.bounds))
            v.cacheDisplay(in: v.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("agents-\(name).png"))
        }
    }

    /// Every Settings page at full length, dark and light.
    @Test(.ownsGlobals, .enabled(if: dir != nil)) func settingsPages() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let f = Fixture.withHooks()
        defer { f.cleanup(); Theme.update(background: nil, foreground: nil, windowTheme: nil) }
        _ = try BotsPageTests.populate(f)
        f.manager.setHosts([RemoteHost(name: "Build Server", target: "box")])
        for (name, bg, fg) in [("dark", UInt32(0x282C34), UInt32(0xFFFFFF)), ("light", 0xFFFFFF, 0x1D1D1F)] {
            Theme.update(background: RGB(hex: bg).color, foreground: RGB(hex: fg).color, windowTheme: nil)
            let c = SettingsWindowController(manager: f.manager), window = try #require(c.window)
            for pane in SettingsPane.allCases {
                c.show(pane, animated: false)
                window.setContentSize(SettingsWindowController.minSize)
                window.contentView?.layoutSubtreeIfNeeded()
                let long = c.pages[pane]?.stack.fittingSize.height ?? 0
                window.setContentSize(NSSize(width: SettingsWindowController.minSize.width, height: max(SettingsWindowController.minSize.height, long + 60)))
                Self.render(try #require(window.contentView), to: out.appendingPathComponent("page-\(pane)-\(name).png"))
            }
        }
    }

    /// Settings › Servers with sandboxes in each state, and the page over a session whose sandbox is being built.
    @Test(.ownsGlobals, .enabled(if: dir != nil)) func sandboxes() async throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let s = try SandboxManagerTests.Setup(), m = s.m
        defer { s.f.cleanup(); Theme.update(background: nil, foreground: nil, windowTheme: nil) }
        let runs = RemoteHost.sandbox(name: "Web research"), old = RemoteHost.sandbox(name: "Try a repo") { ($0.keep, $0.closedAt) = (.session, Date(timeIntervalSinceNow: -2 * 86400)) }
        let builds = RemoteHost.sandbox(name: "Website") { $0.agents = [.codex] }
        var server = try FakeHost(in: s.f.dir).host
        (server.name, server.target) = ("Build Server", "box")
        m.setHosts([server, runs, old, builds, .sandbox(name: "Notes")])
        m.newSession(agent: .claude, cwd: "/home/agent", host: .some(runs.id))
        await waitUntil { m.sandboxes.phase(runs.id) == .running }
        try s.fake.put(.volume, "corral-sandbox-old", labels: [Docker.label: UUID().uuidString, Docker.ownerLabel: m.sandboxes.docker().owner])
        try s.fake.slowBuild(true)
        let session = m.newSession(agent: .codex, cwd: "/home/agent", title: "Update the start page", host: .some(builds.id))
        await waitUntil { m.sandboxes.phase(builds.id) == .building(.init(at: 2, of: 2)) }
        await withCheckedContinuation { done in m.sandboxes.look { done.resume() } }
        m.sandboxes.measure()
        await waitUntil { m.sandboxes.use[runs.id]?.memory != nil }
        for (name, bg, fg) in [("dark", UInt32(0x282C34), UInt32(0xFFFFFF)), ("light", 0xFFFFFF, 0x1D1D1F)] {
            (s.f.factory.backgroundColor, s.f.factory.foregroundColor) = (RGB(hex: bg).color, RGB(hex: fg).color)
            Theme.update(background: s.f.factory.backgroundColor, foreground: s.f.factory.foregroundColor, windowTheme: nil)
            let c = SettingsWindowController(manager: m), window = try #require(c.window)
            c.show(.servers, animated: false)
            window.setContentSize(NSSize(width: SettingsWindowController.minSize.width, height: 760))
            Self.render(try #require(window.contentView), to: out.appendingPathComponent("sandbox-page-\(name).png"))
            let w = MainWindowController(manager: m), main = try #require(w.window)
            m.select(session)
            main.setContentSize(NSSize(width: 1000, height: 620))
            Self.render(try #require(main.contentView), to: out.appendingPathComponent("sandbox-session-\(name).png"))
        }
    }

    /// The dialogs of the settings, as an alert holds them, and an open list.
    @Test(.ownsGlobals, .enabled(if: dir != nil)) func settingsDialogs() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let f = Fixture.withHooks(), shown = Presenter.list
        defer { f.cleanup(); Presenter.list = shown }
        Presenter.list = { _, _ in }
        _ = try BotsPageTests.populate(f)
        let host = RemoteHost(name: "Build Server", target: "me@box")
        f.manager.setHosts([host])
        let bots = f.manager.bots, bot = bots.bots[0]
        let triggers = [BotTrigger(bot: bot.id, name: "Morning", prompt: "Look at the open issues.", when: .every(minutes: 30))]
        let forms: [(String, NSView)] = [
            ("bot", BotEditor(bots, bot: bot)), ("kind", BotKindForm()), ("hermes", ConnectedBotEditor(bots, bot: nil, kind: .hermes)),
            ("channel", BotChannelEditor(bots, channel: bots.channels.first)),
            ("triggers", BotTriggersForm(bot: bot.id, triggers, channels: [], botName: bot.name, control: true)),
            ("server", HostForm(host: host, keys: ["~/.ssh/id_ed25519"], hasPassword: false,
                                start: .init(on: true, enabled: true, note: "Corral's server starts when Build Server starts, so triggers of its bots also run before this Mac connects.")).view),
            ("sandbox-new", SandboxForm(.sandbox(name: "Web research"), new: true, machine: nil, own: [])),
            ("sandbox-edit", SandboxForm(.sandbox(name: "Web research") { $0.folders = [.init(path: "/Projects/website", access: .write)] }, new: false,
                                         machine: .init(processors: 10, memory: 8 << 30), own: [])),
            ("iphone", PhonesPane.choiceGrid(access: .full, expiryDays: nil, person: "Kim", lan: false).grid),
            ("application", AppForm(app: TerminalApp.defaults[0], manager: f.manager).view),
        ]
        for (name, form) in forms {
            for look in [NSAppearance.Name.darkAqua, .aqua] {
                form.layoutSubtreeIfNeeded()
                let size = NSSize(width: max(form.frame.width, form.fittingSize.width), height: max(form.frame.height, form.fittingSize.height))
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: size.width + 40, height: size.height + 40), styleMask: [.titled], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: look)
                let back = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
                back.wantsLayer = true
                window.contentView = back
                form.frame = NSRect(origin: NSPoint(x: 20, y: 20), size: size)
                back.addSubview(form)
                window.effectiveAppearance.performAsCurrentDrawingAppearance { back.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
                Self.render(back, to: out.appendingPathComponent("dialog-\(name)-\(look == .aqua ? "light" : "dark").png"))
                form.removeFromSuperview()
            }
        }
    }

    /// Settings › Bots with a few bots and a channel, at its smallest.
    @Test(.ownsGlobals, .enabled(if: dir != nil)) func botSettings() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        _ = try BotsPageTests.populate(f)
        f.manager.setHosts([RemoteHost(name: "Build Server", target: "box")])
        let c = SettingsWindowController(manager: f.manager), window = try #require(c.window)
        c.show(.bots, animated: false)
        window.setContentSize(SettingsWindowController.minSize)
        let v = try #require(window.contentView)
        v.layoutSubtreeIfNeeded()
        let rep = try #require(v.bitmapImageRepForCachingDisplay(in: v.bounds))
        v.cacheDisplay(in: v.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])?.write(to: out.appendingPathComponent("settings-bots.png"))
    }

    /// A session per shipped application, each with its icon in the sidebar.
    @Test(.ownsGlobals, .enabled(if: dir != nil)) func applicationIcons() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Motion.enabled = false
        defer { Motion.enabled = true }
        let titles = ["claude": "Refactor photo import", "pi": "websocket refactor", "opencode": "Thumb sizes for HEIC",
                      "vim": "notes.md", "nvim": "~/Documents/Code", "grok": "Release notes draft"]
        for (name, appearance, bg, fg) in [("dark", NSAppearance.Name.darkAqua, 0x1E1E2E as UInt32, 0xCDD6F4 as UInt32),
                                           ("light", .aqua, 0xFDF6E3, 0x657B83)] {
            let f = Fixture()
            defer { f.cleanup() }
            f.factory.backgroundColor = RGB(hex: bg).color
            f.factory.foregroundColor = RGB(hex: fg).color
            Theme.update(background: f.factory.backgroundColor, foreground: f.factory.foregroundColor, windowTheme: nil)
            let w = MainWindowController(manager: f.manager)
            let window = w.window!
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 900, height: 420))
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            if let item = w.split.splitViewItems.first, item.isCollapsed { item.isCollapsed = false }
            f.effects.active = false
            let folder = f.manager.newFolder(name: "Photo Library", directory: f.dir.path)
            for app in TerminalApp.defaults {
                let id = f.manager.launch(app, folder: .some(folder))
                f.manager.launchReady(id)
                f.manager.rename(id, to: titles[app.id] ?? app.name)
                if app.id == "claude" { f.manager.apply(.hook(HookEvent(agent: .claude, event: "UserPromptSubmit")), to: id) }
                if app.id == "opencode" {
                    f.manager.apply(.hook(HookEvent(agent: .opencode, event: "session.status", status: "busy")), to: id)
                    f.manager.apply(.hook(HookEvent(agent: .opencode, event: "session.idle")), to: id)
                }
            }
            // Closed ones show theirs too, quieter.
            let gone = f.manager.launch(TerminalApp.defaults[1], folder: .some(nil))
            f.manager.rename(gone, to: "Hi")
            f.manager.close(gone)
            let gone2 = f.manager.launch(TerminalApp.defaults[4], folder: .some(nil))
            f.manager.rename(gone2, to: "config.lua")
            f.manager.close(gone2)
            w.sidebar.outline.expandItem(w.sidebar.node(.closedHeader))
            f.manager.select(f.manager.workspace.openSessionsInOrder[3])
            for t in f.factory.made {
                t.view.wantsLayer = true
                t.view.layer?.backgroundColor = RGB(hex: bg).color.cgColor
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("apps-\(name).png"))
            // Run… (⌘R).
            let runner = LaunchPickerController(manager: f.manager)
            runner.window?.alphaValue = 0
            runner.window?.ignoresMouseEvents = true
            runner.present(over: window, runner: true, current: f.manager.workspace.selected)
            defer { runner.dismiss() }
            runner.field.stringValue = "n"
            runner.filter()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(runner.window!.contentView!, to: out.appendingPathComponent("runner-\(name).png"))
            // The folder question.
            runner.askFolder(over: window, .init(agent: .pi, folder: nil),
                             recent: ["/Users/example/Code/corral", "/Users/example/Code/website", "/Users/example/Notes", "/Users/example"])
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(runner.window!.contentView!, to: out.appendingPathComponent("folder-\(name).png"))
        }
    }

    @Test(.ownsGlobals, .enabled(if: dir != nil)) func mainWindow() throws {
        let out = URL(fileURLWithPath: Self.dir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Motion.enabled = false
        defer { Motion.enabled = true }
        // Two reference terminal themes: Catppuccin Mocha (dark) and Solarized Light.
        let palettes: [(String, NSAppearance.Name, UInt32, UInt32)] = [
            ("dark", .darkAqua, 0x1E1E2E, 0xCDD6F4), ("light", .aqua, 0xFDF6E3, 0x657B83),
        ]
        for (name, appearance, bg, fg) in palettes {
            let f = Fixture()
            defer { f.cleanup() }
            f.factory.backgroundColor = RGB(hex: bg).color
            f.factory.foregroundColor = RGB(hex: fg).color
            Theme.update(background: f.factory.backgroundColor, foreground: f.factory.foregroundColor, windowTheme: nil)
            let w = MainWindowController(manager: f.manager)
            let window = w.window!
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 1100, height: 680))
            // Ordered in but fully transparent and click-through: real layout, nothing visible.
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            if let item = w.split.splitViewItems.first, item.isCollapsed { item.isCollapsed = false }
            Self.populate(f)
            w.sidebar.outline.expandItem(w.sidebar.node(.closedHeader))
            for t in f.factory.made {
                t.view.wantsLayer = true
                t.view.layer?.backgroundColor = RGB(hex: bg).color.cgColor
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("main-\(name).png"))
            Self.render(w.sidebar.view, to: out.appendingPathComponent("sidebar-\(name).png"))

            // Two sessions on one card, a third dragged over its left half.
            let order = f.manager.workspace.openSessionsInOrder
            f.manager.showBeside(order[0], of: order[1])
            let stack = w.container.stack.bounds
            _ = w.container.dragOver(token: "s:\(order[2].uuidString)",
                                     at: w.container.card.convert(NSPoint(x: stack.minX + 20, y: stack.midY), from: w.container.stack))
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("main-split-\(name).png"))
            w.container.cardDragEnded()

            let p = SearchPanelController(manager: f.manager)
            p.window?.appearance = NSAppearance(named: appearance)
            p.window?.alphaValue = 0
            p.window?.ignoresMouseEvents = true
            p.window?.orderFrontRegardless()
            defer { p.window?.orderOut(nil) }
            p.hits = [
                SearchHit(key: "claude:a", agent: .claude, sessionId: "a", cwd: f.dir.path, title: "Library Kafka authentication",
                          updated: Date(), snippets: [SearchSnippet(role: "user", text: "why does the \u{1}kafka\u{2} consumer lag grow", date: nil),
                                                      SearchSnippet(role: "command", text: "rg -n \u{1}kafka\u{2} src/", date: nil)]),
                SearchHit(key: "opencode:b", agent: .opencode, sessionId: "b", cwd: "/repo", title: "Grafana metric for consumer lag",
                          updated: Date().addingTimeInterval(-86_400), snippets: [SearchSnippet(role: "assistant", text: "The \u{1}kafka\u{2} metric is…", date: nil)]),
            ]
            p.hits[0].matchCount = 7
            p.hits[1].matchCount = 1
            p.field.stringValue = "kafka"
            p.applyFilter()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(p.window!.contentView!, to: out.appendingPathComponent("search-\(name).png"))

            // → details for the first result, fed directly once the index has answered for the fake key.
            p.showPreview()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            let now = Date()
            p.preview.show(p.shown[0], place: .outside, detail: SearchDetail(
                created: now.addingTimeInterval(-3 * 86_400), updated: now.addingTimeInterval(-900), total: 7, prompts: 14, replies: 31),
                searched: true, continueIn: [.init(agent: .claude), .init(agent: .pi)])
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(p.window!.contentView!, to: out.appendingPathComponent("search-details-\(name).png"))
        }
    }

    /// Opt-in: CORRAL_SITE_SHOTS=<dir> renders the website's pictures: made-up projects under ~/code,
    /// terminals with a sample conversation drawn in (the fake terminals have no screen).
    nonisolated static let siteDir = ProcessInfo.processInfo.environment["CORRAL_SITE_SHOTS"]

    @Test(.ownsGlobals, .enabled(if: siteDir != nil)) func siteShots() throws {
        let out = URL(fileURLWithPath: Self.siteDir!)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        Motion.enabled = false
        defer { Motion.enabled = true }
        let code = NSHomeDirectory() + "/code"
        let palettes: [(String, NSAppearance.Name, UInt32, UInt32)] = [("dark", .darkAqua, 0x1E1E2E, 0xCDD6F4), ("light", .aqua, 0xFDF6E3, 0x657B83)]
        for (name, appearance, bg, fg) in palettes {
            let f = Fixture.withHooks { $0.agentPresent = { _, _ in false } }  // no hooks banner
            defer { f.cleanup() }
            f.factory.backgroundColor = RGB(hex: bg).color
            f.factory.foregroundColor = RGB(hex: fg).color
            Theme.update(background: f.factory.backgroundColor, foreground: f.factory.foregroundColor, windowTheme: nil)
            let w = MainWindowController(manager: f.manager)
            let window = w.window!
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(NSSize(width: 1240, height: 720))
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            if let item = w.split.splitViewItems.first, item.isCollapsed { item.isCollapsed = false }

            // The same bots and projects as in the iPhone app's demo (scripts/ios-demo-sessions.py).
            let m = f.manager!, bots = m.bots
            BotsPageTests.useShippedPictures()
            for (bot, picture) in [("Scout", "octopus"), ("Harbor", "crab")] {
                var b = Bot(name: bot)
                b.picture = "art:" + picture
                try bots.save(b, soul: "x")
            }
            let scout = bots.bots[0]
            bots.save(BotChannel(name: "team", members: bots.bots.map(\.id), lead: scout.id))
            bots.store.change { $0.unread[scout.id.uuidString] = 1 }
            let asks = BotPlace(room: bots.bots[1].id)
            bots.post("Clean up the old branches", in: asks)
            let seat = try #require(bots.seats(asks).first?.session)
            m.launchReady(seat)
            for event in ["UserPromptSubmit", "PermissionRequest"] {
                var e = HookEvent(agent: .claude, event: event, message: "Bash: git branch -d old-login", tool: "Bash")
                e.sessionId = m.workspace.sessions[seat]?.agentSessionId
                m.handleHook(HookWire.Message(surface: seat, event: e))
            }
            let web = m.newFolder(name: "Web app", directory: code + "/web-app")
            let phone = m.newFolder(name: "iOS app", directory: code + "/ios-app")
            let speed = m.newFolder(name: "Performance", directory: code + "/perf")
            var ids: [String: UUID] = [:]
            func add(_ title: String, _ agent: AgentKind, _ dir: String, in folder: UUID?, _ signals: [Signal]) {
                m.newSession(agent: agent, cwd: code + "/" + dir, folder: .some(folder))
                let id = m.workspace.selected!
                m.launchReady(id)
                // The folders don't exist: the shell's reported directory makes the rows show them.
                if let t = f.factory.made.last { _ = m.perform(.pwd(code + "/" + dir), terminal: t) }
                m.rename(id, to: title)
                for s in signals { m.apply(s, to: id) }
                ids[title] = id
            }
            f.effects.active = false
            let working: [Signal] = [.hook(HookEvent(agent: .claude, event: "UserPromptSubmit"))], pi: [Signal] = [.hook(HookEvent(agent: .pi, event: "agent_start"))]
            add("Dark mode for settings", .claude, "ios-app", in: phone, working)
            add("Profile screen", .pi, "ios-app", in: phone, [])
            add("Fix login redirect", .claude, "web-app", in: web,
                [.hook(HookEvent(agent: .claude, event: "PermissionRequest", message: "Bash: npm test -- auth"))])
            add("Speed up search", .pi, "web-app", in: web, pi)
            add("Release notes 0.4", .claude, "web-app", in: web, working + [.hook(HookEvent(agent: .claude, event: "Stop"))])
            add("web-app", .shell, "web-app", in: web, [])
            add("Nightly benchmarks", .pi, "perf", in: speed, pi)
            add("Memory report", .claude, "perf", in: speed, [])
            add("Archive old orders", .pi, "api", in: nil, [])
            m.select(ids["Dark mode for settings"]!)

            let dark = name == "dark"
            let colors = (dim: RGB(hex: dark ? 0x7F849C : 0x93A1A1).color, accent: RGB(hex: dark ? 0xF38BA8 : 0xCB4B16).color,
                          green: RGB(hex: dark ? 0xA6E3A1 : 0x859900).color, text: RGB(hex: fg).color)
            func draw(_ id: UUID, _ lines: [[(String, NSColor)]]) {
                guard let t = f.factory.made.first(where: { $0.sessionId == id }) else { return }
                t.view.wantsLayer = true
                t.view.layer?.backgroundColor = RGB(hex: bg).color.cgColor
                let text = NSMutableAttributedString()
                let para = NSMutableParagraphStyle()
                para.lineSpacing = 3
                for line in lines {
                    for (part, color) in line {
                        text.append(NSAttributedString(string: part, attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular),
                                                                                  .foregroundColor: color, .paragraphStyle: para]))
                    }
                    text.append(NSAttributedString(string: "\n"))
                }
                let label = NSTextField(labelWithAttributedString: text)
                label.translatesAutoresizingMaskIntoConstraints = false
                label.cell?.wraps = false
                t.view.layer?.masksToBounds = true
                t.view.subviews.forEach { $0.removeFromSuperview() }
                t.view.addSubview(label)
                NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: t.view.leadingAnchor, constant: 14),
                                             label.topAnchor.constraint(equalTo: t.view.topAnchor, constant: 12)])
            }
            for t in f.factory.made {
                t.view.wantsLayer = true
                t.view.layer?.backgroundColor = RGB(hex: bg).color.cgColor
            }
            draw(ids["Dark mode for settings"]!, [
                [("> ", colors.dim), ("The settings are white in dark mode. Fix it.", colors.text)], [],
                [("● ", colors.accent), ("23 places use fixed colors. I'm replacing them with ones", colors.text)],
                [("  ", colors.text), ("that follow light and dark mode.", colors.text)],
                [("  └ ", colors.dim), ("Search Color( in Settings/", colors.dim)],
                [("  └ ", colors.dim), ("Edit Settings/ProfileView.swift ", colors.dim), ("+14 ", colors.green), ("-9", colors.accent)], [],
                [("> ", colors.dim), ("Take screenshots of both modes too", colors.text)], [],
                [("● ", colors.accent), ("The profile screen is done. Next is the about screen.", colors.text)],
                [("  └ ", colors.dim), ("Edit Settings/AboutView.swift ", colors.dim), ("+6 ", colors.green), ("-4", colors.accent)],
                [("  └ ", colors.dim), ("Bash swift test --filter Settings", colors.dim)],
                [("      Tests: ", colors.dim), ("31 passed", colors.green), (", 31 total", colors.dim)], [],
                [("✻ ", colors.accent), ("Working… ", colors.accent), ("(42s · esc to interrupt)", colors.dim)],
            ])
            draw(ids["Fix login redirect"]!, [
                [("> ", colors.dim), ("After login I land on the start page. Fix it.", colors.text)], [],
                [("● ", colors.accent), ("The redirect drops the page you came from.", colors.text)],
                [("  └ ", colors.dim), ("Edit src/auth/redirect.ts ", colors.dim), ("+6 ", colors.green), ("-3", colors.accent)], [],
                [("  Bash command", colors.text)],
                [("    npm test -- auth", colors.dim)],
                [("  Do you want to proceed?", colors.text)],
                [("  ❯ 1. Yes", colors.accent)],
                [("    2. No, and tell Claude what to do", colors.dim)],
            ])
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("main-\(name).png"))

            m.setShownStates([.working])
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("working-\(name).png"))
            m.setShownStates([])

            // Two sessions on one card.
            m.showBeside(ids["Fix login redirect"]!, of: ids["Dark mode for settings"]!)
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            Self.render(w.window!.contentView!.superview ?? w.window!.contentView!, to: out.appendingPathComponent("split-\(name).png"))

            let p = SearchPanelController(manager: f.manager)
            p.window?.appearance = NSAppearance(named: appearance)
            p.window?.alphaValue = 0
            p.window?.ignoresMouseEvents = true
            p.window?.orderFrontRegardless()
            defer { p.window?.orderOut(nil) }
            let now = Date()
            p.hits = [
                SearchHit(key: "claude:a", agent: .claude, sessionId: "a", cwd: code + "/garden-planner", title: "Watering schedule API",
                          updated: now.addingTimeInterval(-1_200),
                          snippets: [SearchSnippet(role: "user", text: "Skip days with \u{1}rain\u{2} in the forecast", date: now.addingTimeInterval(-1_500)),
                                     SearchSnippet(role: "assistant", text: "Days with more than 5 mm of forecast \u{1}rain\u{2} are skipped", date: now.addingTimeInterval(-1_400))]),
                SearchHit(key: "opencode:b", agent: .opencode, sessionId: "b", cwd: code + "/garden-planner", title: "Weather provider fallback",
                          updated: now.addingTimeInterval(-3 * 86_400),
                          snippets: [SearchSnippet(role: "assistant", text: "When the first provider has no \u{1}rain\u{2} data, the second one is asked", date: now.addingTimeInterval(-3 * 86_400))]),
                SearchHit(key: "pi:c", agent: .pi, sessionId: "c", cwd: code + "/photo-library", title: "Album covers for trips",
                          updated: now.addingTimeInterval(-12 * 86_400),
                          snippets: [SearchSnippet(role: "user", text: "pick the cover from the photos taken in the \u{1}rain\u{2}", date: now.addingTimeInterval(-12 * 86_400))]),
            ]
            p.hits[0].matchCount = 6
            p.hits[1].matchCount = 2
            p.hits[2].matchCount = 1
            p.field.stringValue = "rain"
            p.applyFilter()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.render(p.window!.contentView!, to: out.appendingPathComponent("search-\(name).png"))
        }
    }
}
