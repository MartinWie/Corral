import Foundation

/// Unix socket the `corral` command talks to: one JSON line in, one JSON line back. Unlike the hook
/// socket a reply may come much later (`corral wait`), so every client keeps its own connection.
public final class ControlServer {
    /// One client. `reply` answers and closes; `onClose` runs (main queue) when the client leaves
    /// before it was answered. What it doesn't read yet waits here, so it holds up nobody else; one that
    /// takes nothing for `stallLimit`, or lets more than `maxBacklog` of `push` pile up, is dropped.
    public final class Connection {
        private enum State { case open, answered, closed }

        private let socket: SourceFD
        fileprivate var fd: Int32 { socket.fd }
        private var source: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        fileprivate var buffer = Data()
        fileprivate var requested = false
        private var state = State.open
        private var outgoing = Data()
        /// How much of `outgoing` is written.
        private var sent = 0
        private var stall: DispatchWorkItem?
        private let queue: DispatchQueue
        private let stallLimit: TimeInterval
        public var onClose: (() -> Void)?

        fileprivate init(fd: Int32, queue: DispatchQueue, stallLimit: TimeInterval) {
            socket = SourceFD(fd)
            self.queue = queue
            self.stallLimit = stallLimit
        }

        fileprivate func start(_ readable: @escaping () -> Void) {
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            // The handler keeps the connection alive until it is cancelled.
            src.setEventHandler(handler: readable)
            socket.watch(src)
            source = src
            src.resume()
        }

        public func reply(_ object: [String: Any]) {
            queue.async { [self] in
                guard state == .open else { return }
                state = .answered
                add(object)
                flush()
            }
        }

        /// One more line for a client that keeps listening (`corral events`).
        public func push(_ object: [String: Any]) {
            queue.async { [self] in
                guard state == .open else { return }
                guard outgoing.count - sent <= ControlServer.maxBacklog else { return finish(closed: true) }
                add(object)
                flush()
            }
        }

        private func add(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
            outgoing.append(data)
            outgoing.append(0x0A)
        }

        private func flush() {
            while sent < outgoing.count {
                let n = outgoing.withUnsafeBytes { Sys.write(fd, $0.baseAddress! + sent, $0.count - sent) }
                if n > 0 {
                    sent += n
                    stall?.cancel()
                    stall = nil
                    continue
                }
                if n < 0, errno == EINTR { continue }
                guard n < 0, errno == EAGAIN else { return finish(closed: state == .open) }
                if sent > outgoing.count / 2 {
                    outgoing = Data(outgoing.dropFirst(sent))
                    sent = 0
                }
                return waitForRoom()
            }
            outgoing = Data()
            sent = 0
            writeSource?.cancel()
            writeSource = nil
            if state == .answered { finish(closed: false) }
        }

        private func waitForRoom() {
            if writeSource == nil {
                let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                // Keeps the connection until it is cancelled: an answered client's read source may be gone.
                w.setEventHandler { [self] in flush() }
                socket.watch(w)
                writeSource = w
                w.resume()
            }
            guard stall == nil else { return }
            let work = DispatchWorkItem { [weak self] in if let self { self.finish(closed: self.state == .open) } }
            stall = work
            queue.asyncAfter(deadline: .now() + stallLimit, execute: work)
        }

        /// The client sends nothing more. One being answered may still read.
        fileprivate func ended() {
            guard state == .answered else { return finish(closed: requested) }
            source?.cancel()
            source = nil
        }

        /// On `queue`. Lets go of the connection; its fd closes with the last source.
        fileprivate func finish(closed: Bool) {
            guard state != .closed else { return }
            state = .closed
            stall?.cancel()
            stall = nil
            source?.cancel()
            source = nil
            writeSource?.cancel()
            writeSource = nil
            outgoing = Data()
            sent = 0
            socket.release()
            guard closed else { return }
            DispatchQueue.main.async { [self] in
                onClose?()
                onClose = nil
            }
        }

        /// The terminals the client runs under (`ProcessInspector.terminals`), as it asked: whose session it is.
        public fileprivate(set) var terminals: [Int] = []
    }

