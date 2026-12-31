import CorralCore
import Foundation

/// Keeps each saved host's agent conversations copied to this Mac (`HostMirror`, in `hosts/<id>/` beside
/// the relay sockets) and indexed, so they stay searchable and can be continued here once the host is
/// gone. Runs in the background over the host's connection: one file part at a time (the connection
/// also carries its terminals), files written off the main thread. One pass per host at a time; asking
/// during one runs another after it. Main queue.
final class HostMirrorSync {
    weak var manager: SessionManager?
    let root: URL
    /// File work; the mirrors are touched only here.
    private let io = DispatchQueue(label: "corral.mirror", qos: .utility)
    private var mirrors: [UUID: HostMirror] = [:]
    /// A host's pass while it runs: `again` when more changed meanwhile, `dropping` when the host was removed
    /// (its end deletes the copy instead).
    private enum Pass { case running, again, dropping }
    private var passes: [UUID: Pass] = [:]
    private var soon: [UUID: DispatchWorkItem] = [:]
    /// Each host's copy after its last pass (Settings › Servers). Main queue.
    private(set) var usage: [UUID: HostMirror.Usage] = [:]
    /// A host's usage changed.
    var onUsage: ((UUID) -> Void)?
    /// After a pass: bytes copied and how long it took (benches, tests).
    var onPass: ((UUID, Int64, TimeInterval) -> Void)?
    /// How long hooks are gathered before a pass (a turn's end brings several).
    var delay: TimeInterval = 5
    /// Off: no passes (test fixtures, whose `via` hosts would list this Mac's own conversations).
    var enabled = true

    init(root: URL) { self.root = root }

    func dir(_ host: UUID) -> URL { root.appendingPathComponent(host.uuidString) }

    var busy: Bool { !passes.isEmpty }

    /// A pass a little later, unless one is already waiting (a busy host doesn't push it back forever).
    func schedule(_ host: UUID) {
        guard soon[host] == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.soon[host] = nil
            self?.sync(host)
        }
        soon[host] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func sync(_ host: UUID) {
        guard enabled, let manager, case .connected = manager.hosts.state(host), passes[host] != .dropping else { return }
        guard passes.updateValue(passes[host] == nil ? .running : .again, forKey: host) == nil else { return }
        let started = Date()
        manager.hosts.request(host, ["t": "transcripts"]) { [weak self] reply in
            guard let self else { return }
            // No answer, or an error.
            guard reply?["t"] as? String == "transcripts" else { return self.finish(host, started, 0) }
            // Removed meanwhile: no copy made again.
            guard self.manager?.workspace.settings.hosts.contains(where: { $0.id == host }) == true else { return self.finish(host, started, 0) }
            nonisolated(unsafe) let files = reply?["files"] as? [[String: Any]] ?? []
            let claude = reply?["claude"] as? String, pi = reply?["pi"] as? String
            let complete = reply?["truncated"] as? Bool == false
            let dir = self.dir(host)
            let limit = self.manager?.workspace.settings.mirrorLimitGB.map { Int64($0) << 30 }
            self.io.async {
                // Thousands on a busy server: not on the main thread.
                let entries = files.compactMap(TranscriptFiles.Entry.init(wire:))
                let mirror = self.mirrors[host] ?? HostMirror(dir: dir)
                self.mirrors[host] = mirror
                let needs = mirror.plan(claude: claude, pi: pi, files: entries, complete: complete, limit: limit)
                DispatchQueue.main.async { self.fetch(host, needs, 0, needs.first?.offset ?? 0, started, 0) }
            }
        }
    }

