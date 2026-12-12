#if canImport(Darwin)
// App only: the session server builds for Linux without it.
import Foundation

public struct SearchSnippet: Equatable, Sendable {
    public var role: String
    /// Matched terms are wrapped in \u{1} ... \u{2}.
    public var text: String
    public var date: Date?
}

/// One session in depth, for the search preview: when it ran and every matching message in order.
public struct SearchDetail: Equatable, Sendable {
    public var created: Date?
    public var updated: Date?
    /// All matching messages (`matches` holds the first `limit` of them, chronologically).
    public var total: Int
    public var matches: [SearchSnippet]
    /// Messages indexed: the user's prompts and the agent's replies.
    public var prompts: Int
    public var replies: Int

    public init(created: Date? = nil, updated: Date? = nil, total: Int = 0, matches: [SearchSnippet] = [],
                prompts: Int = 0, replies: Int = 0) {
        self.created = created
        self.updated = updated
        self.total = total
        self.matches = matches
        self.prompts = prompts
        self.replies = replies
    }
}

public struct SearchHit: Equatable, Sendable {
    public var key: String
    public var agent: AgentKind
    /// Agent session id (Claude/OpenCode), session file (PI) or Corral session UUID (shell scrollback).
    public var sessionId: String
    public var cwd: String
    public var title: String
    public var updated: Date?
    public var snippets: [SearchSnippet]
    /// Messages in the session that match the query (0 for the recent list).
    public var matchCount: Int = 0
    /// When the session started (its first indexed message).
    public var created: Date?
    /// The saved host a Corral session ran on (set by the app, not the index): its name, for display.
    public var server: String?
    public var hostId: UUID?
    /// The host a copied conversation came from (`HostMirror`), set by the index.
    public var origin: UUID?

    /// Display-only application icon selected from the matching workspace record.
    public var appIcon: String?

    public var matchingTranscriptKey: String {
        SessionRecord.transcriptKey(agent: agent, id: sessionId, host: origin)
    }

    public var corralSessionId: UUID? {
        key.hasPrefix("corral:") ? UUID(uuidString: sessionId) : nil
    }
}

/// SQLite FTS5 index over agent transcripts and closed shell scrollback.
/// All work happens on a private serial queue; callbacks arrive on the main queue.
public final class SearchIndex {
    public let path: String
    /// Writer queue (indexing). Searches use their own connection and queue so they never
    /// wait behind a long index run; WAL lets the reader see committed batches.
    let queue = DispatchQueue(label: "corral.index", qos: .utility)
    let readQueue = DispatchQueue(label: "corral.search", qos: .userInitiated)
    var db: SQLiteDB?
    var readDB: SQLiteDB?
    public private(set) var lastError: String?
    /// The last Claude pass failed: the next walks every transcript instead of only the changed ones.
    private var claudeFailed = false
    /// Corral names given before their conversation was indexed, applied once it is. Writer queue.
    private var pendingNames: [String: String] = [:]
    static let maxPendingNames = 256
    /// Read size for streaming transcripts (tests shrink it to exercise chunk boundaries).
    var chunkSize = 4 << 20
    public var onIndexed: (() -> Void)?

    public init(path: String = CorralPaths.index.path) {
        self.path = path
    }

    /// Legacy mirrors shared local keys. A single source can move intact; mixed rows must
    /// be reconstructed from each physical transcript, even if its host is now offline.
    /// One key failing is logged and skipped: it never keeps the index from opening.
    private func migrateMirrorKeys(_ db: SQLiteDB, mirrorRoot: URL) {
        var legacy: [(String, UUID, AgentKind, String, Double)] = []
        do {
            try db.prepare("SELECT key, host, agent, session_id, COALESCE(indexed, updated, 0) FROM sessions WHERE host IS NOT NULL AND (key LIKE 'pi:%' OR key LIKE 'claude:%')").rows { r in
                if let key = r.string(0), let host = UUID(uuidString: r.string(1) ?? ""),
                   let agent = AgentKind(rawValue: r.string(2) ?? ""), let id = r.string(3) {
                    legacy.append((key, host, agent, id, r.double(4)))
                }
            }
        } catch { return Diag.log("Corral index: mirror keys: \(error)") }
        let prefix = mirrorRoot.resolvingSymlinksInPath().path + "/"
        func origin(_ file: URL) -> UUID? {
            let path = file.resolvingSymlinksInPath().path
            return path.hasPrefix(prefix) ? path.dropFirst(prefix.count).split(separator: "/").first.flatMap { UUID(uuidString: String($0)) } : nil
        }
        for (old, host, agent, id, indexed) in legacy {
            do {
                try db.transaction {
                    var files: [(URL, Int64)] = []
                    try db.cached("SELECT path, offset FROM sources WHERE session_key = ?").bind(old).rows {
                        if let path = $0.string(0) { files.append((URL(fileURLWithPath: path), $0.int(1))) }
                    }
                    if files.count <= 1 {
                        // A local source keeps its key (this Mac's); a mirrored one moves under its host.
                        let from = files.first.map { origin($0.0) } ?? host
                        guard let from else {
                            try db.cached("UPDATE sessions SET host = NULL WHERE key = ?").bind(old).run()
                            return
                        }
                        let key = SessionRecord.scopedKey(old, host: from)
                        var taken = false
                        try db.cached("SELECT 1 FROM sessions WHERE key = ?").bind(key).rows { _ in taken = true }
                        if taken {
                            // Already indexed under the new key (an older build wrote the old one again): drop the copy.
                            try Self.deleteDocs(db: db, key: old)
                            try db.cached("DELETE FROM sources WHERE session_key = ?").bind(old).run()
                            try db.cached("DELETE FROM sessions WHERE key = ?").bind(old).run()
                            return
                        }
                        try db.cached("UPDATE sessions SET key = ? WHERE key = ?").bind(key, old).run()
                        try db.cached("UPDATE doc_map SET session_key = ? WHERE session_key = ?").bind(key, old).run()
                        try db.cached("UPDATE sources SET session_key = ? WHERE session_key = ?").bind(key, old).run()
                        return
                    }
                    try Self.deleteDocs(db: db, key: old)
                    try db.cached("DELETE FROM sources WHERE session_key = ?").bind(old).run()
                    try db.cached("DELETE FROM sessions WHERE key = ?").bind(old).run()
                    for (file, offset) in files {
                        try TranscriptIndexer.indexJSONL(db: db, file: file, agent: agent, sessionId: id, chunkSize: chunkSize, host: origin(file))
                        // Replaying unchanged bytes isn't new activity for discovery.
                        try db.cached("UPDATE sessions SET indexed = ? WHERE key = (SELECT session_key FROM sources WHERE path = ? AND offset = ?)")
                            .bind(indexed, file.path, offset).run()
                    }
                }
            } catch {
                Diag.log("Corral index: mirror key \(old): \(error)")
            }
        }
    }

