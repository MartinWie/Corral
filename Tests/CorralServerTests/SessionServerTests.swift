import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A client of the session server over its real socket: frames in, frames out.
final class TestClient {
    let fd: Int32
    private var decoder = ServerWire.Decoder()
    private(set) var frames: [ServerWire.Frame] = []
    private var nextId = 0

    init(path: String) throws {
        fd = socket(AF_UNIX, Sys.stream, 0)
        var addr = try #require(UnixSocket.address(path))
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { throw POSIXError(.ECONNREFUSED) }
        Sys.noSigPipe(socket: fd)
        var tv = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    deinit { close(fd) }

    func send(_ data: Data) { _ = data.withUnsafeBytes { Sys.write(fd, $0.baseAddress, $0.count) } }

    @discardableResult
    func request(_ message: [String: Any]) -> Int {
        nextId += 1
        var m = message
        m["id"] = nextId
        send(ServerWire.json(m))
        return nextId
    }

    /// Reads until `condition` holds over everything received, `timeout` passes or the server closes.
    @discardableResult
    func until(timeout: TimeInterval = 5, _ condition: ([ServerWire.Frame]) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !condition(frames), Date() < deadline {
            let n = Sys.read(fd, &buffer, buffer.count)
            if n == 0 { break }   // the server closed: nothing more comes
            if n > 0, let more = try? decoder.feed(Data(buffer[0..<n])) { frames += more }
        }
        return condition(frames)
    }

    func reply(_ id: Int) -> [String: Any]? {
        frames.lazy.filter { $0.kind == .json }.compactMap { ServerWire.parseJSON($0.payload) }.first { $0["id"] as? Int == id }
    }

    func waitReply(_ id: Int) -> [String: Any]? {
        until { _ in self.reply(id) != nil }
        return reply(id)
    }

    func output(_ session: UUID) -> String {
        String(decoding: frames.filter { $0.kind == .output }.compactMap { ServerWire.parseOutput($0.payload) }.filter { $0.session == session }
            .reduce(Data()) { $0 + $1.bytes }, as: UTF8.self)
    }

    func pushed(_ type: String) -> [[String: Any]] {
        frames.filter { $0.kind == .json }.compactMap { ServerWire.parseJSON($0.payload) }.filter { $0["t"] as? String == type }
    }
}

@Suite(.serialized)
struct SessionServerTests {
    func server() throws -> SessionServer {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path)
        try s.start()
        return s
    }

