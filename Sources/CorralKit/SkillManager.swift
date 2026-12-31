import CorralCore
import Foundation

/// Settings › Skills: the agents' skills on this Mac and each server (`SkillFolders`, on a server through
/// its `skills` requests), turned on and off per agent, installed from sources or copied to servers.
/// Sources are only checked when asked (the page opening) and updated when the user says so. Main queue.
final class SkillManager {
    enum Device: Hashable {
        case mac
        case host(UUID)
    }

    struct Listing: Equatable {
        /// Agents that have run there (their config folder exists).
        var present: [String]
        var skills: [SkillFolders.Skill]
    }

    enum State: Equatable {
        case loading
        case ready(Listing)
        case failed(String)
    }

    /// Where a skill's files come from when installing.
    enum Origin: Equatable {
        case corral
        case source(UUID)
        /// This Mac's own, from one agent's folder.
        case local(agent: String)
    }

    weak var manager: SessionManager?
    /// This Mac's skills; nil (tests without a skill home) shows none.
    var local: SkillFolders?
    let cacheDir: URL
    var load: SkillSourceFetch.Load = SkillSourceFetch.network
    /// What `corral` links to on this Mac.
    var executable: () -> URL? = { CommandLineLink.executable }
    private(set) var states: [Device: State] = [:]
    /// Each source's skills, as cached.
    private(set) var library: [UUID: [SkillSourceFetch.Found]] = [:]
    /// Sources being fetched or checked.
    private(set) var fetching: Set<UUID> = []
    /// One agent's copy of a skill on a device.
    struct Key: Hashable {
        let device: Device
        let agent: String
        let name: String
    }

    /// On or off as last asked, until a listing after its change (switches show this, not the last listing).
    private(set) var wanted: [Key: Bool] = [:]
    /// Keys with a change running: at most one each, the next one waits for it.
    private var running: Set<Key> = []
    /// Changes running per device: it's listed again once none are.
    private var busy: [Device: Int] = [:]
    var onChange: () -> Void = {}
    private let io = DispatchQueue(label: "corral.skills", qos: .userInitiated)
    /// Checks on opening the page at most this often.
    static let checkEvery: TimeInterval = 3600

    init(manager: SessionManager, local: SkillFolders?, cacheDir: URL) {
        self.manager = manager
        self.local = local
        self.cacheDir = cacheDir
        loadLibrary()
    }

    var sources: [SkillSource] { manager?.workspace.settings.skillSources ?? [] }

    func source(_ id: UUID) -> SkillSource? { sources.first { $0.id == id } }

    func cache(_ id: UUID) -> URL { cacheDir.appendingPathComponent(id.uuidString) }

    private func loadLibrary() {
        // A fetch cut short by a quit.
        for n in (try? FileManager.default.contentsOfDirectory(atPath: cacheDir.path)) ?? [] where n.hasPrefix(".fetch-") {
            try? FileManager.default.removeItem(at: cacheDir.appendingPathComponent(n))
        }
        for s in sources {
            let found = SkillSourceFetch.skills(in: cache(s.id), depth: 1)
            if !found.isEmpty { library[s.id] = found }
        }
    }

    /// This Mac, then the saved servers.
    var devices: [Device] { [.mac] + (manager?.workspace.settings.hosts ?? []).map { .host($0.id) } }

    func name(_ d: Device) -> String {
        switch d {
        case .mac: return "This Mac"
        case .host(let id): return manager?.workspace.settings.hosts.first { $0.id == id }?.name ?? HostManager.removedName
        }
    }

    // MARK: Listing

    func refresh(_ d: Device) {
        let known = devices
        states = states.filter { known.contains($0.key) }
        switch d {
        case .mac:
            guard let local else { return set(d, .ready(Listing(present: [], skills: []))) }
            if states[d] == nil { states[d] = .loading }
            io.async { [weak self] in
                local.sweep()
                let listing = Listing(present: SkillFolders.agents.filter(local.present), skills: local.list())
                DispatchQueue.main.async { self?.set(d, .ready(listing)) }
            }
        case .host(let id):
            guard let manager else { return }
            guard manager.hosts.state(id).isConnected else {
                return set(d, .failed("\(name(d)) isn't connected."))
            }
            if states[d] == nil { states[d] = .loading }
            manager.hosts.request(id, ["t": "skills"], timeout: 20) { [weak self] reply in
                guard let self else { return }
                guard reply?["t"] as? String == "skills" else {
                    return self.set(d, .failed(reply?["error"] as? String ?? "\(self.name(d)) didn't answer."))
                }
                let skills = (reply?["skills"] as? [[String: Any]] ?? []).compactMap(SkillFolders.Skill.init(wire:))
                self.set(d, .ready(Listing(present: reply?["present"] as? [String] ?? [], skills: skills)))
            }
        }
    }

