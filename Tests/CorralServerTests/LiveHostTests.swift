@testable import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A real host over ssh (the release check for remote servers), only with
/// `CORRAL_LIVE_HOST=user@host` and optionally `CORRAL_LIVE_KEY=<private key>`, `CORRAL_LIVE_PORT`.
/// Installs the server built for the host (macOS: this build's; Linux: `dist/linux-<arch>` from
/// scripts/build-linux.sh) and works a session through a pane, all in a sandboxed HOME there
/// (`sandbox`, removed afterwards): the user's own install, server and sessions are never touched.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_HOST"] != nil))
struct LiveHostTests {
    let env = ProcessInfo.processInfo.environment

    static let sandbox = ".cache/corral-live-test"
    /// The user's install and the servers outside the sandbox (with how long they've run).
    static let realState = "ls -l --time-style=+%s ~/.local/share/corral/bin 2>/dev/null; cat ~/.local/share/corral/bin/VERSION 2>/dev/null; "
        + "ps -eo pid,lstart,args | grep '[c]orral-server' | grep -v corral-live-test | grep -v ' stdio' | sort"
    static let removeSandbox = "pkill -f '[c]orral-server --socket .*/corral-live-test/'; sleep 1; rm -rf \"$HOME/\(sandbox)\""

    var login: RemoteHost {
        RemoteHost(name: "live", target: env["CORRAL_LIVE_HOST"] ?? "", identityFile: env["CORRAL_LIVE_KEY"],
                   port: env["CORRAL_LIVE_PORT"].flatMap(Int.init))
    }

    var host: RemoteHost {
        var h = login
        h.sandboxHome = Self.sandbox
        return h
    }

    /// Runs `script` in the real login (only to look at, and to remove the sandbox).
    func onHost(_ script: String) async -> String {
        String(decoding: await Subprocess.run(login.command(running: script), environment: env, timeout: 30).out, as: UTF8.self)
    }


    func ask(_ c: HostConnection, _ m: [String: Any]) async -> [String: Any]? {
        await withCheckedContinuation { done in c.request(m, timeout: 20) { done.resume(returning: $0) } }
    }

    /// What goes to a host of `platform`, from this checkout.
    func payload(_ platform: String) throws -> HostInstaller.Payload {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let share = root.appendingPathComponent("vendor/ghostty-out/share")
        let bin = platform == "darwin-arm64" ? try #require(ServerBinary.path).deletingLastPathComponent()
            : root.appendingPathComponent("dist/\(platform)")
        return .standard(server: bin.appendingPathComponent("corral-server"), hook: bin.appendingPathComponent("corral-hook"),
                         ghostty: share.appendingPathComponent("ghostty"), terminfo: share.appendingPathComponent("terminfo"),
                         manifest: InstallManifest(build: 0, version: "live-test"))
    }

    @Test func installsConnectsAndRunsASession() async throws {
        let before = await onHost(Self.realState)
        _ = await onHost(Self.removeSandbox)
        let installer = HostInstaller(host: host, environment: env)
        let probe = try await installer.probe().get()
        let platform = try #require(probe.platform, "\(probe)")
        if case .failure(let f) = await installer.install(try payload(platform)) { Issue.record("install: \(f)"); return }
        #expect(try await installer.probe().get().installed?.version == "live-test")

        let relay = NSTemporaryDirectory() + "clive-\(UInt32.random(in: 0...UInt32.max)).sock"
        let c = HostConnection(host: host, relay: relay, environment: env)
        c.start()
        defer { c.stop() }
        #expect(await eventually(30, every: .milliseconds(50)) { if case .connected = c.state { return true } else { return false } }, "\(c.state)")
        guard case .connected(let info) = c.state else { return }
        // Nothing goes to a server outside the sandbox: its socket must be the sandbox's.
        let isolated = await onHost("test -S \"$HOME/\(Self.sandbox)/.local/state/corral/server.sock\" && echo isolated")
        guard isolated.contains("isolated") else {
            Issue.record("the server isn't the sandbox's: stopping before any request")
            return
        }
        #expect(info.os == probe.os && !info.home.isEmpty)

        // The login shell with Ghostty's integration and terminfo, as a remote pane gets it.
        let spawned = await ask(c, ["t": "spawn", "terminal": [:] as [String: Any], "cols": 100, "rows": 30])
        let id = (spawned?["session"] as? String).flatMap(UUID.init(uuidString:))
        let session = try #require(id, "\(spawned ?? [:])")
        let pane = try Pane(binary: try #require(ServerBinary.path), socket: relay, session: session, cols: 100, rows: 30)
        pane.type("echo live-$((6*7)); infocmp -x xterm-ghostty >/dev/null && echo terminfo-ok\r")
        #expect(pane.until(timeout: 20) { $0.contains("live-42") })
        #expect(pane.until(timeout: 10) { $0.contains("terminfo-ok") }, "\(pane.text.suffix(400))")
        pane.type("stty size\r")
        #expect(pane.until(timeout: 10) { $0.contains("30 100") })
        let fg = await ask(c, ["t": "foreground", "session": session.uuidString])
        #expect(fg?["agent"] as? String == "shell", "\(fg ?? [:])")

        // The gate: the connection drops (sleep, network), the session runs on, a new one attaches to it.
        pane.type("x=kept-$((2*21)); echo set-$x\r")
        #expect(pane.until(timeout: 10) { $0.contains("set-kept-42") })
        await withCheckedContinuation { done in c.stop { done.resume() } }
        c.start()
        #expect(await eventually(30, every: .milliseconds(50)) { if case .connected = c.state { return true } else { return false } }, "\(c.state)")
        let list = await ask(c, ["t": "list"])
        #expect((list?["sessions"] as? [[String: Any]])?.contains { $0["session"] as? String == session.uuidString && $0["alive"] as? Bool == true } == true,
                "\(list ?? [:])")
        let back = try Pane(binary: try #require(ServerBinary.path), socket: relay, session: session, cols: 100, rows: 30)
        back.type("echo $x\r")
        #expect(back.until(timeout: 20) { $0.contains("kept-42") }, "\(back.text.suffix(400))")
        // Ended before the connection stops (a deferred request would go after it and be lost).
        let closed = await ask(c, ["t": "close", "session": session.uuidString])
        #expect(closed != nil)
        _ = await ask(c, ["t": "quit"])
        _ = await onHost(Self.removeSandbox)

        // Everything stayed in the sandbox: the real install and the servers running there are as they were.
        let after = await onHost(Self.realState)
        #expect(after == before, "before: \(before)\nafter: \(after)")
    }
}