    /// Once: this Mac's PI rows under their canonical paths (`PiPaths.canonical`), as the walk now
    /// indexes them; else a symlinked PI folder's conversations would be indexed a second time.
    private func canonicalizePiKeys(_ db: SQLiteDB) {
        var done = false
        try? db.prepare("SELECT 1 FROM meta WHERE k = 'pi_canonical'").rows { _ in done = true }
        guard !done else { return }
        var rows: [(String, String)] = []
        try? db.prepare("SELECT key, session_id FROM sessions WHERE host IS NULL AND key LIKE 'pi:%'").rows {
            if let k = $0.string(0), let id = $0.string(1) { rows.append((k, id)) }
        }
        for (old, id) in rows {
            let canonical = PiPaths.canonical(id), key = "pi:" + canonical
            guard key != old else { continue }
            do {
                try db.transaction {
                    var taken = false
                    try db.cached("SELECT 1 FROM sessions WHERE key = ?").bind(key).rows { _ in taken = true }
                    if taken {
                        try Self.deleteDocs(db: db, key: old)
                        try db.cached("DELETE FROM sources WHERE session_key = ?").bind(old).run()
                        try db.cached("DELETE FROM sessions WHERE key = ?").bind(old).run()
                        return
                    }
                    try db.cached("UPDATE sessions SET key = ?, session_id = ? WHERE key = ?").bind(key, canonical, old).run()
                    try db.cached("UPDATE doc_map SET session_key = ? WHERE session_key = ?").bind(key, old).run()
                    var paths: [String] = []
                    try db.cached("SELECT path FROM sources WHERE session_key = ?").bind(old).rows { if let p = $0.string(0) { paths.append(p) } }
                    for path in paths {
                        try db.cached("UPDATE OR REPLACE sources SET path = ?, session_key = ? WHERE path = ?")
                            .bind(PiPaths.canonical(path), key, path).run()
                    }
                }
            } catch {
                Diag.log("Corral index: pi key \(old): \(error)")
            }
        }
        try? db.exec("INSERT OR REPLACE INTO meta(k, v) VALUES ('pi_canonical', '1')")
    }

    /// `PiPaths.canonical` of each path off the main thread, the changed ones on main; ahead of refreshes
    /// queued after it, so their results never meet the old spellings.
    public func canonicalPiPaths(_ paths: [String], completion: @escaping ([String: String]) -> Void) {
        queue.async {
            var changed: [String: String] = [:]
            for p in paths { let c = PiPaths.canonical(p); if c != p { changed[p] = c } }
            DispatchQueue.main.async { completion(changed) }
        }
    }