    public static let maxRequest = 1 << 20
    static let requestDeadline: TimeInterval = 10
    static let maxBacklog = 1 << 20
    /// Of connections from now on.
    var stallLimit: TimeInterval = 2

    private let listener: UnixListener
    private let queue = DispatchQueue(label: "corral.control")
    private let handler: ([String: Any], Connection) -> Void

    /// `handler` runs on the main queue and must end in `reply` (now or later).
    public init(path: String = CorralPaths.control.path, handler: @escaping ([String: Any], Connection) -> Void) {
        listener = UnixListener(path: path)
        self.handler = handler
    }

    deinit { stop() }

    public func start() throws {
        try listener.start(queue: queue, nonBlocking: true) { [weak self] client in
            guard let self else { _ = close(client); return }
            self.serve(Connection(fd: client, queue: self.queue, stallLimit: self.stallLimit))
        }
    }

    public func stop() { listener.stop() }

    /// Listening, and `path` still leads here (not removed or taken over by another process).
    public var isReachable: Bool { listener.isReachable }

    private func serve(_ c: Connection) {
        c.start { [handler] in
            var buf = [UInt8](repeating: 0, count: 16 * 1024)
            let n = read(c.fd, &buf, buf.count)
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            // End of file: the client is gone (Ctrl-C on `corral wait`, a timeout on its side).
            guard n > 0 else { return c.ended() }
            guard !c.requested else { return }
            c.buffer.append(buf, count: n)
            guard let end = c.buffer.firstIndex(of: 0x0A) else {
                if c.buffer.count > Self.maxRequest { c.finish(closed: false) }
                return
            }
            let line = c.buffer[c.buffer.startIndex..<end]
            c.buffer = Data()
            c.requested = true
            guard let request = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                c.finish(closed: false)
                return
            }
            // While it waits for the answer: later its pid and fd may be another's.
            c.terminals = Sys.peerPID(c.fd).map(ProcessInspector.terminals) ?? []
            DispatchQueue.main.async { handler(request, c) }
        }
        // A client that connects and never asks doesn't keep its connection.
        queue.asyncAfter(deadline: .now() + Self.requestDeadline) { if !c.requested { c.finish(closed: false) } }
    }
}

