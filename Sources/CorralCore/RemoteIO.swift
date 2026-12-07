import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Bounded request/reply chunks on the existing host connection. The Mac never serves local files
/// or opens a forward on behalf of a remote request. The CLI owns all local file and socket handles.
public enum RemoteIO {
    public static let feature = "remote-io"
    public static let chunk = 64 * 1024
    public static let limit = 16
    public static let lease: TimeInterval = 30

    public struct Failure: LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    static func systemError(_ operation: String) -> Failure {
        Failure("\(operation): \(String(cString: strerror(errno)))")
    }

    public static func port(_ value: Int?) -> UInt16? {
        guard let value, value > 0 else { return nil }
        return UInt16(exactly: value)
    }

    public static func payload(_ value: Any?) throws -> Data {
        guard let text = value as? String, text.utf8.count <= (chunk + 2) / 3 * 4,
              let data = Data(base64Encoded: text), data.count <= chunk else { throw Failure("Invalid transfer chunk") }
        return data
    }

    /// Nonblocking for sockets. A nil result means try again; empty data means EOF.
    public static func readChunk(_ fd: Int32) throws -> Data? {
        var data = Data(count: chunk)
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n >= 0 { data.count = n; return data }
        if errno == EAGAIN || errno == EINTR { return nil }
        throw systemError("Read")
    }

    public static func writeChunk(_ data: Data, to fd: Int32, socket: Bool = false) throws -> Int {
        guard !data.isEmpty else { return 0 }
        let n = data.withUnsafeBytes {
            #if os(Linux)
            if socket { return send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            #endif
            return write(fd, $0.baseAddress, $0.count)
        }
        if n >= 0 { return n }
        if errno == EINTR || errno == EAGAIN { return 0 }
        throw systemError("Write")
    }

    public static func source(_ path: String) throws -> FileHandle {
        guard !path.contains("\0") else { throw Failure("Invalid path") }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw systemError("Open source") }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw Failure("The source must be a regular file (not a symlink)")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Stage in the destination directory; publish atomically without replacing an existing entry.
    public final class Destination {
        private let directory: FileHandle
        private let name: String
        private let staging = ".corral-copy-\(UUID().uuidString)"
        private let file: FileHandle

        public init(_ path: String, leaf: String) throws {
            guard !path.isEmpty, !path.contains("\0"), !leaf.isEmpty, !leaf.contains("/"), !leaf.contains("\0"),
                  leaf != ".", leaf != ".." else { throw Failure("Invalid destination path") }
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
            var dir = open(path, flags)
            if dir >= 0 {
                name = leaf
            } else {
                guard !path.hasSuffix("/"), errno == ENOENT || errno == ENOTDIR else { throw systemError("Open destination directory") }
                let parent = (path as NSString).deletingLastPathComponent
                dir = open(parent.isEmpty ? "." : parent, flags)
                guard dir >= 0 else { throw systemError("Open destination directory") }
                name = (path as NSString).lastPathComponent
            }
            directory = FileHandle(fileDescriptor: dir, closeOnDealloc: true)
            var info = stat()
            guard fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 else { throw Failure("Destination already exists") }
            guard errno == ENOENT else { throw systemError("Check destination") }
            let fd = openat(dir, staging, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw systemError("Create temporary file") }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }

        deinit { _ = unlinkat(directory.fileDescriptor, staging, 0) }

        public func append(_ data: Data) throws { try file.write(contentsOf: data) }
        public func commit() throws {
            try file.close()
            let dir = directory.fileDescriptor
            guard linkat(dir, staging, dir, name, 0) == 0 else { throw systemError("Publish destination") }
        }
    }

    /// Nonblocking IPv4 TCP, always 127.0.0.1, on either end of a forward. No address is supplied by users or peers.
    public final class Socket {
        public let fd: Int32
        public var connecting = false

        private init(_ fd: Int32) throws {
            guard fd >= 0 else { throw systemError("Socket") }
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
                let error = systemError("Configure socket"); close(fd); throw error
            }
            #if !os(Linux)
            var one: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
                let error = systemError("Configure socket"); close(fd); throw error
            }
            #endif
            self.fd = fd
        }

        deinit { close(fd) }

        public static func loopback(port: UInt16, listening: Bool) throws -> Socket {
            #if os(Linux)
            let type = Int32(SOCK_STREAM.rawValue)
            #else
            let type = SOCK_STREAM
            #endif
            let s = try Socket(socket(AF_INET, type, 0))
            var address = sockaddr_in()
            #if !os(Linux)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
            let n = socklen_t(MemoryLayout.size(ofValue: address))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    listening ? bind(s.fd, $0, n) : connect(s.fd, $0, n)
                }
            }
            if listening {
                guard result == 0, listen(s.fd, Int32(limit)) == 0 else { throw systemError("Listen on localhost:\(port)") }
            } else if result != 0 {
                guard errno == EINPROGRESS else { throw systemError("Connect to localhost:\(port)") }
                s.connecting = true
            }
            return s
        }

        var localPort: UInt16 {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            return result == 0 ? UInt16(bigEndian: address.sin_port) : 0
        }

        public func accepted() throws -> Socket? {
            let client = accept(fd, nil, nil)
            if client < 0 && (errno == EAGAIN || errno == EINTR) { return nil }
            return try Socket(client)
        }

        func waitReadable(milliseconds: Int32) throws {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            if poll(&p, 1, milliseconds) < 0 && errno != EINTR { throw systemError("Wait for socket") }
        }

        public func ready() throws -> Bool {
            guard connecting else { return true }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let n = poll(&p, 1, 0)
            if n == 0 || (n < 0 && errno == EINTR) { return false }
            var error: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard n > 0, getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) == 0 else { throw systemError("Connect") }
            guard error == 0 else { throw Failure("Connect: \(String(cString: strerror(error)))") }
            connecting = false
            return true
        }

        public func endWriting() { _ = shutdown(fd, Int32(SHUT_WR)) }
    }
}
