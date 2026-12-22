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
        #expect(f.manager.live[id] == nil && f.manager.hosts.closing.isEmpty)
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
        #expect(f.manager.hosts.closing[host.id] == [id])
        f.manager.reopen(id)
        #expect(f.terminal(id)?.launch.command?.contains("--terminal") == true)
        #expect(f.manager.hosts.closing.isEmpty)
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
