@testable import CorralCore
import Foundation
import Testing
@testable import CorralServer

@Suite struct MediaMentionsTests {
    private func mentions(_ text: String) -> MediaMentions {
        var m = MediaMentions()
        m.scan(Data(text.utf8), tops: ["/Users/u"], home: "/Users/u")
        return m
    }

    private let git = "/Users/u/Git"

    @Test func aPathOrANameWithItsFolderCounts() {
        let m = mentions(#"""
        {"cwd":"/Users/u/Git/shop","text":"Wrote /Users/u/Git/shop/out/chart.png\nand `shots/home.png`, $OUT/list.jpg."}
        {"command":"ls /Users/u/Git/shop/tmp && open ~/Git/My\\ Site/a\\ b.gif","out":"one.png\ntwo.MP4\n"}
        {"text":"see \"/Users/u/Git/shop/Final Cut.mov\" and https://example.com/web.png, /Users/u/Gitter/x.png"}
        """#)
        for yes in ["shop/out/chart.png", "shop/shots/home.png", "shop/list.jpg", "shop/tmp/list.jpg", "shop/tmp/one.png", "shop/two.MP4",
                    "My Site/a b.gif", "shop/Final Cut.mov"] { #expect(m.match("\(git)/\(yes)", root: git) == .sure, "\(yes)") }
        for no in ["game/one.png", "game/shots/home.png", "shop/other.png", "shop/deep/one.png", "web.png", "x.png", "shop/chart.png"] { #expect(m.match("\(git)/\(no)", root: git) == .none, "\(no)") }
        for yes in ["shop", "shop/out", "shop/shots", "shop/tmp", "My Site"] { #expect(m.leads(to: "\(git)/\(yes)", root: git), "\(yes)") }
        for no in ["game", "shop/node", "ter"] { #expect(!m.leads(to: "\(git)/\(no)", root: git), "\(no)") }
    }

    @Test func namesInScriptsAndOddFoldersCount() {
        let m = mentions(#"""
        {"cwd":"/Users/u/Git/my shots","text":"a.png"}
        {"cmd":"img.save(OUT + \"/one.png\"); open(f'{OUT}/two.png')","args":"{\"out\":\"made:\\nthree.png\"}"}
        """#)
        for yes in ["a.png", "one.png", "two.png", "three.png"] { #expect(m.match("\(git)/my shots/\(yes)", root: git) == .sure, "\(yes)") }
        // The agent went into a folder: what it said from above it still counts.
        #expect(mentions(#"{"cwd":"/Users/u/Git/shop","text":"out/a.png"}"#).match("\(git)/shop/out/a.png", root: "\(git)/shop/out") == .sure)
    }

    /// The same name in another project whose folder came up once, long before.
    @Test func aFolderSaidElsewhereIsWeaker() {
        let lines = [#"{"text":"see /Users/u/Git/game/README.md"}"#] + Array(repeating: #"{"cwd":"/Users/u/Git/shop","text":"x"}"#, count: 300)
            + [#"{"cwd":"/Users/u/Git/shop","text":"shots/home.png"}"#]
        let m = mentions(lines.joined(separator: "\n"))
        #expect(m.match("\(git)/shop/shots/home.png", root: git) == .sure && m.match("\(git)/game/shots/home.png", root: git) == .loose)
    }

    /// Subagents and what was said before a /clear are the session's too.
    @Test func allOfASessionsConversations() throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent("talk-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let a = UUID().uuidString.lowercased(), b = UUID().uuidString.lowercased()
        try fm.createDirectory(at: root.appendingPathComponent("p/\(a)/subagents"), withIntermediateDirectories: true)
        for f in ["p/\(a).jsonl", "p/\(b).jsonl", "p/\(a)/subagents/agent-1.jsonl", "p/\(a)/subagents/note.txt"] {
            fm.createFile(atPath: root.appendingPathComponent(f).path, contents: Data())
        }
        let board = StatusBoard()
        let id = UUID()
        board.open(id)
        for name in [a, b, a, b] {
            var e = HookEvent(agent: .claude, event: "SessionStart")
            (e.sessionId, e.source, e.transcriptPath) = (name, "clear", root.appendingPathComponent("p/\(name).jsonl").path)
            board.apply(.hook(e), to: id)
        }
        #expect(board.earlier[id]?.count == 1)
        let all = Conversation.all(agent: "claude", path: board.transcripts[id], id: b, earlier: board.earlier[id] ?? [],
                                   roots: .init(claude: root.path, codex: "/x", pi: "/x"))
        #expect(all.map { $0.parts.last! } == ["\(a).jsonl", "agent-1.jsonl", "\(b).jsonl"])
    }

    /// `claude -p` from the agent's own Bash tool reports to the same session: the phone keeps showing the session's conversation.
    @Test func aNestedRunKeepsTheSessionsTranscript() {
        let board = StatusBoard(), id = UUID()
        board.open(id)
        func hook(_ event: String, _ session: String, pid: Int32, source: String? = nil) {
            var e = HookEvent(agent: .claude, event: event)
            (e.sessionId, e.agentPid, e.source, e.transcriptPath) = (session, pid, source, "/t/\(session).jsonl")
            board.apply(.hook(e), to: id)
        }
        hook("SessionStart", "own", pid: 10, source: "resume")
        hook("PreToolUse", "own", pid: 10)
        for event in ["SessionStart", "UserPromptSubmit", "Stop"] { hook(event, "nested", pid: 20, source: event == "SessionStart" ? "startup" : nil) }
        #expect(board.transcripts[id] == "/t/own.jsonl" && board.earlier[id] == nil && board.resumed.contains(id))
        // After a /clear it is the new one.
        hook("SessionStart", "next", pid: 10, source: "clear")
        #expect(board.transcripts[id] == "/t/next.jsonl" && board.earlier[id] == ["/t/own.jsonl"] && !board.resumed.contains(id))
    }

    /// Two sessions in one folder: each lists its own, the transcript is read on as it grows.
    @Test func sessionsThatShareAFolderListTheirOwn() throws {
        let fm = FileManager.default
        let top = URL(fileURLWithPath: try #require(SessionMedia.real(NSTemporaryDirectory()))).appendingPathComponent("mentions-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: top) }
        let git = top.appendingPathComponent("Git").path, logs = top.appendingPathComponent("logs").path
        for d in [git + "/shop/shots", git + "/game", logs] { try fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        for p in ["shop/shots/a.png", "shop/shots/b.png", "game/a.png", "game/c.mov"] { fm.createFile(atPath: "\(git)/\(p)", contents: Data([1])) }
        let ids = ["shop": UUID(), "game": UUID()]
        func say(_ log: String, _ text: String) throws -> SessionMedia.Of {
            let url = URL(fileURLWithPath: "\(logs)/\(log).jsonl")
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            let h = try FileHandle(forWritingTo: url)
            try h.seekToEnd()
            try h.write(contentsOf: Data((text + "\n").utf8))
            try h.close()
            return .conversations(ids[log]!, [.init(root: logs, parts: ["\(log).jsonl"])])
        }
        // Another start each time: a list is reused for a moment.
        var start = Date(timeIntervalSinceNow: -60)
        func list(_ of: SessionMedia.Of) throws -> Set<String> {
            start += 1
            return Set(try SessionMedia.list(root: git, home: top.path, since: start, of: of).get().entries.map(\.path))
        }
        let shop = try say("shop", #"{"cwd":"\#(git)/shop","text":"made shots/a.png"}"#), game = try say("game", #"{"text":"\#(git)/game/c.mov"}"#)
        #expect(try list(shop) == ["shop/shots/a.png"])
        #expect(try list(game) == ["game/c.mov"])
        // More than one read long, its image data included.
        _ = try say("shop", #"{"data":"\#(String(repeating: "iVBORw0KGgo/", count: 400_000))"}"#)
        _ = try say("shop", #"{"text":"and shots/b.png"}"#)
        #expect(try list(shop) == ["shop/shots/a.png", "shop/shots/b.png"])
        // Nothing said yet; and a shell, which has no transcript.
        #expect(try list(.conversations(UUID(), [])).isEmpty)
        #expect(try list(.folder).count == 4)
    }
}
