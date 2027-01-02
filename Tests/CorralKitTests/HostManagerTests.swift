import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// Connections follow the saved hosts; hosts here answer from a canned hello instead of ssh.
@MainActor
@Suite(.serialized)
struct HostManagerTests {
    final class Dir {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hm-\(UInt32.random(in: 0...UInt32.max))")
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }

        /// A host whose "server" says hello as `instance`, then waits.
        func host(_ instance: String, id: UUID = UUID(), agents: [String]? = nil, features: [String] = RemoteHost.serverFeatures) throws -> RemoteHost {
            let file = url.appendingPathComponent("\(instance).bin")
            var hello: [String: Any] = ["t": "hello", "id": "hello", "version": ServerWire.version, "instance": instance,
                                        "features": features]
            if let agents { hello["agents"] = agents }
            try (ServerWire.stdioMarker + ServerWire.json(hello)).write(to: file)
            return RemoteHost(id: id, name: instance, target: instance, via: "cat '\(file.path)'; exec sleep 30")
        }
    }


    func instance(_ m: HostManager, _ id: UUID) -> String? {
        if case .connected(let info) = m.state(id) { return info.instance }
        return nil
    }

    @Test func connectionsFollowTheSavedHosts() async throws {
        let dir = try Dir()
        let m = HostManager(relayDir: dir.url.appendingPathComponent("hosts"), environment: { ProcessInfo.processInfo.environment })
        defer { m.stopAll() }
        var changes: [String] = []
        m.onState = { _, s in changes.append("\(s)") }
        let a = try dir.host("first")
        m.sync([a])
        #expect(await eventually { instance(m, a.id) == "first" })
        #expect(!changes.isEmpty)
        #expect(FileManager.default.fileExists(atPath: m.relayPath(a.id)))

        // A new address: the old connection lets go of the relay socket, then the new one takes it.
        let moved = try dir.host("second", id: a.id)
        m.sync([moved])
        #expect(await eventually { instance(m, a.id) == "second" }, "\(m.state(a.id)) \(changes) connections \(m.connections.count) stopping \(m.stopping.count)")
        #expect(FileManager.default.fileExists(atPath: m.relayPath(a.id)))

        // Removed and added again at once: the new connection waits for the old one's socket.
        m.sync([])
        m.sync([moved])
        #expect(m.connections.isEmpty && m.stopping == [a.id])
        #expect(await eventually { instance(m, a.id) == "second" && UnixSocket.answers(m.relayPath(a.id)) })

        m.stopAll()
        #expect(m.connections.isEmpty)
        #expect(await eventually { !FileManager.default.fileExists(atPath: m.relayPath(a.id)) })
    }

    /// New-session items offer an agent a server has, also while it's offline, and anything on one never reached.
    @Test func agentsFollowTheLastHello() async throws {
        let dir = try Dir()
        let m = HostManager(relayDir: dir.url.appendingPathComponent("hosts"), environment: { ProcessInfo.processInfo.environment })
        defer { m.stopAll() }
        let a = try dir.host("box", agents: ["pi"])
        #expect(m.mayRun(.codex, on: a.id))
        m.sync([a])
        #expect(await eventually { instance(m, a.id) == "box" })
        #expect(m.mayRun(.pi, on: a.id) && m.mayRun(.shell, on: a.id) && !m.mayRun(.codex, on: a.id))
        m.sync([RemoteHost(id: a.id, name: "box", target: "gone", via: "exit 1")])
        #expect(await eventually { if case .connected = m.state(a.id) { false } else { m.connections[a.id] != nil } })
        #expect(m.mayRun(.pi, on: a.id) && !m.mayRun(.codex, on: a.id))
        m.sync([])
        #expect(m.mayRun(.codex, on: a.id))
    }

    @Test func relayPathsFitASocketAddress() throws {
        let m = HostManager(relayDir: URL(fileURLWithPath: "/Users/someone-with-a-long-name/Library/Application Support/Corral/hosts"))
        #expect(m.relayPath(UUID()).utf8.count < 104)
    }
}
