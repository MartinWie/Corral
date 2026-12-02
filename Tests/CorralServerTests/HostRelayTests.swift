import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// Panes attached through a host's relay: the real attach client, over the bridge, to a real server.
@MainActor
@Suite(.serialized)
struct HostRelayTests {
    func tempPath(_ ext: String) -> String { NSTemporaryDirectory() + "chr-\(UInt32.random(in: 0...UInt32.max)).\(ext)" }

    func eventually(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    func ask(_ c: HostConnection, _ m: [String: Any]) async -> [String: Any]? {
        await withCheckedContinuation { done in c.request(m) { done.resume(returning: $0) } }
    }

    func shell(_ c: HostConnection, prompt: String = "$ ") async throws -> UUID {
        let spawned = await ask(c, ["t": "spawn", "path": "/bin/sh", "args": ["-i"], "cwd": "/", "cols": 80, "rows": 24,
                                    "env": ["PS1": prompt, "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"]])
        let id = (spawned?["session"] as? String).flatMap(UUID.init(uuidString:))
        return try #require(id, "\(spawned ?? [:])")
    }

    /// The bridge writes its pid first (exec keeps it), so a test can cut the connection; while `refuse`
    /// exists, connecting fails as ssh does when it needs a login.
    func host(_ socket: String, pidFile: String, refuse: String = "/nonexistent") throws -> RemoteHost {
        let binary = try #require(ServerBinary.path)
        return RemoteHost(name: "box", target: "box", via: """
            if [ -e '\(refuse)' ]; then echo 'u@box: Permission denied (publickey).' >&2; exit 255; fi
            echo $$ > '\(pidFile)'; exec '\(binary.path)' stdio --socket '\(socket)'
            """)
    }

    func isConnected(_ s: HostState) -> Bool {
        if case .connected = s { return true }
        return false
    }

    @Test func panesShareTheConnection() async throws {
        let binary = try #require(ServerBinary.path)
        let socket = tempPath("sock"), relay = tempPath("sock"), pidFile = tempPath("pid")
        defer { _ = ServerClient.request(["t": "quit"], path: socket); unlink(pidFile) }
        let c = HostConnection(host: try host(socket, pidFile: pidFile), relay: relay, delays: [0.1])
        var pushes: [[String: Any]] = []
        c.onPush = { pushes.append($0) }
        c.start()
        defer { c.stop() }
        #expect(await eventually { isConnected(c.state) })
        let session = try await shell(c)

        var a: Pane? = try Pane(binary: binary, socket: relay, session: session, cols: 80, rows: 24)
        let b = try Pane(binary: binary, socket: relay, session: session, cols: 80, rows: 24)
        // The connection is shared: no quitting it, and no session with this Mac's environment.
        #expect(ServerClient.request(["t": "quit"], path: relay)?["t"] as? String == "error")
        #expect(ServerClient.request(["t": "spawn", "path": "/bin/sh", "cols": 80, "rows": 24], path: relay)?["t"] as? String == "error")
        a!.type("echo hi-$((2+3))\r")
        #expect(a!.until { $0.contains("hi-5") })
        #expect(b.until { $0.contains("hi-5") })
        // One pane closing leaves the other attached.
        a = nil
        b.type("echo again-$((3+4))\r")
        #expect(b.until { $0.contains("again-7") })
        b.type("exit 3\r")
        #expect(b.exitStatus() == 3)
        #expect(await eventually { pushes.contains { $0["t"] as? String == "exited" && $0["session"] as? String == session.uuidString } })
    }

    /// The connection dropping: panes stay and say so; a size changed and a pane opened meanwhile apply
    /// once it's back, and every pane gets the screen again.
    @Test func panesOutliveADrop() async throws {
        let binary = try #require(ServerBinary.path)
        let socket = tempPath("sock"), relay = tempPath("sock"), pidFile = tempPath("pid")
        defer { _ = ServerClient.request(["t": "quit"], path: socket); unlink(pidFile) }
        let c = HostConnection(host: try host(socket, pidFile: pidFile), relay: relay, delays: [1])
        var ups = 0
        c.onState = { if isConnected($0) { ups += 1 } }
        c.start()
        defer { c.stop() }
        #expect(await eventually { ups == 1 })
        let session = try await shell(c)
        let other = try await shell(c, prompt: "other$ ")
        let pane = try Pane(binary: binary, socket: relay, session: session, cols: 80, rows: 24)
        pane.type("echo before-$((6*7))\r")
        #expect(pane.until { $0.contains("before-42") })

        let written = try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let bridge = try #require(pid_t(written))
        kill(bridge, SIGKILL)
        #expect(pane.until { $0.contains("box: Connection lost. Reconnecting") })
        pane.resize(cols: 100, rows: 30)
        let late = try Pane(binary: binary, socket: relay, session: other, cols: 80, rows: 24)
        #expect(await eventually { ups == 2 })

        #expect(late.until { $0.contains("other$ ") })
        let lost = try #require(pane.text.range(of: "Reconnecting"))
        #expect(pane.until { $0[lost.upperBound...].contains("before-42") }, "a fresh snapshot")
        pane.type("stty size\r")
        #expect(pane.until { $0.contains("30 100") })
    }

    /// A drop that ends needing the user: the panes say so and wait; logged in, they're back.
    @Test func panesWaitForALogin() async throws {
        let binary = try #require(ServerBinary.path)
        let socket = tempPath("sock"), relay = tempPath("sock"), pidFile = tempPath("pid"), refuse = tempPath("flag")
        defer { _ = ServerClient.request(["t": "quit"], path: socket); unlink(pidFile); unlink(refuse) }
        let c = HostConnection(host: try host(socket, pidFile: pidFile, refuse: refuse), relay: relay, delays: [0.1])
        var ups = 0
        c.onState = { if isConnected($0) { ups += 1 } }
        c.start()
        defer { c.stop() }
        #expect(await eventually { ups == 1 })
        let pane = try Pane(binary: binary, socket: relay, session: try await shell(c), cols: 80, rows: 24)
        pane.type("echo before-$((6*7))\r")
        #expect(pane.until { $0.contains("before-42") })

        FileManager.default.createFile(atPath: refuse, contents: nil)
        let written = try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        kill(try #require(pid_t(written)), SIGKILL)
        #expect(pane.until { $0.contains("box: u@box: Permission denied (publickey). Log in from Settings") })
        #expect(await eventually { c.state == .needsLogin("u@box: Permission denied (publickey).") })
        #expect(pane.exitStatus(within: 0.3) == nil, "the pane waits")

        unlink(refuse)
        c.retryNow()
        #expect(await eventually { ups == 2 })
        let notice = try #require(pane.text.range(of: "Log in from Settings"))
        #expect(pane.until { $0[notice.upperBound...].contains("before-42") }, "a fresh snapshot")
    }

    @Test func stoppingEndsThePanes() async throws {
        let binary = try #require(ServerBinary.path)
        let socket = tempPath("sock"), relay = tempPath("sock"), pidFile = tempPath("pid")
        defer { _ = ServerClient.request(["t": "quit"], path: socket); unlink(pidFile) }
        let c = HostConnection(host: try host(socket, pidFile: pidFile), relay: relay, delays: [0.1])
        c.start()
        #expect(await eventually { isConnected(c.state) })
        let pane = try Pane(binary: binary, socket: relay, session: try await shell(c), cols: 80, rows: 24)
        #expect(pane.until { $0.contains("$ ") })
        c.stop()
        #expect(pane.exitStatus() == 4)
        #expect(await eventually { !FileManager.default.fileExists(atPath: relay) })
    }
}
