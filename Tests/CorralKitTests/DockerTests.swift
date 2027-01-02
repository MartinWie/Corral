@testable import CorralCore
import Foundation
import Testing

@Suite struct DockerTests {
    let dir: URL, fake: FakeDocker, docker: Docker
    let archive: URL, image: SandboxImage

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("corral-docker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fake = try FakeDocker(in: dir)
        docker = fake.docker(dir)
        archive = dir.appendingPathComponent("server.tar.gz")
        try Data("server".utf8).write(to: archive)
        image = SandboxImage(agents: [.claude], servers: ["aarch64": "a"], owner: docker.owner)
    }

    private func done() { try? FileManager.default.removeItem(at: dir) }

    private func build() async throws {
        try await docker.buildNet { _, _ in }
        try await docker.build(image, archive: archive) { _, _ in }
    }

    private func made(_ s: SandboxSettings = SandboxSettings(agents: [.claude])) async throws -> UUID {
        let id = UUID()
        if try await !docker.has(image) { try await build() }
        #expect(try await docker.start(id, s, image: image)?.running == true)
        return id
    }

    @Test func aContainerHasNoRightsAndItsLimits() throws {
        defer { done() }
        let id = UUID()
        var s = SandboxSettings()
        let a = Docker.arguments(id, s, owner: "me")
        func has(_ words: String...) -> Bool { a.indices.contains { a[$0...].starts(with: words) } }
        #expect(has("--cap-drop", "ALL") && has("--security-opt", "no-new-privileges") && has("--read-only"))
        #expect(has("--network", "container:") && !a.contains("--hostname"), "only another one's network, never one of its own")
        #expect(!a.contains("--cap-add") && has("--env", "https_proxy="), "no proxy of the Mac, nor its login")
        #expect(has("--user", "10001:10001") && has("--restart", "no") && has("--pull", "never") && has("--pids-limit", "256"))
        #expect(has("--memory", "2048m") && has("--memory-swap", "2048m") && has("--cpus", "2"))
        #expect(a.filter { $0 == "--mount" }.count == 1, "only its own home")
        #expect(has("--tmpfs", "/tmp:rw,exec,nosuid,nodev,size=512m"), "compilers run programs there")
        #expect(!a.contains { $0.contains("docker.sock") || $0.contains("privileged") && $0 != "no-new-privileges" })
        #expect(Docker.arguments(id, s, owner: "me", processors: 1).contains("1"), "no more processors than there are")
        s.internet = .none
        #expect(Docker.arguments(id, s, owner: "me").contains("none"))
        (s.memory, s.processors) = (0, 0)
        let free = Docker.arguments(id, s, owner: "me")
        #expect(!free.contains("--memory") && !free.contains("--memory-swap") && !free.contains("--cpus"))
        #expect(free.contains("--pids-limit"), "always")
    }

