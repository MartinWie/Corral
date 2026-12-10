#if canImport(Darwin)
// Budgets are for macOS.
import CorralCore
import CorralNative
@testable import CorralServer
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing

/// Performance budgets of the session server, in-process over its real socket and real PTYs. Printed
/// always ("PERF …"); enforced with CORRAL_PERF=1 (scripts/perf.sh: release build, serial).
@Suite(.serialized)
struct SessionServerPerformanceTests {
    static let enforce = ProcessInfo.processInfo.environment["CORRAL_PERF"] != nil

    func budget(_ name: String, _ value: Double, below limit: Double) {
        print("PERF \(name): \(String(format: "%.3f", value)) (budget \(limit))")
        if Self.enforce { #expect(value < limit, "\(name) over budget") }
    }

    func budget(_ name: String, _ value: Double, above limit: Double) {
        print("PERF \(name): \(String(format: "%.1f", value)) (budget >\(limit))")
        if Self.enforce { #expect(value > limit, "\(name) under budget") }
    }

    func p(_ xs: [Double], _ q: Double) -> Double {
        let s = xs.sorted()
        return s.isEmpty ? 0 : s[min(s.count - 1, Int((Double(s.count - 1) * q).rounded()))]
    }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    func server() throws -> SessionServer {
        let s = SessionServer(path: NSTemporaryDirectory() + "csp-\(UInt32.random(in: 0...UInt32.max)).sock")
        try s.start()
        return s
    }

    func spawn(_ c: TestClient, _ path: String = "/bin/sh", _ args: [String] = ["-i"]) throws -> UUID {
        let reply = try #require(c.waitReply(c.request(["t": "spawn", "path": path, "args": args,
            "env": ["PS1": "$ ", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"], "cwd": "/", "cols": 120, "rows": 40])))
        return try #require((reply["session"] as? String).flatMap(UUID.init(uuidString:)))
    }

    /// Reads raw output for `session` until `marker` shows up in what arrived; returns the bytes counted.
    func drain(_ fd: Int32, session: UUID, until marker: String, timeout: TimeInterval = 20) -> Int {
        var decoder = ServerWire.Decoder()
        var buffer = [UInt8](repeating: 0, count: 1 << 17)
        var total = 0
        var tail = Data()
        let needle = Data(marker.utf8)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let n = read(fd, &buffer, buffer.count)
            guard n > 0, let frames = try? decoder.feed(Data(buffer[0..<n])) else { continue }
            for f in frames where f.kind == .output {
                guard let out = ServerWire.parseOutput(f.payload), out.session == session else { continue }
                total += out.bytes.count
                tail = (tail + out.bytes).suffix(256)
                if tail.range(of: needle) != nil { return total }
            }
        }
        return -1
    }

    @Test func spawnAndKeystrokeRoundTrip() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        var spawns: [Double] = []
        for _ in 0..<10 {
            let t0 = Date()
            _ = try spawn(c)
            spawns.append(Date().timeIntervalSince(t0) * 1000)
        }
        budget("server spawn p95 ms (shell on a PTY)", p(spawns, 0.95), below: 15)
        // Keystroke → PTY echo → back to the attached client: the path every typed key takes.
        let cat = try spawn(c, "/bin/cat", [])
        _ = c.waitReply(c.request(["t": "attach", "session": cat.uuidString]))
        var trips: [Double] = []
        for i in 0..<40 {
            let marker = "k\(i)q"
            let t0 = Date()
            c.send(ServerWire.input(session: cat, bytes: Data(marker.utf8)))
            #expect(c.until(timeout: 2) { _ in c.output(cat).contains(marker) })
            trips.append(Date().timeIntervalSince(t0) * 1000)
        }
        budget("server keystroke round trip p50 ms", p(trips, 0.5), below: 1.5)
        budget("server keystroke round trip p95 ms", p(trips, 0.95), below: 2)
    }

    /// Keys typed in one session while another on the same client prints as fast as it can: a host's
    /// sessions share one connection, so the flood must not hold the echo back.
    /// One queue serves every session: with read caps per wakeup, more floods must not starve typing.
    @Test(arguments: [1, 4]) func echoUnderLoad(floods: Int) throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let flooding = try (0..<floods).map { _ in try spawn(c) }
        let cat = try spawn(c, "/bin/cat", [])
        for id in flooding + [cat] { _ = c.waitReply(c.request(["t": "attach", "session": id.uuidString])) }
        for flood in flooding {
            c.send(ServerWire.input(session: flood, bytes: Data("head -c 200000000 /dev/zero | tr '\\0' 'y'\n".utf8)))
        }
        Thread.sleep(forTimeInterval: 0.3)
        var trips: [Double] = []
        for i in 0..<30 {
            let marker = "e\(i)q"
            let t0 = Date()
            c.send(ServerWire.input(session: cat, bytes: Data(marker.utf8)))
            #expect(c.until(timeout: 5) { _ in c.output(cat).contains(marker) })
            trips.append(Date().timeIntervalSince(t0) * 1000)
        }
        for flood in flooding { c.send(ServerWire.input(session: flood, bytes: Data([3]))) }
        budget("server echo under load p50 ms (\(floods) other session(s) flooding the same client)", p(trips, 0.5), below: 6)
        budget("server echo under load p95 ms (\(floods) flooding)", p(trips, 0.95), below: 60)
    }

