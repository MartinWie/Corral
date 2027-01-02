import CorralCore
import Foundation

/// The sandboxes Corral makes (`RemoteHost.box`): servers that run in containers on this Mac. One starts when a session
/// needs it and stops once nothing ran in it for `idle`. Each has one job at a time; what is asked meanwhile comes after.
/// Docker is asked only when there is a sandbox, or Settings shows what is left of one. Main thread, as `SessionManager`.
final class SandboxManager {
    enum Phase: Equatable {
        /// Docker wasn't asked yet.
        case unknown
        case stopped, starting, running, stopping, removing
        /// Its image; nil: no step told yet.
        case building(Step?)
        case copying(String)
        case failed(String)

        struct Step: Equatable { var at: Int, of: Int }

        /// For the user.
        var text: String {
            switch self {
            case .unknown, .stopped: "Stopped"
            case .starting: "Starting…"
            case .running: "Running"
            case .stopping: "Stopping…"
            case .removing: "Removing…"
            case .building(let step): "Building its image" + (step.map { ", step \($0.at) of \($0.of)" } ?? "") + "…"
            case .copying(let name): "Copying “\(name)”…"
            case .failed(let why): why
            }
        }

        /// Something is under way.
        var isBusy: Bool {
            switch self {
            case .starting, .stopping, .removing, .building, .copying: true
            case .unknown, .stopped, .running, .failed: false
            }
        }
    }

    private unowned let manager: SessionManager
    private(set) var phases: [UUID: Phase] = [:]
    /// They run, or start next, with other choices or an older image than now.
    private(set) var outdated: Set<UUID> = []
    /// Their image isn't built yet: `update` does that.
    private(set) var unbuilt: Set<UUID> = []
    /// They run, but their network is gone.
    private(set) var cut: Set<UUID> = []
    /// This Mac's own networks that those which run were told to block.
    private var blocked: [UUID: Set<String>] = [:]
    /// What carries Corral's label and belongs to no sandbox.
    private(set) var leftovers: [Docker.Thing] = []
    /// What all sandboxes together can have.
    private(set) var machine: Docker.Machine?
    private(set) var use: [UUID: Docker.Use] = [:]
    private var measuring = false

    private struct Job { var id = UUID(), task: Task<Void, Never>, builds: Bool }
    private var jobs: [UUID: Job] = [:]
    /// The folders of starts under way: Docker may not tell of them yet.
    private var giving: [UUID: [SandboxSettings.Folder]] = [:]
    /// Since when nothing runs in the ones that run.
    private var idleSince: [UUID: Date] = [:]
    /// Those with an open session, for `SandboxSettings.Keep.session`.
    private var opened: Set<UUID> = []
    private var timer: DispatchWorkItem?
    private let looks = Coalesced()

    /// Seams for tests.
    var docker: () -> Docker
    var servers: () -> [String: String] = { LinuxServers.digests() }
    var archive: (String, URL) async throws -> URL = { try await LinuxServers.archive($0, in: $1) }
    /// This Mac's networks with public addresses.
    var networks: () -> [String] = SandboxNet.own
    var idle: TimeInterval = 30 * 60
    var now: () -> Date = { Date() }

    init(_ manager: SessionManager) {
        self.manager = manager
        let support = manager.env.store.url.deletingLastPathComponent()
        docker = { [unowned manager] in Docker(support: support, environment: manager.hosts.environment()) }
        manager.hosts.sandboxEnvironment = { [weak self] in self?.docker().connectionEnvironment ?? [:] }
    }

    private var hosts: [RemoteHost] { manager.workspace.settings.hosts.filter { $0.box != nil } }
    private func host(_ id: UUID) -> RemoteHost? { hosts.first { $0.id == id } }
    /// Off in tests, with all connections.
    private var isOn: Bool { manager.hosts.connects && !manager.terminating }

    func phase(_ id: UUID) -> Phase { phases[id] ?? .unknown }

