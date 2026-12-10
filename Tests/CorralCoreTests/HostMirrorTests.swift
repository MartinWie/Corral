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
    let limit: Int64 = 4 << 30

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
                                                      entry("claude", "-r/huge.jsonl", limit),
                                                      entry("pi", "d/X.jsonl", 3), entry("pi", "d/x.jsonl", 3),
                                                      entry("pi", "d/empty.jsonl", 0)], limit: limit)
        #expect(needs.map(\.path) == ["d/X.jsonl"])
        #expect(m.plan(claude: nil, pi: nil, files: [entry("pi", "d/empty.jsonl", 0)]).isEmpty)

        // A complete listing drops what the host no longer has from the state; the copy stays.
        _ = m.plan(claude: nil, pi: nil, files: [], complete: true)
        #expect(m.state.files.isEmpty && FileManager.default.fileExists(atPath: file.path))
    }

    @Test(arguments: ["--root--/p1.jsonl", "p1.jsonl"]) func indexedAsTheHosts(relative: String) async throws {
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
        #expect(HostMirror(dir: mirror).local("pi", relative)?.path == mirror.path + "/pi/" + relative)
        try write("pi/\(relative)", [["type": "session", "cwd": "/root", "timestamp": "2026-11-02T10:00:00.000Z"],
                                          ["type": "message", "timestamp": "2026-11-02T10:00:01.000Z",
                                           "message": ["role": "user", "content": [["type": "text", "text": "tune the walrus cache"]]]]])
        await withCheckedContinuation { done in
            index.refreshMirror(claude: mirror.appendingPathComponent("claude"), pi: mirror.appendingPathComponent("pi"),
                                piRemote: "/custom/sessions", host: host) { done.resume() }
        }
        func list(_ host: UUID?, after: Double? = nil) async -> [(hit: SearchHit, indexed: Double)]? {
            await withCheckedContinuation { done in index.conversations(host: host, indexedAfter: after) { done.resume(returning: $0) } }
        }
        let rows = try #require(await list(host))
        let hits = rows.map(\.hit)
        let keys = ["claude:c1", "pi:/custom/sessions/\(relative)"].map { SessionRecord.scopedKey($0, host: host) }
        #expect(hits.map(\.key) == keys)
        #expect(hits.allSatisfy { $0.origin == host } && hits[1].sessionId == "/custom/sessions/\(relative)")
        #expect(hits[0].cwd == "/srv/app")
        // This Mac's own are apart; only what was indexed since counts.
        #expect(await list(nil)?.isEmpty == true)
        #expect(rows.allSatisfy { $0.indexed > Date().timeIntervalSince1970 - 60 })
        #expect(await list(host, after: rows.map(\.indexed).max())?.isEmpty == true)

        // An unambiguous legacy row moves intact, including a Corral-only rename.
        index.setCustomTitle(key: keys[0], title: "Release checklist")
        try index.queue.sync {
            let db = try #require(index.db)
            for (table, column) in [("sessions", "key"), ("sources", "session_key"), ("doc_map", "session_key")] {
                try db.prepare("UPDATE \(table) SET \(column) = 'claude:c1' WHERE \(column) = ?").bind(keys[0]).run()
            }
        }
        try index.open()
        index.queue.sync {}
        #expect(await list(host, after: rows.map(\.indexed).max())?.isEmpty == true)
        let one = await withCheckedContinuation { done in index.lookup(key: keys[0]) { done.resume(returning: $0) } }
        #expect(one?.origin == host && one?.title == "Release checklist")
        // Written again under the old key (an older build): the duplicate goes, the scoped row stays.
        try index.queue.sync {
            let db = try #require(index.db)
            try db.prepare("INSERT INTO sessions(key, agent, session_id, host) VALUES ('claude:c1', 'claude', 'c1', ?)").bind(host.uuidString).run()
        }
        try index.open()
        index.queue.sync {}
        try index.queue.sync {
            var left: [String] = []
            try index.db?.prepare("SELECT key FROM sessions WHERE session_id = 'c1'").rows { left.append($0.string(0) ?? "") }
            #expect(left == [keys[0]])
        }
        // Handover reads the copy here.
        let handover = try index.readQueue.sync { try index.handoverSync(for: hits[1], roots: .standard) }
        #expect(handover.source?.contains("/hosts/\(host.uuidString)/pi/\(relative)") == true, "\(handover.source ?? "")")

        index.removeHost(host)
        index.queue.sync {}
        #expect(await list(host)?.isEmpty == true)
        var sources = 0
        try index.queue.sync { try index.db?.prepare("SELECT COUNT(*) FROM sources").rows { sources = Int($0.int(0)) } }
        #expect(sources == 0)
    }

    @Test func successivePiRootsRetainDistinctFullRecords() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = UUID(), name = "same.jsonl"
        let folder = dir.appendingPathComponent("hosts/\(host.uuidString)")
        let index = SearchIndex(path: dir.appendingPathComponent("index.sqlite").path)
        try index.open()
        func bytes(_ text: String) -> Data {
            Data((#"{"type":"message","message":{"role":"user","content":[{"type":"text","text":""# + text + #""}]}}"# + "\n").utf8)
        }
        let listing = [entry("pi", name, Int64(bytes("one").count))]
        // Start with the layout and state.json shipped before roots were namespaced.
        let legacy = folder.appendingPathComponent("pi/\(name)")
        try FileManager.default.createDirectory(at: legacy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes("one").write(to: legacy)
        try Data("{\"pi\":\"/one\",\"files\":{\"pi/same.jsonl\":{\"inode\":7,\"size\":\(listing[0].size)}}}".utf8)
            .write(to: folder.appendingPathComponent("state.json"))
        for text in ["one", "two", "six", "one"] {
            let mirror = HostMirror(dir: folder)
            let needs = mirror.plan(claude: nil, pi: "/" + text, files: listing, complete: true)
            if text == "one" { #expect(needs.isEmpty) } else {
                let need = try #require(needs.first)
                #expect(need.offset == 0)
                #expect(mirror.write(need, offset: 0, data: bytes(text), inode: 7))
            }
            mirror.save()
            await withCheckedContinuation { done in
                index.refreshMirror(claude: mirror.claudeRoot, pi: mirror.piRoot, piRemote: mirror.state.pi, host: host) { done.resume() }
            }
        }
        var paths = Set<String>()
        for text in ["one", "two", "six"] {
            let key = SessionRecord.scopedKey("pi:/\(text)/\(name)", host: host)
            let hit = try #require(await withCheckedContinuation { done in index.lookup(key: key) { done.resume(returning: $0) } })
            let h = try index.handoverSync(for: hit, roots: .standard)
            #expect(h.recent.map(\.text) == [text])
            let path = try #require(h.source?.components(separatedBy: " (JSON lines").first)
            #expect(paths.insert(path).inserted)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes(text))
            try FileManager.default.removeItem(atPath: path)
            #expect(try index.handoverSync(for: hit, roots: .standard).source == nil)
            try index.queue.sync { try index.db?.prepare("DELETE FROM sources WHERE session_key = ?").bind(key).run() }
            #expect(try index.handoverSync(for: hit, roots: .standard).source == nil)
        }
    }

    /// Old PI folders' copies fill the budget: the limit shows, and deleting them (the user's choice) frees it.
    @Test func copyLimitAndOldCopies() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = UUID(), folder = dir.appendingPathComponent("hosts/\(host.uuidString)")
        let old = folder.appendingPathComponent("pi/old.jsonl")
        try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((#"{"type":"message","message":{"role":"user","content":[{"type":"text","text":"oldcopyword"}]}}"# + "\n").utf8).write(to: old)
        try Data("{\"pi\":\"/one\",\"files\":{\"pi/old.jsonl\":{\"inode\":7,\"size\":\(limit)}}}".utf8)
            .write(to: folder.appendingPathComponent("state.json"))
        let index = SearchIndex(path: dir.appendingPathComponent("index.sqlite").path)
        try index.open()
        var mirror = HostMirror(dir: folder)
        await withCheckedContinuation { done in
            index.refreshMirror(claude: mirror.claudeRoot, pi: mirror.piRoot, piRemote: "/one", host: host) { done.resume() }
        }
        #expect(try index.readQueue.sync { try index.searchSync("oldcopyword") }.count == 1)
        #expect(mirror.plan(claude: nil, pi: "/two", files: [entry("pi", "new.jsonl", 10, inode: 8)], limit: limit).isEmpty)
        #expect(mirror.usage == HostMirror.Usage(full: true, old: limit))
        mirror.save()
        mirror = HostMirror(dir: folder)
        #expect(mirror.usage.full)
        let folders = mirror.deleteOldCopies()
        #expect(Set(folders.map(\.lastPathComponent)) == ["pi"], "\(folders)")
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(mirror.usage == HostMirror.Usage(full: false, old: 0))
        #expect(mirror.plan(claude: nil, pi: "/two", files: [entry("pi", "new.jsonl", 10, inode: 8)], limit: limit).count == 1)
        await withCheckedContinuation { done in index.forgetSources(under: folders) { done.resume() } }
        #expect(try index.readQueue.sync { try index.searchSync("oldcopyword") }.isEmpty)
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
