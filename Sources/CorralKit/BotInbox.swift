import CorralCore
import Foundation

/// Brings the files bots send to this Mac, from where each bot runs. The message is in the chat already; what is still
/// on its way is in `BotStore.State.incoming`, so it goes on after a restart or once its server is back.
final class BotInbox {
    private unowned let bots: BotManager
    private var store: AttachmentStore { bots.attachments }
    /// Being fetched now (`AttachedFile.id`).
    private var active: Set<String> = []
    /// Out of containers one at a time: each is a connection of its own, and all of it in memory.
    private var unpacking: String?
    /// How often a server's connection failed on one.
    private var dropped: [String: Int] = [:]
    private static let queue = DispatchQueue(label: "corral.bots.inbox", qos: .userInitiated)
    /// Out of a container.
    var timeout: TimeInterval = 120
    /// `BotLinks.reader`; tests set their own.
    lazy var reader: (String, UUID?) -> ((TimeInterval) async -> (status: Int32, data: Data?))? = { [unowned bots] in bots.links.reader($0, on: $1) }

    init(_ bots: BotManager) { self.bots = bots }

    var isWaiting: Bool { !bots.store.state.incoming.isEmpty }
    func isComing(_ file: AttachedFile) -> Bool { bots.store.state.incoming.contains { $0.file == file.id } }

    /// `text` as it goes into the chat: the files it sends in front, by where they are going to be.
    func take(_ text: String, from bot: Bot, in place: BotPlace) -> String {
        let (paths, said) = BotFiles.split(text)
        guard !paths.isEmpty else { return text }
        let home = bots.sendingFolders(bot, place)
        var files: [AttachedFile] = [], coming: [BotIncoming] = []
        for path in paths {
            guard let file = AttachedFile(root: store.root, id: AttachedFile.newId(), name: AttachedFile.clean((path as NSString).lastPathComponent)) else { continue }
            files.append(file)
            coming.append(BotIncoming(file: file.id, name: file.name, bot: bot.id, room: place.room, thread: place.thread, path: path,
                                      folder: home.first, host: bot.host, connection: bot.connection, within: bots.access(bot) == .ask ? home : nil))
        }
        bots.store.change { $0.incoming += coming }
        // Once the message is there: a failure is told below it.
        DispatchQueue.main.async { [weak self] in self?.start() }
        return AttachedFile.message(files.map { $0.mention(agent: nil) }, said)
    }

    /// The same for what a person sent a bot on `host` while this Mac was away.
    func fetch(_ text: String, of run: BotRun, from host: UUID) -> String {
        let new = AttachedFile.split(text).files.filter { store.find($0) == nil && !isComing($0) }
        if !new.isEmpty {
            bots.store.change { s in
                s.incoming += new.map { BotIncoming(file: $0.id, name: $0.name, bot: run.bot, room: run.room, thread: nil, path: $0.path, folder: nil, host: host, connection: nil, within: nil) }
            }
            DispatchQueue.main.async { [weak self] in self?.start() }
        }
        return AttachedFile.renamed(text) { AttachedFile(root: store.root, id: $0.id, name: $0.name)?.mention(agent: nil) }
    }

    /// Whatever can be fetched and isn't yet.
    func start() {
        for f in bots.store.state.incoming where !active.contains(f.file) {
            guard let file = AttachedFile(root: store.root, id: f.file, name: f.name) else {
                end(f, .failure(BotFiles.Refusal.missing))
                continue
            }
            if store.find(file) != nil { end(f, .success(())); continue }
            if let c = f.connection, let script = c.reading(f.path) { contained(f, file, script) } else if let host = f.host { remote(f, file, host) } else { local(f, file) }
        }
    }

    private func local(_ f: BotIncoming, _ file: AttachedFile) {
        active.insert(f.file)
        let store = store, home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        Self.queue.async { [weak self] in
            let r = Result {
                try store.adopt(BotFiles.resolve(f.path, folder: f.folder ?? "~", home: home, reach: f.within.map(BotFiles.Reach.folders) ?? .anywhere), as: file)
            }
            DispatchQueue.main.async { self?.end(f, r) }
        }
    }

