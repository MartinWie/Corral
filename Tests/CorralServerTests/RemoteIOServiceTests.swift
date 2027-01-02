@testable import CorralCore
@testable import CorralServer
import Foundation
import Testing

struct RemoteIOServiceTests {
    final class Peer {
        let queue = DispatchQueue(label: "test.remote-io")
        let service: RemoteIOService
        let owner = UUID(), channel = UUID()
        init(lease: TimeInterval = 30, before: @escaping () -> Void = {}) {
            service = RemoteIOService(queue: queue, lease: lease, beforeFileOperation: before)
        }
        func submit(_ op: String, _ fields: [String: Any] = [:], who: UUID? = nil, id: UUID? = nil,
                    reply: @escaping ([String: Any]) -> Void) {
            var m = fields
            m["op"] = op; m["channel"] = (id ?? channel).uuidString
            let bytes = try! JSONSerialization.data(withJSONObject: m).count
            queue.sync { service.request(m, bytes: bytes, client: who ?? owner, home: "/", reply: reply) }
        }
        func call(_ op: String, _ fields: [String: Any] = [:], who: UUID? = nil, id: UUID? = nil) -> Bool {
            let done = DispatchSemaphore(value: 0)
            var ok = false
            submit(op, fields, who: who, id: id) { ok = $0["ok"] as? Bool == true; done.signal() }
            return done.wait(timeout: .now() + 2) == .success && ok
        }
    }

