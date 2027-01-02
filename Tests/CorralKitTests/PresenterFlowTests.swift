import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Sheet and open-panel flows, answered through Presenter (nothing is shown).
@MainActor
@Suite(.serialized, .ownsGlobals)
struct PresenterFlowTests {
    func answer(_ response: NSApplication.ModalResponse, text: String? = nil) {
        Presenter.alert = { alert, _, done in
            if let text { (alert.accessoryView as? NSTextField)?.stringValue = text }
            done(response)
        }
    }

    func choose(_ url: URL?) {
        Presenter.openPanel = { _, _, done in done(url) }
    }

    /// Nothing says where an agent session starts: Corral asks, and can keep the answer as the default.
    @Test func newAgentSessionAsksForADirectoryOnce() throws {
        let f = Fixture { $0.asksForDirectory = true }
        defer { f.cleanup() }
        let w = MainWindowController(manager: f.manager)
        var shownPanels = 0
        Presenter.panel = { _ in shownPanels += 1 }
        let picker = w.launchPicker
        func ask(_ agent: AgentKind) { picker.askFolder(over: w.window, .init(agent: agent, folder: nil), recent: f.manager.recentDirectories()) }
        #expect(f.manager.asksForDirectory(.claude, folder: nil) && !f.manager.asksForDirectory(.shell, folder: nil))
        // A shown session doesn't answer it: asked, that one's folder first.
        let shown = f.dir.appendingPathComponent("shown"), typed = f.dir.appendingPathComponent("typed")
        for d in [shown, typed] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        f.manager.newSession(agent: .shell, cwd: shown.path)
        w.startNew(.claude)
        #expect(shownPanels == 1 && picker.folderAsk?.agent == .claude)
        #expect(picker.shown.first?.kind == .folder(shown.path) && picker.shown.last?.kind == .browse)
        picker.choose(0)
        #expect(f.terminal(f.selected)?.launch.cwd == shown.path && f.manager.workspace.defaults(for: .claude).directory == nil)

        // ⌘R's agents ask too; a typed path is offered, ⌥↩ keeps it as the default.
        w.run(LaunchPickerController.Option.agent(.claude, host: nil, place: "This Mac", status: ""))
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        #expect(shownPanels == 2 && picker.folderAsk?.agent == .claude)
        picker.field.stringValue = typed.path + "/"
        picker.filter()
        #expect(picker.shown.first?.kind == .folder(typed.path))
        picker.choose(0, keep: true)
        #expect(f.terminal(f.selected)?.launch.cwd == typed.path && f.manager.workspace.defaults(for: .claude).directory == typed.path)
        w.startNew(.claude)
        #expect(shownPanels == 2, "the default now says where")

        // Choose Folder…: Finder's panel, with the checkbox's answer; cancelled, back to the list.
        var panels = 0, answer: URL? = nil
        Presenter.openPanel = { _, _, done in panels += 1; done(answer) }
        w.begin(.pi, folder: nil)
        picker.keepDefault.state = .on
        picker.choose(picker.shown.count - 1)
        #expect(panels == 1 && picker.folderAsk?.agent == .pi && shownPanels == 4)
        answer = shown
        picker.keepDefault.state = .on
        picker.choose(picker.shown.count - 1)
        #expect(panels == 2 && f.manager.workspace.defaults(for: .pi).directory == shown.path)

        // A typed folder that isn't there yet is made; one that can't be is said, the typed path kept.
        // Tab puts the selected folder's path in the field to go on typing.
        let made = f.dir.appendingPathComponent("made")
        ask(.claude)
        picker.field.stringValue = f.dir.path
        picker.filter()
        let tv = NSTextView()
        #expect(picker.control(picker.field, textView: tv, doCommandBy: #selector(NSResponder.insertTab(_:))))
        #expect(picker.field.stringValue.hasSuffix("/") && picker.shown.first?.kind == .folder(f.dir.path))
        picker.field.stringValue += "made"
        picker.filter()
        #expect(picker.shown.first?.kind == .create(made.path))
        picker.choose(0)
        #expect(SessionManager.isDirectory(made.path) && f.terminal(f.selected)?.launch.cwd == made.path)
        let file = f.dir.appendingPathComponent("file"), locked = f.dir.appendingPathComponent("locked")
        try Data().write(to: file)
        ask(.claude)
        picker.field.stringValue = file.path + "/sub"
        picker.filter()
        #expect(picker.shown.first?.kind == .browse, "a file holds that spot")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o500])
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        var said: [String] = []
        Presenter.alert = { a, _, done in said.append(a.messageText); done(.alertFirstButtonReturn) }
        ask(.claude)
        picker.field.stringValue = locked.path + "/sub"
        picker.filter()
        picker.choose(0)
        #expect(said == ["Couldn't make that folder"] && picker.field.stringValue == locked.path + "/sub")

        // OpenCode as an application (its shortcut's start) and from a folder's menu ask too.
        let open = try #require(f.manager.applications.first { $0.agent == .opencode })
        let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        item.tag = open.tag
        w.launchApp(item)
        #expect(picker.folderAsk == .init(agent: .opencode, folder: nil))
        picker.choose(0)
        #expect(f.manager.workspace.sessions[f.selected!]?.agent == .opencode)
        let folder = f.manager.newFolder(name: "Plain")
        w.sidebarNewSession(.opencode, folder: folder)
        #expect(picker.folderAsk?.folder == .some(folder))
        // Run…'s own list comes back without the folder footer.
        w.showRunner(nil)
        #expect(picker.folderAsk == nil && picker.runner)
    }

