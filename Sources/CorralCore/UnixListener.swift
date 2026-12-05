import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// A listening Unix socket (`UnixSocket.listen`: 0600, never another process's path) that hands over
/// connections from this user's processes only, close-on-exec and without SIGPIPE. Same-uid is the
/// trust boundary of every Corral socket, so the check lives here and nowhere else.
public final class UnixListener {
    public let path: String
    private var source: DispatchSourceRead?
    private var bound: UnixSocket.Bound?

    public init(path: String) { self.path = path }

    deinit { stop() }

    /// `accepted` gets each connection on `queue` and owns its fd, set to `nonBlocking` either way (BSD's
    /// accept inherits the listener's O_NONBLOCK, Linux's doesn't: never rely on what it gave).
    public func start(queue: DispatchQueue, nonBlocking: Bool, accepted: @escaping (Int32) -> Void) throws {
        guard source == nil else { return }
        let (fd, bound) = try UnixSocket.listen(at: path)
        self.bound = bound
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler {
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { return }
                guard Sys.peerUID(client) == getuid() else { close(client); continue }
                _ = fcntl(client, F_SETFD, FD_CLOEXEC)
                Sys.noSigPipe(socket: client)
                let flags = fcntl(client, F_GETFL)
                _ = fcntl(client, F_SETFL, nonBlocking ? flags | O_NONBLOCK : flags & ~O_NONBLOCK)
                accepted(client)
            }
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        source = src
    }

    /// Stops listening; the socket file goes only while it is still the one bound here.
    public func stop() {
        source?.cancel()
        source = nil
        UnixSocket.remove(path, bound)
        bound = nil
    }

    /// Listening, and `path` still leads here (not removed or taken over by another process).
    public var isReachable: Bool { source != nil && UnixSocket.isBound(path, bound) }
}
