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
    // <spawn.h> flags Swift doesn't import.
    private static let setsid = Spawn.setsid, cloexecDefault = Spawn.cloexecDefault
    private static let reapers = Mutex<[pid_t: ExitWatch]>([:])

    /// The instance of the server answering at `socket` (started now if none does); nil when none
    /// answers after `wait`, or the one there speaks another wire version (an update left it running).
    @discardableResult
    public static func ensureRunning(binary: String, socket: String, wait: TimeInterval = 3) -> String? {
        if UnixSocket.answers(socket) { return usable(socket) }
        var attr = Spawn.attr()
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, setsid | cloexecDefault)
        var files = Spawn.files()
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&files, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
        let argv = [binary, "--socket", socket].map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        Spawn.closeInherited(&files)
        guard posix_spawn(&pid, binary, &files, &attr, argv, envp) == 0 else { return nil }
        // Reaped if it ends while the app runs (no zombie); after the app quits launchd adopts it.
        // Stored under the lock it's armed in: an early exit can't clear it before it's there.
        reapers.withLock {
            $0[pid] = ExitWatch(pid: pid, queue: .global(qos: .utility)) {
                var status: Int32 = 0
                waitpid(pid, &status, WNOHANG)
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
              hello["version"] as? Int == ServerWire.version else { return nil }
        return hello["instance"] as? String
    }
}

/// The app's standing connection to the session server: the hook events of the sessions it runs,
/// first those it held while no app was connected (`held`).
public final class ServerSubscription: @unchecked Sendable {
    /// The server run this is connected to (`hello`).
    public private(set) var instance = ""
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
                    if m["id"] as? Int == 1 { instance = m["instance"] as? String }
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

    /// Back to holding: the server keeps hooks for the next app from now on. Waits (up to `timeout`)
    /// for it to confirm, then hands every hook that came before to the handler here (Corral quitting
    /// saves what they changed).
    public func unsubscribe(timeout: TimeInterval = 1) {
        if isOpen {
            let confirmed = DispatchSemaphore(value: 0)
            unsubscribed.withLock { $0 = confirmed }
            if UnixSocket.write(ServerWire.json(["t": "unsubscribe", "id": 3]), to: fd) {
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
            unsubscribed.withLock { $0?.signal() }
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
        unsubscribed.withLock { $0?.signal() }
        deliverLater()
        if wasOpen { DispatchQueue.main.async { [weak self] in self?.onClose?() } }
    }
}
