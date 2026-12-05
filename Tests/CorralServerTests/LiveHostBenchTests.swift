import CorralCore
@testable import CorralServer
import CorralNative
import Foundation
import Testing

/// Performance and faults against a real host over ssh (`CORRAL_LIVE_HOST`, `CORRAL_LIVE_KEY` as in
/// `LiveHostTests`, which installs the server first). Everything runs on a server of its own at
/// `~/.local/state/corral-bench/server.sock` there: sessions on the host's own server are never touched.
/// Numbers are printed and written to /tmp/corral-live-bench.json; expectations check behavior only.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_HOST"] != nil))
final class LiveHostBenchTests {
    let env = ProcessInfo.processInfo.environment
    var results: [String: Any] = [:]
    static let socket = "$HOME/.local/state/corral-bench/server.sock"
    /// The bench's shells stay out of the host's shell history.
    static let quiet = ["HISTFILE": "/dev/null"]

    deinit {
        let r = results
        if let data = try? JSONSerialization.data(withJSONObject: r, options: [.prettyPrinted, .sortedKeys]) {
            let url = URL(fileURLWithPath: "/tmp/corral-live-bench.json")
            var all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
            all.merge(r) { $1 }
            try? JSONSerialization.data(withJSONObject: all, options: [.prettyPrinted, .sortedKeys]).write(to: url)
            print("LIVE BENCH", String(decoding: data, as: UTF8.self))
        }
    }

    var ssh: RemoteHost {
        RemoteHost(name: "live", target: env["CORRAL_LIVE_HOST"] ?? "", identityFile: env["CORRAL_LIVE_KEY"],
                   port: env["CORRAL_LIVE_PORT"].flatMap(Int.init))
    }

    /// The real ssh command line, running the installed server's stdio on the bench socket.
    var host: RemoteHost {
        let argv = ssh.command(running: "mkdir -p \"$HOME/.local/state/corral-bench\" && exec \"$HOME/.local/share/corral/bin/corral-server\" stdio --socket \"\(Self.socket)\"")
        return RemoteHost(name: "bench", target: "bench", via: "exec " + argv.map(shellQuote).joined(separator: " "))
    }

    func connection() -> (HostConnection, String) {
        let relay = NSTemporaryDirectory() + "cbench-\(UInt32.random(in: 0...UInt32.max)).sock"
        let c = HostConnection(host: host, relay: relay, environment: env)
        return (c, relay)
    }


    func connected(_ c: HostConnection) -> Bool { if case .connected = c.state { return true } else { return false } }

    func ask(_ c: HostConnection, _ m: [String: Any], timeout: TimeInterval = 20) async -> [String: Any]? {
        await withCheckedContinuation { done in c.request(m, timeout: timeout) { done.resume(returning: $0) } }
    }

    func spawn(_ c: HostConnection, cols: Int = 100, rows: Int = 30) async throws -> UUID {
        let r = await ask(c, ["t": "spawn", "terminal": [:] as [String: Any], "cols": cols, "rows": rows, "env": Self.quiet])
        let id = (r?["session"] as? String).flatMap { UUID(uuidString: $0) }
        return try #require(id, "\(r ?? [:])")
    }

    func sshChildren() -> Set<pid_t> {
        Set(ProcessInspector.children(of: getpid()).filter { ProcessInspector.executablePath(pid: $0) == "/usr/bin/ssh" })
    }

    /// Starts `c` and returns its ssh: the one child ssh that wasn't there before (others may still be
    /// winding down from an earlier test).
    func started(_ c: HostConnection) async throws -> pid_t {
        let before = sshChildren()
        c.start()
        #expect(await eventually(30, every: .milliseconds(5)) { self.connected(c) }, "\(c.state)")
        let new = sshChildren().subtracting(before)
        return try #require(new.count == 1 ? new.first : nil, "ssh children: \(new)")
    }

    /// Closes `sessions` on the bench server, then lets go of the connection.
    func finish(_ c: HostConnection, _ sessions: [UUID]) async {
        for s in sessions { _ = await ask(c, ["t": "close", "session": s.uuidString], timeout: 5) }
        await withCheckedContinuation { done in c.stop { done.resume() } }
    }

