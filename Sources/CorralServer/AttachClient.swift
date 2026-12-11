import CorralCore
import Foundation

/// `corral-server attach --session ID [--socket PATH] [--wait] [--terminal [--cwd DIR]] [--spawn -- COMMAND]`: what a
/// terminal pane in the app runs for a session the server owns. With `--spawn` a session not there yet is
/// started first, running COMMAND (through /bin/sh) in this process's directory and environment, which are
/// what Ghostty set up for the pane: TERM, terminfo, shell integration, the login environment. With
/// `--terminal` (a host's session) the server sets up the environment on its side and starts the login
/// shell, or COMMAND, in DIR (default: home). Its own tty goes raw; keyboard bytes go to the session, the session's output
/// (a snapshot first, then live) comes back to the tty, and the window size follows the pane (SIGWINCH).
/// Ghostty in the app sees every byte the session prints, so its actions (title, pwd, prompt marks,
/// notifications) keep working. With `--wait` (a host's relay, bound once the app connects to it) a socket
/// not there yet is waited for.
///
/// Exit status: the session's own when it ends, 2 when the server isn't there (or speaks another
/// version), 3 when it has no such session, 4 when the server went away mid-session. The app doesn't
/// rely on these (a session can end with any of them): it asks the server what became of the session.
public enum AttachClient {
    public static func run(socketPath: String, session: UUID, spawn command: String? = nil, terminal: Bool = false,
                           cwd: String? = nil, wait: Bool = false) -> Int32 {
        var connected = UnixSocket.connect(socketPath)
        var tries = 0
        while wait, connected == nil {
            if tries == 4 { FileHandle.standardOutput.write(Data("Waiting for Corral's connection to the host…\r\n".utf8)) }
            tries += 1
            usleep(250_000)
            connected = UnixSocket.connect(socketPath)
        }
        guard let sock = connected else { return 2 }

        // Raw tty, restored however this ends.
        var saved = termios()
        let isTTY = tcgetattr(STDIN_FILENO, &saved) == 0
        if isTTY {
            var raw = saved
            cfmakeraw(&raw)
            tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        }
        defer { if isTTY { tcsetattr(STDIN_FILENO, TCSANOW, &saved) } }

        // SIGWINCH arrives through a pipe, so the loop below sees it like any other input.
        var wake: [Int32] = [-1, -1]
        guard pipe(&wake) == 0 else { return 2 }
        for fd in wake {
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }
        WinchPipe.fd = wake[1]
        signal(SIGWINCH) { _ in
            let saved = errno
            var b: UInt8 = 1
            _ = write(WinchPipe.fd, &b, 1)
            errno = saved
        }

        func send(_ data: Data) -> Bool {
            data.withUnsafeBytes { raw in
                var off = 0
                while off < raw.count {
                    let n = write(sock, raw.baseAddress! + off, raw.count - off)
                    if n < 0, errno == EINTR { continue }
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
        }
        func sendSize() {
            var ws = winsize()
            guard ioctl(STDIN_FILENO, .init(TIOCGWINSZ), &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 else { return }
            _ = send(ServerWire.json(["t": "resize", "session": session.uuidString, "cols": Int(ws.ws_col), "rows": Int(ws.ws_row)]))
        }
        guard send(ServerWire.json(["t": "hello", "id": 1, "version": ServerWire.version, "client": "attach"])) else { return 2 }
        if command != nil || terminal {
            var ws = winsize()
            let sized = ioctl(STDIN_FILENO, .init(TIOCGWINSZ), &ws) == 0 && ws.ws_col > 0
            var spawn: [String: Any] = ["t": "spawn", "id": 3, "session": session.uuidString,
                                        "cols": sized ? Int(ws.ws_col) : 80, "rows": sized ? Int(ws.ws_row) : 24]
            if terminal {
                spawn["terminal"] = [:] as [String: Any]
                if let command { spawn["command"] = command }
                if let cwd { spawn["cwd"] = cwd }
                if let json = ProcessInfo.processInfo.environment[ServerWire.spawnEnvVariable],
                   let vars = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: String] {
                    spawn["env"] = vars
                }
            } else if let command {
                spawn["path"] = "/bin/sh"
                spawn["args"] = ["-c", "exec " + command]
                spawn["env"] = ProcessInfo.processInfo.environment
                spawn["cwd"] = FileManager.default.currentDirectoryPath
            }
            // Already there (the app reopened its pane): the server says so and this only attaches.
            _ = send(ServerWire.json(spawn))
        }
        sendSize()
        guard send(ServerWire.json(["t": "attach", "id": 2, "session": session.uuidString])) else { return 2 }

        var decoder = ServerWire.Decoder()
        var spawnFailed = false
        var buffer = [UInt8](repeating: 0, count: 65536)
        var fds = [pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: sock, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: wake[0], events: Int16(POLLIN), revents: 0)]
        let gone = Int16(POLLHUP | POLLERR | POLLNVAL)
        while true {
            if poll(&fds, nfds_t(fds.count), -1) < 0 {
                if errno == EINTR { continue }
                return 4
            }
            if fds[2].revents != 0 {
                _ = read(wake[0], &buffer, buffer.count)
                sendSize()
            }
            if fds[0].revents & (Int16(POLLIN) | gone) != 0 {
                let n = read(STDIN_FILENO, &buffer, buffer.count)
                if n > 0 {
                    if !send(ServerWire.input(session: session, bytes: Data(buffer[0..<n]))) { return 4 }
                } else if n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN) {
                    // The pane closed: detach and leave the session running.
                    return 0
                }
            }
            if fds[1].revents & Int16(POLLERR | POLLNVAL) != 0 { return 4 }
            if fds[1].revents & Int16(POLLIN | POLLHUP) != 0 {
                let n = read(sock, &buffer, buffer.count)
                if n <= 0 { if n < 0, errno == EINTR { continue }; return 4 }
                guard let frames = try? decoder.feed(Data(buffer[0..<n])) else { return 4 }
                for frame in frames {
                    switch frame.kind {
                    case .output:
                        guard let out = ServerWire.parseOutput(frame.payload), out.session == session else { continue }
                        writeAll(STDOUT_FILENO, out.bytes)
                    case .json:
                        guard let m = ServerWire.parseJSON(frame.payload) else { continue }
                        let type = m["t"] as? String, id = m["id"] as? Int
                        if type == "exited", m["session"] as? String == session.uuidString {
                            return Int32(clamping: m["code"] as? Int ?? 0)
                        }
                        if type == "hello", id == 1, let version = m["version"] as? Int, version != ServerWire.version {
                            report("the running server speaks version \(version), this client \(ServerWire.version)")
                            return 2
                        }
                        // A session that already runs is attached to; any other spawn error is shown.
                        if type == "error", id == 3, m["code"] as? String != "exists" {
                            report(m["error"] as? String ?? "spawn failed")
                            spawnFailed = true
                        }
                        if type == "error", id == 2 {
                            // Held open so the reason can be read (the pane closes with this process).
                            if spawnFailed, isTTY {
                                report("press any key to close")
                                _ = read(STDIN_FILENO, &buffer, 1)
                            }
                            return 3
                        }
                    case .input:
                        continue
                    }
                }
            }
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN {
                    // The terminal is busy: wait for room (the session's output waits in the server).
                    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    _ = poll(&p, 1, 1000)
                    continue
                }
                if n <= 0 { return }
                off += n
            }
        }
    }

    private static func report(_ message: String) {
        writeAll(STDERR_FILENO, Data("corral-server: \(message)\r\n".utf8))
    }
}

/// The signal handler's only state (a C function pointer can't capture).
private enum WinchPipe {
    nonisolated(unsafe) static var fd: Int32 = -1
}
