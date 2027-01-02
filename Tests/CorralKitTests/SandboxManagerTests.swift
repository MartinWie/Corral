@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// A sandbox's life, with a made-up Docker and a made-up server in it.
@MainActor
@Suite(.serialized) struct SandboxManagerTests {
    @MainActor struct Setup {
        let f: Fixture, fake: FakeDocker, host: RemoteHost
        var m: SessionManager { f.manager }
        var s: SandboxManager { m.sandboxes }
        var id: UUID { host.id }
        var box: SandboxSettings? { m.workspace.settings.hosts.first { $0.id == id }?.box }

        init(_ change: (inout SandboxSettings) -> Void = { _ in }) throws {
            f = Fixture { $0.serverBinary = "/bin/true" }
            fake = try FakeDocker(in: f.dir)
            host = RemoteHost.sandbox(name: "Box", change)
            wire()
            m.setHosts([host])
        }

        func wire() {
            let (fake, dir) = (fake, f.dir)
            s.docker = { fake.docker(dir) }
            s.servers = { ["aarch64": "a"] }
            s.archive = { _, temp in
                try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
                let file = temp.appendingPathComponent("server.tar.gz")
                try Data("server".utf8).write(to: file)
                return file
            }
            m.hosts.connects = true
        }

        func session() -> UUID { m.newSession(agent: .claude, cwd: "/home/agent", host: .some(id)) }
        func until(_ phase: SandboxManager.Phase) async { await waitUntil { s.phase(id) == phase } }
        func connected() async { await waitUntil { if case .connected = m.hosts.state(id) { true } else { false } } }
    }

