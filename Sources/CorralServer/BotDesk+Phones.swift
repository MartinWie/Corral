import CorralCore
import CorralWire
import Foundation

/// The chats of the bots that run here, as their Macs sent them.
struct BotCopies {
    struct Kept: Codable {
        var chats: [BotCopy] = []
        var readers: [BotReader] = []
        /// Read on an iPhone here; `count`: the desk's then, until the Mac knows.
        var seen: [UUID: Seen] = [:]
        /// The same by people with shared chats, by their iPhone.
        var guests: [UUID: [UUID: Seen]]?
        struct Seen: Codable { var date: Date, count: Int? }
    }

    private struct State: Codable {
        var owners: [String: Kept] = [:]
        /// Those a chat uses and that are here, each in a file of its own.
        var pictures: Set<String> = []
    }

    private let file: URL?
    private var folder: URL? { file?.deletingLastPathComponent().appendingPathComponent(".pictures", isDirectory: true) }
    private var state = State()
    private var isSaved = true
    static let maxPicture = 256 << 10

    init(file: URL?) {
        self.file = file
        // Unreadable: the Mac sends them again.
        if let file, let data = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(State.self, from: data) { state = s }
    }

    subscript(owner: String) -> Kept? {
        get { state.owners[owner] }
        set { (state.owners[owner], isSaved) = (newValue, false) }
    }

    /// Whose bots this iPhone may use, and who holds it.
    func owners(of phone: UUID) -> [(owner: String, kept: Kept, reader: BotReader)] {
        state.owners.sorted { $0.key < $1.key }.compactMap { owner, k in k.readers.first { $0.phone == phone }.map { (owner, k, $0) } }
    }

    func picture(_ name: String) -> Data? { state.pictures.contains(name) ? url(name).flatMap { try? Data(contentsOf: $0) } : nil }

    /// The name is the Mac's: never a path.
    private func url(_ name: String) -> URL? {
        folder?.appendingPathComponent(SHA256Digest.hash([UInt8](name.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".png")
    }

    /// Pictures the chats name and nobody sent yet; those no chat names go.
    mutating func missing() -> [String] {
        let used = Set(state.owners.values.flatMap { $0.chats.map(\.picture) })
        for old in state.pictures.subtracting(used) {
            if let url = url(old) { try? FileManager.default.removeItem(at: url) }
            (state.pictures, isSaved) = (state.pictures.subtracting([old]), false)
        }
        return used.subtracting(state.pictures).sorted()
    }

    mutating func set(_ png: Data, for name: String) {
        guard png.count <= Self.maxPicture, let folder, let url = url(name) else { return }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try png.write(to: url, options: .atomic)
            state.pictures.insert(name)
            isSaved = false
        } catch { Diag.log("corral-server: saving a bot's picture failed") }
    }

    func seen(_ owner: String) -> [BotWire.Seen]? {
        func new(_ seen: [UUID: Kept.Seen], _ by: UUID?) -> [BotWire.Seen] { seen.filter { $0.value.count != nil }.map { .init(bot: $0.key, date: $0.value.date, by: by) } }
        guard let k = state.owners[owner] else { return nil }
        let all = new(k.seen, nil) + (k.guests ?? [:]).flatMap { new($0.value, $0.key) }
        return all.isEmpty ? nil : all
    }

    mutating func sawTold(_ owner: String, _ count: Int) {
        guard var k = state.owners[owner] else { return }
        let told: (Kept.Seen) -> Kept.Seen = { ($0.count ?? .max) <= count ? .init(date: $0.date, count: nil) : $0 }
        k.seen = k.seen.mapValues(told)
        k.guests = k.guests?.mapValues { $0.mapValues(told) }
        self[owner] = k
    }

    mutating func forget(_ owner: String) {
        self[owner] = nil
        _ = missing()
        save()
    }

    mutating func save() {
        guard !isSaved, let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            isSaved = true
        } catch { Diag.log("corral-server: saving the bots' chats failed") }
    }
}

