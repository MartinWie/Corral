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

    func refresh(_ s: Setup, _ sources: Set<SearchIndex.Source> = [.pi], changed: [String]? = nil) async {
        await withCheckedContinuation { c in s.index.refresh(sources, roots: s.roots, changed: changed) { c.resume() } }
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
        // A PI session at work: FSEvents names its file, the others aren't looked at.
        let busy = s.roots.piSessions.appendingPathComponent("--repo0--/2026_p0.jsonl").path
        var one: [Double] = []
        for _ in 0..<9 { one.append(await measure { await refresh(s, changed: [busy]) }) }
        budget("index pass ms, one of 300 PI files changed", spread("one PI file", one), below: 3)
        budget("index no-op pass ms (+256 early renames waiting)", pending, below: noop + 15)
    }

    /// Median, with the fastest and slowest printed.
    func spread(_ name: String, _ xs: [Double]) -> Double {
        let s = xs.sorted()
        print("PERF   \(name): min \(String(format: "%.3f", s[0])), max \(String(format: "%.3f", s[s.count - 1])), n \(s.count)")
        return s[s.count / 2]
    }

    /// Claude transcripts are mostly tool results: indexed, opened on the phone and read for `corral`.
    @Test func claudeTranscripts() async throws {
        let output = String(repeating: "build output line\n", count: 1100)
        func transcript(_ i: Int, turns: Int) -> Data {
            var text = ""
            for t in 0..<turns {
                let ts = "2026-12-01T10:00:00.000Z"
                text += line(["type": "user", "cwd": "/repo", "timestamp": ts, "message": ["role": "user", "content": "turn \(t) of walrus\(i) tune the cache"]])
                text += line(["type": "user", "cwd": "/repo", "timestamp": ts, "toolUseResult": ["stdout": output],
                              "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t\(t)", "content": output]]]])
                text += line(["type": "assistant", "cwd": "/repo", "timestamp": ts,
                              "message": ["role": "assistant", "content": [["type": "text", "text": "Done with step \(t) for heron\(i)."]]]])
            }
            return Data(text.utf8)
        }
        var first: [Double] = [], bytes = 0
        for _ in 0..<5 {
            let s = try setup()
            defer { try? FileManager.default.removeItem(at: s.dir) }
            let project = s.roots.claudeProjects.appendingPathComponent("-repo")
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            bytes = 0
            for i in 0..<100 {
                let data = transcript(i, turns: 30)
                try data.write(to: project.appendingPathComponent("\(UUID().uuidString).jsonl"))
                bytes += data.count
            }
            first.append(await measure { await refresh(s, [.claude]) })
        }
        budget("Claude first index ms (100 sessions, \(bytes >> 20) MB, mostly tool output)", spread("Claude first index ms", first), below: 3000)

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: file) }
        try transcript(0, turns: 100).write(to: file)
        let place = Conversation.Place(root: file.deletingLastPathComponent().path, parts: [file.lastPathComponent])
        var open: [Double] = [], last: [Double] = []
        for _ in 0..<50 {
            open.append(ms { #expect(Conversation.read(agent: "claude", place)?.messages?.isEmpty == false) })
            last.append(ms { #expect(TranscriptTail.lastAssistantText(path: file.path) != nil) })
        }
        budget("conversation open ms (last 1 MB)", spread("conversation open ms", open), below: 50)
        // Many short lines: what each costs counts.
        try Data(String(repeating: line(["type": "assistant", "cwd": "/repo", "timestamp": "2026-12-01T10:00:00.000Z",
                                         "message": ["role": "assistant", "content": [["type": "text", "text": String(repeating: "word ", count: 60)]]]]), count: 4000).utf8).write(to: file)
        let short = (0..<20).map { _ in ms { _ = Conversation.read(agent: "claude", place) } }
        budget("conversation open ms (last 1 MB, short lines)", spread("conversation open ms, short lines", short), below: 60)
        budget("last answer ms (last 512 KB)", spread("last answer ms", last), below: 20)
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

    @Test func transcriptListingRepeats() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pi = dir.appendingPathComponent("pi")
        for i in 0..<2000 {
            let d = pi.appendingPathComponent("--r\(i % 40)--")
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            try Data(line(["type": "session", "id": "p\(i)", "cwd": "/r", "timestamp": "2026-01-01T00:00:00Z"]).utf8).write(to: d.appendingPathComponent("2026_p\(i).jsonl"))
        }
        let files = TranscriptFiles(claude: dir.appendingPathComponent("claude").path, pi: pi.path)
        let cold = ms { _ = files.list() }
        var warm: [Double] = []
        for _ in 0..<10 { warm.append(ms { _ = files.list() }) }
        budget("server transcript listing ms (2000 PI files, first)", cold, below: 150)
        budget("server transcript listing p95 ms (2000 PI files, headers cached)", p95(warm), below: 35)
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