    /// A one-shot command on the host (outside the connection).
    func onHost(_ script: String) -> String {
        let p = Process()
        let argv = ssh.command(running: script)
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    static func ms(_ seconds: Double) -> Double { (seconds * 10_000).rounded() / 10 }
    static func stats(_ xs: [Double]) -> [String: Double] {
        let s = xs.sorted()
        guard !s.isEmpty else { return [:] }
        return ["median_ms": ms(s[s.count / 2]), "p95_ms": ms(s[min(s.count - 1, Int(Double(s.count) * 0.95))]),
                "min_ms": ms(s[0]), "max_ms": ms(s[s.count - 1])]
    }

    /// A pane's output, read with poll() as fast as it comes (no sleep quantum in the timings). Keeps
    /// the last few MB and searches only what's new: a flood mustn't slow the reader down.
    final class Reader {
        let pane: Pane
        private(set) var data = Data()
        private(set) var total = 0
        private var scanned = 0
        init(_ pane: Pane) { self.pane = pane }

        @discardableResult
        func until(_ timeout: TimeInterval = 20, _ condition: (Int) -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            var buf = [UInt8](repeating: 0, count: 1 << 16)
            while !condition(total) {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { return false }
                var p = pollfd(fd: pane.master, events: Int16(POLLIN), revents: 0)
                if poll(&p, 1, Int32(min(left, 1) * 1000)) > 0 {
                    let n = read(pane.master, &buf, buf.count)
                    guard n > 0 else { return condition(total) }
                    data.append(contentsOf: buf[0..<n])
                    total += n
                    if data.count > 4 << 20 {
                        let cut = data.count - (1 << 20)
                        data = data.subdata(in: cut..<data.count)
                        scanned = max(0, scanned - cut)
                    }
                }
            }
            return true
        }

        /// Until `text` shows up in output not searched before.
        @discardableResult
        func wait(_ text: String, _ timeout: TimeInterval = 20) -> Bool {
            let needle = Data(text.utf8)
            return until(timeout) { _ in
                let from = max(0, min(scanned, data.count - needle.count))
                if data.range(of: needle, in: from..<data.count) != nil { scanned = data.count; return true }
                scanned = data.count
                return false
            }
        }
        func type(_ s: String) { pane.type(s) }

        /// Reads what's there until `condition`, yielding between reads: the main queue (hooks) keeps going,
        /// and the pane keeps being read as a terminal would (a full pty stalls the attach client).
        func pump(_ timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() >= deadline { return false }
                until(0.001) { _ in false }
                try? await Task.sleep(for: .milliseconds(20))
            }
            return true
        }
    }

