import Foundation

/// Unix domain socket that receives newline-delimited JSON from agent hooks.
/// Event-driven via DispatchSource; each client writes one or more lines and closes.
public final class EventServer {
    public var path: String { listener.path }
    private let listener: UnixListener
    /// Serial: hook events must reach the reducer in the order they were sent (PostToolUse → Stop).
    private let queue = DispatchQueue(label: "corral.events")
    private let deliver: ([Data]) -> Void

    /// `handler` runs on the main queue.
    public convenience init(path: String = CorralPaths.socket.path, handler: @escaping (HookWire.Message) -> Void) {
        self.init(linesAt: path) { lines in
            let messages = lines.compactMap { HookWire.decode(line: $0) }
            guard !messages.isEmpty else { return }
            DispatchQueue.main.async { messages.forEach(handler) }
        }
    }

    /// Each connection's lines as sent (the session server passes them on), on the socket's queue.
    public init(linesAt path: String, lines: @escaping ([Data]) -> Void) {
        listener = UnixListener(path: path)
        self.deliver = lines
    }

    deinit { stop() }

    /// How long one connection may take to send its lines.
    static let timeout: UInt64 = 2_000_000_000

    public func start() throws {
        try listener.start(queue: queue, nonBlocking: false) { [weak self] client in
            guard let self else { _ = close(client); return }
            self.serve(client)
        }
    }

    public func stop() { listener.stop() }

    /// Listening, and `path` still leads here (not removed or taken over by another process).
    public var isReachable: Bool { listener.isReachable }

    private func serve(_ client: Int32) {
        defer { close(client) }
        // Connections are served one at a time: each gets 2 s in all, so a client trickling bytes
        // can't hold up the hooks behind it.
        let deadline = DispatchTime.now().uptimeNanoseconds + Self.timeout
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < 4 * 1024 * 1024 {
            let now = DispatchTime.now().uptimeNanoseconds
            // Under 1 µs left would round to a zero timeout, which means none.
            guard now + 1000 < deadline else { break }
            let left = deadline - now
            var tv = timeval(tv_sec: Int(left / 1_000_000_000), tv_usec: .init((left % 1_000_000_000) / 1000))
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let n = read(client, &buf, buf.count)
            if n <= 0 { break }
            data.append(buf, count: n)
        }
        let lines = data.split(separator: 0x0A).map { Data($0) }
        if !lines.isEmpty { deliver(lines) }
    }
}

/// Swift client for the socket (tests and tooling; the hook itself is C). Never throws.
public enum EventClient {
    @discardableResult
    public static func send(_ data: Data, to path: String) -> Bool {
        guard let fd = UnixSocket.connect(path) else { return false }
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return UnixSocket.write(data, to: fd)
    }
}
