import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Sessions on a saved host: the pane attaches through the host's relay, and the host starts the session.
/// No ssh here (`HostManager.connects` is off): the host stays out of reach.
@MainActor
struct HostSessionTests {
    let host = RemoteHost(name: "box", target: "box")

    func fixture() -> Fixture {
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        f.manager.setHosts([host])
        f.manager.remoteRetryDelay = 0.05
        f.manager.recoveryWindow = 600
        return f
    }

    @Test func aFolderOnAHostStartsItsSessionsThere() throws {
        let f = fixture()
        defer { f.cleanup() }
        let folder = f.manager.newFolder(name: "Box")
        f.manager.setFolderHost(folder, host.id)
        f.manager.newSession(agent: .claude, folder: folder)
        let id = try #require(f.selected)
        #expect(f.manager.workspace.sessions[id]?.host == host.id)
        let relay = shellQuote(f.manager.hosts.relayPath(host.id))
        let command = try #require(f.terminal(id)?.launch.command)
        // Its home there: no directory of this Mac's.
        #expect(command.hasPrefix("/Apps/Corral.app/Contents/MacOS/corral-server attach --socket \(relay) --session \(id.uuidString) --wait --terminal --spawn -- "), "\(command)")
        #expect(command.contains("-lic") && command.contains("claude"))
        // Claude keeps its fullscreen renderer there too; nothing else of this Mac's environment goes along.
        #expect(f.terminal(id)?.launch.env == [ServerWire.spawnEnvVariable: #"{"CLAUDE_CODE_NO_FLICKER":"1"}"#])

        f.manager.newSession(agent: .shell, cwd: "/srv/app", host: host.id)
        let shell = try #require(f.selected)
        #expect(f.terminal(shell)?.launch.command?.hasSuffix("--terminal --cwd \(shellQuote("/srv/app"))") == true, "\(f.terminal(shell)?.launch.command ?? "")")

        // --env values go to the host's server through the pane's environment, never its command line.
        f.manager.newSession(agent: .shell, cwd: "/srv/app", host: host.id, vars: ["RUN_ID": "42"])
        let withVars = try #require(f.terminal(f.selected)?.launch)
        #expect(withVars.env[ServerWire.spawnEnvVariable] == #"{"RUN_ID":"42"}"# && withVars.command?.contains("RUN_ID") == false)

        // Back on this Mac: no relay.
        f.manager.setFolderHost(folder, nil)
        f.manager.newSession(agent: .shell, folder: folder)
        #expect(f.terminal(f.selected)?.launch.command?.contains("attach") != true)
        #expect(f.manager.workspace.sessions[try #require(f.selected)]?.host == nil)
    }

