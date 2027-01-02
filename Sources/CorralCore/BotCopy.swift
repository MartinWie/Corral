import Foundation

/// A bot's chat as its Mac has it, kept on the server the bot runs on: the user's iPhones read and write there while
/// that Mac is away (`BotDesk`). Channels aren't: other bots in them may run elsewhere.
public struct BotCopy: Codable, Equatable, Sendable {
    /// Servers that answer iPhones about their bots.
    public static let feature = "bot-chats"

    public var bot: UUID
    public var name: String
    /// `BotPictures` name; the server asks for those it lacks.
    public var picture: String
    /// The newest, without what the chat doesn't show.
    public var messages: [BotMessage]
    public var unread: Int
    /// Without a session, so nothing else tells when it asks.
    public var alone: Bool

    /// Kept small: a chat that changed is sent whole.
    public static let most = 60, maxText = 8_000, maxAll = 128 << 10

    public init(_ bot: Bot, picture: String, shown: [BotMessage], unread: Int) {
        (self.bot, name, self.picture, self.unread) = (bot.id, bot.name, picture, unread)
        alone = bot.connection != nil
        messages = Self.newest(shown)
    }

    public static func newest(_ shown: [BotMessage]) -> [BotMessage] {
        var out: [BotMessage] = [], size = 0
        for var m in shown.suffix(most).reversed() {
            m.text = BotTalk.clip(m.text, maxText)
            // Not shown, and long.
            m.trigger?.data = nil
            size += m.text.utf8.count
            guard out.isEmpty || size <= maxAll else { break }
            out.append(m)
        }
        return out.reversed()
    }
}

/// An iPhone that may use the bots' chats on a server, and who holds it.
public struct BotReader: Codable, Equatable, Sendable {
    /// Servers that hold an iPhone to the chats shared with it: only those get its key.
    public static let feature = "bot-guests"

    public var phone: UUID
    /// nil: the user.
    public var author: BotAuthor?
    /// The chats there that are shared with it, each from then on; nil: all.
    public var rooms: [UUID: Date]?
    /// With `rooms`: read on the Mac up to then.
    public var seen: [UUID: Date]?

    public init(phone: UUID, author: BotAuthor?, rooms: [UUID: Date]? = nil, seen: [UUID: Date]? = nil) {
        (self.phone, self.author, self.rooms, self.seen) = (phone, author, rooms, seen)
    }

    public var viewer: PhoneViewer { PhoneViewer(author: author, rooms: rooms) }
}

/// Whose iPhone asks about bots, and what it may see. The same on the Mac and on servers.
public struct PhoneViewer: Sendable {
    /// nil: the user.
    public var author: BotAuthor?
    /// The chats it may see, each from then on; nil: all, and what they are made of.
    public var rooms: [UUID: Date]?

    public init(author: BotAuthor?, rooms: [UUID: Date]?) { (self.author, self.rooms) = (author, rooms) }

    public var isGuest: Bool { rooms != nil }
    public func sees(_ room: UUID) -> Bool { rooms.map { $0[room] != nil } ?? true }
    public func sees(_ m: BotMessage, in room: UUID) -> Bool { rooms.map { r in r[room].map { m.date >= $0 } ?? false } ?? true }

    /// What `m` says to them. Notices are the user's (`owner`): they may name folders and servers.
    public func text(_ m: BotMessage, owner: String?) -> String {
        guard isGuest else { return m.text }
        if m.notice == true, !BotTalk.openNotices.contains(m.text) { return "Something here needs \(owner ?? "the owner")." }
        return AttachedFile.split(m.text).text
    }

    /// Who wrote a person's message; nil: they did.
    public func writer(_ m: BotMessage, owner: String?) -> String? {
        writes(m) ? nil : m.author?.name ?? owner ?? "Owner"
    }

    public func writes(_ m: BotMessage) -> Bool {
        if let a = m.author?.id, let b = author?.id { a == b } else { m.author?.name == author?.name }
    }

    /// `m` as the iPhone app gets it. `name`: its bot's. `file`: what is known of each of its files; without a size it isn't there (yet).
    public func wire(_ m: BotMessage, owner: String?, name: String?, file: (AttachedFile) -> [String: Any]) -> [String: Any] {
        var o: [String: Any] = ["id": m.id.uuidString, "text": BotTalk.clip(text(m, owner: owner), BotTalk.maxPost), "ts": m.date.timeIntervalSince1970]
        if let bot = m.bot { (o["bot"], o["name"]) = (bot.uuidString, name ?? "Deleted bot") }
        if m.notice == true { o["notice"] = true }
        // Neither is the user: shown alike.
        if let name = m.trigger?.name ?? m.from { o["trigger"] = name } else if m.bot == nil, m.notice != true, let name = writer(m, owner: owner) { o["author"] = name }
        let files = AttachedFile.split(m.text).files
        if !files.isEmpty { o["files"] = files.map { f in file(f).merging(["file": f.id, "name": f.name]) { $1 } } }
        return o
    }

    /// The last one of a chat, for the app's list.
    public func line(_ m: BotMessage, owner: String?, name: String?) -> [String: Any] {
        ["text": String((m.notice == true ? text(m, owner: owner) : AttachedFile.plain(m.text)).prefix(200)), "ts": m.date.timeIntervalSince1970,
         "name": m.bot == nil ? m.trigger?.name ?? m.from ?? writer(m, owner: owner) ?? "You" : name ?? ""]
    }

    /// Its answer is theirs to give: a bot's plain question, never a permission.
    public func mayAnswer(_ p: BotPrompt) -> Bool { !isGuest || p.isForAnyone }
}

extension BotTalk {
    /// Of a message from an iPhone. In bytes too: a character can have any number of marks.
    public static let maxPost = 100_000, maxPostBytes = 256 << 10
    /// A chat's answer stays far below a frame (`ServerWire.maxFrame`); older messages stay here.
    public static let maxChat = 1 << 20

    /// Why an iPhone's message isn't taken; nil: it is.
    public static func refusal(_ text: String) -> String? {
        text.isEmpty ? "Nothing to send." : text.count > maxPost || text.utf8.count > maxPostBytes ? "That message is too long." : nil
    }
    public static let stopped = "Stopped.", finished = "Finished without a message."
    public static let nobody = "Nobody was asked. Mention a bot with @, or give the channel a lead."
    /// Notices that say the same to people a chat is shared with.
    public static let openNotices: Set = [stopped, finished, nobody]
}
