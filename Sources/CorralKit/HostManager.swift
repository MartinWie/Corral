import AppKit
import CorralCore
import Network

/// The app's connections to other machines (Settings › Servers): one per saved host, with the socket
/// its panes attach through. All are tried and checked again after sleep and when the network changes
/// (a dead link would otherwise take ssh's keepalive ~45 s to notice). Main thread, as `SessionManager`.
final class HostManager {
    /// What rows show for a session whose host was removed from Settings.
    static let removedName = "Removed server"

    private(set) var connections: [UUID: HostConnection] = [:]
    /// A host's state as it changes (main queue).
    var onState: (UUID, HostState) -> Void = { _, _ in }
    private let relayDir: URL
    let environment: () -> [String: String]
    /// Each hook from a host, and whether its server held it while no app was connected (main queue).
    var onHook: (UUID, HookWire.Message, Bool) -> Void = { _, _, _ in }
    /// What else a host's server pushes: relayed `corral` requests (main queue).
    var onPush: (UUID, [String: Any]) -> Void = { _, _ in }
    /// Woke, or the network changed (this Mac's addresses may have too).
    var onNetwork: () -> Void = {}
    /// Sessions closed while their host was out of reach: ended there once it connects.
    private(set) var closing: [UUID: Set<UUID>] = [:] { didSet { if closing != oldValue { noteWaiting() } } }
    /// Closes sent and not answered yet: a `list` answered before them still has these sessions.
    private var ending: [UUID: Set<UUID>] = [:] { didSet { if ending != oldValue { noteWaiting() } } }
    /// Closes no host has confirmed yet, for the next launch.
    var onWaitingCloses: ([UUID: Set<UUID>]) -> Void = { _ in }
    private func noteWaiting() { onWaitingCloses(closing.merging(ending) { $0.union($1) }) }

    /// Closes the last run couldn't deliver.
    func restoreClosing(_ waiting: [UUID: Set<UUID>]) { closing.merge(waiting) { $0.union($1) } }

    /// Sessions on `host` that are on their way out (waiting or sent).
    func leaving(_ host: UUID) -> Set<UUID> { (closing[host] ?? []).union(ending[host] ?? []) }
    /// Off (tests): hosts are kept; nothing connects or looks for hosts to offer.
    var connects = true
    private var wanted: [RemoteHost] = []
    /// Hosts whose connection is stopping: a new one waits until it let go of the relay socket.
    private(set) var stopping: Set<UUID> = []
    private var wake: NSObjectProtocol?
    private var monitor: NWPathMonitor?
    private var lastPath: (status: NWPath.Status, interfaces: [String])?

    /// `environment`: ssh's, with the login shell's PATH (ProxyCommand tools) and SSH_AUTH_SOCK.
    init(relayDir: URL, environment: @escaping () -> [String: String] = { ShellEnvironment.childEnvironment() }) {
        self.relayDir = relayDir
        self.environment = environment
    }

    deinit {
        if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
        monitor?.cancel()
    }

    /// ssh's environment for `host`: with the app as askpass when it logs in with a password.
    func environment(for host: RemoteHost) -> [String: String] {
        var env = environment()
        if host.usesPassword, let me = askpass, let server = askpassServer() {
            env.merge(host.askpassEnvironment(askpass: me, socket: server.path)) { _, new in new }
        }
        return env
    }

    private var askpassListener: AskpassServer?

    /// Started with the first password host (beside corral.sock).
    private func askpassServer() -> AskpassServer? {
        if let askpassListener { return askpassListener }
        let s = AskpassServer(path: relayDir.deletingLastPathComponent().appendingPathComponent("askpass.sock").path,
                              hosts: { [weak self] in self?.wanted ?? [] })
        do { try s.start() } catch { Diag.log("Corral: askpass socket failed: \(error)"); return nil }
        askpassListener = s
        return s
    }

    /// The app's binary (it answers ssh's password prompt); nil outside the app (tests, `swift run`).
    var askpass: String? = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.executablePath : nil

    func state(_ id: UUID) -> HostState { connections[id]?.state ?? .stopped }