    /// A program printing as fast as it can, through the server's terminal state to an attached client.
    @Test func outputThroughput() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawn(c)
        _ = c.waitReply(c.request(["t": "attach", "session": session.uuidString]))
        let t0 = Date()
        c.send(ServerWire.input(session: session, bytes: Data("head -c 20000000 /dev/zero | tr '\\0' 'y'; echo; echo DONE-$((7*6))\n".utf8)))
        let bytes = drain(c.fd, session: session, until: "DONE-42")
        let seconds = Date().timeIntervalSince(t0)
        #expect(bytes > 20_000_000)
        let server = Double(bytes) / 1_048_576 / seconds
        // The same output read straight off a PTY: what this Mac's terminals manage at all.
        let raw = rawPTYThroughput()
        print("PERF raw PTY throughput MB/s (same 20 MB, no server): \(String(format: "%.1f", raw))")
        budget("server output throughput MB/s (20 MB, parsed + streamed)", server, above: 12)
        budget("server throughput vs raw PTY %", 100 * server / max(raw, 0.001), above: 65)
    }

    /// `head | tr` on a PTY of our own, drained as fast as possible.
    func rawPTYThroughput() -> Double {
        let script = "head -c 20000000 /dev/zero | tr '\\0' 'y'; echo; echo DONE-$((7*6))"
        let argv = ["/bin/sh", "-c", script].map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [strdup("PATH=/usr/bin:/bin"), nil]
        defer { (argv + envp).forEach { free($0) } }
        var master: Int32 = -1, pid: pid_t = 0
        guard corral_pty_spawn("/bin/sh", argv, envp, "/", 120, 40, &master, &pid) == 0 else { return 0 }
        defer { close(master); var st: Int32 = 0; waitpid(pid, &st, 0) }
        var buffer = [UInt8](repeating: 0, count: 1 << 17)
        var total = 0
        var tail = Data()
        let t0 = Date()
        while Date().timeIntervalSince(t0) < 20 {
            let n = read(master, &buffer, buffer.count)
            if n <= 0 { break }
            total += n
            tail = (tail + Data(buffer[0..<n])).suffix(64)
            if tail.range(of: Data("DONE-42".utf8)) != nil { break }
        }
        return Double(total) / 1_048_576 / Date().timeIntervalSince(t0)
    }

    /// A client attaching to a session with a full scrollback: the snapshot's time and size.
    @Test func snapshotOfALongScrollback() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        let session = try spawn(c)
        c.send(ServerWire.input(session: session, bytes: Data("seq 1 10000; echo FILLED-$((1+1))\n".utf8)))
        #expect(c.until(timeout: 10) { _ in
            (c.waitReply(c.request(["t": "text", "session": session.uuidString]))?["text"] as? String ?? "").contains("FILLED-2")
        })
        var times: [Double] = [], size = 0
        for _ in 0..<5 {
            let other = try TestClient(path: s.path)
            let t0 = Date()
            other.request(["t": "attach", "session": session.uuidString])
            #expect(other.until(timeout: 5) { $0.contains { $0.kind == .output } })
            times.append(Date().timeIntervalSince(t0) * 1000)
            size = other.frames.filter { $0.kind == .output }.map(\.payload.count).reduce(0, +)
        }
        budget("server attach to first frame p50 ms (10k-line scrollback)", p(times, 0.5), below: 6)
        budget("server snapshot MB (10k lines)", Double(size) / 1_048_576, below: 0.15)
        let small = try spawn(c)
        var quick: [Double] = []
        for _ in 0..<10 {
            let other = try TestClient(path: s.path)
            let t0 = Date()
            other.request(["t": "attach", "session": small.uuidString])
            #expect(other.until(timeout: 5) { $0.contains { $0.kind == .output } })
            quick.append(Date().timeIntervalSince(t0) * 1000)
        }
        budget("server attach to first frame p95 ms (one screen)", p(quick, 0.95), below: 1)
    }

    /// Twenty idle sessions: what each costs to keep, and that nothing runs while they sit there.
    @Test func idleSessionsCostLittle() throws {
        let s = try server()
        defer { s.stop() }
        let c = try TestClient(path: s.path)
        _ = try spawn(c)  // the first terminal state pulls in shared pages: not counted
        usleep(300_000)
        let before = Self.footprintMB()
        var ids: [UUID] = []
        for _ in 0..<20 { ids.append(try spawn(c)) }
        for id in ids { c.send(ServerWire.input(session: id, bytes: Data("echo ready\n".utf8))) }
        usleep(800_000)
        budget("server memory per idle session MB", (Self.footprintMB() - before) / 20, below: 0.5)
        _ = c.waitReply(c.request(["t": "attach", "session": ids[0].uuidString]))
        usleep(300_000)
        let cpu0 = Self.cpuSeconds(), t0 = Date()
        usleep(3_000_000)
        budget("server idle CPU % (20 sessions, one attached, incl. test process)",
               100 * (Self.cpuSeconds() - cpu0) / Date().timeIntervalSince(t0), below: 0.2)
    }
}

#endif