    private func contained(_ f: BotIncoming, _ file: AttachedFile, _ script: String) {
        guard unpacking == nil else { return }
        guard let run = reader(script, f.host) else { return end(f, .failure(BotFiles.Refusal("its server was removed"))) }
        if let host = f.host, !bots.manager.hosts.state(host).isConnected { return }
        active.insert(f.file)
        unpacking = f.file
        let store = store, timeout = timeout
        Task { [weak self] in
            let r = await run(timeout)
            // ssh's own failure, or no end to it: the server is away, not the file.
            if f.host != nil, r.data == nil, r.status == 255 || r.status < 0 {
                return DispatchQueue.main.async { self?.again(f) }
            }
            let result: Result<Void, Error> = await withCheckedContinuation { done in
                Self.queue.async {
                    done.resume(returning: Result {
                        guard let data = r.data else {
                            throw switch r.status {
                            case 3: BotFiles.Refusal.missing
                            case 4: BotFiles.Refusal("it is larger than \(BotFiles.maxFromContainer >> 20) MB")
                            case 5: BotFiles.Refusal("it is empty")
                            default: BotFiles.Refusal("its container didn't hand it over")
                            }
                        }
                        try store.adopt(data, as: file)
                    })
                }
            }
            DispatchQueue.main.async { self?.end(f, result) }
        }
    }

    private func again(_ f: BotIncoming) {
        dropped[f.file, default: 0] += 1
        guard dropped[f.file]! < 3 else { return end(f, .failure(BotFiles.Refusal("\(f.host.map(bots.manager.serverName) ?? "its server") didn't send it"))) }
        (active, unpacking) = (active.subtracting([f.file]), nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + BotManager.askAgain) { [weak self] in self?.start() }
    }

    private func remote(_ f: BotIncoming, _ file: AttachedFile, _ host: UUID) {
        switch bots.manager.hosts.state(host) {
        case .connected(let info):
            guard info.features.contains(BotFiles.feature) else {
                return end(f, .failure(BotFiles.Refusal("\(bots.manager.serverName(host)) runs an older Corral server. Update it in Settings › Servers")))
            }
        default:
            if !bots.isSaved(host) { end(f, .failure(BotFiles.Refusal("its server was removed"))) }
            return
        }
        active.insert(f.file)
        part(f, file, host, offset: 0, version: nil, stuck: 0)
    }

    /// Every part from the same version of the file; written as uploads are.
    private func part(_ f: BotIncoming, _ file: AttachedFile, _ host: UUID, offset: Int64, version: (size: Int64, modified: Double)?, stuck: Int) {
        guard let bot = bots.bot(f.bot) else { return end(f, .failure(BotFiles.Refusal.missing)) }
        var m: [String: Any] = ["t": BotFiles.feature, "path": f.path, "bot": BotHomes.name(bot), "offset": offset]
        m["folder"] = f.folder
        m["within"] = f.within
        bots.manager.hosts.request(host, m, timeout: 60) { [weak self] r in
            guard let self else { return }
            guard let r else {
                return DispatchQueue.main.asyncAfter(deadline: .now() + BotManager.askAgain) { [weak self] in
                    guard let self else { return }
                    // Again from the start once it is back (`start`).
                    guard self.bots.manager.hosts.state(host).isConnected else { self.active.remove(f.file); return }
                    guard stuck < 2 else { return self.end(f, .failure(BotFiles.Refusal("\(self.bots.manager.serverName(host)) didn't answer"))) }
                    self.part(f, file, host, offset: offset, version: version, stuck: stuck + 1)
                }
            }
            guard let data = r["data"] as? String, let size = (r["size"] as? NSNumber)?.int64Value, let modified = r["modified"] as? Double else {
                return self.end(f, .failure(BotFiles.Refusal(r["error"] as? String ?? "\(self.bots.manager.serverName(host)) didn't send it")))
            }
            guard version.map({ $0.size == size && $0.modified == modified }) ?? true else {
                return self.end(f, .failure(BotFiles.Refusal("it changed while it was sent")))
            }
            let store = self.store
            Self.queue.async {
                if version == nil { store.startOver(file) }
                let r = store.reply(["file": file.id, "name": file.name, "size": size, "offset": offset, "data": data])
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if r["path"] != nil { return self.end(f, .success(())) }
                    // Behind `offset`: an earlier try got further, perhaps with another version.
                    guard let have = (r["have"] as? NSNumber)?.int64Value, have > offset else {
                        return self.end(f, .failure(BotFiles.Refusal(r["error"] as? String ?? "it couldn't be saved here")))
                    }
                    self.part(f, file, host, offset: have, version: (size, modified), stuck: 0)
                }
            }
        }
    }

    private func end(_ f: BotIncoming, _ result: Result<Void, Error>) {
        active.remove(f.file)
        dropped[f.file] = nil
        if unpacking == f.file {
            unpacking = nil
            DispatchQueue.main.async { [weak self] in self?.start() }
        }
        guard bots.store.state.incoming.contains(f) else { return }
        bots.store.change { $0.incoming.removeAll { $0 == f } }
        if case .failure(let e) = result { bots.didNotArrive(f, e.localizedDescription) } else { bots.arrived() }
    }
}
