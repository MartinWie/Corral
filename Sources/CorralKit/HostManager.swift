import AppKit
import CorralCore
import Network

/// The app's connections to other machines (Settings › Servers): one per saved host, with the socket
/// its panes attach through. All are tried and checked again after sleep and when the network changes
/// (a dead link would otherwise take ssh's keepalive ~45 s to notice). Main thread, as `SessionManager`.
final class HostManager {
    private(set) var connections: [UUID: HostConnection] = [:]
    /// A host's state as it changes (main queue).
    var onState: (UUID, HostState) -> Void = { _, _ in }
    private let relayDir: URL
    private let environment: () -> [String: String]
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

    func state(_ id: UUID) -> HostState { connections[id]?.state ?? .stopped }

    /// Short: a socket path has room for 104 bytes.
    func relayPath(_ id: UUID) -> String {
        relayDir.appendingPathComponent(id.uuidString.prefix(8).lowercased() + ".sock").path
    }

    /// Connects to `hosts` and drops the rest. A host whose address changed starts over; a renamed one
    /// keeps its connection (its notices in panes keep the old name until it reconnects).
    func sync(_ hosts: [RemoteHost]) {
        wanted = hosts
        let byId = Dictionary(hosts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for (id, c) in connections {
            if let host = byId[id], host.target == c.host.target, host.via == c.host.via { continue }
            connections[id] = nil
            stopping.insert(id)
            c.stop { [weak self] in
                guard let self else { return }
                self.stopping.remove(id)
                self.sync(self.wanted)
            }
        }
        for host in hosts where connections[host.id] == nil && !stopping.contains(host.id) {
            let c = HostConnection(host: host, relay: relayPath(host.id), environment: environment())
            let id = host.id
            c.onState = { [weak self] s in self?.onState(id, s) }
            connections[id] = c
            c.start()
        }
        watch(!connections.isEmpty)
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
    }
}
