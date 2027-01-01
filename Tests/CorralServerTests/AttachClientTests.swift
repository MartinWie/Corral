import CorralCore
import CorralNative
@testable import CorralServer
import Foundation
import Testing

/// The built `corral-server`, as the app's terminal pane will run it.
enum ServerBinary {
    static var path: URL? { named("corral-server") }

    /// The newest build of a product (scripts/test.sh builds corral-server and corral-hook first).
    static func named(_ name: String) -> URL? {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // Next to the test runner first: a build with its own --scratch-path (the Linux one).
        let beside = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: beside.path) { return beside }
        return ["out/Products/Debug", "out/Products/Release", "debug", "release"]
            .map { root.appendingPathComponent(".build/\($0)/\(name)") }
            .filter { FileManager.default.isExecutableFile(atPath: $0.path) }
            .max { (mtime($0) ?? .distantPast) < (mtime($1) ?? .distantPast) }
    }

    static func mtime(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }
}

/// A pane: the attach client on its own PTY, read and typed into like Ghostty would.
final class Pane {
    let master: Int32
    let pid: pid_t
    private(set) var output = Data()

    init(binary: URL, socket: String, session: UUID, cols: UInt16, rows: UInt16, more: [String] = [], env: [String] = []) throws {
        let args = [binary.path, "attach", "--socket", socket, "--session", session.uuidString] + more
        let argv = args.map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = (["PATH=/usr/bin:/bin"] + env).map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var m: Int32 = -1, p: pid_t = 0
        guard corral_pty_spawn(binary.path, argv, envp, "/", cols, rows, &m, &p) == 0 else { throw POSIXError(.EIO) }
        master = m
        pid = p
        _ = fcntl(m, F_SETFL, fcntl(m, F_GETFL) | O_NONBLOCK)
    }

    deinit {
        kill(pid, SIGKILL)
        var s: Int32 = 0
        waitpid(pid, &s, 0)
        close(master)
    }

    var text: String { String(decoding: output, as: UTF8.self) }

    func type(_ s: String) { _ = s.utf8CString.withUnsafeBufferPointer { write(master, $0.baseAddress, $0.count - 1) } }

    func resize(cols: UInt16, rows: UInt16) {
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, .init(TIOCSWINSZ), &ws)
    }

    @discardableResult
    func until(timeout: TimeInterval = 5, _ condition: (String) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !condition(text), Date() < deadline {
            let n = read(master, &buffer, buffer.count)
            if n > 0 { output.append(contentsOf: buffer[0..<n]) } else { usleep(20_000) }
        }
        return condition(text)
    }

    /// The attach client's exit status once it ends, nil while it runs.
    func exitStatus(within timeout: TimeInterval = 5) -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        var s: Int32 = 0
        while Date() < deadline {
            if waitpid(pid, &s, WNOHANG) == pid { return (s >> 8) & 0xFF }
            usleep(20_000)
        }
        return nil
    }
}

@Suite(.serialized)
struct AttachClientTests {
    /// A pane attached to a server-owned shell shows what it printed before (snapshot), types into it,
    /// follows the pane's size, and closing the pane leaves the session running.
    @Test func aPaneAttachesTypesResizesAndDetaches() throws {
        let binary = try #require(ServerBinary.path, "build corral-server first (scripts/test.sh does)")
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let server = SessionServer(path: path)
        try server.start()
        defer { server.stop() }
        let c = try TestClient(path: path)
        let spawned = try #require(c.waitReply(c.request(["t": "spawn", "path": "/bin/sh", "args": ["-i"],
            "env": ["PS1": "$ ", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"], "cwd": "/", "cols": 80, "rows": 24])))
        let session = try #require((spawned["session"] as? String).flatMap(UUID.init(uuidString:)))
        c.send(ServerWire.input(session: session, bytes: Data("echo before-$((6*7))\n".utf8)))
        #expect(c.until { _ in (c.waitReply(c.request(["t": "text", "session": session.uuidString]))?["text"] as? String ?? "").contains("before-42") })

        var pane: Pane? = try Pane(binary: binary, socket: path, session: session, cols: 100, rows: 30)
        #expect(pane!.until { $0.contains("before-42") })
        pane!.type("echo via-pane-$((2+3))\r")
        #expect(pane!.until { $0.contains("via-pane-5") })
        pane!.type("stty size\r")
        #expect(pane!.until { $0.contains("30 100") })
        pane!.resize(cols: 120, rows: 40)
        #expect(c.until { _ in
            let list = c.waitReply(c.request(["t": "list"]))?["sessions"] as? [[String: Any]]
            return list?.first?["cols"] as? Int == 120
        })
        pane!.type("stty size\r")
        #expect(pane!.until { $0.contains("40 120") })
        pane = nil  // the pane closes
        usleep(200_000)
        let list = c.waitReply(c.request(["t": "list"]))?["sessions"] as? [[String: Any]]
        #expect(list?.first?["alive"] as? Bool == true)

