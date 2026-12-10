import Foundation
import Synchronization
#if os(Linux)
import Glibc
#else
import Darwin
#endif

// SIGINT, SIGHUP (tab closed) and SIGTERM must unwind the CLI's file/channel scopes, not terminate inside a chunk.
private enum TransferInterrupt {
    static let interrupted = Atomic(false)
    private static let lock = NSLock()
    private static var users = 0
    private static let signals = [SIGINT, SIGHUP, SIGTERM]
    private static var previous: [Int32: sigaction] = [:]

    static func begin() {
        lock.withLock {
            if users == 0 {
                interrupted.store(false, ordering: .relaxed)
                var action = sigaction()
                #if os(Linux)
                action.__sigaction_handler.sa_handler = { _ in TransferInterrupt.interrupted.store(true, ordering: .relaxed) }
                #else
                action.__sigaction_u.__sa_handler = { _ in TransferInterrupt.interrupted.store(true, ordering: .relaxed) }
                #endif
                sigemptyset(&action.sa_mask)
                for s in signals {
                    // An ignored one stays ignored (nohup).
                    var old = sigaction()
                    sigaction(s, nil, &old)
                    #if os(Linux)
                    let ignored = unsafeBitCast(old.__sigaction_handler.sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
                    #else
                    let ignored = unsafeBitCast(old.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self)
                    #endif
                    if ignored { continue }
                    sigaction(s, &action, nil)
                    previous[s] = old
                }
            }
            users += 1
        }
    }

    static func end() {
        lock.withLock {
            users -= 1
            if users == 0 {
                for (s, var old) in previous { sigaction(s, &old, nil) }
                previous.removeAll()
            }
        }
    }

    static func check() throws {
        if interrupted.load(ordering: .relaxed) { throw CancellationError() }
    }
}

extension CorralCLI {
    static func remoteIO(_ command: String, args: [String], io: IO,
                         heartbeatInterval: TimeInterval = RemoteIO.lease / 3) -> Int32 {
        guard io.unreachable == nil else {
            io.err("corral: \(command) works on the Mac, not on a server.")
            return 1
        }
        TransferInterrupt.begin()
        defer { TransferInterrupt.end() }
        do {
            switch command {
            case "cp": try copy(RemoteCopy(args), io: io)
            default:
                let rule = try ForwardRule(args)
                try forward(rule, io: io, heartbeatInterval: heartbeatInterval)
            }
            return 0
        } catch where TransferInterrupt.interrupted.load(ordering: .relaxed) {
            return 130
        } catch let error as UsageError {
            io.err("corral: \(error.message)")
            return 2
        } catch {
            io.err("corral: \(error.localizedDescription)")
            return 1
        }
    }

    struct RemoteCopy {
        let host: String, local: String, remote: String
        let upload: Bool

        init(_ args: [String]) throws {
            func endpoint(_ text: String) -> (String, String)? {
                guard let colon = text.firstIndex(of: ":"), colon != text.startIndex,
                      !text[..<colon].contains("/") else { return nil }
                return (String(text[..<colon]), String(text[text.index(after: colon)...]))
            }
            let args = args.first == "--" ? Array(args.dropFirst()) : args
            guard args.count == 2, args.allSatisfy({ !$0.isEmpty }) else {
                throw UsageError("Usage: corral cp [--] SOURCE DESTINATION (exactly one is SERVER:PATH)")
            }
            switch (endpoint(args[0]), endpoint(args[1])) {
            case (.some(let endpoint), nil): (host, remote) = endpoint; local = args[1]; upload = false
            case (nil, .some(let endpoint)): (host, remote) = endpoint; local = args[0]; upload = true
            default: throw UsageError("Exactly one path must be SERVER:PATH. Use ./ for a local name containing a colon.")
            }
            guard !remote.isEmpty else { throw UsageError("A remote path is required") }
        }
    }

