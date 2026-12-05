import Foundation
import Testing
@testable import CorralCore

/// This Mac's copy of a host's conversations: appended parts only, rewritten files again whole, nothing
/// written outside it; indexed as the host's, PI's under their path there.
struct HostMirrorTests {
    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("chm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func entry(_ agent: String, _ path: String, _ size: Int64, inode: Int64 = 7) -> TranscriptFiles.Entry {
        TranscriptFiles.Entry(agent: agent, path: path, size: size, modified: 1, inode: inode)
    }

    @Test func copiesWhatGrewAndRefetchesWhatChanged() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = HostMirror(dir: dir)
        var needs = m.plan(claude: "/root/.claude/projects", pi: "/root/.pi/agent/sessions",
                           files: [entry("claude", "-root/a.jsonl", 6), entry("pi", "../x.jsonl", 3), entry("shell", "d/a.jsonl", 3)])
        #expect(needs == [HostMirror.Need(agent: "claude", path: "-root/a.jsonl", offset: 0, size: 6, inode: 7)])
        #expect(m.write(needs[0], offset: 0, data: Data("line1\n".utf8), inode: 7))

        // Grew: only the rest.
        needs = m.plan(claude: nil, pi: nil, files: [entry("claude", "-root/a.jsonl", 12)])
        #expect(needs.map(\.offset) == [6] && m.state.claude == "/root/.claude/projects")
        #expect(m.write(needs[0], offset: 6, data: Data("line2\n".utf8), inode: 7))
        let file = dir.appendingPathComponent("claude/-root/a.jsonl")
        #expect(try String(contentsOf: file, encoding: .utf8) == "line1\nline2\n")
        #expect(m.plan(claude: nil, pi: nil, files: [entry("claude", "-root/a.jsonl", 12)]).isEmpty)

        // Rewritten there (another inode): again from the start, replacing the copy.
        needs = m.plan(claude: nil, pi: nil, files: [entry("claude", "-root/a.jsonl", 4, inode: 9)])
        #expect(needs.map(\.offset) == [0])
        #expect(m.write(needs[0], offset: 0, data: Data("new\n".utf8), inode: 9))
        #expect(try String(contentsOf: file, encoding: .utf8) == "new\n")
        // Changed again mid-copy: dropped, fetched whole next time.
        #expect(!m.write(needs[0], offset: 0, data: Data("x".utf8), inode: 10))
        #expect(m.plan(claude: nil, pi: nil, files: [entry("claude", "-root/a.jsonl", 4, inode: 9)]).map(\.offset) == [0])