    /// Closed while its server is out of reach, or before it was started again after a launch: ended there
    /// once it connects, also after another launch.
    @Test func closesWaitForTheirServerAcrossLaunches() throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, host: host.id)
        let a = try #require(f.selected)
        f.manager.newSession(agent: .claude, host: host.id)
        let b = try #require(f.selected)
        f.manager.close(a)
        #expect(f.manager.hosts.leaving(host.id) == [a])
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()

        f.env.restoreConcurrency = 0
        f.makeManager()
        f.manager.workspace.selected = nil
        #expect(f.manager.hosts.leaving(host.id) == [a])
        #expect(f.manager.live[b] == nil)
        f.manager.close(b)
        #expect(f.manager.hosts.leaving(host.id) == [a, b])
        #expect(Set(f.manager.workspace.hostCloses[host.id.uuidString] ?? []) == [a, b])
        // Wanted again: not ended.
        f.manager.reopen(b)
        #expect(f.manager.hosts.leaving(host.id) == [a])
        f.manager.setHosts([])
        #expect(f.manager.workspace.hostCloses.isEmpty)
    }

    /// A host's agent session keeps its last screen searchable after closing (its transcript is on the host),
    /// and its Closed row names the server.
    @Test func aClosedHostSessionIsSearchable() async throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        #expect(f.manager.workspace.sessions[id]?.agentSessionId != nil)
        f.terminal(id)?.text = "remote walrus answer"
        f.manager.close(id)
        f.manager.index.queue.sync {}
        let hits = await withCheckedContinuation { done in f.manager.index.search("walrus") { done.resume(returning: $0) } }
        #expect(hits.map(\.corralSessionId) == [id] && hits.first?.agent == .claude)

        let row = CompactRowView(frame: .zero)
        row.configure(CompactRowModel(title: "t", trailing: "", activity: .idle, unread: false, agent: .claude, style: .closed,
                                      closedAt: Date(), server: "box"), session: id, animated: false)
        #expect(row.trailing.stringValue == "box · now")
    }

    /// A closed host session's index entry: renames reach it, the launch backfill keeps its final screen,
    /// Claude id recovery and search's fallback never take Corral's id for a conversation.
    @Test func aClosedHostSessionsEntry() async throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        f.terminal(id)?.text = "remote walrus answer"
        f.manager.rename(id, to: "Deploy notes")
        f.manager.close(id)
        f.manager.rename(id, to: "Release notes")
        let r = try #require(f.manager.workspace.sessions[id])
        f.manager.index.addScrollback(session: id, title: "stale", cwd: "", text: "", created: r.createdAt, closed: Date(),
                                      agent: .claude, onlyIfMissing: true)
        f.manager.index.queue.sync {}
        func search(_ q: String) async -> [SearchHit] {
            await withCheckedContinuation { done in f.manager.index.search(q) { done.resume(returning: $0) } }
        }
        #expect(await search("walrus").map(\.corralSessionId) == [id])
        #expect(await search("Release").map(\.corralSessionId) == [id])
        #expect(f.manager.index.claudeSession(titled: "Release notes") == nil)

        // Gone from Closed but still listed: a shell where it was, no `claude --resume <Corral id>`.
        let hit = try #require(await search("walrus").first)
        // As a record pruned at launch (its index entry left behind by an older build).
        var stale = hit
        stale.sessionId = UUID().uuidString
        f.manager.open(hit: stale)
        let opened = try #require(f.selected)
        #expect(f.manager.workspace.sessions[opened]?.agent == .shell)
    }

    /// New Session…: every agent installed here on this Mac, every agent on each server, narrowed by typing.
    @Test func launchPickerOptions() {
        let other = RemoteHost(name: "Hetzner", target: "root@h")
        let all = LaunchPickerController.options(installed: [.shell, .claude], hosts: [(host, .stopped), (other, .connecting)], only: nil)
        #expect(all.filter { $0.host == nil }.map(\.agent) == [.shell, .claude])
        #expect(all.filter { $0.host == other.id }.map(\.agent) == AgentKind.allCases)
        #expect(all.first { $0.host == other.id }?.detail == "on Hetzner · Connecting…")
        let pi = all.filter { LaunchPickerController.matches($0, query: "pi het") }
        #expect(pi.map(\.agent) == [.pi] && pi.map(\.host) == [other.id])
        #expect(LaunchPickerController.options(installed: [.shell], hosts: [(other, .stopped)], only: .pi).map(\.agent) == [.pi])
        // Connected, its server says which agents it has: only those (and a shell).
        let info = HostInfo(hello: ["instance": "i", "agents": ["pi"]])!
        #expect(LaunchPickerController.options(installed: [], hosts: [(other, .connected(info))], only: nil).map(\.agent) == [.shell, .pi])
        // Offline: what it had when last connected.
        #expect(LaunchPickerController.options(installed: [], hosts: [(other, .offline("x"))], only: nil, last: [other.id: info]).map(\.agent) == [.shell, .pi])
    }

    /// A new-session shortcut starts on the server its settings name; the agent is offered once a server is saved.
    @Test func shortcutsStartOnTheirServer() throws {
        let f = fixture()
        defer { f.cleanup() }
        #expect(f.manager.offeredAgents == Set(AgentKind.allCases))
        f.manager.setAgentDefaults(AgentDefaults(host: host.id), for: .pi)
        let w = MainWindowController(manager: f.manager)
        w.startNew(.pi)
        let id = try #require(f.selected)
        #expect(f.manager.workspace.sessions[id]?.host == host.id && f.manager.workspace.sessions[id]?.agent == .pi)
        #expect(f.manager.workspace.defaults(for: .pi).isEmpty == false)
        // The server removed: its default goes with it.
        f.manager.setHosts([])
        #expect(f.manager.workspace.defaults(for: .pi).host == nil)
    }

    /// A server's folder: new sessions there run on it in its directory, unless this Mac is asked for
    /// (Run…'s "This Mac", a Finder path): then the folder's directory, a path there, isn't used.
    @Test func thisMacInAServersFolderStartsHere() throws {
        let f = fixture()
        defer { f.cleanup() }
        let folder = f.manager.newFolder(name: "Srv", directory: "/srv/app")
        f.manager.setFolderHost(folder, host.id)
        let there = f.manager.startPlace(.claude, folder: .some(folder), cwd: nil, host: nil)
        #expect(there.host == host.id && there.located)
        let here = f.manager.startPlace(.claude, folder: .some(folder), cwd: nil, host: .some(nil))
        #expect(here.host == nil && !here.located && here.directory != "/srv/app")
        let id = f.manager.newSession(agent: .shell, folder: .some(folder), host: .some(nil))
        #expect(f.manager.workspace.sessions[id]?.host == nil && f.manager.workspace.sessions[id]?.cwd != "/srv/app")
        let picked = f.manager.newSession(agent: .shell, cwd: f.dir.path, folder: .some(folder), host: .some(nil))
        #expect(f.terminal(picked)?.launch.cwd == f.dir.path)
    }

    /// Update and Restart Server follow the build a host's server reports against the bundled one.
    @Test func serverUpdateActions() {
        #expect(ServersPane.action(.connected(HostInfo(hello: ["instance": "a"])!), host: host, behind: true) == .update)
        #expect(ServersPane.action(.connected(HostInfo(hello: ["instance": "a"])!), host: host, behind: true, awaitsRestart: true) == .restart)
        #expect(ServersPane.action(.connected(HostInfo(hello: ["instance": "a"])!), host: host) == nil)
        let f = fixture()
        defer { f.cleanup() }
        f.manager.hosts.bundledBuild = 34
        #expect(!f.manager.hosts.behind(host.id))  // not connected: nothing to compare
    }

    /// The pane ended and the host can't say (out of reach here): started again with `--terminal`, which
    /// the host only acts on for a session it doesn't have. Giving up closes it here, not there.
    @Test func aDroppedPaneComesBack() async throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, host: host.id)
        let id = try #require(f.selected)
        var pane = try #require(f.terminal(id))
        for _ in 0..<3 {
            let first = pane
            f.manager.closeRequested(first, processAlive: false)
            await waitUntil { f.terminal(id) !== first }
            pane = try #require(f.terminal(id))
            #expect(pane !== first && pane.launch.command?.contains("--session \(id.uuidString) --wait --terminal") == true)
        }
        #expect(f.manager.workspace.sessions[id]?.closedAt == nil)
        f.manager.closeRequested(pane, processAlive: false)
        #expect(f.manager.live[id] == nil && f.manager.hosts.leaving(host.id).isEmpty)
    }

    /// Its transcript is on the host: a closed Claude session stays in Closed, and reopening it drops the
    /// close still waiting for the host.
    @Test func closedAndReopened() throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        #expect(f.manager.workspace.sessions[id]?.agentSessionId != nil)
        f.manager.close(id)
        #expect(f.manager.workspace.sessions[id]?.closedAt != nil)
        #expect(f.manager.hosts.leaving(host.id) == [id])
        f.manager.reopen(id)
        #expect(f.terminal(id)?.launch.command?.contains("--terminal") == true)
        #expect(f.manager.hosts.leaving(host.id).isEmpty)
    }

    /// Reopened after its close went out, on a link that drops before the answer: the close isn't sent again.
    @Test func aSentCloseDoesntEndTheReopenedSession() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let fake = try FakeHost(in: f.dir)
        let box = fake.host
        f.manager.hosts.connects = true
        f.manager.setHosts([box])
        defer { f.manager.hosts.stopAll() }
        await waitUntil(timeout: 15) { f.manager.hosts.state(box.id).isConnected }
        let session = UUID()
        f.manager.hosts.close(session, on: box.id)
        #expect(f.manager.hosts.leaving(box.id) == [session])
        f.manager.hosts.cancelClose(session, on: box.id)
        #expect(f.manager.hosts.leaving(box.id).isEmpty)
        await waitUntil(timeout: 15) { fake.got("hello") == 2 && f.manager.hosts.state(box.id).isConnected }
        // Not reopened: that one goes out again on the next link.
        let other = UUID()
        f.manager.hosts.close(other, on: box.id)
        await waitUntil(timeout: 5) { f.manager.hosts.leaving(box.id).isEmpty }
        #expect(fake.got("close") == 2 && f.manager.hosts.leaving(box.id).isEmpty)
    }

    /// A server that speaks another wire version can't be connected to, but its update restarts it all the same.
    @Test func anUpdateReplacesAServerOfAnotherWireVersion() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let fake = try FakeHost(in: f.dir, version: ServerWire.version + 1)
        let id = fake.host.id, hosts = f.manager.hosts
        hosts.connects = true
        f.manager.setHosts([fake.host])
        defer { hosts.stopAll() }
        await waitUntil(timeout: 15) { hosts.state(id) == .needsUpdate(ServerWire.version + 1) }
        #expect(ServersPane.action(hosts.state(id), host: fake.host, awaitsRestart: hosts.awaitsRestart(id)) == .update)
        // One copy at a time; a failed one changes nothing.
        let failed = await hosts.copyServer(to: id) {
            #expect(hosts.isCopying(id))
            if case .success = await hosts.copyServer(to: id, { .success(()) }) { Issue.record("two copies at once") }
            return .failure(.failed("no room"))
        }
        if case .success = failed { Issue.record("not copied") }
        #expect(!hosts.isCopying(id) && !hosts.awaitsRestart(id))
        _ = await hosts.copyServer(to: id) { .success(()) }
        #expect(ServersPane.action(hosts.state(id), host: fake.host, awaitsRestart: hosts.awaitsRestart(id)) == .restart)
        f.manager.restartHostServer(id)
        await waitUntil(timeout: 20) { hosts.state(id).isConnected }
        #expect(hosts.state(id).info?.instance == "i1" && fake.got("quit") == 1 && !hosts.awaitsRestart(id))
    }

    /// A server that lacks a feature isn't used, whatever its build; its sessions and what waits for it stay, and its
    /// update, asked for first, makes it usable again.
    @Test(.ownsGlobals) func aServerLackingAFeatureWaitsForItsUpdate() async throws {
        let f = Fixture.withHooks { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        let fake = try FakeHost(in: f.dir, features: Array(RemoteHost.serverFeatures.dropLast()))
        let id = fake.host.id, hosts = f.manager.hosts, bots = f.manager.bots
        defer { hosts.stopAll(); f.cleanup() }
        hosts.bundledBuild = 0  // the fake one names no build
        f.manager.setHosts([fake.host])
        // Skipped while it still worked: asked all the same now.
        f.manager.workspace.settings.skippedServerBuilds[id.uuidString] = 0
        let session = f.manager.newSession(agent: .claude, host: id)
        try bots.save(Bot(name: "Ada", host: id), soul: "x")
        let place = BotPlace(room: bots.bots[0].id)
        bots.post("hi", in: place)
        hosts.connects = true
        hosts.sync([fake.host])
        await waitUntil(timeout: 15) { hosts.state(id) == .needsUpdate(nil) }
        #expect(hosts.state(id) == .needsUpdate(nil) && fake.got("subscribe") == 0 && fake.got("bot-home") == 0)
        #expect(f.ui.choices == ["Update Corral's server on fake?"] && f.ui.buttons == [["Update", "Not Now"]])
        #expect(f.ui.messages.last?.contains("Sessions on fake restart with it.") == true)
        #expect(f.manager.workspace.sessions[session]?.closedAt == nil && f.manager.live[session] != nil)
        #expect(bots.seats(place).first.flatMap(bots.work) == .offline("fake") && bots.messages(place).map(\.text) == ["hi"])

        // Settings › Servers: Update, then Restart, which says what ends.
        let pane = ServersPane(manager: f.manager)
        pane.refresh()
        let row = try #require(pane.rows[id])
        #expect(row.kind == .update && !row.retry.isHidden && row.row.caption.contains("needs an update"))
        _ = await hosts.copyServer(to: id) { .success(()) }
        pane.refresh()
        #expect(row.kind == .restart)
        var said: [String] = []
        Presenter.alert = { a, _, done in said.append(a.informativeText); done(.alertFirstButtonReturn) }
        pane.actionClicked(row.action)
        #expect(said.first?.hasPrefix("Its session there ends") == true, "\(said)")
        await waitUntil(timeout: 20) { hosts.state(id).isConnected && bots.seats(place).first?.session != nil }
        #expect(hosts.state(id).isConnected && fake.got("quit") == 1 && !hosts.awaitsRestart(id))
        #expect(bots.seats(place).first?.session != nil && f.manager.workspace.sessions[session]?.closedAt == nil)
    }

    /// Only features count: an older build that has them all works and is offered the update.
    @Test func anOlderBuildWithEveryFeatureStaysInUse() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let fake = try FakeHost(in: f.dir)
        let id = fake.host.id, hosts = f.manager.hosts
        hosts.bundledBuild = 99
        hosts.connects = true
        f.manager.setHosts([fake.host])
        defer { hosts.stopAll() }
        await waitUntil(timeout: 15) { hosts.state(id).isConnected }
        #expect(hosts.state(id).isConnected && hosts.behind(id) && f.ui.choices == ["Update Corral's server on fake?"])
        #expect(f.ui.buttons == [["Update", "Not Now", "Skip This Version"]])
        #expect(ServersPane.action(hosts.state(id), host: fake.host, behind: true) == .update)
    }

    /// A restart asked for while the connection still comes up isn't lost.
    @Test func aRestartWhileConnectingHappens() async throws {
        let f = fixture()
        defer { f.cleanup() }
        let fake = try FakeHost(in: f.dir)
        let id = fake.host.id, hosts = f.manager.hosts
        hosts.connects = true
        f.manager.setHosts([fake.host])
        defer { hosts.stopAll() }
        #expect(!hosts.state(id).isConnected)
        f.manager.restartHostServer(id)
        await waitUntil(timeout: 20) { hosts.state(id).info?.instance == "i1" }
        #expect(hosts.state(id).info?.instance == "i1" && fake.got("quit") == 1)
    }

    /// Paths of this Mac don't go to a folder's host; the login shell stays here.
    @Test func whatStaysOnThisMac() throws {
        let f = fixture()
        defer { f.cleanup() }
        let folder = f.manager.newFolder(name: "Box")
        f.manager.setFolderHost(folder, host.id)
        f.manager.newSession(agent: .shell, cwd: f.dir.path, folder: folder)
        let id = try #require(f.selected)
        #expect(f.terminal(id)?.launch.command?.hasSuffix("--terminal") == true)
        f.manager.newSession(agent: .shell, folder: folder, host: .some(nil))
        #expect(f.manager.workspace.sessions[try #require(f.selected)]?.host == nil)
        // Removing the host closes its sessions and frees its folders.
        f.manager.setHosts([])
        #expect(f.manager.live[id] == nil && f.manager.workspace.folders[folder]?.host == nil)
    }

    /// A host's hooks name paths on the host: the app reads none of them here, nor starts splits there.
    @Test func hostPathsAreNotReadHere() throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.setControl(true)
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        var e = HookEvent(agent: .claude, event: "Stop")
        e.transcriptPath = f.dir.appendingPathComponent("planted.jsonl").path
        e.cwd = f.dir.path
        f.manager.controlNote(HookWire.Message(surface: id, event: e))
        #expect(f.manager.control.transcripts[id] == nil && f.manager.transcriptPath(id) == nil)
        #expect(f.manager.currentDirectory == nil)
    }

    @Test func hostSessionsDontEndWithTheApp() throws {
        let f = fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, host: host.id)
        let id = try #require(f.selected)
        #expect(!f.manager.endsWithApp(id))
    }
}