    @Test func theFirstSessionMakesAndStartsIt() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        #expect(s.fake.log.isEmpty, "nothing starts by itself")
        #expect(s.m.hosts.state(s.id) == .stopped)
        let id = s.session()
        #expect(s.f.terminal(id)?.launch.command?.contains("Starting Box") == true, "its terminal says so")
        await s.until(.running)
        await s.connected()
        #expect(s.fake.got("build").count == 2 && s.fake.got("container", "create").count == 1, "its image and its helper's")
        _ = s.session()
        #expect(s.fake.got("container", "start").count == 1)
        #expect(!s.s.outdated.contains(s.id))
    }

    @Test func stopKeepsItsSessionsForLater() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        let id = s.session()
        await s.connected()
        s.s.stop(s.id)
        await s.until(.stopped)
        #expect(s.m.live[id] == nil && s.m.isPendingRestore(id))
        #expect(s.m.hosts.state(s.id) == .stopped)
        s.m.pumpRestores()
        #expect(s.m.isPendingRestore(id), "nothing starts it again by itself")
        s.m.select(id)
        #expect(s.m.live[id] != nil)
        await s.until(.running)
        #expect(s.fake.got("volume", "create").count == 1)
    }

    @Test func restartBringsItsSessionsBack() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        let id = s.session(), other = s.session()
        await s.connected()
        let before = s.m.live[id]?.terminal
        s.s.restart(s.id)
        await waitUntil { s.fake.got("container", "start").count == 2 && s.m.live[id] != nil && s.m.live[other] != nil }
        await s.connected()
        #expect(s.m.live[id]?.terminal !== before)
        #expect(s.fake.got("container", "stop").count == 1)
    }

    @Test func stopsWhenNothingRanInItForAWhile() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        var now = Date()
        s.s.now = { now }
        let id = s.session()
        await s.connected()
        now += 3600
        s.s.due()
        #expect(s.s.phase(s.id) == .running, "a session is open there")
        s.m.close(id)
        now += 29 * 60
        s.s.due()
        #expect(s.s.phase(s.id) == .running)
        now += 2 * 60
        s.s.due()
        await s.until(.stopped)
        #expect(s.fake.got("container", "stop").count == 1)
    }

    @Test func oneForASessionGoesAWeekAfterIt() async throws {
        let s = try Setup { $0.keep = .session }
        defer { s.f.cleanup() }
        var now = Date()
        s.s.now = { now }
        #expect(s.box?.closedAt == nil, "not before it had one")
        let id = s.session()
        await s.connected()
        s.m.close(id)
        await waitUntil { s.box?.closedAt != nil }
        let again = s.session()
        #expect(s.box?.closedAt == nil)
        s.m.close(again)
        await waitUntil { s.box?.closedAt != nil }
        s.s.stop(s.id)
        await s.until(.stopped)
        now += 6 * 86400
        s.s.due()
        #expect(s.box != nil)
        now += 2 * 86400
        s.s.due()
        await waitUntil { s.box == nil && s.fake.names(.volume).isEmpty && s.fake.names(.container).isEmpty }
    }

    @Test func afterARestartOnlyWhatRunsIsUsed() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        let id = s.session()
        await s.connected()
        s.m.prepareForTermination()
        s.f.makeManager()
        s.wire()
        s.m.start()
        await waitUntil { s.m.live[id] != nil }
        #expect(s.fake.got("container", "start").count == 1, "it still ran")

        try s.fake.ends(s.id)
        s.m.prepareForTermination()
        s.f.makeManager()
        s.wire()
        s.m.start()
        await s.until(.stopped)
        #expect(s.m.isPendingRestore(id) && s.fake.got("container", "start").count == 1)
    }

    @Test func whatEndsOutsideIsNoticed() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        let id = s.session()
        await s.connected()
        // Docker doesn't answer: that isn't "stopped".
        try s.fake.fail("container", nil)
        try s.fake.fail("container inspect", "Error response from daemon: timeout")
        await withCheckedContinuation { done in s.s.look { done.resume() } }
        #expect(s.m.live[id] != nil && s.s.phase(s.id) == .running)
        try s.fake.fail("*", nil)
        try s.fake.ends(s.id, outOfMemory: true)
        await withCheckedContinuation { done in s.s.look { done.resume() } }
        guard case .failed(let why) = s.s.phase(s.id) else { Issue.record("\(s.s.phase(s.id))"); return }
        #expect(why.contains("memory") && s.m.isPendingRestore(id))
        await waitUntil { s.fake.names(.container) == [Docker.name(s.id)] && s.fake.names(.network).isEmpty }
        #expect(s.s.phase(s.id) == .failed(why), "its helper ends, and it still says why")
    }

    @Test func aStartThatFailsSaysWhy() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        try s.fake.fail("*", "Cannot connect to the Docker daemon at unix:///x. Is the docker daemon running?")
        let id = s.session()
        await s.until(.failed(Docker.Failure.off.text))
        #expect(s.s.waits(id)?.id == s.id, "its page says so")
        #expect(!s.m.hosts.awake.contains(s.id))
        if case .needsInstall = s.m.hosts.state(s.id) { Issue.record("not the server's fault") }
        try s.fake.fail("*", nil)
        let waiting = s.m.live[id]?.terminal
        s.m.select(id)
        await s.until(.running)
        #expect(s.m.live[id]?.terminal === waiting && waiting != nil, "its terminal goes on waiting")
    }

    @Test func aRestartThatFailsSaysSo() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        _ = s.session()
        await s.connected()
        try s.fake.fail("container stop", "Error response from daemon: stuck")
        s.s.restart(s.id)
        await waitUntil { if case .failed(let why) = s.s.phase(s.id) { why.contains("stuck") } else { false } }
        #expect(s.fake.got("container", "start").count == 1)
    }

    /// This Mac comes into a network with public addresses while one runs.
    @Test func aNewNetworkIsBlockedToo() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        var own: [String] = []
        s.s.networks = { own }
        s.s.start(s.id)
        await s.until(.running)
        func blocks() -> [[String]] { s.fake.log.filter { $0.contains("/corral/block") }.map { Array($0.suffix(from: 4)) } }
        s.m.hosts.onNetwork()
        own = ["141.20.0.0/21"]
        s.m.hosts.onNetwork()
        await waitUntil { blocks().count == 1 }
        s.m.hosts.onNetwork()
        own = ["141.20.0.0/21", "9.8.7.6/32"]
        s.m.hosts.onNetwork()
        await waitUntil { blocks().count == 2 }
        #expect(blocks() == [["141.20.0.0/21"], ["9.8.7.6/32"]], "each once")
        try s.fake.ends(s.id, name: Docker.netName(s.id))
        await withCheckedContinuation { done in s.s.look { done.resume() } }
        #expect(s.s.cut == [s.id] && s.s.phase(s.id) == .running)
        s.s.restart(s.id)
        await waitUntil { s.s.cut.isEmpty && s.s.phase(s.id) == .running }
        #expect(s.fake.got("container", "run").last?.suffix(2) == ["141.20.0.0/21", "9.8.7.6/32"])
    }

    @Test func aBuildCanBeStopped() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        try s.fake.slowBuild(true)
        _ = s.session()
        await s.until(.building(.init(at: 2, of: 2)))
        s.s.cancel(s.id)
        await s.until(.stopped)
        #expect(s.fake.names(.image).isEmpty && s.fake.names(.container).isEmpty)
    }

    @Test func aNewImageWaitsUntilNothingRuns() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        let id = s.session()
        await s.connected()
        s.s.servers = { ["aarch64": "b"] }
        s.s.update(s.id)
        await waitUntil { s.fake.got("build").count == 3 && s.s.outdated.contains(s.id) && s.s.phase(s.id) == .running }
        #expect(s.m.live[id] != nil && s.fake.got("container", "create").count == 1)
        s.s.restart(s.id)
        await waitUntil { s.fake.got("container", "create").count == 2 && s.s.phase(s.id) == .running && s.fake.names(.image).count == 2 }
        #expect(!s.s.outdated.contains(s.id))
        #expect(s.fake.got("volume", "create").count == 1 && s.fake.got("volume", "rm").isEmpty, "its home stays")
    }

    @Test func removeLeavesNothing() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        try s.fake.put(.volume, "database")
        let id = s.session()
        await s.connected()
        try s.fake.fail("volume rm", "Error response from daemon: busy")
        #expect(await s.s.remove(s.id)?.text.contains("busy") == true)
        #expect(s.box != nil, "it stays until it is gone")
        try s.fake.fail("*", nil)
        #expect(await s.s.remove(s.id) == nil)
        #expect(s.fake.names(.container).isEmpty && s.fake.names(.image).isEmpty && s.fake.names(.volume) == ["database"])
        #expect(s.m.workspace.settings.hosts.isEmpty && s.m.workspace.sessions[id] == nil)
        #expect(s.m.workspace.settings.formerSandboxes.isEmpty && s.m.workspace.settings.formerHosts.isEmpty)
        #expect(s.s.phases.isEmpty)
    }

    @Test func leftoversAreShownAndRemoved() async throws {
        let s = try Setup()
        defer { s.f.cleanup() }
        _ = s.session()
        await s.connected()
        s.s.forget(s.id)
        try s.fake.put(.container, "theirs")
        try s.fake.put(.volume, "another", labels: ["dev.corral.sandbox": UUID().uuidString, "dev.corral.owner": "another"])
        await withCheckedContinuation { done in s.s.look { done.resume() } }
        #expect(s.s.leftovers.map(\.kind) == [.container, .container, .network, .volume])
        #expect(await s.s.removeLeftovers(s.s.leftovers) == nil)
        #expect(s.s.leftovers.isEmpty)
        #expect(s.fake.names(.image).isEmpty && s.fake.names(.container) == ["theirs"] && s.fake.names(.volume) == ["another"])
    }

    /// A temporary folder with `folders` in it, its links followed.
    private func projects(_ folders: String...) throws -> URL {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("corral-mount-\(UUID().uuidString)")
        for d in folders { try FileManager.default.createDirectory(at: parent.appendingPathComponent(d), withIntermediateDirectories: true) }
        return URL(fileURLWithPath: try #require(Beneath.real(parent.path)))
    }

    private func failure(_ s: Setup, _ id: UUID) async -> String {
        await waitUntil { if case .failed = s.s.phase(id) { true } else { false } }
        if case .failed(let why) = s.s.phase(id) { return why }
        return "\(s.s.phase(id))"
    }

    @Test(arguments: SandboxSettings.Folder.Access.allCases, ["group/web", "group"])
    func foldersAreCheckedAtEachStart(access: SandboxSettings.Folder.Access, swapped: String) async throws {
        let parent = try projects("group/web", "other/web"), project = parent.appendingPathComponent(swapped)
        defer { try? FileManager.default.removeItem(at: parent) }
        let s = try Setup { $0.folders = [.init(path: parent.appendingPathComponent("group/web").path, access: access)] }
        defer { s.f.cleanup() }
        s.s.start(s.id)
        await s.until(.running)
        s.s.stop(s.id)
        await s.until(.stopped)
        try FileManager.default.removeItem(at: project)
        try FileManager.default.createSymbolicLink(at: project, withDestinationURL: parent.appendingPathComponent(swapped == "group" ? "other" : "other/web"))
        s.s.start(s.id)
        #expect(await failure(s, s.id).contains("“web” isn't the folder you chose any more"))
        #expect(s.fake.got("container", "start").count == 1)
    }

    /// Whichever of the two was there first.
    @Test(arguments: [false, true]) func noFolderInOneThatAnotherMayChange(innerFirst: Bool) async throws {
        let parent = try projects("code/web")
        defer { try? FileManager.default.removeItem(at: parent) }
        let outer = SandboxSettings.Folder(path: parent.appendingPathComponent("code").path, access: .write)
        let inner = SandboxSettings.Folder(path: parent.appendingPathComponent("code/web").path, access: .read)
        let s = try Setup { $0.folders = [innerFirst ? inner : outer] }
        defer { s.f.cleanup() }
        s.s.start(s.id)
        await s.until(.running)
        let other = RemoteHost.sandbox(name: "Other") { $0.folders = [innerFirst ? outer : inner] }
        s.m.setHosts(s.m.workspace.settings.hosts + [other])
        s.s.start(other.id)
        let why = await failure(s, other.id)
        #expect(why.contains(innerFirst ? "“code” holds" : "“web” lies in") && why.contains("the sandbox “Box”"), "\(why)")
        #expect(s.fake.got("container", "start").count == 1)
        // The first one doesn't start again either.
        s.s.restart(s.id)
        #expect(await failure(s, s.id).contains("the sandbox “Other”"))
        #expect(s.fake.got("container", "start").count == 1)

        // The very same folder can be shared, and within one sandbox the rule is the same.
        var box = try #require(other.box)
        box.folders = [innerFirst ? inner : outer]
        s.m.setSandbox(other.id, box)
        s.s.start(other.id)
        await waitUntil { s.s.phase(other.id) == .running }
        s.s.stop(other.id)
        await waitUntil { s.s.phase(other.id) == .stopped }
        s.m.setHosts([other])
        box.folders = innerFirst ? [inner, outer] : [outer, inner]
        s.m.setSandbox(other.id, box)
        s.s.start(other.id)
        #expect(await failure(s, other.id).contains("this sandbox"))
    }

    /// One goes on with the folders it was started with, whatever is chosen for it since.
    @Test func whatRunsCountsWithItsEarlierChoices() async throws {
        let parent = try projects("code/web")
        defer { try? FileManager.default.removeItem(at: parent) }
        let s = try Setup { $0.folders = [.init(path: parent.appendingPathComponent("code").path, access: .write)] }
        defer { s.f.cleanup() }
        let other = RemoteHost.sandbox(name: "Other") { $0.folders = [.init(path: parent.appendingPathComponent("code/web").path, access: .copy)] }
        // While it is still being built ...
        try s.fake.slowBuild(true)
        s.s.start(s.id)
        await s.until(.building(.init(at: 2, of: 2)))
        s.m.setSandbox(s.id, SandboxSettings())
        s.m.setHosts(s.m.workspace.settings.hosts + [other])
        s.s.start(other.id)
        #expect(await failure(s, other.id).contains("the sandbox “Box” can change"))
        s.s.cancel(s.id)
        await s.until(.stopped)
        // ... and while it runs.
        try s.fake.slowBuild(false)
        s.m.setHosts([s.host])
        s.s.start(s.id)
        await s.until(.running)
        s.m.setSandbox(s.id, SandboxSettings())
        s.m.setHosts(s.m.workspace.settings.hosts + [other])
        s.s.start(other.id)
        await waitUntil { if case .failed(let why) = s.s.phase(other.id) { why.contains("the sandbox “Box” (until it restarts) can change") } else { false } }
        s.s.restart(s.id)
        await waitUntil { s.fake.got("container", "start").count == 2 && s.s.phase(s.id) == .running }
        s.s.start(other.id)
        await waitUntil { s.s.phase(other.id) == .running }
        #expect(s.s.phase(other.id) == .running)
    }
}