    @Test func oddPathsStayOneArgument() async throws {
        defer { done() }
        var odd = dir.appendingPathComponent(#"a,readonly "b" $(touch x) ;'c"#)
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: true)
        odd = URL(fileURLWithPath: try #require(Beneath.real(odd.path)))
        var s = SandboxSettings(agents: [.claude])
        s.folders = [.init(path: odd.path, access: .write), .init(path: odd.path, access: .read), .init(path: odd.path, access: .copy)]
        _ = try await made(s)
        let create = try #require(fake.got("container", "create").first), real = odd.path
        let mounts = create.indices.filter { create[$0] == "--mount" }.map { create[$0 + 1] }.dropFirst()
        #expect(Array(mounts) == [Docker.mount(["type=bind", "source=\(real)", "target=/mac/\(odd.lastPathComponent)"]),
                                  Docker.mount(["type=bind", "source=\(real)", "target=/mac/\(odd.lastPathComponent)-2", "readonly"])])
        #expect(mounts.first == "type=bind,\"source=\(real.replacingOccurrences(of: "\"", with: "\"\""))\",\"target=/mac/\(odd.lastPathComponent.replacingOccurrences(of: "\"", with: "\"\""))\"")
    }

    @Test func startsMakesAnewOnlyWhenChanged() async throws {
        defer { done() }
        var s = SandboxSettings(agents: [.claude])
        let id = UUID()
        #expect(try await docker.start(id, s, image: image) == nil, "its image first")
        #expect(fake.names(.container).isEmpty && fake.names(.volume).isEmpty)
        try await docker.build(image, archive: archive) { _, _ in }
        #expect(try await docker.start(id, s, image: image) == nil, "and its helper's")
        try await docker.buildNet { _, _ in }
        #expect(try await docker.start(id, s, image: image) == .init(running: true, outdated: false, image: image.tag))
        try await docker.stop(id)
        #expect(try await docker.state(id, s, image: image) == .init(running: false, outdated: false, image: image.tag))
        _ = try await docker.start(id, s, image: image)

        s.memory = 4096
        #expect(try await docker.start(id, s, image: image) == .init(running: true, outdated: true, image: image.tag), "what runs stays")
        try await docker.stop(id)
        #expect(try await docker.start(id, s, image: image)?.outdated == false)
        #expect(fake.got("container", "create").count == 3 && fake.got("volume", "create").count == 1, "its home stays")
        #expect(fake.got("volume", "rm").isEmpty)

        // A new image that isn't built yet: the old one goes on.
        let newer = SandboxImage(agents: [.claude], servers: ["aarch64": "b"], owner: docker.owner)
        try await docker.stop(id)
        #expect(try await docker.start(id, s, image: newer) == .init(running: true, outdated: true, image: image.tag))
        // Not for an agent it doesn't have.
        try await docker.stop(id)
        s.agents = [.claude, .codex]
        #expect(try await docker.start(id, s, image: newer) == nil)
    }

    /// The rules come first at each start, and hold: else nothing runs, and nothing is left.
    @Test func noSandboxRunsWithoutItsRules() async throws {
        defer { done() }
        let id = UUID()
        var s = SandboxSettings(agents: [.claude])
        try await build()
        for _ in 1...2 {
            fake.clear()
            _ = try await docker.start(id, s, image: image, own: ["203.0.113.0/24"])
            let log = fake.log.map { $0.prefix(2).joined(separator: " ") + ($0.contains("/corral/check") ? " check" : "") }
            let steps = ["container run", "container exec check", "container create", "container start"].map { log.firstIndex(of: $0) ?? -1 }
            #expect(steps == steps.sorted() && !steps.contains(-1), "\(log)")
            let run = try #require(fake.got("container", "run").first), check = fake.log.first { $0.contains("/corral/check") }
            #expect(run.contains("--rm") && run.last == "203.0.113.0/24" && check?.last == "203.0.113.0/24")
            #expect(run.filter { $0 == "--cap-add" }.count == 1 && run.contains("NET_ADMIN") && !run.contains("--mount"))
            #expect(fake.got("container", "create").first?.contains("container:" + (check?[2] ?? "")) == true)
            try await docker.stop(id)
            #expect(fake.names(.container) == [Docker.name(id)] && fake.names(.network).isEmpty)
        }
        try fake.open(true)
        fake.clear()
        await #expect(throws: Docker.Failure.unblocked) { try await docker.start(id, s, image: image) }
        #expect(fake.got("container", "start").isEmpty && fake.names(.network).isEmpty && fake.names(.container) == [Docker.name(id)])
        try fake.open(false)
        for command in ["network create", "container run", "container create", "container start"] {
            try fake.fail(command, "Error response from daemon: no")
            await #expect(throws: Docker.Failure.self) { try await docker.start(id, s, image: image) }
            #expect(!fake.names(.container).contains(Docker.netName(id)) && fake.names(.network).isEmpty, "\(command)")
        }
        try fake.fail("*", nil)
        // Without internet there is nothing to block.
        s.internet = .none
        fake.clear()
        _ = try await docker.start(id, s, image: image)
        #expect(fake.got("container", "run").isEmpty && fake.names(.network).isEmpty)
    }

    @Test func aHelperThatIsGoneIsNoticed() async throws {
        defer { done() }
        let id = try await made(), s = SandboxSettings(agents: [.claude])
        #expect(try await docker.state(id, s, image: image)?.cut == false)
        try await docker.block(["203.0.113.0/24"], for: id)
        #expect(fake.log.last?.suffix(2) == ["/corral/block", "203.0.113.0/24"])
        // What can't be blocked any more ends its network.
        try fake.open(true)
        try await docker.block(["203.0.113.0/24"], for: id)
        #expect(fake.names(.container) == [Docker.name(id)])
        #expect(try await docker.state(id, s, image: image) == .init(running: true, outdated: false, cut: true, image: image.tag))
    }

    @Test func thisMacsOwnNetworksAreBlocked() {
        defer { done() }
        func ip(_ s: String) -> UInt32 { SandboxNet.Network(s + "/32")?.address ?? 0 }
        let own = SandboxNet.own([(ip("127.0.0.1"), ip("255.0.0.0")), (ip("192.168.1.20"), ip("255.255.255.0")), (ip("100.101.102.103"), .max),
                                  (ip("141.20.5.9"), ip("255.255.248.0")), (ip("141.20.5.9"), ip("255.255.248.0")), (ip("9.8.7.6"), 0)])
        #expect(own == ["141.20.0.0/21", "9.8.7.6/32"])
        #expect(SandboxNet.blocked.allSatisfy { SandboxNet.Network($0)?.text == $0 })
        for bad in ["1.2.3.4", "1.2.3/8", "1.2.3.4/33", "x/8"] { #expect(SandboxNet.Network(bad) == nil) }
        #expect(SandboxNet.start.contains("set -e"), "without its rules it ends")
    }

    /// Something without Corral's label, or of another Corral, is never touched, whatever its name.
    @Test func onlyItsOwnIsTouched() async throws {
        defer { done() }
        let id = UUID(), name = Docker.name(id), s = SandboxSettings(agents: [.claude])
        try await build()
        for labels in [[:], ["dev.corral.sandbox": id.uuidString], ["dev.corral.sandbox": id.uuidString, "dev.corral.owner": "another"],
                       ["dev.corral.sandbox": UUID().uuidString, "dev.corral.owner": docker.owner]] {
            try fake.put(.container, name, labels: labels)
            try fake.put(.volume, name, labels: labels)
            fake.clear()
            await #expect(throws: Docker.Failure.foreign(name)) { try await docker.start(id, s, image: image) }
            await #expect(throws: Docker.Failure.foreign(name)) { try await docker.stop(id) }
            await #expect(throws: Docker.Failure.foreign(name)) { try await docker.remove(id) }
            await #expect(throws: Docker.Failure.foreign(name)) { try await docker.remove(.init(kind: .volume, name: name, sandbox: id.uuidString)) }
            await #expect(throws: Docker.Failure.foreign(name)) { try await docker.copy(dir.path, to: "x", in: id) }
            #expect(fake.log.allSatisfy { $0[1] == "inspect" }, "only looked at")
            #expect(try await docker.things().filter { $0.sandbox == id.uuidString }.isEmpty)
        }
    }

    @Test func removeLeavesNothing() async throws {
        defer { done() }
        let a = try await made(), b = try await made()
        try fake.put(.volume, "database")
        try await docker.remove(a)
        #expect(fake.names(.container) == [Docker.name(b), Docker.netName(b)] && fake.names(.volume) == [Docker.name(b), "database"].sorted())
        #expect(fake.names(.network) == [Docker.netName(b)])
        try await docker.remove(a)
        try await docker.remove(b)
        for tag in [image.tag, docker.netTag] { try await docker.remove(.init(kind: .image, name: tag, sandbox: Docker.imageMark)) }
        #expect(try await docker.things().isEmpty)
        #expect(fake.names(.volume) == ["database"])
        #expect(!fake.log.contains { $0.contains("prune") })
    }

    @Test func eachFailureSaysWhatToDo() async throws {
        defer { done() }
        let none = Docker(support: dir, environment: ["PATH": "/usr/bin:/bin", "HOME": dir.path], places: [])
        await #expect(throws: Docker.Failure.missing) { try await none.things() }
        for text in ["Cannot connect to the Docker daemon at unix:///x. Is the docker daemon running?",
                     "failed to connect to the docker API at unix:///x; check if the path is correct"] {
            try fake.fail("*", text)
            await #expect(throws: Docker.Failure.off) { try await docker.things() }
            await #expect(throws: Docker.Failure.off) { try await docker.start(UUID(), SandboxSettings(), image: image) }
        }
        try fake.fail("build", "failed to solve: write /x: no space left on device")
        await #expect(throws: Docker.Failure.full) { try await docker.build(image, archive: archive) { _, _ in } }
        try fake.fail("build", "curl: (6) Could not resolve host")
        do { try await docker.build(image, archive: archive) { _, _ in } } catch {
            #expect((error as? Docker.Failure)?.text.contains("internet") == true && "\(error)".contains("Could not resolve host"))
        }
        try fake.fail("*", nil)
        for f in [Docker.Failure.missing, .off, .full, .foreign("x")] { #expect(f.text.count > 20) }
        #expect(Docker.failure(.init(status: 0, timedOut: true)).text.contains("didn't answer"))
    }

    @Test func aBuildTellsItsStepsAndStops() async throws {
        defer { done() }
        let steps = Steps()
        try await docker.build(image, archive: archive) { steps.add("\($0)/\($1)") }
        #expect(steps.all == ["1/2", "2/2"])
        #expect(SandboxImage.step("#12 [stage-0  3/12] RUN x")?.at == 3)
        #expect(SandboxImage.step("#12 0.5 [3/12]") == nil)

        try fake.slowBuild(true)
        let docker = docker, archive = archive, started = Date()
        let other = SandboxImage(agents: [], servers: [:], owner: docker.owner)
        let task = Task { try await docker.build(other, archive: archive) { _, _ in } }
        while fake.got("build").count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await #expect(throws: Docker.Failure.cancelled) { try await task.value }
        #expect(Date().timeIntervalSince(started) < 10)
        #expect(try await !docker.has(other))
    }

    private final class Steps: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [String] = []
        func add(_ s: String) { lock.withLock { steps.append(s) } }
        var all: [String] { lock.withLock { steps } }
    }

    @Test func memoryAndDiskInUse() async throws {
        defer { done() }
        let a = try await made(), b = try await made()
        try await docker.stop(b)
        let use = await docker.use([a, b, UUID()])
        #expect(use == [a: .init(memory: 256 << 20, disk: 1_500_000_000), b: .init(memory: nil, disk: 1_500_000_000)])
        #expect(try await docker.machine() == .init(processors: 4, memory: 8_000_000_000))
        #expect(Docker.bytes("0B") == 0 && Docker.bytes("12.5kB") == 12500 && Docker.bytes("N/A") == nil)
    }

    @Test func theImageIsPinned() {
        defer { done() }
        let all = SandboxImage(agents: [.pi, .claude, .codex, .opencode, .shell], servers: ["aarch64": "a"], owner: "me")
        #expect(all.agents == SandboxSettings.ordered(all.agents) && !all.agents.contains(.shell))
        #expect(all.dockerfile.contains("FROM debian:trixie-slim@sha256:"))
        for p in SandboxImage.pins.values { #expect(p.arm.sha.count == 64 && p.intel.sha.count == 64 && p.arm.url.hasPrefix("https://") && p.arm.sha != p.intel.sha) }
        #expect(all.dockerfile.components(separatedBy: "sha256sum -c").count == 5, "each download is checked")
        #expect(all.dockerfile.range(of: #"\| *(ba)?sh\b"#, options: .regularExpression) == nil, "no installer of a maker runs")
        #expect(image.tag != all.tag && image.tag == SandboxImage(agents: [.claude], servers: ["aarch64": "a"], owner: docker.owner).tag)
        #expect(image.tag != SandboxImage(agents: [.claude], servers: ["aarch64": "b"], owner: docker.owner).tag, "a new server is a new image")
    }

    @Test func foldersWithLoginsAreRefused() throws {
        defer { done() }
        let fm = FileManager.default, home = dir.appendingPathComponent("Home"), own = home.appendingPathComponent("Work/State")
        for p in ["Work/app", "Work/State/x", "Library/x", ".ssh", "Work/.aws/x", "Work/.aws/\u{301}x", ".hidden"] {
            try fm.createDirectory(at: home.appendingPathComponent(p), withIntermediateDirectories: true)
        }
        try Data().write(to: home.appendingPathComponent("Work/file"))
        func ok(_ p: String) -> Bool {
            let path = p.hasPrefix("/") ? p : home.appendingPathComponent(p).path
            return (try? SandboxFolders.choose(path, access: .read, home: home.path, own: [own.path], beside: []).get()) != nil
        }
        #expect(ok("Work/app"))
        for p in ["", "Work", "Work/State", "Work/State/x", "WORK/STATE", "Library", "library/x", ".ssh", ".hidden", "Work/.aws", "Work/.aws/x",
                  "Work/file", "Work/none", "Work/app/../../.ssh", "Work/.aws/\u{301}x", dir.path, "/", "/Users", "/Users/nobody-here", "/System", "/Library", "/etc", "/private/var/db", "/private"] {
            #expect(!ok(p), "\(p)")
        }
        try fm.createSymbolicLink(at: home.appendingPathComponent("Work/app/link"), withDestinationURL: home.appendingPathComponent(".ssh"))
        #expect(!ok("Work/app/link"))
    }

    /// A home with folders in it, its links followed.
    private func home(_ folders: String...) throws -> URL {
        let home = dir.appendingPathComponent("Home")
        for p in folders { try FileManager.default.createDirectory(at: home.appendingPathComponent(p), withIntermediateDirectories: true) }
        return URL(fileURLWithPath: try #require(Beneath.real(home.path)))
    }

    /// Kept with its links followed, and used only while it still leads there: also when a folder above it was swapped.
    @Test(arguments: SandboxSettings.Folder.Access.allCases) func aFolderStaysTheOneChosen(access: SandboxSettings.Folder.Access) throws {
        defer { done() }
        let home = try home("code/group/web", "other/web"), fm = FileManager.default
        func at(_ p: String) -> URL { home.appendingPathComponent(p) }
        func problem(_ f: SandboxSettings.Folder) -> String? { SandboxFolders.problem(f, home: home.path, own: [], beside: []) }
        try fm.createSymbolicLink(at: at("short"), withDestinationURL: at("code/group"))
        let folder = try SandboxFolders.choose(at("short/web").path, access: access, home: home.path, own: [], beside: []).get()
        #expect(folder == .init(path: at("code/group/web").path, access: access) && problem(folder) == nil)
        try fm.removeItem(at: at("short"))
        #expect(problem(folder) == nil, "the link it was found by doesn't matter any more")

        for swapped in ["code/group/web", "code/group", "code"] {
            try fm.moveItem(at: at(swapped), to: at("kept"))
            #expect(problem(folder)?.contains("isn't there") == true)
            try fm.createDirectory(at: at("other/group/web"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: at(swapped), withDestinationURL: at(swapped == "code/group/web" ? "other/web" : "other"))
            #expect(problem(folder)?.contains("leads somewhere else now") == true, "\(swapped)")
            try fm.removeItem(at: at(swapped))
            try fm.moveItem(at: at("kept"), to: at(swapped))
            #expect(problem(folder) == nil)
        }
    }

    @Test func nothingMayChangeWhatIsAboveOrBelowAFolder() throws {
        defer { done() }
        typealias F = SandboxSettings.Folder
        func refused(_ f: F, _ other: F) -> Bool { SandboxFolders.conflict(f, [.init(other, who: "the sandbox “A”")], home: "/h") != nil }
        for (a, b) in [("/h/code", "/h/code/web"), ("/h/Code", "/h/code/group/web")] {
            for x in F.Access.allCases {
                for y in F.Access.allCases {
                    // Whichever was there first.
                    #expect(refused(F(path: a, access: x), F(path: b, access: y)) == (x == .write || y == .write), "\(x) \(y)")
                    #expect(refused(F(path: b, access: y), F(path: a, access: x)) == (x == .write || y == .write), "\(x) \(y)")
                    #expect(!refused(F(path: a, access: x), F(path: a + "-2", access: y)), "only a name that begins the same")
                    // The very same folder: not while it is copied.
                    #expect(refused(F(path: a, access: x), F(path: a, access: y)) == (Set([x, y]) == [.copy, .write]))
                }
            }
        }
        // An accent at the start of a name.
        #expect(refused(F(path: "/h/code/\u{301}x", access: .read), F(path: "/h/code", access: .write)))
        #expect(SandboxFolders.way("/h/a/../code/\u{301}x").last == "/h/code/\u{301}x")
        let why = SandboxFolders.conflict(F(path: "/h/code/web", access: .read), [.init(F(path: "/h/code", access: .write), who: "the sandbox “A”")], home: "/h")
        #expect(why == "“web” lies in “~/code”, which the sandbox “A” can change. Choose another folder, or make “~/code” read only there.")
    }

    @Test func aFolderIsntFoundThroughOneThatASandboxMayChange() throws {
        defer { done() }
        let home = try home("code", "private/web"), fm = FileManager.default
        func at(_ p: String) -> URL { home.appendingPathComponent(p) }
        try fm.createSymbolicLink(at: at("code/web"), withDestinationURL: at("private/web"))
        try fm.createSymbolicLink(atPath: at("way").path, withDestinationPath: "code/../code/web")
        func choose(_ p: String, _ access: SandboxSettings.Folder.Access) -> SandboxSettings.Folder? {
            try? SandboxFolders.choose(at(p).path, access: .read, home: home.path, own: [], beside: [.init(.init(path: at("code").path, access: access), who: "x")]).get()
        }
        for p in ["code/web", "way"] {
            #expect(choose(p, .write) == nil && choose(p, .read)?.path == at("private/web").path, "\(p)")
        }
        #expect(choose("private/web", .write) != nil && choose("code", .write) != nil)
        try fm.createSymbolicLink(at: at("loop"), withDestinationURL: at("loop"))
        #expect(SandboxFolders.way(at("loop").path).count < 2000, "it ends")
        #expect(choose("loop", .read) == nil)
    }

    @Test func whatRunningSandboxesHaveIsRead() async throws {
        defer { done() }
        var s = SandboxSettings(agents: [.claude])
        s.folders = [.init(path: "/p/a, \"b\"", access: .write), .init(path: "/p/c", access: .read), .init(path: "/p/d", access: .copy)]
        let id = try await made(s), other = UUID().uuidString, stopped = try await made(s)
        try await docker.stop(stopped)
        try fake.put(.container, "another", labels: [Docker.label: other, Docker.ownerLabel: "another", "dev.corral.folders": #"[{"access":"write","path":"/p/e\n"}]"#])
        try fake.put(.container, "theirs")
        let all = try await docker.mounted()
        #expect(Set(all.map { "\($0.sandbox) \($0.folder.access) \($0.folder.path)" }) == ["\(id) write /p/a, \"b\"", "\(id) read /p/c", "\(other) write /p/e\n"])
        try fake.fail("container ls", "Error response from daemon: timeout")
        await #expect(throws: Docker.Failure.self) { try await docker.mounted() }
        try fake.fail("*", nil)
        try fake.put(.container, "another", labels: [Docker.label: other])
        await #expect(throws: Docker.Failure.self, "one that can't be told isn't one without folders") { try await docker.mounted() }
    }

    @Test func settingsReadWhatTheyCan() throws {
        defer { done() }
        var s = SandboxSettings(agents: [.pi, .claude])
        s.folders = [.init(path: "/a/web", access: .read), .init(path: "/b/Web", access: .copy), .init(path: "/b/mac", access: .copy), .init(path: "/b/.x", access: .read)]
        #expect(s.places.map(\.name) == ["web", "Web-2", "mac-2", "x"])
        #expect(try JSONDecoder().decode(SandboxSettings.self, from: JSONEncoder().encode(s)) == s)
        let odd = #"{"keep":"forever","agents":["claude","new"],"folders":[{"path":"/a","access":"all"},{"path":"/b","access":"read"}],"memory":1,"processes":0,"processors":-1}"#
        let read = try JSONDecoder().decode(SandboxSettings.self, from: Data(odd.utf8))
        #expect(read.keep == .lasting && read.agents == [.claude] && read.folders == [.init(path: "/b", access: .read)])
        #expect(read.memory == 256 && read.processes == 64 && read.processors == 0)
        #expect(try JSONDecoder().decode(SandboxSettings.self, from: Data(#"{"memory":"x"}"#.utf8)).memory == 2048)
        #expect(read.internet == .everything, "chosen before there was a choice")
        #expect(try JSONDecoder().decode(SandboxSettings.self, from: Data(#"{"internet":"sites"}"#.utf8)).internet == .none, "a choice of a newer Corral")
        let host = try JSONDecoder().decode(RemoteHost.self, from: Data(#"{"id":"\#(UUID())","name":"x","target":"x","box":7}"#.utf8))
        #expect(host.box == .unread && host.box?.internet == SandboxSettings.Internet.none && host.box?.memory == 2048 && host.isSandbox, "one that can't be read stays a sandbox")
    }
}
