import Foundation
import CorralCore

/// Admission, leases, socket operations and replies run on the server queue. Only a file's own
/// serial worker touches its handles (including unlink/close on release).
final class RemoteIOService {
    private struct Key: Hashable { let client: UUID, channel: UUID }
    private final class FileLane {
        let worker = DispatchQueue(label: "corral.remote-file")
        var source: FileHandle?
        var destination: RemoteIO.Destination?
        var finished = false

        func run(_ op: String, _ m: [String: Any], home: String) throws -> [String: Any] {
            guard !finished else { throw RemoteIO.Failure("Transfer ended") }
            switch op {
            case "get", "put":
                guard var path = m["path"] as? String, !path.isEmpty, !path.contains("\0"), path.utf8.count <= 4096 else {
                    throw RemoteIO.Failure("Invalid remote path")
                }
                if path == "~" { path = home }
                else if path.hasPrefix("~/") { path = home + "/" + path.dropFirst(2) }
                else if !path.hasPrefix("/") { path = home + "/" + path }
                if op == "get" { source = try RemoteIO.source(path) }
                else { destination = try RemoteIO.Destination(path, leaf: m["leaf"] as? String ?? "") }
            case "read":
                guard let source else { throw RemoteIO.Failure("Not a source") }
                let data = try source.read(upToCount: RemoteIO.chunk) ?? Data()
                return ["ok": true, "data": data.base64EncodedString()]
            case "write":
                guard let destination else { throw RemoteIO.Failure("Not a destination") }
                try destination.append(RemoteIO.payload(m["data"]))
            case "commit":
                guard let destination else { throw RemoteIO.Failure("Not a destination") }
                try destination.commit(); self.destination = nil; finished = true
            case "close": source = nil; destination = nil; finished = true
            default: throw RemoteIO.Failure("Invalid transfer operation")
            }
            return ["ok": true]
        }
    }
    private enum Endpoint { case file(FileLane), tcp(RemoteIO.Socket, Key), listener }
    private struct Stream { let endpoint: Endpoint; var expiry: TimeInterval }
    private struct Usage { var slots = 0, files = 0, jobs = 0, bytes = 0 }
    private let queue: DispatchQueue
    private let lease: TimeInterval
    private let beforeFileOperation: () -> Void
    private var streams: [Key: Stream] = [:]
    private var usage: [UUID: Usage] = [:]
    private var reaping = false
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    // A stalled mount must not consume every worker thread or every forward slot.
    static let clientFiles = 4, clientJobs = 16, clientBytes = 512 << 10
    init(queue: DispatchQueue, lease: TimeInterval = RemoteIO.lease, beforeFileOperation: @escaping () -> Void = {}) {
        self.queue = queue; self.lease = lease; self.beforeFileOperation = beforeFileOperation
    }

