import Foundation

/// Runs a command to its exit and collects what it printed, without Foundation's `Process` (its exit
/// notice comes through the shared dispatch pool, which under load arrived after the timeout).
/// The exit is awaited on its own thread (`waitpid`); the output is read until the exit, not until the
/// pipes' end of file: a process the command starts (a daemon it wakes) can hold them open. The child
/// inherits no descriptor but its stdio. Killed after `timeout`.
enum ChildProcess {
    enum Errors { case discard, merge, separate }

    struct Output {
        /// -1 when it was killed (timeout) or ended by a signal.
        var status: Int32
        var out: Data
        var err: Data
    }

    // <spawn.h> flags Swift doesn't import.
    private static let cloexecDefault = Spawn.cloexecDefault, setSigDefault = Spawn.setSigDefault,
                       setSigMask = Spawn.setSigMask, setPGroup: Int16 = 0x0002

    static func run(_ bin: String, _ args: [String], environment: [String: String]? = nil,
                    errors: Errors = .discard, timeout: TimeInterval) throws -> Output {
        let out = try pipe()
        let err: (read: Int32, write: Int32)?
        do { err = errors == .separate ? try pipe() : nil } catch {
            close(out.read)
            close(out.write)
            throw error
        }

        var attr = Spawn.attr()
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Its own process group: a timeout takes along what it started (an nvm shim's node).
        posix_spawnattr_setflags(&attr, cloexecDefault | setSigDefault | setSigMask | setPGroup)
        posix_spawnattr_setpgroup(&attr, 0)
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setsigdefault(&attr, &all)
        var files = Spawn.files()
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        posix_spawn_file_actions_addopen(&files, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&files, out.write, 1)
        switch errors {
        case .discard: posix_spawn_file_actions_addopen(&files, 2, "/dev/null", O_WRONLY, 0)
        case .merge: posix_spawn_file_actions_adddup2(&files, out.write, 2)
        case .separate: posix_spawn_file_actions_adddup2(&files, err!.write, 2)
        }
        let argv = ([bin] + args).map { strdup($0) } + [nil]
        let envp = (environment ?? ProcessInfo.processInfo.environment).map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        Spawn.closeInherited(&files)
        let rc = posix_spawn(&pid, bin, &files, &attr, argv, envp)
        // The child has its copies; ours would keep the pipes from ever ending.
        close(out.write)
        if let err { close(err.write) }
        guard rc == 0 else {
            close(out.read)
            if let err { close(err.read) }
            throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO)
        }

        // A reader per pipe while it runs: a full pipe (64 KB) would block the command.
        let drained = DispatchGroup(), stop = Flag()
        let outData = drain(out.read, drained, stop), errData = err.map { drain($0.read, drained, stop) }
        let exited = DispatchSemaphore(value: 0), status = Box()
        Thread.detachNewThread {
            var s: Int32 = 0
            var r: pid_t
            repeat { r = waitpid(pid, &s, 0) } while r == -1 && errno == EINTR
            // Only a real exit counts (someone else reaping it leaves no status: a failure).
            if r == pid { status.set(s) }
            exited.signal()
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            kill(-pid, SIGTERM)
            if exited.wait(timeout: .now() + 2) == .timedOut {
                kill(-pid, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
        }
        // The pipes end right after the exit, unless a process the command started holds them:
        // then the readers give up instead of waiting for it.
        _ = drained.wait(timeout: .now() + 1)
        stop.set()
        // WIFEXITED / WEXITSTATUS.
        let code = status.value.map { $0 & 0x7F == 0 ? ($0 >> 8) & 0xFF : -1 } ?? -1
        return Output(status: code, out: outData.value, err: errData?.value ?? Data())
    }

    /// Both ends close-on-exec right away (macOS has no pipe2): processes started elsewhere meanwhile
    /// (a terminal) must not inherit them.
    private static func pipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        guard Sys.pipe(&fds) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }
        return (fds[0], fds[1])
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        var isSet: Bool { lock.withLock { on } }
        func set() { lock.withLock { on = true } }
    }

    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int32?
        var value: Int32? { lock.withLock { stored } }
        func set(_ v: Int32) { lock.withLock { stored = v } }
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        var value: Data { lock.withLock { data } }
        func append(_ bytes: ArraySlice<UInt8>) { lock.withLock { data.append(contentsOf: bytes) } }
    }

    /// Reads `fd` until its end or until `stop` is set, then closes it. Its own thread, polling, so a
    /// pipe someone else keeps open never parks a dispatch worker.
    private static func drain(_ fd: Int32, _ group: DispatchGroup, _ stop: Flag) -> Collected {
        let collected = Collected()
        group.enter()
        Thread.detachNewThread {
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var buffer = [UInt8](repeating: 0, count: 65536)
            while !stop.isSet {
                let ready = poll(&poller, 1, 100)
                if ready < 0, errno == EINTR { continue }
                if ready < 0 { break }
                if ready == 0 { continue }
                let n = Sys.read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                collected.append(buffer[0..<n])
            }
            close(fd)
            group.leave()
        }
        return collected
    }
}
