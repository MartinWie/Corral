@testable import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// Installing on a host: this Mac (`via` runs what it gets here), with HOME in a temporary folder.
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

    let host = RemoteHost(name: "box", target: "box", via: "exec \"$@\"")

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
        let running: () -> HostInfo? = { if case .connected(let info) = c.shown { return info } else { return nil } }
        #expect(await eventually { running() != nil }, "\(c.shown)")
        #expect(running()?.build == 7 && running()?.app == "9.7")

        // Updating while it runs: swapped in whole, nothing left over, the running server carries on.
        try await installer.install(payload(build: 8)).get()
        #expect(try await installer.probe().get().installed?.build == 8)
        #expect(try fm.contentsOfDirectory(atPath: home.install.path).sorted() == ["bin", "hooks", "share"])
        let list = await withCheckedContinuation { done in c.request(["t": "list"]) { done.resume(returning: $0) } }
        #expect(list?["t"] as? String == "list")

        let starts = Autostart.files.map { home.url.appendingPathComponent($0) }
        for f in starts {
            try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: f.path, contents: Data("x".utf8))
        }

        // Uninstall stops the install's server (its sessions go) and deletes the install; a Mac keeps the rest.
        try await installer.uninstall().get()
        #expect(!fm.fileExists(atPath: home.install.path))
        #expect(starts.allSatisfy { !fm.fileExists(atPath: $0.path) })
        #expect(await eventually { !UnixSocket.answers(socket) })
        #expect(try await installer.probe().get().installed == nil)
    }

    #if os(macOS)
    @Test func installsOnlyPinnedCompressedLinuxPackage() async throws {
        let home = try Home(), fm = FileManager.default
        let app = home.url.appendingPathComponent("Test.app"), contents = app.appendingPathComponent("Contents")
        let resources = contents.appendingPathComponent("Resources")
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "test.corral.artifact", "CFBundlePackageType": "APPL", "CFBundleVersion": "7", "CFBundleShortVersionString": "9.7"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = try #require(Bundle(url: app)), platform = "linux-x86_64"
        let pin = resources.appendingPathComponent(platform + ".sha256")
        let archive = home.url.appendingPathComponent("Corral-\(platform).tar.gz")
        let tree = home.url.appendingPathComponent("tree")
        for dir in ["bin", "share"] { try fm.createDirectory(at: tree.appendingPathComponent(dir), withIntermediateDirectories: true) }
        let server = tree.appendingPathComponent("bin/corral-server")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: server)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        try JSONEncoder().encode(InstallManifest(build: 7, version: "9.7")).write(to: tree.appendingPathComponent("bin/VERSION"))
        let tar = await Subprocess.run(["/usr/bin/tar", "-czf", archive.path, "-C", tree.path, "."], environment: [:], timeout: 10)
        #expect(tar.status == 0)
        let installer = HostInstaller(host: host, environment: home.environment)
        try String(repeating: "0", count: 64).write(to: pin, atomically: true, encoding: .utf8)
        let corrupt = await installer.installLinux(platform: platform, bundle: bundle) { _, d in (try? fm.copyItem(at: archive, to: d)) != nil }
        guard case .failure(.failed(let message)) = corrupt else { Issue.record("accepted corrupt package"); return }
        #expect(message.contains("Checksum mismatch"))
        #expect(!fm.fileExists(atPath: home.install.path))
        try LinuxArtifact.digest(archive).write(to: pin, atomically: true, encoding: .utf8)
        let served = home.url.appendingPathComponent("served.tar.gz")
        try fm.moveItem(at: archive, to: served)
        // A partial transfer, even of a plausible archive, must not reach the host or leave its private copy.
        var stage: URL?
        let interrupted = await installer.installLinux(platform: platform, bundle: bundle) { _, destination in
            stage = destination.deletingLastPathComponent()
            try? Data([0x1f, 0x8b]).write(to: destination)
            return false
        }
        guard case .failure = interrupted else { Issue.record("installed partial download"); return }
        #expect(!fm.fileExists(atPath: try #require(stage).path))
        let oversized = await installer.installLinux(platform: platform, bundle: bundle) { _, destination in
            stage = destination.deletingLastPathComponent()
            guard fm.createFile(atPath: destination.path, contents: nil), let f = try? FileHandle(forWritingTo: destination) else { return false }
            defer { try? f.close() }
            return (try? f.truncate(atOffset: UInt64(LinuxArtifact.limit + 1))) != nil
        }
        guard case .failure(.failed(let why)) = oversized else { Issue.record("installed oversized download"); return }
        #expect(why.contains("Couldn't prepare"))
        #expect(!fm.fileExists(atPath: try #require(stage).path))
        #expect(!fm.fileExists(atPath: home.install.path))
        fm.createFile(atPath: archive.path, contents: nil)
        let oversizedLocal = try FileHandle(forWritingTo: archive)
        try oversizedLocal.truncate(atOffset: UInt64(LinuxArtifact.limit + 1))
        try oversizedLocal.close()
        // An oversized one beside the app is skipped too.
        var fetched = false
        let local = await installer.installLinux(platform: platform, bundle: bundle) { _, _ in fetched = true; return false }
        guard case .failure(.failed(let localError)) = local else { Issue.record("installed oversized adjacent archive"); return }
        #expect(fetched && localError.contains("Couldn't fetch"))
        #expect(!fm.fileExists(atPath: home.install.path))
        // A test build's own copy needs no release.
        let inside = resources.appendingPathComponent("linux-servers/\(archive.lastPathComponent)")
        try fm.createDirectory(at: inside.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: served, to: inside)
        fetched = false
        try await installer.installLinux(platform: platform, bundle: bundle) { _, _ in fetched = true; return false }.get()
        #expect(!fetched && fm.fileExists(atPath: home.install.path))
        try fm.removeItem(at: home.install)
        // Another build's inside is no better than one beside it.
        try Data("stale".utf8).write(to: inside)
        // A stale archive beside the app (an older local build) is skipped: the release's is fetched.
        try fm.removeItem(at: archive)
        try Data("stale".utf8).write(to: archive)
        try await installer.installLinux(platform: platform, bundle: bundle) { url, destination in
            stage = destination.deletingLastPathComponent()
            #expect(url == "https://github.com/MartinWie/Corral/releases/download/v9.7/Corral-linux-x86_64.tar.gz")
            return (try? fm.copyItem(at: served, to: destination)) != nil
        }.get()
        #expect(!fm.fileExists(atPath: try #require(stage).path))
        #expect(try await installer.probe().get().installed == InstallManifest(build: 7, version: "9.7"))
    }
    #endif

    @Test func competingPromotionWaitsAndInterruptedPromotionRollsBack() async throws {
        let home = try Home(), fm = FileManager.default
        let installer = HostInstaller(host: host, environment: home.environment)
        func fixture(_ build: Int) throws -> HostInstaller.Payload {
            let marker = home.url.appendingPathComponent("marker-\(build)")
            try Data("\(build)".utf8).write(to: marker)
            return .init(files: [(URL(fileURLWithPath: "/usr/bin/true"), "bin/corral-server"), (marker, "share/build")],
                         manifest: .init(build: build, version: "1"))
        }
        try await installer.install(fixture(1)).get()
        // Stop the updater between its two promotions. A competing invalid archive must wait,
        // then recover the killed updater's journal before attempting extraction.
        let mv = home.url.appendingPathComponent("mv"), ready = home.url.appendingPathComponent("ready")
        try Data("#!/bin/sh\ncase $1 in */new/bin) touch \"$HOME/ready\"; sleep 15;; esac\nexec /bin/mv \"$@\"\n".utf8).write(to: mv)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mv.path)
        var env = home.environment; env["PATH"] = home.url.path + ":/usr/bin:/bin"
        let paused = HostInstaller(host: host, environment: env), second = try fixture(2)
        let update = Task { await paused.install(second) }
        defer { update.cancel() }
        try #require(await eventually { fm.fileExists(atPath: ready.path) })
        let invalid = home.url.appendingPathComponent("truncated")
        try Data([0x1f, 0x8b]).write(to: invalid)
        let blocked = await installer.installArchive(invalid, timeout: 0.3)
        guard case .failure(.failed("The host took too long")) = blocked else { Issue.record("competing install did not wait: \(blocked)"); return }
        update.cancel(); _ = await update.value
        let retry = await installer.installArchive(invalid, timeout: 5)
        guard case .failure = retry else { Issue.record("accepted truncated archive"); return }
        #expect(try await installer.probe().get().installed?.build == 1)
        #expect(try String(contentsOf: home.install.appendingPathComponent("share/build"), encoding: .utf8) == "1")
        #expect(try fm.contentsOfDirectory(atPath: home.install.path).sorted() == ["bin", "hooks", "share"])
        // A normal promotion failure rolls back immediately, without a retry.
        try Data("#!/bin/sh\ncase $1 in */new/bin) exit 33;; esac\nexec /bin/mv \"$@\"\n".utf8).write(to: mv)
        guard case .failure = await paused.install(second) else { Issue.record("accepted failed rename"); return }
        #expect(try await installer.probe().get().installed?.build == 1)
        #expect(try String(contentsOf: home.install.appendingPathComponent("share/build"), encoding: .utf8) == "1")
        #expect(try fm.contentsOfDirectory(atPath: home.install.path).sorted() == ["bin", "hooks", "share"])
        try await installer.install(second).get()
        #expect(try await installer.probe().get().installed?.build == 2)
    }

    /// A way in that only writes down what it is to run: every script arrives there whole, and nothing of it happens here.
    @Test func everyScriptGoesThroughTheWayIn() async throws {
        let home = try Home(), fm = FileManager.default, part = home.url.appendingPathComponent("part")
        try Data("x".utf8).write(to: part)
        let away = try Home(), log = home.url.appendingPathComponent("log")
        let recorder = RemoteHost(name: "box", target: "box", via: "printf '%s\\0' \"$#\" \"$@\" >> \(shellQuote(log.path)); cat > /dev/null")
        let installer = HostInstaller(host: recorder, environment: away.environment)
        func ran() throws -> [String] {
            defer { try? fm.removeItem(at: log) }
            return String(decoding: try Data(contentsOf: log), as: UTF8.self).split(separator: "\0").map(String.init)
        }
        let probed = await installer.probe()
        #expect((try? probed.get()) == nil)
        #expect(try ran().prefix(3) == ["3", "sh", "-c"])
        try await installer.install(.init(files: [(URL(fileURLWithPath: "/usr/bin/true"), "bin/corral-server"), (part, "share/part")], manifest: .init(build: 1, version: "1"))).get()
        let install = try ran()
        #expect(install.prefix(3) == ["3", "sh", "-c"] && install.last?.contains("hooks install") == true)
        try await installer.uninstall().get()
        #expect(try ran().last?.contains("pkill") == true)
        try await installer.enableLinger().get()
        #expect(try ran().last == "loginctl enable-linger")
        #expect(try fm.contentsOfDirectory(atPath: away.url.path).isEmpty)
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

    /// A system too old for it: said plainly, and the server that works there stays.
    @Test func aServerThatDoesNotStartThereIsNotInstalled() async throws {
        let home = try Home()
        let installer = HostInstaller(host: host, environment: home.environment)
        func payload(_ build: Int, _ script: String) throws -> HostInstaller.Payload {
            let server = home.url.appendingPathComponent("server-\(build)"), part = home.url.appendingPathComponent("part")
            try Data("#!/bin/sh\n\(script)\n".utf8).write(to: server)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
            try Data("x".utf8).write(to: part)
            return .init(files: [(server, "bin/corral-server"), (part, "share/part")], manifest: .init(build: build, version: "1"))
        }
        try await installer.install(payload(1, "exit 0")).get()
        let old = "echo \"$0: libc.so.6: version 'GLIBC_2.38' not found (required by $0)\" >&2; exit 1"
        let result = await installer.install(try payload(2, old))
        guard case .failure(let why) = result else { Issue.record("installed"); return }
        #expect(why == .failed(HostInstaller.cantStart))
        #expect(try await installer.probe().get().installed?.build == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: home.install.path).sorted() == ["bin", "hooks", "share"])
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
