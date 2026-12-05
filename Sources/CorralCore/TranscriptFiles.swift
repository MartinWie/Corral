import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// The agents' conversation files on a machine (Claude's `projects/<dir>/<id>.jsonl`, PI's
/// `sessions/<dir>/<file>.jsonl`): what a host's server lists and hands out so the app keeps a copy
/// (`HostMirror`). Only those files: a path is two plain components below its agent's folder.
public struct TranscriptFiles: Sendable {
    public static let agents = ["claude", "pi"]
    /// Files listed at most (newest kept).
    public static let maxFiles = 5000
    /// Bytes a `read` returns at most.
    public static let maxRead = 512 << 10

    public var claude: String
    public var pi: String

    public init(claude: String, pi: String) {
        self.claude = claude
        self.pi = pi
    }

    /// Where the agents keep them for this user (HOME first, CLAUDE_CONFIG_DIR as Claude reads it).
    public static func standard(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> TranscriptFiles {
        let home = Integrations.hostHome(environment).path
        let claude = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? home + "/.claude"
        return TranscriptFiles(claude: claude + "/projects", pi: home + "/.pi/agent/sessions")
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
    public static func isTranscript(_ rel: String) -> Bool {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, rel.utf8.count < 1024, rel.hasSuffix(".jsonl") else { return false }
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
            for dir in dirs where !dir.hasPrefix(".") {
                guard let files = try? fm.contentsOfDirectory(atPath: root + "/" + dir) else { continue }
                for file in files where file.hasSuffix(".jsonl") {
                    let rel = dir + "/" + file
                    guard Self.isTranscript(rel), let st = Self.regularFile(root + "/" + rel) else { continue }
                    out.append(Entry(agent: agent, path: rel, size: Int64(st.st_size), modified: Self.mtime(st), inode: Int64(st.st_ino)))
                }
            }
        }
        out.sort { $0.modified > $1.modified }
        return (Array(out.prefix(Self.maxFiles)), out.count > Self.maxFiles)
    }

    /// The file's absolute path when `rel` names a transcript under `agent`'s folder (symlinks
    /// resolved, still inside it), nil otherwise.
    public func resolve(agent: String, rel: String) -> String? {
        guard Self.isTranscript(rel), let root = root(agent) else { return nil }
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let full = URL(fileURLWithPath: root + "/" + rel).resolvingSymlinksInPath().path
        guard full.hasPrefix(base + "/"), Self.regularFile(full) != nil else { return nil }
        return full
    }

    /// Up to `maxRead` bytes at `offset`, and the file's size and inode then.
    public func read(agent: String, rel: String, offset: Int64, length: Int) -> (data: Data, size: Int64, inode: Int64)? {
        guard offset >= 0, let path = resolve(agent: agent, rel: rel), let st = Self.regularFile(path),
              let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard offset <= Int64(st.st_size) else { return (Data(), Int64(st.st_size), Int64(st.st_ino)) }
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: max(0, min(length, Self.maxRead))) ?? Data()
            return (data, Int64(st.st_size), Int64(st.st_ino))
        } catch { return nil }
    }

    /// Deletes these conversation files (only transcripts under the agents' folders); how many went.
    public func remove(_ files: [(agent: String, rel: String)]) -> Int {
        files.reduce(0) { n, f in
            // The name itself (a link, not what it points to).
            guard resolve(agent: f.agent, rel: f.rel) != nil, let root = root(f.agent) else { return n }
            return unlink(root + "/" + f.rel) == 0 ? n + 1 : n
        }
    }

    static func regularFile(_ path: String) -> stat? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return st
    }

    static func mtime(_ st: stat) -> Double {
#if canImport(Darwin)
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
#else
        Double(st.st_mtim.tv_sec) + Double(st.st_mtim.tv_nsec) / 1e9
#endif
    }
}