/// iPhones and the bots that run here. A message is a run (`BotRun.wrote`), as a trigger's prompt is: the Mac's to
/// answer while it is connected, else done here, and in the Mac's chat once it is back.
extension BotDesk {
    static let maxPost = 100_000, maxChat = 1 << 20
    static let maxPreview: Int64 = 1 << 20
    /// Messages of a chat that may wait for their bot; of someone it is shared with.
    static let maxWaiting = 50, maxTheirWaiting = 10

    // MARK: From the Mac

    /// `bots {op: chats, chats, readers, all, pictures}` → {want}: the chats that changed, and all there are.
    func copy(_ m: [String: Any], _ owner: String) -> [String: Any] {
        guard let new = BotWire.value([BotCopy].self, m["chats"]), let readers = BotWire.value([BotReader].self, m["readers"]) else { return ["t": "error", "error": "not chats"] }
        let all = (m["all"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
        var k = copies[owner] ?? .init()
        let had = k.chats.map(\.bot), shared = k.readers.map(\.rooms)
        for c in new {
            // What was said here since the Mac looked isn't in it: those runs are still here (`lines`).
            if let i = k.chats.firstIndex(where: { $0.bot == c.bot }) { k.chats[i] = c } else { k.chats.append(c) }
        }
        k.chats = all.compactMap { id in k.chats.first { $0.bot == id } }
        k.seen = k.seen.filter { all.contains($0.key) }
        k.readers = readers
        k.guests = k.guests?.filter { g in readers.contains { $0.phone == g.key && $0.rooms != nil } }.mapValues { $0.filter { all.contains($0.key) } }
        copies[owner] = k
        for (name, png) in m["pictures"] as? [String: String] ?? [:] { if let d = Data(base64Encoded: png) { copies.set(d, for: name) } }
        let want = copies.missing()
        saveCopies()
        // Said on the Mac, which may not reach them itself.
        if !new.isEmpty || all != had || readers.map(\.rooms) != shared { server.tellPhones() }
        return ["t": BotWire.feature, "want": want]
    }

    /// Runs the Mac took: part of the chat, until it sends that anew.
    func keep(_ runs: [BotRun], _ owner: String) {
        guard var k = copies[owner] else { return }
        for r in runs where r.phase != .waiting && r.phase != .offered {
            guard let i = k.chats.firstIndex(where: { $0.bot == r.bot }), r.room == r.bot else { continue }
            k.chats[i].messages = BotCopy.newest(Self.merged(k.chats[i].messages, [r], k.chats[i].name))
        }
        copies[owner] = k
        saveCopies()
    }

    /// A turn its Mac began ended without it: what it said goes into the copy only, as the Mac finds it in the session.
    func finishedAlone(_ session: UUID, _ text: String?) {
        guard let (owner, bot) = chat(at: session), server.botClient(owner) == nil else { return }
        guard let text else { return server.lastAnswer(session) { [weak self] in if let t = $0, self?.started == true { self?.finishedAlone(session, t) } } }
        // Files are the Mac's to fetch; their paths say how the server is laid out.
        let said = BotTalk.clip(BotFiles.plain(text).trimmingCharacters(in: .whitespacesAndNewlines), BotCopy.maxText)
        guard !said.isEmpty, said != BotTalk.silent, var k = copies[owner], let i = k.chats.firstIndex(where: { $0.bot == bot }),
              lines(k.chats[i], owner).last(where: { $0.bot != nil })?.text != said else { return }
        k.chats[i].messages = BotCopy.newest(k.chats[i].messages + [BotMessage(bot: bot, name: k.chats[i].name, text: said)])
        k.chats[i].unread += 1
        copies[owner] = k
        saveCopies()
        server.tellPhones()
    }

    private func chat(at session: UUID) -> (owner: String, bot: UUID)? {
        for (owner, o) in state.owners {
            for order in o.orders where order.places.contains(where: { $0.session == session && $0.room == order.bot.id }) { return (owner, order.bot.id) }
        }
        return nil
    }

    // MARK: From an iPhone

    /// nil: not about bots here. `guest`: let in for shared chats only. That or what its Mac says holds it to them.
    func phone(_ request: [String: Any], _ phone: UUID?, guest: Bool) -> [String: Any]? {
        guard let cmd = request["cmd"] as? String, cmd == "bots" || cmd.hasPrefix("bot-"), let phone else { return nil }
        let owners = copies.owners(of: phone).filter { !guest || $0.reader.rooms != nil }.map { o in
            var o = o
            o.kept.chats.removeAll { !o.reader.viewer.sees($0.bot) }
            return o
        }
        guard !owners.isEmpty else { return nil }
        func fail(_ why: String) -> [String: Any] { ["t": "error", "ok": false, "error": why] }
        if cmd == "bots" { return ["t": "app", "ok": true, "rooms": owners.flatMap { o in o.kept.chats.map { room($0, o.owner, o.reader) } },
                                      "sessions": owners.filter { $0.reader.rooms == nil }.flatMap { sessions($0.owner) }] }
        if cmd == "bot-picture" {
            guard let name = request["picture"] as? String, owners.contains(where: { $0.kept.chats.contains { $0.picture == name } }), let png = copies.picture(name) else {
                return fail("That picture isn’t here yet.")
            }
            return ["t": "app", "ok": true, "png": png.base64EncodedString()]
        }
        guard let id = (request["room"] as? String).flatMap(UUID.init(uuidString:)), request["thread"] == nil,
              let o = owners.first(where: { $0.kept.chats.contains { $0.bot == id } }), let chat = o.kept.chats.first(where: { $0.bot == id }) else {
            return fail(owners.contains { $0.reader.rooms != nil } ? "That chat needs the Mac it was shared from." : "Only your Mac has that chat. It isn’t connected right now.")
        }
        switch cmd {
        case "bot-file": return file(request, chat, o.owner, o.reader) ?? fail("Only your Mac has that file. It isn’t connected right now.")
        case "bot-chat":
            if request["seen"] as? Bool == true { saw(chat, o.owner, o.reader) }
            return self.chat(chat, o.owner, request, o.reader)
        case "bot-post":
            let text = (request["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return fail("Nothing to send.") }
            guard text.count <= Self.maxPost, text.utf8.count <= BotTalk.maxPostBytes else { return fail("That message is too long.") }
            return post(text, (request["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID(), chat, o.owner, o.reader).map(fail) ?? ["t": "app", "ok": true]
        case "bot-stop":
            halt(id, o.owner)
            return ["t": "app", "ok": true]
        case "bot-answer":
            guard let ask = talks.ask(id), o.reader.viewer.mayAnswer(ask), request["prompt"] as? String == ask.token, let allow = request["allow"] as? Bool,
                  talks.answer(id, token: ask.token, allow: allow, pick: request["pick"] as? Int) else { return fail("That prompt isn’t up anymore.") }
            return ["t": "app", "ok": true]
        default:
            return fail("That needs your Mac, which isn’t connected right now.")
        }
    }

    /// Why not, or nil.
    private func post(_ text: String, _ id: UUID, _ chat: BotCopy, _ owner: String, _ r: BotReader) -> String? {
        guard let runs = state.owners[owner]?.runs, order(owner, chat.bot)?.places.contains(where: { $0.room == chat.bot }) == true else {
            return "\(chat.name) isn’t set up on its server yet. Corral has to be opened on its Mac once."
        }
        // Sent again: the answer to the first time got lost.
        guard !runs.contains(where: { $0.id == id }), !chat.messages.contains(where: { $0.id == id }) else { return nil }
        let waiting = runs.filter { $0.bot == chat.bot && $0.isPending }
        guard waiting.count < Self.maxWaiting, r.rooms == nil || waiting.count(where: { $0.person?.author?.id == r.phone }) < Self.maxTheirWaiting else {
            return "\(chat.name) still has \(waiting.count) messages to answer."
        }
        // Its files by where they lie here, whatever path it came with.
        let text = AttachedFile.renamed(text) { server.attachments.find($0)?.mention(agent: nil) }
        add(.wrote(text, r.author, id: id, to: chat.bot, phase: .waiting), owner)
        return nil
    }

    /// Someone else, with chats of bots that run here.
    func shares(with phone: UUID) -> Bool { copies.owners(of: phone).contains { $0.reader.rooms != nil } }

    /// A message with its files as `agent` finds them here.
    func readable(_ m: BotMessage, _ agent: String) -> BotMessage {
        var m = m
        m.text = AttachedFile.renamed(m.text) { server.attachments.find($0)?.mention(agent: agent) }
        return m
    }

    /// One that came with a message here, as the Mac hands them out (`phoneFile`). Small images are their own preview.
    private func file(_ request: [String: Any], _ chat: BotCopy, _ owner: String, _ r: BotReader) -> [String: Any]? {
        guard let id = request["file"] as? String,
              let named = lines(chat, owner).lazy.filter({ r.viewer.sees($0, in: chat.bot) }).flatMap({ AttachedFile.split($0.text).files }).first(where: { $0.id == id }),
              let here = server.attachments.find(named), let size = AttachmentStore.size(here.path) else { return nil }
        if request["pixels"] != nil {
            guard here.kind == .image, size <= Self.maxPreview, let data = AttachmentStore.read(here.path, offset: 0, count: Int(size)) else { return ["t": "error", "ok": false, "error": "No preview."] }
            return ["t": "app", "ok": true, "png": data.base64EncodedString()]
        }
        guard let offset = (request["offset"] as? NSNumber)?.int64Value, offset >= 0,
              let data = AttachmentStore.read(here.path, offset: offset, count: AttachedFile.maxPart) else { return nil }
        return ["t": "app", "ok": true, "data": data.base64EncodedString(), "size": size]
    }

    /// Ends the turn there and drops what waits. What the Mac began or took it stops itself.
    func halt(_ bot: UUID, _ owner: String, byMac: Bool = false) {
        let mac = server.botClient(owner)
        var ours = false
        for r in state.owners[owner]?.runs ?? [] where r.bot == bot && r.room == bot && r.isPending {
            guard case .running(let session, _, let began) = r.phase else {
                if r.isRunning { talks.cancel(bot) }
                end(owner, r.id, .failed(Self.stopped, Date()))
                continue
            }
            ours = true
            end(owner, r.id, .failed(Self.stopped, Date()))
            guard let s = server.sessions[session] else { continue }
            // On its command line, or in its input: only ending it takes that back.
            if began { interrupt(s) } else { restart(owner, bot, bot, s) }
        }
        if !byMac { mac?.send(ServerWire.json(["t": BotWire.feature, "stop": bot.uuidString])) }
        guard !ours, let id = order(owner, bot)?.places.first(where: { $0.room == bot })?.session, let s = server.sessions[id], isBusy(id) else { return }
        guard mac != nil else { return interrupt(s) }
        // It may sleep with its connection open.
        let turn = server.board.statuses[id]?.turn
        after(macStops) { d in
            guard d.server.sessions[id] === s, d.isBusy(id), d.running(id) == nil, d.server.board.statuses[id]?.turn == turn else { return }
            d.interrupt(s)
        }
    }

    private func isBusy(_ session: UUID) -> Bool { isWorking(session) || server.board.statuses[session]?.activity == .needsInput }

    /// Claude may report no end after it: one that goes on, or seems to, ends; the next message resumes it.
    private func interrupt(_ s: Session) {
        let id = s.id, turn = server.board.statuses[id]?.turn
        s.input(Data([0x1b]))
        server.typed(Data([0x1b]), into: id)
        after(stopGrace) { [weak s] d in
            guard let s, d.server.sessions[id] === s, d.running(id) == nil, d.server.board.statuses[id]?.turn == turn, d.isBusy(id) else { return }
            d.server.end(s)
        }
    }
    static let stopped = BotTalk.stopped

    private func saw(_ chat: BotCopy, _ owner: String, _ r: BotReader) {
        guard unread(chat, owner, r) > 0, let last = lines(chat, owner).last?.date else { return }
        state.count += 1
        let seen = BotCopies.Kept.Seen(date: last, count: state.count)
        if r.rooms == nil { copies[owner]?.seen[chat.bot] = seen } else if var k = copies[owner] {
            k.guests = (k.guests ?? [:]).merging([r.phone: [chat.bot: seen]]) { $0.merging($1) { $1 } }
            copies[owner] = k
        }
        // Both: its count means nothing without the desk's.
        saveCopies()
        save()
        tell(owner)
    }

    // MARK: What it shows

    /// The chat with what happened here since.
    func lines(_ c: BotCopy, _ owner: String) -> [BotMessage] {
        Self.merged(c.messages, (state.owners[owner]?.runs ?? []).filter { $0.bot == c.bot && $0.room == c.bot }, c.name)
    }

    static func merged(_ messages: [BotMessage], _ runs: [BotRun], _ name: String) -> [BotMessage] {
        var all = messages, known = Set(messages.map(\.id))
        func add(_ m: BotMessage) { if known.insert(m.id).inserted { all.append(m) } }
        for r in runs {
            if !r.isTold, !r.trigger.quiet { add(r.message()) }
            switch r.phase {
            case .answered(let a) where !a.text.isEmpty && a.text != BotTalk.silent: add(BotMessage(id: a.id, bot: r.bot, name: name, text: BotFiles.plain(a.text), date: a.date))
            case .answered(let a) where !r.trigger.quiet: add(BotMessage(id: a.id, bot: r.bot, name: name, text: BotTalk.finished, date: a.date, notice: true))
            // Its own id: the run's is the message's.
            case .failed(let why, let date): add(BotMessage(id: derived(r.id), bot: r.bot, name: name, text: why, date: date, notice: true))
            default: break
            }
        }
        // Stable: what the Mac has keeps its order.
        return all.enumerated().sorted { ($0.element.date, $0.offset) < ($1.element.date, $1.offset) }.map(\.element)
    }

    private static func derived(_ id: UUID) -> UUID {
        var u = id.uuid
        u.15 ^= 1
        return UUID(uuid: u)
    }

    private func unread(_ c: BotCopy, _ owner: String, _ r: BotReader) -> Int {
        if let since = r.rooms?[c.bot] {
            let seen = [since, r.seen?[c.bot], copies[owner]?.guests?[r.phone]?[c.bot]?.date].compactMap { $0 }.max()!
            return lines(c, owner).count { $0.bot != nil && $0.notice != true && $0.date > seen }
        }
        let seen = copies[owner]?.seen[c.bot]?.date ?? .distantPast, had = Set(c.messages.map(\.id))
        let here = lines(c, owner).count { $0.bot != nil && $0.date > seen && !had.contains($0.id) }
        return here + ((c.messages.last?.date ?? .distantPast) > seen ? c.unread : 0)
    }

    private func sessions(_ owner: String) -> [String] { (state.owners[owner]?.orders ?? []).flatMap { $0.sessions + $0.places.compactMap(\.session) }.map(\.uuidString) }

    /// At work, what it asks, or waiting; nil: idle.
    private func work(_ bot: UUID, _ owner: String, _ v: PhoneViewer) -> [String: Any]? {
        let place = order(owner, bot)?.places.first { $0.room == bot }, runs = (state.owners[owner]?.runs ?? []).filter { $0.bot == bot && $0.room == bot && $0.isPending }
        var o: [String: Any] = [:]
        var session = place?.session.flatMap { server.sessions[$0] == nil ? nil : $0 }, state = runs.isEmpty ? nil : "queued"
        for r in runs {
            switch r.phase {
            case .running(let s, _, let began): (session, state) = (s, began ? "working" : "starting")
            // What it may do is the owner's to decide, and what it asks them may be private.
            case .talking(_, let ask?) where !v.mayAnswer(ask): state = "asking"
            case .talking(_, let ask?):
                o = ["state": "waiting", "text": ask.text, "canAllow": ask.canAllow]
                (o["prompt"], o["answers"]) = (ask.token, ask.answers)
            case .talking(let began, nil): state = began ? "working" : "starting"
            case .taken: state = "starting"
            default: break
            }
        }
        o["bot"] = bot.uuidString
        if o["state"] != nil { return o }
        if let session {
            o["session"] = session.uuidString
            // Also in a turn of the Mac's.
            if let s = server.board.statuses[session], s.agent != .shell {
                if s.activity == .needsInput {
                    state = "asking"
                    o["text"] = s.detail ?? ""
                } else if isWorking(session), state != "starting" { state = "working" } else if s.inBackground, state == nil { state = "background" }
            }
        }
        guard let state else { return nil }
        if v.isGuest { return ["bot": bot.uuidString].merging(state == "asking" ? ["state": "owner", "text": self.order(owner, bot)?.user ?? "the owner"] : ["state": state]) { $1 } }
        o["state"] = state
        return o
    }

    private func room(_ c: BotCopy, _ owner: String, _ r: BotReader) -> [String: Any] {
        var o = face(c)
        let v = r.viewer, user = order(owner, c.bot)?.user
        (o["kind"], o["unread"]) = ("bot", unread(c, owner, r))
        o["activity"] = switch work(c.bot, owner, v)?["state"] as? String { case "asking", "waiting": "needsInput"; case nil: "idle"; case "background": "background"; default: "working" }
        if let last = lines(c, owner).last, v.sees(last, in: c.bot) {
            o["last"] = ["text": String((last.notice == true ? v.text(last, owner: user) : AttachedFile.plain(last.text)).prefix(200)), "ts": last.date.timeIntervalSince1970,
                         "name": last.bot == nil ? last.trigger?.name ?? last.from ?? v.writer(last, owner: user) ?? "You" : c.name]
        }
        return o
    }

    private func face(_ c: BotCopy) -> [String: Any] {
        ["id": c.bot.uuidString, "name": c.name, "picture": c.picture, "alone": c.alone]
    }

    /// As the Mac answers it (`phoneChat`); `served`: from here.
    private func chat(_ c: BotCopy, _ owner: String, _ request: [String: Any], _ r: BotReader) -> [String: Any] {
        let v = r.viewer, user = order(owner, c.bot)?.user
        let all = lines(c, owner).filter { v.sees($0, in: c.bot) }, count = max(1, request["count"] as? Int ?? BotCopy.most)
        // Far below a frame; the newest always.
        var size = 0
        let fit = all.suffix(count).reversed().prefix {
            size += $0.text.utf8.count
            return size <= Self.maxChat || $0.id == all.last?.id
        }
        let messages = fit.reversed().map { m in
            var o: [String: Any] = ["id": m.id.uuidString, "text": v.text(m, owner: user), "ts": m.date.timeIntervalSince1970]
            if let bot = m.bot { (o["bot"], o["name"]) = (bot.uuidString, c.name) }
            if m.notice == true { o["notice"] = true }
            if let name = m.trigger?.name ?? m.from { o["trigger"] = name } else if m.bot == nil, m.notice != true, let name = v.writer(m, owner: user) { o["author"] = name }
            // Without a size: only the Mac has it.
            let files = AttachedFile.split(m.text).files
            if !files.isEmpty {
                o["files"] = files.map { f in
                    var e: [String: Any] = ["file": f.id, "name": f.name]
                    e["size"] = server.attachments.find(f).flatMap { AttachmentStore.size($0.path) }
                    return e
                }
            }
            return o
        }
        let work = work(c.bot, owner, v)
        var out: [String: Any] = ["messages": messages, "more": messages.count < all.count, "bots": [face(c)], "work": work.map { [$0] } ?? [], "served": true,
                                  "sessions": (work?["session"] as? String).map { [["session": $0]] } ?? []]
        let data = (try? JSONSerialization.data(withJSONObject: out, options: .sortedKeys)) ?? Data()
        let version = SHA256Digest.hash([UInt8](data)).prefix(12).map { String(format: "%02x", $0) }.joined()
        guard version != request["since"] as? String else { return ["t": "app", "ok": true, "unchanged": true, "version": version] }
        (out["t"], out["ok"], out["version"]) = ("app", true, version)
        return out
    }
}
