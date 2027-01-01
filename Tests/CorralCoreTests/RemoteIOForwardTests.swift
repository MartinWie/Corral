import Foundation
import Testing
@testable import CorralCore

struct RemoteIOForwardTests {
    private final class Peer {
        let listening = DispatchSemaphore(value: 0), stalled = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0), ping = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0), replacement = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var active: Set<String> = [], blocked: Set<String> = []
        var probes = 0, accepted = 0, parent = "", ordered = false
        let port: UInt16, stallCount: Int

        init(stallCount: Int) throws {
            port = try RemoteIO.Socket.loopback(port: 0, listening: true).localPort
            self.stallCount = stallCount
        }

        func start() throws {
            var io = CorralCLI.IO()
            io.out = { _ in self.listening.signal() }; io.err = { _ in }
            io.request = { m, _ in
                let id = m["channel"] as! String
                switch m["op"] as? String {
                case "forward": self.lock.withLock { self.parent = id }
                case "connect": self.lock.withLock {
                    self.active.insert(id)
                    if self.accepted < self.stallCount { self.blocked.insert(id) }
                    self.accepted += 1
                    if self.accepted > RemoteIO.limit { self.replacement.signal() }
                }
                case "exchange":
                    self.lock.withLock { self.probes += 1 }
                    if self.lock.withLock({ self.blocked.remove(id) != nil }) {
                        self.stalled.signal()
                        #expect(self.release.wait(timeout: .now() + 8) == .success)
                        return .failure(.noAnswer)
                    }
                    let data = try! RemoteIO.payload(m["data"])
                    var reply: [String: Any] = ["ok": true, "sent": data.count]
                    if !data.isEmpty { reply["data"] = data.base64EncodedString() }
                    return .success(reply)
                case "close": self.lock.withLock {
                    if self.parent == id { self.ordered = self.active.isEmpty }
                    else { self.active.remove(id) }
                }
                case "ping": self.ping.signal(); return .failure(.noAnswer)
                default: Issue.record("Unexpected request")
                }
                return .success(["ok": true])
            }
            let transport = io
            Thread.detachNewThread {
                #expect(CorralCLI.remoteIO("forward", args: ["Box", "80:\(self.port)"], io: transport, heartbeatInterval: 2) == 1)
                self.done.signal()
            }
            try #require(listening.wait(timeout: .now() + 10) == .success)
        }

        func finish() {
            #expect(ping.wait(timeout: .now() + 4) == .success, "Heartbeat must run while exchanges are blocked")
            for _ in 0..<stallCount { release.signal() }
            #expect(done.wait(timeout: .now() + 10) == .success)
            #expect(lock.withLock { ordered }, "All child channels must close before the parent")
        }
    }

    @Test func fastRoundTripWhileAnotherExchangeIsStalled() throws {
        let peer = try Peer(stallCount: 1)
        try peer.start()
        defer { peer.finish() }
        let slow = try RemoteIO.Socket.loopback(port: peer.port, listening: false)
        defer { withExtendedLifetime(slow) {} }
        try #require(peer.stalled.wait(timeout: .now() + 10) == .success)
        let start = ProcessInfo.processInfo.systemUptime
        let fast = try RemoteIO.Socket.loopback(port: peer.port, listening: false)
        let message = Data("interactive request".utf8)
        while try !fast.ready(), ProcessInfo.processInfo.systemUptime - start < 1 { Thread.sleep(forTimeInterval: 0.002) }
        #expect(try RemoteIO.writeChunk(message, to: fast.fd, socket: true) == message.count)
        var reply = Data()
        while reply.count < message.count && ProcessInfo.processInfo.systemUptime - start < 1 {
            if let data = try RemoteIO.readChunk(fast.fd) { reply.append(data) }
            Thread.sleep(forTimeInterval: 0.002)
        }
        #expect(reply == message, "Fast client must not wait for the slow exchange")
    }

    @Test func idleForwardBoundsEmptyExchangesAndWakesForLocalInput() throws {
        let peer = try Peer(stallCount: 0)
        try peer.start()
        defer { peer.finish() }
        let socket = try RemoteIO.Socket.loopback(port: peer.port, listening: false)
        Thread.sleep(forTimeInterval: 1.2)
        let probes = peer.lock.withLock { peer.probes }
        #expect((1...9).contains(probes), "Idle exchanges in 1.2s: \(probes)")
        let byte = Data([42])
        #expect(try RemoteIO.writeChunk(byte, to: socket.fd, socket: true) == 1)
        try socket.waitReadable(milliseconds: 400)
        #expect(try RemoteIO.readChunk(socket.fd) == byte)
    }

    @Test func fullForwardKeepsHeartbeatAndBoundsChannels() throws {
        let peer = try Peer(stallCount: RemoteIO.limit)
        try peer.start()
        var sockets: [RemoteIO.Socket] = []
        defer { withExtendedLifetime(sockets) { peer.finish() } }
        for _ in 0..<RemoteIO.limit { sockets.append(try .loopback(port: peer.port, listening: false)) }
        for _ in 0..<RemoteIO.limit { try #require(peer.stalled.wait(timeout: .now() + 10) == .success) }
        sockets.append(try .loopback(port: peer.port, listening: false))
        Thread.sleep(forTimeInterval: 0.1)
        #expect(peer.lock.withLock { peer.accepted == RemoteIO.limit })
        peer.release.signal()
        #expect(peer.replacement.wait(timeout: .now() + 5) == .success, "Failed exchange must free a slot for the backlog")
    }
}
