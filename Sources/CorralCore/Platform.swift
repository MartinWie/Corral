#if canImport(Darwin)
import Darwin
#else
import CorralSys
import Glibc
#endif
import Dispatch
import Foundation

// What differs between macOS and Linux (the session server also runs on Linux hosts).

/// libc calls whose names clash with methods in scope.
public enum Sys {
    #if canImport(Darwin)
    @discardableResult public static func close(_ fd: Int32) -> Int32 { Darwin.close(fd) }
    public static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ n: Int) -> Int { Darwin.read(fd, buf, n) }
    public static func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ n: Int) -> Int { Darwin.write(fd, buf, n) }
    public static func connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 { Darwin.connect(fd, addr, len) }
    public static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 { Darwin.listen(fd, backlog) }
    public static func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32 { Darwin.pipe(fds) }
    public static let stream = SOCK_STREAM
    #else
    @discardableResult public static func close(_ fd: Int32) -> Int32 { Glibc.close(fd) }
    public static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ n: Int) -> Int { Glibc.read(fd, buf, n) }
    public static func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ n: Int) -> Int { Glibc.write(fd, buf, n) }
    public static func connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 { Glibc.connect(fd, addr, len) }
    public static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 { Glibc.listen(fd, backlog) }
    public static func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32 { Glibc.pipe(fds) }
    public static let stream = Int32(SOCK_STREAM.rawValue)
    #endif

    /// No SIGPIPE from writes to this socket. Linux has no option per descriptor: the process ignores it.
    public static func noSigPipe(socket fd: Int32) {
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #else
        _ = ignoreSigPipe
        #endif
    }

    /// The same for a pipe.
    public static func noSigPipe(pipe fd: Int32) {
        #if canImport(Darwin)
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        #else
        _ = ignoreSigPipe
        #endif
    }

    #if !canImport(Darwin)
    private static let ignoreSigPipe: Void = { signal(SIGPIPE, SIG_IGN) }()
    #endif

    /// The uid of the process at the other end of a Unix socket.
    public static func peerUID(_ fd: Int32) -> uid_t? {
        #if canImport(Darwin)
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
        #else
        // struct ucred (pid, uid, gid) and SO_PEERCRED: behind _GNU_SOURCE, so not imported.
        var cred: (pid_t, uid_t, gid_t) = (0, 0, 0)
        var len = socklen_t(MemoryLayout<(pid_t, uid_t, gid_t)>.size)
        return getsockopt(fd, SOL_SOCKET, 17, &cred, &len) == 0 ? cred.1 : nil
        #endif
    }

    /// The process at the other end of a Unix socket.
    public static func peerPID(_ fd: Int32) -> pid_t? {
        #if canImport(Darwin)
        var pid: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        return getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &len) == 0 && pid > 0 ? pid : nil
        #else
        var cred: (pid_t, uid_t, gid_t) = (0, 0, 0)
        var len = socklen_t(MemoryLayout<(pid_t, uid_t, gid_t)>.size)
        return getsockopt(fd, SOL_SOCKET, 17, &cred, &len) == 0 && cred.0 > 0 ? cred.0 : nil
        #endif
    }

    /// The process a `waitid` result is about.
    public static func pid(_ info: siginfo_t) -> pid_t {
        #if canImport(Darwin)
        info.si_pid
        #else
        info._sifields._sigchld.si_pid
        #endif
    }
}

/// posix_spawn's attribute and file-action types (pointers on macOS, structs on Linux) and flags.
public enum Spawn {
    #if canImport(Darwin)
    public typealias Attr = posix_spawnattr_t?
    public typealias Files = posix_spawn_file_actions_t?
    public static func attr() -> Attr { nil }
    public static func files() -> Files { nil }
    public static let setsid: Int16 = 0x0400
    /// Every descriptor not named in the file actions is closed (Apple only).
    public static let cloexecDefault: Int16 = 0x4000
    #else
    public typealias Attr = posix_spawnattr_t
    public typealias Files = posix_spawn_file_actions_t
    public static func attr() -> Attr { posix_spawnattr_t() }
    public static func files() -> Files { posix_spawn_file_actions_t() }
    public static let setsid: Int16 = 0x80
    public static let cloexecDefault: Int16 = 0
    #endif
    /// Descriptors past stdio don't reach the child (Linux; on macOS `cloexecDefault` does it).
    /// Added last: file actions run in order, so a `dup2` from a descriptor past 2 must come first.
    public static func closeInherited(_ files: inout Files) {
        #if !canImport(Darwin)
        posix_spawn_file_actions_addclosefrom_np(&files, 3)
        #endif
    }
    public static let setSigDefault: Int16 = 0x04
    public static let setSigMask: Int16 = 0x08
    public static let setPGroup: Int16 = 0x02