    private func set(_ id: UUID, _ phase: Phase) {
        guard phases[id] != phase, host(id) != nil else { return }
        phases[id] = phase
        manager.emit(.hosts)
    }

    /// Whether `id` is a sandbox that doesn't run: its sessions wait until someone wants one.
    func sleeps(_ id: UUID?) -> Bool { id.flatMap(host) != nil && !manager.hosts.awake.contains(id!) }

    // MARK: What the sessions do

    /// Corral starts: those that still run are connected, the others stay as they are.
    func begin() {
        guard !hosts.isEmpty else { return }
        sessionsChanged()
        look()
    }

    /// Corral quits: what runs in them goes on, a start or build under way ends.
    func end() {
        timer?.cancel()
        timer = nil
        for job in jobs.values where job.builds { job.task.cancel() }
    }

    /// A session is to run there.
    func need(_ id: UUID) {
        guard isOn, sleeps(id) else { return }
        switch phase(id) {
        case .starting, .building, .copying, .removing: return
        // Its page tells how that goes (`waits`).
        default: start(id)
        }
    }

    /// The user wants this one now.
    func need(session id: UUID) { manager.select(id) }

    /// The sandbox that `session` waits for.
    func waits(_ session: UUID) -> RemoteHost? {
        guard let id = manager.workspace.sessions[session]?.host, sleeps(id) else { return nil }
        return host(id)
    }

    /// A session opened or closed.
    func sessionsChanged() {
        let hosts = hosts
        guard !hosts.isEmpty, isOn else { return }
        var open = Set<UUID>(), used = Set<UUID>(), closed: [UUID: Date] = [:]
        for r in manager.workspace.sessions.values {
            guard let h = r.host else { continue }
            if let date = r.closedAt { closed[h] = max(date, closed[h] ?? date) } else { open.insert(h) }
            if manager.live[r.id] != nil { used.insert(h) }
        }
        for h in hosts {
            idleSince[h.id] = manager.hosts.awake.contains(h.id) && !used.contains(h.id) ? idleSince[h.id] ?? now() : nil
            guard var box = h.box, box.keep == .session else { continue }
            // The last one closed now, or before Corral could note it.
            let date = open.contains(h.id) ? nil : box.closedAt ?? (opened.contains(h.id) ? now() : closed[h.id])
            guard date != box.closedAt else { continue }
            box.closedAt = date
            manager.setSandbox(h.id, box)
        }
        opened = open
        schedule()
    }

