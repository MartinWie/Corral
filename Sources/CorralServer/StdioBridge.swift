import CorralCore
import Foundation

/// `corral-server stdio`: stdin and stdout become a connection to the server at the socket (started
/// first if none answers), byte for byte. Over SSH this is how Corral on another machine, and later the
/// iOS app, reaches this machine's sessions. Not for one-shot use: when stdin ends the connection ends,
/// replies still on their way are lost.
/// Exit status: 0 when stdin ends, 2 when no server answers or starts, 4 when the server went away.
public enum StdioBridge {
    /// Where logout ends a session's processes (`Logind`) and the user's systemd manager lingers, the
    /// server runs under that manager instead of this ssh session, so its sessions outlive the login.
    static func startUnderUserManager(binary: String, socket: String) -> Bool {
        #if os(Linux)
        let user = ProcessInfo.processInfo.environment["USER"] ?? NSUserName()
        guard Logind.killsAtLogout(Logind.config(), user: user), Logind.lingers(user),
              FileManager.default.isExecutableFile(atPath: "/usr/bin/systemd-run") else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/systemd-run")
        p.arguments = ["--user", "--quiet", "--collect", "--unit", "corral-server-\(UInt32.random(in: 0...UInt32.max))",
                       binary, "--socket", socket]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return false }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if UnixSocket.answers(socket) { return true }
            usleep(20_000)
        }
        return false
        #else
        return false
        #endif
    }

    /// `reach`: the connection is restricted to it (`restrict`, sent before any byte from stdin); an iPhone's
    /// authorized_keys line forces it.
    /// `phone`: the iPhone whose authorized_keys line runs this (`--phone`), reported as `seen` first.
    public static func run(socketPath: String, binary: String?, reach: ClientReach = .everything, phone: UUID? = nil) -> Int32 {
        if !UnixSocket.answers(socketPath) {
            guard let binary else { return 2 }
            if !startUnderUserManager(binary: binary, socket: socketPath) {
                guard ServerLauncher.ensureRunning(binary: binary, socket: socketPath) != nil else { return 2 }
            }
        }
        guard let sock = UnixSocket.connect(socketPath) else { return 2 }
        signal(SIGPIPE, SIG_IGN)
        var early = Data()
        if let phone {
            let frame = ServerWire.json(["t": "seen", "phone": phone.uuidString, "reach": reach.rawValue])
            guard frame.withUnsafeBytes({ write(sock, $0.baseAddress, $0.count) }) == frame.count else { return 2 }
        }
        if reach != .everything {
            switch restrict(sock, to: reach) {
            case .restricted(let rest): early = rest
            case .refused:
                close(sock)
                return refuse(Self.outdated)
            case .failed: return 2
            }
        }
        // On a pty (ssh -t) the line discipline would rewrite the frames' bytes.
        var saved = termios()
        let tty = tcgetattr(STDIN_FILENO, &saved) == 0
        if tty {
            var raw = saved
            cfmakeraw(&raw)
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        }
        let original = saved
        _ = (ServerWire.stdioMarker + early).withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
        Thread {
            copy(from: sock, to: STDOUT_FILENO)
            var t = original
            if tty { tcsetattr(STDIN_FILENO, TCSANOW, &t) }
            exit(4)
        }.start()
        copy(from: STDIN_FILENO, to: sock)
        if tty { tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
        return 0
    }

    /// Sends `restrict` and waits for the server to confirm it: a server from before it answers with an
    /// error, and must then get nothing from stdin.
    enum Restriction: Equatable {
        /// Confirmed; what came before or after it, for stdout.
        case restricted(Data)
        /// The server answered with an error: it's from before `restrict`.
        case refused
        /// No answer in time, the server went, or garbage: worth trying again.
        case failed
    }

    static func restrict(_ sock: Int32, to reach: ClientReach = .watching, timeout: Int32 = 5000) -> Restriction {
        let id = "restrict"
        let frame = ServerWire.json(["t": "restrict", "id": id, "to": reach.rawValue])
        guard frame.withUnsafeBytes({ write(sock, $0.baseAddress, $0.count) }) == frame.count else { return .failed }
        var buffer = Data(), at = 0, forward = Data()
        var chunk = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(Double(timeout) / 1000)
        while true {
            // Whole frames from `at`: confirmations end the wait, other replies to it fail, pushes pass.
            while buffer.count - at >= 4 {
                let length = buffer[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
                guard length >= 1, length <= ServerWire.maxFrame + 1 else { return .failed }
                guard buffer.count - at >= 4 + length else { break }
                let raw = buffer[at..<(at + 4 + length)]
                at += 4 + length
                if buffer[raw.startIndex + 4] == ServerWire.Kind.json.rawValue,
                   let m = ServerWire.parseJSON(Data(raw.dropFirst(5))), m["id"] as? String == id {
                    // One from before `chats` would let it watch every session.
                    if m["t"] as? String == "restricted", reach == .chats, m["to"] as? String != reach.rawValue { return .refused }
                    return m["t"] as? String == "restricted" ? .restricted(forward + buffer[at...]) : m["t"] as? String == "error" ? .refused : .failed
                }
                forward += raw
            }
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { return .failed }
            var p = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, left) > 0 else { return .failed }
            let n = read(sock, &chunk, chunk.count)
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { return .failed }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }

    /// The server running here can't be limited to approving: it's from before that.
    static var outdated: String {
        #if canImport(Darwin)
        OutdatedServer.mac
        #else
        OutdatedServer.server(nil)
        #endif
    }

    /// Tells the client why instead of just closing: the marker, then `message` as the error reply to its
    /// first request (waited for up to `timeout`). Nothing reaches a server.
    static func refuse(_ message: String, input: Int32 = STDIN_FILENO, output: Int32 = STDOUT_FILENO, timeout: Int32 = 10_000) -> Int32 {
        _ = ServerWire.stdioMarker.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        let deadline = Date().addingTimeInterval(Double(timeout) / 1000)
        while buffer.count < 65536 {
            if buffer.count >= 4 {
                let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard length >= 1, length <= 65531 else { return 2 }
                if buffer.count >= 4 + length {
                    let body = buffer.dropFirst(4).prefix(length)
                    guard body.first == ServerWire.Kind.json.rawValue, let m = ServerWire.parseJSON(Data(body.dropFirst())) else { return 2 }
                    var reply: [String: Any] = ["t": "error", "error": message]
                    reply["id"] = m["id"]
                    let frame = ServerWire.json(reply)
                    _ = frame.withUnsafeBytes { write(output, $0.baseAddress, $0.count) }
                    return 2
                }
            }
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            guard left > 0 else { return 2 }
            var p = pollfd(fd: input, events: Int16(POLLIN), revents: 0)
            let ready = poll(&p, 1, left)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { return 2 }
            let n = read(input, &chunk, chunk.count)
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { return 2 }
            buffer.append(contentsOf: chunk[0..<n])
        }
        return 2
    }

    /// Until `from` ends or `to` can't take more.
    static func copy(from: Int32, to: Int32) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = read(from, &buffer, buffer.count)
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN { wait(from, POLLIN); continue }
            guard n > 0 else { return }
            var off = 0
            while off < n {
                let w = buffer.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
                if w < 0, errno == EINTR { continue }
                if w < 0, errno == EAGAIN { wait(to, POLLOUT); continue }
                guard w > 0 else { return }
                off += w
            }
        }
    }

    /// A descriptor someone else made non-blocking.
    private static func wait(_ fd: Int32, _ events: Int32) {
        var p = pollfd(fd: fd, events: Int16(events), revents: 0)
        _ = poll(&p, 1, -1)
    }
}