    private func set(_ d: Device, _ s: State) {
        states[d] = s
        // Listed after its change landed: the listing shows it now.
        wanted = wanted.filter { $0.key.device != d || running.contains($0.key) }
        onChange()
    }

    func listing(_ d: Device) -> Listing? {
        if case .ready(let l) = states[d] { return l }
        return nil
    }

    // MARK: Changes

    /// Runs one change on `d`; once no change runs there it's listed again. `done` gets the error.
    private func change(_ d: Device, _ message: [String: Any], local work: @escaping (SkillFolders) throws -> Void,
                        done: @escaping (String?) -> Void) {
        busy[d, default: 0] += 1
        let finish: (String?) -> Void = { [weak self] error in
            guard let self else { return }
            self.busy[d, default: 1] -= 1
            if self.busy[d] == 0 {
                self.busy[d] = nil
                self.refresh(d)
            }
            done(error)
        }
        switch d {
        case .mac:
            guard let local else { return finish("No skills folder here.") }
            io.async {
                var failure: String?
                do { try work(local) } catch { failure = error.localizedDescription }
                DispatchQueue.main.async { finish(failure) }
            }
        case .host(let id):
            guard let manager else { return finish("Corral is quitting.") }
            manager.hosts.request(id, message, timeout: 30) { [weak self] reply in
                finish(reply?["t"] as? String == "skill" ? nil : reply?["error"] as? String ?? "\(self?.name(d) ?? "The server") didn't answer.")
            }
        }
    }

    typealias Start = (@escaping (String?) -> Void) -> Void

    /// One change to a key: a put (install) or a set (on/off), leaving it `on`.
    private struct Step {
        let on: Bool
        let put: Bool
        let start: Start
    }

    /// Steps waiting behind the running one, per key; callers told when the key's run ends.
    private var queued: [Key: [Step]] = [:]
    private var waiters: [Key: [(String?) -> Void]] = [:]
    private var failures: [Key: String] = [:]

    /// Runs `step` now, or after what runs for `key`. Quick flips coalesce: a later step replaces the sets
    /// queued before it (the last wish wins), puts are never dropped. Every caller hears the run's result.
    private func run(_ key: Key, _ step: Step, done: @escaping (String?) -> Void) {
        wanted[key] = step.on
        waiters[key, default: []].append(done)
        onChange()
        guard running.insert(key).inserted else {
            var q = queued[key] ?? []
            while let last = q.last, !last.put { q.removeLast() }
            queued[key] = q + [step]
            return
        }
        next(key, step)
    }

    private func next(_ key: Key, _ step: Step) {
        step.start { [weak self] error in
            guard let self else { return }
            if let error, self.failures[key] == nil { self.failures[key] = error }
            if var q = self.queued[key], !q.isEmpty {
                let following = q.removeFirst()
                self.queued[key] = q.isEmpty ? nil : q
                return self.next(key, following)
            }
            self.queued[key] = nil
            self.running.remove(key)
            let failure = self.failures.removeValue(forKey: key)
            // Done: the wish stays shown until the device is listed again (asked for when its last change ended).
            if failure != nil { self.wanted[key] = nil }
            self.onChange()
            for waiter in self.waiters.removeValue(forKey: key) ?? [] { waiter(failure) }
        }
    }

    private func setNow(_ key: Key, _ on: Bool, _ done: @escaping (String?) -> Void) {
        change(key.device, ["t": "skill-set", "agent": key.agent, "name": key.name, "enabled": on],
               local: { try $0.set(agent: key.agent, name: key.name, enabled: on) }, done: done)
    }

    /// A change asked for `key` hasn't landed yet.
    func isChanging(_ key: Key) -> Bool { running.contains(key) }

    func setEnabled(_ d: Device, agent: String, name: String, _ on: Bool, done: @escaping (String?) -> Void = { _ in }) {
        let key = Key(device: d, agent: agent, name: name)
        run(key, Step(on: on, put: false) { [weak self] finished in
            guard let self else { return finished("Corral is quitting.") }
            self.setNow(key, on, finished)
        }, done: done)
    }