    /// Where a child's stdin, stdout or stderr goes.
    public enum Stdio { case null, fd(Int32) }

    /// posix_spawn with no descriptors inherited but `stdio`, all signals unblocked and at their
    /// defaults (a GCD worker thread blocks most of them). `newSession`: setsid (detached, no
    /// controlling terminal); `ownGroup`: leads its own process group (a timeout kills what it started).
    public static func run(_ path: String, _ args: [String], env: [String: String],
                           stdio: (Stdio, Stdio, Stdio) = (.null, .null, .null),
                           newSession: Bool = false, ownGroup: Bool = false) throws -> pid_t {
        var attr = attr()
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, cloexecDefault | setSigDefault | setSigMask
            | (newSession ? setsid : 0) | (ownGroup ? setPGroup : 0))
        if ownGroup { posix_spawnattr_setpgroup(&attr, 0) }
        var none = sigset_t(), all = sigset_t()
        sigemptyset(&none)
        sigfillset(&all)
        posix_spawnattr_setsigmask(&attr, &none)
        posix_spawnattr_setsigdefault(&attr, &all)
        var files = files()
        posix_spawn_file_actions_init(&files)
        defer { posix_spawn_file_actions_destroy(&files) }
        for (target, io) in [(Int32(0), stdio.0), (1, stdio.1), (2, stdio.2)] {
            switch io {
            case .null: posix_spawn_file_actions_addopen(&files, target, "/dev/null", target == 0 ? O_RDONLY : O_WRONLY, 0)
            case .fd(let fd): posix_spawn_file_actions_adddup2(&files, fd, target)
            }
        }
        closeInherited(&files)
        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, path, &files, &attr, argv, envp)
        guard rc == 0 else { throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO) }
        return pid
    }
}

/// Calls `handler` on `queue` once `pid` has ended. macOS: a process source. Linux has none: a child is
/// checked without reaping it (`WNOWAIT`), any other process by `kill(pid, 0)`, four times a second.
public final class ExitWatch {
    #if canImport(Darwin)
    private let source: DispatchSourceProcess

    /// Also fires for a process gone before the source existed (libdispatch reports ESRCH as an exit).
    public init(pid: pid_t, queue: DispatchQueue, handler: @escaping () -> Void) {
        source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler(handler: handler)
        source.resume()
    }
    #else
    private let source: DispatchSourceProtocol

    /// A pidfd turns readable when its process ends (Linux 5.3); else (older kernel) a poll 4 times a second.
    public init(pid: pid_t, queue: DispatchQueue, handler: @escaping () -> Void) {
        if case let fd = corral_pidfd_open(pid), fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let s = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            s.setEventHandler { [s] in
                s.cancel()
                handler()
            }
            s.setCancelHandler { close(fd) }
            source = s
        } else {
            let s = DispatchSource.makeTimerSource(queue: queue)
            s.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
            s.setEventHandler { [s] in
                guard Self.ended(pid) else { return }
                s.cancel()
                handler()
            }
            source = s
        }
        source.resume()
    }

    private static func ended(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        if waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 { return Sys.pid(info) == pid }
        // Not our child (ECHILD): gone once no such process exists.
        return kill(pid, 0) != 0 && errno == ESRCH
    }
    #endif

    public func cancel() { source.cancel() }

    deinit { source.cancel() }
}

#if !canImport(ObjectiveC)
/// Foundation on Linux has no autorelease pools.
@inlinable public func autoreleasepool<T>(invoking body: () throws -> T) rethrows -> T { try body() }
#endif
