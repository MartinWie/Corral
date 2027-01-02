import Foundation
import Synchronization

/// The app's side of the session server for quick requests (list, close, foreground): one short
/// connection per request over the local socket. Terminal panes talk to it through the attach client.
public enum ServerClient {
    /// `message` with an id; the reply with that id, or nil (no server, no answer within `timeout`).
    public static func request(_ message: [String: Any], path: String, timeout: TimeInterval = 1) -> [String: Any]? {
        guard let fd = UnixSocket.connect(path) else { return nil }
        defer { close(fd) }
        var tv = timeval(tv_sec: Int(timeout), tv_usec: .init((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var m = message
        m["id"] = 1
        let frame = ServerWire.json(m)
        let sent = frame.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard sent == frame.count else { return nil }
        var decoder = ServerWire.Decoder()
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0, let frames = try? decoder.feed(Data(buffer[0..<n])) else { return nil }
            for f in frames where f.kind == .json {
                if let reply = ServerWire.parseJSON(f.payload), reply["id"] as? Int == 1 { return reply }
            }
        }
        return nil
    }
}

/// Starts the session server when none answers: detached (own session, stdio on /dev/null), so it
/// outlives the app; it quits by itself once it has nothing to do.
public enum ServerLauncher {
    private static let reapers = Mutex<[pid_t: ExitWatch]>([:])

    /// The instance of the server answering at `socket` (started now if none does); nil when none
    /// answers after `wait`, or the one there speaks another wire version or lacks a feature (an update left it running).
    @discardableResult
    public static func ensureRunning(binary: String, socket: String, wait: TimeInterval = 3) -> String? {
        if UnixSocket.answers(socket) { return usable(socket) }
        guard let pid = try? Spawn.run(binary, ["--socket", socket], env: ProcessInfo.processInfo.environment, newSession: true)
        else { return nil }
        // Reaped if it ends while the app runs (no zombie); after the app quits launchd adopts it.
        // Stored under the lock it's armed in: an early exit can't clear it before it's there.
        reapers.withLock {
            $0[pid] = ExitWatch(pid: pid, queue: .global(qos: .utility)) {
                var status: Int32 = 0
                waitpid(pid, &status, 0)   // gone, but maybe not ready to be reaped yet
                reapers.withLock { $0[pid]?.cancel(); $0[pid] = nil }
            }
        }
        let deadline = Date().addingTimeInterval(wait)
        while Date() < deadline {
            if UnixSocket.answers(socket) { return usable(socket) }
            usleep(20_000)
        }
        return nil
    }

    private static func usable(_ socket: String) -> String? {
        guard let hello = ServerClient.request(["t": "hello", "version": ServerWire.version], path: socket),
              hello["version"] as? Int == ServerWire.version, RemoteHost.serves(hello) else { return nil }
        return hello["instance"] as? String
    }
}

/// The app's standing connection to the session server: the hook events of the sessions it runs,
/// first those it held while no app was connected (`held`).
public final class ServerSubscription: @unchecked Sendable {
    /// The server run this is connected to (`hello`).
    public private(set) var instance = ""
    /// New sessions may start in it (`RemoteHost.serves`).
    public private(set) var serves = false
    private let fd: Int32
    private let queue = DispatchQueue(label: "corral.server-subscription")
    private var source: DispatchSourceRead?
    private var decoder = ServerWire.Decoder()
    private let open = Mutex(true)
    /// Hooks read, not yet handed over (main drains it; `unsubscribe` drains it inline).
    private let inbox = Mutex<[(HookWire.Message, Bool)]>([])
    private let unsubscribed = Mutex<DispatchSemaphore?>(nil)
    private let handler: (HookWire.Message, Bool) -> Void
    /// The connection ended (the server went, or dropped it); main queue.
    public var onClose: (() -> Void)?
    /// Anything else the server pushes (a phone's request, `phone`); main queue.
    public var onPush: (([String: Any]) -> Void)?

    public var isOpen: Bool { open.withLock { $0 } }

    /// Nil when no server answers at `path` within `timeout`. `handler` gets each hook and whether the
    /// server held it while no app was connected, on the main queue.
    public init?(path: String, timeout: TimeInterval = 1, handler: @escaping (HookWire.Message, Bool) -> Void) {
        guard let fd = UnixSocket.connect(path) else { return nil }
        self.fd = fd
        self.handler = handler
        let hello = ServerWire.json(["t": "hello", "id": 1, "version": ServerWire.version, "client": "app"])
            + ServerWire.json(["t": "subscribe", "id": 2])
        var tv = timeval(tv_sec: Int(timeout), tv_usec: .init((timeout - floor(timeout)) * 1_000_000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        // The handshake, blocking: the instance, then "subscribed" (held hooks may come in the same read).
        var instance: String?, subscribed = false
        var buffer = [UInt8](repeating: 0, count: 65536)
        if UnixSocket.write(hello, to: fd) {
            while !subscribed {
                let n = read(fd, &buffer, buffer.count)
                guard n > 0, let frames = try? decoder.feed(Data(buffer[0..<n])) else { break }
                for m in frames.compactMap({ $0.kind == .json ? ServerWire.parseJSON($0.payload) : nil }) {
                    if m["id"] as? Int == 1 {
                        instance = m["instance"] as? String
                        serves = RemoteHost.serves(m)
                    }
                    if m["id"] as? Int == 2, m["t"] as? String == "subscribed" { subscribed = true }
                    take(m)
                }
            }
        }
        guard subscribed, let instance else {
            Sys.close(fd)
            return nil
        }
        self.instance = instance
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let socket = fd
        src.setEventHandler { [weak self] in self?.readAvailable() }
        src.setCancelHandler { Sys.close(socket) }
        source = src
        src.resume()
        deliverLater()
    }

    deinit { source?.cancel() }

    public func close() {
        queue.async { [weak self] in self?.finish() }
    }

    /// An answer to the server (`phoneReply`), written in full on `queue`: the socket is non-blocking, so a
    /// full buffer waits (up to 2 s per stall). A frame cut short would garble the stream: the subscription
    /// ends instead (and reconnects).
    public func send(_ message: [String: Any]) {
        let frame = ServerWire.json(message)
        queue.async { [weak self] in
            guard let self, self.isOpen else { return }
            let whole = frame.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = Sys.write(self.fd, raw.baseAddress! + off, raw.count - off)
                    if n > 0 { off += n; continue }
                    guard n < 0, errno == EAGAIN || errno == EINTR else { return false }
                    var p = pollfd(fd: self.fd, events: Int16(POLLOUT), revents: 0)
                    guard poll(&p, 1, 2000) > 0 else { return false }
                }
                return true
            }
            if !whole { self.finish() }
        }
    }

    /// Back to holding: the server keeps hooks for the next app from now on. Waits (up to `timeout`)
    /// for it to confirm, then hands every hook that came before to the handler here (Corral quitting
    /// saves what they changed).
    public func unsubscribe(timeout: TimeInterval = 1) {
        if isOpen {
            let confirmed = DispatchSemaphore(value: 0)
            unsubscribed.withLock { $0 = confirmed }
            // On `queue`, so it can't land inside a `send`.
            if queue.sync(execute: { UnixSocket.write(ServerWire.json(["t": "unsubscribe", "id": 3]), to: fd) }) {
                _ = confirmed.wait(timeout: .now() + timeout)
            }
            queue.sync { finish() }
        }
        deliver()
    }

    /// Hands what was read to the handler (main queue).
    public func deliver() {
        let messages = inbox.withLock { inbox -> [(HookWire.Message, Bool)] in
            defer { inbox = [] }
            return inbox
        }
        for (m, held) in messages { handler(m, held) }
    }

    private func deliverLater() {
        if !inbox.withLock({ $0.isEmpty }) { DispatchQueue.main.async { [weak self] in self?.deliver() } }
    }

    private func take(_ m: [String: Any]) {
        if m["t"] as? String == "hook", let line = m["line"] as? String, let message = HookWire.decode(line: Data(line.utf8)) {
            inbox.withLock { $0.append((message, m["held"] as? Bool == true)) }
        } else if m["t"] as? String == "unsubscribed" {
            _ = unsubscribed.withLock { $0?.signal() }
        } else if m["t"] as? String == "phone" {
            nonisolated(unsafe) let message = m
            DispatchQueue.main.async { [weak self] in self?.onPush?(message) }
        }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EAGAIN || errno == EINTR { break }
            guard n > 0, let frames = try? decoder.feed(Data(buffer[0..<n])) else { return finish() }
            for f in frames where f.kind == .json { if let m = ServerWire.parseJSON(f.payload) { take(m) } }
        }
        deliverLater()
    }

    private func finish() {
        let wasOpen = open.withLock { open in
            defer { open = false }
            return open
        }
        source?.cancel()
        source = nil
        _ = unsubscribed.withLock { $0?.signal() }
        deliverLater()
        if wasOpen { DispatchQueue.main.async { [weak self] in self?.onClose?() } }
    }
}
