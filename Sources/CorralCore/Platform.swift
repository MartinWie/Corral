#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Foundation

// What differs between macOS and Linux (the session server also runs on Linux hosts).

/// libc calls whose names clash with methods in scope.
public enum Sys {
    #if canImport(Darwin)
    public static func close(_ fd: Int32) -> Int32 { Darwin.close(fd) }
    public static func read(_ fd: Int32, _ buf: UnsafeMutableRawPointer?, _ n: Int) -> Int { Darwin.read(fd, buf, n) }
    public static func write(_ fd: Int32, _ buf: UnsafeRawPointer?, _ n: Int) -> Int { Darwin.write(fd, buf, n) }
    public static func connect(_ fd: Int32, _ addr: UnsafePointer<sockaddr>?, _ len: socklen_t) -> Int32 { Darwin.connect(fd, addr, len) }
    public static func listen(_ fd: Int32, _ backlog: Int32) -> Int32 { Darwin.listen(fd, backlog) }
    public static func pipe(_ fds: UnsafeMutablePointer<Int32>) -> Int32 { Darwin.pipe(fds) }
    public static let stream = SOCK_STREAM
    #else
    public static func close(_ fd: Int32) -> Int32 { Glibc.close(fd) }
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
}

/// Calls `handler` on `queue` once `pid` has ended. macOS: a process source. Linux has none: a child is
/// checked without reaping it (`WNOWAIT`), any other process by `kill(pid, 0)`, four times a second.
public final class ExitWatch {
    #if canImport(Darwin)
    private let source: DispatchSourceProcess

    public init(pid: pid_t, queue: DispatchQueue, handler: @escaping () -> Void) {
        source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler(handler: handler)
        source.resume()
    }
    #else
    private let source: DispatchSourceTimer

    public init(pid: pid_t, queue: DispatchQueue, handler: @escaping () -> Void) {
        source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + 0.25, repeating: 0.25, leeway: .milliseconds(50))
        source.setEventHandler { [source] in
            guard Self.ended(pid) else { return }
            source.cancel()
            handler()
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
