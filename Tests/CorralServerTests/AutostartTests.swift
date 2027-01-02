@testable import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// The start after a restart, in a folder of the test: nothing is loaded, no login item of this machine is touched.
@Suite(.serialized)
struct AutostartTests {
    final class Home {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cas-\(UInt32.random(in: 0...UInt32.max))")
        let calls = Locked<[[String]]>([])
        /// What the machine's own commands answer, by their first word's name.
        let answers = Locked<[String: (Int32, String)]>([:])
        let blocked = Locked(false)

        init(installed: Bool = true) throws {
            try write(".keep", "")
            if installed {
                try write(".local/share/corral/bin/corral-server", "#!/bin/sh\n")
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path + "/.local/share/corral/bin/corral-server")
            }
        }
        deinit { try? FileManager.default.removeItem(at: url) }

        func write(_ path: String, _ text: String) throws {
            let f = url.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: f)
        }
        func read(_ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }
        func exists(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: url.path + "/" + path)) != nil }

        func start(linux: Bool, _ environment: [String: String] = ["PATH": "/opt/x/bin:/usr/bin"]) -> Autostart {
            var a = Autostart(home: url.path, socket: url.path + "/state/server.sock", environment: environment)
            a.linux = linux
            a.user = "dev"
            a.uid = 501
            a.root = url.path + "/root/"
            a.run = { [calls, answers] command in
                calls.withLock { $0.append(command) }
                let name = (command[0] as NSString).lastPathComponent
                return answers.withLock { $0[name] ?? (0, "") }
            }
            a.isBlocked = { [blocked] _ in blocked.withLock { $0 } }
            return a
        }
    }

    func plist(_ h: Home) throws -> [String: Any] {
        let data = try Data(contentsOf: h.url.appendingPathComponent(Autostart.agentPath))
        return try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    @Test func aMacGetsALaunchAgent() async throws {
        let h = try Home()
        let a = h.start(linux: false, ["PATH": "/opt/x/bin:/usr/bin", "CLAUDE_CONFIG_DIR": "/c & d", "LANG": "de_DE.UTF-8", "ANTHROPIC_API_KEY": "secret",
                                       "SSH_AUTH_SOCK": "/tmp/agent", "XDG_DATA_HOME": "a\nb"])
        #expect(await a.status() == .init())
        try await a.set(true)
        #expect(await a.status() == .init(on: true))
        let p = try plist(h)
        #expect(p["ProgramArguments"] as? [String] == [h.url.path + "/.local/share/corral/bin/corral-server", "--socket", h.url.path + "/state/server.sock"])
        // Only what it needs, never a secret.
        #expect(p["EnvironmentVariables"] as? [String: String] == ["PATH": "/opt/x/bin:/usr/bin", "CLAUDE_CONFIG_DIR": "/c & d", "LANG": "de_DE.UTF-8"])
        // Once at login, never again.
        #expect(Set(p.keys) == ["Label", "ProgramArguments", "EnvironmentVariables", "WorkingDirectory", "RunAtLoad", "ProcessType"])
        #expect(p["RunAtLoad"] as? Bool == true)
        let mode = try FileManager.default.attributesOfItem(atPath: a.file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        // Nothing but looking: no load, no unload.
        #expect(h.calls.withLock { $0.allSatisfy { $0[1] == "print-disabled" } })
        try await a.set(false)
        try await a.set(false)
        #expect(await a.status() == .init() && !h.exists(Autostart.agentPath))
    }

    @Test func theSwitchShowsWhatWasChangedByHandOnAMac() async throws {
        let h = try Home()
        let a = h.start(linux: false)
        try await a.set(true)
        h.answers.withLock { $0["launchctl"] = (0, "disabled services = {\n\t\"\(Autostart.label)\" => disabled\n\t\"x\" => enabled\n}\n") }
        #expect(await a.status() == .init())
        try await a.set(true)
        #expect(h.calls.withLock { $0.last } == ["/bin/launchctl", "enable", "user/501/\(Autostart.label)"])
        h.answers.withLock { $0["launchctl"] = (0, "\t\"\(Autostart.label)\" => enabled\n") }
        #expect(await a.status().on)
        // Turned off in the file: an update leaves it off.
        var p = try plist(h)
        p["Disabled"] = true
        let edited = try PropertyListSerialization.data(fromPropertyList: p, format: .xml, options: 0)
        try edited.write(to: a.file)
        #expect(await !a.status().on)
        a.refresh()
        #expect(try Data(contentsOf: a.file) == edited)
        // Turned off in System Settings: only there can it come back.
        h.blocked.withLock { $0 = true }
        let blocked = await a.status()
        #expect(!blocked.on && blocked.why?.contains("System Settings") == true)
        await #expect(throws: Autostart.Refused.self) { try await a.set(true) }
        try await a.set(false)
        #expect(!h.exists(Autostart.agentPath))
    }

    @Test(arguments: [false, true]) func anUpdateBringsTheFileUpToDate(linux: Bool) async throws {
        let h = try Home()
        try h.write("root/run/systemd/system/x", "")
        try h.write("root/var/lib/systemd/linger/dev", "")
        h.start(linux: linux).refresh()
        #expect(!h.exists(Autostart.agentPath) && !h.exists(Autostart.unitPath))
        try await h.start(linux: linux, ["PATH": "/old"]).set(true)
        let now = h.start(linux: linux, ["PATH": "/new"])
        now.refresh()
        #expect(try Data(contentsOf: now.file) == now.content)
        #expect(h.read(linux ? Autostart.unitPath : Autostart.agentPath)?.contains("/new") == true)
        #expect(await now.status().on)
        // Uninstalled behind its back: said, and nothing is there to start.
        try FileManager.default.removeItem(atPath: now.binary)
        let gone = await now.status()
        #expect(!gone.on && gone.why != nil)
    }

    @Test func linuxGetsAUnit() async throws {
        let h = try Home()
        let a = h.start(linux: true, ["PATH": "/opt/50%/bin:/usr/bin", "XDG_STATE_HOME": "/s \"q\"", "GITHUB_TOKEN": "secret"])
        #expect(await a.status().why?.contains("systemd") == true)
        await #expect(throws: Autostart.Refused.self) { try await a.set(true) }
        try h.write("root/run/systemd/system/x", "")

        // Without lingering: possible where polkit lets the user, else not.
        h.answers.withLock { $0["pkcheck"] = (1, "") }
        #expect(await a.status().why?.contains("administrator") == true)
        h.answers.withLock { $0["pkcheck"] = (0, "") }
        #expect(await a.status() == .init(needsLinger: true))
        await #expect(throws: Autostart.Refused.self) { try await a.set(true) }
        #expect(!h.exists(Autostart.unitPath))

        try h.write("root/var/lib/systemd/linger/dev", "")
        try await a.set(true)
        #expect(await a.status() == .init(on: true))
        let unit = try #require(h.read(Autostart.unitPath)), bin = h.url.path + "/.local/share/corral/bin/corral-server"
        #expect(unit.contains("ExecStart=\"\(bin)\" --socket \"\(h.url.path)/state/server.sock\"\n"))
        #expect(unit.contains("Environment=\"PATH=/opt/50%%/bin:/usr/bin\"\nEnvironment=\"XDG_STATE_HOME=/s \\\"q\\\"\"\n"))
        #expect(!unit.contains("secret") && !unit.contains("Restart"))

        // By hand: `systemctl --user disable`, then mask, then lingering off.
        let want = h.url.appendingPathComponent(Autostart.wantPath)
        try FileManager.default.removeItem(at: want)
        #expect(await a.status() == .init())
        try FileManager.default.removeItem(at: a.file)
        try FileManager.default.createSymbolicLink(atPath: a.file.path, withDestinationPath: "/dev/null")
        #expect(await a.status() == .init())
        try await a.set(true)
        #expect(await a.status().on && h.read(Autostart.unitPath) == unit)
        try FileManager.default.removeItem(atPath: h.url.path + "/root/var/lib/systemd/linger/dev")
        #expect(await a.status() == .init(needsLinger: true))
        try await a.set(false)
        #expect(!h.exists(Autostart.unitPath) && !h.exists(Autostart.wantPath))
    }

    @Test func statusTravels() {
        for s in [Autostart.Status(on: true), .init(needsLinger: true), .init(why: "No.")] { #expect(Autostart.Status(wire: s.wire) == s) }
        #expect(Autostart.Status(wire: nil) == nil && Autostart.Status(wire: ["t": "error"]) == nil)
    }

    /// Of several that start together over a socket a crash left, one stays and the rest step back. (Bound only, so
    /// it never answers: a closed listener may live on for a moment in a child another suite is just forking.)
    @Test func onlyOneServerListens() async throws {
        let h = try Home()
        for round in 0..<300 {
            let path = h.url.path + "/\(round).sock"
            let stale = socket(AF_UNIX, Sys.stream, 0)
            var address = try #require(UnixSocket.address(path))
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(stale, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            close(stale)
            #expect(bound == 0)
            let won = Locked<[Int32]>([])
            DispatchQueue.concurrentPerform(iterations: 8) { _ in
                if let (fd, _) = try? UnixSocket.listen(at: path) { won.withLock { $0.append(fd) } }
            }
            let fds = won.withLock { $0 }
            #expect(fds.count == 1)
            for fd in fds { close(fd) }
        }
    }
}

/// The file's command with the bare environment a login gives it, and the real server.
@Suite(.serialized, .enabled(if: SessionServer.isDarwin && ServerBinary.path != nil))
struct AutostartRunTests {
    @Test func findsTheAgentsStaysAloneAndEnds() async throws {
        let h = try AutostartTests.Home(installed: false)
        let fm = FileManager.default, home = h.url.path
        let bin = h.url.appendingPathComponent(".local/share/corral/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.copyItem(at: try #require(ServerBinary.path), to: bin.appendingPathComponent("corral-server"))
        // An agent only the login shell finds, one only the ssh login's PATH has.
        for (dir, name) in [("shell-bin", "claude"), ("ssh-bin", "codex")] {
            try h.write("\(dir)/\(name)", "#!/bin/sh\n")
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: "\(home)/\(dir)/\(name)")
        }
        for rc in [".zshrc", ".bash_profile"] { try h.write(rc, "export PATH=\"\(home)/shell-bin:$PATH\"\n") }
        let socket = home + "/s/server.sock"
        let bare = ["HOME": home, "USER": NSUserName(), "LOGNAME": NSUserName(), "SHELL": SessionServer.userShell(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                    "TMPDIR": NSTemporaryDirectory()]
        let server = bin.appendingPathComponent("corral-server").path
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }

        // Turned on over the wire, by a server started as over ssh.
        let ssh = bare.merging(["PATH": "\(home)/ssh-bin:/usr/bin:/bin", "CORRAL_SUPPORT_DIR": home + "/s"]) { $1 }
        _ = try Spawn.run(server, ["--socket", socket], env: ssh, newSession: true)
        #expect(await eventually { UnixSocket.answers(socket) })
        let reply = ServerClient.request(["t": Autostart.feature, "on": true], path: socket, timeout: 15)
        #expect(Autostart.Status(wire: reply) == .init(on: true), "\(reply ?? [:])")
        _ = ServerClient.request(["t": "quit"], path: socket)
        #expect(await eventually { !UnixSocket.answers(socket) })

        // The restart: the file's command, twice at the same moment.
        let data = try Data(contentsOf: h.url.appendingPathComponent(Autostart.agentPath))
        let p = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let command = try #require(p["ProgramArguments"] as? [String]), env = try #require(p["EnvironmentVariables"] as? [String: String])
        let args = Array(command.dropFirst()) + ["--idle-exit", "4"]
        let pids = try (0..<2).map { _ in try Spawn.run(command[0], args, env: bare.merging(env) { $1 }, newSession: true) }
        func ended() -> [Int32] {
            pids.compactMap { pid in
                var status: Int32 = 0
                return waitpid(pid, &status, WNOHANG) == pid ? status : nil
            }
        }
        // The second leaves without an error; the first finds both agents.
        var gone: [Int32] = []
        #expect(await eventually { gone += ended(); return gone.count == 1 } && gone == [0])
        #expect(await eventually {
            let agents = ServerClient.request(["t": "hello"], path: socket)?["agents"] as? [String] ?? []
            return agents.contains("claude") && agents.contains("codex")
        })
        // Nothing to do there: it ends by itself, and cleanly.
        #expect(await eventually(20) { gone += ended(); return gone.count == 2 } && gone == [0, 0])
        #expect(!UnixSocket.answers(socket))
    }
}
