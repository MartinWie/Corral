import AppKit
@testable import CorralCore
import Foundation
import Testing
@testable import CorralKit

/// Whose session a `corral` request comes from: real processes in a real terminal ask over the real socket.
@MainActor
@Suite(.serialized) struct ControlCallerTests {
    /// A shell in a terminal of its own, running what it is given.
    final class Shell {
        let dir: URL, pid: pid_t
        private(set) var device = 0, shell: pid_t = 0
        private var asked = 0

        init(_ dir: URL) async throws {
            self.dir = dir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let loop = "cd \(shellQuote(dir.path)); tty > tty; echo $$ > pid; while [ -d . ] && [ ! -e end ]; do "
                + "if [ -e next ]; then mv next now; sh ./now; fi; sleep 0.02; done"
            pid = try Spawn.run("/usr/bin/script", ["-q", "/dev/null", "/bin/sh", "-c", loop], env: ["PATH": "/usr/bin:/bin"])
            await waitUntil { Int32(self.text("pid") ?? "") != nil }
            var st = stat()
            try #require(stat(text("tty") ?? "", &st) == 0)
            (device, shell) = (Int(st.st_rdev), try #require(Int32(text("pid") ?? "")))
        }

        func text(_ file: String) -> String? {
            (try? String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// How the asking process stands to the shell.
        enum Way: String {
            case child = ""
            /// Left the terminal; its parents are there.
            case ownSession = "perl -MPOSIX -e 'if (fork) { wait } else { setsid(); exec @ARGV }' "
            /// As what runs in tmux: its own server is above it.
            case orphan = "perl -MPOSIX -e 'exit if fork; setsid(); select(undef, undef, undef, 0.3); exec @ARGV' "
        }

        func ask(_ request: [String: Any], _ socket: String, _ way: Way = .child) async throws -> [String: Any] {
            asked += 1
            let json = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
            let out = "answer\(asked)"
            // Counted: nobody else ends one left without an answer.
            try Data("{ printf '%s\\n' \(shellQuote(json)); n=0; while [ ! -s \(out) ] && [ $n -lt 1500 ]; do n=$((n+1)); sleep 0.02; done; } | nc -U \(shellQuote(socket)) > \(out)\n".utf8).write(to: dir.appendingPathComponent("ask"))
            try Data((way.rawValue + "/bin/sh ./ask\n").utf8).write(to: dir.appendingPathComponent("next"), options: .atomic)
            await waitUntil { self.text(out)?.hasSuffix("}") == true }
            let answer = try JSONSerialization.jsonObject(with: Data((text(out) ?? "").utf8)) as? [String: Any]
            return try #require(answer)
        }

        func stop() {
            try? Data().write(to: dir.appendingPathComponent("end"))
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
    }

    private func socket() -> String { NSTemporaryDirectory() + "cc-\(UInt32.random(in: 0...UInt32.max)).sock" }

    private func open(_ f: Fixture, _ name: String, parent: UUID? = nil) -> UUID {
        f.manager.newSession(agent: .claude, cwd: f.dir.path, parent: parent, name: name)
        return f.selected!
    }

    private func refused(_ answer: [String: Any]) -> Bool { answer["error"] as? String == SessionManager.notYours }

    /// Three sessions: one, what it started, and another with one of its own.
    private struct Tree { let boss: UUID, child: UUID, other: UUID, others: UUID }
    private func tree(_ f: Fixture) -> Tree {
        let boss = open(f, "boss"), child = open(f, "child", parent: boss), other = open(f, "other")
        return Tree(boss: boss, child: child, other: other, others: open(f, "others", parent: other))
    }

    private func rename(_ id: UUID, as caller: UUID?) -> [String: Any] {
        var r: [String: Any] = ["cmd": "rename", "id": id.uuidString, "name": "New"]
        r["caller"] = caller?.uuidString
        return r
    }

    /// Its terminal is in the app, or in this Mac's server.
    @Test(arguments: [false, true]) func aProcessInASessionAsksAsThatSession(onServer: Bool) async throws {
        let path = socket(), server = ServerModeTests.FakeServer()
        var pids: [UUID: pid_t] = [:]
        let f = onServer ? ServerModeTests().fixture(server) {
            $0.controlPath = path
            let answer = $0.serverRequest
            $0.serverRequest = { to, m in
                guard m["t"] as? String == "list", var reply = answer(to, m) else { return answer(to, m) }
                reply["sessions"] = pids.map { ["session": $0.key.uuidString, "alive": true, "pid": Int($0.value)] }
                return reply
            }
        } : Fixture(start: true) { $0.controlPath = path }
        defer { f.cleanup() }
        f.manager.setControl(true)
        let t = tree(f), shell = try await Shell(f.dir.appendingPathComponent("shell"))
        defer { shell.stop() }
        if onServer { pids[t.boss] = shell.shell } else { f.terminal(t.boss)?.device = shell.device }

        for way in [Shell.Way.child, .ownSession] {
            for named in [nil, t.boss, t.other] as [UUID?] {
                #expect(refused(try await shell.ask(rename(t.others, as: named), path, way)), "\(way) \(named == nil ? "none" : named == t.boss ? "itself" : "another")")
                #expect(try await shell.ask(rename(t.child, as: named), path, way)["ok"] as? Bool == true)
            }
        }
        // What else goes by the caller.
        _ = try await shell.ask(["cmd": "report", "text": "done", "caller": t.other.uuidString], path)
        #expect(f.manager.control.reports[t.boss]?.text == "done" && f.manager.control.reports[t.other] == nil)
        let mine = try await shell.ask(["cmd": "list", "mine": true, "caller": t.other.uuidString], path)["sessions"] as? [[String: Any]]
        #expect(mine?.compactMap { $0["id"] as? String } == [t.child.uuidString.lowercased()], "\(String(describing: mine))")
        // The user lets sessions steer all.
        f.manager.setControlAll(true)
        #expect(try await shell.ask(rename(t.others, as: nil), path)["ok"] as? Bool == true)
    }

    /// Where no session's terminal is above it (a script, tmux), it is who it says, or the user's.
    @Test func outsideASessionItsWordCounts() async throws {
        let path = socket()
        let f = Fixture(start: true) { $0.controlPath = path }
        defer { f.cleanup() }
        f.manager.setControl(true)
        let t = tree(f), shell = try await Shell(f.dir.appendingPathComponent("shell"))
        defer { shell.stop() }
        #expect(try await shell.ask(rename(t.others, as: nil), path)["ok"] as? Bool == true)
        for way in [Shell.Way.child, .orphan] {
            #expect(refused(try await shell.ask(rename(t.others, as: t.boss), path, way)))
            #expect(try await shell.ask(rename(t.child, as: t.boss), path, way)["ok"] as? Bool == true)
        }
    }

    /// A shell split off a session is the user's, whatever it names.
    @Test func aPaneIsNoSession() async throws {
        let path = socket()
        let f = Fixture(start: true) { $0.controlPath = path }
        defer { f.cleanup() }
        f.manager.setControl(true)
        let t = tree(f), shell = try await Shell(f.dir.appendingPathComponent("shell"))
        defer { shell.stop() }
        f.manager.split(t.boss, direction: .right)
        let pane: UUID = try #require(f.manager.panes.keys.first)
        f.terminal(pane)?.device = shell.device
        #expect(try await shell.ask(rename(t.others, as: nil), path)["ok"] as? Bool == true)
    }
}
