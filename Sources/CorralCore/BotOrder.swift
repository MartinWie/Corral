import Foundation

/// What a server knows of a bot that runs on it: enough to set off its triggers, and to answer them while Corral
/// on the Mac is away. The Mac sends it anew after each change; the server keeps what it did itself until the Mac
/// has taken that over (`BotRun`, `Place.touched`).
public struct BotOrder: Codable, Equatable, Sendable {
    public var bot: Bot
    public var access: BotAccess
    public var model: String?
    /// The `corral` command is on.
    public var control: Bool
    /// Those that are on.
    public var triggers: [BotTrigger]
    /// Where they speak: the bot's chat, channels.
    public var places: [Place]
    /// It may write to the user first (`corral bot tell`).
    public var tells: Bool?
    /// What bots call the user.
    public var user: String?
    /// The Mac doesn't list it any more: kept for where it went on.
    public var gone: Bool?
    /// All its open sessions there: what it writes in any of them is its own doing.
    public var sessions: [UUID]

    public struct Place: Codable, Equatable, Sendable {
        public var room: UUID
        public var channel: BotChannel?
        public var members: [Bot]
        public var title: String
        public var session: UUID?
        public var conversation: String?
        /// What its next start is set up with (`BotSeat.setup`).
        public var setup: String
        /// Its conversation began with another setup: it is told the new instructions.
        public var renewed: Bool
        /// What was said there that its conversation doesn't know.
        public var history: [BotMessage]
        /// The server went on in it: the count of changes then, until the Mac knows.
        public var touched: Int?

        public init(room: UUID, channel: BotChannel? = nil, members: [Bot] = [], title: String, session: UUID? = nil, conversation: String? = nil,
                    setup: String, renewed: Bool = false, history: [BotMessage] = []) {
            self.room = room
            self.channel = channel
            self.members = members
            self.title = title
            self.session = session
            self.conversation = conversation
            self.setup = setup
            self.renewed = renewed
            self.history = history
        }
    }

    public init(bot: Bot, access: BotAccess, model: String?, control: Bool, triggers: [BotTrigger], places: [Place], sessions: [UUID] = [], tells: Bool? = nil, user: String? = nil) {
        self.user = user
        self.tells = tells
        self.sessions = sessions
        self.bot = bot
        self.access = access
        self.model = model
        self.control = control
        self.triggers = triggers
        self.places = places
    }

    /// Where a trigger speaks, as the Mac listed it.
    public func place(_ t: BotTrigger) -> Place? {
        places.first { $0.room == t.channel } ?? places.first { $0.room == bot.id }
    }
}

/// One time a server set off a trigger, or someone wrote from an iPhone there, until the Mac has it in its chat.
public struct BotRun: Codable, Identifiable, Equatable, Sendable {
    /// Also the id of its message in the chat.
    public var id: UUID
    public var bot: UUID
    public var room: UUID
    public var trigger: BotTrigger.Mark
    public var prompt: String
    public var date: Date
    public var phase: Phase
    /// The Mac heard of it while it was running.
    public var told: Bool?
    /// Someone wrote it (`prompt`); no trigger set it off.
    public var person: Person?

    public struct Person: Codable, Equatable, Sendable {
        /// nil: the user.
        public var author: BotAuthor?
        public init(author: BotAuthor?) { self.author = author }
    }

    public enum Phase: Codable, Equatable, Sendable {
        /// Offered to the Mac, which is connected; the server does it itself when that doesn't take it.
        case offered
        /// The Mac has it, but hasn't said yet that it keeps it.
        case taken
        /// The server's to do, once the bot is free.
        case waiting
        /// `turns`: the session's turn count before it; `began`: the agent took it up.
        case running(session: UUID, turns: Int, began: Bool)
        /// With a connected agent (`Bot.connection`), which has no session here; `began`: it has the message.
        case talking(began: Bool, ask: BotPrompt?)
        case answered(Answer)
        case failed(String, Date)
    }

    public struct Answer: Codable, Equatable, Sendable {
        /// The message's id in the chat.
        public var id: UUID
        public var text: String
        public var date: Date

        public init(id: UUID = UUID(), text: String, date: Date = Date()) {
            self.id = id
            self.text = text
            self.date = date
        }
    }

    public init(id: UUID = UUID(), bot: UUID, room: UUID, trigger: BotTrigger.Mark, prompt: String, date: Date = Date(), phase: Phase) {
        self.id = id
        self.bot = bot
        self.room = room
        self.trigger = trigger
        self.prompt = prompt
        self.date = date
        self.phase = phase
    }

    /// Written on an iPhone. `id`: the iPhone's own, so that sending it again doesn't say it twice.
    public static func wrote(_ text: String, _ author: BotAuthor?, id: UUID, to bot: UUID, phase: Phase) -> BotRun {
        var r = BotRun(id: id, bot: bot, room: bot, trigger: .init(id: UUID(), name: "", quiet: false, data: nil), prompt: text, phase: phase)
        r.person = Person(author: author)
        return r
    }

    /// The bot wrote by itself (`corral bot tell`); no trigger set it off.
    public static func told(_ text: String, by bot: UUID, room: UUID) -> BotRun {
        BotRun(bot: bot, room: room, trigger: .init(id: UUID(), name: "", quiet: true, data: nil), prompt: "", phase: .answered(.init(text: text)))
    }
    public var isTold: Bool { trigger.name.isEmpty && prompt.isEmpty }

    /// Not over yet: another time of the same trigger would only repeat it.
    public var isPending: Bool {
        switch phase {
        case .offered, .taken, .waiting, .running, .talking: true
        case .answered, .failed: false
        }
    }

