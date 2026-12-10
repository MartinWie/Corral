#if canImport(Darwin)
// App only: the session server builds for Linux without it.
import Foundation

/// This Mac's copy of a host's agent conversations (`TranscriptFiles` there), kept so they stay
/// searchable and can be continued here once the host is gone. Files only grow on the host, so each
/// pass fetches what was appended; one rewritten (another inode, or shorter) is fetched again whole.
/// Not thread-safe: one sync at a time per host (`HostMirrorSync`), off the main thread.
public final class HostMirror {
    public let dir: URL
    public private(set) var state: State

    public struct State: Codable, Equatable, Sendable {
        /// The host's folders, for the conversations' paths there (PI resumes by file).
        public var claude: String?
        public var pi: String?
        /// Missing only in state written before roots were namespaced.
        var piLayout: PiLayout?
        /// Local relative path → what was copied of it.
        public var files: [String: Copied] = [:]
        /// The last pass left something out for the size limit.
        public var full: Bool?
    }

    /// What this copy holds, for Settings › Servers.
    public struct Usage: Equatable, Sendable {
        public var full: Bool
        /// Bytes copied from PI folders the host no longer uses (`deleteOldCopies`).
        public var old: Int64
    }

    public var usage: Usage {
        Usage(full: state.full == true, old: state.files.filter { isOld($0.key) }.values.reduce(0) { $0 + $1.size })
    }

    private func isOld(_ key: String) -> Bool {
        (key.hasPrefix("pi/") || key.hasPrefix("pi-roots/")) && !key.hasPrefix(piNamespace + "/")
    }

    /// Deletes the copies of PI folders the host no longer uses (asked by the user); returns their folders,
    /// symlinks resolved while they still exist, so the index forgets them.
    @discardableResult
    public func deleteOldCopies() -> [URL] {
        var folders = Set<String>()
        for key in state.files.keys where isOld(key) {
            folders.insert(key.hasPrefix("pi/") ? "pi" : key.split(separator: "/").prefix(2).joined(separator: "/"))
        }
        state.files = state.files.filter { !isOld($0.key) }
        // As named and resolved (realpath, not resolvingSymlinksInPath: that one drops /private): the
        // index has whichever its walk saw.
        let urls = folders.sorted().flatMap { f -> [URL] in
            let url = dir.appendingPathComponent(f)
            let real = URL(fileURLWithPath: PiPaths.canonical(url.path))
            return real == url ? [url] : [url, real]
        }
        for f in folders { try? FileManager.default.removeItem(at: dir.appendingPathComponent(f)) }
        state.full = nil
        save()
        return urls
    }

    struct PiLayout: Codable, Equatable, Sendable {
        /// Leave old files in place: the index stores their absolute source paths and offsets.
        var legacyRoot: String?
    }

    public struct Copied: Codable, Equatable, Sendable {
        public var inode: Int64
        public var size: Int64
    }

    /// Part of a file still to fetch.
    public struct Need: Equatable, Sendable {
        public var agent: String
        public var path: String
        public var offset: Int64
        /// Up to where the listing had it (a file still growing is fetched further next time).
        public var size: Int64
        public var inode: Int64
    }

    private var piNamespace = "pi"

    public init(dir: URL) {
        self.dir = dir
        state = (try? Data(contentsOf: dir.appendingPathComponent("state.json")))
            .flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        if state.piLayout == nil { state.piLayout = PiLayout(legacyRoot: state.pi) }
        selectPi(state.pi)
    }

    private func selectPi(_ root: String?) {
        state.pi = root
        if let root, root != state.piLayout?.legacyRoot {
            piNamespace = "pi-roots/" + SHA256Digest.hex(Array(root.utf8))
        } else {
            piNamespace = "pi"
        }
    }

    private func key(_ agent: String, _ path: String) -> String {
        (agent == "pi" ? piNamespace : agent) + "/" + path
    }

    public var claudeRoot: URL { dir.appendingPathComponent("claude") }
    public var piRoot: URL { dir.appendingPathComponent(piNamespace) }

    public func local(_ agent: String, _ path: String) -> URL? {
        guard TranscriptFiles.isTranscript(path, flat: agent == "pi" && !path.contains("/")) else { return nil }
        switch agent {
        case "claude": return claudeRoot.appendingPathComponent(path)
        case "pi": return piRoot.appendingPathComponent(path)
        default: return nil
        }
    }

    /// What a listing has that isn't here yet; records the host's folders.
    /// A file past this isn't copied (a host can't fill this Mac's disk).
    public static let maxFile: Int64 = 512 << 20
    /// What a listing has that isn't here yet; records the host's folders. A complete listing also
    /// drops what the host no longer has from the state (the copies stay).
    /// `limit`: bytes copied per host at most, nil for no limit.
    public func plan(claude: String?, pi: String?, files: [TranscriptFiles.Entry], complete: Bool = false,
                     limit: Int64? = nil) -> [Need] {
        state.claude = claude ?? state.claude
        if let pi, pi != state.pi { selectPi(pi) }
        if complete {
            let listed = Set(files.map { key($0.agent, $0.path) })
            state.files = state.files.filter { path, _ in
                listed.contains(path) || !(path.hasPrefix("claude/") || path.hasPrefix(piNamespace + "/"))
            }
        }
        var budget = limit.map { $0 - state.files.values.reduce(0) { $0 + $1.size } } ?? .max
        // This Mac's file names ignore case: two names that differ only so would share one copy.
        var names: Set<String> = []
        var full = false
        defer { state.full = full ? true : nil }
        return files.compactMap { e in
            let key = key(e.agent, e.path)
            guard local(e.agent, e.path) != nil, e.size <= Self.maxFile, names.insert(key.lowercased()).inserted else { return nil }
            let have = state.files[key]
            if let have, have.inode == e.inode, have.size == e.size { return nil }
            // Nothing in it yet: noted, so it isn't planned again.
            if e.size == 0 { state.files[key] = Copied(inode: e.inode, size: 0); return nil }
            let offset = have.map { $0.inode == e.inode && $0.size < e.size ? $0.size : 0 } ?? 0
            guard e.size - offset <= budget else { full = true; return nil }
            budget -= e.size - offset
            return Need(agent: e.agent, path: e.path, offset: offset, size: e.size, inode: e.inode)
        }
    }

    /// Writes `data` at `offset` (0 starts the file over). False when the host's file changed under it
    /// (another inode): fetched whole next time.
    @discardableResult
    public func write(_ need: Need, offset: Int64, data: Data, inode: Int64) -> Bool {
        let key = key(need.agent, need.path)
        guard let url = local(need.agent, need.path) else { return false }
        guard inode == need.inode else {
            state.files[key] = nil
            return false
        }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if offset == 0 || !fm.fileExists(atPath: url.path) {
                guard offset == 0 else { state.files[key] = nil; return false }
                // A new file, not one truncated: the index takes another inode as rewritten.
                try? fm.removeItem(at: url)
                try Data().write(to: url)
            }
            let h = try FileHandle(forWritingTo: url)
            defer { try? h.close() }
            try h.truncate(atOffset: UInt64(offset))
            try h.write(contentsOf: data)
            state.files[key] = Copied(inode: inode, size: offset + Int64(data.count))
            return true
        } catch {
            state.files[key] = nil
            return false
        }
    }

    public func save() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(state) { try? data.write(to: dir.appendingPathComponent("state.json"), options: .atomic) }
    }
}
#endif