    struct ForwardRule {
        let host: String
        let remote: UInt16
        let local: UInt16

        init(_ args: [String]) throws {
            let ports = args.last?.split(separator: ":", omittingEmptySubsequences: false) ?? []
            guard args.count == 2, !args[0].isEmpty, (1...2).contains(ports.count),
                  let remote = RemoteIO.port(Int(ports[0])), let local = RemoteIO.port(Int(ports.last!)) else {
                throw UsageError("Usage: corral forward SERVER REMOTE_PORT[:LOCAL_PORT] (ports 1–65535)")
            }
            host = args[0]
            self.remote = remote
            self.local = local
        }
    }

    private static func exchange(_ host: String, _ op: String, _ channel: UUID? = nil,
                                 fields: [String: Any] = [:], io: IO, start: Bool = false) throws -> [String: Any] {
        var request: [String: Any] = ["host": host, "cmd": RemoteIO.feature, "op": op]
        if let channel { request["channel"] = channel.uuidString }
        request.merge(fields) { old, _ in old }
        let answer: [String: Any]
        if start {
            guard let result = ask(request, timeout: 10, io: io) else { throw RemoteIO.Failure("Cannot reach Corral for \(op)") }
            answer = result
        } else {
            switch io.request(request, 10) {
            case .success(let result): answer = result
            case .failure: throw RemoteIO.Failure("Lost the connection to Corral")
            }
        }
        guard answer["ok"] as? Bool == true else { throw RemoteIO.Failure(answer["error"] as? String ?? "Transfer failed") }
        return answer
    }

    private static func copy(_ spec: RemoteCopy, io: IO) throws {
        let expanded = (spec.local as NSString).expandingTildeInPath
        let local = expanded.hasPrefix("/") ? expanded : io.cwd + "/" + expanded
        let id = UUID()
        let source = try spec.upload ? RemoteIO.source(local) : nil
        let leaf = ((spec.upload ? local : spec.remote) as NSString).lastPathComponent
        let destination = try spec.upload ? nil : RemoteIO.Destination(local, leaf: leaf)
        try TransferInterrupt.check()
        defer { _ = try? exchange(spec.host, "close", id, io: io) }
        _ = try exchange(spec.host, spec.upload ? "put" : "get", id,
                         fields: ["path": spec.remote, "leaf": leaf], io: io, start: true)
        func transferChunk() throws -> Bool {
            try TransferInterrupt.check()
            if let source {
                guard let chunk = try source.read(upToCount: RemoteIO.chunk), !chunk.isEmpty else { return false }
                _ = try exchange(spec.host, "write", id, fields: ["data": chunk.base64EncodedString()], io: io)
            } else if let destination {
                let chunk = try RemoteIO.payload(exchange(spec.host, "read", id, io: io)["data"])
                guard !chunk.isEmpty else { return false }
                try destination.append(chunk)
            }
            return true
        }
        while try autoreleasepool(invoking: transferChunk) {}
        try TransferInterrupt.check()
        if let destination { try destination.commit() }
        else { _ = try exchange(spec.host, "commit", id, io: io) }
    }

    private final class ForwardWorkers {
        private let group = DispatchGroup()
        private let lock = NSCondition()
        private var stopped = false, active = 0
        var running: Bool { lock.withLock { !stopped } }
        // Only the listener admits clients; workers can only free a slot.
        var hasSlot: Bool { lock.withLock { active < RemoteIO.limit } }
        func waitForSlot(until deadline: Date) {
            lock.withLock {
                while active >= RemoteIO.limit && lock.wait(until: deadline) {}
            }
        }
        func start(_ body: @escaping @Sendable () -> Void) {
            lock.withLock { active += 1 }
            group.enter()
            Thread.detachNewThread {
                body()
                self.lock.withLock { self.active -= 1; self.lock.signal() }
                self.group.leave()
            }
        }
        func stop() {
            lock.withLock { stopped = true }
            group.wait()
        }
    }

