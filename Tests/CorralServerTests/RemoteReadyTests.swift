import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// What a client on another machine needs from the server: sessions it sets up itself, process facts,
/// directories, and the stdio bridge SSH runs.
@Suite(.serialized)
struct RemoteReadyTests {
    /// Ghostty's resources as built (shell integration, terminfo next to it).
    static let resources: String? = {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = root.appendingPathComponent("vendor/ghostty-out/share/ghostty").path
        return FileManager.default.fileExists(atPath: dir + "/shell-integration/zsh") ? dir : nil
    }()

    func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("crr-\(UInt32.random(in: 0...UInt32.max))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A server whose sessions start from a clean environment and an empty home (no rc files of this Mac).
    func server(home: URL, shell: String = "/bin/zsh") throws -> SessionServer {
        let path = NSTemporaryDirectory() + "crr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path, hookPath: ServerWire.hookPath(forSocket: path))
        s.resources = Self.resources
        s.hookBinary = "/opt/corral/bin/corral-hook"
        s.loginShell = shell
        s.home = home.path
        s.locale = "en_US.UTF-8"
        s.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin", "SSH_TTY": "/dev/ttys099",
                         "GHOSTTY_RESOURCES_DIR": "/stale", "CORRAL_SOCKET": "/stale.sock"]
        try s.start()
        return s
    }

    func spawned(_ c: TestClient, _ id: Int) throws -> UUID {
        let answer = try #require(c.waitReply(id))
        return try #require((answer["session"] as? String).flatMap(UUID.init(uuidString:)), "\(answer)")
    }

    func screen(_ c: TestClient, _ session: UUID) -> String {
        (c.waitReply(c.request(["t": "text", "session": session.uuidString]))?["text"] as? String) ?? ""
    }