    func pane(_ relay: String, _ session: UUID, cols: UInt16 = 100, rows: UInt16 = 30) throws -> Reader {
        Reader(try Pane(binary: try #require(ServerBinary.path), socket: relay, session: session, cols: cols, rows: rows))
    }

    // MARK: Performance

    @Test func latencyThroughputAndAttach() async throws {
        // Connecting: ssh, the server's stdio, hello and subscribe.
        var connects: [Double] = []
        for _ in 0..<3 {
            let (c, _) = connection()
            let t = Date()
            c.start()
            #expect(await eventually(30, every: .milliseconds(5)) { self.connected(c) }, "\(c.state)")
            connects.append(Date().timeIntervalSince(t))
            await withCheckedContinuation { done in c.stop { done.resume() } }
        }
        results["connect"] = Self.stats(connects)

        let (c, relay) = connection()
        _ = try await started(c)

        // A request's round trip (the network's plus the server's).
        var rtts: [Double] = []
        for _ in 0..<50 {
            let t = Date()
            _ = await ask(c, ["t": "hello"])
            rtts.append(Date().timeIntervalSince(t))
        }
        results["request_round_trip"] = Self.stats(rtts)

        // A key's echo through relay, connection, server and shell, as a pane sees it.
        let session = try await spawn(c)
        let p = try pane(relay, session)
        p.type("stty -echo; PS1='> '; printf 'rea''dy\\n'; stty echo\r")
        #expect(p.wait("ready"))
        _ = p.until(0.5) { _ in false }
        var echoes: [Double] = []
        for i in 0..<40 {
            let ch = String(UnicodeScalar(UInt8(97 + i % 26)))
            let before = p.total
            let t = Date()
            p.type(ch)
            if p.until(5, { $0 > before }) { echoes.append(Date().timeIntervalSince(t)) }
        }
        p.type("\u{15}")
        #expect(echoes.count == 40)
        results["keystroke_echo"] = Self.stats(echoes)

        // Throughput: 20 MB of output to the pane, end marker last.
        let mb = 20
        let t0 = Date()
        p.type("head -c \(mb * 1_000_000) /dev/zero | tr '\\0' 'a' | fold -w 99; echo; echo thr''u-done\r")
        #expect(p.wait("thru-done", 180))
        let secs = Date().timeIntervalSince(t0)
        results["throughput"] = ["mb": mb, "seconds": (secs * 100).rounded() / 100, "mb_per_s": (Double(mb) / secs * 10).rounded() / 10,
                                 "pane_bytes": p.total]

        // Attaching to a busy screen: a second pane, scrollback of 20k lines, until the snapshot shows.
        p.type("clear; seq 1 20000; echo snap''-end\r")
        #expect(p.wait("snap-end", 60))
        var attaches: [Double] = []
        for _ in 0..<5 {
            let t = Date()
            let q = try pane(relay, session)
            if q.wait("snap-end", 20) { attaches.append(Date().timeIntervalSince(t)) }
        }
        #expect(attaches.count == 5)
        results["attach_snapshot"] = Self.stats(attaches)

        // Ctrl-C in a flood: how long until the prompt shows (what queued up ahead of it is waited out).
        var interrupts: [Double] = [], keyThere: [Double] = []
        for i in 0..<3 {
            p.type("yes flood-\(i)\r")
            #expect(p.wait("flood-\(i)\r\nflood-\(i)", 10))
            // When `yes` is gone on the host: the key's way there, apart from the output's way back.
            let argv = ssh.command(running: "while pgrep -x yes >/dev/null; do sleep 0.02; done")
            let gone = Task.detached { () -> Date in
                let w = Process()
                w.executableURL = URL(fileURLWithPath: argv[0])
                w.arguments = Array(argv.dropFirst())
                try? w.run()
                w.waitUntilExit()
                return Date()
            }
            p.until(1.5) { _ in false }
            let t = Date()
            p.type("\u{3}")
            p.type("echo int''r-\(i)\r")
            if p.wait("intr-\(i)", 60) { interrupts.append(Date().timeIntervalSince(t)) }
            keyThere.append(max(0, await gone.value.timeIntervalSince(t)))
        }
        results["interrupt_in_flood"] = Self.stats(interrupts)
        results["interrupt_reaches_host"] = Self.stats(keyThere)

        // The same with a pane that stopped reading for 3 s mid-flood (its terminal busy): the relay
        // drops what it can't take, and the screen catches up from a snapshot.
        var stalled: [Double] = []
        for i in 0..<2 {
            p.type("yes stall-\(i)\r")
            #expect(p.wait("stall-\(i)\r\nstall-\(i)", 10))
            try await Task.sleep(for: .seconds(3))
            let t = Date()
            p.type("\u{3}")
            p.type("echo sta''lled-\(i)\r")
            if p.wait("stalled-\(i)", 60) { stalled.append(Date().timeIntervalSince(t)) }
        }
        #expect(stalled.count == 2)
        results["interrupt_after_stalled_pane"] = Self.stats(stalled)

        // The same bytes over plain ssh: what the link itself carries.
        let raw = Date()
        let n = onHost("head -c \(mb * 1_000_000) /dev/zero | tr '\\0' 'a' | fold -w 99").utf8.count
        results["throughput_raw_ssh"] = ["bytes": n, "mb_per_s": (Double(n) / 1_000_000 / Date().timeIntervalSince(raw) * 10).rounded() / 10]
        await finish(c, [session])
    }

    /// The host server's cost with sessions idle (Linux: its exit watches poll), and per-session memory.
    @Test func idleCostOnTheHost() async throws {
        let (c, _) = connection()
        _ = try await started(c)
        var sessions: [UUID] = []
        for _ in 0..<20 { sessions.append(try await spawn(c)) }
        try await Task.sleep(for: .seconds(3))
        // CPU ticks of the bench server over 20 s, and its memory.
        let script = """
        p=$(pgrep -f '[c]orral-bench/server.sock' | while read x; do tr '\\0' ' ' < /proc/$x/cmdline | grep -q ' stdio ' || echo $x; done | head -1)
        t1=$(awk '{print $14+$15}' /proc/$p/stat); sleep 20; t2=$(awk '{print $14+$15}' /proc/$p/stat)
        echo "$((t2-t1)) $(getconf CLK_TCK) $(awk '/VmRSS/{print $2}' /proc/$p/status) $(ls /proc/$p/task | wc -l)"
        """
        let out = onHost(script).split(separator: " ").compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard out.count == 4 else { Issue.record("host said \(out)"); return }
        let cpu = Double(out[0]) / Double(out[1]) / 20 * 100
        results["host_idle_20_sessions"] = ["cpu_percent": (cpu * 100).rounded() / 100, "rss_mb": Double(out[2]) / 1024, "threads": out[3]]
        let info = await ask(c, ["t": "hello"])
        results["host_server_memory_mb"] = info?["memory"] ?? NSNull()
        #expect(cpu < 2, "idle server CPU \(cpu)%")
        await finish(c, sessions)
    }

    // MARK: Faults

    /// ssh killed (laptop lid, network gone): the connection comes back on its own, the session ran on,
    /// the pane gets a fresh screen and works.
    @Test func sshKilledMidSession() async throws {
        let (c, relay) = connection()
        let ssh = try await started(c)
        let session = try await spawn(c)
        let p = try pane(relay, session)
        p.type("n=0; while :; do n=$((n+1)); echo tick-$n; sleep 0.2; done\r")
        #expect(p.wait("tick-3"))
        let t = Date()
        kill(ssh, SIGKILL)
        #expect(await eventually(5, every: .milliseconds(5)) { !self.connected(c) })
        #expect(await eventually(30, every: .milliseconds(5)) { self.connected(c) }, "\(c.state)")
        results["reconnect_after_kill_s"] = (Date().timeIntervalSince(t) * 100).rounded() / 100
        // The pane stayed open, gets the screen again and output resumes; typing works.
        let mark = p.total
        #expect(p.until(20) { $0 > mark + 200 })
        p.type("\u{3}echo back-$((40+2))\r")
        #expect(p.wait("back-42", 10), "\(String(decoding: p.data.suffix(300), as: UTF8.self))")
        await finish(c, [session])
    }

    /// ssh frozen (a dead link that doesn't close: wifi gone, NAT dropped): `verify` notices within its
    /// timeout and starts over instead of waiting for ssh's keepalive.
    @Test func stalledLinkIsDropped() async throws {
        let (c, _) = connection()
        let ssh = try await started(c)
        let session = try await spawn(c)
        kill(ssh, SIGSTOP)
        defer { kill(ssh, SIGCONT); kill(ssh, SIGKILL) }
        // Requests while frozen time out instead of hanging.
        let t = Date()
        let stuck = await ask(c, ["t": "hello"], timeout: 2)
        #expect(stuck == nil && Date().timeIntervalSince(t) < 4)
        let v = Date()
        c.verify(timeout: 3)
        #expect(await eventually(10, every: .milliseconds(5)) { !self.connected(c) }, "\(c.state)")
        results["stall_detected_s"] = (Date().timeIntervalSince(v) * 100).rounded() / 100
        kill(ssh, SIGKILL)
        #expect(await eventually(30, every: .milliseconds(5)) { self.connected(c) }, "\(c.state)")
        let list = await ask(c, ["t": "list"])
        #expect((list?["sessions"] as? [[String: Any]])?.contains { $0["session"] as? String == session.uuidString } == true)
        await finish(c, [session])
    }

    /// The host's server crashes: the connection starts a new one; the old sessions are gone (they ran
    /// in it) and say so instead of hanging.
    @Test func hostServerCrashes() async throws {
        let (c, relay) = connection()
        _ = try await started(c)
        let session = try await spawn(c)
        let p = try pane(relay, session)
        p.type("echo up-$((1+1))\r")
        #expect(p.wait("up-2"))
        let before = (await ask(c, ["t": "hello"]))?["instance"] as? String
        // Only the bench's server: its socket is its own.
        _ = onHost("pkill -KILL -f '[c]orral-server --socket .*/corral-bench/server.sock'")
        #expect(await eventually(40, every: .milliseconds(5)) {
            if case .connected(let info) = c.state { return info.instance != before } else { return false }
        }, "\(c.state)")
        let list = await ask(c, ["t": "list"])
        #expect((list?["sessions"] as? [[String: Any]])?.isEmpty == true)
        await finish(c, [])
    }