    func spawnShell(_ c: TestClient, cols: Int = 80, rows: Int = 24) throws -> UUID {
        let id = c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"], "env": ["PS1": "$ ", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
                            "cwd": NSTemporaryDirectory(), "cols": cols, "rows": rows])
        let answer = try #require(c.waitReply(id))
        return try #require((answer["session"] as? String).flatMap(UUID.init(uuidString:)))
    }

    func screen(_ c: TestClient, _ session: UUID) -> String {
        (c.waitReply(c.request(["t": "text", "session": session.uuidString]))?["text"] as? String) ?? ""
    }

    /// A session that printed a lot ends: its exit note comes after all of its output (the bulk lane keeps
    /// it behind), while a quiet session's echo isn't held behind that output.
    @Test func exitFollowsAFloodedSessionsOutput() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = try spawnShell(c)
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        c.send(ServerWire.input(session: id, bytes: Data("head -c 3000000 /dev/zero | tr '\\0' y; echo EN''D; exit\n".utf8)))
        // Not reading meanwhile: its output piles up at the server when it exits.
        Thread.sleep(forTimeInterval: 1.5)
        #expect(c.until(timeout: 20) { _ in !c.pushed("exited").isEmpty })
        let exited = try #require(c.frames.lastIndex { $0.kind == .json && ServerWire.parseJSON($0.payload)?["t"] as? String == "exited" })
        let last = try #require(c.frames.lastIndex { $0.kind == .output })
        #expect(exited > last)
        #expect(c.output(id).contains("END"))
    }

    /// The phone shows it above the screen it has: nothing of that twice, and nothing under a full-screen program.
    @Test func historyIsWhatScrolledOff() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawnShell(c, rows: 10)
        func history() -> String? { c.waitReply(c.request(["t": "text", "session": session.uuidString, "history": true]))?["history"] as? String }
        #expect(history() == "")
        c.send(ServerWire.input(session: session, bytes: Data("i=1; while [ $i -le 40 ]; do echo line-$i-; i=$((i+1)); done; echo EN''D\n".utf8)))
        #expect(c.until { _ in screen(c, session).contains("END") && screen(c, session).hasSuffix("$") || screen(c, session).contains("END\n$") })
        let past = try #require(history())
        #expect(past.contains("line-1-") && past.contains("line-25-") && !past.contains("line-40-") && !past.contains("END\n"))
        #expect(screen(c, session).hasPrefix(past))
        c.send(ServerWire.input(session: session, bytes: Data("printf '\\033[?1049h\\033[Hfull'\n".utf8)))
        #expect(c.until { _ in history() == "" })
    }

    @Test func helloAndListAnswer() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let hello = try #require(c.waitReply(c.request(["t": "hello", "version": ServerWire.version])))
        #expect(hello["version"] as? Int == ServerWire.version && hello["server"] as? String == "corral-server")
        #expect(hello["instance"] as? String == s.instance)
        #expect(hello["agents"] is [String])
        let list = try #require(c.waitReply(c.request(["t": "list"])))
        #expect((list["sessions"] as? [Any])?.isEmpty == true)
        #expect(list["instance"] as? String == s.instance && list["version"] as? Int == ServerWire.version)
    }

    /// A shell on a real PTY: what it prints lands in the server's terminal state, input reaches it,
    /// resize changes its window, close ends it and every client hears.
    @Test func aSessionRunsAndTakesInput() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawnShell(c)
        c.send(ServerWire.input(session: session, bytes: Data("echo typed-$((40+2))\n".utf8)))
        var text = ""
        let deadline = Date().addingTimeInterval(5)
        while !text.contains("typed-42"), Date() < deadline { text = screen(c, session); usleep(50_000) }
        #expect(text.contains("typed-42"))
        _ = c.waitReply(c.request(["t": "resize", "session": session.uuidString, "cols": 100, "rows": 30]))
        c.send(ServerWire.input(session: session, bytes: Data("stty size\n".utf8)))
        #expect(c.until { _ in self.screen(c, session).contains("30 100") })
        let list = try #require(c.waitReply(c.request(["t": "list"]))?["sessions"] as? [[String: Any]])
        #expect(list.first?["cols"] as? Int == 100 && list.first?["alive"] as? Bool == true)
        c.request(["t": "close", "session": session.uuidString])
        #expect(c.until { _ in !c.pushed("exited").isEmpty })
        #expect(c.pushed("exited").first?["session"] as? String == session.uuidString)
    }

    /// The point of the server: a session outlives its client, and the next client attaching sees the
    /// screen as it is (snapshot), then live output.
    @Test func aSessionOutlivesItsClientAndReattaches() throws {
        let s = try server()
        defer { s.stop() }
        var first: TestClient? = try TestClient(path: s.path)
        let session = try spawnShell(first!)
        first!.send(ServerWire.input(session: session, bytes: Data("printf 'before-%s\\n' gone\n".utf8)))
        #expect(first!.until { _ in self.screen(first!, session).contains("before-gone") })
        first = nil  // the app quits
        usleep(200_000)
        let second = try TestClient(path: s.path)
        #expect((second.waitReply(second.request(["t": "list"]))?["sessions"] as? [[String: Any]])?.count == 1)
        let attached = try #require(second.waitReply(second.request(["t": "attach", "session": session.uuidString])))
        #expect(attached["t"] as? String == "attached")
        #expect(second.until { _ in second.output(session).contains("before-gone") })
        #expect(second.output(session).hasPrefix("\u{1b}c"))
        second.send(ServerWire.input(session: session, bytes: Data("echo after-$((1+1))\n".utf8)))
        #expect(second.until { _ in second.output(session).contains("after-2") })
        // Sequence numbers count output bytes: live frames continue where the snapshot's left off.
        let seqs = second.frames.compactMap { $0.kind == .output ? ServerWire.parseOutput($0.payload)?.seq : nil }
        #expect(seqs == seqs.sorted())
    }

    /// It ended before the server got to watch it (a busy machine): macOS may report it gone before it can be
    /// reaped, and drops what a program printed last if nobody reads it in time.
    @Test(arguments: [("/bin/echo", 0.3, Int32(0), "hello"), ("/nonexistent/x", 1.5, 127, "can't run /nonexistent/x")])
    func aSessionThatEndsAtOnceIsReported(path: String, late: Double, code: Int32, said: String) throws {
        let queue = DispatchQueue(label: "session"), ended = DispatchSemaphore(value: 0), began = ContinuousClock.now
        let s = try Session(id: UUID(), path: path, args: ["hello"], env: [:], cwd: "/", cols: 80, rows: 24, queue: queue)
        nonisolated(unsafe) var output = Data(), exit: Int32?
        s.onOutput = { bytes, _ in output += bytes }
        s.onExit = { exit = $0; ended.signal() }
        Thread.sleep(forTimeInterval: late)
        queue.sync { s.start() }
        // macOS keeps a program's last output about 0.6 s; a busy machine gets here later.
        let dropped = code == 0 && began.duration(to: .now) > .milliseconds(500)
        #expect(ended.wait(timeout: .now() + 5) == .success)
        queue.sync { #expect(exit == code && (dropped || String(decoding: output, as: UTF8.self).contains(said))) }
    }

    @Test func aSessionThatEndsByItselfIsReported() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = c.request(["t": "spawn", "path": "/bin/sh", "args": ["-c", "echo bye; exit 7"], "env": ["PATH": "/usr/bin:/bin"],
                            "cwd": "/", "cols": 80, "rows": 24])
        #expect(c.waitReply(id)?["t"] as? String == "spawned")
        #expect(c.until { _ in !c.pushed("exited").isEmpty })
        #expect(c.pushed("exited").first?["code"] as? Int == 7)
        #expect((c.waitReply(c.request(["t": "list"]))?["sessions"] as? [Any])?.isEmpty == true)
        // A program that can't run: the session says why and ends with 127, like a shell.
        // Attached in the same write, as a pane does: after the answer it may have ended already.
        let badId = UUID()
        c.send(ServerWire.json(["t": "spawn", "session": badId.uuidString, "path": "/nonexistent/x", "cwd": "/"])
            + ServerWire.json(["t": "attach", "session": badId.uuidString]))
        #expect(c.until { _ in c.pushed("exited").contains { $0["session"] as? String == badId.uuidString } })
        #expect(c.pushed("exited").first { $0["session"] as? String == badId.uuidString }?["code"] as? Int == 127)
        #expect(c.output(badId).contains("corral-server: can't run /nonexistent/x"))
    }

    /// A request naming no session, or one not there, is answered with an error (a client waits otherwise).
    @Test func sessionRequestsWithoutASessionFail() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        for t in ["attach", "resize", "interrupt", "text", "foreground", "answer", "choose", "media", "conversation"] {
            for session in [nil, "not-a-uuid", UUID().uuidString] as [String?] {
                var m: [String: Any] = ["t": t]
                m["session"] = session
                #expect(c.waitReply(c.request(m))?["t"] as? String == "error", "\(t) \(session ?? "nil")")
            }
        }
    }

    /// A directory that is gone: the session starts in HOME instead, as a terminal does.
    @Test func aMissingDirectoryFallsBackToHome() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        let id = c.request(["t": "spawn", "path": "/bin/sh", "args": ["-c", "pwd; sleep 5"], "env": ["PATH": "/usr/bin:/bin", "HOME": home],
                            "cwd": "/nonexistent/gone", "cols": 80, "rows": 24])
        let spawned = c.waitReply(id)?["session"] as? String
        let session = try #require(spawned.flatMap { UUID(uuidString: $0) })
        #expect(c.until { _ in self.screen(c, session).contains(home) })
    }

    /// A long scrollback goes out in frames the decoder takes (`ServerWire.maxFrame`), all at the
    /// snapshot's seq: one frame per snapshot broke every attach past 4 MB.
    @Test func aSnapshotIsCutIntoFrames() throws {
        let s = SessionServer(path: NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock")
        s.snapshotChunk = 4096
        try s.start()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawnShell(c)
        c.send(ServerWire.input(session: session, bytes: Data("seq 1 3000; echo FILLED-$((1+1))\n".utf8)))
        #expect(c.until(timeout: 10) { _ in self.screen(c, session).contains("FILLED-2") })
        let other = try TestClient(path: s.path)
        _ = other.waitReply(other.request(["t": "attach", "session": session.uuidString]))
        #expect(other.until { _ in other.output(session).contains("FILLED-2") })
        let parts = other.frames.compactMap { $0.kind == .output ? ServerWire.parseOutput($0.payload) : nil }
        #expect(parts.count > 2 && parts.allSatisfy { $0.bytes.count <= 4096 })
        #expect(Set(parts.map(\.seq)).count == 1)
        #expect(other.output(session).hasPrefix("\u{1b}c"))
        #expect(other.output(session).contains("2999"))
    }

    /// A client reading slower than its session prints loses the backlog, not its connection: once it
    /// reads again it gets the screen as it is now, then live output.
    @Test func aSlowClientCatchesUpWithASnapshot() throws {
        let s = SessionServer(path: NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock")
        s.maxBacklog = 64 << 10
        try s.start()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawnShell(c, cols: 120, rows: 40)
        let slow = try TestClient(path: s.path)
        _ = slow.waitReply(slow.request(["t": "attach", "session": session.uuidString]))
        c.send(ServerWire.input(session: session, bytes: Data("head -c 2000000 /dev/zero | tr '\\0' y; echo; echo DONE-$((6*7))\n".utf8)))
        #expect(c.until(timeout: 20) { _ in self.screen(c, session).contains("DONE-42") })
        #expect(slow.until(timeout: 10) { _ in slow.output(session).contains("DONE-42") })
        let seen = slow.output(session)
        #expect(seen.components(separatedBy: "\u{1b}c").count >= 3)  // the attach's snapshot and a later one
        slow.send(ServerWire.input(session: session, bytes: Data("echo still-$((2+3))\n".utf8)))
        #expect(slow.until { _ in slow.output(session).contains("still-5") })
    }

    /// Close takes the session out at once: the same id can start again (undo close) while the old
    /// process still takes its time to end, and its end reaches no one.
    @Test func aClosedIdCanStartAgainAtOnce() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = UUID()
        let stubborn = c.request(["t": "spawn", "session": id.uuidString, "path": "/bin/sh", "args": ["-c", "trap '' HUP; sleep 30"],
                                  "env": ["PATH": "/usr/bin:/bin"], "cwd": "/", "cols": 80, "rows": 24])
        #expect(c.waitReply(stubborn)?["t"] as? String == "spawned")
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        #expect(c.waitReply(c.request(["t": "close", "session": id.uuidString]))?["t"] as? String == "closing")
        #expect(c.until { _ in c.pushed("exited").count == 1 })
        let again = c.request(["t": "spawn", "session": id.uuidString, "path": "/bin/sh", "args": ["-i"],
                               "env": ["PS1": "$ ", "PATH": "/usr/bin:/bin"], "cwd": "/", "cols": 80, "rows": 24])
        #expect(c.waitReply(again)?["t"] as? String == "spawned")
        _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString]))
        usleep(2_500_000)  // the old one is killed after 2 s
        c.until(timeout: 0.3) { _ in false }
        #expect(c.pushed("exited").count == 1)
        let list = c.waitReply(c.request(["t": "list"]))?["sessions"] as? [[String: Any]]
        #expect(list?.count == 1 && list?.first?["alive"] as? Bool == true)
        let exists = c.waitReply(c.request(["t": "spawn", "session": id.uuidString, "path": "/bin/sh", "cwd": "/"]))
        #expect(exists?["code"] as? String == "exists")
    }

    /// One close for several sessions (the app quitting with the setting off).
    @Test func severalSessionsCloseInOneRequest() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let a = try spawnShell(c), b = try spawnShell(c)
        let reply = c.waitReply(c.request(["t": "close", "sessions": [a.uuidString, b.uuidString, UUID().uuidString]]))
        #expect(reply?["t"] as? String == "closing")
        #expect((c.waitReply(c.request(["t": "list"]))?["sessions"] as? [Any])?.isEmpty == true)
        #expect(c.waitReply(c.request(["t": "close", "sessions": [UUID().uuidString]]))?["t"] as? String == "error")
    }

    /// Attaching while the output stops in the middle of an escape sequence: the snapshot waits until
    /// the sequence is complete (else its rest would arrive after the reset as text).
    @Test func aSnapshotWaitsForASequenceToEnd() throws {
        let s = SessionServer(path: NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock")
        s.boundaryWait = 10
        try s.start()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = c.request(["t": "spawn", "path": "/bin/sh", "args": ["-c", "printf 'READY\\033[3'; sleep 1; printf '1mRED-OK\\n'; sleep 30"],
                            "env": ["PATH": "/usr/bin:/bin"], "cwd": "/", "cols": 80, "rows": 24])
        let spawned = c.waitReply(id)?["session"] as? String
        let session = try #require(spawned.flatMap { UUID(uuidString: $0) })
        #expect(c.until { _ in self.screen(c, session).contains("READY") })
        let other = try TestClient(path: s.path)
        let t0 = Date()
        _ = other.waitReply(other.request(["t": "attach", "session": session.uuidString]))
        #expect(other.until(timeout: 5) { $0.contains { $0.kind == .output } })
        #expect(Date().timeIntervalSince(t0) > 0.5)
        let first = try #require(other.frames.first { $0.kind == .output }.flatMap { ServerWire.parseOutput($0.payload) })
        #expect(String(decoding: first.bytes, as: UTF8.self).contains("RED-OK"))
    }

    @Test func sequenceBoundaries() {
        func boundary(_ s: String) -> Bool {
            var t = SequenceTracker()
            t.feed(Data(s.utf8))
            return t.atBoundary
        }
        #expect(boundary("plain text") && boundary("\u{1b}[31mred\u{1b}[0m") && boundary("\u{1b}]0;title\u{07}"))
        #expect(boundary("\u{1b}]8;;https://x\u{1b}\\link") && boundary("é and 日本") && boundary("\u{1b}(B"))
        #expect(!boundary("\u{1b}") && !boundary("\u{1b}[3") && !boundary("\u{1b}]0;tit") && !boundary("\u{1b}P1$r"))
        var t = SequenceTracker()
        t.feed(Data([0xE6, 0x97]))  // two bytes of a three-byte character
        #expect(!t.atBoundary)
        t.feed(Data([0xA5]))
        #expect(t.atBoundary)
        t.feed(Data("\u{1b}[3".utf8))
        t.feed(Data([0x18]))  // CAN aborts it
        #expect(t.atBoundary)
    }

    @Test func trackerCatchesWatchedOSCs() {
        var t = SequenceTracker()
        t.feed(Data("a\u{1b}]0;title\u{07}\u{1b}]7501;state=wor".utf8))
        #expect(t.caught.isEmpty)
        t.feed(Data("king\u{1b}\\b\u{1b}]133;A\u{07}\u{1b}]7502;x\u{07}\u{1b}]7501;cut\u{1b}[m".utf8))
        #expect(t.takeCaught().map { String(decoding: $0, as: UTF8.self) } == ["7501;state=working", "133;A"])
        #expect(t.caught.isEmpty && t.atBoundary)
        // Longer than a report may be: dropped.
        t.feed(Data(("\u{1b}]7501;" + String(repeating: "a", count: 5000) + "\u{07}").utf8))
        #expect(t.caught.isEmpty)
    }

    /// OSC 7501 from a session's program reaches the app as a hook line; a query is answered on the
    /// session's input, and a new prompt ends what worked.
    @Test func programStatusReachesTheApp() throws {
        let s = try hookServer()
        defer { s.stop() }
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        let id = try spawnShell(app)
        let msg = Data("Deploy to prod?".utf8).base64EncodedString()
        app.send(ServerWire.input(session: id, bytes: Data("printf '\\033]7501;state=blocked:kind=permission:msg=\(msg)\\033\\\\'\n".utf8)))
        #expect(app.until { _ in !app.pushed("hook").isEmpty })
        let line = try #require(app.pushed("hook").first?["line"] as? String)
        let hook = try #require(HookWire.decode(line: Data(line.utf8)))
        #expect(hook.surface == id && hook.event.event == ProgramStatus.event && hook.event.status == "blocked")
        #expect(hook.event.notificationType == "permission" && hook.event.message == "Deploy to prod?")
        app.send(ServerWire.input(session: id, bytes: Data("stty -icanon -echo min 10; printf '\\033]7501;?\\033\\\\'; head -c 10 | od -An -tx1; stty sane\n".utf8)))
        // od spaces its columns differently on macOS and Linux.
        func replied() -> Bool { screen(app, id).split(whereSeparator: \.isWhitespace).joined(separator: " ").contains("1b 5d 37 35 30 31 3b 3f 1b 5c") }
        let deadline = Date().addingTimeInterval(5)
        while !replied(), Date() < deadline { usleep(50_000) }
        #expect(replied())
    }

    /// OSC 7577 from the session's shell, signed with its token, reaches the app; the token is the
    /// session's own.
    @Test func programResumeReachesTheApp() throws {
        let s = try hookServer()
        defer { s.stop() }
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        let id = try spawnShell(app)
        let sum = SessionServer.isDarwin ? "shasum -a 256" : "sha256sum"
        // From a program the shell runs in the foreground (the shell itself may not report).
        let script = NSTemporaryDirectory() + "corral-resume-\(UUID().uuidString).sh"
        try (#"b="pid=$$:time=$(date +%s):argv=$(printf nvim | base64)"; "#
            + #"m=$(printf '%s' "$b:$OSC7577_TOKEN" | \#(sum) | cut -c1-64); printf '\033]7577;%s:mac=%s\033\\' "$b" "$m"; "#
            + #"printf '\033]7577;pid=1:time=1:clear=1:mac=%s\033\\' 0000000000000000000000000000000000000000000000000000000000000000; "#
            // Alive while the server checks it, as a resumable program is.
            + "sleep 1\n").write(toFile: script, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: script) }
        app.send(ServerWire.input(session: id, bytes: Data("sh \(script)\n".utf8)))
        #expect(app.until { _ in !app.pushed("hook").isEmpty })
        let line = try #require(app.pushed("hook").first?["line"] as? String)
        let hook = try #require(HookWire.decode(line: Data(line.utf8)))
        #expect(hook.surface == id && hook.event.event == ProgramResume.event && hook.event.resume?.argv == ["nvim"])
        usleep(200_000)
        #expect(app.pushed("hook").count == 1, "a forged report has no effect")
    }

    /// Claude killed (no SessionEnd): the shell's next prompt ends it here, and an app that was closed meanwhile hears so before
    /// what a new one says. One stopped with Ctrl-Z goes on, whatever became of a run it started itself.
    @Test func aKilledAgentEndsAtTheNextPrompt() throws {
        let s = try hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath), c = try TestClient(path: s.path), id = try spawnShell(c)
        var started: [pid_t] = [], prompts = 0
        defer { started.forEach { kill($0, SIGKILL) } }
        func type(_ line: String) { c.send(ServerWire.input(session: id, bytes: Data((line + "\n").utf8))) }
        /// A program in front that stands in for an agent.
        func start() throws -> pid_t {
            let n = started.count
            type("sh -c 'echo run\(n)-up-$$-; exec sleep 300'")
            // Said by it, not the typed line.
            let end = Date().addingTimeInterval(10)
            var pid: pid_t?
            while pid == nil, Date() < end { pid = screen(c, id).components(separatedBy: "run\(n)-up-").last?.split(separator: "-").first.flatMap { pid_t($0) } }
            started.append(try #require(pid))
            return started[n]
        }
        /// What the shell integration prints before a prompt.
        func prompt() {
            prompts += 1
            type("printf '\\033]133;A\\007'; echo shown-$((\(prompts)+100))")
            let end = Date().addingTimeInterval(10), mark = "shown-\(prompts + 100)"
            while !screen(c, id).contains(mark), Date() < end { usleep(20_000) }
            #expect(screen(c, id).contains(mark))
        }
        func hook(_ event: String, _ conversation: String, _ pid: pid_t) {
            let line = #"{"surface":"\#(id.uuidString)","agent":"claude","event":"\#(event)","pid":\#(pid),"payload":{"session_id":"\#(conversation)","source":"startup"}}"#
            let count = s.sync { s.heldHooks.count }
            #expect(EventClient.send(Data((line + "\n").utf8), to: hooks))
            waitHeld(s, count + 1)
        }
        func now() -> [String?] { s.sync { [s.board.statuses[id]?.agent.rawValue, s.board.statuses[id]?.activity.rawValue, s.board.statuses[id]?.agentSessionId] } }

        let first = try start(), nested = try Process.run(URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", "true"])
        nested.waitUntilExit()
        hook("SessionStart", "one", first)
        hook("UserPromptSubmit", "one", first)
        hook("SessionStart", "nested", nested.processIdentifier)
        c.send(ServerWire.input(session: id, bytes: Data([0x1a])))
        prompt()
        #expect(now() == ["claude", "working", "one"])
        kill(first, SIGKILL)
        usleep(100_000)
        prompt()
        prompt()
        #expect(now().prefix(2) == ["shell", "idle"])
        let second = try start()
        hook("SessionStart", "two", second)
        hook("UserPromptSubmit", "two", second)
        #expect(now() == ["claude", "working", "two"])
        // An app that opens now: it restored the first conversation, and gets what was held.
        var app = LiveStatus()
        (app.agent, app.agentSessionId) = (.claude, "one")
        let events = s.sync { s.heldHooks }.compactMap { HookWire.decode(line: $0)?.event }
        for e in events { StatusReducer.reduce(&app, .hook(e), focused: false) }
        #expect(app.agentSessionId == "two" && app.activity == .working)
        #expect(events.count { $0.event == AgentLaunch.exitEvent } == 1)
    }

    /// `interrupt` types Ctrl-C into the session (Undo Close's held sessions).
    @Test func interruptStopsTheForegroundCommand() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let id = try spawnShell(c)
        c.send(ServerWire.input(session: id, bytes: Data("sh -c 'echo up-$((1+2)); exec sleep 30' && echo after-$((1+1))\n".utf8)))
        // Said by the command, not the shell: one still starting it may take the Ctrl-C itself.
        #expect(c.until { _ in self.screen(c, id).contains("up-3") })
        #expect(c.waitReply(c.request(["t": "interrupt", "session": id.uuidString]))?["t"] as? String == "ok")
        c.send(ServerWire.input(session: id, bytes: Data("echo back-$((2+2))\n".utf8)))
        let deadline = Date().addingTimeInterval(5)
        while !screen(c, id).contains("back-4"), Date() < deadline { usleep(50_000) }
        #expect(screen(c, id).contains("back-4") && !screen(c, id).contains("after-2"))
        #expect(c.waitReply(c.request(["t": "interrupt", "session": UUID().uuidString]))?["t"] as? String == "error")
    }

    static func hookLine(_ session: UUID, _ event: String, payload: String = "{}") -> Data {
        Data(#"{"surface":"\#(session.uuidString)","agent":"claude","event":"\#(event)","payload":\#(payload)}"#.utf8) + Data([0x0A])
    }

    func hookServer(maxHeld: Int? = nil) throws -> SessionServer {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path))
        if let maxHeld { s.maxHeldHooks = maxHeld }
        try s.start()
        return s
    }

    func waitHeld(_ s: SessionServer, _ n: Int) {
        let deadline = Date().addingTimeInterval(5)
        while s.sync({ s.heldHooks.count }) != n, Date() < deadline { usleep(20_000) }
    }

    /// Hooks of its sessions wait in the server while no app listens, then reach the app that
    /// subscribes (marked held), and after that flow straight through. Lines that aren't hooks, and
    /// hooks of sessions it doesn't run (a closed one's process still ending), are dropped.
    @Test func hooksWaitForAnApp() throws {
        let s = try hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try spawnShell(c)
        #expect(EventClient.send(Self.hookLine(id, "UserPromptSubmit") + Data("not a hook\n".utf8), to: hooks))
        #expect(EventClient.send(Self.hookLine(UUID(), "SessionEnd"), to: hooks))
        #expect(EventClient.send(Self.hookLine(id, "Stop"), to: hooks))
        waitHeld(s, 2)
        #expect(s.sync { s.heldHooks.count } == 2)
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        #expect(app.until { _ in app.pushed("hook").count == 2 })
        #expect(app.pushed("hook").compactMap { $0["line"] as? String }.map { $0.contains("Stop") } == [false, true])
        #expect(app.pushed("hook").allSatisfy { $0["held"] as? Bool == true })
        #expect(s.sync { s.heldHooks.isEmpty })
        #expect(EventClient.send(Self.hookLine(id, "Notification"), to: hooks))
        #expect(app.until { _ in app.pushed("hook").count == 3 })
        #expect(app.pushed("hook").last?["held"] == nil)
        // Unsubscribed (the app quitting): held again.
        #expect(app.waitReply(app.request(["t": "unsubscribe"]))?["t"] as? String == "unsubscribed")
        #expect(EventClient.send(Self.hookLine(id, "Stop"), to: hooks))
        waitHeld(s, 1)
        #expect(s.sync { s.heldHooks.count } == 1 && app.pushed("hook").count == 3)
    }

    /// Claude killed (no SessionEnd) and started again at the prompt: the phone follows the new one. What `claude -p` runs
    /// below either says changes nothing, also as the first word after the end.
    @Test(arguments: [false, true]) func aNewAgentAfterAKilledOneTakesOver(inTmux: Bool) throws {
        let s = try hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath), c = try TestClient(path: s.path), id = try spawnShell(c)
        let root = NSTemporaryDirectory() + "cn-\(UUID().uuidString)", dir = root + "/claude/versions"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.copyItem(atPath: "/bin/bash", toPath: dir + "/agent")
        #if canImport(Darwin)
        // macOS runs no copy of its own programs with their signature.
        let sign = try Process.run(URL(fileURLWithPath: "/usr/bin/codesign"), arguments: ["-f", "-s", "-", dir + "/agent"])
        sign.waitUntilExit()
        #endif
        // Stands in for tmux's server, which has let go of the shell it was started from.
        try FileManager.default.copyItem(atPath: dir + "/agent", toPath: dir + "/tmux")
        // Says its pid in a file, runs the nested one, then waits (on a pipe of its own: no child left behind).
        try """
        cd '\(dir)'; echo $$ > $1.new; mv $1.new $1
        [ -z "$2" ] || ./agent run $2 &
        mkfifo $1.wait; read x <> $1.wait
        """.write(toFile: dir + "/run", atomically: true, encoding: .utf8)
        var started: [pid_t] = []
        defer { started.forEach { kill($0, SIGKILL) } }
        /// An agent in the session's terminal, and one it runs itself.
        func start(_ name: String) throws -> (own: pid_t, nested: pid_t) {
            let agent = "'\(dir)/agent' '\(dir)/run' \(name) \(name)-nested"
            c.send(ServerWire.input(session: id, bytes: Data((inTmux ? "( '\(dir)/tmux' -c \"\(agent); true\" & )\n" : agent + "\n").utf8)))
            func pid(_ name: String) throws -> pid_t {
                let end = Date().addingTimeInterval(10)
                while !FileManager.default.fileExists(atPath: dir + "/" + name), Date() < end { usleep(20_000) }
                let pid = try #require(pid_t(String(contentsOfFile: dir + "/" + name, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
                started.append(pid)
                return pid
            }
            return (try pid(name), try pid(name + "-nested"))
        }
        func hook(_ event: String, _ conversation: String, _ pid: pid_t) {
            let line = #"{"surface":"\#(id.uuidString)","agent":"claude","event":"\#(event)","pid":\#(pid),"payload":"#
                + #"{"session_id":"\#(conversation)","source":"startup","transcript_path":"/t/\#(conversation).jsonl"}}"# + "\n"
            let count = s.sync { s.heldHooks.count }
            #expect(EventClient.send(Data(line.utf8), to: hooks))
            waitHeld(s, count + 1)
        }
        func now() -> [String?] { s.sync { [s.board.statuses[id]?.agentSessionId, s.board.statuses[id]?.activity.rawValue, s.board.transcripts[id]] } }
        let first = try start("first")
        hook("SessionStart", "one", first.own)
        hook("UserPromptSubmit", "one", first.own)
        hook("SessionStart", "nested", first.nested)
        #expect(now() == ["one", "working", "/t/one.jsonl"])
        kill(first.own, SIGKILL)
        let second = try start("second")
        for pid in [first.nested, second.nested] { hook("SessionStart", "nested", pid) }
        #expect(now() == ["one", "working", "/t/one.jsonl"])
        hook("SessionStart", "two", second.own)
        #expect(now() == ["two", "idle", "/t/two.jsonl"])
        hook("UserPromptSubmit", "two", second.own)
        hook("Stop", "nested", second.nested)
        #expect(now() == ["two", "working", "/t/two.jsonl"])
    }

    /// The held hooks keep the newest `maxHeldHooks` bytes; hooks an app never got (it stopped reading
    /// and went) are held again, in front.
    @Test func heldHooksAreBoundedAndNotLost() throws {
        let s = try hookServer(maxHeld: 1 << 10)
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try spawnShell(c)
        for i in 0..<40 { EventClient.send(Self.hookLine(id, "E\(i)"), to: hooks) }
        let deadline = Date().addingTimeInterval(5)
        while s.sync({ s.heldHooks.last.map { String(decoding: $0, as: UTF8.self).contains("E39") } != true }), Date() < deadline {
            usleep(20_000)
        }
        let kept = s.sync { s.heldHooks }
        #expect(kept.reduce(0) { $0 + $1.count } <= 1 << 10 && kept.count < 40)
        #expect(String(decoding: kept.last ?? Data(), as: UTF8.self).contains("E39"))

        let big = "{\"message\":\"" + String(repeating: "x", count: 60_000) + "\"}"
        let s2 = try hookServer()
        defer { s2.stop() }
        let c2 = try TestClient(path: s2.path)
        let id2 = try spawnShell(c2)
        var stalled: TestClient? = try TestClient(path: s2.path)
        _ = stalled!.waitReply(stalled!.request(["t": "subscribe"]))
        for i in 0..<20 { EventClient.send(Self.hookLine(id2, "Big\(i)", payload: big), to: try #require(s2.hookPath)) }
        usleep(500_000)
        stalled = nil  // never read most of them, and goes
        let deadline2 = Date().addingTimeInterval(5)
        // All of them, also those still on their way when it went (slow under emulation).
        while s2.sync({ s2.heldHooks.last.map { String(decoding: $0, as: UTF8.self).contains("Big19") } != true }), Date() < deadline2 {
            usleep(20_000)
        }
        let requeued = s2.sync { s2.heldHooks.map { String(decoding: $0, as: UTF8.self) } }
        #expect(!requeued.isEmpty && requeued.last?.contains("Big19") == true)
    }

    /// The app hears which session a `corral` runs in from the server, whatever the command names; from outside
    /// them all, what it names.
    @Test func aRequestNamesTheSessionItComesFrom() throws {
        let binary = try #require(ServerBinary.path)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("caller-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let corral = dir.appendingPathComponent("corral").path
        try FileManager.default.createSymbolicLink(atPath: corral, withDestinationPath: binary.path)
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock", control = ServerWire.controlPath(forSocket: path)
        let s = SessionServer(path: path, controlPath: control)
        try s.start()
        defer { s.stop() }
        let app = try TestClient(path: path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        func caller(after count: Int) -> UUID? {
            #expect(app.until(timeout: 20) { _ in app.pushed("control").count > count })
            let m = app.pushed("control").last
            if let n = m?["control"] as? Int { app.send(ServerWire.json(["t": "controlReply", "control": n, "reply": ["ok": true, "sessions": []]])) }
            return ((m?["request"] as? [String: Any])?["caller"] as? String).flatMap(UUID.init(uuidString:))
        }
        let other = UUID()
        for (i, env) in [["CORRAL_SESSION": other.uuidString], [:]].enumerated() {
            let answer = app.waitReply(app.request(["t": "spawn", "path": "/bin/sh", "args": ["-c", "\(shellQuote(corral)) list; sleep 30"], "cwd": "/",
                                                    "env": env.merging(["PATH": "/usr/bin:/bin", "CORRAL_CONTROL": control]) { $1 }]))
            let session = (answer?["session"] as? String).flatMap(UUID.init(uuidString:))
            #expect(session != nil && caller(after: i) == session)
        }
        DispatchQueue.global().async { _ = ControlClient.request(["cmd": "list", "caller": other.uuidString], path: control, timeout: 5) }
        #expect(caller(after: 2) == other)
    }

    /// `corral` here goes to the subscribed app and its answers back (several for events); a client
    /// that leaves is reported to the app, an app that leaves ends what it had; no app: says so.
    @Test func corralRequestsReachTheApp() throws {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let control = ServerWire.controlPath(forSocket: path)
        let s = SessionServer(path: path, controlPath: control)
        try s.start()
        defer { s.stop() }
        func ask(_ request: [String: Any], timeout: TimeInterval = 5) -> [String: Any]? {
            if case .success(let answer) = ControlClient.request(request, path: control, timeout: timeout) { return answer }
            return nil
        }
        #expect((ask(["cmd": "list"])?["error"] as? String)?.hasPrefix("Corral isn't connected to this machine") == true)

        var app: TestClient! = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        let answered = Locked<[String: Any]?>(nil)
        DispatchQueue.global().async { let a = ask(["cmd": "list", "caller": "x"]); answered.withLock { $0 = a } }
        #expect(app.until { _ in app.pushed("control").count == 1 })
        let first = try #require(app.pushed("control").first)
        #expect((first["request"] as? [String: Any])?["cmd"] as? String == "list")
        let n = try #require(first["control"] as? Int)
        app.send(ServerWire.json(["t": "controlReply", "control": n, "reply": ["ok": true, "sessions": []]]))
        let deadline = Date().addingTimeInterval(5)
        while answered.withLock({ $0 }) == nil, Date() < deadline { usleep(20_000) }
        #expect(answered.withLock { $0 }?["ok"] as? Bool == true)

        // Events: several lines, then the client goes and the app hears of it.
        let lines = Locked<[[String: Any]]>([])
        DispatchQueue.global().async {
            _ = ControlClient.stream(["cmd": "events"], path: control) { line in
                lines.withLock { $0.append(line); return $0.count < 2 }
            }
        }
        #expect(app.until { _ in app.pushed("control").count == 2 })
        let events = try #require(app.pushed("control").last?["control"] as? Int)
        app.send(ServerWire.json(["t": "controlReply", "control": events, "reply": ["ok": true], "more": true]))
        app.send(ServerWire.json(["t": "controlReply", "control": events, "reply": ["event": "done"], "more": true]))
        #expect(app.until { _ in app.pushed("control-gone").first?["control"] as? Int == events })
        #expect(lines.withLock { $0.count } == 2 && s.sync { s.pendingControls } == 0)

        // The app goes: what it had ends.
        let ended = Locked<[String: Any]?>(nil)
        DispatchQueue.global().async { let a = ask(["cmd": "wait"], timeout: 10); ended.withLock { $0 = a } }
        #expect(app.until { _ in app.pushed("control").count == 3 })
        app = nil
        let deadline2 = Date().addingTimeInterval(5)
        while ended.withLock({ $0 }) == nil, Date() < deadline2 { usleep(20_000) }
        #expect(ended.withLock { $0 }?["error"] as? String == "Corral disconnected from this machine.")
    }

    /// The app's subscription doesn't keep an empty server: it quits, the app reconnects to the next.
    @Test func aSubscribedAppDoesntKeepTheServer() throws {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path))
        s.idleExit = 0.3
        var quit = false
        s.onExit = { quit = true }
        try s.start()
        defer { s.stop() }
        let app = try TestClient(path: s.path)
        _ = app.waitReply(app.request(["t": "subscribe"]))
        let deadline = Date().addingTimeInterval(3)
        while !s.sync({ quit }), Date() < deadline { usleep(50_000) }
        #expect(s.sync { quit })
        #expect(!FileManager.default.fileExists(atPath: path) && !FileManager.default.fileExists(atPath: ServerWire.hookPath(forSocket: path)))
    }

    /// A Mac connected from elsewhere does, for as long as it is: it would start the next one at once, every minute.
    @Test func aConnectedMacKeepsAnEmptyServer() throws {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path)
        s.idleExit = 1.5
        var quit = false
        s.onExit = { quit = true }
        try s.start()
        defer { s.stop() }
        var mac: TestClient? = try TestClient(path: s.path)
        _ = mac.map { $0.waitReply($0.request(["t": "subscribe", "stays": true])) }
        usleep(2_500_000)
        #expect(!s.sync { quit })
        mac = nil
        let deadline = Date().addingTimeInterval(6)
        while !s.sync({ quit }), Date() < deadline { usleep(50_000) }
        #expect(s.sync { quit })
    }

    /// Settings › Restart: quit ends every session and the server, its sockets first.
    /// Input for a program that never reads stays bounded.
    @Test func unreadInputIsCapped() throws {
        let queue = DispatchQueue(label: "test.input")
        // Raw: a canonical tty discards a line too long instead of backing up.
        let s = try Session(id: UUID(), path: "/bin/sh", args: ["-c", "stty raw -echo; echo ready; sleep 30"],
                            env: ["PATH": "/usr/bin:/bin"], cwd: "/tmp", cols: 80, rows: 24, queue: queue)
        queue.sync { s.start() }
        defer { queue.sync { s.terminate() } }
        // "ready" printed: stty ran (it may come before any handler could be set).
        let deadline = Date().addingTimeInterval(5)
        while queue.sync(execute: { s.seq < 5 }), Date() < deadline { usleep(10_000) }
        let chunk = Data(repeating: 0x61, count: 1 << 20)
        queue.sync { for _ in 0..<8 { s.input(chunk) } }
        let held = queue.sync { s.pendingInputBytes }
        #expect(held > 0 && held <= Session.maxPendingInput)
        // Dropping goes on until what waits got through: no paste with a hole in the middle.
        queue.sync { s.input(Data("x".utf8)) }
        #expect(queue.sync { s.pendingInputBytes } == held)
        // Ctrl-C drops the rest of the paste and goes through.
        queue.sync { s.input(Data([0x03])) }
        #expect(queue.sync { s.pendingInputBytes } <= 1)
    }

    @Test func quitEndsTheServer() throws {
        let s = try server()
        var quit = false
        s.onExit = { quit = true }
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        _ = try spawnShell(c)
        let hello = try #require(c.waitReply(c.request(["t": "hello"])))
        #expect((hello["memory"] as? Double ?? 0) > 0 && hello["sessions"] as? Int == 1)
        #expect(c.waitReply(c.request(["t": "quit"]))?["t"] as? String == "quitting")
        let deadline = Date().addingTimeInterval(6)
        while !s.sync({ quit }), Date() < deadline { usleep(20_000) }
        #expect(s.sync { quit && s.sessions.isEmpty })
        #expect(!FileManager.default.fileExists(atPath: s.path))
    }

    /// The app's side: `ServerSubscription` knows its server's run, delivers held and live hooks on
    /// the main queue, and unsubscribing hands over everything sent before it, inline.
    @Test @MainActor func theAppsSubscriptionGetsHooks() async throws {
        let s = try hookServer()
        defer { s.stop() }
        let hooks = try #require(s.hookPath)
        let c = try TestClient(path: s.path)
        let id = try spawnShell(c)
        #expect(EventClient.send(Self.hookLine(id, "Stop"), to: hooks))
        try await Task.sleep(for: .milliseconds(200))
        var got: [String] = []
        var held: [Bool] = []
        let sub = try #require(ServerSubscription(path: s.path) { got.append($0.event.event); held.append($1) })
        #expect(sub.instance == s.instance)
        #expect(EventClient.send(Self.hookLine(id, "UserPromptSubmit"), to: hooks))
        for _ in 0..<100 where got.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(got == ["Stop", "UserPromptSubmit"] && held == [true, false] && sub.isOpen)
        // Quitting: a hook still on its way is handled by unsubscribe itself; later ones wait.
        #expect(EventClient.send(Self.hookLine(id, "Notification"), to: hooks))
        try await Task.sleep(for: .milliseconds(100))
        sub.unsubscribe()
        #expect(got.last == "Notification" && !sub.isOpen)
        #expect(EventClient.send(Self.hookLine(id, "Stop"), to: hooks))
        waitHeld(s, 1)
        #expect(s.sync { s.heldHooks.count } == 1)
        // A server that goes: the subscription says so.
        var closed = false
        let next = try #require(ServerSubscription(path: s.path) { _, _ in })
        next.onClose = { closed = true }
        s.stop()
        for _ in 0..<100 where !closed { try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed && !next.isOpen)
        #expect(ServerSubscription(path: s.path) { _, _ in } == nil)
    }

    /// Nothing left: the server goes after its idle time; something left: it stays.
    @Test func anIdleServerQuits() throws {
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path)
        s.idleExit = 0.3
        var quit = false
        s.onExit = { quit = true }
        try s.start()
        defer { s.stop() }
        let deadline = Date().addingTimeInterval(3)
        while !s.sync({ quit }), Date() < deadline { usleep(50_000) }
        #expect(s.sync { quit })
    }
}

