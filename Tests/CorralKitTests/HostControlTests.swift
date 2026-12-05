@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// `corral` and servers: `hosts`, `spawn --host`, `list --host`. "Box" is a real corral-server through
/// `via`; "down" never connects. Panes are fake, so nothing starts on the server.
@MainActor
@Suite(.serialized)
struct HostControlTests {
    struct Setup {
        let f: Fixture
        let box: RemoteHost
        let down: RemoteHost
        let socket: String
        var home: String {
            if case .connected(let info) = f.manager.hosts.state(box.id) { return info.home }
            return ""
        }
        func cleanup() {
            _ = ServerClient.request(["t": "quit"], path: socket)
            f.cleanup()
        }
    }

    func setup() async throws -> Setup {
        let binary = try #require(HostRestartTests.server)
        let socket = NSTemporaryDirectory() + "chc-\(UInt32.random(in: 0...UInt32.max)).sock"
        let box = RemoteHost(name: "Box", target: "box", via: "exec \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let down = RemoteHost(name: "down", target: "down.example", via: "exit 1")
        // Only Claude here: what runs on a server isn't checked against this Mac.
        let f = Fixture(start: true) {
            $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server"
            $0.agentInstalled = { agent, _ in agent == .claude }
        }
        f.manager.setControl(true)
        f.manager.hosts.connects = true
        f.manager.setHosts([box, down])
        let s = Setup(f: f, box: box, down: down, socket: socket)
        await waitUntil(timeout: 30) { !s.home.isEmpty }
        #expect(!s.home.isEmpty, "Box connects")
        return s
    }

    func ask(_ f: Fixture, _ request: [String: Any]) async -> [String: Any] {
        await withCheckedContinuation { done in f.manager.handleControl(request) { done.resume(returning: $0) } }
    }

    func spawned(_ answer: [String: Any]) throws -> UUID {
        let raw = (answer["session"] as? [String: Any])?["id"] as? String ?? ""
        return try #require(UUID(uuidString: raw), "\(answer)")
    }

    @Test func serversAndTheSessionsOnThem() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let f = s.f; let m: SessionManager = s.f.manager

        let listed = try #require(await ask(f, ["cmd": "hosts"])["hosts"] as? [[String: Any]])
        #expect(listed.map { $0["name"] as? String } == ["Box", "down"])
        #expect(listed[0]["state"] as? String == "connected" && listed[0]["sessions"] as? Int == 0 && listed[0]["target"] as? String == "box")
        #expect(listed[0]["os"] as? String == "macOS")
        #expect(listed[1]["state"] as? String != "connected")

        // On the server, in a directory there; an agent missing on this Mac is the server's business.
        let there = try spawned(await ask(f, ["cmd": "spawn", "agent": "opencode", "host": "Box", "cwd": "/tmp", "name": "Remote"]))
        #expect(m.workspace.sessions[there]?.host == s.box.id && m.workspace.sessions[there]?.cwd == "/tmp")
        #expect(m.workspace.sessions[there]?.spawned == true)
        let command = try #require(f.terminal(there)?.launch.command)
        #expect(command.contains("attach --socket") && command.contains("--terminal --cwd /tmp --spawn -- ") && command.contains("opencode"), "\(command)")
        #expect(m.controlSession(there)?["host"] as? String == "Box")
        // Names in any case; no directory: its home there.
        let home = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "box"]))
        #expect(m.workspace.sessions[home]?.cwd == s.home)

        // What can't be started there says why.
        let missing = await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/no/such/dir"])
        #expect(missing["error"] as? String == "No such directory on Box: /no/such/dir")
        #expect((await ask(f, ["cmd": "spawn", "agent": "claude", "host": "down"])["error"] as? String)?.hasPrefix("down isn't connected") == true)
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "nope"])["error"] as? String == "No server named nope. There are: Box, down.")
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "box.example"])["error"] as? String
            == "No server named box.example. There are: Box, down.")
        // By its ssh target too.
        #expect((await ask(f, ["cmd": "spawn", "agent": "claude", "host": "down.example"])["error"] as? String)?.hasPrefix("down isn't") == true)
        // Here the agent must be installed.
        #expect(await ask(f, ["cmd": "spawn", "agent": "pi", "cwd": "/tmp"])["error"] as? String == "PI isn't installed on this Mac.")

        // A folder that runs on the server takes a session started without --cwd there; with one, it stays here.
        let folder = m.newFolder(name: "Remote")
        m.setFolderHost(folder, s.box.id)
        // Not installed here, and the caller's directory here is only a default: neither stops it.
        let byFolder = try spawned(await ask(f, ["cmd": "spawn", "agent": "opencode", "folder": "Remote", "cwd": "/no/such/dir", "cwdDefault": true]))
        #expect(m.workspace.sessions[byFolder]?.host == s.box.id && m.workspace.sessions[byFolder]?.cwd == s.home)
        let here = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "folder": "Remote", "cwd": "/tmp"]))
        #expect(m.workspace.sessions[here]?.host == nil && m.workspace.sessions[here]?.cwd == "/tmp")

        // list --host: only that server's; hosts counts them.
        let local = m.newSession(agent: .shell, cwd: "/tmp")
        let onBox = (await ask(f, ["cmd": "list", "host": "Box"])["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        #expect(Set(onBox) == Set([there, home, byFolder].map { $0.uuidString.lowercased() }))
        let all = (await ask(f, ["cmd": "list"])["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        #expect(all.contains(local.uuidString.lowercased()) && all.contains(there.uuidString.lowercased()))
        #expect((await ask(f, ["cmd": "list", "host": "down"])["sessions"] as? [[String: Any]])?.isEmpty == true)
        #expect(await ask(f, ["cmd": "list", "host": "nope"])["ok"] as? Bool == false)
        let counted = try #require(await ask(f, ["cmd": "hosts"])["hosts"] as? [[String: Any]])
        #expect(counted[0]["sessions"] as? Int == 3 && counted[1]["sessions"] as? Int == 0)
    }

    /// --trust on a server: only in a directory the user has a session of their own open in, there.
    @Test func trustOnAServer() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let f = s.f; let m: SessionManager = s.f.manager
        let refused = await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp", "trust": true])
        #expect(refused["error"] as? String == "--trust works only in a folder you have a session open in yourself.")
        // The same path on this Mac doesn't count for the server.
        m.newSession(agent: .shell, cwd: "/tmp")
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp", "trust": true])["ok"] as? Bool == false)
        m.newSession(agent: .shell, cwd: "/tmp", host: s.box.id)
        let trusted = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp", "trust": true]))
        #expect(m.control.trusted.contains(trusted))
        // Its home there isn't where the user works.
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "trust": true])["ok"] as? Bool == false)
        // A session opened there without a directory (cwd "") vouches for nothing, not even /.
        m.newSession(agent: .claude, host: s.box.id)
        #expect(m.workspace.sessions.values.contains { $0.host == s.box.id && $0.cwd.isEmpty })
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/", "trust": true])["ok"] as? Bool == false)
        #expect(!m.userWorks(in: "", on: s.box.id) && !m.userWorks(in: "relative", on: s.box.id))
    }

    /// Refused spawns leave nothing behind; what changes while the server answers is checked again.
    @Test func refusalsAndChangesMeanwhile() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let f = s.f; let m: SessionManager = s.f.manager
        let folders = m.workspace.folders.count
        _ = await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/no/such/dir", "folder": "Jobs/Deploy"])
        _ = await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp", "trust": true, "folder": "Jobs/Deploy"])
        _ = await ask(f, ["cmd": "spawn", "agent": "claude", "host": "down"])
        #expect(m.workspace.folders.count == folders && m.workspace.openSessionsInOrder.isEmpty)

        // Control switched off before the server answered.
        var answer: [String: Any]?
        m.handleControl(["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp"]) { answer = $0 }
        m.setControl(false)
        await waitUntil(timeout: 10) { answer != nil }
        #expect(answer?["error"] as? String == SessionManager.controlOff && m.workspace.openSessionsInOrder.isEmpty)

        // The server removed meanwhile: nothing starts, and certainly not on this Mac.
        m.setControl(true)
        answer = nil
        m.handleControl(["cmd": "spawn", "agent": "claude", "host": "Box", "cwd": "/tmp"]) { answer = $0 }
        m.setHosts([s.down])
        await waitUntil(timeout: 15) { answer != nil }
        #expect(answer?["ok"] as? Bool == false && m.workspace.openSessionsInOrder.isEmpty, "\(answer ?? [:])")
    }

    @Test func retryAndRestart() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let f = s.f; let m: SessionManager = s.f.manager
        func instance() -> String? {
            if case .connected(let info) = m.hosts.state(s.box.id) { return info.instance }
            return nil
        }
        let first = try #require(instance())

        #expect(await ask(f, ["cmd": "hosts", "action": "retry", "host": "down"])["ok"] as? Bool == true)
        #expect((await ask(f, ["cmd": "hosts", "action": "restart", "host": "down"])["error"] as? String)?.hasPrefix("down isn't connected") == true)
        #expect(await ask(f, ["cmd": "hosts", "action": "update", "host": "Box"])["error"] as? String == "Unknown action update. Use retry or restart.")
        #expect(await ask(f, ["cmd": "hosts", "action": "restart", "host": "nope"])["ok"] as? Bool == false)

        // From a session: only with control over every session, and never the server it runs on.
        let caller = m.newSession(agent: .shell, cwd: "/tmp")
        let fromSession = await ask(f, ["cmd": "hosts", "action": "restart", "host": "Box", "caller": caller.uuidString])
        #expect((fromSession["error"] as? String)?.hasPrefix("Restarting a server restarts every session there") == true)
        m.setControlAll(true)
        let onBox = m.newSession(agent: .shell, cwd: "/tmp", host: s.box.id)
        let own = await ask(f, ["cmd": "hosts", "action": "restart", "host": "Box", "caller": onBox.uuidString])
        #expect(own["error"] as? String == "This session runs on Box: restarting its server would restart it too.")
        #expect(instance() == first)

        let restarted = await ask(f, ["cmd": "hosts", "action": "restart", "host": "Box"])
        #expect(restarted["ok"] as? Bool == true && (restarted["hosts"] as? [[String: Any]])?.first?["name"] as? String == "Box")
        await waitUntil(timeout: 40) { instance().map { $0 != first } ?? false }
        #expect(instance() != nil && instance() != first)
    }

    /// Over real ssh (`CORRAL_LIVE_HOST`, `CORRAL_LIVE_KEY`), on the bench socket: the host's own server
    /// and its sessions are never touched, and panes are fake, so nothing starts there.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_HOST"] != nil))
    func onARealServer() async throws {
        let env = ProcessInfo.processInfo.environment
        let ssh = RemoteHost(name: "live", target: env["CORRAL_LIVE_HOST"] ?? "", identityFile: env["CORRAL_LIVE_KEY"],
                             port: env["CORRAL_LIVE_PORT"].flatMap(Int.init))
        let socket = "$HOME/.local/state/corral-bench/server.sock"
        let argv = ssh.command(running: "mkdir -p \"$HOME/.local/state/corral-bench\" && exec \"$HOME/.local/share/corral/bin/corral-server\" stdio --socket \"\(socket)\"")
        let live = RemoteHost(name: "Live", target: "live", via: "exec " + argv.map(shellQuote).joined(separator: " "))
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        m.setControl(true)
        m.hosts.connects = true
        m.setHosts([live])
        await waitUntil(timeout: 60) { if case .connected = m.hosts.state(live.id) { return true } else { return false } }

        let listed = try #require(await ask(f, ["cmd": "hosts"])["hosts"] as? [[String: Any]])
        #expect(listed.first?["state"] as? String == "connected" && listed.first?["os"] as? String == "Linux", "\(listed)")
        let id = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "live", "cwd": "/tmp"]))
        #expect(m.workspace.sessions[id]?.host == live.id && m.workspace.sessions[id]?.cwd == "/tmp")
        let home = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "live"]))
        #expect(m.workspace.sessions[home]?.cwd.hasPrefix("/") == true)
        #expect(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "live", "cwd": "/no/such/dir"])["error"] as? String
            == "No such directory on Live: /no/such/dir")
        #expect((await ask(f, ["cmd": "list", "host": "live"])["sessions"] as? [[String: Any]])?.count == 2)
        // The bench server goes with the test: disconnected first, or the connection would start another.
        m.setHosts([])
        _ = await Subprocess.run(ssh.command(running: "pkill -TERM -f '[c]orral-server --socket .*/corral-bench/server.sock'; "
                                                      + "sleep 1; rm -rf \"$HOME/.local/state/corral-bench\""), environment: env, timeout: 30)
    }
}
