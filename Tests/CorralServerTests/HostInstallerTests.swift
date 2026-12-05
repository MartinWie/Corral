import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// Installing on a host, run here (`via`) with HOME in a temporary folder.
@MainActor
// Packs with macOS bsdtar: the installer runs in the app.
@Suite(.serialized, .enabled(if: SessionServer.isDarwin))
struct HostInstallerTests {
    final class Home {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("chi-\(UInt32.random(in: 0...UInt32.max))")
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
        var environment: [String: String] {
            var e = ProcessInfo.processInfo.environment
            e["HOME"] = url.path
            // The installer adds Claude hooks: never to this Mac's own config.
            e["CLAUDE_CONFIG_DIR"] = nil
            e["XDG_STATE_HOME"] = nil
            return e
        }
        var install: URL { url.appendingPathComponent(".local/share/corral") }
    }

    let host = RemoteHost(name: "box", target: "box", via: "unused")

    func payload(build: Int) throws -> HostInstaller.Payload {
        let server = try #require(ServerBinary.path), hook = try #require(ServerBinary.named("corral-hook"))
        let ghostty = URL(fileURLWithPath: try #require(RemoteReadyTests.resources))
        return .standard(server: server, hook: hook, ghostty: ghostty, terminfo: ghostty.deletingLastPathComponent().appendingPathComponent("terminfo"),
                         manifest: InstallManifest(build: build, version: "9.\(build)"))
    }


    @Test(.enabled(if: RemoteReadyTests.resources != nil)) func installsThenUpdatesUnderARunningServer() async throws {
        let home = try Home()
        let fm = FileManager.default
        let installer = HostInstaller(host: host, environment: home.environment)
        let fresh = try await installer.probe().get()
        #expect(fresh.os == "darwin" && fresh.arch == "arm64" && fresh.supported && fresh.installed == nil)

        try await installer.install(payload(build: 7)).get()
        #expect(try await installer.probe().get().installed == InstallManifest(build: 7, version: "9.7"))
        for path in ["bin/corral-server", "bin/corral-hook"] {
            #expect(fm.isExecutableFile(atPath: home.install.appendingPathComponent(path).path), "\(path)")
        }
        for path in ["share/ghostty/shell-integration/zsh", "share/terminfo"] {
            #expect(fm.fileExists(atPath: home.install.appendingPathComponent(path).path), "\(path)")
        }

        // The installed server answers and says what it came with.
        let socket = NSTemporaryDirectory() + "chi-\(UInt32.random(in: 0...UInt32.max)).sock"
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        let c = HostConnection(host: RemoteHost(name: "box", target: "box", via: "exec \"$HOME/.local/share/corral/bin/corral-server\" stdio --socket '\(socket)'"),
                               environment: home.environment)
        c.start()
        defer { c.stop() }
        let running: () -> HostInfo? = { if case .connected(let info) = c.state { return info } else { return nil } }
        #expect(await eventually { running() != nil }, "\(c.state)")
        #expect(running()?.build == 7 && running()?.app == "9.7")

        // Updating while it runs: swapped in whole, nothing left over, the running server carries on.
        try await installer.install(payload(build: 8)).get()
        #expect(try await installer.probe().get().installed?.build == 8)
        #expect(try fm.contentsOfDirectory(atPath: home.install.path).sorted() == ["bin", "hooks", "share"])
        let list = await withCheckedContinuation { done in c.request(["t": "list"]) { done.resume(returning: $0) } }
        #expect(list?["t"] as? String == "list")

        // Uninstall stops the install's server (its sessions go) and deletes the install; a Mac keeps the rest.
        try await installer.uninstall().get()
        #expect(!fm.fileExists(atPath: home.install.path))
        #expect(await eventually { !UnixSocket.answers(socket) })
        #expect(try await installer.probe().get().installed == nil)
    }

    @Test func aMissingFileIsNeverSent() async throws {
        let home = try Home()
        let payload = HostInstaller.Payload(files: [(URL(fileURLWithPath: "/nonexistent/corral-server"), "bin/corral-server")],
                                            manifest: InstallManifest(build: 1, version: "1"))
        let result = await HostInstaller(host: host, environment: home.environment).install(payload)
        guard case .failure(let failure) = result else { Issue.record("installed"); return }
        #expect(failure == .failed("This Corral lacks bin/corral-server"))
        #expect(!FileManager.default.fileExists(atPath: home.install.path))
    }

    @Test func aFailedInstallSaysWhy() async throws {
        let home = try Home()
        FileManager.default.createFile(atPath: home.url.appendingPathComponent(".local").path, contents: nil)
        let payload = HostInstaller.Payload(files: [(URL(fileURLWithPath: "/bin/echo"), "bin/corral-server")], manifest: InstallManifest(build: 1, version: "1"))
        let result = await HostInstaller(host: host, environment: home.environment).install(payload)
        guard case .failure(.failed(let why)) = result else { Issue.record("\(result)"); return }
        #expect(why.contains("Not a directory") || why.contains("File exists"), "\(why)")
    }
}
