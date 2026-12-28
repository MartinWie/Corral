import AppKit
import CorralCore
import CryptoKit

/// The bots on the phone: their rooms, chats and prompts, asked for as its other requests are (`app`). Only
/// through this Mac's own connection with full access: they live here, and what one is told it does.
extension SessionManager {
    static let phoneMessages = 60, maxPhoneMessages = 500
    /// A chat's answer stays far below a frame (`ServerWire.maxFrame`); older messages stay on the Mac.
    static let maxPhoneChat = 1 << 20
    static let maxPhonePost = 100_000
    static let phonePictureSide = 192

    /// Whose iPhone asks, as the server read it from the line its key opened; nil: the user's own.
    private func author(_ phone: UUID?) -> BotAuthor? {
        let phones = workspace.settings.phones
        if let p = phones.first(where: { $0.id == phone }) { return p.person.map { BotAuthor(id: p.id, name: $0) } }
        // Never taken for the user while others may write.
        return phones.contains { $0.person != nil } ? BotAuthor(id: nil, name: "Someone on an unknown iPhone") : nil
    }

    /// nil: not a request about bots.
    func phoneBots(_ request: [String: Any], from host: UUID?, phone: UUID? = nil) -> [String: Any]? {
        guard let cmd = request["cmd"] as? String, cmd == "bots" || cmd.hasPrefix("bot-") else { return nil }
        func fail(_ message: String) -> [String: Any] { ["ok": false, "error": message] }
        func id(_ key: String) -> UUID? { (request[key] as? String).flatMap(UUID.init(uuidString:)) }
        guard host == nil else { return fail("Bots answer through the Mac’s own connection.") }
        switch cmd {
        case "bots":
            return phoneRooms(author(phone))
        case "bot-picture":
            guard let picture = request["picture"] as? String, let png = MainActor.assumeIsolated({
                picture == bots.store.state.me || bots.bots.contains { BotPictures.picture($0) == picture }
                    ? BotPictures.png(picture, bots.store, side: Self.phonePictureSide) : nil
            }) else { return fail("That picture is gone.") }
            return ["ok": true, "png": png.base64EncodedString()]
        default: break
        }
        guard let room = id("room"), bots.bot(room) != nil || bots.channel(room) != nil else { return fail("That chat was deleted on the Mac.") }
        let place = BotPlace(room: room, thread: id("thread"))
        guard place.thread == nil || bots.channel(room) != nil else { return fail("Only channels have threads.") }
        switch cmd {
        case "bot-chat":
            if request["seen"] as? Bool == true {
                bots.opened(place)
                bots.markSeen(place)
            }
            return phoneChat(place, count: request["count"] as? Int ?? Self.phoneMessages, since: request["since"] as? String, author(phone))
        case "bot-post":
            let text = (request["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return fail("Nothing to send.") }
            guard text.count <= Self.maxPhonePost else { return fail("That message is too long.") }
            bots.post(text, in: place, author: author(phone))
        case "bot-stop":
            bots.stop(place)
        case "bot-answer":
            let pick = request["pick"] as? Int
            guard let allow = request["allow"] as? Bool, let asked = request["prompt"] as? String,
                  let (seat, prompt) = bots.seats(place).lazy.compactMap({ seat -> (BotSeat, BotPrompt)? in
                      guard case .waiting(let p)? = self.bots.work(seat), Self.phoneId(p, seat) == asked else { return nil }
                      return (seat, p)
                  }).first, pick.map({ bots.answer(seat, prompt, .pick($0)) }) ?? bots.answer(seat, prompt, allow: allow) else { return fail("That prompt isn’t up anymore.") }
        default:
            return fail("Corral on the Mac doesn't know “\(cmd)”. Update it.")
        }
        return ["ok": true]
    }

    /// A file of a chat, in parts ({offset} → {data, size}) or as a preview ({pixels} → {png}). Only one a message
    /// there names: its place comes from its id.
    func phoneFile(_ request: [String: Any], from host: UUID?, answer: @escaping ([String: Any]) -> Void) {
        func fail(_ message: String) { answer(["ok": false, "error": message]) }
        guard host == nil else { return fail("Bots answer through the Mac’s own connection.") }
        guard let room = (request["room"] as? String).flatMap(UUID.init(uuidString:)), let id = request["file"] as? String,
              let named = bots.store.messages(room).lazy.flatMap({ AttachedFile.split($0.text).files }).first(where: { $0.id == id }) else {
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
            let part = try? BotFiles.read(file.path, offset: offset)
            DispatchQueue.main.async {
                guard let part else { return fail("That file can’t be read.") }
                answer(["ok": true, "data": part.data.base64EncodedString(), "size": part.size])
            }
        }
    }

    /// Who wrote a message of a person's, for `viewer`'s iPhone; nil: they did.
    private func writer(_ m: BotMessage, _ viewer: BotAuthor?) -> String? {
        m.author?.name == viewer?.name ? nil : m.author?.name ?? bots.store.state.myName ?? "Owner"
    }

    private func phoneRooms(_ viewer: BotAuthor?) -> [String: Any] {
        func room(_ id: UUID, _ fields: [String: Any]) -> [String: Any] {
            var o = fields
            o["id"] = id.uuidString
            o["unread"] = bots.unread(id)
            o["activity"] = bots.activity(id) == .needsInput ? "needsInput" : bots.activity(id) == .working ? "working" : "idle"
            if let last = bots.store.last(id) {
                o["last"] = ["text": String(AttachedFile.plain(last.text).prefix(200)), "ts": last.date.timeIntervalSince1970,
                             "name": last.bot == nil ? last.trigger?.name ?? last.from ?? writer(last, viewer) ?? "You" : bots.bot(last.bot)?.name ?? last.name ?? ""]
            }
            return o
        }
        let direct = bots.bots.map { b in room(b.id, phoneBot(b).merging(["kind": "bot", "about": bots.describe(b)]) { _, new in new }) }
        let channels = bots.channels.map { c in
            room(c.id, ["kind": "channel", "name": c.name, "about": bots.members(c).map(\.name).joined(separator: ", ")])
        }
        // Their sessions are in the phone's list too: it shows the rooms instead.
        var out: [String: Any] = ["ok": true, "rooms": direct + channels, "sessions": bots.store.state.seats.compactMap(\.session?.uuidString)]
        out["me"] = bots.store.state.me
        return out
    }

    private func phoneBot(_ b: Bot) -> [String: Any] {
        ["id": b.id.uuidString, "name": b.name, "picture": MainActor.assumeIsolated { BotPictures.picture(b) },
         "mark": BotMark.symbol(b), "kindName": b.kindName, "alone": b.connection != nil]
    }

    /// The newest messages, who is at work, and `version`: the same one again answers `unchanged`.
    private func phoneChat(_ place: BotPlace, count: Int, since: String?, _ viewer: BotAuthor?) -> [String: Any] {
        let all = bots.shownMessages(place), channel = bots.channel(place.room)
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
            var o: [String: Any] = ["id": m.id.uuidString, "text": BotTalk.clip(m.text, Self.maxPhonePost), "ts": m.date.timeIntervalSince1970]
            if let bot = m.bot {
                o["bot"] = bot.uuidString
                o["name"] = bots.bot(bot)?.name ?? m.name ?? "Deleted bot"
            }
            if m.notice == true { o["notice"] = true }
            // Neither is the user: shown alike.
            if let name = m.trigger?.name ?? m.from { o["trigger"] = name } else if m.bot == nil, m.notice != true, let name = writer(m, viewer) { o["author"] = name }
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
        let work = seats.compactMap { seat in bots.work(seat).map { phoneWork(seat, $0) } }
        var out: [String: Any] = ["messages": messages, "more": !full && messages.count < min(all.count, Self.maxPhoneMessages), "bots": members.map(phoneBot), "work": work,
                                  "sessions": seats.compactMap { $0.session.flatMap(phoneSession) }]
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

    private func phoneWork(_ seat: BotSeat, _ work: BotManager.Work) -> [String: Any] {
        var o: [String: Any] = ["bot": seat.bot.uuidString]
        if let s = seat.session.flatMap(phoneSession) { o.merge(s) { _, new in new } }
        switch work {
        case .queued: o["state"] = "queued"
        case .starting: o["state"] = "starting"
        case .working: o["state"] = "working"
        case .offline(let server):
            o["state"] = "offline"
            o["text"] = server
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
