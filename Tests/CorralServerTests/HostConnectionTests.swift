import CorralCore
@testable import CorralServer
import Foundation
import Synchronization
import Testing

/// A host's connection, run through `via` instead of ssh: the real bridge and server, or a command that
/// fails the way ssh does.
@MainActor
@Suite(.serialized)
struct HostConnectionTests {
    func socketPath() -> String { NSTemporaryDirectory() + "chc-\(UInt32.random(in: 0...UInt32.max)).sock" }

    func bridge(_ socket: String) throws -> String {
        let binary = try #require(ServerBinary.path)
        return "exec '\(binary.path)' stdio --socket '\(socket)'"
    }

    func connection(via: String, delays: [TimeInterval] = [0.05, 0.1], helloTimeout: TimeInterval = 10) -> HostConnection {
        HostConnection(host: RemoteHost(name: "test", target: "test", via: via), delays: delays, helloTimeout: helloTimeout)
    }


    func ask(_ c: HostConnection, _ m: [String: Any]) async -> [String: Any]? {
        await withCheckedContinuation { done in c.request(m) { done.resume(returning: $0) } }
    }

    /// The server a bridge started stays for the next connection: tests end it.
    func quit(_ socket: String) {
        _ = ServerClient.request(["t": "quit"], path: socket)
    }

    var connected: (HostConnection) -> HostInfo? = { c in
        if case .connected(let info) = c.shown { return info }
        return nil
    }

    @Test func connectsAndAnswers() async throws {
        let socket = socketPath()
        defer { quit(socket) }
        let c = connection(via: try bridge(socket))
        c.start()
        defer { c.stop() }
        #expect(await eventually { connected(c) != nil }, "\(c.shown)")
        #expect(connected(c)?.os == SessionServer.os && connected(c)?.home == NSHomeDirectory())
        let list = await ask(c, ["t": "list"])
        #expect(list?["t"] as? String == "list" && (list?["sessions"] as? [Any])?.isEmpty == true)
    }

    /// Junk an rc file prints before the server starts is skipped.
    @Test func whatTheLoginShellPrintsIsSkipped() async throws {
        let socket = socketPath()
        defer { quit(socket) }
        let c = connection(via: "echo 'Welcome to box'; printf '\\033[1mmotd\\n'; " + (try bridge(socket)))
        c.start()
        defer { c.stop() }
        #expect(await eventually { connected(c) != nil }, "\(c.shown)")
    }

    @Test func hooksOfTheHostsSessionsArrive() async throws {
        let socket = socketPath()
        defer { quit(socket) }
        let c = connection(via: try bridge(socket))
        var hooks: [HookWire.Message] = []
        c.onHook = { hook, _ in hooks.append(hook) }
        c.start()
        defer { c.stop() }
        #expect(await eventually { connected(c) != nil })
        let spawned = await ask(c, ["t": "spawn", "terminal": [:] as [String: Any], "cols": 80, "rows": 24,
                                    "command": "echo '{}' | \"$CORRAL_HOOK\" claude Stop; sleep 5"])
        let id = spawned?["session"] as? String ?? ""
        let session = try #require(UUID(uuidString: id), "\(spawned ?? [:])")
        #expect(await eventually { hooks.contains { $0.surface == session } })
    }

    /// The server going away is a lost connection: it comes back on its own, to a new server run.
    @Test func reconnectsAfterTheServerWent() async throws {
        let socket = socketPath()
        defer { quit(socket) }
        let c = connection(via: try bridge(socket))
        var states: [HostState] = []
        c.onState = { states.append($0) }
        c.start()
        defer { c.stop() }
        #expect(await eventually { connected(c) != nil })
        let first = try #require(connected(c)?.instance)
        quit(socket)
        #expect(await eventually { states.contains(.offline("Connection lost")) })
        #expect(await eventually { (connected(c)?.instance).map { $0 != first } == true }, "\(c.shown)")
    }

