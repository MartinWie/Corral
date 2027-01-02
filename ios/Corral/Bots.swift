import CorralWire
import SwiftUI

/// The Mac's bots as the phone shows them: their chats and channels, asked for through the Mac's own connection.
nonisolated struct BotRoom: Identifiable, Equatable, Codable {
    let id: UUID
    let pairing: UUID
    let channel: Bool
    let name: String
    let picture: String?
    let about: String
    let unread: Int
    let activity: String
    let last: Last?
    /// It has no session that would be listed when it asks.
    let isAlone: Bool

    struct Last: Equatable, Codable {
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
        case "working", "background": .working
        default: unread > 0 ? .done : .idle
        }
    }
}

extension ShareBoard.Chat {
    init(_ r: BotRoom) { self.init(pairing: r.pairing, room: r.id, name: r.name, channel: r.channel) }
}

struct BotLink: Hashable {
    let pairing: UUID
    let room: UUID
    /// The message a channel's thread hangs on.
    let thread: UUID?
}

nonisolated struct BotFace: Identifiable, Equatable, Codable {
    let id: UUID
    let name: String
    let picture: String?

    init?(_ m: [String: Any]) {
        guard let id = (m["id"] as? String).flatMap(UUID.init(uuidString:)), let name = m["name"] as? String else { return nil }
        self.id = id
        self.name = name
        picture = m["picture"] as? String
    }
}

nonisolated struct BotLine: Identifiable, Equatable, Codable {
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
    /// Not with its bots yet; nil: it is.
    var delivery: Delivery?

    enum Delivery: Equatable, Codable {
        /// On this iPhone.
        case unsent, sending, refused(String)
        /// One before it was refused.
        case behind
        /// On the Mac, where it can still be deleted.
        case waits
    }

    /// Still on this iPhone.
    var isHere: Bool { delivery != nil && delivery != .waits }

    @MainActor init(_ m: Unsent, in outbox: Outbox, _ delivery: Delivery) {
        (id, text, date, self.delivery) = (m.id, m.text, m.date, delivery)
        files = m.files.map { ChatFile($0, at: outbox.url($0)) }
        (bot, name, notice, trigger, author, replies) = (nil, "", false, nil, nil, 0)
    }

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
        delivery = m["waits"] as? Bool == true ? .waits : nil
    }
}

/// What a bot is doing in a chat.
nonisolated struct BotWork: Identifiable, Equatable, Codable {
    enum State: Equatable, Codable {
        case busy(String)
        /// It answered, and goes on when a command it started ends.
        case background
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
        case "background": state = .background
        case "offline": state = .busy("Waiting for \(text) to connect…")
        case "owner": state = .owner(text)
        case "asking": state = .asking(text)
        case "waiting" where m["answers"] is [String]: state = .question(text: text, prompt: m["prompt"] as? String ?? "", answers: m["answers"] as? [String] ?? [])
        case "waiting": state = .waiting(text: text, prompt: m["prompt"] as? String ?? "", canAllow: m["canAllow"] as? Bool == true)
        default: state = .busy("Working…")
        }
    }
}

nonisolated struct BotSession: Equatable, Codable {
    let session: UUID
    var machine: String

    init?(_ m: [String: Any]) {
        guard let s = (m["session"] as? String).flatMap(UUID.init(uuidString:)) else { return nil }
        session = s
        machine = m["machine"] as? String ?? PairingInfo.Machine.thisMac
    }
}