    func request(_ m: [String: Any], bytes: Int, client: UUID, home: String, reply: @escaping ([String: Any]) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            guard bytes <= 192 << 10, let op = m["op"] as? String,
                  let channel = (m["channel"] as? String).flatMap(UUID.init(uuidString:)) else {
                throw RemoteIO.Failure("Invalid transfer request")
            }
            let key = Key(client: client, channel: channel)
            if let stream = streams[key], stream.expiry <= now { remove(key) }
            let open = ["get", "put", "forward", "connect"].contains(op)
            let local = usage[client] ?? Usage()
            if open {
                guard streams[key] == nil, local.slots < RemoteIO.limit + 1,
                      usage.values.reduce(0, { $0 + $1.slots }) < 4 * RemoteIO.limit else { throw RemoteIO.Failure("Too many open transfers") }
            }
            var existing: FileLane?
            if case .file(let file) = streams[key]?.endpoint { existing = file }
            if existing != nil || op == "get" || op == "put" {
                guard (!open || (local.files < Self.clientFiles && usage.values.reduce(0, { $0 + $1.files }) < 4 * Self.clientFiles)),
                      local.jobs < Self.clientJobs, local.bytes + bytes <= Self.clientBytes,
                      usage.values.reduce(0, { $0 + $1.jobs }) < 4 * Self.clientJobs,
                      usage.values.reduce(bytes, { $0 + $1.bytes }) <= 4 * Self.clientBytes else {
                    throw RemoteIO.Failure("Transfer service busy")
                }
                let lane = existing ?? FileLane()
                if open {
                    insert(.file(lane), key)
                    usage[client]!.files += 1
                }
                usage[client]!.jobs += 1; usage[client]!.bytes += bytes
                streams[key]!.expiry = now + lease
                lane.worker.async {
                    let answer: [String: Any]
                    do {
                        guard self.queue.sync(execute: { self.live(key, lane) }) else { throw RemoteIO.Failure("Transfer expired or disconnected") }
                        self.beforeFileOperation()
                        answer = try lane.run(op, m, home: home)
                    } catch { lane.finished = true; answer = ["ok": false, "error": error.localizedDescription] }
                    let finished = lane.finished
                    self.queue.async {
                        self.usage[client]!.jobs -= 1; self.usage[client]!.bytes -= bytes
                        guard self.live(key, lane) else { return reply(["ok": false, "error": "Transfer expired or disconnected"]) }
                        if finished { self.remove(key) }
                        else { self.streams[key]!.expiry = self.now + self.lease }
                        reply(answer)
                    }
                }
                return
            }
            switch op {
            case "forward": insert(.listener, key)
            case "connect":
                guard let id = (m["parent"] as? String).flatMap(UUID.init(uuidString:)), let port = RemoteIO.port(m["port"] as? Int) else { throw RemoteIO.Failure("Invalid forward") }
                let parent = Key(client: client, channel: id)
                guard listenerAlive(parent) else { throw RemoteIO.Failure("Forward expired or disconnected") }
                insert(.tcp(try .loopback(port: port, listening: false), parent), key)
            case "close": remove(key)
            case "ping" where listenerAlive(key): streams[key]!.expiry = now + lease
            case "exchange":
                guard case .tcp(let socket, let parent) = streams[key]?.endpoint, listenerAlive(parent) else { throw RemoteIO.Failure("Forward expired or disconnected") }
                streams[key]!.expiry = now + lease
                do {
                    let data = try RemoteIO.payload(m["data"])
                    guard try socket.ready() else { return reply(["ok": true, "sent": 0]) }
                    let count = try RemoteIO.writeChunk(data, to: socket.fd, socket: true)
                    if data.isEmpty, m["fin"] as? Bool == true { socket.endWriting() }
                    var answer: [String: Any] = ["ok": true, "sent": count]
                    if m["receive"] as? Bool == true, let got = try RemoteIO.readChunk(socket.fd) { answer["data"] = got.base64EncodedString() }
                    return reply(answer)
                } catch { remove(key); throw error }
            default: throw RemoteIO.Failure("Invalid or expired transfer")
            }
            reply(["ok": true])
        } catch { reply(["ok": false, "error": error.localizedDescription]) }
    }

    private func listenerAlive(_ key: Key) -> Bool {
        guard let stream = streams[key], case .listener = stream.endpoint else { return false }
        return stream.expiry > now
    }
    private func live(_ key: Key, _ lane: FileLane) -> Bool {
        guard let stream = streams[key], case .file(let current) = stream.endpoint else { return false }
        return current === lane && stream.expiry > now
    }
    private func insert(_ endpoint: Endpoint, _ key: Key) {
        usage[key.client, default: Usage()].slots += 1
        streams[key] = Stream(endpoint: endpoint, expiry: now + lease)
        reapLater()
    }
    private func release(_ client: UUID) {
        usage[client]!.slots -= 1
        if usage[client]!.slots == 0 { usage[client] = nil }
    }
    private func remove(_ key: Key) {
        guard let stream = streams.removeValue(forKey: key) else { return }
        switch stream.endpoint {
        case .file(let lane):
            // Charge the slot until even a stalled close/unlink has finished.
            lane.worker.async {
                lane.source = nil; lane.destination = nil
                self.queue.async {
                    self.usage[key.client]!.files -= 1
                    self.release(key.client)
                }
            }
        case .listener:
            for (child, stream) in streams {
                if case .tcp(_, let parent) = stream.endpoint, parent == key { remove(child) }
            }
            release(key.client)
        case .tcp: release(key.client)
        }
    }
    func disconnected(_ client: UUID) {
        for key in streams.keys where key.client == client { remove(key) }
    }
    private func reapLater() {
        guard !reaping, !streams.isEmpty else { return }
        reaping = true
        queue.asyncAfter(deadline: .now() + min(5, lease)) { [weak self] in
            guard let self else { return }
            self.reaping = false
            for (key, stream) in self.streams where stream.expiry <= self.now { self.remove(key) }
            self.reapLater()
        }
    }
}
