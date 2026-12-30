import CorralWire
import SwiftUI

/// The Mac's bots as the phone shows them: their chats and channels, asked for through the Mac's own connection.
struct BotRoom: Identifiable, Equatable {
    let id: UUID
    let pairing: UUID
    let channel: Bool
    let name: String
    let picture: String?
    let about: String
    let unread: Int
    let activity: String
    let last: Last?
    let mark: BotMark?
    /// It has no session that would be listed when it asks.
    let isAlone: Bool

    struct Last: Equatable {
        let name: String
        let text: String
        let date: Date
    }

    init?(_ m: [String: Any], pairing: UUID) {
        guard let id = (m["id"] as? String).flatMap(UUID.init(uuidString:)), let name = m["name"] as? String else { return nil }
        self.id = id
        self.pairing = pairing
        self.name = name
        channel = m["kind"] as? String == "channel"
        picture = m["picture"] as? String
        about = m["about"] as? String ?? ""
        unread = m["unread"] as? Int ?? 0
        activity = m["activity"] as? String ?? "idle"
        mark = BotMark(m)
        isAlone = m["alone"] as? Bool == true
        last = (m["last"] as? [String: Any]).flatMap { l in
            guard let text = l["text"] as? String, let ts = l["ts"] as? Double else { return nil }
            return Last(name: l["name"] as? String ?? "", text: text, date: Date(timeIntervalSince1970: ts))
        }
    }

    var link: BotLink { BotLink(pairing: pairing, room: id, thread: nil) }

    /// Where the list's filter has it: an answer not read yet is done. nil: it needs you, and its session is listed for that.
    var state: SessionFilter? {
        switch activity {
        case "needsInput": isAlone ? .needsYou : nil
        case "working": .working
        default: unread > 0 ? .done : .idle
        }
    }
}

extension ShareBoard.Chat {
    init(_ r: BotRoom) { self.init(pairing: r.pairing, room: r.id, name: r.name, channel: r.channel) }
}

/// Which agent a bot is, as the Mac draws it: a system symbol, or `builtin:` and a logo in the assets.
struct BotMark: Equatable {
    let symbol: String
    let name: String

    init?(_ m: [String: Any]) {
        guard let symbol = m["mark"] as? String, let name = m["kindName"] as? String else { return nil }
        (self.symbol, self.name) = (symbol, name)
    }

    var logo: String? { symbol.hasPrefix("builtin:") ? String(symbol.dropFirst(8)) : nil }

    /// Behind the bot's name.
    struct Icon: View {
        let mark: BotMark?
        @ScaledMetric(relativeTo: .caption2) private var side = 15.0
        var body: some View {
            if let mark {
                if let logo = mark.logo {
                    Image(logo).resizable().scaledToFit().frame(width: side, height: side)
                        .alignmentGuide(.firstTextBaseline) { $0.height * 0.85 }
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(mark.name)
                } else {
                    Image(systemName: mark.symbol).font(.caption2).foregroundStyle(.secondary).accessibilityLabel(mark.name)
                }
            }
        }
    }
}

struct BotLink: Hashable {
    let pairing: UUID
    let room: UUID
    /// The message a channel's thread hangs on.
    let thread: UUID?
}

struct BotFace: Identifiable, Equatable {
    let id: UUID
    let name: String
    let picture: String?
    let mark: BotMark?

    init?(_ m: [String: Any]) {
        mark = BotMark(m)
        guard let id = (m["id"] as? String).flatMap(UUID.init(uuidString:)), let name = m["name"] as? String else { return nil }
        self.id = id
        self.name = name
        picture = m["picture"] as? String
    }
}

struct BotLine: Identifiable, Equatable {
    let id: UUID
    /// nil: the user.
    let bot: UUID?
    let name: String
    let text: String
    let date: Date
    /// Corral's own line (stopped, failed).
    let notice: Bool
    let trigger: String?
    /// Another person who wrote it, as the Mac knows them; nil: this iPhone's.
    let author: String?
    let replies: Int
    let files: [ChatFile]

