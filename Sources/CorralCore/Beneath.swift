import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Opens a file under a folder one component at a time, never following a symlink (no folder on the way
/// can be swapped for a link between a check and the open), the file itself non-blocking (a FIFO can't
/// hang the caller). `body` gets the file's folder, its name, the file and its stat.
public enum Beneath {
    /// The path with its links followed, for a `root`; nil: nothing is there.
    public static func real(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    public static func open<T>(root: String, parts: [String], _ body: (Int32, String, Int32, stat) -> T?) -> T? {
        guard let name = parts.last, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        var dir = rawOpen(root, flags)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        for part in parts.dropLast() {
            let sub = openat(dir, part, flags)
            guard sub >= 0 else { return nil }
            close(dir)
            dir = sub
        }
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return body(dir, name, fd, st)
    }

    /// Up to `count` bytes of `fd` at `offset` (fewer at its end); nil on a read error.
    public static func read(_ fd: Int32, count: Int, at offset: Int64) -> Data? {
        var data = Data(count: max(0, count))
        let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
        guard n >= 0 else { return nil }
        data.count = n
        return data
    }

    /// Seconds since 1970 of a stat's modification time.
    public static func modified(_ st: stat) -> Double {
        #if canImport(Darwin)
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        #else
        Double(st.st_mtim.tv_sec) + Double(st.st_mtim.tv_nsec) / 1e9
        #endif
    }
}

/// The C `open` (`Beneath.open` shadows it inside the enum).
private func rawOpen(_ path: String, _ flags: Int32) -> Int32 { open(path, flags) }