    /// The server is at it.
    public var isRunning: Bool {
        switch phase {
        case .running, .talking: true
        default: false
        }
    }

    /// As the bot is told it. `known`: the Mac's own trigger, whose word counts over the server's.
    public func message(_ known: BotTrigger? = nil) -> BotMessage {
        if let person { return BotMessage(id: id, text: prompt, date: date, author: person.author) }
        var mark = trigger
        if let known { mark = .init(id: known.id, name: known.name, quiet: known.quiet, data: trigger.data) }
        return BotMessage(id: id, text: known?.prompt ?? prompt, date: date, trigger: mark)
    }
}

/// The Mac's words with a server about its bots, `bots {op}` on the wire. The server says `bots` when there is
/// something to `pull`; what the Mac has in its chat it ends with `done`, and only then its orders are taken (`set`).
public enum BotWire {
    public static let feature = "bots"

    /// What the server did, for one Mac (`owner`).
    public struct News: Codable, Equatable, Sendable {
        public var runs: [BotRun]
        public var places: [Moved]
        /// Told back with `done`: later changes stay.
        public var count: Int
        /// Chats read on an iPhone there, up to then.
        public var seen: [Seen]?

        public init(runs: [BotRun], places: [Moved], count: Int, seen: [Seen]? = nil) {
            self.seen = seen
            self.runs = runs
            self.places = places
            self.count = count
        }
    }

    public struct Seen: Codable, Equatable, Sendable {
        public var bot: UUID
        public var date: Date
        /// Someone with shared chats, by their iPhone; nil: the user.
        public var by: UUID?
        public init(bot: UUID, date: Date, by: UUID? = nil) { (self.bot, self.date, self.by) = (bot, date, by) }
    }

    /// A place the server went on in.
    public struct Moved: Codable, Equatable, Sendable {
        public var bot: UUID
        public var room: UUID
        public var session: UUID?
        public var conversation: String?
        public var setup: String
        /// Its session still runs there, in this folder.
        public var alive: Bool
        public var cwd: String?

        public init(bot: UUID, room: UUID, session: UUID?, conversation: String?, setup: String, alive: Bool, cwd: String?) {
            self.bot = bot
            self.room = room
            self.session = session
            self.conversation = conversation
            self.setup = setup
            self.alive = alive
            self.cwd = cwd
        }
    }

    public static func object(_ value: some Encodable) -> Any? {
        (try? JSONEncoder().encode(value)).flatMap { try? JSONSerialization.jsonObject(with: $0, options: [.fragmentsAllowed]) }
    }

    public static func value<T: Decodable>(_ type: T.Type, _ object: Any?) -> T? {
        guard let object, let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

/// How a bot's agent starts.
public struct BotStart: Equatable, Sendable {
    public var extra: [String]
    public var env: [String: String]
    /// Before the first message, for agents that take no instructions of their own.
    public var preamble: String
    /// Before the next message of a conversation that began with other instructions.
    public var changed: String

    public init(_ bot: Bot, access: BotAccess, home: String, soul: String, memory: String, channel: BotChannel?, members: [Bot], corral: Bool, tells: Bool = false,
                user: String? = nil) {
        (extra, env) = Bot.launch(bot.agent, access: access, home: home, soul: bot.soulRule ?? .asked)
        let rules = BotTalk.instructions(bot, home: home, soul: soul, memory: memory, channel: channel, members: members, corral: corral, tells: tells, asks: access == .ask, user: user)
        preamble = ""
        // Last: the option before it may take several values.
        if bot.agent == .claude || bot.agent == .pi { extra += ["--append-system-prompt", rules] } else { preamble = rules + "\n\n---\n\n" }
        // A resumed conversation keeps the instructions it began with, Claude's recorded system prompt too.
        changed = "Your instructions changed. These replace the earlier ones:\n\n" + rules + "\n\n---\n\n"
    }
}

/// How often bots may write first: one that loops doesn't flood a phone.
public struct BotTells: Sendable {
    public static let most = 20, span: TimeInterval = 3600
    public static let tooMany = "You wrote \(most) times in the last hour. Put the rest in your final message."
    private var times: [UUID: [Date]] = [:]

    public init() {}

    public mutating func take(_ bot: UUID, now: Date = Date()) -> Bool {
        times = times.mapValues { $0.filter { now.timeIntervalSince($0) < Self.span } }.filter { !$0.value.isEmpty }
        guard times[bot, default: []].count < Self.most else { return false }
        times[bot, default: []].append(now)
        return true
    }
}

/// Claude's question about a folder it hasn't worked in, as its screen shows it.
public enum TrustPrompt {
    /// Looks at the pointer, and Downs for it: Claude may miss the first while it starts, and Return on
    /// "No, exit" ends it.
    public static let looks = 4, downs = 3

    public static func shown(_ screen: String) -> Bool {
        screen.range(of: "trust this folder", options: .caseInsensitive) != nil
            && screen.range(of: "Enter to confirm", options: .caseInsensitive) != nil
    }

    public static func atYes(_ screen: String) -> Bool {
        screen.components(separatedBy: "\n").last { $0.contains("❯") }?.range(of: "yes", options: .caseInsensitive) != nil
    }

    public enum Step { case confirm, down, look, giveUp }

    /// Return only once the pointer is seen on Yes. Down again only when a whole round of looks saw nothing
    /// move: the menu wraps.
    public static func step(_ screen: String, look: Int) -> Step {
        if atYes(screen) { return .confirm }
        guard look < looks * downs else { return .giveUp }
        return look % looks == 0 ? .down : .look
    }

    /// Until the next look.
    public static func pause(_ look: Int) -> TimeInterval { TypedMessage.submitDelay * Double(look % looks + 1) }
}