    /// One timer for what is due next. It counts while the Mac sleeps.
    private func schedule() {
        timer?.cancel()
        timer = nil
        guard isOn else { return }
        let ends = idleSince.values.map { $0.addingTimeInterval(idle) } + hosts.compactMap(expiry)
        guard let next = ends.min() else { return }
        let work = DispatchWorkItem { [weak self] in self?.due() }
        timer = work
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(1, next.timeIntervalSince(now())), execute: work)
    }

    /// When one for a single session is removed; nil: it stays.
    func expiry(_ host: RemoteHost) -> Date? {
        // Docker said no to it just now: with the next start of Corral.
        guard let box = host.box, box.keep == .session, case let phase = phase(host.id), !phase.isBusy else { return nil }
        if case .failed = phase { return nil }
        return box.closedAt?.addingTimeInterval(SandboxSettings.expiry)
    }

    func due() {
        guard isOn else { return }
        let now = now()
        for h in hosts where expiry(h).map({ $0 <= now }) == true {
            Task { @MainActor [weak self] in _ = await self?.remove(h.id) }
        }
        for (id, since) in idleSince where now.timeIntervalSince(since) >= idle {
            idleSince[id] = nil
            if !phase(id).isBusy { stop(id) }
        }
        schedule()
    }

    /// Its connection ended: with its container, or Docker as a whole?
    func connection(_ id: UUID, _ state: HostState) {
        guard case .offline = state, host(id) != nil, !phase(id).isBusy else { return }
        look()
    }

    // MARK: Jobs

    /// `builds`: a stop needn't wait for it.
    private func job(_ id: UUID, builds: Bool = false, _ work: @escaping @MainActor (SandboxManager, RemoteHost) async throws -> Void,
                     failed: @escaping @MainActor (Docker.Failure) -> Void = { _ in }) {
        guard isOn else { return }
        let before = jobs[id]?.task, job = UUID()
        jobs[id] = Job(id: job, task: Task { @MainActor [weak self] in
            await before?.value
            guard let self else { return }
            // It owns this one: both stay until the job is done.
            let manager = self.manager
            defer { withExtendedLifetime(manager) {} }
            if let host = self.host(id) {
                do { try await work(self, host) } catch {
                    let why = error as? Docker.Failure ?? .failed(error.localizedDescription)
                    // Cancelled for a job that comes next: that one tells.
                    if why != .cancelled { self.set(id, .failed(why.text)) }
                    else if self.jobs[id]?.id == job { self.set(id, self.manager.hosts.awake.contains(id) ? .running : .stopped) }
                    failed(why)
                }
            }
            if self.jobs[id]?.id == job { self.jobs[id] = nil }
            self.sessionsChanged()
        }, builds: builds)
    }

    /// Ends a start or a build, for what comes after it.
    private func interrupt(_ id: UUID) { if jobs[id]?.builds == true { jobs[id]?.task.cancel() } }

    func start(_ id: UUID, failed: @escaping @MainActor (Docker.Failure) -> Void = { _ in }) {
        set(id, .starting)
        job(id, builds: true, { try await $0.up($1) }, failed: failed)
    }

    /// Its sessions end; they go on when it runs again.
    func stop(_ id: UUID) {
        interrupt(id)
        job(id) { m, host in
            m.set(id, .stopping)
            try await m.down(id)
            m.set(id, .stopped)
        }
    }

    /// Also when nothing in it answers any more.
    func restart(_ id: UUID) {
        interrupt(id)
        job(id, builds: true, { m, host in
            m.set(id, .stopping)
            try await m.down(id)
            try await m.up(host)
        })
    }

    /// Stops what is being built or started. One that runs goes on.
    func cancel(_ id: UUID) {
        if manager.hosts.awake.contains(id) { interrupt(id) } else { stop(id) }
    }

    /// The image for what is chosen now. What runs goes on with the old one until nothing runs in it, or the user restarts it.
    func update(_ id: UUID) {
        job(id, builds: true, { m, host in
            guard let box = host.box else { return }
            let before = m.phase(id), docker = m.docker()
            try await m.build(try m.image(box, docker), box, for: id, docker)
            m.set(id, before)
            m.unbuilt.remove(id)
            m.outdated.insert(id)
            if m.manager.hosts.awake.contains(id), !m.manager.live.keys.contains(where: { m.manager.workspace.sessions[$0]?.host == id }) { m.restart(id) }
            else { m.look() }
        })
    }

    /// Everything of it, here too. Why it couldn't: it stays as it is then.
    @MainActor
    func remove(_ id: UUID) async -> Docker.Failure? {
        interrupt(id)
        var problem: Docker.Failure?
        job(id, { m, _ in
            m.set(id, .removing)
            m.manager.parkSessions(on: id)
            m.manager.hosts.sleep(id)
            try await m.docker().remove(id)
            m.forget(id)
            await m.tidyImages()
        }, failed: { problem = $0 })
        await jobs[id]?.task.value
        return problem
    }

    /// Only Corral's side of it. What Docker still has is listed as left over.
    func forget(_ id: UUID) {
        manager.hosts.sleep(id)
        manager.setHosts(manager.workspace.settings.hosts.filter { $0.id != id })
        manager.forgetHost(id)
        phases[id] = nil
        outdated.remove(id)
        unbuilt.remove(id)
        cut.remove(id)
        blocked[id] = nil
        idleSince[id] = nil
        use[id] = nil
        opened.remove(id)
    }

    private func image(_ box: SandboxSettings, _ docker: Docker) throws -> SandboxImage {
        let servers = servers()
        guard !servers.isEmpty else { throw Docker.Failure.failed("This build of Corral has no server for Linux, which sandboxes need.") }
        return SandboxImage(agents: box.agents, servers: servers, owner: docker.owner)
    }

    /// Where no folder of a sandbox may lead: Corral's data and the agents'.
    var ownFolders: [String] {
        let env = manager.env, paths = env.integrationPaths
        return [env.store.url.deletingLastPathComponent().path, paths.claudeSettings.deletingLastPathComponent().path, paths.opencodePluginDir.path,
                paths.piExtensionDir.path, paths.codexHooks.deletingLastPathComponent().path, env.roots.claudeProjects.path, env.roots.piSessions.path]
    }

    /// The folders chosen for the other sandboxes.
    func given(besides id: UUID) -> [SandboxFolders.Given] {
        hosts.filter { $0.id != id }.flatMap { h in (h.box?.folders ?? []).map { .init($0, who: who(h.id, for: id)) } }
    }

    private func who(_ id: UUID?, for asking: UUID) -> String {
        id == asking ? "this sandbox" : id.flatMap(host).map { "the sandbox “\($0.name)”" } ?? "another sandbox in Docker"
    }

    /// Each of its folders is still the one chosen, and nothing may change what is above or below it. `more`: what others
    /// have apart from their choices.
    private func check(_ box: SandboxSettings, of id: UUID, more: [SandboxFolders.Given] = []) throws {
        let others = given(besides: id) + more
        for (i, folder) in box.folders.enumerated() {
            let own = box.folders.enumerated().filter { $0.offset != i }.map { SandboxFolders.Given($0.element, who: who(id, for: id)) }
            if let why = SandboxFolders.problem(folder, home: NSHomeDirectory(), own: ownFolders, beside: others + own) { throw Docker.Failure.failed(why) }
        }
    }

    /// Before a start: also with what others start with now, and what runs with earlier choices.
    @MainActor
    private func checkAll(_ box: SandboxSettings, of id: UUID, _ docker: Docker) async throws {
        guard !box.folders.isEmpty else { return }
        // These first: a start that ends while Docker is asked shows there.
        var more = giving.filter { $0.key != id }.flatMap { other, folders in folders.map { SandboxFolders.Given($0, who: who(other, for: id)) } }
        for m in try await docker.mounted() {
            let other = UUID(uuidString: m.sandbox), chosen = other.flatMap(host)?.box?.folders.contains(m.folder) == true
            more.append(.init(m.folder, who: who(other, for: id) + (chosen ? "" : " (until it restarts)")))
        }
        try check(box, of: id, more: more)
    }

    @MainActor
    private func up(_ host: RemoteHost) async throws {
        guard let box = host.box else { return }
        let id = host.id, docker = docker()
        guard !manager.hosts.awake.contains(id) else { return set(id, .running) }
        set(id, .starting)
        giving[id] = box.folders
        defer { giving[id] = nil }
        func start() async throws -> Docker.State? {
            try await checkAll(box, of: id, docker)
            let own = networks()
            blocked[id] = Set(own)
            return try await docker.start(id, box, image: image, own: own)
        }
        let image = try image(box, docker)
        var state = try await start()
        if state == nil {
            try await build(image, box, for: id, docker)
            set(id, .starting)
            state = try await start()
        }
        do {
            for (folder, name) in box.places where folder.access == .copy {
                set(id, .copying(name))
                // Those before it may have taken long. Who started meanwhile saw `giving`.
                try check(box, of: id)
                try await docker.copy(folder.path, to: name, in: id)
            }
            try Task.checkCancellation()
        } catch {
            // Not with half of it. (Its own task: this one may be cancelled.)
            await Task { try? await docker.stop(id) }.value
            throw error is CancellationError ? Docker.Failure.cancelled : error
        }
        // Docker tells of them from now on.
        giving[id] = nil
        if state?.outdated == true { outdated.insert(id) } else { outdated.remove(id) }
        if state?.image == image.tag { unbuilt.remove(id) } else { unbuilt.insert(id) }
        cut.remove(id)
        manager.hosts.wake(id)
        set(id, .running)
        manager.sandboxRuns(id)
        // This Mac may have moved since its network was made.
        networkChanged()
        if state?.outdated == false { await tidyImages() }
    }

    /// This Mac is in another network: one with public addresses is blocked for what runs, too. Usually there is none.
    func networkChanged() {
        guard isOn else { return }
        let own = Set(networks())
        for h in hosts where h.box?.internet != SandboxSettings.Internet.none && manager.hosts.awake.contains(h.id) {
            let more = own.subtracting(blocked[h.id] ?? [])
            guard !more.isEmpty else { continue }
            blocked[h.id, default: []].formUnion(more)
            Task { @MainActor [weak self] in
                // Docker didn't answer: with the next change, or look.
                do { try await self?.docker().block(more.sorted(), for: h.id) } catch { self?.blocked[h.id]?.subtract(more) }
            }
        }
    }

    @MainActor
    private func down(_ id: UUID) async throws {
        manager.parkSessions(on: id)
        manager.hosts.sleep(id)
        // Without Docker nothing runs.
        do { try await docker().stop(id) } catch Docker.Failure.off {} catch Docker.Failure.missing {}
    }

    @MainActor
    private func build(_ image: SandboxImage, _ box: SandboxSettings, for id: UUID, _ docker: Docker) async throws {
        let step: @Sendable (Int, Int) -> Void = { [weak self] at, of in
            DispatchQueue.main.async {
                // One that comes late says nothing any more.
                if case .building = self?.phase(id) { self?.set(id, .building(.init(at: at, of: of))) }
            }
        }
        if box.internet != .none, try await !docker.hasNet() {
            set(id, .building(nil))
            try await docker.buildNet(step: step)
        }
        guard try await !docker.has(image) else { return }
        set(id, .building(nil))
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("corral-sandbox-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file: URL
        do { file = try await archive(docker.processor(), dir) } catch HostInstaller.Failure.failed(let why) { throw Docker.Failure.failed(why) }
        try await docker.build(image, archive: file, step: step)
    }

    /// Images that no sandbox needs any more.
    @MainActor
    private func tidyImages() async {
        let docker = docker()
        guard let things = try? await docker.things() else { return }
        for thing in unused(things, docker) { try? await docker.remove(thing) }
    }

    private func unused(_ things: [Docker.Thing], _ docker: Docker) -> [Docker.Thing] {
        let wanted = Set(hosts.compactMap { $0.box.flatMap { try? image($0, docker).tag } } + things.compactMap(\.image)
            + (hosts.contains { $0.box?.internet != SandboxSettings.Internet.none } ? [docker.netTag] : []))
        // One being built isn't in use yet, and what it is for may just have changed.
        guard !phases.values.contains(where: { if case .building = $0 { true } else { false } }) else { return [] }
        return things.filter { $0.kind == .image && !wanted.contains($0.name) }
    }

    // MARK: Looking

    /// What runs, what is outdated and what is left over, as Docker says. Asked again meanwhile, it looks once more.
    func look(_ done: @escaping () -> Void = {}) {
        guard isOn else { return done() }
        looks.run { [weak self] in
            Task { @MainActor [weak self] in
                if let self {
                    let manager = self.manager
                    await self.lookNow()
                    withExtendedLifetime(manager) {}
                }
                done()
            }
        }
    }

    @MainActor
    private func lookNow() async {
        let docker = docker(), things: [Docker.Thing]
        do { things = try await docker.things() } catch {
            // Its machine is gone, and all in it.
            if let why = error as? Docker.Failure, why == .off || why == .missing { for h in hosts where !phase(h.id).isBusy { ended(h.id) } }
            return manager.emit(.hosts)
        }
        for h in hosts where !phase(h.id).isBusy {
            guard let box = h.box else { continue }
            let state: Docker.State?, why: Docker.Failure?
            do { (state, why) = (try await docker.state(h.id, box, image: try? image(box, docker)), nil) } catch {
                (state, why) = (nil, error as? Docker.Failure ?? .failed(error.localizedDescription))
            }
            // Something may have started meanwhile.
            guard host(h.id) != nil, !phase(h.id).isBusy else { continue }
            // No answer isn't "stopped": what runs there goes on.
            if let why {
                if !manager.hosts.awake.contains(h.id) { set(h.id, .failed(why.text)) }
                continue
            }
            if state?.outdated == true { outdated.insert(h.id) } else { outdated.remove(h.id) }
            if state?.cut == true { cut.insert(h.id) } else { cut.remove(h.id) }
            let tag = try? image(box, docker).tag
            if state != nil, let tag, !things.contains(where: { $0.kind == .image && $0.name == tag }) { unbuilt.insert(h.id) } else { unbuilt.remove(h.id) }
            guard state?.running == true else {
                ended(h.id, outOfMemory: state?.outOfMemory == true)
                // It ended by itself, its helper didn't.
                if things.contains(where: { $0.running && $0.name == Docker.netName(h.id) }) { job(h.id) { m, _ in try await m.docker().stop(h.id) } }
                continue
            }
            set(h.id, .running)
            guard !manager.hosts.awake.contains(h.id) else { continue }
            manager.hosts.wake(h.id)
            manager.sandboxRuns(h.id)
        }
        let known = Set(hosts.map(\.id.uuidString))
        leftovers = things.filter { $0.kind != .image && !known.contains($0.sandbox) } + unused(things, docker)
        manager.emit(.hosts)
        sessionsChanged()
        networkChanged()
    }

    /// It doesn't run (any more).
    private func ended(_ id: UUID, outOfMemory: Bool = false) {
        let ran = manager.hosts.awake.contains(id)
        cut.remove(id)
        blocked[id] = nil
        if ran {
            manager.parkSessions(on: id)
            manager.hosts.sleep(id)
        }
        if ran, outOfMemory { return set(id, .failed("It used more memory than it may, so Docker ended it. Give it more in Edit, then start it again.")) }
        if case .failed = phase(id), !ran { return }
        set(id, .stopped)
    }

    /// Removes what is left over, as the user saw it. Why it couldn't, else nil.
    @MainActor
    func removeLeftovers(_ seen: [Docker.Thing]) async -> Docker.Failure? {
        let docker = docker()
        do {
            for thing in seen where thing.host.map({ host($0) == nil }) ?? true { try await docker.remove(thing) }
        } catch { return error as? Docker.Failure ?? .failed(error.localizedDescription) }
        // Images that only those used.
        await tidyImages()
        await lookNow()
        return nil
    }

    /// Whether Docker can be used: nil, or why not.
    func check(_ done: @escaping @MainActor (Docker.Failure?) -> Void) {
        Task { @MainActor [weak self] in
            guard let docker = self?.docker() else { return }
            do {
                self?.machine = try await docker.machine()
                done(nil)
            } catch { done(error as? Docker.Failure ?? .failed(error.localizedDescription)) }
        }
    }

    /// Memory and disk of each, and what Docker has in all (Settings shows them).
    func measure() {
        guard isOn, !measuring, !hosts.isEmpty else { return }
        measuring = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let manager = self.manager, docker = self.docker()
            async let machine = try? docker.machine()
            let use = await docker.use(self.hosts.map(\.id))
            if let machine = await machine { self.machine = machine }
            self.use = use
            self.measuring = false
            manager.emit(.hosts)
        }
    }
}
