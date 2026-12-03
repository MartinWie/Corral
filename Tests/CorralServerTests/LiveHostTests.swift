import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A real host over ssh (the release check for remote servers), only with
/// `CORRAL_LIVE_HOST=user@host` and optionally `CORRAL_LIVE_KEY=<private key>`, `CORRAL_LIVE_PORT`.
/// Installs the server built for the host (macOS: this build's; Linux: `dist/linux-<arch>` from
/// scripts/build-linux.sh) into its `RemoteHost.installDir`, then works a session through a pane.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_HOST"] != nil))
struct LiveHostTests {
    let env = ProcessInfo.processInfo.environment

    var host: RemoteHost {
        RemoteHost(name: "live", target: env["CORRAL_LIVE_HOST"] ?? "", identityFile: env["CORRAL_LIVE_KEY"],
                   port: env["CORRAL_LIVE_PORT"].flatMap(Int.init))
    }

    func eventually(_ timeout: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
        return condition()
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
        let installer = HostInstaller(host: host, environment: env)
        let probe = try await installer.probe().get()
        let platform = try #require(probe.platform, "\(probe)")
        if case .failure(let f) = await installer.install(try payload(platform)) { Issue.record("install: \(f)"); return }
        #expect(try await installer.probe().get().installed?.version == "live-test")

        let relay = NSTemporaryDirectory() + "clive-\(UInt32.random(in: 0...UInt32.max)).sock"
        let c = HostConnection(host: host, relay: relay, environment: env)
        c.start()
        defer { c.stop() }
        #expect(await eventually { if case .connected = c.state { return true } else { return false } }, "\(c.state)")
        guard case .connected(let info) = c.state else { return }
        #expect(info.os == probe.os && !info.home.isEmpty)

        // The login shell with Ghostty's integration and terminfo, as a remote pane gets it.
        let spawned = await ask(c, ["t": "spawn", "terminal": [:] as [String: Any], "cols": 100, "rows": 30])
        let id = (spawned?["session"] as? String).flatMap(UUID.init(uuidString:))
        let session = try #require(id, "\(spawned ?? [:])")
        defer { c.request(["t": "close", "session": session.uuidString]) { _ in } }
        let pane = try Pane(binary: try #require(ServerBinary.path), socket: relay, session: session, cols: 100, rows: 30)
        pane.type("echo live-$((6*7)); infocmp -x xterm-ghostty >/dev/null && echo terminfo-ok\r")
        #expect(pane.until(timeout: 20) { $0.contains("live-42") })
        #expect(pane.until(timeout: 10) { $0.contains("terminfo-ok") }, "\(pane.text.suffix(400))")
        pane.type("stty size\r")
        #expect(pane.until(timeout: 10) { $0.contains("30 100") })
        let fg = await ask(c, ["t": "foreground", "session": session.uuidString])
        #expect(fg?["agent"] as? String == "shell", "\(fg ?? [:])")
    }
}
