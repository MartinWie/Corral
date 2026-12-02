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
        func host(_ instance: String, id: UUID = UUID()) throws -> RemoteHost {
            let file = url.appendingPathComponent("\(instance).bin")
            try (ServerWire.stdioMarker + ServerWire.json(["t": "hello", "id": "hello", "version": ServerWire.version, "instance": instance,
                                                          "features": Array(HostConnection.required)])).write(to: file)
            return RemoteHost(id: id, name: instance, target: instance, via: "cat '\(file.path)'; exec sleep 30")
        }
    }

    /// Long: with every suite running, other tests hold the main queue (where states arrive) for 30 s.
    func eventually(_ timeout: TimeInterval = 60, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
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

    @Test func relayPathsFitASocketAddress() throws {
        let m = HostManager(relayDir: URL(fileURLWithPath: "/Users/someone-with-a-long-name/Library/Application Support/Corral/hosts"))
        #expect(m.relayPath(UUID()).utf8.count < 104)
    }
}