        // Attaching again: the screen as it was, then the session ending ends the pane with its status.
        let again = try Pane(binary: binary, socket: path, session: session, cols: 120, rows: 40)
        #expect(again.until { $0.contains("via-pane-5") })
        again.type("exit 5\r")
        #expect(again.exitStatus() == 5)
    }

    /// A host pane's `--env` values: read from its environment, sent with the terminal spawn.
    @Test func aTerminalSpawnCarriesThePanesVariables() throws {
        let binary = try #require(ServerBinary.path, "build corral-server first (scripts/test.sh does)")
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let server = SessionServer(path: path)
        try server.start()
        defer { server.stop() }
        let pane = try Pane(binary: binary, socket: path, session: UUID(), cols: 80, rows: 24,
                            more: ["--terminal", "--spawn", "--", "/bin/sh -c 'echo run-$RUN_ID; sleep 3'"],
                            env: [ServerWire.spawnEnvVariable + #"={"RUN_ID":"42"}"#])
        #expect(pane.until { $0.contains("run-42") }, "\(pane.text)")
    }

    /// Claude's fullscreen variable from the Mac gives way to this machine's own pick of the classic renderer.
    @Test func aHostsClassicRendererWins() throws {
        let binary = try #require(ServerBinary.path, "build corral-server first (scripts/test.sh does)")
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cs-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let settings = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let server = SessionServer(path: path)
        server.home = home.path
        server.environment["HOME"] = home.path
        server.environment["CLAUDE_CONFIG_DIR"] = nil
        try server.start()
        defer { server.stop() }
        let spawn = ServerWire.spawnEnvVariable + #"={"CLAUDE_CODE_NO_FLICKER":"1"}"#
        let command = "/bin/sh -c 'echo flicker-${CLAUDE_CODE_NO_FLICKER:-none}; sleep 3'"
        try Data(#"{"tui": "fullscreen"}"#.utf8).write(to: settings)
        let kept = try Pane(binary: binary, socket: path, session: UUID(), cols: 80, rows: 24,
                            more: ["--terminal", "--spawn", "--", command], env: [spawn])
        #expect(kept.until { $0.contains("flicker-1") }, "\(kept.text)")
        try Data(#"{"tui": "default"}"#.utf8).write(to: settings)
        let classic = try Pane(binary: binary, socket: path, session: UUID(), cols: 80, rows: 24,
                               more: ["--terminal", "--spawn", "--", command], env: [spawn])
        #expect(classic.until { $0.contains("flicker-none") }, "\(classic.text)")

        let theme = "/bin/sh -c 'echo follows-${CORRAL_CLAUDE_FOLLOWS:-none}; sleep 3'"
        for (saved, shown) in [("dark", "follows-1"), ("light", "follows-none")] {
            try Data(#"{"theme": "\#(saved)"}"#.utf8).write(to: settings)
            let pane = try Pane(binary: binary, socket: path, session: UUID(), cols: 80, rows: 24, more: ["--terminal", "--spawn", "--", theme])
            #expect(pane.until { $0.contains(shown) }, "\(pane.text)")
        }
    }

    @Test func noServerOrNoSessionEndsThePaneAtOnce() throws {
        let binary = try #require(ServerBinary.path)
        let missing = try Pane(binary: binary, socket: NSTemporaryDirectory() + "none-\(UUID().uuidString).sock", session: UUID(), cols: 80, rows: 24)
        #expect(missing.exitStatus() == 2)
        let path = NSTemporaryDirectory() + "cs-\(UInt32.random(in: 0...UInt32.max)).sock"
        let server = SessionServer(path: path)
        try server.start()
        defer { server.stop() }
        let unknown = try Pane(binary: binary, socket: path, session: UUID(), cols: 80, rows: 24)
        #expect(unknown.exitStatus() == 3)
    }
}