    /// Agents and Skills must order changes to the same copy, including flips still in flight.
    func installCorralSkill(for target: AgentSkill.Target, done: @escaping (String?) -> Void) {
        let key = Key(device: .mac, agent: target.rawValue, name: AgentSkill.name)
        let binary = executable()
        run(key, Step(on: true, put: true) { [weak self] finished in
            guard let self else { return finished("Corral is quitting.") }
            self.change(.mac, [:], local: { local in
                try local.installCorralSkill(for: target, executable: binary)
            }, done: finished)
        }, done: done)
    }

    func remove(_ d: Device, agent: String, name: String, done: @escaping (String?) -> Void = { _ in }) {
        change(d, ["t": "skill-remove", "agent": agent, "name": name],
               local: { try $0.remove(agent: agent, name: name) }, done: done)
    }

    /// A skill's files from where it comes from, with the source's marker.
    func files(_ name: String, from origin: Origin) throws -> [SkillFolders.File] {
        switch origin {
        case .corral:
            return AgentSkill.files.map { SkillFolders.File(path: $0.path, data: Data($0.text.utf8)) }
        case .local(let agent):
            guard let local else { throw SkillFolders.Failure("No skills folder here.") }
            // Marked, so a later copy may replace it there.
            let marker = try JSONSerialization.data(withJSONObject: ["copy": "mac"], options: [.sortedKeys])
            return try local.files(agent: agent, name: name).filter { $0.path != SkillFolders.markerFile }
                + [SkillFolders.File(path: SkillFolders.markerFile, data: marker)]
        case .source(let id):
            guard let s = source(id), let found = library[id]?.first(where: { $0.name == name }) else {
                throw SkillFolders.Failure("\(name) isn't in that source anymore.")
            }
            var files = try SkillFolders.read(folder: found.folder.path).filter { $0.path != SkillFolders.markerFile }
            let marker = try JSONSerialization.data(withJSONObject: ["source": id.uuidString, "version": s.version ?? ""], options: [.sortedKeys])
            files.append(SkillFolders.File(path: SkillFolders.markerFile, data: marker))
            return files
        }
    }

    /// Puts `name` for `agents` on `d` (replacing what is there), turned on.
    func install(_ name: String, from origin: Origin, on d: Device, agents: [String], enabled: Bool = true,
                 done: @escaping (String?) -> Void = { _ in }) {
        let files: [SkillFolders.File]
        do { files = try self.files(name, from: origin) } catch { return done(error.localizedDescription) }
        if case .host = d {
            let size = files.reduce(0) { $0 + $1.data.count }
            guard size <= SkillFolders.maxWireBytes else {
                return done(String(format: "%@ is too large to copy to a server (%.1f MB; up to %.1f MB).", name,
                                   Double(size) / 1e6, Double(SkillFolders.maxWireBytes) / 1e6))
            }
        }
        var errors: [String] = []
        let group = DispatchGroup()
        let executable = executable(), wire = files.map(\.wire)
        for agent in agents {
            group.enter()
            run(Key(device: d, agent: agent, name: name), Step(on: enabled, put: true) { [weak self] finished in
                guard let self else { return finished("Corral is quitting.") }
                self.change(d, ["t": "skill-put", "agent": agent, "name": name, "files": wire, "enabled": enabled], local: { local in
                    try local.put(agent: agent, name: name, files: files, enabled: enabled)
                    if origin == .corral { _ = try? CommandLineLink.ensure(home: URL(fileURLWithPath: local.home), executable: executable) }
                }, done: finished)
            }, done: { error in
                if let error { errors.append(error) }
                group.leave()
            })
        }
        group.notify(queue: .main) { done(errors.first) }
    }

    /// Where a listed skill comes from.
    func origin(of skill: SkillFolders.Skill, on d: Device) -> Origin? {
        if skill.corral { return .corral }
        if let raw = skill.source, let id = UUID(uuidString: raw), source(id) != nil { return .source(id) }
        // Copies come from this Mac only.
        return d == .mac ? .local(agent: skill.agent) : nil
    }

    // MARK: Sources