nonisolated struct BotChat: Equatable, Shortened {
    var version: String
    var lines: [BotLine]
    /// The Mac has older ones.
    var more: Bool
    var bots: [BotFace]
    var work: [BotWork]
    var sessions: [BotSession]
    /// From the bot's server, as its Mac is away.
    let served: Bool

    var count: Int { lines.count }

    func newest(_ n: Int) -> BotChat {
        guard lines.count > n else { return self }
        var out = self
        (out.lines, out.more) = (lines.suffix(n), true)
        return out
    }

    /// Asked for whole when it is read again: a Mac that restarted counts anew.
    var kept: BotChat {
        var out = self
        out.version = ""
        return out
    }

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
    nonisolated struct Home: Equatable, Codable {
        var rooms: [BotRoom] = []
        var sessions: Set<UUID> = []
    }

    /// By pairing; kept while its Mac is out of reach.
    private var homes: [UUID: Home] = [:]
    /// Macs that answered last time.
    private var reached: Set<UUID> = []
    /// Macs that are connected, but Corral isn't open there.
    private var closed: Set<UUID> = []
    /// When each told of its bots last.
    private var heard: [UUID: Date] = [:]
    /// What servers said while theirs didn't, by machine.
    private var served: [String: Served] = [:]
    private struct Served: Equatable {
        let pairing: UUID
        var home: Home
    }
    private var pictures: [String: UIImage] = [:]
    /// The small ones notifications use, while nobody can be asked.
    private var faces: [String: UIImage] = [:]
    let files = ChatFiles()
    /// Counts what Macs say changed.
    var changes = 0
    /// Pictures on their way.
    @ObservationIgnored private var loading: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var keepsFaces = false
    /// Macs whose chats on disk are only those they still share.
    @ObservationIgnored private var isPruned: Set<UUID> = []
    /// Bots whose picture couldn't be had, and from whom.
    @ObservationIgnored private var faceless: [String: String] = [:]
    /// What the keychain holds for the share sheet, and what `keepFaces` last went through: it is slow, and mostly nothing changed.
    @ObservationIgnored private var shared: ShareBoard?
    @ObservationIgnored private var facesKept: [String]?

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
        if let mac = model.mac(link.pairing), mac.hasBots, reached.contains(link.pairing) || !isServed(link.room, model) && !closed.contains(link.pairing) { return mac }
        return link.thread == nil ? model.remotes.first { $0.servesBots && served[$0.id]?.home.rooms.contains { $0.id == link.room } == true } : nil
    }

    /// The same, and it said so itself: what is written goes there. Corral may be closed on a Mac that is connected.
    func answering(_ link: BotLink, _ model: AppModel) -> Remote? {
        door(link, model).flatMap { $0.machine.info.isMac && !reached.contains(link.pairing) ? nil : $0 }
    }

    func isClosed(_ mac: Remote) -> Bool { mac.state == .ready && closed.contains(mac.machine.pairing) }

    /// From when a Mac's bots are, while it can't be asked.
    func date(_ pairing: UUID, _ model: AppModel) -> Date? {
        let left = model.mac(pairing)?.updated
        return reached.contains(pairing) ? left ?? heard[pairing] : heard[pairing] ?? left
    }

    /// Above what isn't live; `date`: when it was.
    func notLive(_ pairing: UUID, _ date: Date?, _ model: AppModel) -> String {
        guard let mac = model.mac(pairing) else { return "Not connected" }
        guard isClosed(mac) else { return mac.notLive(date) }
        return "Corral isn’t open on \(mac.name)" + (date.map { ". Last updated \($0.seen)" } ?? "")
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
        if heard.keys.contains(where: { !known.contains($0) }) { heard = heard.filter { known.contains($0.key) } }
        var now: Set<UUID> = []
        let macs = model.remotes.filter { $0.machine.info.isMac && $0.state == .ready }
        // Narrowed to approve-only since.
        for mac in macs where mac.reach == .watching { forget(mac.machine.pairing, model) }
        var shut = closed.intersection(macs.filter { $0.reach != .watching }.map(\.machine.pairing))
        // One that refuses shows none; one out of reach, or where Corral isn't open, keeps its own.
        await Self.ask(macs.filter { $0.reach != .watching }, Self.home(of:)) { mac, answer in
            switch answer {
            case .home(let home):
                let pairing = mac.machine.pairing, ids = Set(home.rooms.map(\.id))
                // Someone it shares chats with may have fewer now.
                if !isPruned.contains(pairing) || homes[pairing].map({ Set($0.rooms.map(\.id)) }) != ids { model.seen.keep(only: ids, of: .bots(pairing)) }
                isPruned.insert(pairing)
                take(home, pairing)
                now.insert(pairing)
                shut.remove(pairing)
            case .closed:
                shut.insert(mac.machine.pairing)
                answered = false
            case .refused:
                homes[mac.machine.pairing] = nil
                shut.remove(mac.machine.pairing)
                answered = false
            case .away: break
            }
        }
        // The rest: from the servers their bots run on. One out of reach keeps what it said.
        var there = served.filter { s in !now.contains(s.value.pairing) && model.remotes.contains { $0.id == s.key } }
        await Self.ask(model.remotes.filter { $0.servesBots && !now.contains($0.machine.pairing) }, Self.home(of:)) { server, answer in
            switch answer {
            case .home(let home): there[server.id] = Served(pairing: server.machine.pairing, home: home)
            case .refused, .closed: there[server.id] = nil
            case .away: break
            }
        }
        // Out of reach since: known until then.
        for p in reached.subtracting(now) where !shut.contains(p) {
            if let mac = model.mac(p), mac.state != .ready, let left = mac.updated { heard[p] = left }
        }
        if closed != shut { closed = shut }
        if reached != now { reached = now }
        if served != there { served = there }
        share(model)
        model.sender.deliver()
        Task { await keepFaces(model) }
        return answered
    }

    /// What the phone may no longer see.
    func forget(_ pairing: UUID, _ model: AppModel) {
        heard[pairing] = nil
        guard homes.removeValue(forKey: pairing) != nil || !isPruned.contains(pairing) else { return }
        isPruned.insert(pairing)
        model.seen.keep(only: [], of: .bots(pairing))
        model.keepList()
    }

    /// To look at while no Mac answers.
    func kept(_ pairings: Set<UUID>) -> [String: Home] { Dictionary(uniqueKeysWithValues: homes.filter { pairings.contains($0.key) }.map { ($0.key.uuidString, $0.value) }) }

    func heard(_ pairings: Set<UUID>, _ model: AppModel) -> [String: Date] {
        Dictionary(uniqueKeysWithValues: pairings.compactMap { p in
            (reached.contains(p) && model.mac(p)?.state == .ready ? .now : date(p, model)).map { (p.uuidString, $0) }
        })
    }

    func restore(_ was: [String: Home], _ dates: [String: Date] = [:]) {
        for (id, home) in was {
            guard let pairing = UUID(uuidString: id), homes[pairing] == nil, !reached.contains(pairing) else { continue }
            (homes[pairing], heard[pairing]) = (home, dates[id])
        }
    }

    /// `closed`: nobody was there to ask.
    enum Answer: Sendable { case home(Home), refused, closed, away }

    /// All at once: a slow one holds nobody up. `heard` as each answers.
    static func ask(_ remotes: [Remote], _ home: @escaping @MainActor (Remote) async throws -> Home, heard: (Remote, Answer) -> Void) async {
        await withTaskGroup(of: (Int, Answer).self) { group in
            for (i, r) in remotes.enumerated() { group.addTask { (i, await answer(of: r, home)) } }
            for await (i, answer) in group { heard(remotes[i], answer) }
        }
    }

    private static func answer(of remote: Remote, _ home: @MainActor (Remote) async throws -> Home) async -> Answer {
        do { return .home(try await home(remote)) } catch let e as WireClient.ServerError { return e.isClosed ? .closed : .refused } catch { return .away }
    }

    private static func home(of remote: Remote) async throws -> Home { home(try await remote.app(["cmd": "bots"]).fields, remote.machine.pairing) }

    private static func home(_ reply: [String: Any], _ pairing: UUID) -> Home {
        Home(rooms: (reply["rooms"] as? [[String: Any]] ?? []).compactMap { BotRoom($0, pairing: pairing) },
             sessions: Set((reply["sessions"] as? [String] ?? []).compactMap(UUID.init(uuidString:))))
    }

    func take(_ reply: [String: Any], _ pairing: UUID) { take(Self.home(reply, pairing), pairing) }

    private func take(_ home: Home, _ pairing: UUID) {
        if homes[pairing] != home { homes[pairing] = home }
        heard[pairing] = .now
    }

    /// As `refresh` has it (tests).
    func take(served reply: [String: Any], by machine: String, _ pairing: UUID) { served[machine] = Served(pairing: pairing, home: Self.home(reply, pairing)) }

    func picture(_ name: String?, _ pairing: UUID) -> UIImage? { name.flatMap { pictures[pairing.uuidString + $0] ?? faces[pairing.uuidString + $0] } }

    /// For the share sheet.
    func share(_ model: AppModel) {
        let had: ShareBoard
        do { had = try shared ?? ShareBoard.read() ?? ShareBoard() } catch { return }
        let remotes = model.remotes, pairings = Set(remotes.map(\.machine.pairing))
        let board = ShareBoard.next(after: had, machines: remotes.map(\.machine),
                                    known: Dictionary(uniqueKeysWithValues: pairings.map { ($0, rooms($0).map { ShareBoard.Chat($0) }) }), answered: Set(homes.keys),
                                    watching: Set(remotes.filter { $0.machine.info.isMac && $0.state == .ready && $0.reach == .watching }.map(\.machine.pairing)))
        shared = board == had || board.write() ? board : nil
    }

    /// Their pictures for notifications and the share sheet, which show while the app doesn't run.
    private func keepFaces(_ model: AppModel) async {
        let wanted = Set(model.remotes.map(\.machine.pairing)).sorted { $0.uuidString < $1.uuidString }.flatMap { p in
            ["\(p) \(reached.contains(p)) " + doors(p, model).map { "\($0.id)#\($0.connection)" }.joined()] + rooms(p).filter { !$0.channel }.map { "\($0.id) \($0.picture ?? "")" }
        }
        guard !keepsFaces, wanted != facesKept else { return }
        keepsFaces = true
        defer { (keepsFaces, facesKept) = (false, wanted) }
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
            guard faces[key] == nil, let bot = rooms(pairing).first(where: { $0.picture == name })?.id else { return }
            faces[key] = await Self.face(pairing, bot)
        }
        loading[key] = task
        await task.value
        loading[key] = nil
    }
}

