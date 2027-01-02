import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Sandboxes in Settings › Servers, in the new-session window and over a session that waits for one.
@MainActor
@Suite(.serialized) struct SandboxPaneTests {
    private func form(_ host: RemoteHost, new: Bool = false, others: [SandboxFolders.Given] = []) -> SandboxForm {
        SandboxForm(host, new: new, machine: .init(processors: 10, memory: 4 << 30), own: [], others: others)
    }

    @Test func whatItsRowSays() {
        let host = RemoteHost.sandbox(name: "Box"), once = RemoteHost.sandbox(name: "Once") { $0.keep = .session }
        func say(_ h: RemoteHost, _ p: SandboxManager.Phase, _ s: HostState = .stopped, n: Int = 0, use: Docker.Use? = nil, outdated: Bool = false,
                 unbuilt: Bool = false, expiry: Date? = nil) -> String {
            ServersPane.status(h, p, state: s, sessions: n, use: use, outdated: outdated, unbuilt: unbuilt, expiry: expiry, now: Date(timeIntervalSince1970: 0))
        }
        #expect(say(host, .stopped, use: .init(memory: nil, disk: 320_000_000)) == "Stopped, starts with its next session · 320 MB on disk")
        #expect(say(host, .running, .connecting, n: 2, use: .init(memory: 41 << 20, disk: nil)) == "Running · 2 sessions · 41 MB memory")
        #expect(say(host, .running, .connecting, n: 1, outdated: true) == "Running · 1 session · Restart it to use what is new")
        #expect(say(host, .running, .offline("x"), n: 1).contains("doesn't answer"))
        #expect(ServersPane.status(host, .running, state: .connecting, sessions: 1, use: nil, outdated: true, unbuilt: false, cut: true, expiry: nil)
            == "Running, but its internet is gone. Restart it")
        #expect(say(host, .running, .needsUpdate(nil), unbuilt: true).contains("needs an update"))
        #expect(say(host, .building(.init(at: 3, of: 12)), unbuilt: true) == "Building its image, step 3 of 12…")
        #expect(say(host, .stopped, unbuilt: true).hasSuffix("Update available"))
        #expect(say(once, .stopped).hasSuffix("For one session"))
        #expect(say(once, .stopped, expiry: Date(timeIntervalSince1970: 4.5 * 86400)).hasSuffix("Removed in 5 days"))