    /// Each host's last hello, kept while it's offline.
    private(set) var lastInfo: [UUID: HostInfo] = [:]

    /// Whether `agent` may start on `id`: its server has it, or had it when last connected; yes when never connected.
    func mayRun(_ agent: AgentKind, on id: UUID) -> Bool { Self.mayRun(agent, state(id), last: lastInfo[id]) }

    static func mayRun(_ agent: AgentKind, _ state: HostState, last: HostInfo?) -> Bool {
        if case .connected(let info) = state { return info.has(agent) }
        return last?.has(agent) ?? true
    }

    // MARK: Server updates

    /// The server build this app installs (its bundled one); nil without one (tests, a bare build).
    var bundledBuild: Int?
    var bundledVersion: String?
    /// Hosts whose files were updated while their old server kept running: a restart switches over.
    private(set) var updated: Set<UUID> = []
    /// Hosts asked about an update this run (opening a session there asks once).
    var askedToUpdate: Set<UUID> = []

    /// Connected to a server older than the bundled one (a build-less server counts as older).
    func behind(_ id: UUID) -> Bool {
        guard let bundledBuild, case .connected(let info) = state(id) else { return false }
        let older = Self.isOlder(info.build, info.app, than: bundledBuild, bundledVersion)
        return older || !Set(RemoteHost.serverFeatures).isSubset(of: info.features)
    }

    /// By version, then build: a test build's number (commits on its branch) can be past the next release's.
    static func isOlder(_ build: Int?, _ version: String?, than bundled: Int, _ bundledVersion: String?) -> Bool {
        if let version, let bundledVersion {
            let order = version.compare(bundledVersion, options: .numeric)
            if order != .orderedSame { return order == .orderedAscending }
        }
        return (build ?? 0) < bundled
    }

    /// Whether `id`'s new files wait for its server to restart.
    func awaitsRestart(_ id: UUID) -> Bool { updated.contains(id) && behind(id) }

    /// Hosts an install or update is copying to (Settings › Servers or a session's question).
    private(set) var installing: Set<UUID> = []

    /// Checks what the host is and copies this app's server there (the running one keeps going).
    @MainActor
    func installServer(on host: RemoteHost) async -> Result<Void, HostInstaller.Failure> {
        let installer = HostInstaller(host: host, environment: environment(for: host))
        switch await installer.probe() {
        case .failure(let f): return .failure(f)
        case .success(let p): return await installServer(on: host, probe: p)
        }
    }

    @MainActor
    func installServer(on host: RemoteHost, probe: HostInstaller.Probe) async -> Result<Void, HostInstaller.Failure> {
        guard installing.insert(host.id).inserted else { return .failure(.failed("Corral is already copying its server there")) }
        defer { installing.remove(host.id) }
        guard let platform = probe.platform else { return .failure(.failed("Unsupported server platform")) }
        let installer = HostInstaller(host: host, environment: environment(for: host))
        let result: Result<Void, HostInstaller.Failure>
        if platform.hasPrefix("linux-") {
            result = await installer.installLinux(platform: platform)
        } else if let payload = HostInstaller.Payload.app() {
            result = await installer.install(payload)
        } else { return .failure(.failed("This build of Corral runs outside its app, which holds the server to copy")) }
        // Until a connection reports the bundled build (the old server may keep running meanwhile).
        if case .success = result { updated.insert(host.id) }
        return result
    }

    /// Ends the host's server (and its sessions there); the connection starts the installed one.
    func restartServer(_ id: UUID) {
        request(id, ["t": "quit"]) { _ in }
    }

    /// Short: a socket path has room for 104 bytes.
    func relayPath(_ id: UUID) -> String {
        relayDir.appendingPathComponent(id.uuidString.prefix(8).lowercased() + ".sock").path
    }

