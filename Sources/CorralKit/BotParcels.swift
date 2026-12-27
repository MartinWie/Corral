import CorralCore
import Foundation

/// Takes files that came with messages to the servers whose bots are to read them. Each goes once: there it has the
/// same id, and the server says what it has already.
final class BotParcels {
    private struct Key: Hashable { let host: UUID, id: String }
    private enum State {
        case sending
        case there(AttachedFile)
        case failed(String)
    }
    enum Answer: Equatable { case ready, wait, failed(String) }

    private unowned let manager: SessionManager
    let store: AttachmentStore
    private var states: [Key: State] = [:]
    /// Something arrived there, or won't.
    private let settled: (UUID) -> Void
    private static let reading = DispatchQueue(label: "corral.bots.attachments", qos: .userInitiated)

    init(_ manager: SessionManager, _ store: AttachmentStore, settled: @escaping (UUID) -> Void) {
        (self.manager, self.store, self.settled) = (manager, store, settled)
    }

    /// Whether `host` has the message's `files`; starts sending what it lacks. Those that came `earlier` go too, but
    /// one that can't doesn't hold the message up.
    func ready(_ files: [AttachedFile], earlier: [AttachedFile] = [], on host: UUID) -> Answer {
        var waits = false, why: String?
        for (file, needed) in files.map({ ($0, true) }) + earlier.map({ ($0, false) }) {
            // Gone here: the message goes without it.
            guard let here = store.find(file) else { continue }
            let key = Key(host: host, id: file.id)
            switch states[key] {
            case .there: break
            case .sending: waits = true
            case .failed(let reason): if needed { why = why ?? reason }
            case nil:
                guard case .connected(let info) = manager.hosts.state(host) else { return .wait }
                guard info.features.contains(AttachedFile.feature) else {
                    if needed { return .failed("\(manager.serverName(host)) runs an older Corral server, which takes no files. Update it in Settings › Servers, then send it again.") }
                    continue
                }
                states[key] = .sending
                waits = true
                send(here, key, size: AttachmentStore.size(here.path) ?? 0, offset: nil, stuck: 0)
            }
        }
        return why.map(Answer.failed) ?? (waits ? .wait : .ready)
    }

    /// With a new message, what failed is tried once more.
    func forgetFailures() { states = states.filter { if case .failed = $0.value { false } else { true } } }

    /// The file as `host` has it (nil: this Mac).
    func file(_ file: AttachedFile, on host: UUID?) -> AttachedFile? {
        guard let host else { return store.find(file) }
        if case .there(let f)? = states[Key(host: host, id: file.id)] { return f }
        return nil
    }

    /// `offset` nil: asks how much is there. `stuck`: times in a row it didn't grow.
    private func send(_ file: AttachedFile, _ key: Key, size: Int64, offset: Int64?, stuck: Int) {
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
                self.manager.hosts.request(key.host, m, timeout: 60) { [weak self] r in
                    guard let self else { return }
                    guard let r else {
                        // Lost with the connection, whose new state comes after this, or too late.
                        return DispatchQueue.main.asyncAfter(deadline: .now() + BotManager.askAgain) { [weak self] in
                            guard let self else { return }
                            // It starts over once it is back (`hostsChanged`), from what is there.
                            guard self.manager.hosts.state(key.host).isConnected else { return self.end(key, nil) }
                            guard stuck < 2 else { return self.end(key, .failed("\(self.manager.serverName(key.host)) didn't take “\(file.name)”. Send it again.")) }
                            self.send(file, key, size: size, offset: nil, stuck: stuck + 1)
                        }
                    }
                    guard let have = (r["have"] as? NSNumber)?.int64Value else {
                        return self.end(key, .failed(r["error"] as? String ?? "\(self.manager.serverName(key.host)) didn't take “\(file.name)”."))
                    }
                    if let path = r["path"] as? String, let there = AttachedFile.split("\"\(path)\"").files.first { return self.end(key, .there(there)) }
                    let stuck = offset.map { have > $0 } == true ? 0 : stuck + 1
                    guard stuck < 4 else { return self.end(key, .failed("\(self.manager.serverName(key.host)) didn't take “\(file.name)”.")) }
                    self.send(file, key, size: size, offset: have, stuck: stuck)
                }
            }
        }
    }

    private func end(_ key: Key, _ state: State?) {
        states[key] = state
        settled(key.host)
    }
}