    init?(_ m: [String: Any]) {
        guard let id = (m["id"] as? String).flatMap(UUID.init(uuidString:)), let text = m["text"] as? String else { return nil }
        self.id = id
        files = (m["files"] as? [[String: Any]] ?? []).compactMap(ChatFile.init)
        // Shown as files, not by their paths on the Mac.
        self.text = files.isEmpty ? text : AttachedFile.split(text).text
        bot = (m["bot"] as? String).flatMap(UUID.init(uuidString:))
        name = m["name"] as? String ?? ""
        date = Date(timeIntervalSince1970: m["ts"] as? Double ?? 0)
        notice = m["notice"] as? Bool == true
        trigger = m["trigger"] as? String
        author = m["author"] as? String
        replies = m["replies"] as? Int ?? 0
    }
}

/// What a bot is doing in a chat.
struct BotWork: Identifiable, Equatable {
    enum State: Equatable {
        case busy(String)
        /// For whoever shared the chat to answer.
        case owner(String)
        /// Only its terminal can answer.
        case asking(String)
        case waiting(text: String, prompt: String, canAllow: Bool)
        /// A question of a bot without a terminal.
        case question(text: String, prompt: String, answers: [String])
    }

    let bot: UUID
    let state: State
    var session: BotSession?
    /// Its turn runs; what else it waits for changes a session's state.
    let runs: Bool
    var id: UUID { bot }