    @Test func aLoginProblemWaitsForTheUser() async throws {
        let c = connection(via: "echo 'u@box: Permission denied (publickey).' >&2; exit 255")
        var states: [HostState] = []
        c.onState = { states.append($0) }
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.shown == .needsLogin("u@box: Permission denied (publickey).") })
        try? await Task.sleep(for: .milliseconds(300))
        #expect(states.filter { $0 == .connecting }.count == 1, "no retries: \(states)")
    }

    @Test func noServerThereNeedsAnInstall() async throws {
        let c = connection(via: "echo 'sh: ~/.local/share/corral/bin/corral-server: No such file or directory' >&2; exit 127")
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.shown == .needsInstall })
    }

    @Test func anUnreachableHostIsRetried() async throws {
        let c = connection(via: "echo 'ssh: connect to host box port 22: Connection refused' >&2; exit 255")
        var states: [HostState] = []
        c.onState = { states.append($0) }
        c.start()
        defer { c.stop() }
        #expect(await eventually { states.filter { $0 == .connecting }.count >= 3 }, "\(states)")
        #expect(c.shown == .offline("ssh: connect to host box port 22: Connection refused") || c.shown == .connecting)
    }

    @Test func aServerOfAnotherVersionNeedsAnUpdate() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chc-\(UInt32.random(in: 0...UInt32.max))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = dir.appendingPathComponent("hello.bin")
        try (ServerWire.stdioMarker + ServerWire.json(["t": "hello", "id": "hello", "version": 99, "instance": "x"])).write(to: reply)
        let c = connection(via: "cat '\(reply.path)'; sleep 5")
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.shown == .needsUpdate(99) }, "\(c.shown)")
    }

    /// This Mac's own: one that lacks a feature takes no new sessions.
    @Test func onlyAServerWithEveryFeatureIsUsable() throws {
        let path = socketPath(), features = Mutex(RemoteHost.serverFeatures)
        let listener = UnixListener(path: path)
        try listener.start(queue: DispatchQueue(label: "fake-server"), nonBlocking: false) { fd in
            defer { close(fd) }
            var buffer = [UInt8](repeating: 0, count: 4096)
            guard read(fd, &buffer, buffer.count) > 0 else { return }
            _ = UnixSocket.write(ServerWire.json(["t": "hello", "id": 1, "version": ServerWire.version, "instance": "x", "build": 1,
                                                  "features": features.withLock { $0 }]), to: fd)
        }
        defer { listener.stop() }
        #expect(ServerLauncher.ensureRunning(binary: "/usr/bin/false", socket: path) == "x", "an old build with every feature")
        features.withLock { _ = $0.removeLast() }
        #expect(ServerLauncher.ensureRunning(binary: "/usr/bin/false", socket: path) == nil)
    }

    @Test func noHelloIsOffline() async throws {
        let c = connection(via: "sleep 5", delays: [10], helloTimeout: 0.2)
        c.start()
        defer { c.stop() }
        #expect(await eventually { c.shown == .offline("No answer from the host") }, "\(c.shown)")
    }

    /// A request on its way when the connection stops gets nil at once, not at its timeout.
    @Test func stoppingAnswersRequestsOnTheirWay() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chc-\(UInt32.random(in: 0...UInt32.max))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reply = dir.appendingPathComponent("hello.bin")
        try (ServerWire.stdioMarker + ServerWire.json(["t": "hello", "id": "hello", "version": ServerWire.version, "instance": "x",
                                                      "features": RemoteHost.serverFeatures])).write(to: reply)
        // Says hello, then never answers.
        let c = connection(via: "cat '\(reply.path)'; sleep 5")
        c.start()
        #expect(await eventually { connected(c) != nil })
        let asked = Date()
        let answer = await withCheckedContinuation { done in
            c.request(["t": "list"]) { done.resume(returning: $0) }
            c.stop()
        }
        #expect(answer == nil && Date().timeIntervalSince(asked) < 2)
    }

    @Test func stoppingEndsTheProcessAndPendingRequests() async throws {
        let socket = socketPath()
        defer { quit(socket) }
        let c = connection(via: try bridge(socket))
        c.start()
        #expect(await eventually { connected(c) != nil })
        c.stop()
        #expect(await eventually { c.shown == .stopped })
        #expect(await ask(c, ["t": "list"]) == nil)
    }
}
