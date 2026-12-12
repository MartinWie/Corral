#if canImport(Darwin)
// App only: the session server builds for Linux without it.
import Foundation

/// Continuing a session in another agent (search → details → Continue in …): what the index holds
/// about it, and the opening prompt for the new agent. Nothing is asked of the old agent.
public struct Handover: Equatable, Sendable {
    public var firstPrompt: String?
    /// The latest messages, oldest first.
    public var recent: [SearchSnippet] = []
    /// Where the full record lives (a transcript file, or the agent's database), when there is one.
    public var source: String?

    public init(firstPrompt: String? = nil, recent: [SearchSnippet] = [], source: String? = nil) {
        self.firstPrompt = firstPrompt
        self.recent = recent
        self.source = source
    }

    static let messageLimit = 700, firstLimit = 900, recentCount = 8

    /// The new agent's first prompt: what the old session was, where its record is, how it began and
    /// how it stood; asks for a short read-back and waits, so nothing runs before the user agrees.
    public func prompt(for hit: SearchHit) -> String {
        var out = "This continues an earlier \(hit.agent.displayName) session"
        if !hit.title.isEmpty { out += " (\"\(hit.title)\")" }
        if !hit.cwd.isEmpty { out += " in \(hit.cwd)" }
        out += ". That session won't add anything more. Use what is below, and read its full record if you need more."
        if let source { out += "\n\nFull record: \(source)" }
        if let first = firstPrompt.flatMap(Self.clean), !first.isEmpty {
            out += "\n\nIt started with:\n> " + Self.cut(first, Self.firstLimit).replacingOccurrences(of: "\n", with: "\n> ")
        }
        let latest = recent.suffix(Self.recentCount)
        if !latest.isEmpty {
            out += "\n\nLatest messages, oldest first:"
            for m in latest {
                let who = m.role == "user" ? "User" : m.role == "assistant" ? hit.agent.displayName : m.role.capitalized
                out += "\n\n\(who):\n> " + Self.cut(Self.clean(m.text), Self.messageLimit).replacingOccurrences(of: "\n", with: "\n> ")
            }
        }
        out += "\n\nFirst tell me in a few sentences where that work stands and what you would do next, then wait for my go."
        return out
    }

    /// Transcript text made safe to pass on: tabs as spaces, every other control character out (the
    /// snippet markers among them; without zsh the prompt is typed into a shell, where ^C or ^U would
    /// cut the line), ends trimmed.
    static func clean(_ s: String) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.compactMap { c in
            c == "\t" ? " " : c == "\n" || !CharacterSet.controlCharacters.contains(c) ? c : nil
        })).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cut(_ s: String, _ limit: Int) -> String {
        s.count <= limit ? s : String(s.prefix(limit)) + " …"
    }
}

extension SearchIndex {
    /// What `Handover` needs for `hit`, on the read queue; completion on main.
    public func handover(for hit: SearchHit, roots: Roots, completion: @escaping (Handover) -> Void) {
        readQueue.async { [weak self] in
            let h = (try? self?.handoverSync(for: hit, roots: roots)) ?? nil
            DispatchQueue.main.async { completion(h ?? Handover()) }
        }
    }

    func handoverSync(for hit: SearchHit, roots: Roots) throws -> Handover {
        var h = Handover()
        if hit.agent == .opencode {
            h.source = "OpenCode session \(hit.sessionId) in \(roots.opencodeDB.path) (SQLite; tables session, message, part)"
        }
        guard let db = readDB else { return h }
        try db.prepare("SELECT first_prompt FROM sessions WHERE key = ?").bind(hit.key).rows { h.firstPrompt = $0.string(0) }
        var picks: [(id: Int64, role: String, ts: Double)] = []
        try db.prepare("""
        SELECT m.id, m.role, m.ts FROM doc_map m
        WHERE m.session_key = ? AND m.role IN ('user', 'assistant', 'terminal') ORDER BY m.ts DESC, m.id DESC LIMIT ?
        """).bind(hit.key, Handover.recentCount).rows { picks.append(($0.int(0), $0.string(1) ?? "", $0.double(2))) }
        picks.reverse()
        if !picks.isEmpty {
            var texts: [Int64: String] = [:]
            try db.prepare("SELECT rowid, text FROM docs WHERE rowid IN (\(picks.map { String($0.id) }.joined(separator: ",")))")
                .rows { texts[$0.int(0)] = $0.string(1) ?? "" }
            h.recent = picks.map { SearchSnippet(role: $0.role, text: texts[$0.id] ?? "",
                                                 date: $0.ts > 0 ? Date(timeIntervalSince1970: $0.ts) : nil) }
        }
        // Only the indexed source identifies a local transcript; a Pi session ID can be a remote path.
        if hit.agent == .claude || hit.agent == .pi || hit.agent == .codex {
            try db.prepare("SELECT path FROM sources WHERE session_key = ? LIMIT 1").bind(hit.key).rows {
                if let path = $0.string(0), FileManager.default.fileExists(atPath: path) {
                    h.source = "\(path) (JSON lines, one message per line)"
                }
            }
        }
        return h
    }
}

#endif
