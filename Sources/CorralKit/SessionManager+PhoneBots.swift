import AppKit
import CorralCore
import CryptoKit

/// The bots on the phone: their rooms, chats and prompts, asked for as its other requests are (`app`). Only
/// through this Mac's own connection with full access: they live here, and what one is told it does.
struct PhoneViewer {
    /// nil: the user.
    var author: BotAuthor?
    /// The chats it may see, each from then on; nil: all, and what they are made of.
    var rooms: [UUID: Date]?

    func sees(_ room: UUID) -> Bool { rooms.map { $0[room] != nil } ?? true }
    func sees(_ m: BotMessage, in room: UUID) -> Bool { rooms.map { r in r[room].map { m.date >= $0 } ?? false } ?? true }
}

extension SessionManager {
    static let phoneMessages = 60, maxPhoneMessages = 500
    /// A chat's answer stays far below a frame (`ServerWire.maxFrame`); older messages stay on the Mac.
    static let maxPhoneChat = 1 << 20
    static let maxPhonePost = 100_000
    static let phonePictureSide = 192

    /// Whose iPhone asks, as the server read it from the line its key opened; nil: the user's own.
    func author(_ phone: UUID?) -> BotAuthor? {
        let phones = workspace.settings.phones
        if let p = phones.first(where: { $0.id == phone }) {
            // Shared chats are someone else's view, named or not.
            if p.access == .chats, p.person == nil { return BotAuthor(id: p.id, name: p.name) }
            return p.person.map { BotAuthor(id: p.id, name: $0) }
        }
        // Never taken for the user while others may write.
        return phones.contains { $0.person != nil } ? BotAuthor(id: nil, name: "Someone on an unknown iPhone") : nil
    }

    /// nil: not a request about bots.
    func phoneBots(_ request: [String: Any], from host: UUID?, phone: UUID? = nil) -> [String: Any]? {
        phoneBots(request, from: host, PhoneViewer(author: author(phone), rooms: workspace.settings.phones.first { $0.id == phone }?.rooms))
    }

