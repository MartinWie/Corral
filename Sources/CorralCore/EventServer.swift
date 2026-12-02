import Foundation

/// Unix domain socket that receives newline-delimited JSON from agent hooks.
/// Event-driven via DispatchSource; each client writes one or more lines and closes.
public final class EventServer {
    public let path: String
    private var fd: Int32 = -1
    private var bound: UnixSocket.Bound?
    private var source: DispatchSourceRead?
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
        self.path = path
        self.deliver = lines
    }

    deinit { stop() }

    public func start() throws {
        (fd, bound) = try UnixSocket.listen(at: path)
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let listenFD = fd
        src.setEventHandler { [weak self] in self?.acceptPending() }
        src.setCancelHandler { close(listenFD) }
        src.resume()
        source = src
    }

    public func stop() {
        if let source {
            source.cancel()  // closes the fd in its cancel handler
        } else if fd >= 0 {
            close(fd)
        }
        source = nil
        fd = -1
        UnixSocket.remove(path, bound)
        bound = nil
    }

    /// Listening, and `path` still leads here (not removed or taken over by another process).
    public var isReachable: Bool { fd >= 0 && UnixSocket.isBound(path, bound) }

    private func acceptPending() {
        while true {
            let client = accept(fd, nil, nil)
            if client < 0 { return }
            serve(client)
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        // Blocking read with a timeout so a stuck client can't pin a thread.
        _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) & ~O_NONBLOCK)
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        while data.count < 4 * 1024 * 1024 {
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