extension BotsModel {
    @concurrent private static func face(_ pairing: UUID, _ bot: UUID) async -> UIImage? { PushFaces.png(pairing, bot).flatMap(UIImage.init(data:)) }
}

extension Remote {
    /// The Mac itself, unless the phone only watches.
    var hasBots: Bool { machine.info.isMac && reach != .watching && reachesApp }
    /// A server that answers for the bots on it while their Mac is away.
    var servesBots: Bool { !machine.info.isMac && state == .ready && reach != .watching }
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
    /// Written here and not sent yet.
    var unsent: Unsent?
    /// From when it is, where the others aren't from then.
    var date: Date?

    var body: some View {
        HStack(spacing: 12) {
            BotAvatar(pairing: room.pairing, picture: room.picture, channel: room.channel)
            VStack(alignment: .leading, spacing: 2) {
                Text(room.name).font(.body.weight(room.unread > 0 ? .semibold : .medium)).lineLimit(1)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let date { Text("Last updated \(date.seen)").font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            switch room.activity {
            case "needsInput": Text("Your turn").font(.footnote.weight(.medium)).foregroundStyle(Theme.attention).fixedSize()
            case "working": Text("Working").font(.footnote.weight(.medium)).foregroundStyle(Theme.working).fixedSize()
            case "background": Text("Waiting for job").font(.footnote.weight(.medium)).foregroundStyle(.secondary).fixedSize()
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
        if let m = unsent { return "Not sent yet: " + (m.text.isEmpty ? m.files.map(\.name).joined(separator: ", ") : AgentText.line(m.text)) }
        guard let last = room.last else { return room.about.isEmpty ? "No messages yet" : room.about }
        let text = AgentText.line(last.text)
        return room.channel || last.name == "You" ? "\(last.name): \(text)" : text
    }
}