    func phoneBots(_ request: [String: Any], from host: UUID?, _ viewer: PhoneViewer) -> [String: Any]? {
        guard let cmd = request["cmd"] as? String, cmd == "bots" || cmd.hasPrefix("bot-") else { return nil }
        func fail(_ message: String) -> [String: Any] { ["ok": false, "error": message] }
        func id(_ key: String) -> UUID? { (request[key] as? String).flatMap(UUID.init(uuidString:)) }
        guard host == nil else { return fail("Bots answer through the Mac’s own connection.") }
        switch cmd {
        case "bots":
            return phoneRooms(viewer)
        case "bot-picture":
            guard let picture = request["picture"] as? String, let png = MainActor.assumeIsolated({
                picture == bots.store.state.me || bots.bots.contains { b in
                BotPictures.picture(b) == picture && (viewer.sees(b.id) || bots.channels.contains { viewer.sees($0.id) && $0.members.contains(b.id) })
            }
                    ? BotPictures.png(picture, bots.store, side: Self.phonePictureSide) : nil
            }) else { return fail("That picture is gone.") }
            return ["ok": true, "png": png.base64EncodedString()]
        default: break
        }
        guard let room = id("room"), viewer.sees(room), bots.bot(room) != nil || bots.channel(room) != nil else { return fail("That chat was deleted on the Mac.") }
        let place = BotPlace(room: room, thread: id("thread"))
        guard place.thread == nil || bots.channel(room) != nil else { return fail("Only channels have threads.") }
        if let thread = place.thread, viewer.rooms != nil {
            guard let root = bots.store.messages(room).first(where: { $0.id == thread }), viewer.sees(root, in: room) else { return fail("That thread isn’t here anymore.") }
        }
        switch cmd {
        case "bot-chat":
            if request["seen"] as? Bool == true {
                bots.opened(place)
                // Read by them, not by the user.
                if viewer.rooms != nil, let id = viewer.author?.id { bots.markSeen(place.room, by: id) } else { bots.markSeen(place) }
            }
            return phoneChat(place, count: request["count"] as? Int ?? Self.phoneMessages, since: request["since"] as? String, viewer)
        case "bot-post":
            let text = (request["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return fail("Nothing to send.") }
            guard text.count <= Self.maxPhonePost else { return fail("That message is too long.") }
            bots.post(text, in: place, author: viewer.author, id: id("id") ?? UUID())
        case "bot-stop":
            bots.stop(place)
        case "bot-answer":
            let pick = request["pick"] as? Int
            guard let allow = request["allow"] as? Bool, let asked = request["prompt"] as? String,
                  let (seat, prompt) = bots.seats(place).lazy.compactMap({ seat -> (BotSeat, BotPrompt)? in
                      guard case .waiting(let p)? = self.bots.work(seat), Self.phoneId(p, seat) == asked else { return nil }
                      return (seat, p)
                  }).first, viewer.rooms == nil || prompt.isForAnyone, pick.map({ bots.answer(seat, prompt, .pick($0)) }) ?? bots.answer(seat, prompt, allow: allow) else { return fail("That prompt isn’t up anymore.") }
        default:
            return fail("Corral on the Mac doesn't know “\(cmd)”. Update it.")
        }
        return ["ok": true]
    }

    /// A file of a chat, in parts ({offset} → {data, size}) or as a preview ({pixels} → {png}). Only one a message
    /// there names: its place comes from its id.
    func phoneFile(_ request: [String: Any], from host: UUID?, _ viewer: PhoneViewer, answer: @escaping ([String: Any]) -> Void) {
        func fail(_ message: String) { answer(["ok": false, "error": message]) }
        guard host == nil else { return fail("Bots answer through the Mac’s own connection.") }
        guard let room = (request["room"] as? String).flatMap(UUID.init(uuidString:)), let id = request["file"] as? String,
              let named = bots.store.messages(room).lazy.filter({ viewer.sees($0, in: room) }).flatMap({ AttachedFile.split($0.text).files }).first(where: { $0.id == id }) else {
            return fail("That file isn’t in this chat anymore.")
        }
        guard let file = bots.attachments.find(named) else { return fail(bots.inbox.isComing(named) ? "It’s still on its way to your Mac." : "It isn’t on your Mac anymore.") }
        if let pixels = request["pixels"] as? Int {
            return FilePreview.png(file.path, pixels: min(max(32, pixels), 1_200)) { png in
                if let png { answer(["ok": true, "png": png.base64EncodedString()]) } else { fail("No preview.") }
            }
        }
        guard let offset = (request["offset"] as? NSNumber)?.int64Value, offset >= 0 else { return fail("That file can’t be read.") }
        DispatchQueue.global(qos: .userInitiated).async {
            let part = try? BotFiles.resolve(file.path, folder: "/", home: "/", reach: .anywhere).read(offset: offset)
            DispatchQueue.main.async {
                guard let part else { return fail("That file can’t be read.") }
                answer(["ok": true, "data": part.data.base64EncodedString(), "size": part.size])
            }
        }
    }

    /// Who wrote a message of a person's, for `viewer`'s iPhone; nil: they did.
    private func writer(_ m: BotMessage, _ viewer: BotAuthor?) -> String? {
        let mine = if let a = m.author?.id, let b = viewer?.id { a == b } else { m.author?.name == viewer?.name }
        return mine ? nil : m.author?.name ?? bots.store.state.myName ?? "Owner"
    }

    /// A message's text for `viewer`. Notices are the user's: they may name folders and servers.
    private func text(_ m: BotMessage, _ viewer: PhoneViewer) -> String {
        guard viewer.rooms != nil else { return m.text }
        if m.notice == true, !BotManager.openNotices.contains(m.text) { return "Something here needs \(bots.store.state.myName ?? "the owner")." }
        return AttachedFile.split(m.text).text
    }

    private func phoneRooms(_ viewer: PhoneViewer) -> [String: Any] {
        func room(_ id: UUID, _ fields: [String: Any]) -> [String: Any] {
            var o = fields
            o["id"] = id.uuidString
            let mine = viewer.rooms == nil ? nil : viewer.author?.id
            o["unread"] = mine.map { who in bots.unread(id, by: who, since: viewer.rooms?[id]) } ?? bots.unread(id)
            // Someone else's turn only when it asks what they may answer.
            let theirs = viewer.rooms == nil || bots.store.state.seats.contains { seat in
                guard seat.place.room == id, case .waiting(let p)? = bots.work(seat) else { return false }
                return p.isForAnyone
            }
            o["activity"] = switch bots.activity(id) {
            case .needsInput: theirs ? "needsInput" : "working"
            case .working: "working"
            default: "idle"
            }
            if let last = bots.store.last(id), viewer.sees(last, in: id) {
                o["last"] = ["text": String((last.notice == true ? text(last, viewer) : AttachedFile.plain(last.text)).prefix(200)), "ts": last.date.timeIntervalSince1970,
                             "name": last.bot == nil ? last.trigger?.name ?? last.from ?? writer(last, viewer.author) ?? "You" : bots.bot(last.bot)?.name ?? last.name ?? ""]
            }
            return o
        }
        let direct = bots.bots.filter { viewer.sees($0.id) }.map { b in room(b.id, phoneBot(b).merging(["kind": "bot", "about": viewer.rooms == nil ? bots.describe(b) : ""]) { _, new in new }) }
        let channels = bots.channels.filter { viewer.sees($0.id) }.map { c in
            room(c.id, ["kind": "channel", "name": c.name, "about": bots.members(c).map(\.name).joined(separator: ", ")])
        }
        // Their sessions are in the phone's list too: it shows the rooms instead.
        var out: [String: Any] = ["ok": true, "rooms": direct + channels, "sessions": viewer.rooms == nil ? bots.store.state.seats.compactMap(\.session?.uuidString) : []]
        out["me"] = bots.store.state.me
        return out
    }

    private func phoneBot(_ b: Bot) -> [String: Any] {
        ["id": b.id.uuidString, "name": b.name, "picture": MainActor.assumeIsolated { BotPictures.picture(b) },
         "mark": BotMark.symbol(b), "kindName": b.kindName, "alone": b.connection != nil]
    }

    /// The newest messages, who is at work, and `version`: the same one again answers `unchanged`.
    private func phoneChat(_ place: BotPlace, count: Int, since: String?, _ viewer: PhoneViewer) -> [String: Any] {
        let all = bots.shownMessages(place).filter { viewer.sees($0, in: place.room) }, channel = bots.channel(place.room)
        var replies: [UUID: Int] = [:]
        if channel != nil, place.thread == nil {
            for m in bots.store.messages(place.room) { if let t = m.thread { replies[t, default: 0] += 1 } }
        }
        var messages: [[String: Any]] = [], size = 0, full = false
        for m in all.suffix(min(max(1, count), Self.maxPhoneMessages)).reversed() {
            size += m.text.utf8.count
            // The newest one always, cut if it alone is too long.
            guard messages.isEmpty || size <= Self.maxPhoneChat else {
                full = true
                break
            }
            var o: [String: Any] = ["id": m.id.uuidString, "text": BotTalk.clip(text(m, viewer), Self.maxPhonePost), "ts": m.date.timeIntervalSince1970]
            if let bot = m.bot {
                o["bot"] = bot.uuidString
                o["name"] = bots.bot(bot)?.name ?? m.name ?? "Deleted bot"
            }
            if m.notice == true { o["notice"] = true }
            // Neither is the user: shown alike.
            if let name = m.trigger?.name ?? m.from { o["trigger"] = name } else if m.bot == nil, m.notice != true, let name = writer(m, viewer.author) { o["author"] = name }
            if let n = replies[m.id] { o["replies"] = n }
            let files = AttachedFile.split(m.text).files
            if !files.isEmpty {
                // Without a size: not here (yet).
                o["files"] = files.map { f in
                    var e: [String: Any] = ["file": f.id, "name": f.name]
                    if let here = bots.attachments.find(f) { e["size"] = AttachmentStore.size(here.path) } else if bots.inbox.isComing(f) { e["coming"] = true }
                    return e
                }
            }
            messages.append(o)
        }
        messages.reverse()
        let members = channel.map(bots.members) ?? [bots.bot(place.room)].compactMap { $0 }
        let seats = bots.seats(place)
        let work = seats.compactMap { seat in bots.work(seat).map { phoneWork(seat, $0, viewer) } }
        var out: [String: Any] = ["messages": messages, "more": !full && messages.count < min(all.count, Self.maxPhoneMessages), "bots": members.map(phoneBot), "work": work,
                                  "sessions": viewer.rooms == nil ? seats.compactMap { $0.session.flatMap(phoneSession) } : []]
        out["me"] = bots.store.state.me
        let version = Self.digest((try? JSONSerialization.data(withJSONObject: out, options: .sortedKeys)) ?? Data())
        guard version != since else { return ["ok": true, "unchanged": true, "version": version] }
        out["ok"] = true
        out["version"] = version
        return out
    }

    /// Where the phone finds a seat's terminal; nil: it isn't running, or only in this Mac's window.
    private func phoneSession(_ id: UUID) -> [String: Any]? {
        guard live[id] != nil, let r = workspace.sessions[id], r.host != nil || r.serverHosted == true else { return nil }
        return ["session": id.uuidString, "machine": r.host?.uuidString ?? PairingInfo.Machine.thisMac]
    }

    private func phoneWork(_ seat: BotSeat, _ work: BotManager.Work, _ viewer: PhoneViewer) -> [String: Any] {
        var o: [String: Any] = ["bot": seat.bot.uuidString]
        if viewer.rooms != nil {
            // What it may do is the user's to decide, and what it asks them may be private.
            let asksUser = switch work { case .asking: true; case .waiting(let p): !p.isForAnyone; default: false }
            if asksUser { return o.merging(["state": "owner", "text": bots.store.state.myName ?? "the owner"]) { $1 } }
        }
        if viewer.rooms == nil, let s = seat.session.flatMap(phoneSession) { o.merge(s) { _, new in new } }
        switch work {
        case .queued: o["state"] = "queued"
        case .starting: o["state"] = "starting"
        case .working: o["state"] = "working"
        case .offline(let server):
            o["state"] = "offline"
            o["text"] = viewer.rooms == nil ? server : "its server"
        case .asking(let what):
            o["state"] = "asking"
            o["text"] = what
        case .waiting(let p):
            o["state"] = "waiting"
            o["text"] = p.text
            o["prompt"] = Self.phoneId(p, seat)
            o["canAllow"] = p.canAllow
            o["answers"] = p.answers
        }
        return o
    }

    /// Names what the phone showed: an answer to anything else is refused.
    static func phoneId(_ p: BotPrompt, _ seat: BotSeat) -> String {
        digest(Data([seat.session?.uuidString ?? seat.bot.uuidString, p.token ?? "", p.canAllow ? "1" : "0", p.text].joined(separator: "\u{0}").utf8))
    }

    private static func digest(_ data: Data) -> String { SHA256.hash(data: data).prefix(12).map { String(format: "%02x", $0) }.joined() }
}
