import CorralCore
import Foundation

/// Takes files that came with messages to the servers whose bots are to read them. Each goes once: there it has the
/// same id, and the server says what it has already.
final class BotParcels {
    /// Where a bot opens files: on a machine (`host` nil: this Mac), or in a container there.
    struct Spot: Hashable {
        var host: UUID?
        var container: BotConnection?
        var isHere: Bool { host == nil && container == nil }

        init(_ bot: Bot) { (host, container) = (bot.host, bot.connection?.container == nil ? nil : bot.connection) }
        fileprivate init(machine: UUID?) { host = machine }

        static func == (a: Spot, b: Spot) -> Bool { a.host == b.host && a.container?.container == b.container?.container && a.container?.user == b.container?.user }
        func hash(into h: inout Hasher) {
            h.combine(host)
            h.combine(container?.container)
        }
    }
    private struct Key: Hashable { let spot: Spot, id: String }
    private enum State {
        case sending
        case there(AttachedFile)
        case failed(String)
    }
    enum Answer: Equatable { case ready, wait, failed(String) }

    private unowned let manager: SessionManager
    let store: AttachmentStore
    private var states: [Key: State] = [:]
    /// Machines with a file on its way into a container: one at a time, each is a connection of its own.
    private var placing: Set<UUID?> = []
    static let placeLimit: TimeInterval = 120
    /// Something arrived there, or won't.
    private let settled: (UUID?) -> Void
    private static let reading = DispatchQueue(label: "corral.bots.attachments", qos: .userInitiated)

    init(_ manager: SessionManager, _ store: AttachmentStore, settled: @escaping (UUID?) -> Void) {
        (self.manager, self.store, self.settled) = (manager, store, settled)
    }

    /// Whether the message's `files` are there; starts sending those that aren't. Those that came `earlier` go too, but
    /// one that can't doesn't hold the message up.
    func ready(_ files: [AttachedFile], earlier: [AttachedFile] = [], at spot: Spot) -> Answer {
        guard !spot.isHere else { return .ready }
        var waits = false, why: String?
        for (file, needed) in files.map({ ($0, true) }) + earlier.map({ ($0, false) }) {
            // Gone here: the message goes without it.
            guard let here = store.find(file) else { continue }
            var state = spot.host.map { on($0, here) } ?? .there(here)
            if case .there(let f) = state, let c = spot.container { state = within(c, spot, f) }
            switch state {
            case .there: break
            case .sending: waits = true
            case .failed(let reason): if needed { why = why ?? reason }
            }
        }
        return why.map(Answer.failed) ?? (waits ? .wait : .ready)
    }

    private func on(_ host: UUID, _ here: AttachedFile) -> State {
        let key = Key(spot: Spot(machine: host), id: here.id)
        if let known = states[key] { return known }
        guard case .connected(let info) = manager.hosts.state(host) else { return .sending }
        guard info.features.contains(AttachedFile.feature) else {
            return .failed("\(manager.serverName(host)) runs an older Corral server, which takes no files. Update it in Settings › Servers, then send it again.")
        }
        states[key] = .sending
        send(here, key, host, size: AttachmentStore.size(here.path) ?? 0, offset: nil, stuck: 0)
        return .sending
    }

    /// `file` as its machine has it.
    private func within(_ c: BotConnection, _ spot: Spot, _ file: AttachedFile) -> State {
        let key = Key(spot: spot, id: file.id)
        if let known = states[key] { return known }
        guard !placing.contains(spot.host) else { return .sending }
        guard let size = store.find(file).flatMap({ AttachmentStore.size($0.path) }), let script = c.placing(file, size: size), let inside = c.inside(file),
              let run = manager.bots.links.reader(script, on: spot.host) else { return .failed("“\(file.name)” couldn't be handed over.") }
        states[key] = .sending
        placing.insert(spot.host)
        Task { [weak self] in
            let r = await run(Self.placeLimit)
            DispatchQueue.main.async {
                self?.placing.remove(spot.host)
                self?.end(key, r.status == 0 ? .there(inside) : .failed("“\(file.name)” couldn't be put into its container."))
            }
        }
        return .sending
    }

    /// With a new message, what failed is tried once more.
    func forgetFailures() { states = states.filter { if case .failed = $0.value { false } else { true } } }

    /// The file as a bot there finds it.
    func file(_ file: AttachedFile, at spot: Spot) -> AttachedFile? {
        guard !spot.isHere else { return store.find(file) }
        if case .there(let f)? = states[Key(spot: spot, id: file.id)] { return f }
        return nil
    }

    /// `offset` nil: asks how much is there. `stuck`: times in a row it didn't grow.
    private func send(_ file: AttachedFile, _ key: Key, _ host: UUID, size: Int64, offset: Int64?, stuck: Int) {
        Self.reading.async { [weak self] in
            let data = offset.flatMap { AttachmentStore.read(file.path, offset: $0, count: AttachedFile.maxPart) }
            DispatchQueue.main.async {
                guard let self else { return }
                var m: [String: Any] = ["t": AttachedFile.feature, "file": file.id, "name": file.name, "size": size]
                if let offset {
                    guard let data, !data.isEmpty else { return self.end(key, .failed("“\(file.name)” can't be read any more.")) }
                    m["offset"] = offset
                    m["data"] = data.base64EncodedString()
                }
                self.manager.hosts.request(host, m, timeout: 60) { [weak self] r in
                    guard let self else { return }
                    guard let r else {
                        // Lost with the connection, whose new state comes after this, or too late.
                        return DispatchQueue.main.asyncAfter(deadline: .now() + BotManager.askAgain) { [weak self] in
                            guard let self else { return }
                            // It starts over once it is back (`hostsChanged`), from what is there.
                            guard self.manager.hosts.state(host).isConnected else { return self.end(key, nil) }
                            guard stuck < 2 else { return self.end(key, .failed("\(self.manager.serverName(host)) didn't take “\(file.name)”. Send it again.")) }
                            self.send(file, key, host, size: size, offset: nil, stuck: stuck + 1)
                        }
                    }
                    guard let have = (r["have"] as? NSNumber)?.int64Value else {
                        return self.end(key, .failed(r["error"] as? String ?? "\(self.manager.serverName(host)) didn't take “\(file.name)”."))
                    }
                    if let path = r["path"] as? String, let there = AttachedFile.split("\"\(path)\"").files.first { return self.end(key, .there(there)) }
                    let stuck = offset.map { have > $0 } == true ? 0 : stuck + 1
                    guard stuck < 4 else { return self.end(key, .failed("\(self.manager.serverName(host)) didn't take “\(file.name)”.")) }
                    self.send(file, key, host, size: size, offset: have, stuck: stuck)
                }
            }
        }
    }

    private func end(_ key: Key, _ state: State?) {
        states[key] = state
        settled(key.spot.host)
    }
}
