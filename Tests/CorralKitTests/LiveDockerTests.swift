@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// Against the Docker of this Mac, by hand: CORRAL_LIVE_DOCKER=<Corral-linux-aarch64.tar.gz> scripts/test.sh --filter
/// LiveDockerTests. It makes its own sandbox and image and removes them again; nothing else is touched.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_DOCKER"] != nil))
struct LiveDockerTests {
    /// Runs `script` in the sandbox as Corral does: its output, and how it ended.
    private func run(_ host: RemoteHost, _ m: SessionManager, _ script: String) async -> (Int32, String) {
        let r = await Subprocess.run(host.command(running: script), environment: m.hosts.environment(for: host), timeout: 60)
        return (r.status, String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func inspect(_ id: UUID, _ m: SessionManager, _ format: String) async -> String {
        let r = await Subprocess.run(["/usr/bin/env", "docker", "container", "inspect", "--format", format, Docker.name(id)],
                                     environment: m.sandboxes.docker().connectionEnvironment, timeout: 30)
        return String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// With CORRAL_LIVE_SERVER=<corral-server for this Mac> too: what a session's terminal runs, on a real pty. Times a new
    /// sandbox's first prompt (its image there already), and one after a stop.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_SERVER"] != nil)) func aTerminalInIt() async throws {
        let server = ProcessInfo.processInfo.environment["CORRAL_LIVE_SERVER"] ?? ""
        let archive = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CORRAL_LIVE_DOCKER"] ?? "")
        let agents = (ProcessInfo.processInfo.environment["CORRAL_LIVE_AGENTS"] ?? "").split(separator: ",").compactMap { AgentKind(rawValue: String($0)) }
        let f = Fixture { $0.serverBinary = server }, m = f.manager!, s = m.sandboxes
        defer { f.cleanup() }
        let digest = try LinuxArtifact.digest(archive)
        s.servers = { ["aarch64": digest] }
        s.archive = { _, dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("server.tar.gz")
            try FileManager.default.copyItem(at: archive, to: file)
            return file
        }
        m.hosts.connects = true
        let first = RemoteHost.sandbox(name: "First") { $0.agents = agents }
        m.setHosts([first])
        let script = f.dir.appendingPathComponent("pane.py")
        try #"""
        import os, pty, select, sys, time
        pid, fd = pty.fork()
        if pid == 0: os.execv("/bin/zsh", ["/bin/zsh", "-fc", sys.argv[1]])
        seen, sent, end = b"", False, time.time() + 240
        while time.time() < end and b"is42" not in seen:
            if select.select([fd], [], [], 0.2)[0]:
                try: seen += os.read(fd, 65536)
                except OSError: break
            if not sent and b"$ " in seen:
                print("PROMPT %.3f" % time.time(), flush=True)
                os.write(fd, b"echo is$((6*7)) $(id -u) $HOME; claude --version\r"); sent = True
        time.sleep(1.5); seen += os.read(fd, 65536)
        os.kill(pid, 9); print(repr(seen[-1500:]))
        """#.write(to: script, atomically: true, encoding: .utf8)
        func prompt(_ id: UUID, _ what: String, since: Date) async throws {
            let launch = try #require(f.terminal(id)?.launch)
            let r = await Subprocess.run(["/usr/bin/python3", script.path, launch.command ?? ""], environment: ProcessInfo.processInfo.environment.merging(launch.env) { $1 }, timeout: 300)
            let out = String(decoding: r.out, as: UTF8.self)
            #expect(out.contains("is42 10001 /home/agent"), "\(out)")
            let at = out.firstMatch(of: #/PROMPT ([0-9.]+)/#).flatMap { Double($0.1) } ?? 0
            print("LIVE", what, Int((at - since.timeIntervalSince1970) * 1000), "ms")
            if what.hasPrefix("image") { print("LIVE", out.suffix(700)) }
        }
        var t = Date()
        var id = m.newSession(agent: .shell, cwd: "/home/agent", host: .some(first.id))
        try await prompt(id, "image, new sandbox, prompt", since: t)
        for n in 1...3 {
            let next = RemoteHost.sandbox(name: "Box \(n)") { $0.agents = agents }
            m.setHosts(m.workspace.settings.hosts + [next])
            t = Date()
            id = m.newSession(agent: .shell, cwd: "/home/agent", host: .some(next.id))
            try await prompt(id, "new sandbox, prompt", since: t)
            s.stop(next.id)
            await waitUntil(timeout: 30) { s.phase(next.id) == .stopped }
            t = Date()
            m.select(id)
            try await prompt(id, "stopped sandbox, prompt", since: t)
            #expect(await s.remove(next.id) == nil)
        }
        #expect(await s.remove(first.id) == nil)
        #expect(try await s.docker().things().isEmpty)
    }

    @Test func aWholeLife() async throws {
        let archive = URL(fileURLWithPath: ProcessInfo.processInfo.environment["CORRAL_LIVE_DOCKER"] ?? "")
        let digest = try LinuxArtifact.digest(archive)
        let f = Fixture { $0.serverBinary = "/bin/true" }, m = f.manager!, s = m.sandboxes
        defer { f.cleanup() }
        // Docker shares the user's folders, so the project is in this checkout.
        let here = try #require(Beneath.real(FileManager.default.currentDirectoryPath))
        let base = URL(fileURLWithPath: here).appendingPathComponent("tmp/live-docker-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: base) }
        for d in ["read", "write, \"odd\"", "write, \"odd\"/below", "copy", "other"] {
            try FileManager.default.createDirectory(at: base.appendingPathComponent(d), withIntermediateDirectories: true)
            try Data("hello".utf8).write(to: base.appendingPathComponent("\(d)/file"))
        }
        let host = RemoteHost.sandbox(name: "Box") {
            $0.agents = []
            $0.folders = [.init(path: base.appendingPathComponent("read").path, access: .read),
                          .init(path: base.appendingPathComponent("write, \"odd\"").path, access: .write),
                          .init(path: base.appendingPathComponent("copy").path, access: .copy)]
        }
        let id = host.id
        var server = digest
        s.servers = { ["aarch64": server] }
        s.archive = { _, dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("server.tar.gz")
            try FileManager.default.copyItem(at: archive, to: file)
            return file
        }
        m.hosts.connects = true
        m.setHosts([host])
        func connected() async { await waitUntil(timeout: 60) { if case .connected = m.hosts.state(id) { true } else { false } } }
        func phase(_ p: SandboxManager.Phase) async { await waitUntil(timeout: 120) { s.phase(id) == p } }

        var t = Date()
        func took(_ what: String) { print("LIVE", what, Int(Date().timeIntervalSince(t) * 1000), "ms"); t = Date() }
        let session = m.newSession(agent: .shell, cwd: "/home/agent", host: .some(id))
        await phase(.running)
        await connected()
        took("first start with its image")

        // What it may.
        #expect(await inspect(id, m, "{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}") == "2147483648 2147483648 2000000000 256")
        #expect(await inspect(id, m, "{{.HostConfig.Privileged}} {{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapAdd}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}} {{.Config.User}}")
            == "false true [] [ALL] [no-new-privileges] 10001:10001")
        #expect(await inspect(id, m, "{{.HostConfig.NetworkMode}}").hasPrefix("container:"))
        #expect(await run(host, m, "id -u; grep -E '^(CapEff|CapBnd|NoNewPrivs)' /proc/self/status | tr -d '\\t'").1 == "10001\nCapEff:0000000000000000\nCapBnd:0000000000000000\nNoNewPrivs:1")
        #expect(await run(host, m, "touch /opt/corral/x || touch /usr/x").0 != 0)
        #expect(await run(host, m, "ls /var/run/docker.sock 2>/dev/null; env | grep -i '^http.*proxy=.'").1 == "")
        #expect(await run(host, m, "find / -xdev -perm /6000 -type f 2>/dev/null | wc -l").1 == "0")
        // Its folders.
        #expect(await run(host, m, "cat ~/Mac/read/file ~/Mac/write*/file ~/copy/file").1 == "hellohellohello")
        #expect(await run(host, m, "echo x > ~/Mac/read/file").0 != 0)
        #expect(await run(host, m, "for f in ~/Mac/write*/file ~/copy/file; do echo changed > \"$f\" || exit; done; echo kept > ~/kept").0 == 0)
        #expect(try String(contentsOf: base.appendingPathComponent("write, \"odd\"/file"), encoding: .utf8) == "changed\n")
        #expect(try String(contentsOf: base.appendingPathComponent("copy/file"), encoding: .utf8) == "hello")
        took("checks")

        // It can't replace a folder it has, and Docker tells which those are.
        for what in ["mv ~/Mac/write* ~/Mac/x", "rm -rf ~/Mac/write*/../read", "mv ~/Mac/read ~/Mac/x", "ln -s /tmp ~/Mac/x"] { #expect(await run(host, m, what + " 2>/dev/null").0 != 0, "\(what)") }
        #expect(try await s.docker().mounted().filter { $0.sandbox == id.uuidString }.map(\.folder) == host.box?.folders.filter { $0.access != .copy })
        #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("read/file").path))
        // Another one gets the very same folder, but none below it.
        func other(_ path: String) async -> SandboxManager.Phase {
            let other = RemoteHost.sandbox(name: "Other") { ($0.agents, $0.folders) = ([], [.init(path: base.appendingPathComponent(path).path, access: .read)]) }
            m.setHosts(m.workspace.settings.hosts + [other])
            s.start(other.id)
            await waitUntil(timeout: 60) { switch s.phase(other.id) { case .running, .failed: true; default: false } }
            let phase = s.phase(other.id)
            #expect(await s.remove(other.id) == nil)
            return phase
        }
        #expect(await other("write, \"odd\"") == .running)
        if case .failed(let why) = await other("write, \"odd\"/below") { #expect(why.contains("lies in")) } else { Issue.record("started") }
        t = Date()

        // No process is left for anything: Restart still works.
        _ = await run(host, m, "for i in $(seq 400); do sleep 600 & done 2>/dev/null; true")
        #expect(await run(host, m, "true").0 != 0, "full")
        t = Date()
        s.restart(id)
        await waitUntil(timeout: 60) { m.live[session] == nil }
        await phase(.running)
        await connected()
        took("restart with all processes taken")
        #expect(await run(host, m, "cat ~/kept").1 == "kept")

        t = Date()
        s.stop(id)
        await phase(.stopped)
        took("stop")
        // A folder that leads somewhere else now: not until it is the one chosen again.
        for folder in ["read", "copy"].map(base.appendingPathComponent) {
            let kept = base.appendingPathComponent("kept")
            try FileManager.default.moveItem(at: folder, to: kept)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: base.appendingPathComponent("other"))
            s.start(id)
            await waitUntil(timeout: 30) { if case .failed = s.phase(id) { true } else { false } }
            if case .failed(let why) = s.phase(id) { #expect(why.contains("leads somewhere else now")) }
            #expect(await inspect(id, m, "{{.State.Running}}") == "false")
            try FileManager.default.removeItem(at: folder)
            try FileManager.default.moveItem(at: kept, to: folder)
        }
        t = Date()
        m.select(session)
        await phase(.running)
        await connected()
        took("start again")

        // No limits, and a new image: a new container with the same home.
        var box = try #require(m.workspace.settings.hosts.first?.box)
        (box.memory, box.processors, box.internet) = (0, 0, .none)
        m.setSandbox(id, box)
        server = String(digest.reversed())
        s.update(id)
        await waitUntil(timeout: 120) { s.outdated.contains(id) && s.phase(id) == .running }
        #expect(m.live[session] != nil, "what runs goes on")
        s.restart(id)
        await waitUntil(timeout: 60) { !s.outdated.contains(id) && s.phase(id) == .running }
        await connected()
        #expect(await inspect(id, m, "{{.HostConfig.Memory}} {{.HostConfig.NanoCpus}} {{.HostConfig.PidsLimit}}") == "0 0 256")
        #expect(await run(host, m, "cat ~/kept ~/copy/file").1 == "kept\nchanged")
        #expect(await run(host, m, "tail -n +2 /proc/net/route").1 == "", "no internet: no way out at all")
        #expect(try await s.docker().things().allSatisfy { $0.name != Docker.netName(id) })
        let use = await s.docker().use([id])
        #expect(use[id]?.memory ?? 0 > 0 && use[id]?.disk != nil)

        #expect(await s.remove(id) == nil)
        #expect(try await s.docker().things().isEmpty)
    }
}