        m.save()
        #expect(HostMirror(dir: dir).state == m.state)
        #expect(m.local("claude", "../../etc/x.jsonl") == nil)
    }

    /// A rewrite there is a new file here (the index starts it over); what a host can't make this Mac do.
    @Test func boundsWhatAHostCanAsk() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = HostMirror(dir: dir)
        var needs = m.plan(claude: nil, pi: nil, files: [entry("claude", "-r/a.jsonl", 3)])
        #expect(m.write(needs[0], offset: 0, data: Data("ab\n".utf8), inode: 7))
        let file = dir.appendingPathComponent("claude/-r/a.jsonl")
        let before = try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int
        needs = m.plan(claude: nil, pi: nil, files: [entry("claude", "-r/a.jsonl", 5, inode: 8)])
        #expect(m.write(needs[0], offset: 0, data: Data("xyz\n".utf8), inode: 8))
        #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.systemFileNumber] as? Int != before)

        // Too large, past the total, names only differing in case (one copy here), empty ones noted once.
        needs = m.plan(claude: nil, pi: nil, files: [entry("claude", "-r/big.jsonl", HostMirror.maxFile + 1),
                                                      entry("claude", "-r/huge.jsonl", HostMirror.maxTotal),
                                                      entry("pi", "d/X.jsonl", 3), entry("pi", "d/x.jsonl", 3),
                                                      entry("pi", "d/empty.jsonl", 0)])
        #expect(needs.map(\.path) == ["d/X.jsonl"])
        #expect(m.plan(claude: nil, pi: nil, files: [entry("pi", "d/empty.jsonl", 0)]).isEmpty)

        // A complete listing drops what the host no longer has from the state; the copy stays.
        _ = m.plan(claude: nil, pi: nil, files: [], complete: true)
        #expect(m.state.files.isEmpty && FileManager.default.fileExists(atPath: file.path))
    }

    @Test func indexedAsTheHosts() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let index = SearchIndex(path: dir.appendingPathComponent("index.sqlite").path)
        try index.open()
        let host = UUID()
        let mirror = dir.appendingPathComponent("hosts/\(host.uuidString)")
        func write(_ rel: String, _ lines: [[String: Any]]) throws {
            let url = mirror.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }.joined().utf8).write(to: url)
        }
        try write("claude/-srv-app/c1.jsonl", [["type": "user", "cwd": "/srv/app", "timestamp": "2026-11-01T10:00:00.000Z",
                                               "message": ["role": "user", "content": "deploy the walrus service"]]])
        try write("pi/--root--/p1.jsonl", [["type": "session", "cwd": "/root", "timestamp": "2026-11-02T10:00:00.000Z"],
                                          ["type": "message", "timestamp": "2026-11-02T10:00:01.000Z",
                                           "message": ["role": "user", "content": [["type": "text", "text": "tune the walrus cache"]]]]])
        await withCheckedContinuation { done in
            index.refreshMirror(claude: mirror.appendingPathComponent("claude"), pi: mirror.appendingPathComponent("pi"),
                                piRemote: "/root/.pi/agent/sessions", host: host) { done.resume() }
        }
        func list(_ host: UUID?, after: Double? = nil) async -> [(hit: SearchHit, indexed: Double)]? {
            await withCheckedContinuation { done in index.conversations(host: host, indexedAfter: after) { done.resume(returning: $0) } }
        }
        let rows = try #require(await list(host))
        let hits = rows.map(\.hit)
        #expect(hits.map(\.key) == ["claude:c1", "pi:/root/.pi/agent/sessions/--root--/p1.jsonl"])
        #expect(hits.allSatisfy { $0.origin == host } && hits[1].sessionId == "/root/.pi/agent/sessions/--root--/p1.jsonl")
        #expect(hits[0].cwd == "/srv/app")
        // This Mac's own are apart; only what was indexed since counts.
        #expect(await list(nil)?.isEmpty == true)
        #expect(rows.allSatisfy { $0.indexed > Date().timeIntervalSince1970 - 60 })
        #expect(await list(host, after: rows.map(\.indexed).max())?.isEmpty == true)

        let one = await withCheckedContinuation { done in index.lookup(key: "claude:c1") { done.resume(returning: $0) } }
        #expect(one?.origin == host)
        // Handover reads the copy here.
        let handover = try index.readQueue.sync { try index.handoverSync(for: hits[1], roots: .standard) }
        #expect(handover.source?.contains("/hosts/\(host.uuidString)/pi/--root--/p1.jsonl") == true, "\(handover.source ?? "")")

        index.removeHost(host)
        index.queue.sync {}
        #expect(await list(host)?.isEmpty == true)
        var sources = 0
        try index.queue.sync { try index.db?.prepare("SELECT COUNT(*) FROM sources").rows { sources = Int($0.int(0)) } }
        #expect(sources == 0)
    }

    @Test func foundOnesJoinClosedByDate() throws {
        var w = Workspace()
        let a = SessionRecord(cwd: "/a", agent: .claude, agentSessionId: "a")
        w.addSession(a)
        w.close(a.id, at: Date(timeIntervalSince1970: 300))
        func found(_ t: Double) -> SessionRecord {
            var r = SessionRecord(cwd: "/f", agent: .pi, agentSessionId: "/f/\(t).jsonl")
            r.closedAt = Date(timeIntervalSince1970: t)
            return r
        }
        let old = found(100), new = found(400)
        w.addFound([old, new, found(200), old])
        #expect(w.closedSessions.map(\.closedAt?.timeIntervalSince1970) == [400, 300, 200, 100])
        #expect(w.closedOrder.first == new.id)
        w.foundUntil["mac"] = Date(timeIntervalSince1970: 500)
        let back = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(w))
        #expect(back == w && back.closedOrder == w.closedOrder)
    }
}
