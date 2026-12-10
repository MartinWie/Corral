import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#endif

/// The agents' conversation files on a machine (Claude's `projects/<dir>/<id>.jsonl`, PI's
/// `sessions/<dir>/<file>.jsonl`): what a host's server lists and hands out so the app keeps a copy
/// (`HostMirror`). Custom PI session folders store files directly under the root.
public struct TranscriptFiles: Sendable {
    public static let agents = ["claude", "pi"]
    /// Files listed at most (newest kept).
    public static let maxFiles = 5000
    /// Bytes a `read` returns at most.
    public static let maxRead = 512 << 10

    public var claude: String
    public var pi: String

    public var piFlat: Bool

    public init(claude: String, pi: String, piFlat: Bool = false) {
        self.piFlat = piFlat
        self.claude = claude
        self.pi = pi
    }

    /// Where the agents keep them for this user (HOME first, CLAUDE_CONFIG_DIR as Claude reads it).
    public static func standard(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> TranscriptFiles {
        let home = Integrations.hostHome(environment)
        let pi = PiPaths.sessions(home: home) { environment[$0] }
        let claude = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home.path + "/.claude"
        return TranscriptFiles(claude: claude + "/projects", pi: pi.root.path, piFlat: pi.flat)
    }

    public func root(_ agent: String) -> String? {
        switch agent {
        case "claude": claude
        case "pi": pi
        default: nil
        }
    }

    /// `dir/file.jsonl`: no hidden, empty, `.`/`..` or further components. Also what the app accepts
    /// from a host before writing a copy.
    public static func isTranscript(_ rel: String, flat: Bool = false) -> Bool {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == (flat ? 1 : 2), rel.utf8.count < 1024, rel.hasSuffix(".jsonl") else { return false }
        return parts.allSatisfy { p in !p.isEmpty && !p.hasPrefix(".") && !p.contains("\0") }
    }

    public struct Entry: Equatable, Sendable {
        public var agent: String
        public var path: String
        public var size: Int64
        public var modified: Double
        public var inode: Int64

        public init(agent: String, path: String, size: Int64, modified: Double, inode: Int64) {
            self.agent = agent
            self.path = path
            self.size = size
            self.modified = modified
            self.inode = inode
        }

        public var wire: [String: Any] { ["agent": agent, "path": path, "size": size, "modified": modified, "inode": inode] }

        public init?(wire: [String: Any]) {
            guard let agent = wire["agent"] as? String, let path = wire["path"] as? String,
                  let size = (wire["size"] as? NSNumber)?.int64Value, size >= 0 else { return nil }
            self.init(agent: agent, path: path, size: size, modified: (wire["modified"] as? NSNumber)?.doubleValue ?? 0,
                      inode: (wire["inode"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// Every conversation file, newest first; `truncated` past `maxFiles`.
    public func list() -> (entries: [Entry], truncated: Bool) {
        let fm = FileManager.default
        var out: [Entry] = []
        for agent in Self.agents {
            guard let root = root(agent), let dirs = try? fm.contentsOfDirectory(atPath: root) else { continue }
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            let rootFD = open(root, flags)
            guard rootFD >= 0 else { continue }
            defer { close(rootFD) }
            func append(_ rel: String, name: String, in dirFD: Int32) {
                guard Self.isTranscript(rel, flat: agent == "pi" && piFlat) else { return }
                var st = stat()
                if agent == "pi" {
                    let fd = openat(dirFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { return }
                    defer { close(fd) }
                    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, Self.knownPi(st) || Self.piHeader(fd) else { return }
                    Self.notePi(st)
                } else {
                    guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0, st.st_mode & S_IFMT == S_IFREG else { return }
                }
                out.append(Entry(agent: agent, path: rel, size: Int64(st.st_size), modified: Self.mtime(st), inode: Int64(st.st_ino)))
            }
            if agent == "pi" && piFlat {
                for name in dirs { append(name, name: name, in: rootFD) }
            } else {
                for dir in dirs where !dir.hasPrefix(".") {
                    let dirFD = openat(rootFD, dir, flags)
                    guard dirFD >= 0 else { continue }
                    defer { close(dirFD) }
                    guard let files = try? fm.contentsOfDirectory(atPath: root + "/" + dir) else { continue }
                    for file in files where file.hasSuffix(".jsonl") { append(dir + "/" + file, name: file, in: dirFD) }
                }
            }
        }
        out.sort { $0.modified > $1.modified }
        return (Array(out.prefix(Self.maxFiles)), out.count > Self.maxFiles)
    }

    private func withFile<T>(_ agent: String, _ rel: String, _ body: (Int32, String, Int32, stat) -> T?) -> T? {
        guard Self.isTranscript(rel, flat: agent == "pi" && piFlat), let root = root(agent) else { return nil }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC
        var dir = open(root, flags | O_NOFOLLOW)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        let parts = rel.components(separatedBy: "/")
        if parts.count == 2 {
            let sub = openat(dir, parts[0], flags | O_NOFOLLOW)
            guard sub >= 0 else { return nil }
            close(dir)
            dir = sub
        }
        let name = parts.last!
        let fd = openat(dir, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              agent != "pi" || Self.piHeader(fd) else { return nil }
        return body(dir, name, fd, st)
    }

    /// Files whose PI header was seen (device, inode): a header never changes, so listings skip re-reading
    /// it. Only for listing; reads and removals check again. Cleared past `maxFiles` × 2.
    private static let seenPi = Mutex<Set<[Int64]>>([])

    private static func knownPi(_ st: stat) -> Bool { seenPi.withLock { $0.contains([Int64(st.st_dev), Int64(st.st_ino)]) } }

    private static func notePi(_ st: stat) {
        seenPi.withLock {
            if $0.count >= 2 * maxFiles { $0.removeAll() }
            $0.insert([Int64(st.st_dev), Int64(st.st_ino)])
        }
    }

    private static func piHeader(_ fd: Int32) -> Bool {
        var buf = [UInt8](repeating: 0, count: 16 * 1024)
        let n = pread(fd, &buf, buf.count, 0)
        guard n > 0, let end = buf.prefix(n).firstIndex(of: 10),
              let obj = try? JSONSerialization.jsonObject(with: Data(buf[..<end])) as? [String: Any],
              obj["type"] as? String == "session", let id = obj["id"] as? String, !id.isEmpty,
              let cwd = obj["cwd"] as? String, cwd.hasPrefix("/"),
              let timestamp = obj["timestamp"] as? String, !timestamp.isEmpty else { return false }
        return true
    }

    /// Up to `maxRead` bytes at `offset`, and the file's size and inode then.
    public func read(agent: String, rel: String, offset: Int64, length: Int) -> (data: Data, size: Int64, inode: Int64)? {
        guard offset >= 0 else { return nil }
        return withFile(agent, rel) { _, _, fd, st in
            var data = Data(count: max(0, min(length, Self.maxRead)))
            let n = data.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(offset)) }
            guard n >= 0 else { return nil }
            return (data.prefix(n), Int64(st.st_size), Int64(st.st_ino))
        }
    }

    /// Deletes these conversation files (only transcripts under the agents' folders); how many went.
    public func remove(_ files: [(agent: String, rel: String)]) -> Int {
        files.reduce(0) { n, f in
            let removed = withFile(f.agent, f.rel) { dir, name, fd, expected in
                // Claim the directory entry before comparing identities: unlinkat alone
                // could delete a replacement installed after validation.
                let staging = ".corral-forget-" + UUID().uuidString
                guard mkdirat(dir, staging, 0o700) == 0 else { return false }
                defer { _ = unlinkat(dir, staging, AT_REMOVEDIR) }
                let stage = openat(dir, staging, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
                guard stage >= 0 else { return false }
                defer { close(stage) }
                var privateDir = stat()
                guard fstat(stage, &privateDir) == 0, privateDir.st_uid == geteuid(),
                      privateDir.st_mode & 0o077 == 0 else { return false }
                guard renameat(dir, name, stage, "item") == 0 else { return false }
                var actual = stat()
                if fstatat(stage, "item", &actual, AT_SYMLINK_NOFOLLOW) == 0,
                   actual.st_dev == expected.st_dev, actual.st_ino == expected.st_ino,
                   f.agent != "pi" || Self.piHeader(fd), unlinkat(stage, "item", 0) == 0 { return true }
                // Restore without replacing a newer entry. On conflict preserve the claimed item.
                if linkat(stage, "item", dir, name, 0) == 0 { _ = unlinkat(stage, "item", 0) }
                return false
            }
            return n + (removed == true ? 1 : 0)
        }
    }

    static func mtime(_ st: stat) -> Double {
#if canImport(Darwin)
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
#else
        Double(st.st_mtim.tv_sec) + Double(st.st_mtim.tv_nsec) / 1e9
#endif
    }
}