/// Agent commands count where they are executable, on PATH or in the installers' folders; nothing else does.
@Test func agentCommandsFound() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ac-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let bin = dir.appendingPathComponent("bin"), local = dir.appendingPathComponent(".local/bin")
    for d in [bin, local, dir.appendingPathComponent(".claude")] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
    for (d, name, mode) in [(bin, "pi", 0o755), (local, "opencode", 0o755), (bin, "claude", 0o644)] {
        FileManager.default.createFile(atPath: d.appendingPathComponent(name).path, contents: Data(), attributes: [.posixPermissions: mode])
    }
    // System folders (/usr/local/bin, Homebrew) may add others on the machine running this.
    let system = Set(AgentCommands.present(home: "/nonexistent", path: nil))
    #expect(Set(AgentCommands.present(home: dir.path, path: bin.path)) == system.union(["opencode", "pi"]))
    #expect(Set(AgentCommands.present(home: dir.path, path: nil)) == system.union(["opencode"]))
    // nvm's folders count without being on PATH.
    let nvm = dir.appendingPathComponent(".nvm/versions/node/v22.1.0/bin")
    try FileManager.default.createDirectory(at: nvm, withIntermediateDirectories: true)
    FileManager.default.createFile(atPath: nvm.appendingPathComponent("claude").path, contents: Data(), attributes: [.posixPermissions: 0o755])
    #expect(Set(AgentCommands.present(home: dir.path, path: nil)) == system.union(["opencode", "claude"]))
}