public enum UnixSocket {
    public static func address(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }
        return addr
    }

    /// The socket file a listener bound (device and inode), to tell it from one bound later by someone else.
    public struct Bound: Equatable, Sendable {
        let dev: dev_t
        let ino: ino_t
    }

    /// A non-blocking listening socket at `path` (0600). A file there nobody answers on (left by a crash)
    /// is replaced; one another process still listens on is not: unlinking it would cut that process
    /// off for good (a bench run once took the running app's control socket this way).
    public static func listen(at path: String) throws -> (fd: Int32, bound: Bound) {
        // A folder made here is the user's alone: nobody else can reach the socket before its chmod.
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // One process at a time from the check to the listen: of two that start together, the second would else
        // remove the first one's socket, and both run.
        let lock = try lockFolder(of: path)
        defer { if lock >= 0 { close(lock) } }
        if answers(path) { throw POSIXError(.EADDRINUSE) }
        unlink(path)
        let fd = socket(AF_UNIX, Sys.stream, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard var addr = address(path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        var st = stat()
        guard rc == 0, chmod(path, 0o600) == 0, Sys.listen(fd, 64) == 0, lstat(path, &st) == 0 else {
            let err = errno
            close(fd)
            throw POSIXError(.init(rawValue: err) ?? .EIO)
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return (fd, Bound(dev: st.st_dev, ino: st.st_ino))
    }

    /// The folder itself is locked (no lock file to clean up), held for moments only. -1 where the file system has no locks.
    private static func lockFolder(of path: String) throws -> Int32 {
        let fd = open((path as NSString).deletingLastPathComponent, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return -1 }
        for _ in 0..<400 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
            guard errno == EWOULDBLOCK || errno == EINTR else {
                close(fd)
                return -1
            }
            usleep(5000)
        }
        close(fd)
        throw POSIXError(.EADDRINUSE)
    }

    /// The file at `path` is still the socket `bound` names.
    public static func isBound(_ path: String, _ bound: Bound?) -> Bool {
        var st = stat()
        guard let bound, lstat(path, &st) == 0 else { return false }
        return Bound(dev: st.st_dev, ino: st.st_ino) == bound
    }

    /// Removes the socket file only while it is still the one `bound` names.
    public static func remove(_ path: String, _ bound: Bound?) {
        if isBound(path, bound) { unlink(path) }
    }

    /// Something listens at `path`.
    public static func answers(_ path: String) -> Bool {
        guard let fd = connect(path) else { return false }
        close(fd)
        return true
    }

    /// A stream socket connected to `path` (no SIGPIPE, closed on exec); nil when nothing listens there.
    public static func connect(_ path: String) -> Int32? {
        let fd = socket(AF_UNIX, Sys.stream, 0)
        guard fd >= 0 else { return nil }
        guard var addr = address(path), withUnsafePointer(to: &addr, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Sys.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }) == 0 else {
            close(fd)
            return nil
        }
        Sys.noSigPipe(socket: fd)
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    /// All of `data`, false when the other side stops taking it.
    @discardableResult
    public static func write(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Sys.write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}

/// The `corral` command's side: sends one request and waits for the answer.
public enum ControlClient {
    public enum Failure: Error, Equatable { case notRunning, noAnswer }

    /// `timeout` nil waits for as long as the app takes (`corral wait`).
    public static func request(_ object: [String: Any], path: String = CorralPaths.control.path,
                               timeout: TimeInterval? = 10) -> Result<[String: Any], Failure> {
        var answer: [String: Any]?
        if let failure = stream(object, path: path, timeout: timeout, each: { answer = $0; return false }) { return .failure(failure) }
        return answer.map { .success($0) } ?? .failure(.noAnswer)
    }

    /// Sends the request and hands every line that comes back to `each` until it returns false or the
    /// app closes the connection (`corral events`). Nil when it ended in order.
    public static func stream(_ object: [String: Any], path: String = CorralPaths.control.path, timeout: TimeInterval? = nil,
                              each: ([String: Any]) -> Bool) -> Failure? {
        guard let fd = UnixSocket.connect(path) else { return .notRunning }
        defer { close(fd) }
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { return .noAnswer }
        data.append(0x0A)
        guard UnixSocket.write(data, to: fd) else { return .noAnswer }
        if let timeout {
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        var lines = 0
        while true {
            while let end = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<end]
                pending = Data(pending[pending.index(after: end)...])
                guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return .noAnswer }
                lines += 1
                if !each(object) { return nil }
            }
            let n = read(fd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            if n <= 0 { return lines == 0 ? .noAnswer : nil }
            pending.append(buf, count: n)
        }
    }
}

/// A descriptor dispatch sources watch, closed once the last of them is cancelled: closed earlier, its
/// number could be reused by a new descriptor while a source still watches it.
public final class SourceFD {
    public let fd: Int32
    private var sources = 0
    private var released = false
    private var closed = false

    public init(_ fd: Int32) { self.fd = fd }

    /// Calls `handler` on `queue` while there is something to read (also its end), until the source is cancelled.
    public func onReadable(_ queue: DispatchQueue, _ handler: @escaping () -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: handler)
        watch(source)
        source.resume()
        return source
    }

    /// The same while it takes more to write.
    public func onWritable(_ queue: DispatchQueue, _ handler: @escaping () -> Void) -> DispatchSourceWrite {
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler(handler: handler)
        watch(source)
        source.resume()
        return source
    }

    /// Call before `source.resume()`; the source's cancel handler is taken.
    func watch(_ source: DispatchSourceProtocol) {
        sources += 1
        source.setCancelHandler { [self] in
            sources -= 1
            closeIfDone()
        }
    }

    /// Closes it now, or once its sources are cancelled.
    public func release() {
        released = true
        closeIfDone()
    }

    private func closeIfDone() {
        guard released, sources == 0, !closed else { return }
        closed = true
        Sys.close(fd)
    }
}
