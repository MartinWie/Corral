import Foundation

/// What a server that is a sandbox (`RemoteHost.isSandbox`) may do. Something hostile may run in it, so all that isn't
/// named here is refused: a message added later too, until someone adds it on purpose.
public enum Sandbox {
    // MARK: What it sends

    /// A message of its own, as far as it counts; nil: refused. (Answers only go to what Corral asked.)
    static func take(_ m: [String: Any]) -> [String: Any]? {
        switch m["t"] as? String {
        case "hook", "gone", "control", "control-gone": m
        // That there is news, nothing else: what they may say is up to `take(_:News)`.
        case BotWire.feature: ["t": BotWire.feature]
        default: nil
        }
    }

    /// Its hooks end up in the saved state and in the window: no endless names.
    static func take(_ m: HookWire.Message) -> HookWire.Message {
        var m = m
        for key in [\HookEvent.sessionId, \.cwd, \.title, \.status, \.notificationType, \.source, \.trigger, \.tool, \.subagent, \.transcriptPath] {
            m.event[keyPath: key] = m.event[keyPath: key].map { clip($0, maxName) }
        }
        m.event.endedAgents = m.event.endedAgents?.map { clip($0, maxName) }
        m.event.runningAgents = m.event.runningAgents?.map { clip($0, maxName) }
        // Half a command is another one.
        if let r = m.event.resume, r.argv.reduce(r.cwd?.utf8.count ?? 0, { $0 + $1.utf8.count }) > maxText { m.event.resume = nil }
        return m
    }

    /// A text for the chats.
    public static func take(_ text: String, allow: (Double) -> Bool) -> String {
        let text = clip(text, maxText)
        return allow(Double(text.utf8.count)) ? text : "Left out: this sandbox writes too much."
    }

    /// What its bots did: nothing in a person's name, and no more text than `allow` has room for.
    public static func take(_ news: BotWire.News, allow: (Double) -> Bool) -> BotWire.News {
        func text(_ s: String) -> String { take(s, allow: allow) }
        func name(_ s: String) -> String { clip(s, maxName) }
        let runs = news.runs.filter { $0.person == nil }.prefix(maxRuns).compactMap { run -> BotRun? in
            // Each takes room in the chat, however short it is.
            guard allow(Double(perRun + min(run.trigger.name.utf8.count, maxName))) else { return nil }
            var run = run
            run.trigger.name = name(run.trigger.name)
            run.prompt = text(run.prompt)
            run.trigger.data = run.trigger.data.map(text)
            switch run.phase {
            case .answered(var a):
                a.text = text(a.text)
                run.phase = .answered(a)
            case .failed(let why, let date): run.phase = .failed(text(why), date)
            case .talking(let began, var ask?):
                ask.text = text(ask.text)
                ask.token = ask.token.map(name)
                ask.answers = ask.answers?.prefix(maxAnswers).map(name)
                run.phase = .talking(began: began, ask: ask)
            case .offered, .taken, .waiting, .running, .talking: break
            }
            return run
        }
        let places = news.places.map { place in
            var place = place
            (place.conversation, place.setup, place.cwd) = (place.conversation.map(name), name(place.setup), place.cwd.map(name))
            return place
        }
        return .init(runs: runs, places: places, count: news.count)
    }

    /// `corral` commands from its sessions: on the caller itself only.
    public static let commands: Set<String> = ["report"]

    /// Links from its terminals: on the web. Paths and other apps' links are about this Mac.
    public static func opens(_ url: URL) -> Bool { ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") }

    /// Why its connection ended, in Corral's words: what was printed may come from inside, and goes into terminals.
    static let unreachable = HostState.offline("The sandbox doesn't answer")

    // MARK: What Corral sends there

    private static let requests: Set<String> = [
        "list", "close", "foreground", "watch", "ls", "quit", "conversation", "transcripts", "read", "forget",
        "controlReply", "bot-home", AttachedFile.feature, RemoteIO.feature, "skills", "skill-put", "skill-set", "skill-remove",
    ]
    private static let botRequests: Set<String> = ["pull", "done", "set", "forget", "stop", "answer"]

    /// Nothing of iPhones (keys, addresses, chats for them) among it, and no files from there into the chats yet.
    static func mayGet(_ m: [String: Any]) -> Bool {
        let t = m["t"] as? String ?? ""
        return t == BotWire.feature ? botRequests.contains(m["op"] as? String ?? "") : requests.contains(t)
    }

    static let refused: [String: Any] = ["t": "error", "error": "A sandbox isn't asked for this."]

    // MARK: How much

    public static let maxName = 1000
    public static let maxText = 64_000
    static let maxRuns = 100, perRun = 500, maxAnswers = 20
    /// Copied conversations.
    public static let mirrorLimit: Int64 = 1 << 30

    /// Messages of its own, each counted as one more per 4 KB.
    static var messages: Allowance { Allowance(1000, perSecond: 200) }
    static func cost(_ bytes: Int) -> Double { 1 + Double(bytes) / 4096 }
    /// Notifications: twenty, then two a minute.
    public static var notes: Allowance { Allowance(20, perSecond: 1 / 30) }
    /// Bytes its bots write into the chats: 4 MB, then 8 MB a day.
    public static var words: Allowance { Allowance(4_000_000, perSecond: 8_000_000 / 86400) }

    public static func clip(_ s: String, _ most: Int) -> String { s.utf8.count <= most ? s : String(decoding: s.utf8.prefix(most), as: UTF8.self) + "…" }
}

/// So much at once, and so much a second after that.
public struct Allowance: Sendable {
    private let most: Double, perSecond: Double
    private var left: Double, at: TimeInterval?

    public init(_ most: Double, perSecond: Double) { (self.most, self.perSecond, left) = (most, perSecond, most) }

    public mutating func take(_ n: Double = 1, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        left = min(most, left + max(0, now - (at ?? now)) * perSecond)
        at = now
        guard left >= n else { return false }
        left -= n
        return true
    }
}
