import Foundation

/// A bot's chat as its Mac has it, kept on the server the bot runs on: the user's iPhones read and write there while
/// that Mac is away (`BotDesk`). Channels aren't: other bots in them may run elsewhere.
public struct BotCopy: Codable, Equatable, Sendable {
    /// Servers that answer iPhones about their bots.
    public static let feature = "bot-chats"

    public var bot: UUID
    public var name: String
    public var about: String
    /// `BotPictures` name; the server asks for those it lacks.
    public var picture: String
    /// `BotMark.symbol`, and its words.
    public var mark: String
    public var kind: String
    /// The newest, without what the chat doesn't show.
    public var messages: [BotMessage]
    public var unread: Int
    /// Without a session, so nothing else tells when it asks.
    public var alone: Bool

    /// Kept small: a chat that changed is sent whole.
    public static let most = 60, maxText = 8_000, maxAll = 128 << 10

    public init(_ bot: Bot, about: String, picture: String, mark: String, shown: [BotMessage], unread: Int) {
        (self.bot, name, self.about, self.picture, self.mark, kind, self.unread) = (bot.id, bot.name, about, picture, mark, bot.kindName, unread)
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
    public var phone: UUID
    /// nil: the user.
    public var author: BotAuthor?

    public init(phone: UUID, author: BotAuthor?) { (self.phone, self.author) = (phone, author) }
}
