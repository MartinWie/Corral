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

    public static func run(socketPath: String, binary: String?) -> Int32 {
        if !UnixSocket.answers(socketPath) {
            guard let binary else { return 2 }
            if !startUnderUserManager(binary: binary, socket: socketPath) {
                guard ServerLauncher.ensureRunning(binary: binary, socket: socketPath) != nil else { return 2 }
            }
        }
        guard let sock = UnixSocket.connect(socketPath) else { return 2 }
        signal(SIGPIPE, SIG_IGN)
        // On a pty (ssh -t) the line discipline would rewrite the frames' bytes.
        var saved = termios()
        let tty = tcgetattr(STDIN_FILENO, &saved) == 0
        if tty {
            var raw = saved
            cfmakeraw(&raw)
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        }
        let original = saved
        _ = ServerWire.stdioMarker.withUnsafeBytes { write(STDOUT_FILENO, $0.baseAddress, $0.count) }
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