    init?(_ m: [String: Any]) {
        guard let bot = (m["bot"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        self.bot = bot
        session = BotSession(m)
        let text = m["text"] as? String ?? "", now = m["state"] as? String
        runs = now == "starting" || now == "working"
        switch now {
        case "queued": state = .busy("Waiting for its turn…")
        case "starting": state = .busy("Starting…")
        case "offline": state = .busy("Waiting for \(text) to connect…")
        case "owner": state = .owner(text)
        case "asking": state = .asking(text)
        case "waiting" where m["answers"] is [String]: state = .question(text: text, prompt: m["prompt"] as? String ?? "", answers: m["answers"] as? [String] ?? [])
        case "waiting": state = .waiting(text: text, prompt: m["prompt"] as? String ?? "", canAllow: m["canAllow"] as? Bool == true)
        default: state = .busy("Working…")
        }
    }
}

struct BotSession: Equatable {
    let session: UUID
    var machine: String

    init?(_ m: [String: Any]) {
        guard let s = (m["session"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        session = s
        machine = m["machine"] as? String ?? PairingInfo.Machine.thisMac
    }
}

struct BotChat: Equatable {
    var version: String
    var lines: [BotLine]
    /// The Mac has older ones.
    var more: Bool
    var bots: [BotFace]
    var work: [BotWork]
    var sessions: [BotSession]
    /// From the bot's server, as its Mac is away.
    let served: Bool

    /// `machine`: the one that answered.
    init?(_ m: [String: Any], from machine: String = PairingInfo.Machine.thisMac) {
        served = m["served"] as? Bool == true
        guard let version = m["version"] as? String, let lines = m["messages"] as? [[String: Any]] else { return nil }
        self.version = version
        self.lines = lines.compactMap(BotLine.init)
        more = m["more"] as? Bool == true
        bots = (m["bots"] as? [[String: Any]] ?? []).compactMap(BotFace.init)
        work = (m["work"] as? [[String: Any]] ?? []).compactMap(BotWork.init)
        sessions = (m["sessions"] as? [[String: Any]] ?? []).compactMap(BotSession.init)
        // A server knows only its own.
        guard served else { return }
        for i in sessions.indices { sessions[i].machine = machine }
        for i in work.indices { work[i].session?.machine = machine }
    }
}

/// Every paired Mac's bots, and while a Mac is away those its servers answer for. Asked for again when a session's
/// state changes: a bot's turn is one too.
@Observable
final class BotsModel {
    private struct Home: Equatable {
        var rooms: [BotRoom] = []
        var sessions: Set<UUID> = []
    }

    /// By pairing; kept while its Mac is out of reach.
    private var homes: [UUID: Home] = [:]
    /// Macs that answered last time.
    private var reached: Set<UUID> = []
    /// What servers said while theirs didn't, by machine.
    private var served: [String: Served] = [:]
    private struct Served: Equatable {
        let pairing: UUID
        var home: Home
    }
    private var pictures: [String: UIImage] = [:]
    let files = ChatFiles()
    /// Counts what Macs say changed.
    var changes = 0
    /// Pictures on their way.
    @ObservationIgnored private var loading: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var keepsFaces = false
    /// Bots whose picture couldn't be had, and from whom.
    @ObservationIgnored private var faceless: [String: String] = [:]

    /// The Mac's; while it is away with what servers have newer, and those only they have.
    func rooms(_ pairing: UUID) -> [BotRoom] {
        let known = homes[pairing]?.rooms ?? []
        guard !reached.contains(pairing) else { return known }
        var there = served.filter { $0.value.pairing == pairing }.sorted { $0.key < $1.key }.flatMap(\.value.home.rooms)
        return known.map { r in there.firstIndex { $0.id == r.id }.map { there.remove(at: $0) } ?? r } + there
    }
    func room(_ link: BotLink) -> BotRoom? { rooms(link.pairing).first { $0.id == link.room } }

    /// Who answers for a chat right now: its Mac, else the bot's server; nil: nobody.
    func door(_ link: BotLink, _ model: AppModel) -> Remote? {
        if let mac = model.mac(link.pairing), mac.hasBots, reached.contains(link.pairing) || !isServed(link.room, model) { return mac }
        return link.thread == nil ? model.remotes.first { $0.servesBots && served[$0.id]?.home.rooms.contains { $0.id == link.room } == true } : nil
    }

    private func isServed(_ room: UUID, _ model: AppModel) -> Bool {
        model.remotes.contains { $0.servesBots && served[$0.id]?.home.rooms.contains { $0.id == room } == true }
    }

    /// Whoever may have the pictures of a Mac's bots.
    func doors(_ pairing: UUID, _ model: AppModel) -> [Remote] {
        if let mac = model.mac(pairing), mac.hasBots, reached.contains(pairing) { return [mac] }
        return model.remotes.filter { $0.machine.pairing == pairing && $0.servesBots && served[$0.id] != nil }
    }

    /// A bot's session shows as its chat; one that needs an answer is listed too.
    func hides(_ s: SessionStatus, _ pairing: UUID) -> Bool {
        !s.needsUser && (homes[pairing]?.sessions.contains(s.id) == true || served.values.contains { $0.pairing == pairing && $0.home.sessions.contains(s.id) })
    }

    /// False when a Mac didn't answer (Corral may be starting there): worth another try.
    @discardableResult
    func refresh(_ model: AppModel) async -> Bool {
        var answered = true
        let known = Set(model.remotes.map(\.machine.pairing))
        if homes.keys.contains(where: { !known.contains($0) }) { homes = homes.filter { known.contains($0.key) } }
        var now: Set<UUID> = []
        for mac in model.remotes where mac.machine.info.isMac && mac.state == .ready {
            // Narrowed to approve-only since.
            guard mac.reach != .watching else {
                homes[mac.machine.pairing] = nil
                continue
            }
            // One that refuses (an older Corral, not running) shows none; one out of reach keeps its own.
            do {
                take(try await mac.app(["cmd": "bots"]).fields, mac.machine.pairing)
                now.insert(mac.machine.pairing)
            } catch is WireClient.ServerError {
                homes[mac.machine.pairing] = nil
                answered = false
            } catch {}
        }
        // The rest: from the servers their bots run on. One out of reach keeps what it said.
        var there = served.filter { s in !now.contains(s.value.pairing) && model.remotes.contains { $0.id == s.key } }
        for server in model.remotes where server.servesBots && !now.contains(server.machine.pairing) {
            do {
                let r = try await server.app(["cmd": "bots"]).fields
                there[server.id] = Served(pairing: server.machine.pairing, home: Self.home(r, server.machine.pairing))
            } catch is WireClient.ServerError {
                there[server.id] = nil
            } catch {}
        }
        if reached != now { reached = now }
        if served != there { served = there }
        share(model)
        Task { await keepFaces(model) }
        return answered
    }

    private static func home(_ reply: [String: Any], _ pairing: UUID) -> Home {
        Home(rooms: (reply["rooms"] as? [[String: Any]] ?? []).compactMap { BotRoom($0, pairing: pairing) },
             sessions: Set((reply["sessions"] as? [String] ?? []).compactMap(UUID.init(uuidString:))))
    }

    func take(_ reply: [String: Any], _ pairing: UUID) {
        let home = Self.home(reply, pairing)
        if homes[pairing] != home { homes[pairing] = home }
    }

    /// As `refresh` has it (tests).
    func take(served reply: [String: Any], by machine: String, _ pairing: UUID) { served[machine] = Served(pairing: pairing, home: Self.home(reply, pairing)) }

    func picture(_ name: String?, _ pairing: UUID) -> UIImage? { name.flatMap { pictures[pairing.uuidString + $0] } }

    /// For the share sheet.
    func share(_ model: AppModel) {
        let had: ShareBoard?
        do { had = try ShareBoard.read() } catch { return }
        let remotes = model.remotes, pairings = Set(remotes.map(\.machine.pairing))
        let board = ShareBoard.next(after: had, machines: remotes.map(\.machine),
                                    known: Dictionary(uniqueKeysWithValues: pairings.map { ($0, rooms($0).map { ShareBoard.Chat($0) }) }), answered: Set(homes.keys),
                                    watching: Set(remotes.filter { $0.machine.info.isMac && $0.state == .ready && $0.reach == .watching }.map(\.machine.pairing)))
        if board != had ?? ShareBoard() { board.write() }
    }

    /// Their pictures for notifications and the share sheet, which show while the app doesn't run.
    private func keepFaces(_ model: AppModel) async {
        guard !keepsFaces else { return }
        keepsFaces = true
        defer { keepsFaces = false }
        var kept = PushFaces.names()
        for pairing in Set(model.remotes.map(\.machine.pairing)) {
            for bot in rooms(pairing) where !bot.channel {
                let key = PushFaces.key(pairing, bot.id), had = kept.removeValue(forKey: key)
                guard let name = bot.picture, had != name else { continue }
                // Refused once: not at every change, only when its Mac or server connects anew.
                let attempt = key + name + doors(pairing, model).map { "\($0.id)#\($0.connection)" }.joined()
                guard faceless[key] != attempt else { continue }
                await load(name, pairing, model)
                guard let png = await picture(name, pairing)?.byPreparingThumbnail(ofSize: CGSize(width: 128, height: 128))?.pngData() else {
                    faceless[key] = attempt
                    continue
                }
                faceless[key] = nil
                if model.remotes.contains(where: { $0.machine.pairing == pairing }) { PushFaces.set(png, name: name, pairing, bot.id) }
            }
            // A Mac that hasn't answered yet may still have the rest.
            if !reached.contains(pairing) { kept = kept.filter { !$0.key.hasPrefix(pairing.uuidString) } }
        }
        kept.keys.forEach(PushFaces.forget)
        faceless = faceless.filter { f in model.remotes.contains { f.key.hasPrefix($0.machine.pairing.uuidString) } }
    }

    /// Whoever asks for one on its way waits for it too.
    func load(_ name: String?, _ pairing: UUID, _ model: AppModel) async {
        guard let name else { return }
        let key = pairing.uuidString + name
        guard pictures[key] == nil else { return }
        if let running = loading[key] { return await running.value }
        let task = Task {
            for door in doors(pairing, model) {
                guard let r = try? await door.app(["cmd": "bot-picture", "picture": name]) else { continue }
                pictures[key] = (r["png"] as? String).flatMap { Data(base64Encoded: $0) }.flatMap(UIImage.init(data:))
                return
            }
        }
        loading[key] = task
        await task.value
        loading[key] = nil
    }
}

extension Remote {
    /// The Mac itself, unless the phone only watches.
    var hasBots: Bool { machine.info.isMac && reach != .watching && reachesApp }
    /// A server that answers for the bots on it while their Mac is away.
    var servesBots: Bool { !machine.info.isMac && state == .ready && reach != .watching && features.contains("bot-chats") }
}

extension AppModel {
    /// Someone else's Macs share chats with this phone, and nothing more.
    var onlyChats: Bool { Self.onlyChats(remotes) }

    /// As the Mac has it: one of its servers may never have answered yet.
    static func onlyChats(_ remotes: [Remote]) -> Bool {
        !remotes.isEmpty && remotes.allSatisfy { r in (remotes.first { $0.machine.pairing == r.machine.pairing && $0.machine.info.isMac } ?? r).onlyChats }
    }

    func mac(_ pairing: UUID) -> Remote? { remotes.first { $0.machine.pairing == pairing && $0.machine.info.isMac } }

    /// Changes when a session's state or a connection does.
    var pulse: Int {
        var h = Hasher()
        h.combine(bots.changes)
        for r in remotes {
            h.combine(r.connection)
            h.combine(r.state == .ready)
            for s in r.sessions { h.combine(s.id); h.combine(s.activity); h.combine(s.prompt) }
        }
        return h.finalize()
    }
}

/// A bot's picture, a plain figure until it is here; a channel's sign.
struct BotAvatar: View {
    @Environment(AppModel.self) private var model
    let pairing: UUID
    let picture: String?
    var channel = false
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            Circle().fill(Color.secondary.opacity(0.14))
            if channel {
                Image(systemName: "number").font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.secondary)
            } else if let image = model.bots.picture(picture, pairing) {
                Image(uiImage: image).resizable().interpolation(.high).scaledToFill().transition(.opacity)
            } else {
                Image(systemName: "person.fill").font(.system(size: size * 0.45)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
        .task(id: Need(picture: picture, reachable: !model.bots.doors(pairing, model).isEmpty)) { await model.bots.load(picture, pairing, model) }
    }

    private struct Need: Equatable {
        let picture: String?
        let reachable: Bool
    }
}

/// A chat in the list: who, the last thing said, and whether it's news.
struct BotRoomRow: View {
    let room: BotRoom

    var body: some View {
        HStack(spacing: 12) {
            BotAvatar(pairing: room.pairing, picture: room.picture, channel: room.channel)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(room.name).font(.body.weight(room.unread > 0 ? .semibold : .medium)).lineLimit(1)
                    BotMark.Icon(mark: room.mark)
                }
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            switch room.activity {
            case "needsInput": Text("Your turn").font(.footnote.weight(.medium)).foregroundStyle(Theme.attention).fixedSize()
            case "working": Text("Working").font(.footnote.weight(.medium)).foregroundStyle(Theme.working).fixedSize()
            default: EmptyView()
            }
            if room.unread > 0 {
                Text("\(room.unread)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Theme.accentFill, in: .capsule)
                    .accessibilityLabel("\(room.unread) unread")
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("bot-" + room.name)
    }

    private var subtitle: String {
        guard let last = room.last else { return room.about }
        let text = last.text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return room.channel || last.name == "You" ? "\(last.name): \(text)" : text
    }
}