    /// Fetches `url` as a new source: saved with its skills cached, none installed yet.
    func addSource(_ url: String, done: @escaping (Result<SkillSource, SkillSourceFetch.Failure>) -> Void) {
        guard let kind = SkillSourceFetch.parse(url) else {
            return done(.failure(.init("Not a source Corral reads: a GitHub repository or folder, a .zip or .tar.gz, or a SKILL.md, over https.")))
        }
        let title = SkillSourceFetch.title(kind)
        if sources.contains(where: { SkillSourceFetch.parse($0.url).map(SkillSourceFetch.title) == title }) {
            return done(.failure(.init("\(title) is already a source.")))
        }
        var s = SkillSource(url: url.trimmingCharacters(in: .whitespacesAndNewlines))
        fetching.insert(s.id)
        onChange()
        let dest = cache(s.id), load = load
        Task { @MainActor [weak self] in
            let result: Result<(version: String, skills: [SkillSourceFetch.Found]), Error>
            do { result = .success(try await SkillSourceFetch.fetch(kind, into: dest, load: load)) } catch { result = .failure(error) }
            guard let self else { return }
            self.fetching.remove(s.id)
            switch result {
            case .success(let r):
                s.version = r.version
                s.checked = Date()
                self.library[s.id] = r.skills
                self.manager?.setSkillSources(self.sources + [s])
                self.onChange()
                done(.success(s))
            case .failure(let error):
                try? FileManager.default.removeItem(at: dest)
                self.onChange()
                done(.failure(.init(error.localizedDescription)))
            }
        }
    }

    private func update(_ id: UUID, _ change: (inout SkillSource) -> Void) {
        guard let manager else { return }
        manager.setSkillSources(manager.workspace.settings.skillSources.map { s in
            var s = s
            if s.id == id { change(&s) }
            return s
        })
    }

    /// Asks each source what version it is at (the page opening; `force` from Check).
    func checkSources(force: Bool = false) {
        for s in sources where !fetching.contains(s.id) && (force || (s.checked.map { Date().timeIntervalSince($0) > Self.checkEvery } ?? true)) {
            guard let kind = SkillSourceFetch.parse(s.url) else { continue }
            fetching.insert(s.id)
            let load = load
            Task { @MainActor [weak self] in
                let latest = try? await SkillSourceFetch.latest(kind, load: load)
                guard let self else { return }
                self.fetching.remove(s.id)
                self.update(s.id) {
                    $0.checked = Date()
                    if let latest { $0.latest = latest == $0.version ? nil : latest }
                }
                self.onChange()
            }
        }
        onChange()
    }

    /// Fetches the source again and replaces its skills wherever they are installed (on or off), here and
    /// on connected servers.
    func updateSource(_ id: UUID, done: @escaping (String?) -> Void = { _ in }) {
        guard let s = source(id), let kind = SkillSourceFetch.parse(s.url), !fetching.contains(id) else { return done(nil) }
        fetching.insert(id)
        onChange()
        let dest = cache(id), load = load
        Task { @MainActor [weak self] in
            let result: Result<(version: String, skills: [SkillSourceFetch.Found]), Error>
            do { result = .success(try await SkillSourceFetch.fetch(kind, into: dest, load: load)) } catch { result = .failure(error) }
            guard let self else { return }
            self.fetching.remove(id)
            guard case .success(let r) = result else {
                self.onChange()
                if case .failure(let error) = result { done(error.localizedDescription) }
                return
            }
            self.library[id] = r.skills
            self.update(id) {
                $0.version = r.version
                $0.latest = nil
                $0.checked = Date()
            }
            self.reinstall(id, done: done)
        }
    }

    /// Puts the cached version of source `id`'s skills where they are installed.
    private func reinstall(_ id: UUID, done: @escaping (String?) -> Void) {
        let names = Set((library[id] ?? []).map(\.name))
        let group = DispatchGroup()
        var errors: [String] = []
        for d in devices {
            for skill in listing(d)?.skills ?? [] where skill.source == id.uuidString && names.contains(skill.name) {
                group.enter()
                install(skill.name, from: .source(id), on: d, agents: [skill.agent], enabled: skill.enabled) { error in
                    if let error { errors.append(error) }
                    group.leave()
                }
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.onChange()
            done(errors.first)
        }
    }

    /// Off: its skills move out of every agent here and on connected servers; on: they come back.
    func setSourceEnabled(_ id: UUID, _ on: Bool) {
        update(id) { $0.enabled = on }
        for d in devices {
            for skill in listing(d)?.skills ?? [] where skill.source == id.uuidString && skill.enabled != on {
                setEnabled(d, agent: skill.agent, name: skill.name, on)
            }
        }
        onChange()
    }

    /// Forgets the source; skills installed from it stay (they no longer update).
    func removeSource(_ id: UUID) {
        guard let manager else { return }
        manager.setSkillSources(manager.workspace.settings.skillSources.filter { $0.id != id })
        library[id] = nil
        try? FileManager.default.removeItem(at: cache(id))
        onChange()
    }
}
