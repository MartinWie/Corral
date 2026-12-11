import Foundation
@testable import CorralCore
import Testing

/// Budgets for CorralCore work off the main thread: indexing and search, transcript listing, short
/// commands and closed-session pruning. Enforced by scripts/perf.sh (CORRAL_PERF=1, release, serial).
@Suite(.serialized)
struct CorePerformanceTests {
    static let enforce = ProcessInfo.processInfo.environment["CORRAL_PERF"] != nil

    func budget(_ name: String, _ value: Double, below limit: Double) {
        print("PERF \(name): \(String(format: "%.3f", value)) (budget \(limit))")
        if Self.enforce { #expect(value < limit, "\(name) over budget") }
    }

    func ms(_ body: () throws -> Void) rethrows -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        try body()
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }

    func p95(_ xs: [Double]) -> Double { xs.sorted()[min(xs.count - 1, Int(Double(xs.count) * 0.95))] }

    func line(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self) + "\n"
    }

    struct Setup {
        let dir: URL
        let index: SearchIndex
        let roots: SearchIndex.Roots
    }

    func setup() throws -> Setup {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let index = SearchIndex(path: dir.appendingPathComponent("index.sqlite").path)
        try index.open()
        index.queue.sync {}
        return Setup(dir: dir, index: index, roots: SearchIndex.Roots(claudeProjects: dir.appendingPathComponent("projects"),
                                                                     opencodeDB: dir.appendingPathComponent("opencode/opencode.db"),
                                                                     piSessions: dir.appendingPathComponent("pi")))
    }

    func refresh(_ s: Setup, _ sources: Set<SearchIndex.Source> = [.pi]) async {
        await withCheckedContinuation { c in s.index.refresh(sources, roots: s.roots) { c.resume() } }
    }

    /// `files` PI sessions of `turns` turns, each with a 20 KB tool result (capped when indexed).
    func writePi(_ s: Setup, files: Int, turns: Int) throws -> Int64 {
        let output = String(repeating: "build output line\n", count: 1100)
        var bytes: Int64 = 0
        for i in 0..<files {
            let dir = s.roots.piSessions.appendingPathComponent("--repo\(i % 20)--")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var text = line(["type": "session", "id": "p\(i)", "cwd": "/repo\(i % 20)", "timestamp": "2026-12-01T10:00:00.000Z"])
            for t in 0..<turns {
                text += line(["type": "message", "message": ["role": "user", "content": [["type": "text", "text": "turn \(t) of walrus\(i) tune the cache"]]]])
                text += line(["type": "message", "message": ["role": "toolResult", "content": [["type": "text", "text": output]]]])
                text += line(["type": "message", "message": ["role": "assistant", "content": [["type": "text", "text": "Done with step \(t) for heron\(i)."]]]])
            }
            try Data(text.utf8).write(to: dir.appendingPathComponent("2026_p\(i).jsonl"))
            bytes += Int64(text.utf8.count)
        }
        return bytes
    }

    @Test func piIndexingSearchAndRenames() async throws {
        let s = try setup()
        defer { try? FileManager.default.removeItem(at: s.dir) }
        let bytes = try writePi(s, files: 300, turns: 20)
        let t0 = DispatchTime.now().uptimeNanoseconds
        await refresh(s)
        let first = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        budget("PI first index ms (300 sessions, \(bytes >> 20) MB, 20 KB tool output per turn)", first, below: 6000)
        let size = (try FileManager.default.attributesOfItem(atPath: s.dir.appendingPathComponent("index.sqlite").path)[.size] as? Int64) ?? 0
        budget("PI index size MB (tool output capped)", Double(size) / 1e6, below: 40)

        var samples: [Double] = []
        for q in ["walrus", "heron12", "tune cache", "step 7", "nothinghere"] {
            for _ in 0..<10 { samples.append(try ms { _ = try s.index.readQueue.sync { try s.index.searchSync(q) } }) }
        }
        budget("PI search p95 ms (300 sessions × 60 lines)", p95(samples), below: 25)

        // Nothing changed: a pass only stats files. With early renames waiting it also looks them up once.
        func median() async -> Double {
            var xs: [Double] = []
            for _ in 0..<3 { xs.append(await measure { await refresh(s) }) }
            return xs.sorted()[1]
        }
        let noop = await median()
        for i in 0..<256 { s.index.setCustomTitle(key: "claude:pending-\(i)", title: "Later \(i)") }
        let pending = await median()
        budget("index no-op pass ms (300 PI files)", noop, below: 20)
        budget("index no-op pass ms (+256 early renames waiting)", pending, below: noop + 15)
    }

    /// 2000 sessions over a year, 40 docs each (prompts, answers, commands, output): broad, multi-word,
    /// narrow and empty-result queries, as typed into Search.
    @Test func searchRankingCost() throws {
        let s = try setup()
        defer { try? FileManager.default.removeItem(at: s.dir) }
        let now = Date().timeIntervalSince1970
        let words = ["kafka", "consumer", "lag", "thumb", "resize", "heic", "deploy", "garden", "beds", "invoice",
                     "parser", "cache", "retry", "socket", "render", "sidebar", "index", "query", "token", "build"]
        try s.index.queue.sync {
            let db = try #require(s.index.db)
            try db.transaction {
                for i in 0..<2000 {
                    let key = "claude:bench-\(i)"
                    let ts = now - Double(i) * 15_000  // ~1 year spread
                    try SearchIndex.upsertSession(db: db, key: key, agent: .claude, sessionId: "bench-\(i)", cwd: "/r\(i % 30)",
                                                  custom: nil, ai: "Session \(i)", firstPrompt: "work \(i)", created: ts, updated: ts)
                    for d in 0..<40 {
                        let role = ["user", "assistant", "command", "terminal"][d % 4]
                        let text = (0..<24).map { words[(i &* 7 &+ d &* 13 &+ $0 &* 3) % words.count] }.joined(separator: " ")
                            + (i % 9 == 0 && d == 3 ? " consumer lag spike" : "")
                        try SearchIndex.insertDoc(db: db, key: key, role: role, ts: ts + Double(d), text: text)
                    }
                }
            }
        }
        var single: [Double] = [], multi: [Double] = []
        for _ in 0..<15 {
            for q in ["kafka", "ren", "invoice"] { single.append(try ms { _ = try s.index.readQueue.sync { try s.index.searchSync(q) } }) }
            for q in ["consumer lag", "thumb resize heic", "garden beds deploy"] {
                multi.append(try ms { _ = try s.index.readQueue.sync { try s.index.searchSync(q) } })
            }
        }
        if ProcessInfo.processInfo.environment["CORRAL_SEARCH_PHASES"] != nil {
            try s.index.readQueue.sync {
                let db = try #require(s.index.readDB)
                func time(_ name: String, _ sql: String, _ arg: String) throws {
                    var n = 0
                    let t = try ms { try db.prepare(sql).bind(arg).scan({ _ in n += 1; return true }) }
                    print("PHASE \(name): \(String(format: "%.1f", t)) ms, \(n) rows")
                }
                for q in ["kafka", "consumer lag"] {
                    let m = SearchIndex.ftsQuery(q)
                    try time("\(q) match only", "SELECT rowid FROM docs WHERE docs MATCH ?", m)
                    try time("\(q) match+bm25", "SELECT rowid, bm25(docs) FROM docs WHERE docs MATCH ?", m)
                    try time("\(q) match+bm25+join", "SELECT m.session_key, docs.rowid, m.role, bm25(docs) FROM docs JOIN doc_map m ON m.id = docs.rowid WHERE docs MATCH ?", m)
                }
                try time("phrase", "SELECT DISTINCT m.session_key FROM docs JOIN doc_map m ON m.id = docs.rowid WHERE docs MATCH ?", "\"consumer lag\"*")
            }
        }
        budget("search p95 ms (2000 sessions × 40 docs, one word)", p95(single), below: 200)
        budget("search p95 ms (2000 sessions × 40 docs, several words)", p95(multi), below: 260)
    }

    @Test func canonicalKeyMigration() throws {
        let s = try setup()
        defer { try? FileManager.default.removeItem(at: s.dir) }
        try s.index.queue.sync {
            let db = try #require(s.index.db)
            try db.exec("BEGIN")
            for i in 0..<2000 {
                let raw = s.dir.appendingPathComponent("pi/s\(i).jsonl").path
                try db.prepare("INSERT INTO sessions(key, agent, session_id) VALUES (?, 'pi', ?)").bind("pi:" + raw, raw).run()
                try db.prepare("INSERT INTO sources(path, session_key, offset) VALUES (?, ?, 0)").bind(raw, "pi:" + raw).run()
                for j in 0..<5 { try SearchIndex.insertDoc(db: db, key: "pi:" + raw, role: "user", ts: Double(j), text: "message \(j) of \(i)") }
            }
            try db.exec("COMMIT")
            try db.exec("DELETE FROM meta WHERE k = 'pi_canonical'")
        }
        let t = try ms {
            try s.index.open()
            s.index.queue.sync {}
        }
        budget("canonical PI key migration ms (2000 sessions, 10k docs, once)", t, below: 1600)
    }

    @Test func transcriptListingRepeats() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pi = dir.appendingPathComponent("pi")
        for i in 0..<2000 {
            let d = pi.appendingPathComponent("--r\(i % 40)--")
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data(line(["type": "session", "id": "p\(i)", "cwd": "/r"]).utf8).write(to: d.appendingPathComponent("2026_p\(i).jsonl"))
        }
        let files = TranscriptFiles(claude: dir.appendingPathComponent("claude").path, pi: pi.path)
        let cold = ms { _ = files.list() }
        var warm: [Double] = []
        for _ in 0..<10 { warm.append(ms { _ = files.list() }) }
        budget("server transcript listing ms (2000 PI files, first)", cold, below: 150)
        budget("server transcript listing p95 ms (2000 PI files, headers cached)", p95(warm), below: 150)
    }

    @Test func shortCommandsReturnPromptly() async throws {
        // A warm-up, then enough runs that p95 isn't simply the slowest (one late process launch).
        _ = await Subprocess.run(["/usr/bin/true"], environment: [:], timeout: 5)
        var samples: [Double] = []
        for _ in 0..<60 {
            samples.append(await measure { _ = await Subprocess.run(["/usr/bin/true"], environment: [:], timeout: 5) })
        }
        budget("short command round trip p95 ms (Subprocess)", p95(samples), below: 10)
    }

    @Test func closedPruningScales() {
        var ws = Workspace()
        let now = Date()
        for i in (0..<10_000).reversed() {  // oldest first, as they'd close
            let r = SessionRecord(cwd: "/tmp")
            ws.addSession(r)
            ws.close(r.id, at: now.addingTimeInterval(-Double(i) * 600))
        }
        let keep = KeepClosed(count: 1000, days: 30)
        var gone = 0
        let t = ms { gone = ws.pastKeeping(keep, now: now).count }
        #expect(gone == 9000)
        var w: [Double] = []
        for i in 0..<200 { w.append(ms { _ = ws.wouldKeep(closedAt: now.addingTimeInterval(-Double(i) * 3600), keep, now: now) }) }
        budget("closed pruning ms (10k closed, count + days)", t, below: 8)
        budget("found-conversation keep check p95 ms (10k closed)", p95(w), below: 0.05)
    }

    func measure(_ body: () async -> Void) async -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        await body()
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }
}