        typealias A = ServersPane.SandboxAction
        func offers(_ p: SandboxManager.Phase, _ s: HostState = .connecting, outdated: Bool = false, unbuilt: Bool = false) -> [A?] {
            let a = ServersPane.actions(p, state: s, outdated: outdated, unbuilt: unbuilt)
            return [a.main, a.other]
        }
        #expect(offers(.stopped) == [nil, .start] && offers(.running) == [nil, .stop] && offers(.building(nil)) == [nil, .cancel])
        #expect(offers(.running, .offline("x")) == [.restart, .stop] && offers(.running, outdated: true) == [.restart, .stop])
        #expect(offers(.stopped, unbuilt: true) == [.update, .start] && offers(.removing) == [nil, nil])
    }

    @Test func limitsAreNumbersOrNone() throws {
        for (text, mb) in [("1 GB", 1024), ("1,5 gb", 1536), ("512 MB", 512), ("2", 2048), ("no limit", 0), ("100 MB", nil), ("x", nil), ("", nil), ("-1", nil)] as [(String, Int?)] {
            #expect(SandboxForm.memory(text) == mb, "\(text)")
        }
        for mb in [0, 512, 1024, 1536, 700, 8192] { #expect(SandboxForm.memory(SandboxForm.text(memory: mb)) == mb) }

        var host = RemoteHost.sandbox(name: "Box") { $0.folders = [.init(path: "/p/web", access: .write)] }
        host.phones = .lan
        let f = form(host)
        #expect(f.memory.stringValue == "2 GB", "unless chosen otherwise")
        #expect(try f.host(taken: []).get() == host, "nothing changed: nothing changes, with what the form doesn't show")
        f.memory.stringValue = "No limit"
        f.processors.stringValue = "no limit"
        f.processes.stringValue = "1000"
        f.access.selectItem(at: 2)
        f.accessChosen()
        #expect(f.internet.titleOfSelectedItem == "Everything")
        f.internet.selectItem(withTitle: "None")
        let box = try #require(try f.host(taken: []).get().box)
        #expect(box.memory == 0 && box.processors == 0 && box.processes == 1000 && box.folders.first?.access == .copy && box.internet == .none)
        for (field, bad) in [(f.memory, "lots"), (f.processors, "0"), (f.processes, "2"), (f.name, "other")] as [(NSTextField, String)] {
            let before = field.stringValue
            field.stringValue = bad
            #expect(throws: SandboxForm.Invalid.self) { try f.host(taken: ["Other"]).get() }
            field.stringValue = before
        }
    }

    @Test(.ownsGlobals) func foldersAreChosenAndChecked() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corral-form-\(UUID().uuidString)"), panel = Presenter.openPanel
        defer { try? FileManager.default.removeItem(at: dir); Presenter.openPanel = panel }
        for p in ["web", ".ssh"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(p), withIntermediateDirectories: true) }
        let f = form(.sandbox(name: "Box"), new: true)
        var told: [String] = []
        f.tell = { told.append($0) }
        #expect(f.folder.titleOfSelectedItem == "None" && !f.access.isEnabled && !f.remove.isEnabled)
        for p in ["web", ".ssh", "web"] {
            Presenter.openPanel = { _, _, done in done(dir.appendingPathComponent(p)) }
            f.addFolder()
        }
        #expect(f.folders == [.init(path: try #require(Beneath.real(dir.appendingPathComponent("web").path)), access: .read)] && told.count == 1)
        f.removeFolder()
        #expect(f.folders.isEmpty && f.folder.titleOfSelectedItem == "None")
    }

    /// What another sandbox may change is refused here too, as is what would change one that another uses.
    @Test(.ownsGlobals) func foldersOfOthersAreMinded() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("corral-form-\(UUID().uuidString)"), panel = Presenter.openPanel
        defer { try? FileManager.default.removeItem(at: temp); Presenter.openPanel = panel }
        for p in ["code/web", "docs/api", "private"] { try FileManager.default.createDirectory(at: temp.appendingPathComponent(p), withIntermediateDirectories: true) }
        let dir = URL(fileURLWithPath: try #require(Beneath.real(temp.path)))
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("code/link"), withDestinationURL: dir.appendingPathComponent("private"))
        func folder(_ p: String, _ access: SandboxSettings.Folder.Access) -> SandboxSettings.Folder { .init(path: dir.appendingPathComponent(p).path, access: access) }
        let f = form(.sandbox(name: "Box"), others: [.init(folder("code", .write), who: "the sandbox “A”"), .init(folder("docs/api", .read), who: "the sandbox “B”")])
        var told: [String] = []
        f.tell = { told.append($0) }
        func add(_ p: String) {
            Presenter.openPanel = { panel, _, done in
                #expect(!panel.resolvesAliases)
                done(dir.appendingPathComponent(p))
            }
            f.addFolder()
        }
        func set(_ access: SandboxSettings.Folder.Access) {
            f.access.selectItem(at: SandboxForm.accessTitles.firstIndex { $0.0 == access } ?? 0)
            f.accessChosen()
        }
        add("code/web")
        add("code/link")
        #expect(f.folders.isEmpty && told.count == 2 && told[0].contains("lies in") && told[1].contains("leads through") && told.allSatisfy { $0.contains("the sandbox “A”") })
        add("docs")
        #expect(f.folders == [folder("docs", .read)] && told.count == 2)
        set(.write)
        #expect(f.folders == [folder("docs", .read)] && told.last?.contains("the sandbox “B” uses") == true)
        #expect(f.access.titleOfSelectedItem == "Read only", "it shows what is kept")
        set(.copy)
        add("code")
        set(.copy)
        #expect(f.folders == [folder("docs", .copy), folder("code", .read)] && told.count == 4, "the same one can be shared, not copied")
        #expect(try f.host(taken: []).get().box?.folders == f.folders)
        // One that was fine when its sheet opened.
        let late = form(.sandbox(name: "Late") { $0.folders = [folder("docs", .write)] }, others: [.init(folder("docs/api", .read), who: "the sandbox “B”")])
        #expect(throws: SandboxForm.Invalid.self) { try late.host(taken: []).get() }
    }

    /// Made in Settings, used by a session, removed again.
    @Test(.ownsGlobals) func fromTheButtonToItsEnd() async throws {
        let s = try SandboxManagerTests.Setup()
        defer { s.f.cleanup() }
        let m = s.m
        m.setHosts([])
        var asked: [(title: String, text: String)] = []
        Presenter.alert = { a, _, done in asked.append((a.messageText, a.informativeText)); done(.alertFirstButtonReturn) }
        let pane = ServersPane(manager: m)
        try s.fake.fail("info", "Cannot connect to the Docker daemon")
        pane.newSandboxClicked(nil)
        await waitUntil { asked.count == 1 }
        #expect(asked[0] == ("Docker isn't ready", Docker.Failure.off.text) && m.workspace.settings.hosts.isEmpty)
        try s.fake.fail("info", nil)
        pane.newSandboxClicked(nil)
        await waitUntil { m.workspace.settings.hosts.count == 1 }
        let host = try #require(m.workspace.settings.hosts.first)
        #expect(asked[1].title == "New sandbox" && host.name == "Sandbox" && host.isSandbox && host.via != nil && host.box?.agents == [.claude])
        pane.refresh()
        let row = try #require(pane.rows[host.id])
        #expect(row.retry.title == "Start" && row.action.isHidden && row.row.caption.hasPrefix("Stopped"))

        let places = LaunchPickerController.options(installed: [.claude], hosts: [(host, .stopped)], only: nil)
        #expect(places.filter { $0.detail.contains("Sandbox") || $0.title.contains("Sandbox") }.count == 2, "Claude Code and a shell")
        #expect(!m.bots.places.contains { $0.host == host.id })

        let id = m.newSession(agent: .claude, cwd: "/home/agent", host: .some(host.id))
        await waitUntil { m.sandboxes.phase(host.id) == .running }
        pane.refresh()
        #expect(row.retry.title == "Stop" && row.row.caption.hasPrefix("Running · 1 session"))
        pane.editClicked(row.edit)
        #expect(asked.last?.title == "Edit Sandbox" && m.workspace.settings.hosts.first == host, "via and what it may use stay")
        pane.retryClicked(row.retry)
        await waitUntil { m.sandboxes.phase(host.id) == .stopped }
        #expect(asked.last?.text.contains("Its session ends") == true && m.isPendingRestore(id))

        pane.removeClicked(row.remove)
        await waitUntil { m.workspace.settings.hosts.isEmpty }
        #expect(asked.last?.text.contains("all its files, its session and that conversation") == true)
        #expect(s.fake.names(.container).isEmpty && s.fake.names(.volume).isEmpty)
    }

    @Test(.ownsGlobals) func whatDockerRefusesCanLeaveCorral() async throws {
        let s = try SandboxManagerTests.Setup()
        defer { s.f.cleanup() }
        let m = s.m
        _ = s.session()
        await s.until(.running)
        try s.fake.fail("container rm", "Error response from daemon: busy")
        let pane = ServersPane(manager: m)
        var asked: [String] = []
        Presenter.alert = { a, _, done in
            asked.append(a.messageText)
            done(a.messageText.hasPrefix("Couldn't") ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        }
        pane.remove(sandbox: s.host)
        await waitUntil { m.workspace.settings.hosts.isEmpty && !m.sandboxes.leftovers.isEmpty }
        #expect(asked == ["Remove Box?", "Couldn't remove Box"])
        pane.refresh()
        #expect(pane.addList.rows.count == 3 && pane.leftoverRow.caption.hasPrefix("2 containers, 1 network and 1 volume of sandboxes"))
        try s.fake.fail("*", nil)
        pane.leftoversClicked(nil)
        await waitUntil { m.sandboxes.leftovers.isEmpty }
        pane.refresh()
        #expect(pane.addList.rows.count == 2 && s.fake.names(.volume).isEmpty && s.fake.names(.image).isEmpty)
    }

    @Test func aSessionThatWaitsSaysForWhat() async throws {
        let s = try SandboxManagerTests.Setup()
        defer { s.f.cleanup() }
        let w = MainWindowController(manager: s.m), page = w.container.placeholder
        try s.fake.slowBuild(true)
        let id = s.session()
        await waitUntil { page.chip.stringValue == "Building its image, step 2 of 2…" }
        #expect(w.container.coveringPage == .waiting(id) && page.button.title == "Cancel" && page.button.keyEquivalent.isEmpty)
        page.action?()
        await waitUntil { page.chip.stringValue == "Stopped" }
        #expect(page.button.title == "Start" && page.button.keyEquivalent == "\r" && s.m.isPendingRestore(id))
        #expect(w.sidebar.sessionModel(id)?.launch == nil, "nothing starts")
        try s.fake.slowBuild(false)
        try s.fake.fail("*", "Cannot connect to the Docker daemon")
        page.action?()
        await waitUntil { page.button.title == "Try Again" }
        #expect(page.detailLabel.stringValue == Docker.Failure.off.text)
        try s.fake.fail("*", nil)
        page.action?()
        await waitUntil { w.container.coveringPage == nil }
        #expect(s.m.live[id] != nil && s.s.phase(s.id) == .running)
    }
}
