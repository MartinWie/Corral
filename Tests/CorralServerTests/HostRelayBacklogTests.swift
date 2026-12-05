@testable import CorralCore
import Foundation
import Testing

/// A pane that doesn't read: its output is dropped for a snapshot, asked for once until the host answers.
struct HostRelayBacklogTests {
    @Test func aPaneFallingBehindAsksForOneSnapshotAtATime() throws {
        let queue = DispatchQueue(label: "relay-test")
        let path = NSTemporaryDirectory() + "rb-\(UInt32.random(in: 0...UInt32.max)).sock"
        let relay = HostRelay(path: path, queue: queue, name: "box", maxQueued: 64 << 10)
        let sent = Locked<[[String: Any]]>([])
        let next = Locked(0)
        relay.send = { data in
            var d = ServerWire.Decoder()
            for f in (try? d.feed(data)) ?? [] { if let m = ServerWire.parseJSON(f.payload) { sent.withLock { $0.append(m) } } }
        }
        relay.nextId = { next.withLock { $0 += 1; return $0 } }
        try relay.start()
        defer { queue.sync { relay.stop() } }
        queue.sync { relay.connected() }

        // A pane attaches and then never reads.
        let session = UUID()
        let fd = try #require(UnixSocket.connect(path))
        defer { close(fd) }
        #expect(UnixSocket.write(ServerWire.json(["t": "attach", "session": session.uuidString, "id": 1]), to: fd))
        func attaches() -> [[String: Any]] { sent.withLock { $0.filter { $0["t"] as? String == "attach" } } }
        let deadline = Date().addingTimeInterval(5)
        while attaches().isEmpty, Date() < deadline { usleep(10_000) }
        let first = try #require(attaches().first?["id"] as? Int)
        queue.sync { _ = relay.fromHost(ServerWire.Frame(kind: .json, payload: Data()), ["t": "attached", "id": first, "session": session.uuidString]) }

        // Megabytes of output: it falls behind many times, one snapshot is asked for.
        let chunk = ServerWire.output(session: session, seq: 1, bytes: Data(repeating: 0x61, count: 32 << 10))
        let payload = chunk.dropFirst(5)
        queue.sync { for _ in 0..<200 { _ = relay.fromHost(ServerWire.Frame(kind: .output, payload: Data(payload)), nil) } }
        let asked = attaches().dropFirst()
        #expect(asked.count == 1)
        // Answered: the next fall behind asks again.
        let again = try #require(asked.first?["id"] as? Int)
        queue.sync {
            // An error without the session (gone after a server restart) ends the wait too.
            _ = relay.fromHost(ServerWire.Frame(kind: .json, payload: Data()), ["t": "error", "id": again, "error": "no such session"])
            for _ in 0..<200 { _ = relay.fromHost(ServerWire.Frame(kind: .output, payload: Data(payload)), nil) }
        }
        #expect(attaches().count == 3)
    }
}