    @Test func helloDescribesTheMachine() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let hello = try #require(c.waitReply(c.request(["t": "hello", "version": ServerWire.version])))
        #expect(hello["os"] as? String == SessionServer.os && hello["home"] as? String == home.path)
        #expect(hello["shell"] as? String == "/bin/zsh")
        var features: Set = ["codex", "terminal", "watch", "ls", "transcripts", "control", "skills", "observe", "phones", "viewport", "ping", "media", "machines", "app", "conversation", "pi-confirm", "phone-anywhere", "bot-home", BotWire.feature, RemoteIO.feature, AttachedFile.feature, PushOrder.feature, BotAuthor.feature, BotFiles.feature, BotCopy.feature, BotReader.feature, AttachedFile.chatFeature, Autostart.feature]
        #if canImport(ImageIO)
        features.insert("media-thumb")
        #endif
        #expect(Set(hello["features"] as? [String] ?? []) == features)
    }

    /// The server's own environment minus what isn't true for a session, Ghostty's variables, its hook
    /// socket and binary, and what the client adds.
    @Test(.enabled(if: resources != nil)) func aSessionItSetsUpGetsTheTerminalEnvironment() throws {
        let resources = try #require(Self.resources)
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawned(c, c.request([
            "t": "spawn", "terminal": ["features": "cursor,title", "version": "1.4.0"], "command": "/bin/sh -c 'env; echo END-$((6*7)); sleep 5'",
            "env": ["CORRAL_SESSION": "abc"], "cwd": "~", "cols": 200, "rows": 50]))
        c.request(["t": "attach", "session": session.uuidString])
        var text = ""
        #expect(c.until { _ in text = self.screen(c, session); return text.contains("END-42") })
        let lines = Set(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) })
        for expected in ["TERM=xterm-ghostty", "COLORTERM=truecolor", "TERM_PROGRAM=ghostty", "TERM_PROGRAM_VERSION=1.4.0",
                         "GHOSTTY_RESOURCES_DIR=\(resources)",
                         "TERMINFO=\((resources as NSString).deletingLastPathComponent)/terminfo",
                         "ZDOTDIR=\(resources)/shell-integration/zsh", "GHOSTTY_SHELL_FEATURES=cursor,title",
                         "CORRAL_SOCKET=\(try #require(s.hookPath))", "CORRAL_HOOK=/opt/corral/bin/corral-hook",
                         "CORRAL_SESSION=abc", "CORRAL_SURFACE_ID=\(session.uuidString)", "LANG=en_US.UTF-8",
                         "PWD=\(home.path)", "HOME=\(home.path)"] {
            #expect(lines.contains(expected), "\(expected)")
        }
        #expect(!lines.contains { $0.hasPrefix("SSH_TTY=") || $0 == "GHOSTTY_RESOURCES_DIR=/stale" })
    }

    /// No command: the login shell, with Ghostty's integration (prompt marks) and its terminfo found
    /// through TERMINFO, as on a host that never had Ghostty.
    @Test(.enabled(if: resources != nil)) func theLoginShellRunsWithGhosttysIntegration() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawned(c, c.request(["t": "spawn", "terminal": [:] as [String: Any], "cwd": home.path,
                                                "cols": 100, "rows": 30]))
        c.request(["t": "attach", "session": session.uuidString])
        #expect(c.until(timeout: 10) { _ in c.output(session).contains("\u{1b}]133;A") }, "prompt mark")
        c.send(ServerWire.input(session: session, bytes: Data("infocmp -x xterm-ghostty >/dev/null && echo TI-$((40+2))\r".utf8)))
        #expect(c.until(timeout: 10) { _ in self.screen(c, session).contains("TI-42") })
        let fg = c.waitReply(c.request(["t": "foreground", "session": session.uuidString]))
        #expect(fg?["agent"] as? String == "shell")
        // Ended here, not by the hangup: zsh would write its history into the home being removed.
        c.send(ServerWire.input(session: session, bytes: Data("exit\r".utf8)))
        #expect(c.until { _ in !c.pushed("exited").isEmpty })
    }

    @Test func foregroundNamesTheAgent() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        // Named like the agent; a copy of a system binary gets killed for its signature.
        let claude = home.appendingPathComponent("claude")
        try Data("#include <unistd.h>\nint main(void) { sleep(5); return 0; }\n".utf8).write(to: home.appendingPathComponent("claude.c"))
        let cc = Process()
        cc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        cc.arguments = [SessionServer.isDarwin ? "cc" : "clang", home.appendingPathComponent("claude.c").path, "-o", claude.path]
        try cc.run()
        cc.waitUntilExit()
        try #require(cc.terminationStatus == 0)
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawned(c, c.request(["t": "spawn", "terminal": [:] as [String: Any],
                                                "command": "\(claude.path) 5", "cols": 80, "rows": 24]))
        var reply: [String: Any] = [:]
        #expect(c.until { _ in
            reply = c.waitReply(c.request(["t": "foreground", "session": session.uuidString, "background": true])) ?? [:]
            return reply["agent"] as? String == "claude"
        })
        #expect((reply["pid"] as? Int ?? 0) > 0 && reply["background"] as? [Int] == [])
    }

    /// Its hooks name the session, so they reach a subscribed app; the client didn't pick the id.
    @Test func hooksOfASessionItSetsUpArrive() throws {
        let hook = try #require(ServerBinary.named("corral-hook"))
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        s.hookBinary = hook.path
        defer { s.stop() }
        let app = try TestClient(path: s.path)
        #expect(app.waitReply(app.request(["t": "subscribe"]))?["t"] as? String == "subscribed")
        let c = try TestClient(path: s.path)
        let session = try spawned(c, c.request(["t": "spawn", "terminal": [:] as [String: Any],
                                                "command": "echo '{}' | \"$CORRAL_HOOK\" claude Stop; sleep 5",
                                                "cols": 80, "rows": 24]))
        #expect(app.until { _ in !app.pushed("hook").isEmpty })
        let line = try #require(app.pushed("hook").first?["line"] as? String)
        #expect(HookWire.decode(line: Data(line.utf8))?.surface == session)
    }

    /// A pid out of range is skipped, not a crash taking every session with the server.
    @Test func watchSkipsPidsOutOfRange() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        #expect(c.waitReply(c.request(["t": "watch", "pids": [4_294_967_296, -1, 0]]))?["t"] as? String == "watching")
        #expect(c.waitReply(c.request(["t": "hello", "version": ServerWire.version]))?["t"] as? String == "hello")
        #expect(c.pushed("gone").isEmpty)
    }

    @Test func watchedProcessesReportTheirEnd() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["0.3"]
        try sleeper.run()
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try ended.run()
        ended.waitUntilExit()
        let id = c.request(["t": "watch", "pids": [Int(sleeper.processIdentifier), Int(ended.processIdentifier)]])
        #expect(c.waitReply(id)?["t"] as? String == "watching")
        #expect(c.until { _ in c.pushed("gone").count == 2 })
        #expect(Set(c.pushed("gone").compactMap { $0["pid"] as? Int })
                == [Int(sleeper.processIdentifier), Int(ended.processIdentifier)])
    }

    @Test func lsListsDirectoriesOnly() throws {
        let home = try tempDir()
        defer { try? FileManager.default.removeItem(at: home) }
        let fm = FileManager.default
        for d in ["b", "A", "c 2", ".hidden"] { try fm.createDirectory(at: home.appendingPathComponent("src/\(d)"), withIntermediateDirectories: true) }
        try Data().write(to: home.appendingPathComponent("src/file.txt"))
        let s = try server(home: home)
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let ls = c.waitReply(c.request(["t": "ls", "path": "~/src/"]))
        #expect(ls?["path"] as? String == home.path + "/src" && ls?["home"] as? String == home.path)
        #expect(ls?["truncated"] as? Bool == false)
        #expect(c.waitReply(c.request(["t": "ls", "path": "src"]))?["dirs"] as? [String] == ["A", "b", "c 2"])
        #expect(ls?["dirs"] as? [String] == ["A", "b", "c 2"])
        #expect(c.waitReply(c.request(["t": "ls", "path": "~/src", "hidden": true]))?["dirs"] as? [String] == [".hidden", "A", "b", "c 2"])
        #expect(c.waitReply(c.request(["t": "ls", "path": "~/missing"]))?["t"] as? String == "error")
    }

    /// What SSH runs on the server's machine: no server there yet, so the bridge starts one, then carries
    /// frames both ways; the client leaving ends the bridge, not the server.
    @Test func theStdioBridgeStartsAServerAndCarriesFrames() throws {
        let binary = try #require(ServerBinary.path)
        let socket = NSTemporaryDirectory() + "crr-\(UInt32.random(in: 0...UInt32.max)).sock"
        let bridge = Process()
        bridge.executableURL = binary
        bridge.arguments = ["stdio", "--socket", socket]
        let input = Pipe(), output = Pipe()
        bridge.standardInput = input
        bridge.standardOutput = output
        try bridge.run()
        var serverPid: pid_t = 0
        defer {
            if bridge.isRunning { bridge.terminate() }
            if serverPid > 0 { kill(serverPid, SIGKILL) }
        }
        var decoder = ServerWire.Decoder()
        var frames: [ServerWire.Frame] = []
        var sawMarker = false, pending = Data()
        func send(_ m: [String: Any]) { input.fileHandleForWriting.write(ServerWire.json(m)) }
        func read(until done: ([ServerWire.Frame]) -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while !done(frames), Date() < deadline {
                // Never block past the deadline on a bridge that says nothing.
                var p = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 200) > 0 else { continue }
                var data = output.fileHandleForReading.availableData
                if data.isEmpty { break }
                if !sawMarker {
                    pending += data
                    guard let r = pending.range(of: ServerWire.stdioMarker) else { continue }
                    sawMarker = true
                    data = pending[r.upperBound...]
                }
                frames += (try? decoder.feed(Data(data))) ?? []
            }
            return done(frames)
        }
        func json(_ t: String) -> [String: Any]? {
            frames.lazy.filter { $0.kind == .json }.compactMap { ServerWire.parseJSON($0.payload) }.first { $0["t"] as? String == t }
        }
        send(["t": "hello", "id": 1, "version": ServerWire.version])
        #expect(read { _ in json("hello") != nil })
        serverPid = pid_t(json("hello")?["pid"] as? Int ?? 0)
        #expect(serverPid > 0 && serverPid != bridge.processIdentifier)
        let session = UUID()
        send(["t": "spawn", "id": 2, "session": session.uuidString, "path": "/bin/sh", "args": ["-c", "echo via-$((6*7)); sleep 5"],
              "env": ["PATH": "/usr/bin:/bin"], "cols": 80, "rows": 24])
        send(["t": "attach", "id": 3, "session": session.uuidString])
        #expect(read { frames in
            String(decoding: frames.compactMap { $0.kind == .output ? ServerWire.parseOutput($0.payload)?.bytes : nil }
                .reduce(Data(), +), as: UTF8.self).contains("via-42")
        })
        try input.fileHandleForWriting.close()
        bridge.waitUntilExit()
        #expect(bridge.terminationStatus == 0)
        // The server stays for the next connection.
        #expect(UnixSocket.answers(socket))
        // An iPhone's forced command: restricted before its first byte.
        let watcher = Process()
        watcher.executableURL = binary
        watcher.arguments = ["stdio", "--approve-only", "--socket", socket]
        let wIn = Pipe(), wOut = Pipe()
        watcher.standardInput = wIn
        watcher.standardOutput = wOut
        try watcher.run()
        defer { if watcher.isRunning { watcher.terminate() } }
        wIn.fileHandleForWriting.write(ServerWire.json(["t": "spawn", "id": 9, "path": "/bin/sh", "cols": 80, "rows": 24]))
        wIn.fileHandleForWriting.write(ServerWire.json(["t": "list", "id": 10]))
        var got = Data(), wDecoder = ServerWire.Decoder(), wFrames: [ServerWire.Frame] = []
        let wDeadline = Date().addingTimeInterval(10)
        func wReply(_ n: Int) -> [String: Any]? {
            wFrames.compactMap { ServerWire.parseJSON($0.payload) }.first { $0["id"] as? Int == n }
        }
        while wReply(10) == nil, Date() < wDeadline {
            var p = pollfd(fd: wOut.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, 200) > 0 else { continue }
            let data = wOut.fileHandleForReading.availableData
            if data.isEmpty { break }
            got += data
            if let r = got.range(of: ServerWire.stdioMarker) {
                wFrames += (try? wDecoder.feed(Data(got[r.upperBound...]))) ?? []
                got = Data(ServerWire.stdioMarker)
            }
        }
        #expect(wReply(9)?["t"] as? String == "error")
        #expect(wReply(10)?["t"] as? String == "list")
        #expect(ServerClient.request(["t": "quit"], path: socket)?["t"] as? String == "quitting")
        // Its sockets go first in the shutdown; killed before that, they'd stay behind.
        let hooks = ServerWire.hookPath(forSocket: socket), deadline = Date().addingTimeInterval(3)
        while FileManager.default.fileExists(atPath: hooks), Date() < deadline { usleep(20_000) }
        #expect(!FileManager.default.fileExists(atPath: hooks))
    }
}
