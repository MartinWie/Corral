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
    /// A session's close on its way to its host: `waiting` until the host connects, then `sent` until it
    /// answers. The id ties an answer to its request: one for a close since withdrawn or replaced changes nothing.
    private enum Close: Equatable { case waiting, sent(UUID) }
    private var closes: [UUID: [UUID: Close]] = [:] {
        didSet { if closes.mapValues({ Set($0.keys) }) != oldValue.mapValues({ Set($0.keys) }) { onLeaving(closes.mapValues { Set($0.keys) }) } }
    }
    /// The closes no host has confirmed yet changed (kept for the next launch).
    var onLeaving: ([UUID: Set<UUID>]) -> Void = { _ in }

    /// Closes the last run couldn't deliver.
    func restoreCloses(_ waiting: [UUID: Set<UUID>]) {
        for (host, sessions) in waiting { for s in sessions where closes[host]?[s] == nil { closes[host, default: [:]][s] = .waiting } }
    }

    /// Sessions on `host` that are on their way out: a `list` answered before their close still has them.
    func leaving(_ host: UUID) -> Set<UUID> { Set((closes[host] ?? [:]).keys) }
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
        if host.box != nil { return sandboxEnvironment() }
        var env = environment()
        if host.usesPassword, let me = askpass, let server = askpassServer() {
            env.merge(host.askpassEnvironment(askpass: me, socket: server.path)) { _, new in new }
        }
        return env
    }

    /// With the folder of what runs sandboxes.
    var sandboxEnvironment: () -> [String: String] = { [:] }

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
    func mayRun(_ agent: AgentKind, on id: UUID) -> Bool {
        Self.mayRun(agent, on: wanted.first { $0.id == id }, state(id), last: lastInfo[id])
    }

    static func mayRun(_ agent: AgentKind, on host: RemoteHost?, _ state: HostState, last: HostInfo?) -> Bool {
        // A sandbox has what was chosen, also before it is built.
        if let box = host?.box { return agent == .shell || box.agents.contains(agent) }
        if case .connected(let info) = state { return info.has(agent) }
        return last?.has(agent) ?? true
    }

    // MARK: Server updates

    /// The server build this app installs (its bundled one); nil without one (tests, a bare build).
    var bundledBuild: Int?
    var bundledVersion: String?
    /// An install or update of a host's server; `copied`: its new files wait for the running one to restart.
    enum Update { case copying, copied }
    private var updates: [UUID: Update] = [:]
    /// Hosts asked about an update this run (opening a session there asks once).
    var askedToUpdate: Set<UUID> = []

    /// Connected to a server older than the bundled one (a build-less server counts as older).
    func behind(_ id: UUID) -> Bool {
        guard let bundledBuild, case .connected(let info) = state(id) else { return false }
        return Self.isOlder(info.build, info.app, than: bundledBuild, bundledVersion)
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
    func awaitsRestart(_ id: UUID) -> Bool {
        guard updates[id] == .copied else { return false }
        if case .needsUpdate = state(id) { return true }
        return behind(id)
    }

    /// Whether an install or update is copying there (Settings › Servers or a session's question).
    func isCopying(_ id: UUID) -> Bool { updates[id] == .copying }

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
        guard let platform = probe.platform else { return .failure(.failed("Unsupported server platform")) }
        return await copyServer(to: host.id) { await self.copy(to: host, platform: platform) }
    }

    /// Runs `copy` as `id`'s one install or update.
    @MainActor
    func copyServer(to id: UUID, _ copy: () async -> Result<Void, HostInstaller.Failure>) async -> Result<Void, HostInstaller.Failure> {
        guard !isCopying(id) else { return .failure(.failed("Corral is already copying its server there")) }
        let before = updates.updateValue(.copying, forKey: id)
        let result = await copy()
        // Until a connection reports the bundled build (the old server may keep running meanwhile).
        if case .success = result { updates[id] = wanted.contains { $0.id == id } ? .copied : nil } else { updates[id] = before }
        return result
    }

    @MainActor
    private func copy(to host: RemoteHost, platform: String) async -> Result<Void, HostInstaller.Failure> {
        let installer = HostInstaller(host: host, environment: environment(for: host))
        if platform.hasPrefix("linux-") { return await installer.installLinux(platform: platform) }
        guard let payload = HostInstaller.Payload.app() else {
            return .failure(.failed("This build of Corral runs outside its app, which holds the server to copy"))
        }
        return await installer.install(payload)
    }

    /// Ends the host's server (and its sessions there); the connection starts the installed one.
    func restartServer(_ id: UUID) {
        connections[id]?.restartServer()
    }

    /// Short: a socket path has room for 104 bytes.
    func relayPath(_ id: UUID) -> String {
        relayDir.appendingPathComponent(id.uuidString.prefix(8).lowercased() + ".sock").path
    }

    /// The sandboxes that run: the others have no connection (`SandboxManager`).
    private(set) var awake: Set<UUID> = []

    func wake(_ id: UUID) {
        guard awake.insert(id).inserted else { return retry(id) }
        sync(wanted)
    }

    func sleep(_ id: UUID) { if awake.remove(id) != nil { sync(wanted) } }

    /// Connects to `hosts` and drops the rest. A host whose address, key or port changed starts over; a renamed one
    /// keeps its connection (its notices in panes keep the old name until it reconnects).
    func sync(_ hosts: [RemoteHost]) {
        wanted = hosts
        closes = closes.filter { id, _ in hosts.contains { $0.id == id } }
        let ids = Set(hosts.map(\.id))
        awake.formIntersection(ids)
        updates = updates.filter { ids.contains($0.key) }
        askedToUpdate.formIntersection(ids)
        lastInfo = lastInfo.filter { ids.contains($0.key) }
        let byId = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func runs(_ host: RemoteHost) -> Bool { host.box == nil || awake.contains(host.id) }
        for (id, c) in connections {
            if let host = byId[id], host.reaches(like: c.host), runs(host) { continue }
            connections[id] = nil
            stopping.insert(id)
            c.stop { [weak self] in
                guard let self else { return }
                self.stopping.remove(id)
                self.sync(self.wanted)
            }
        }
        for host in hosts where connects && connections[host.id] == nil && !stopping.contains(host.id) && runs(host) {
            let c = HostConnection(host: host, relay: relayPath(host.id), environment: environment(for: host))
            let id = host.id
            c.onState = { [weak self] s in
                guard let self else { return }
                if case .connected(let info) = s {
                    self.lastInfo[id] = info
                    self.sendCloses(id)
                    // Restarted on the new build.
                    if self.updates[id] == .copied, !self.behind(id) { self.updates[id] = nil }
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
        closes[host, default: [:]][session] = .waiting
        if case .connected = state(host) { sendCloses(host) }
    }

    /// Started again (a reopen): its close, waiting or sent, must not go out (again) and end it.
    func cancelClose(_ session: UUID, on host: UUID) { setClose(session, on: host, nil) }

    private func setClose(_ session: UUID, on host: UUID, _ close: Close?) {
        var sessions = closes[host] ?? [:]
        sessions[session] = close
        closes[host] = sessions.isEmpty ? nil : sessions
    }

    private func sendCloses(_ host: UUID) {
        guard let c = connections[host] else { return }
        for (s, close) in closes[host] ?? [:] where close == .waiting {
            let sent = Close.sent(UUID())
            setClose(s, on: host, sent)
            c.request(["t": "close", "session": s.uuidString]) { [weak self] reply in
                guard let self, self.closes[host]?[s] == sent else { return }
                // Lost before it answered: tried again on the next connect.
                self.setClose(s, on: host, reply == nil ? .waiting : nil)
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