    /// Opens (and migrates) the index. Synchronous so callers know whether search works.
    public func open(mirrorRoot: URL? = nil) throws {
        try queue.sync {
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let db = try SQLiteDB(path: path)
            try db.exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT);
            CREATE TABLE IF NOT EXISTS sources(path TEXT PRIMARY KEY, session_key TEXT, offset INTEGER, inode INTEGER);
            CREATE INDEX IF NOT EXISTS sources_session ON sources(session_key);
            CREATE TABLE IF NOT EXISTS sessions(
                key TEXT PRIMARY KEY, agent TEXT, session_id TEXT, cwd TEXT,
                title_custom TEXT, title_ai TEXT, first_prompt TEXT,
                created REAL, updated REAL, title_agent TEXT, host TEXT, indexed REAL);
            CREATE TABLE IF NOT EXISTS doc_map(id INTEGER PRIMARY KEY, session_key TEXT NOT NULL, role TEXT, ts REAL);
            CREATE INDEX IF NOT EXISTS doc_map_session ON doc_map(session_key, role);
            CREATE VIRTUAL TABLE IF NOT EXISTS docs USING fts5(text, tokenize='unicode61 remove_diacritics 2');
            """)
            var columns: Set<String> = []
            try db.prepare("PRAGMA table_info(sessions)").rows { if let c = $0.string(1) { columns.insert(c) } }
            let hasAgentTitle = columns.contains("title_agent")
            if !columns.contains("host") { try db.exec("ALTER TABLE sessions ADD COLUMN host TEXT") }
            if !columns.contains("indexed") { try db.exec("ALTER TABLE sessions ADD COLUMN indexed REAL") }
            if !hasAgentTitle {
                try db.transaction {
                    try db.exec("ALTER TABLE sessions ADD COLUMN title_agent TEXT")
                    try db.exec("INSERT OR REPLACE INTO meta(k, v) VALUES ('agent_names', 'backfill')")
                }
            }
            var hasPiSearch = false
            try db.prepare("PRAGMA table_info(sources)").rows { if $0.string(1) == "pi_search" { hasPiSearch = true } }
            if !hasPiSearch { try db.exec("ALTER TABLE sources ADD COLUMN pi_search INTEGER NOT NULL DEFAULT 0") }
            self.db = db
        }
        // Off the caller's thread (a legacy mirror replays whole transcripts); refreshes queue behind it.
        let mirrors = mirrorRoot ?? URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("hosts")
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            self.migrateMirrorKeys(db, mirrorRoot: mirrors)
            self.canonicalizePiKeys(db)
        }
        // Before any refresh (same serial queue), so the first name sync sees every conversation's name.
        queue.async { [weak self] in
            guard let db = self?.db else { return }
            var pending = false
            try? db.prepare("SELECT 1 FROM meta WHERE k = 'agent_names'").rows { _ in pending = true }
            guard pending else { return }
            do {
                try TranscriptIndexer.backfillAgentNames(db: db)
                try db.exec("DELETE FROM meta WHERE k = 'agent_names'")
            } catch {
                Diag.log("Corral index: agent names: \(error)")
            }
        }
        try readQueue.sync {
            readDB = try SQLiteDB(path: path)
            try readDB?.exec("PRAGMA query_only = ON;")
        }
    }

    // MARK: Indexing

    public struct Roots: Sendable {
        public var claudeProjects: URL
        public var opencodeDB: URL
        public var piSessions: URL
        public var codexSessions: URL?
        public var piFlat = false

        public init(claudeProjects: URL, opencodeDB: URL, piSessions: URL) {
            self.claudeProjects = claudeProjects
            self.opencodeDB = opencodeDB
            self.piSessions = piSessions
        }

        public static var standard: Roots {
            standard(home: Integrations.hostHome(ProcessInfo.processInfo.environment)) { ShellEnvironment.value($0) }
        }

        static func standard(home: URL, value: (String) -> String?) -> Roots {
            let pi = PiPaths.sessions(home: home, value: value)
            let claudeDir = value("CLAUDE_CONFIG_DIR")
                .map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
            let xdgData = value("XDG_DATA_HOME")
                .map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".local/share")
            var roots = Roots(
                claudeProjects: claudeDir.appendingPathComponent("projects"),
                opencodeDB: xdgData.appendingPathComponent("opencode/opencode.db"),
                piSessions: pi.root)
            roots.codexSessions = CodexPaths.home(home, value: value).appendingPathComponent("sessions")
            roots.piFlat = pi.flat
            return roots
        }
    }

    public enum Source: Sendable { case claude, opencode, pi, codex }

    /// Incrementally indexes the given sources (all by default).
    /// `claudeChanged`: paths FSEvents reported under the Claude root (nil: walk every transcript).
    public func refresh(_ sources: Set<Source> = [.claude, .opencode, .pi, .codex], roots: Roots = .standard,
                        claudeChanged: [String]? = nil, codexChanged: [String]? = nil, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, let db = self.db else {
                DispatchQueue.main.async { completion?() }
                return
            }
            var errors: [String] = []
            func independently(_ work: () throws -> Void) {
                do { try work() } catch { errors.append(String(describing: error)) }
            }
            if sources.contains(.claude) {
                do {
                    try TranscriptIndexer.indexClaude(db: db, root: roots.claudeProjects, changed: self.claudeFailed ? nil : claudeChanged,
                                                      chunkSize: self.chunkSize)
                    self.claudeFailed = false
                } catch {
                    self.claudeFailed = true
                    errors.append(String(describing: error))
                }
            }
            independently {
                if sources.contains(.opencode) { try TranscriptIndexer.indexOpenCode(db: db, dbURL: roots.opencodeDB) }
            }
            independently {
                if sources.contains(.codex), let root = roots.codexSessions {
                    try TranscriptIndexer.indexCodex(db: db, root: root, changed: codexChanged, chunkSize: self.chunkSize)
                }
            }
            independently {
                if sources.contains(.pi) {
                    let root = URL(fileURLWithPath: PiPaths.canonical(roots.piSessions.path))
                    try TranscriptIndexer.indexPi(db: db, root: root, flat: roots.piFlat, chunkSize: self.chunkSize)
                }
            }
            self.applyPendingNames(db)
            self.lastError = errors.isEmpty ? nil : errors.joined(separator: "; ")
            if let error = self.lastError { Diag.log("Corral index: \(error)") }
            DispatchQueue.main.async {
                completion?()
                self.onIndexed?()
            }
        }
    }

    /// Indexes a host's copied conversations (`HostMirror`), marked as `host`'s; PI's under their path there.
    public func refreshMirror(claude: URL, pi: URL, piRemote: String?, host: UUID, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return DispatchQueue.main.async { completion?() } }
            do {
                try TranscriptIndexer.indexClaude(db: db, root: claude, chunkSize: self.chunkSize, host: host)
                if let piRemote {
                    try TranscriptIndexer.indexPi(db: db, root: pi, chunkSize: self.chunkSize, host: host, remoteRoot: piRemote)
                }
            } catch {
                Diag.log("Corral index mirror: \(error)")
            }
            self.applyPendingNames(db)
            DispatchQueue.main.async {
                completion?()
                self.onIndexed?()
            }
        }
    }

    /// A watermark kept as a `Date` comes back a little off: what lies this close to it counts as seen.
    public static let foundSlack = 0.0001

    /// Agent conversations of `host` (nil: this Mac's) indexed after `after`, with when each was
    /// indexed: candidates for Closed. On the writer queue, so after the refresh that queued it.
    /// `also`: keys returned whenever indexed. Completion on main; nil when the index can't be read.
    public func conversations(host: UUID?, indexedAfter after: Double?, also: [String] = [], completion: @escaping ([(hit: SearchHit, indexed: Double)]?) -> Void) {
        let lower = (after ?? -1) + Self.foundSlack
        queue.async { [weak self] in
            var out: [(SearchHit, Double)] = []
            let ok = (try? self?.db?.prepare("""
            SELECT key, agent, session_id, cwd, title_custom, title_ai, first_prompt, updated, created, host,
                   COALESCE(indexed, updated, 0) AS at FROM sessions
            WHERE key NOT LIKE 'corral:%' AND agent IN ('claude', 'pi', 'opencode', 'codex') AND \(host == nil ? "host IS NULL" : "host = ?")
              AND (at > ?\(also.isEmpty ? "" : " OR key IN (" + Array(repeating: "?", count: also.count).joined(separator: ",") + ")")) ORDER BY updated
            """).bindAll((host.map { [$0.uuidString] as [Any?] } ?? []) + [lower] + also).rows { out.append((Self.hit(from: $0), $0.double(10))) }) != nil
            DispatchQueue.main.async { completion(ok ? out.map { (hit: $0.0, indexed: $0.1) } : nil) }
        }
    }

    /// One indexed session by key; completion on main.
    public func lookup(key: String, completion: @escaping (SearchHit?) -> Void) {
        readQueue.async { [weak self] in
            var hit: SearchHit?
            try? self?.readDB?.prepare("SELECT key, agent, session_id, cwd, title_custom, title_ai, first_prompt, updated, created, host FROM sessions WHERE key = ?")
                .bind(key).rows { hit = Self.hit(from: $0) }
            DispatchQueue.main.async { completion(hit) }
        }
    }

    /// Takes a host's copied conversations out of search (and their read offsets).
    public func removeHost(_ host: UUID) {
        queue.async { [weak self] in
            guard let db = self?.db else { return }
            do {
                try db.transaction {
                    var keys: [String] = []
                    try db.prepare("SELECT key FROM sessions WHERE host = ?").bind(host.uuidString).rows { if let k = $0.string(0) { keys.append(k) } }
                    for key in keys {
                        try Self.deleteDocs(db: db, key: key)
                        try db.cached("DELETE FROM sources WHERE session_key = ?").bind(key).run()
                    }
                    try db.prepare("DELETE FROM sessions WHERE host = ?").bind(host.uuidString).run()
                }
            } catch {
                Diag.log("Corral index remove host: \(error)")
            }
        }
    }

    /// Forgets what was indexed from files in `folders` (copies the user deleted).
    public func forgetSources(under folders: [URL], completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            defer { DispatchQueue.main.async { completion?() } }
            guard let db = self?.db else { return }
            do {
                try db.transaction {
                    var keys = Set<String>()
                    for folder in folders {
                        for prefix in Set([folder.path, folder.resolvingSymlinksInPath().path]).map({ $0 + "/" }) {
                            try db.cached("SELECT session_key FROM sources WHERE substr(path, 1, length(?1)) = ?1").bind(prefix).rows {
                                if let k = $0.string(0) { keys.insert(k) }
                            }
                            try db.cached("DELETE FROM sources WHERE substr(path, 1, length(?1)) = ?1").bind(prefix).run()
                        }
                    }
                    for key in keys {
                        var left = false
                        try db.cached("SELECT 1 FROM sources WHERE session_key = ? LIMIT 1").bind(key).rows { _ in left = true }
                        guard !left else { continue }
                        try Self.deleteDocs(db: db, key: key)
                        try db.cached("DELETE FROM sessions WHERE key = ?").bind(key).run()
                    }
                }
            } catch {
                Diag.log("Corral index forget sources: \(error)")
            }
        }
    }

    /// Stores the final scrollback of a closed shell session so it stays searchable.
    /// `onlyIfMissing`: leaves an entry already there (a backfill must not replace a final screen).
    public func addScrollback(session: UUID, title: String, cwd: String, text: String, created: Date, closed: Date,
                              agent: AgentKind = .shell, onlyIfMissing: Bool = false) {
        queue.async { [weak self] in
            guard let db = self?.db else { return }
            let key = "corral:\(session.uuidString)"
            if onlyIfMissing {
                var exists = false
                // A failed lookup isn't "missing": it would replace a saved final screen.
                do { try db.prepare("SELECT 1 FROM sessions WHERE key = ?").bind(key).rows { _ in exists = true } } catch { return }
                if exists { return }
            }
            do {
                try db.transaction {
                    try Self.deleteDocs(db: db, key: key)
                    try Self.upsertSession(db: db, key: key, agent: agent, sessionId: session.uuidString, cwd: cwd,
                                           custom: title, ai: nil, firstPrompt: nil,
                                           created: created.timeIntervalSince1970, updated: closed.timeIntervalSince1970)
                    try Self.insertDoc(db: db, key: key, role: "title", ts: closed.timeIntervalSince1970, text: title)
                    for chunk in Self.chunks(of: text, size: 4000) {
                        try Self.insertDoc(db: db, key: key, role: "terminal", ts: closed.timeIntervalSince1970, text: chunk)
                    }
                }
            } catch {
                Diag.log("Corral index scrollback: \(error)")
            }
        }
    }

    /// Records a user-chosen name for an agent session so it is searchable by that name (once indexed).
    public func setCustomTitle(key: String, title: String?) {
        queue.async { [weak self] in
            guard let self, let db = self.db else { return }
            if !self.applyName(db: db, key: key, title: title) {
                if self.pendingNames.count >= Self.maxPendingNames, let any = self.pendingNames.keys.first { self.pendingNames[any] = nil }
                self.pendingNames[key] = title ?? ""
            } else {
                self.pendingNames[key] = nil
            }
        }
    }

    /// False when the conversation isn't indexed yet.
    @discardableResult
    private func applyName(db: SQLiteDB, key: String, title: String?) -> Bool {
        var indexed = false
        try? db.transaction {
            try db.prepare("UPDATE sessions SET title_custom = ? WHERE key = ?").bind(title, key).run()
            try db.cached("SELECT changes()").rows { indexed = $0.int(0) != 0 }
            try Self.deleteDocs(db: db, key: key, matching: "role = 'name'")
            if indexed, let title, !title.isEmpty {
                try Self.insertDoc(db: db, key: key, role: "name", ts: Date().timeIntervalSince1970, text: title)
            }
        }
        return indexed
    }

    /// After indexing: names waiting for their conversation, applied to the ones indexed now.
    private func applyPendingNames(_ db: SQLiteDB) {
        guard !pendingNames.isEmpty else { return }
        var ready: [String] = []
        let keys = Array(pendingNames.keys)
        _ = try? db.prepare("SELECT key FROM sessions WHERE key IN (\(Array(repeating: "?", count: keys.count).joined(separator: ",")))")
            .bindAll(keys).rows { if let k = $0.string(0) { ready.append(k) } }
        for key in ready {
            if let title = pendingNames.removeValue(forKey: key) { applyName(db: db, key: key, title: title.isEmpty ? nil : title) }
        }
    }

    public struct AgentTitle: Sendable {
        public let name: String
        public let firstPrompt: String?
    }

    /// Keep an excerpt separate from a name explicitly set inside the agent.
    public func agentTitles(keys: Set<String>,
                            completion: @escaping ([String: AgentTitle]?) -> Void) {
        readQueue.async { [weak self] in
            var names: [String: AgentTitle]? = nil
            if let db = self?.readDB, !keys.isEmpty {
                var found: [String: AgentTitle] = [:]
                var ok = true
                // SQLite takes at most 32766 variables a statement.
                let all = Array(keys)
                for start in stride(from: 0, to: all.count, by: 1000) where ok {
                    let chunk = Array(all[start..<min(start + 1000, all.count)])
                    let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                    ok = (try? db.prepare("SELECT key, COALESCE(title_agent, ''), first_prompt, host FROM sessions WHERE key IN (\(placeholders))")
                        .bindAll(chunk).rows { row in
                            if let key = row.string(0) {
                                found[key] = AgentTitle(name: row.string(1) ?? "", firstPrompt: row.string(2))
                            }
                        }) != nil
                }
                if ok { names = found.filter { keys.contains($0.key) } }
            }
            DispatchQueue.main.async { completion(names) }
        }
    }

    public func removeSession(key: String) {
        queue.async { [weak self] in
            guard let db = self?.db else { return }
            try? db.transaction {
                try Self.deleteDocs(db: db, key: key)
                try db.prepare("DELETE FROM sessions WHERE key = ?").bind(key).run()
            }
        }
    }

    // MARK: Search

    /// What the person searching is looking at: their open sessions' keys and the shown session's folder.
    public struct SearchContext: Sendable {
        public var open: Set<String>
        public var cwd: String?
        public var now: Date

        public init(open: Set<String> = [], cwd: String? = nil, now: Date = Date()) {
            self.open = open
            self.cwd = cwd
            self.now = now
        }
    }

    /// Full-text search. Empty query lists the most recent sessions.
    public func search(_ query: String, limit: Int = 60, context: SearchContext = SearchContext(),
                       completion: @escaping ([SearchHit]) -> Void) {
        readQueue.async { [weak self] in
            var hits: [SearchHit] = []
            if let self { hits = (try? self.searchSync(query, limit: limit, context: context)) ?? [] }
            DispatchQueue.main.async { completion(hits) }
        }
    }

    /// Recency halves a session's score's time-dependent part every this many days.
    static let halfLifeDays = 14.0

    /// How much a match in this kind of message says the session is about it.
    static func roleWeight(_ role: String) -> Double {
        switch role {
        case "command": return 0.6
        case "terminal": return 0.4
        case "metadata": return 0.3
        default: return 1
        }
    }

    /// A session's rank; an old session needs ~3x the match to beat a new one.
    static func score(relevance: Double, count: Int, age: TimeInterval, phrase: Bool, open: Bool, sameFolder: Bool) -> Double {
        let recency = 0.3 + 0.7 * pow(0.5, max(0, age) / (halfLifeDays * 86_400))
        let depth = 1 + 0.15 * log(1 + Double(count))
        return relevance * depth * recency * (phrase ? 1.5 : 1) * (open ? 1.3 : 1) * (sameFolder ? 1.2 : 1)
    }

    /// Per matching session while walking the matches.
    private struct Candidate {
        var best = 0.0
        var count = 0
        var titled = false
        /// Up to two of each, best first: (bm25 score, rowid).
        var prose: [(Double, Int64)] = []
        var other: [(Double, Int64)] = []

        mutating func add(role: String, score: Double, rowid: Int64) {
            // Sessions whose title or name holds every term: what someone typing a name is after.
            if role == "title" || role == "name" {
                titled = true
            } else {
                // A PI header (folder, id) finds the session but isn't counted as a message.
                if role != "metadata" { count += 1 }
                best = max(best, score * SearchIndex.roleWeight(role))
            }
            if role == "user" || role == "assistant" { Self.keep(&prose, (score, rowid)) } else { Self.keep(&other, (score, rowid)) }
        }

        static func keep(_ list: inout [(Double, Int64)], _ item: (Double, Int64)) {
            if list.count < 2 { list.append(item) } else if item.0 > list[1].0 { list[1] = item } else { return }
            if list.count == 2, list[1].0 > list[0].0 { list.swapAt(0, 1) }
        }
    }

    /// Call on `readQueue`.
    public func searchSync(_ query: String, limit: Int = 60, context: SearchContext = SearchContext()) throws -> [SearchHit] {
        guard let db = readDB else { return [] }
        let match = Self.ftsQuery(query)
        if match.isEmpty { return try recent(db: db, limit: limit) }

        // Phase 1: every match once (no ORDER BY: scores go per session), its two best prose and two
        // best other docs kept for snippets.
        var cands: [String: Candidate] = [:]
        try db.cached("""
        SELECT m.session_key, docs.rowid, m.role, bm25(docs) FROM docs JOIN doc_map m ON m.id = docs.rowid WHERE docs MATCH ?
        """).bind(match).scan({ row in
            guard let key = row.string(0) else { return true }
            cands[key, default: Candidate()].add(role: row.string(2) ?? "", score: -row.double(3), rowid: row.int(1))
            return true
        })
        guard !cands.isEmpty else { return [] }

        // The exact phrase (several words): one more MATCH, sessions only; only a boost, so it may fail.
        let terms = Self.terms(query)
        var phrased = Set<String>()
        if terms.count > 1 {
            let phrase = "\"" + terms.map { $0.replacingOccurrences(of: "\"", with: "\"\"") }.joined(separator: " ") + "\"*"
            try? db.cached("""
            SELECT DISTINCT m.session_key FROM docs JOIN doc_map m ON m.id = docs.rowid WHERE docs MATCH ?
            """).bind(phrase).scan({ row in
                if let key = row.string(0) { phrased.insert(key) }
                return true
            })
        }

        // Phase 2: rank. Title matches first, the latest on top; the rest by score.
        let keys = Array(cands.keys)
        var updated: [String: Double] = [:], localCwds: [String: String] = [:]
        for start in stride(from: 0, to: keys.count, by: 500) {
            let chunk = Array(keys[start..<min(start + 500, keys.count)])
            try db.prepare("SELECT key, updated, cwd, host FROM sessions WHERE key IN (\(Array(repeating: "?", count: chunk.count).joined(separator: ",")))")
                .bindAll(chunk).rows { row in
                    guard let key = row.string(0) else { return }
                    updated[key] = row.double(1)
                    if row.string(3) == nil, let cwd = row.string(2) { localCwds[key] = cwd }
                }
        }
        let now = context.now.timeIntervalSince1970
        // Without a sessions row there is nothing to show: not ranked. Ties: newer, then by key (stable).
        var ranked: [(key: String, titled: Bool, score: Double, updated: Double)] = []
        for (key, c) in cands {
            guard let u = updated[key] else { continue }
            ranked.append((key, c.titled, Self.score(relevance: c.best, count: c.count, age: now - u, phrase: phrased.contains(key),
                                                     open: context.open.contains(key),
                                                     sameFolder: context.cwd != nil && localCwds[key] == context.cwd), u))
        }
        func newer(_ a: (key: String, titled: Bool, score: Double, updated: Double), _ b: (key: String, titled: Bool, score: Double, updated: Double)) -> Bool {
            a.updated != b.updated ? a.updated > b.updated : a.key < b.key
        }
        let titled = ranked.filter(\.titled).sorted(by: newer).prefix(limit)
        let rest = ranked.filter { !$0.titled }.sorted { $0.score != $1.score ? $0.score > $1.score : newer($0, $1) }
            .prefix(max(0, limit - titled.count))
        let order = (titled + rest).map(\.key)

        // Phase 3: the chosen sessions' picked docs by rowid (no second MATCH), snippets cut here.
        var snippets: [Int64: SearchSnippet] = [:]
        let ids = order.flatMap { key in (cands[key]!.prose + cands[key]!.other).map(\.1) }
        if !ids.isEmpty {
            let list = ids.map(String.init).joined(separator: ",")
            try db.prepare("""
            SELECT docs.rowid, m.role, m.ts, docs.text FROM docs JOIN doc_map m ON m.id = docs.rowid
            WHERE docs.rowid IN (\(list))
            """).rows { row in
                let ts = row.double(2)
                let role = row.string(1) ?? ""
                snippets[row.int(0)] = SearchSnippet(role: role,
                                                     text: Self.snippet(row.string(3) ?? "", terms: terms, code: Self.isCode(role)),
                                                     date: ts > 0 ? Date(timeIntervalSince1970: ts) : nil)
            }
        }
        let meta = try sessionMeta(db: db, keys: order)
        return order.compactMap { key in
            guard var hit = meta[key], let c = cands[key] else { return nil }
            // Prompts and answers before commands and output: they say what the session was about.
            hit.snippets = Self.distinct((c.prose + c.other).compactMap { snippets[$0.1] }, limit: 3)
            hit.matchCount = c.count > 0 ? c.count : hit.snippets.count
            return hit
        }
    }

    /// Snippets minus repeats: the same passage (one URL pasted into three prompts) shows once.
    /// Title/name docs only when nothing else matched (the row shows the title already); a short
    /// passage counts as a repeat only when it is nearly as long as the one containing it.
    static func distinct(_ snippets: [SearchSnippet], limit: Int) -> [SearchSnippet] {
        func plain(_ s: String) -> String {
            s.filter { $0 != "\u{1}" && $0 != "\u{2}" && $0 != "…" }.lowercased()
                .trimmingCharacters(in: .whitespaces)
        }
        func repeats(_ a: String, _ b: String) -> Bool {
            let (short, long) = a.count <= b.count ? (a, b) : (b, a)
            return short == long || (long.contains(short) && Double(short.count) >= 0.8 * Double(long.count))
        }
        let messages = snippets.filter { !isSessionField($0.role) }
        var out: [SearchSnippet] = []
        var seen: [String] = []
        for s in messages.isEmpty ? snippets : messages {
            let p = plain(s.text)
            if seen.contains(where: { repeats($0, p) }) { continue }
            seen.append(p)
            out.append(s)
            if out.count == limit { break }
        }
        return out
    }

    private static func isSessionField(_ role: String) -> Bool { role == "title" || role == "name" || role == "metadata" }

    /// Commands and terminal output are code: never "cleaned" (`List<String>`, `snake__case`).
    static func isCode(_ role: String) -> Bool { role == "command" || role == "terminal" }

    // MARK: Preview

    /// One session's details and its matching messages with wide context; completion on main.
    public func detail(key: String, query: String, limit: Int = 40, completion: @escaping (SearchDetail) -> Void) {
        readQueue.async { [weak self] in
            let d = (try? self?.detailSync(key: key, query: query, limit: limit)) ?? nil
            DispatchQueue.main.async { completion(d ?? SearchDetail()) }
        }
    }

    /// Call on `readQueue`. Without a query: the latest messages, so the preview still shows what
    /// the session was about.
    /// `claudeSessionSync` on the read queue (a few rows: fine to wait for at startup).
    public func claudeSession(titled title: String) -> (sessionId: String, cwd: String)? {
        (try? readQueue.sync { try claudeSessionSync(titled: title) }) ?? nil
    }

    /// The Claude conversation with this title (its own or Claude's AI title), when exactly one has it.
    func claudeSessionSync(titled title: String) throws -> (sessionId: String, cwd: String)? {
        guard let db = readDB, !title.isEmpty else { return nil }
        var found: [(String, String)] = []
        try db.prepare("""
        SELECT session_id, cwd FROM sessions WHERE agent = 'claude' AND key NOT LIKE 'corral:%' AND host IS NULL AND (title_custom = ? OR title_ai = ?) LIMIT 2
        """).bind(title, title).rows { row in found.append((row.string(0) ?? "", row.string(1) ?? "")) }
        guard found.count == 1, !found[0].0.isEmpty else { return nil }
        return found[0]
    }

    public func detailSync(key: String, query: String, limit: Int = 40) throws -> SearchDetail {
        guard let db = readDB else { return SearchDetail() }
        var d = SearchDetail()
        try db.prepare("SELECT created, updated FROM sessions WHERE key = ?").bind(key).rows { row in
            let c = row.double(0), u = row.double(1)
            d.created = c > 0 ? Date(timeIntervalSince1970: c) : nil
            d.updated = u > 0 ? Date(timeIntervalSince1970: u) : nil
        }
        try db.prepare("SELECT role, COUNT(*) FROM doc_map WHERE session_key = ? AND role IN ('user', 'assistant') GROUP BY role")
            .bind(key).rows { row in
                if row.string(0) == "user" { d.prompts = Int(row.int(1)) } else { d.replies = Int(row.int(1)) }
            }
        guard limit > 0 else { return d }
        let match = Self.ftsQuery(query)
        let terms = Self.terms(query)
        // Which docs to show, in order (scrollback chunks share one timestamp: id breaks the tie).
        var picks: [(id: Int64, role: String, ts: Double)] = []
        if match.isEmpty {
            try db.prepare("""
            SELECT m.id, m.role, m.ts FROM doc_map m
            WHERE m.session_key = ? AND m.role IN ('user', 'assistant', 'terminal') ORDER BY m.ts DESC, m.id DESC LIMIT ?
            """).bind(key, min(limit, 12)).rows { picks.append(($0.int(0), $0.string(1) ?? "", $0.double(2))) }
            picks.reverse()
            d.total = picks.count
        } else {
            // One MATCH: every matching message's id/role/time gives the total; text only for the first
            // `limit`. Title/name docs are left out (the preview shows the title), as in the list's count.
            try db.prepare("""
            SELECT docs.rowid, m.role, m.ts FROM docs JOIN doc_map m ON m.id = docs.rowid
            WHERE docs MATCH ? AND m.session_key = ? AND m.role NOT IN ('title', 'name', 'metadata') ORDER BY m.ts, m.id
            """).bind(match, key).rows { picks.append(($0.int(0), $0.string(1) ?? "", $0.double(2))) }
            d.total = picks.count
            picks = Array(picks.prefix(limit))
        }
        guard !picks.isEmpty else { return d }
        var texts: [Int64: String] = [:]
        try db.prepare("SELECT rowid, text FROM docs WHERE rowid IN (\(picks.map { String($0.id) }.joined(separator: ",")))")
            .rows { texts[$0.int(0)] = $0.string(1) ?? "" }
        for p in picks {
            d.matches.append(SearchSnippet(role: p.role,
                                           text: Self.snippet(texts[p.id] ?? "", terms: terms, radius: match.isEmpty ? 0 : 200,
                                                              length: 560, code: Self.isCode(p.role)),
                                           date: p.ts > 0 ? Date(timeIntervalSince1970: p.ts) : nil))
        }
        return d
    }

    private func recent(db: SQLiteDB, limit: Int) throws -> [SearchHit] {
        var hits: [SearchHit] = []
        try db.prepare("SELECT key, agent, session_id, cwd, title_custom, title_ai, first_prompt, updated, created, host FROM sessions ORDER BY updated DESC LIMIT ?")
            .bind(limit).rows { hits.append(Self.hit(from: $0)) }
        return hits
    }

    private func sessionMeta(db: SQLiteDB, keys: [String]) throws -> [String: SearchHit] {
        guard !keys.isEmpty else { return [:] }
        var out: [String: SearchHit] = [:]
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        try db.prepare("SELECT key, agent, session_id, cwd, title_custom, title_ai, first_prompt, updated, created, host FROM sessions WHERE key IN (\(placeholders))")
            .bindAll(keys).rows { row in
                let hit = Self.hit(from: row)
                out[hit.key] = hit
            }
        return out
    }

    static func hit(from row: SQLiteDB.Row) -> SearchHit {
        let title = [row.string(4), row.string(5), row.string(6)].compactMap { $0 }.first { !$0.isEmpty } ?? "Untitled"
        let updated = row.double(7), created = row.double(8)
        var hit = SearchHit(key: row.string(0) ?? "", agent: AgentKind(rawValue: row.string(1) ?? "") ?? .shell,
                            sessionId: row.string(2) ?? "", cwd: row.string(3) ?? "",
                            title: String(title.prefix(200)),
                            updated: updated > 0 ? Date(timeIntervalSince1970: updated) : nil, snippets: [])
        hit.created = created > 0 ? Date(timeIntervalSince1970: created) : nil
        hit.origin = row.string(9).flatMap(UUID.init(uuidString:))
        return hit
    }

    static func terms(_ query: String) -> [String] {
        query.split(whereSeparator: { $0.isWhitespace }).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"*")) }
            .filter { !$0.isEmpty }
    }

    /// A readable window around the first term match: markdown and HTML noise removed, the match
    /// near the start (just `radius` characters of lead-in), terms wrapped in \u{1}…\u{2}.
    static func snippet(_ text: String, terms: [String], radius: Int = 24, length: Int = 160, code: Bool = false) -> String {
        let raw = text as NSString
        guard raw.length > 0 else { return "" }
        // Clean only a region around the first match: transcript messages can be huge.
        let found = firstMatchLocation(raw, terms: terms)
        let at = found ?? 0
        let region = raw.rangeOfComposedCharacterSequences(for: NSRange(location: max(0, at - 300),
                                                                        length: min(raw.length - max(0, at - 300), 300 + length * 2 + 200)))
        let regionText = raw.substring(with: region)
        // Code (commands, terminal output) stays as typed; prose loses its markup. Markup is rare per
        // region: plain text skips the cleanup, and only the short result is collapsed.
        var cleaned = regionText
        if !code, regionText.contains(where: { $0 == "[" || $0 == "<" || $0 == "`" || $0 == "*" || $0 == "_" }) {
            cleaned = readable(regionText, terms: terms)
            // The match was in something cleaning removed (an image URL): keep the raw text.
            if found != nil, firstMatchLocation(cleaned as NSString, terms: terms) == nil { cleaned = regionText }
        }
        var out = collapse(window(cleaned, terms: terms, radius: radius, length: length))
        if region.location > 0, !out.hasPrefix("…") { out = "…" + out }
        if NSMaxRange(region) < raw.length, !out.hasSuffix("…") { out += "…" }
        return out
    }

    private static let opts: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    /// Earliest word-start match of any term.
    static func firstMatchLocation(_ ns: NSString, terms: [String]) -> Int? {
        var first: Int?
        let scan = NSRange(location: 0, length: min(ns.length, 200_000))
        for term in terms {
            var search = scan
            while search.length > 0 {
                let r = ns.range(of: term, options: opts, range: search)
                if r.location == NSNotFound || (first.map { r.location >= $0 } ?? false) { break }
                let wordStart = r.location == 0 || UnicodeScalar(ns.character(at: r.location - 1)).map {
                    !CharacterSet.alphanumerics.contains($0)
                } ?? true
                if wordStart { first = r.location; break }
                let next = r.location + max(r.length, 1)
                search = NSRange(location: next, length: NSMaxRange(scan) - next)
            }
        }
        return first
    }

    private static let image = try! NSRegularExpression(pattern: #"!\[[^\]\n]*\]\([^)\s]*\)"#)
    private static let link = try! NSRegularExpression(pattern: #"\[([^\]\n]+)\]\(([^)\s]+)\)"#)
    /// HTML elements and hyphenated custom elements only: `List<String>` or `a<b && c>d` stay.
    /// Proper attribute syntax only, so `<b && c>` stays.
    private static let tag = try! NSRegularExpression(
        pattern: #"</?(?:[a-z]+-[\w-]+|a|b|i|u|p|br|hr|em|strong|code|pre|div|span|img|table|thead|tbody|tr|td|th|ul|ol|li|h[1-6]|details|summary|sub|sup)(?:\s+[a-z_:][-\w:.]*(?:\s*=\s*(?:"[^"\n]*"|'[^'\n]*'|[^\s"'=<>`]+))?)*\s*/?>"#,
        options: .caseInsensitive)
    /// Paired emphasis and inline code: `**bold**`, `__bold__`, `` `code` `` (never `x**2` or `snake__case`).
    private static let emphasis = try! NSRegularExpression(pattern: #"\*\*(?=\S)(.+?)(?<=\S)\*\*|(?<!\w)__(?=\S)(.+?)(?<=\S)__(?!\w)|`+([^`\n]+)`+"#)

    /// Text as a person reads it: image badges and HTML tags gone, `[text](url)` reduced to the part
    /// the query is in (else the text), no emphasis marks, single spaces.
    static func readable(_ text: String, terms: [String]) -> String {
        var s = image.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
        let ns = s as NSString
        var out = ""
        var cursor = 0
        for m in link.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
            let label = ns.substring(with: m.range(at: 1)), url = ns.substring(with: m.range(at: 2))
            let inURL = terms.contains { url.range(of: $0, options: opts) != nil }
            let inLabel = terms.contains { label.range(of: $0, options: opts) != nil }
            out += inURL && !inLabel ? url : label
            cursor = NSMaxRange(m.range)
        }
        out += ns.substring(from: cursor)
        s = tag.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: " ")
        s = emphasis.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "$1$2$3")
        return collapse(s)
    }

    /// Runs of whitespace (newlines included) as one space, trimmed. One pass, no regex: it runs on
    /// every snippet of every result.
    static func collapse(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        out.reserveCapacity(text.unicodeScalars.count)
        var pendingSpace = false
        for u in text.unicodeScalars {
            if isSpace(u.value) {
                pendingSpace = !out.isEmpty
            } else {
                if pendingSpace { out.append(" ") }
                pendingSpace = false
                out.append(u)
            }
        }
        return String(out)
    }

    @inline(__always) private static func isSpace(_ v: UInt32) -> Bool {
        switch v {
        case 0x20, 0x09...0x0D, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
        default: return false
        }
    }

    /// The window around the first term match, terms wrapped in \u{1}…\u{2} (word-prefix,
    /// case/diacritic-insensitive, like the FTS query).
    static func window(_ text: String, terms: [String], radius: Int, length: Int) -> String {
        let ns = text as NSString
        func isWordStart(_ loc: Int) -> Bool {
            guard loc > 0 else { return true }
            guard let scalar = UnicodeScalar(ns.character(at: loc - 1)) else { return true }
            return !CharacterSet.alphanumerics.contains(scalar)
        }
        func matches(in range: NSRange) -> [NSRange] {
            var out: [NSRange] = []
            for term in terms {
                var search = range
                while search.length > 0 {
                    let r = ns.range(of: term, options: opts, range: search)
                    if r.location == NSNotFound { break }
                    if isWordStart(r.location) { out.append(r) }
                    let next = r.location + max(r.length, 1)
                    search = NSRange(location: next, length: NSMaxRange(range) - next)
                }
            }
            return out.sorted { $0.location < $1.location }
        }
        let start = max(0, (firstMatchLocation(ns, terms: terms) ?? 0) - radius)
        // Whole characters only (no split emoji or orphaned combining marks).
        let window = ns.length == 0 ? NSRange(location: 0, length: 0)
            : ns.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: min(length, ns.length - start)))
        var out = window.location > 0 ? "…" : ""
        var cursor = window.location
        for m in matches(in: window) where m.location >= cursor && NSMaxRange(m) <= NSMaxRange(window) {
            out += ns.substring(with: NSRange(location: cursor, length: m.location - cursor))
            out += "\u{1}" + ns.substring(with: m) + "\u{2}"
            cursor = NSMaxRange(m)
        }
        out += ns.substring(with: NSRange(location: cursor, length: NSMaxRange(window) - cursor))
        if NSMaxRange(window) < ns.length { out += "…" }
        return out.replacingOccurrences(of: "\n", with: " ")
    }

    /// Every whitespace-separated term must match, as a prefix. Quotes keep FTS syntax out.
    public static func ftsQuery(_ input: String) -> String {
        input.split(whereSeparator: { $0.isWhitespace })
            .map { term -> String in
                let cleaned = term.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(cleaned)\"*"
            }
            .joined(separator: " ")
    }

    // MARK: Shared write helpers (index queue only)

    static func insertDoc(db: SQLiteDB, key: String, role: String, ts: Double, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try db.cached("INSERT INTO doc_map(session_key, role, ts) VALUES (?, ?, ?)").bind(key, role, ts).run()
        let id = db.lastInsertRowID
        try db.cached("INSERT INTO docs(rowid, text) VALUES (?, ?)").bind(id, String(trimmed.prefix(200_000))).run()
    }

    static func deleteDocs(db: SQLiteDB, key: String, matching: String = "1") throws {
        try db.cached("DELETE FROM docs WHERE rowid IN (SELECT id FROM doc_map WHERE session_key = ? AND \(matching))").bind(key).run()
        try db.cached("DELETE FROM doc_map WHERE session_key = ? AND \(matching)").bind(key).run()
    }

    static func upsertSession(db: SQLiteDB, key: String, agent: AgentKind, sessionId: String, cwd: String?,
                              custom: String?, agentName: String? = nil, ai: String?, firstPrompt: String?,
                              created: Double?, updated: Double?, host: String? = nil, indexed: Double? = nil) throws {
        try db.cached("""
        INSERT INTO sessions(key, agent, session_id, cwd, title_custom, title_agent, title_ai, first_prompt, created, updated, host, indexed)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET
            host = COALESCE(excluded.host, sessions.host),
            indexed = excluded.indexed,
            cwd = COALESCE(sessions.cwd, excluded.cwd),
            title_custom = COALESCE(excluded.title_custom, sessions.title_custom),
            title_agent = COALESCE(excluded.title_agent, sessions.title_agent),
            title_ai = COALESCE(excluded.title_ai, sessions.title_ai),
            first_prompt = COALESCE(sessions.first_prompt, excluded.first_prompt),
            created = MIN(COALESCE(sessions.created, excluded.created), COALESCE(excluded.created, sessions.created)),
            updated = MAX(COALESCE(sessions.updated, 0), COALESCE(excluded.updated, 0))
        """).bind(key, agent.rawValue, sessionId, cwd, custom, agentName, ai, firstPrompt.map { String($0.prefix(200)) }, created, updated, host,
               indexed ?? Date().timeIntervalSince1970).run()
    }

    static func chunks(of text: String, size: Int) -> [String] {
        var out: [String] = []
        var current = ""
        var currentBytes = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let n = line.utf8.count + 1
            if currentBytes + n > size, !current.isEmpty {
                out.append(current)
                current = ""
                currentBytes = 0
            }
            current += line
            current += "\n"
            currentBytes += n
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { out.append(current) }
        return out
    }
}

#endif