    /// Fetches `needs[i]` from `offset`, then the rest; indexes when all are here.
    private func fetch(_ host: UUID, _ needs: [HostMirror.Need], _ i: Int, _ offset: Int64, _ started: Date, _ copied: Int64) {
        guard let manager, case .connected = manager.hosts.state(host), passes[host] != .dropping else {
            return io.async { self.mirrors[host]?.save(); DispatchQueue.main.async { self.finish(host, started, copied) } }
        }
        var i = i, offset = offset
        while i < needs.count, offset >= needs[i].size {
            i += 1
            offset = i < needs.count ? needs[i].offset : 0
            // Progress kept every so often: a quit mid-pass resumes from there.
            if i % 20 == 0 { io.async { self.mirrors[host]?.save() } }
        }
        guard i < needs.count else { return index(host, started, copied) }
        let need = needs[i]
        let length = Int(min(Int64(TranscriptFiles.maxRead), need.size - offset))
        manager.hosts.request(host, ["t": "read", "agent": need.agent, "path": need.path, "offset": offset, "length": length]) { [weak self] reply in
            guard let self else { return }
            guard reply?["t"] as? String == "read", let b64 = reply?["data"] as? String,
                  let inode = (reply?["inode"] as? NSNumber)?.int64Value else {
                // Gone or unreadable there: the next file.
                return self.fetch(host, needs, i, need.size, started, copied)
            }
            self.io.async {
                let data = Data(base64Encoded: b64) ?? Data()
                let ok = !data.isEmpty && (self.mirrors[host]?.write(need, offset: offset, data: data, inode: inode) ?? false)
                DispatchQueue.main.async {
                    self.fetch(host, needs, i, ok ? offset + Int64(data.count) : need.size, started, copied + (ok ? Int64(data.count) : 0))
                }
            }
        }
    }

    /// Indexes what came (nothing new: nothing to index), then looks for conversations for Closed.
    private func index(_ host: UUID, _ started: Date, _ copied: Int64) {
        io.async {
            guard let mirror = self.mirrors[host] else { return DispatchQueue.main.async { self.finish(host, started, copied) } }
            mirror.save()
            let piRemote = mirror.state.pi, claude = mirror.claudeRoot, pi = mirror.piRoot, usage = mirror.usage
            DispatchQueue.main.async {
                self.note(host, usage)
                guard copied > 0, let manager = self.manager, self.passes[host] != .dropping else {
                    // Nothing new, but ones held back last time (or a reset mark) still get their look.
                    if let manager = self.manager, self.passes[host] != .dropping { manager.addFoundConversations(on: host) }
                    return self.finish(host, started, copied)
                }
                manager.index.refreshMirror(claude: claude, pi: pi, piRemote: piRemote, host: host) { [weak self] in
                    self?.manager?.addFoundConversations(on: host)
                    self?.finish(host, started, copied)
                }
            }
        }
    }

    private func finish(_ host: UUID, _ started: Date, _ copied: Int64) {
        let pass = passes.removeValue(forKey: host)
        onPass?(host, copied, Date().timeIntervalSince(started))
        switch pass {
        case .dropping: delete(host)
        case .again: sync(host)
        case .running, nil: break
        }
    }

    private func note(_ host: UUID, _ now: HostMirror.Usage?) {
        guard usage[host] != now else { return }
        usage[host] = now
        onUsage?(host)
    }

    /// Deletes the copies of PI folders the host no longer uses and what the index has of them.
    func deleteOldCopies(_ host: UUID, done: @escaping () -> Void) {
        let dir = dir(host)
        io.async {
            let mirror = self.mirrors[host] ?? HostMirror(dir: dir)
            self.mirrors[host] = mirror
            let folders = mirror.deleteOldCopies(), usage = mirror.usage
            DispatchQueue.main.async {
                self.note(host, usage)
                self.manager?.index.forgetSources(under: folders) { done() }
            }
        }
    }

    /// Deletes the copy (after a running pass ends).
    func delete(_ host: UUID) {
        note(host, nil)
        soon.removeValue(forKey: host)?.cancel()
        guard passes[host] == nil else { return passes[host] = .dropping }
        let dir = dir(host)
        io.async {
            self.mirrors[host] = nil
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Stops waiting passes for hosts no longer saved (their copy stays).
    func keep(_ hosts: Set<UUID>) {
        for (h, w) in soon where !hosts.contains(h) { w.cancel(); soon[h] = nil }
        for (h, p) in passes where p == .again && !hosts.contains(h) { passes[h] = .running }
        for h in usage.keys where !hosts.contains(h) { note(h, nil) }
        io.async { self.mirrors = self.mirrors.filter { hosts.contains($0.key) } }
    }

    /// Waits for file work (tests).
    func drain() { io.sync {} }
}
