import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// A host whose server restarted (crash, reboot): its shells come back as new ones where they were;
/// a shell that exited on its own still closes. The host is a real corral-server through `via`; panes
/// here are fake, so each session is started on it by request, as a pane's `--terminal` spawn would.
@MainActor
@Suite(.serialized)
struct HostRestartTests {
    static var server: URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return ["out/Products/Debug", "debug"].map { root.appendingPathComponent(".build/\($0)/corral-server") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func instance(_ f: Fixture, _ host: UUID) -> String? {
        if case .connected(let info) = f.manager.hosts.state(host) { return info.instance }
        return nil
    }

    func ask(_ f: Fixture, _ host: UUID, _ m: [String: Any]) async -> [String: Any]? {
        await withCheckedContinuation { done in f.manager.hosts.request(host, m) { done.resume(returning: $0) } }
    }

    /// `id` started on the host, as its pane would.
    func start(_ f: Fixture, _ host: UUID, _ id: UUID) async throws {
        let r = await ask(f, host, ["t": "spawn", "session": id.uuidString, "terminal": [:] as [String: Any], "cwd": "/tmp",
                                    "cols": 80, "rows": 24, "env": ["HISTFILE": "/dev/null"]])
        #expect(r?["session"] as? String == id.uuidString, "\(r ?? [:])")
    }

    @Test func aReleaseReplacesATestBuildWithAHigherNumber() {
        #expect(HostManager.isOlder(91, "0.3.10", than: 88, "0.3.11"))
        #expect(!HostManager.isOlder(88, "0.3.11", than: 91, "0.3.10"))
        #expect(HostManager.isOlder(91, "0.3.10", than: 92, "0.3.10") && !HostManager.isOlder(91, "0.3.10", than: 91, "0.3.10"))
        #expect(HostManager.isOlder(nil, nil, than: 1, "0.3.10"))
    }

    @Test func shellsComeBackAfterTheServerRestarts() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        let first = try #require(instance(f, host.id))

        f.manager.newSession(agent: .shell, cwd: "/srv/app", host: host.id)
        let lost = try #require(f.selected)
        #expect(f.manager.workspace.sessions[lost]?.hostInstance == first)
        try await start(f, host.id, lost)
        f.manager.newSession(agent: .shell, cwd: "/srv/app", host: host.id)
        let exited = try #require(f.selected)
        try await start(f, host.id, exited)

        // Its shell exited under the same server: closed as before.
        _ = await ask(f, host.id, ["t": "close", "session": exited.uuidString])
        f.manager.closeRequested(try #require(f.terminal(exited)), processAlive: false)
        await waitUntil(timeout: 10) { f.manager.live[exited] == nil }
        #expect(f.manager.live[exited] == nil)

        // The server goes, with the session in it; the connection starts another.
        _ = await ask(f, host.id, ["t": "quit"])
        await waitUntil(timeout: 40) { instance(f, host.id).map { $0 != first } ?? false }
        let second = try #require(instance(f, host.id))
        #expect(second != first)

        let pane = try #require(f.terminal(lost))
        f.manager.closeRequested(pane, processAlive: false)
        await waitUntil(timeout: 10) { f.terminal(lost) !== pane }
        let fresh = try #require(f.terminal(lost))
        #expect(fresh !== pane && fresh.launch.command?.contains("--terminal --cwd \(shellQuote("/srv/app"))") == true,
                "\(fresh.launch.command ?? "")")
        #expect(f.manager.workspace.sessions[lost]?.closedAt == nil)
        #expect(f.manager.workspace.sessions[lost]?.hostInstance == second)

        // A record carrying an old server's id, started again now: it runs in this one, and its exit closes it.
        try await start(f, host.id, lost)
        _ = await ask(f, host.id, ["t": "close", "session": lost.uuidString])
        f.manager.closeRequested(fresh, processAlive: false)
        await waitUntil(timeout: 10) { f.manager.live[lost] == nil }
        #expect(f.manager.live[lost] == nil)

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    /// Restarting a host's server (Update) resumes its agents, even when its shutdown read as the agent exiting.
    @Test func restartResumesAgents() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        let first = try #require(instance(f, host.id))

        f.manager.newSession(agent: .pi, cwd: "/srv/app", agentSessionId: "/srv/.pi/a.jsonl", host: host.id)
        let id = try #require(f.selected)
        try await start(f, host.id, id)
        f.manager.restartHostServer(host.id)
        await waitUntil(timeout: 40) { instance(f, host.id).map { $0 != first } ?? false }
        f.manager.apply(.foregroundProcess(.shell), to: id)
        #expect(f.manager.workspace.sessions[id]?.agentRunning == false)

        let pane = try #require(f.terminal(id))
        f.manager.closeRequested(pane, processAlive: false)
        await waitUntil(timeout: 10) { f.terminal(id) !== pane }
        let fresh = try #require(f.terminal(id))
        #expect(fresh.launch.command?.contains("pi --session") == true, "\(fresh.launch.command ?? "")")
        #expect(f.manager.workspace.sessions[id]?.agentRunning == true)

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    /// A host's server that crashes takes its agents along: their panes end like any exit, yet they
    /// resume, and come back so after the next restart too.
    @Test func agentsResumeAfterTheServerCrashes() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        var last = try #require(instance(f, host.id))

        f.manager.newSession(agent: .pi, cwd: "/srv/app", agentSessionId: "/srv/.pi/a.jsonl", host: host.id)
        let id = try #require(f.selected)
        for _ in 0..<2 {
            try await start(f, host.id, id)
            _ = await ask(f, host.id, ["t": "quit"])
            await waitUntil(timeout: 40) { instance(f, host.id).map { $0 != last } ?? false }
            last = try #require(instance(f, host.id))

            let pane = try #require(f.terminal(id))
            _ = f.manager.perform(.childExited, terminal: pane)
            #expect(f.manager.workspace.sessions[id]?.agentRunning == true)
            f.manager.closeRequested(pane, processAlive: false)
            await waitUntil(timeout: 10) { f.terminal(id) !== pane }
            let fresh = try #require(f.terminal(id))
            #expect(fresh.launch.command?.contains("pi --session") == true, "\(fresh.launch.command ?? "")")
        }

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    /// What runs on a host shows up in the sidebar by itself, attached (nothing new started there), in a
    /// folder named after the host; one closed here but still running there opens again.
    @Test func hostSessionsComeIntoTheSidebar() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "Hetzner", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        let shell = UUID(), agent = UUID()
        try await start(f, host.id, shell)
        let r = await ask(f, host.id, ["t": "spawn", "session": agent.uuidString, "terminal": [:] as [String: Any], "cwd": "/tmp",
                                       "command": "exec sleep 600", "cols": 80, "rows": 24])
        #expect(r?["session"] as? String == agent.uuidString)

        f.manager.syncHostSessions(host.id)
        await waitUntil(timeout: 10) { f.manager.workspace.sessions[shell] != nil && f.manager.workspace.sessions[agent] != nil }
        // At the top of its device group: no folder made for it.
        #expect(f.manager.workspace.folders.isEmpty)
        #expect(f.manager.workspace.devices == [nil, host.id])
        for id in [shell, agent] {
            #expect(f.manager.workspace.parent(of: id) == .some(nil))
            #expect(f.manager.workspace.sessions[id]?.cwd == "/tmp")
            let command = try #require(f.terminal(id)?.launch.command)
            #expect(command.hasSuffix("--session \(id.uuidString) --wait"), "\(command)")
        }
        // Listed once: asking again adds nothing.
        let count = f.manager.workspace.sessions.count
        f.manager.syncHostSessions(host.id)
        try await Task.sleep(for: .milliseconds(500))
        #expect(f.manager.workspace.sessions.count == count && f.manager.workspace.folders.isEmpty)

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    /// A close sent while a list is out isn't undone by its answer; one closed only here comes back attached,
    /// without taking the selection.
    @Test func syncRespectsClosesAndSelection() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        let shell = UUID()
        try await start(f, host.id, shell)
        f.manager.newSession(agent: .claude, cwd: "/tmp", host: host.id)
        let agent = try #require(f.selected)
        try await start(f, host.id, agent)
        f.manager.syncHostSessions(host.id)
        await waitUntil(timeout: 10) { f.manager.live[shell] != nil }

        f.manager.syncHostSessions(host.id)
        f.manager.close(shell)
        try await Task.sleep(for: .milliseconds(800))
        #expect(f.manager.workspace.sessions[shell] == nil && f.manager.live[shell] == nil)
        #expect(f.manager.hosts.leaving(host.id).isEmpty)

        f.manager.close(agent, endingOnHost: false)
        #expect(f.manager.workspace.sessions[agent]?.closedAt != nil)
        f.manager.newSession(agent: .shell, cwd: "/tmp")
        let here = try #require(f.selected)
        f.manager.syncHostSessions(host.id)
        await waitUntil(timeout: 10) { f.manager.live[agent] != nil }
        #expect(f.manager.workspace.sessions[agent]?.closedAt == nil && f.selected == here)
        let command = try #require(f.terminal(agent)?.launch.command)
        #expect(command.hasSuffix("--session \(agent.uuidString) --wait"), "\(command)")

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    /// A host with an older server asks when it connects, once per run and without a session there; Skip This
    /// Version stops it for that build, a newer one asks again.
    @Test func olderServerAsksUntilSkipped() async throws {
        let binary = try #require(Self.server)
        let socket = NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        // Its own test server only, also when an expectation throws.
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        f.manager.hosts.connects = true
        f.manager.hosts.bundledBuild = 99
        f.manager.setHosts([host])
        await waitUntil(timeout: 30) { instance(f, host.id) != nil }
        #expect(f.manager.hosts.behind(host.id))
        // The same build with every current feature isn't behind (one lacking some would be).
        if case .connected(let info) = f.manager.hosts.state(host.id) {
            f.manager.hosts.bundledBuild = info.build ?? 0
            #expect(!f.manager.hosts.behind(host.id) && Set(RemoteHost.serverFeatures).isSubset(of: info.features))
            f.manager.hosts.bundledBuild = 99
        }
        #expect(f.ui.choices == ["Update Corral's server on box?"])
        f.manager.offerServerUpdate(host.id)
        #expect(f.ui.choices.count == 1)

        f.manager.hosts.askedToUpdate = []
        f.ui.chooseAnswer = 2
        f.manager.offerServerUpdate(host.id)
        #expect(f.ui.choices.count == 2)
        #expect(f.manager.workspace.settings.skippedServerBuilds[host.id.uuidString] == 99)
        f.manager.hosts.askedToUpdate = []
        f.manager.offerServerUpdate(host.id)
        #expect(f.ui.choices.count == 2)
        f.manager.hosts.bundledBuild = 100
        f.manager.offerServerUpdate(host.id)
        #expect(f.ui.choices.count == 3)

        _ = await ask(f, host.id, ["t": "quit"])
        f.manager.hosts.stopAll()
        f.cleanup()
    }

    @Test func agentFromCommand() {
        #expect(SessionManager.agent(running: "s=${SHELL:-/bin/sh}; \"$s\" -lic 'claude --resume x'") == .claude)
        #expect(SessionManager.agent(running: "/usr/local/bin/pi --session /root/.pi/a.jsonl") == .pi)
        #expect(SessionManager.agent(running: "-bash") == .shell)
        #expect(SessionManager.agent(running: "vim pinned.txt") == .shell)
    }
}