    @Test func folderOptionsTakeTypedPaths() {
        let home = "/Users/example", dirs: Set = ["/", "/Users/example", "/Users/example/a", "/tmp"]
        func kinds(_ q: String) -> [LaunchPickerController.Option.Kind] {
            LaunchPickerController.folderOptions(recent: ["/Users/example/a", "/Users/example/b"], query: q, home: home,
                                                 isDirectory: dirs.contains, exists: { dirs.contains($0) || $0 == "/Users/example/file" }).map(\.kind)
        }
        #expect(kinds("~") == [.folder(home), .folder("/Users/example/a"), .folder("/Users/example/b"), .browse])
        #expect(kinds("~/a/") == [.folder("/Users/example/a"), .browse])
        #expect(kinds("/tmp/../tmp") == [.folder("/tmp"), .browse])
        #expect(kinds("/nope") == [.create("/nope"), .browse])
        #expect(kinds("~/new/") == [.create("/Users/example/new"), .browse])
        #expect(kinds("~/new/deep") == [.browse], "its folder isn't there: a typo higher up isn't made")
        #expect(kinds("~/file") == [.browse], "a file is there: nothing to make")
        #expect(kinds("~bob") == [.browse], "~user is filter text")
        #expect(kinds("b") == [.folder("/Users/example/b"), .browse])
        let completion = { LaunchPickerController.completion(.init(kind: $0, title: "", detail: ""), home: home) }
        #expect(completion(.folder("/Users/example/a")) == "~/a/" && completion(.folder(home)) == "~/")
        #expect(completion(.folder("/")) == "/" && completion(.folder("/tmp")) == "/tmp/" && completion(.browse) == nil)
    }

    @Test func newSessionInChosenDirectory() {
        let f = Fixture()
        defer { f.cleanup() }
        let w = MainWindowController(manager: f.manager)
        choose(nil)
        w.newInDirectory(nil)
        #expect(f.manager.live.isEmpty)
        choose(f.dir)
        w.newInDirectory(nil)
        #expect(f.terminal(f.selected)?.launch.cwd == f.dir.path)
        // Cancelled (Esc): no folder left behind.
        answer(.alertSecondButtonReturn, text: "Dropped")
        w.newFolder(nil)
        #expect(f.manager.workspace.folders.isEmpty)
        answer(.alertFirstButtonReturn, text: "Named folder")
        w.newFolder(nil)
        #expect(f.manager.workspace.folders.values.contains { $0.name == "Named folder" })
        w.renameSession(nil)
        #expect(f.manager.workspace.sessions[f.selected!]?.customName == "Named folder")
        var confirmed: Bool?
        answer(.alertSecondButtonReturn)
        w.confirm(title: "t", message: "m", button: "b") { confirmed = $0 }
        #expect(confirmed == false)
    }

    @Test func settingsChooseDirectory() {
        let f = Fixture()
        defer { f.cleanup() }
        let s = SettingsWindowController(manager: f.manager)
        let button = NSButton()
        button.tag = AgentKind.allCases.firstIndex(of: .pi)!
        choose(f.dir)
        s.chooseDirectory(button)
        #expect(f.manager.workspace.defaults(for: .pi).directory == f.dir.path)
        choose(nil)
        s.chooseDirectory(button)
        #expect(f.manager.workspace.defaults(for: .pi).directory == f.dir.path)
    }

    @Test func sidebarSheets() {
        let f = Fixture()
        defer { f.cleanup() }
        let s = SidebarViewController(manager: f.manager)
        _ = s.view
        let folder = f.manager.newFolder(name: "F")
        let item = NSMenuItem()
        item.representedObject = folder
        choose(f.dir)
        s.setFolderDirectory(item)
        #expect(f.manager.workspace.folders[folder]?.directory == f.dir.path)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        f.manager.close(f.selected!)
        answer(.alertSecondButtonReturn)
        s.forgetAllClosed()
        #expect(!f.manager.workspace.closedSessions.isEmpty)
        answer(.alertFirstButtonReturn)
        s.forgetAllClosed()
        #expect(f.manager.workspace.closedSessions.isEmpty)
        answer(.alertSecondButtonReturn, text: "ignored")
        s.newFolderAtRoot()
        #expect(f.manager.workspace.folders.count == 1)
        answer(.alertFirstButtonReturn, text: "Second")
        s.newFolderAtRoot()
        #expect(f.manager.workspace.folders.count == 2)
    }

    @Test func benchModeRunsAndFinishes() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.factory.answerTheBench()
        let d = AppDelegate(makeTerminals: { f.factory })
        let out = f.dir.appendingPathComponent("bench.json")
        d.benchOutput = out.path
        d.configureBench = { b in
            b.sessionCount = 2
            b.commandRounds = 1
            b.idleSeconds = 0.05
            b.settle = 0
            b.readyTimeout = 0.2
            b.tabCheck = false  // needs a real shell
        }
        var finished = false
        d.onBenchFinished = { finished = true }
        d.launch()
        await waitUntil(timeout: 10) { finished }
        #expect(finished)
        let metrics = try JSONDecoder().decode([BenchRunner.Metric].self, from: Data(contentsOf: out))
        #expect(metrics.first { $0.name == "find_counts_matches" }?.p50 == 1)
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        d.main.window?.orderOut(nil)
        d.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        #expect(!FileManager.default.fileExists(atPath: BenchRunner.benchDirectory.path))
    }
}
