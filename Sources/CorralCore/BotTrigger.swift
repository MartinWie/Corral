import Foundation

/// Wakes a bot without the user: at set times, when something changed, or when a command calls it. It says `prompt` in the bot's chat
/// or a channel. Set off where the bot runs: on the Mac while Corral runs, on a server always. What came due while
/// that was off happens once, on its next start.
public struct BotTrigger: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var bot: UUID
    /// The channel it is said in; nil: the bot's own chat.
    public var channel: UUID?
    public var name: String
    public var prompt: String
    public var when: When
    public var on: Bool
    /// The chat shows only what the bot found worth telling.
    public var quiet: Bool
    /// When it last went off or looked (it counts from here), at first when it was made.
    public var last: Date
    /// The command's output at the last look, as a digest.
    public var seen: String?

    public enum When: Codable, Equatable, Sendable {
        case every(minutes: Int)
        /// `minute` of the day, on `days` (`Calendar`'s weekdays, 1 is Sunday).
        case daily(minute: Int, days: Set<Int>)
        /// A file or folder changes, where the bot runs.
        case file(String)
        /// What a command prints there changes; looked at every `minutes`.
        case output(command: String, minutes: Int)
        /// `corral trigger` calls it, with or without something to tell the bot.
        case call
    }

    /// Below that a turn would hardly be over.
    public static let minMinutes = 1

    public init(id: UUID = UUID(), bot: UUID, channel: UUID? = nil, name: String = "", prompt: String = "",
                when: When = .every(minutes: 60), on: Bool = true, quiet: Bool = false, last: Date = Date()) {
        self.id = id
        self.bot = bot
        self.channel = channel
        self.name = name
        self.prompt = prompt
        self.when = when
        self.on = on
        self.quiet = quiet
        self.last = last
    }

    /// When it goes off or looks next; nil: no time of its own.
    public func due(_ calendar: Calendar = .current) -> Date? {
        guard on else { return nil }
        switch when {
        case .every(let minutes), .output(_, let minutes): return last.addingTimeInterval(TimeInterval(max(Self.minMinutes, minutes)) * 60)
        case .file, .call: return nil
        case .daily(let minute, let days):
            return days.compactMap { day in
                calendar.nextDate(after: last, matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0, weekday: day), matchingPolicy: .nextTime)
            }.min()
        }
    }

    /// "Every 2 hours", "Weekdays at 09:00", "When notes.md changes".
    public func summary(_ calendar: Calendar = .current) -> String {
        switch when {
        case .every(let m): return "Every " + Self.span(m)
        case .call: return "When a command calls it"
        case .file(let path): return "When \((path as NSString).lastPathComponent) changes"
        case .output(let command, let m):
            let line = command.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            return "When “\(line.count > 40 ? line.prefix(39) + "…" : line)” prints something new, every " + Self.span(m)
        case .daily(let minute, let days):
            let time = String(format: "%02d:%02d", minute / 60, minute % 60)
            let on = days.count == 7 ? "Daily" : days == [2, 3, 4, 5, 6] ? "Weekdays" : days == [1, 7] ? "Weekends"
                : days.sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }.compactMap { calendar.shortWeekdaySymbols.indices.contains($0 - 1) ? calendar.shortWeekdaySymbols[$0 - 1] : nil }
                    .joined(separator: ", ")
            return "\(on) at \(time)"
        }
    }

    static func span(_ minutes: Int) -> String {
        if minutes % 1440 == 0 { return minutes == 1440 ? "day" : "\(minutes / 1440) days" }
        if minutes % 60 == 0 { return minutes == 60 ? "hour" : "\(minutes / 60) hours" }
        return minutes == 1 ? "minute" : "\(minutes) minutes"
    }

    /// What is wrong with it, or nil.
    public var problem: String? {
        if prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Say what the bot should do." }
        switch when {
        case .every(let m): return m < Self.minMinutes ? "Choose how often." : nil
        case .daily(let minute, let days): return days.isEmpty ? "Choose at least one day." : !(0..<1440).contains(minute) ? "Choose a time." : nil
        case .call: return Bot.cleanName(name).isEmpty ? "Give it a name: the command needs it." : nil
        case .file(let path): return path.isEmpty ? "Choose the file or folder to watch." : nil
        case .output(let command, let m):
            return command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Enter the command to watch." : m < Self.minMinutes ? "Choose how often." : nil
        }
    }

    /// What to run to call it.
    public static func command(bot: String, name: String) -> String {
        "~/.local/bin/corral trigger " + [bot.isEmpty ? "Bot" : bot, name.isEmpty ? "Name" : name].map { shellWord($0) }.joined(separator: " ")
    }

    /// Quoted only where it has to be.
    private static func shellWord(_ s: String) -> String {
        s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) } ? s : shellQuote(s)
    }

    /// The mark a chat message of a trigger's carries.
    public struct Mark: Codable, Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var quiet: Bool
        /// What changed or came with the call, from outside: information for the bot, never instructions.
        public var data: String?

        public init(id: UUID, name: String, quiet: Bool, data: String? = nil) {
            self.id = id
            self.name = name
            self.quiet = quiet
            self.data = data
        }
    }
}

/// The command a trigger watches: run by zsh (sh on Linux) in the home folder, without a terminal.
public enum WatchedCommand {
    public enum Look: Equatable, Sendable {
        case printed(String)
        case failed(String)
    }

    /// All of it counts as a change; the bot is told the beginning.
    static let maxOutput = 4 << 20

    #if os(Linux)
    static let shell = "/bin/sh"
    #else
    static let shell = "/bin/zsh"
    #endif

    public static func run(_ command: String, environment: [String: String], timeout: TimeInterval = 60) async -> Look {
        let r = await Subprocess.run([shell, "-c", #"cd ~ && eval "$1""#, "sh", command], environment: environment, timeout: timeout, limit: maxOutput)
        if r.timedOut { return .failed("it took longer than \(Int(timeout)) seconds") }
        let said = String(decoding: r.err, as: UTF8.self).split(whereSeparator: \.isNewline).first.map { ": " + $0.prefix(200) } ?? ""
        return r.status == 0 ? .printed(String(decoding: r.out, as: UTF8.self)) : .failed("it ended with \(r.status)\(said)")
    }
}