    /// Connects to `hosts` and drops the rest. A host whose address, key or port changed starts over; a renamed one
    /// keeps its connection (its notices in panes keep the old name until it reconnects).
    func sync(_ hosts: [RemoteHost]) {
        wanted = hosts
        closing = closing.filter { id, _ in hosts.contains { $0.id == id } }
        let ids = Set(hosts.map(\.id))
        updated.formIntersection(ids)
        askedToUpdate.formIntersection(ids)
        lastInfo = lastInfo.filter { ids.contains($0.key) }
        let byId = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, c) in connections {
            if let host = byId[id], host.reaches(like: c.host) { continue }
            connections[id] = nil
            stopping.insert(id)
            c.stop { [weak self] in
                guard let self else { return }
                self.stopping.remove(id)
                self.sync(self.wanted)
            }
        }
        for host in hosts where connects && connections[host.id] == nil && !stopping.contains(host.id) {
            let c = HostConnection(host: host, relay: relayPath(host.id), environment: environment(for: host))
            let id = host.id
            c.onState = { [weak self] s in
                guard let self else { return }
                if case .connected(let info) = s {
                    self.lastInfo[id] = info
                    self.flushClosing(id)
                    // Restarted on the new build.
                    if !self.behind(id) { self.updated.remove(id) }
                }
                self.onState(id, s)
            }
            c.onHook = { [weak self] m, held in self?.onHook(id, m, held) }
            c.onPush = { [weak self] m in self?.onPush(id, m) }
            connections[id] = c
            c.start()
        }
        watch(!connections.isEmpty)
    }

    /// A request to `host`'s server; nil when it isn't connected or doesn't answer.
    func request(_ host: UUID, _ message: [String: Any], timeout: TimeInterval = 10, _ reply: @escaping ([String: Any]?) -> Void) {
        guard let c = connections[host] else { return reply(nil) }
        c.request(message, timeout: timeout, reply)
    }

    /// A message to `host`'s server that wants no reply.
    func post(_ host: UUID, _ message: [String: Any]) { connections[host]?.post(message) }

    /// Ends `session` on `host`, now or once it connects (a removed host's are dropped).
    func close(_ session: UUID, on host: UUID) {
        closing[host, default: []].insert(session)
        if case .connected = state(host) { flushClosing(host) }
    }

    /// Started again (a reopen): a close still waiting would end it.
    func cancelClose(_ session: UUID, on host: UUID) {
        closing[host]?.remove(session)
        if closing[host]?.isEmpty == true { closing[host] = nil }
    }

    private func flushClosing(_ host: UUID) {
        guard let sessions = closing.removeValue(forKey: host), let c = connections[host] else { return }
        for s in sessions {
            ending[host, default: []].insert(s)
            c.request(["t": "close", "session": s.uuidString]) { [weak self] reply in
                guard let self else { return }
                self.ending[host]?.remove(s)
                if self.ending[host]?.isEmpty == true { self.ending[host] = nil }
                // Lost before it answered: tried again on the next connect.
                if reply == nil { self.closing[host, default: []].insert(s) }
            }
        }
    }

    /// The user logged in or installed: no waiting for the next retry.
    func retry(_ id: UUID) { connections[id]?.retryNow() }

    func stopAll() {
        sync([])
    }

    private func checkAll() {
        for c in connections.values {
            c.retryNow()
            c.verify()
        }
    }

    private func watch(_ on: Bool) {
        guard on != (wake != nil) else { return }
        if on {
            wake = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.checkAll()
                self?.onNetwork()
            }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self, weak m] path in
                let now = (path.status, path.availableInterfaces.map(\.name))
                DispatchQueue.main.async {
                    // One from a monitor already cancelled would set `lastPath` again.
                    guard let self, let m, self.monitor === m else { return }
                    self.networkChanged(now)
                }
            }
            m.start(queue: DispatchQueue(label: "corral.hosts.network"))
            monitor = m
        } else {
            if let wake { NSWorkspace.shared.notificationCenter.removeObserver(wake) }
            wake = nil
            monitor?.cancel()
            monitor = nil
            lastPath = nil
        }
    }

    private func networkChanged(_ now: (status: NWPath.Status, interfaces: [String])) {
        defer { lastPath = now }
        // The monitor reports the current path first: nothing changed yet.
        guard let last = lastPath, last.status != now.status || last.interfaces != now.interfaces, now.status == .satisfied else { return }
        checkAll()
        onNetwork()
    }
}