    @Test func ownershipLeaseAndDisconnect() throws {
        let p = Peer(lease: 0.2), other = UUID(), child = UUID()
        let listener = try RemoteIO.Socket.loopback(port: 0, listening: true)
        let fields: [String: Any] = ["parent": p.channel.uuidString, "port": Int(listener.localPort)]
        #expect(p.call("forward"))
        #expect(!p.call("connect", fields, who: other, id: child))
        #expect(p.call("connect", fields, id: child))
        #expect(p.call("forward", who: other)) // Identical UUIDs on separate transports.
        p.queue.sync { p.service.disconnected(p.owner) }
        #expect(!p.call("exchange", ["data": ""], id: child))
        #expect(!p.call("ping")); #expect(p.call("ping", who: other))
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!p.call("ping", who: other))
    }

    @Test func saturatedFileLaneDoesNotDelayWireControlOrAnotherClient() throws {
        // Docker's source bind mount need not support Unix sockets.
        let s = SessionServer(path: "/tmp/corral-remote-\(UUID()).sock")
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let first = DispatchSemaphore(value: 0)
        first.signal()
        s.remoteIO = RemoteIOService(queue: s.queue) {
            if first.wait(timeout: .now()) == .success {
                entered.signal(); _ = gate.wait(timeout: .now() + 10)
            }
        }
        try s.start(); defer { gate.signal(); s.stop() }
        let a = try TestClient(path: s.path), b = try TestClient(path: s.path)
        let channel = UUID().uuidString
        for c in [a, b] { _ = c.waitReply(c.request(["t": "subscribe"])) }
        let open = ["t": RemoteIO.feature, "op": "get", "channel": channel, "path": #filePath]
        a.request(open)
        try #require(entered.wait(timeout: .now() + 10) == .success)
        let reads = (0..<32).map { _ in a.request(["t": RemoteIO.feature, "op": "read", "channel": channel]) }
        let start = ProcessInfo.processInfo.systemUptime
        try #require(a.waitReply(a.request(["t": "list"]))?["t"] as? String == "list")
        #expect(reads.filter { a.reply($0)?["error"] as? String == "Transfer service busy" }.count == 33 - RemoteIOService.clientJobs)
        #expect(b.waitReply(b.request(open))?["ok"] as? Bool == true)
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)
    }

    @Test func orderedUpload() throws {
        let p = Peer(), done = DispatchGroup()
        let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".upload-\(UUID())")
        defer { try? FileManager.default.removeItem(at: path) }
        func submit(_ op: String, _ fields: [String: Any]) {
            done.enter(); p.submit(op, fields) { answer in #expect(answer["ok"] as? Bool == true); done.leave() }
        }
        submit("put", ["path": path.path, "leaf": "test"])
        #expect(!p.call("commit", who: UUID()))
        for byte in UInt8(1)...8 { submit("write", ["data": Data([byte]).base64EncodedString()]) }
        submit("commit", [:])
        try #require(done.wait(timeout: .now() + 3) == .success)
        #expect(try Data(contentsOf: path) == Data(UInt8(1)...8))
    }

    @Test func globalByteBudgetSurvivesDisconnectChurn() throws {
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0), done = DispatchGroup()
        let p = Peer { entered.signal(); _ = gate.wait(timeout: .now() + 5) }
        let data = Data(repeating: 1, count: RemoteIO.chunk).base64EncodedString()
        var busy = 0
        func submit(_ op: String, _ fields: [String: Any], who: UUID) {
            done.enter()
            p.submit(op, fields, who: who) { answer in
                if answer["error"] as? String == "Transfer service busy" { busy += 1 }
                done.leave()
            }
        }
        for _ in 0..<6 {
            let owner = UUID()
            submit("get", ["path": #filePath], who: owner)
            try #require(entered.wait(timeout: .now() + 10) == .success)
            for _ in 0..<5 { submit("read", ["padding": data], who: owner) }
            p.queue.sync { p.service.disconnected(owner) }
        }
        // Disconnected but blocked work still occupies the global 2 MiB budget, including
        // unrecognized fields. 24 base64 chunks alone exceed it, before envelope overhead.
        #expect(p.queue.sync { busy } == 7)
        for _ in 0..<6 { gate.signal() }
        #expect(done.wait(timeout: .now() + 2) == .success)
    }

    @Test func backpressureLeavesForwardResponsive() throws {
        let entered = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let p = Peer { entered.signal(); _ = gate.wait(timeout: .now() + 10) }
        let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".cancel-\(UUID())")
        let done = DispatchGroup(), listener = UUID()
        defer {
            p.queue.sync { p.service.disconnected(p.owner) }
            gate.signal(); _ = done.wait(timeout: .now() + 2)
            try? FileManager.default.removeItem(at: path)
        }
        #expect(p.call("forward", id: listener))
        done.enter(); p.submit("put", ["path": path.path, "leaf": "test"]) { _ in done.leave() }
        try #require(entered.wait(timeout: .now() + 10) == .success)
        let data = Data(repeating: 1, count: RemoteIO.chunk).base64EncodedString()
        var busy = 0
        for _ in 0..<80 {
            done.enter(); p.submit("write", ["data": data]) { answer in
                if answer["error"] as? String == "Transfer service busy" { busy += 1 }; done.leave()
            }
        }
        // Byte budget must bind well before the job budget; rejection isn't queued behind I/O.
        #expect(p.queue.sync { busy } == 75)
        let start = ProcessInfo.processInfo.systemUptime
        for _ in 0..<100 { #expect(p.call("ping", id: listener)) }
        let target = try RemoteIO.Socket.loopback(port: 0, listening: true), child = UUID()
        try #require(p.call("connect", ["port": Int(target.localPort), "parent": listener.uuidString], id: child))
        var accepted: RemoteIO.Socket?
        while accepted == nil, ProcessInfo.processInfo.systemUptime - start < 1 {
            accepted = try target.accepted()
            if accepted == nil { Thread.sleep(forTimeInterval: 0.001) }
        }
        let peer = try #require(accepted)
        let marker = Data("forward still writable".utf8)
        try #require(p.call("exchange", ["data": marker.base64EncodedString()], id: child))
        var received = Data()
        while received.count < marker.count, ProcessInfo.processInfo.systemUptime - start < 1 {
            if let chunk = try RemoteIO.readChunk(peer.fd) { received.append(chunk); if chunk.isEmpty { break } }
            else { Thread.sleep(forTimeInterval: 0.001) }
        }
        #expect(received == marker)
        #expect(ProcessInfo.processInfo.systemUptime - start < 1)
        done.enter(); p.submit("commit") { answer in #expect(answer["ok"] as? Bool == false); done.leave() }
        p.queue.sync { p.service.disconnected(p.owner) }; gate.signal()
        #expect(done.wait(timeout: .now() + 2) == .success)
        #expect(!FileManager.default.fileExists(atPath: path.path))
    }
}