    private static func relay(_ socket: RemoteIO.Socket, parent: UUID, rule: ForwardRule,
                              workers: ForwardWorkers, io: IO) throws {
        let id = UUID()
        // A lost connect reply can still leave a channel on the server.
        defer { _ = try? exchange(rule.host, "close", id, io: io) }
        _ = try exchange(rule.host, "connect", id, fields: ["port": Int(rule.remote), "parent": parent.uuidString], io: io)
        var outgoing = Data(), incoming = Data()
        var localEnded = false, remoteEnded = false
        var delay: Int32 = 16
        func pump() throws -> Bool {
            if outgoing.isEmpty, !localEnded, let data = try RemoteIO.readChunk(socket.fd) {
                localEnded = data.isEmpty
                outgoing = data
            }
            var progress = false
            if !incoming.isEmpty {
                let n = try RemoteIO.writeChunk(incoming, to: socket.fd, socket: true)
                incoming.removeFirst(n)
                progress = n > 0
            }
            let receive = incoming.isEmpty && !remoteEnded
            let answer = try exchange(rule.host, "exchange", id,
                fields: ["data": outgoing.base64EncodedString(), "fin": localEnded, "receive": receive], io: io)
            guard let sent = answer["sent"] as? Int, (0...outgoing.count).contains(sent) else {
                throw RemoteIO.Failure("Invalid forward response")
            }
            outgoing.removeFirst(sent)
            progress = progress || sent > 0
            if receive, let data = answer["data"] {
                incoming = try RemoteIO.payload(data)
                remoteEnded = incoming.isEmpty
                if remoteEnded { socket.endWriting() }
                progress = true
            }
            if localEnded && remoteEnded && incoming.isEmpty && outgoing.isEmpty { return false }
            if progress { delay = 16 }
            else {
                // Remote output is pull-only. Back off empty probes, but wake on local input.
                if outgoing.isEmpty && !localEnded { try socket.waitReadable(milliseconds: delay) }
                else { io.sleep(Double(delay) / 1000) }
                delay = min(1000, delay * 2)
            }
            return true
        }
        while workers.running {
            if try !autoreleasepool(invoking: pump) { break }
        }
    }

    private static func forward(_ rule: ForwardRule, io: IO, heartbeatInterval: TimeInterval) throws {
        let parent = UUID()
        defer { _ = try? exchange(rule.host, "close", parent, io: io) }
        _ = try exchange(rule.host, "forward", parent, io: io, start: true)
        let listener = try RemoteIO.Socket.loopback(port: rule.local, listening: true)
        io.out("127.0.0.1:\(rule.local) → \(rule.host):127.0.0.1:\(rule.remote) (accessible to other users on this Mac; Ctrl-C to stop)")
        let workers = ForwardWorkers()
        defer { workers.stop() }
        var heartbeat = ProcessInfo.processInfo.systemUptime
        while true {
            try TransferInterrupt.check()
            let now = ProcessInfo.processInfo.systemUptime
            if now - heartbeat >= heartbeatInterval {
                try autoreleasepool { _ = try exchange(rule.host, "ping", parent, io: io) }
                heartbeat = now
            }
            if workers.hasSlot, let socket = try listener.accepted() {
                workers.start {
                    do { try relay(socket, parent: parent, rule: rule, workers: workers, io: io) }
                    catch { io.err("corral: \(error.localizedDescription)") }
                }
                continue
            }
            // SIGINT may land on a worker rather than interrupt the listener's wait.
            let remaining = min(1, max(0, heartbeat + heartbeatInterval - ProcessInfo.processInfo.systemUptime))
            if workers.hasSlot { try listener.waitReadable(milliseconds: Int32(remaining * 1000) + 1) }
            else { workers.waitForSlot(until: Date(timeIntervalSinceNow: remaining)) }
        }
    }
}
