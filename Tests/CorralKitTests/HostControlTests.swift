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
            $0.controlPath = socket + "-app"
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

        // Folders are where their sessions run: none left empty on this Mac.
        #expect(m.workspace.folders[try #require(m.workspace.parent(of: here) ?? nil)]?.host == nil)
        let auto = try #require(m.workspace.parent(of: there) ?? nil)
        #expect(m.workspace.folders[auto]?.host == s.box.id && m.workspace.folders[auto]?.name == "Automated")
        let boss = m.newSession(agent: .shell, cwd: "/tmp")
        let sub = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box", "caller": boss.uuidString]))
        let own = try #require(m.workspace.parent(of: sub) ?? nil)
        #expect(m.workspace.folders[own]?.host == s.box.id && m.workspace.folders[own]?.owner == boss)
        #expect(!m.workspace.folders.values.contains { $0.host == nil && $0.owner == boss })
        let local2 = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "cwd": "/tmp", "caller": boss.uuidString]))
        let ownHere = try #require(m.workspace.parent(of: local2) ?? nil)
        #expect(ownHere != own && m.workspace.folders[ownHere]?.host == nil && m.workspace.parent(of: ownHere) ?? nil == m.workspace.parent(of: boss) ?? nil)
        // Same-named folders on both: a spawn into one without --cwd stays on this Mac.
        let toBox = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "host": "Box"]))
        _ = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "cwd": "/tmp"]))
        let auto2 = try spawned(await ask(f, ["cmd": "spawn", "agent": "claude", "folder": "Automated", "cwd": "/tmp", "cwdDefault": true]))
        #expect(m.workspace.sessions[toBox]?.host == s.box.id && m.workspace.sessions[auto2]?.host == nil)
    }

    /// `corral` on the server: through its control socket to this app, which lets it see and steer only
    /// that server's sessions; what it starts runs there.
    @Test func corralOnTheServer() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let m: SessionManager = s.f.manager
        let control = ServerWire.controlPath(forSocket: s.socket)
        func there(_ request: [String: Any], timeout: TimeInterval = 10) async -> [String: Any] {
            await Task.detached {
                switch ControlClient.request(request, path: control, timeout: timeout) {
                case .success(let answer): return answer
                case .failure(let failure): return ["failure": "\(failure)"]
                }
            }.value
        }
        let parent = m.newSession(agent: .shell, cwd: "/tmp", host: s.box.id)
        let mac = m.newSession(agent: .shell, cwd: "/tmp")

        let child = try spawned(await there(["cmd": "spawn", "agent": "claude", "cwd": "/tmp", "cwdDefault": true,
                                             "caller": parent.uuidString]))
        #expect(m.workspace.sessions[child]?.host == s.box.id && m.workspace.sessions[child]?.parent == parent)
        #expect(m.workspace.sessions[child]?.cwd == "/tmp")
        // Its folder is the server's; a script there gets the server's own "Automated"; no focus taken.
        let childFolder = try #require(m.workspace.parent(of: child) ?? nil)
        #expect(m.workspace.folders[childFolder]?.host == s.box.id)
        let selected = m.workspace.selected
        let scripted = try spawned(await there(["cmd": "spawn", "agent": "claude", "cwd": "/tmp", "focus": true]))
        let auto = try #require(m.workspace.parent(of: scripted) ?? nil)
        #expect(m.workspace.folders[auto]?.host == s.box.id && m.workspace.folders[auto]?.name == "Automated")
        #expect(m.workspace.selected == selected)
        #expect(await there(["cmd": "close", "id": scripted.uuidString])["ok"] as? Bool == true)
        let listed = (await there(["cmd": "list"])["sessions"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
        #expect(Set(listed) == Set([parent, child].map { $0.uuidString.lowercased() }))
        // This Mac's sessions, other servers and the Mac's own commands are out of reach.
        #expect(await there(["cmd": "status", "id": mac.uuidString])["error"] as? String == "No open session with id \(mac.uuidString).")
        #expect(await there(["cmd": "close", "id": mac.uuidString])["ok"] as? Bool == false && m.live[mac] != nil)
        #expect(await there(["cmd": "hosts"])["error"] as? String == "corral hosts works on the Mac, not on a server.")
        #expect(await there(["cmd": "spawn", "agent": "claude", "host": "down"])["error"] as? String
            == "From a server, sessions start on that server.")
        // Unknown names don't list the Mac's other servers.
        #expect(await there(["cmd": "list", "host": "nope"])["error"] as? String == "From a server, corral lists that server's sessions.")
        #expect(await there(["cmd": "list", "host": "box"])["ok"] as? Bool == true)
        // A Mac session made to look like the caller's child stays out of its waits.
        let fake = m.newSession(agent: .shell, cwd: "/tmp")
        m.workspace.sessions[fake]?.parent = parent
        #expect(await there(["cmd": "wait", "caller": parent.uuidString, "timeout": 0.2])["timeout"] as? Bool == true)
        m.close(fake)
        // A Mac session named as the caller is nobody there.
        let stray = await there(["cmd": "list", "mine": true, "caller": mac.uuidString])
        #expect(stray["error"] as? String == "--mine works inside a Corral session.")

        // A wait its client gives up on ends here too.
        #expect(await there(["cmd": "wait", "ids": [child.uuidString]], timeout: 1)["failure"] as? String == "noAnswer")
        await waitUntil(timeout: 5) { m.hostControls.isEmpty }
        #expect(m.hostControls.isEmpty)
        #expect(await there(["cmd": "close", "id": child.uuidString, "caller": parent.uuidString])["ok"] as? Bool == true)
        #expect(m.live[child] == nil)

        // The binary as `corral` asks the same way.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chc-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let link = dir.appendingPathComponent("corral")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try #require(HostRestartTests.server))
        let out: String = try await Task.detached {
            let p = Process()
            p.executableURL = link
            p.arguments = ["list"]
            p.environment = ["PATH": "/usr/bin:/bin", "CORRAL_CONTROL": control]
            let pipe = Pipe()
            p.standardOutput = pipe
            try p.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }.value
        #expect(out.contains(String(parent.uuidString.lowercased().prefix(8))), "\(out)")

        // Nobody connected: it says so.
        m.setHosts([s.down])
        var gone: [String: Any] = [:]
        for _ in 0..<40 {
            gone = await there(["cmd": "list"])
            if (gone["error"] as? String)?.hasPrefix("Corral isn't connected") == true { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        #expect((gone["error"] as? String)?.hasPrefix("Corral isn't connected to this machine") == true, "\(gone)")
    }

    @Test func remoteIORequiresBothPermissionsAndServerFeature() async throws {
        let dir = try HostManagerTests.Dir()
        let host = try dir.host("older", features: RemoteHost.serverFeatures.filter { $0 != RemoteIO.feature })
        let f = Fixture(start: true)
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        let caller = m.newSession(agent: .pi, cwd: f.dir.path)
        let request: [String: Any] = ["cmd": RemoteIO.feature, "host": host.name, "op": "forward"]
        m.setControl(true)
        m.setControlAll(true)
        let asAgent = request.merging(["caller": caller.uuidString]) { _, value in value }
        for local in [request, asAgent] {
            #expect((await ask(f, local)["error"] as? String)?.hasPrefix("File copies and port forwarding are off") == true)
        }
        m.setAllowRemoteIO(true)
        m.setControl(false)
        #expect(await ask(f, request)["error"] as? String == SessionManager.controlOff)
        m.setControl(true)
        m.hosts.connects = true
        m.setHosts([host])
        await waitUntil { m.hosts.state(host.id) == .needsUpdate(nil) }
        for local in [request, asAgent] {
            #expect((await ask(f, local)["error"] as? String)?.hasPrefix("older isn't connected: Corral on this server needs an update") == true)
        }
    }

    @Test func copiesAndForwardsOverTheHostConnection() async throws {
        let s = try await setup()
        defer { s.cleanup() }
        let path = try #require(s.f.env.controlPath)
        s.f.manager.setAllowRemoteIO(true)
        let hostControl = ServerWire.controlPath(forSocket: s.socket)
        let denied = await Task.detached {
            try? ControlClient.request(["cmd": RemoteIO.feature, "op": "forward", "host": "Box",
                                        "channel": UUID().uuidString], path: hostControl).get()
        }.value
        #expect(denied?["error"] as? String == "corral \(RemoteIO.feature) works on the Mac, not on a server.")
        let dir = s.f.dir
        let from = dir.appendingPathComponent("source \n #.bin").path
        let onHost = dir.appendingPathComponent("remote.bin").path
        let back = dir.appendingPathComponent("local.bin").path
        let data = Data((0..<(RemoteIO.chunk * 2 + 17)).map { UInt8(truncatingIfNeeded: $0) })
        try data.write(to: URL(fileURLWithPath: from))
        @Sendable func cli(_ args: [String]) -> Int32 {
            var io = CorralCLI.IO()
            io.request = { ControlClient.request($0, path: path, timeout: $1) }
            io.launchApp = { false }
            io.err = { _ in }
            io.out = { _ in }
            return CorralCLI.run(args, io: io)
        }
        #expect(await Task.detached { cli(["cp", from, "Box:\(onHost)"]) }.value == 0)
        #expect(await Task.detached { cli(["cp", "Box:\(onHost)", back]) }.value == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: back)) == data)
        #expect(await Task.detached { cli(["cp", from, "Box:\(onHost)"]) }.value == 1)
        #expect(await Task.detached { cli(["cp", "Box:\(onHost)", back]) }.value == 1)
        #expect(await Task.detached { cli(["cp", from, "Unknown:\(onHost)"]) }.value == 1)

        let service = try RemoteIO.Socket.loopback(port: 0, listening: true)
        let remote = service.localPort
        let local = try RemoteIO.Socket.loopback(port: 0, listening: true).localPort
        #expect(remote != 0 && local != 0 && local != remote)
        let run = Task.detached { cli(["forward", "Box", "\(remote):\(local)"]) }
        var client: RemoteIO.Socket?
        for _ in 0..<200 {
            if let c = try? RemoteIO.Socket.loopback(port: local, listening: false) {
                try await Task.sleep(for: .milliseconds(10))
                if (try? c.ready()) == true { client = c; break }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let c = try #require(client)
        let request = Data("ping".utf8), response = Data("pong".utf8)
        #expect(try RemoteIO.writeChunk(request, to: c.fd, socket: true) == request.count)
        c.endWriting()
        var accepted: RemoteIO.Socket?
        await waitUntil(timeout: 3) { accepted = try? service.accepted(); return accepted != nil }
        let peer = try #require(accepted)
        var read = Data(), eof = false
        await waitUntil(timeout: 3) {
            if let chunk = try? RemoteIO.readChunk(peer.fd) { read.append(chunk); eof = chunk.isEmpty }
            return eof
        }
        #expect(read == request && eof)
        #expect(try RemoteIO.writeChunk(response, to: peer.fd, socket: true) == response.count)
        peer.endWriting()
        read = Data(); eof = false
        await waitUntil(timeout: 3) {
            if let chunk = try? RemoteIO.readChunk(c.fd) { read.append(chunk); eof = chunk.isEmpty }
            return eof
        }
        #expect(read == response && eof)
        s.f.manager.setHosts([s.down])
        #expect(await run.value == 1, "Removing the saved host stops its forward")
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