    /// An agent outlives its server: pi (`CORRAL_LIVE_PI`, set up on the host) learns a codeword, the
    /// host's server crashes, and the session started again the way the app does (`pi --session` with the
    /// id its hook reported) still knows it.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_PI"] != nil))
    func piResumesAfterTheServerCrashes() async throws {
        let (c, relay) = connection()
        _ = try await started(c)
        var hooks: [HookWire.Message] = []
        c.onHook = { m, _ in hooks.append(m) }
        func turnEnded(_ pane: Reader, after count: Int) async -> Bool {
            await pane.pump(180) { hooks.dropFirst(count).contains { $0.event.agent == .pi && $0.event.event == "agent_end" } }
        }
        func pi(_ input: String) async throws -> (UUID, Reader) {
            let r = await ask(c, ["t": "spawn", "terminal": [:] as [String: Any], "cwd": "/tmp", "cols": 120, "rows": 40, "env": Self.quiet,
                                  "command": AgentLaunch.remoteCommand(input: input)])
            let id = try #require((r?["session"] as? String).flatMap { UUID(uuidString: $0) }, "\(r ?? [:])")
            return (id, try pane(relay, id, cols: 120, rows: 40))
        }

        let (first, p) = try await pi("pi")
        #expect(await p.pump(60) { hooks.contains { $0.event.event == "session_start" } }, "no pi hooks: is its extension on the host?")
        let file = try #require(hooks.last { $0.event.agent == .pi }?.event.sessionId)
        _ = await p.pump(3) { false }
        p.type("Remember the codeword kumquat. Reply only with: noted")
        _ = await p.pump(0.5) { false }
        p.type("\r")
        #expect(await turnEnded(p, after: 0), "\(String(decoding: p.data.suffix(500), as: UTF8.self))")

        let before = (await ask(c, ["t": "hello"]))?["instance"] as? String
        _ = onHost("pkill -KILL -f '[c]orral-server --socket .*/corral-bench/server.sock'")
        #expect(await eventually(40, every: .milliseconds(5)) {
            if case .connected(let info) = c.state { return info.instance != before } else { return false }
        })

        let seen = hooks.count
        let resume = try #require(AgentKind.pi.resumeCommand(sessionId: file))
        let (second, q) = try await pi(resume)
        #expect(await q.pump(60) { hooks.dropFirst(seen).contains { $0.event.event == "session_start" } })
        #expect(hooks.last { $0.event.event == "session_start" }?.event.sessionId == file, "resumed another session")
        _ = await q.pump(3) { false }
        q.type("What was the codeword I gave you earlier in this conversation? Reply with it reversed and in capitals, nothing else.")
        _ = await q.pump(0.5) { false }
        q.type("\r")
        #expect(await turnEnded(q, after: seen))
        // The screen's text: styling can split the word in the raw bytes.
        let text = String(decoding: q.data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1b}(\\[[0-9;?]*[ -/]*[@-~]|\\][^\u{7}\u{1b}]*(\u{7}|\u{1b}\\\\)|[@-Z\\\\-_])", with: "", options: .regularExpression)
        #expect(text.contains("TAUQMUK"), "\(text.suffix(800))")
        await finish(c, [first, second])
    }

    /// Many panes on one connection, all printing, one dropped mid-stream: the others carry on.
    @Test func panesUnderLoad() async throws {
        let (c, relay) = connection()
        _ = try await started(c)
        var sessions: [UUID] = []
        var panes: [Reader] = []
        for _ in 0..<8 {
            let s = try await spawn(c, cols: 80, rows: 24)
            sessions.append(s)
            panes.append(try pane(relay, s, cols: 80, rows: 24))
        }
        let t = Date()
        for p in panes { p.type("seq 1 200000; echo lo''ad-done\r") }
        var done = 0
        for p in panes where p.wait("load-done", 120) { done += 1 }
        #expect(done == 8)
        results["eight_panes_200k_lines_s"] = (Date().timeIntervalSince(t) * 100).rounded() / 100
        // Still answering requests promptly after the storm.
        let r = Date()
        #expect(await ask(c, ["t": "hello"]) != nil)
        results["request_after_load_ms"] = Self.ms(Date().timeIntervalSince(r))
        await finish(c, sessions)
    }

    /// The bench server goes with the suite.
    @Test func zzCleanUp() async {
        _ = onHost("pkill -TERM -f '[c]orral-server --socket .*/corral-bench/server.sock'; sleep 1; rm -rf \"$HOME/.local/state/corral-bench\"")
    }
}
