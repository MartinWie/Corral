import Foundation

/// `corral bot` and `corral channel`: how they are typed and printed. The app's side is `BotControl`.
extension CorralCLI {
    static let botUsage = """
      corral bot list | show BOT           bots | one with its soul, memory and triggers
      corral bot create NAME [--soul TEXT | --soul-file FILE|-] [--agent A] [--model M] [--access full|ask]
                    [--host NAME] [--cwd DIR] [--soul-rule asked|own|never] [--picture NAME]
      corral bot edit BOT [same] [--name NEW] [--memory TEXT | --memory-file FILE|-]
                                           (--cwd none: its own folder, --model default, --host mac)
      corral bot delete BOT                its files are put aside
      corral bot say BOT TEXT|- [--wait [--timeout S]]   write in its chat (--wait: print the answer)
      corral bot read BOT [--last N]       its chat's last messages
      corral bot tell TEXT|-               for a bot: write to the user now, before its turn ends
      corral bot trigger list BOT
      corral bot trigger add BOT NAME PROMPT WHEN [--quiet] [--off] [--channel NAME]
      corral bot trigger edit BOT NAME [PROMPT] [WHEN] [--name NEW] [--quiet | --loud] [--on | --off] [--channel NAME|none]
      corral bot trigger remove BOT NAME
                                           WHEN: --every 30m|2h|1d, --at 09:00 [--days weekdays|mon-thu,sat],
                                           --file PATH, --command CMD [--every 15m], --call (corral trigger)
      corral channel list | show NAME | delete NAME
      corral channel create NAME --bots A,B [--lead BOT] [--cwd DIR]
      corral channel edit NAME [--name NEW] [--bots A,B] [--lead BOT|none] [--cwd DIR|none]
      corral channel say NAME TEXT|- [--wait [--timeout S]] | read NAME [--last N]
    """

    private static let whenOptions: Set<String> = ["every", "at", "days", "file", "command", "channel"]

    /// By action: an option that belongs to another one is a mistake to hear about.
    static func botOptions(_ command: String, _ args: [String]) -> (values: Set<String>, switches: Set<String>) {
        switch (command, args.first ?? "") {
        case (_, "say"): return (["timeout"], ["wait"])
        case (_, "read"): return (["last"], [])
        case ("bot", "create"), ("bot", "edit"):
            let all: Set<String> = ["agent", "model", "access", "host", "cwd", "soul", "soul-file", "soul-rule", "picture"]
            return (args[0] == "edit" ? all.union(["name", "memory", "memory-file"]) : all, [])
        case ("bot", "trigger"):
            switch args.dropFirst().first {
            case "add": return (whenOptions, ["call", "quiet", "off"])
            case "edit": return (whenOptions.union(["name"]), ["call", "quiet", "loud", "on", "off"])
            default: return ([], [])
            }
        case ("channel", "create"): return (["bots", "lead", "cwd"], [])
        case ("channel", "edit"): return (["name", "bots", "lead", "cwd"], [])
        default: return ([], [])
        }
    }

    /// What `corral bot` and `corral channel` ask the app for.
    static func botRequest(_ command: String, _ positional: [String], values: [String: String], flags: Set<String>, cwd: String,
                           stdin: () -> String, readFile: (String) -> String?, into request: inout [String: Any], call: inout Invocation) throws {
        guard var action = positional.first else { throw UsageError("corral \(command) list | show | create | edit | delete | say | read\(command == "bot" ? " | tell" : "") (see corral help)") }
        var rest = Array(positional.dropFirst())
        if command == "bot", action == "trigger" {
            guard let what = rest.first, ["list", "add", "edit", "remove"].contains(what) else { throw UsageError("corral bot trigger list | add | edit | remove BOT") }
            action = "trigger-\(what)"
            rest.removeFirst()
        }
        request["action"] = action
        func take(_ key: String, _ what: String) throws {
            guard let first = rest.first, !first.trimmingCharacters(in: .whitespaces).isEmpty else { throw UsageError("Which \(what)? See corral help") }
            request[key] = first
            rest.removeFirst()
        }
        func text(_ words: [String]) -> String {
            (words.count == 1 && words[0] == "-" ? stdin() : words.joined(separator: " ")).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        /// `~` stays: the bot may run on a server, whose home is another.
        func place(_ path: String) -> String { path == "~" || path.hasPrefix("~/") ? path : absolute(path, cwd: cwd) }
        func content(_ key: String) throws -> String? {
            guard let file = values["\(key)-file"] else { return values[key] }
            guard values[key] == nil else { throw UsageError("--\(key) or --\(key)-file, not both") }
            guard let text = file == "-" ? stdin() : readFile(absolute(file, cwd: cwd)) else { throw UsageError("Can't read \(file)") }
            return text
        }

        if action != "list", action != "tell" { try take("name", command) }
        for key in ["agent", "model", "access", "host", "picture", "lead", "channel"] { request[key] = values[key] }
        request["soulRule"] = values["soul-rule"]
        request["newName"] = values["name"]
        request["bots"] = values["bots"].map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        request["cwd"] = values["cwd"].map { $0 == "none" ? $0 : place($0) }
        request["soul"] = try content("soul")
        request["memory"] = try content("memory")

        switch action {
        case "list", "show", "delete", "create", "trigger-list": break
        case "edit": guard request.keys.contains(where: { !["cmd", "caller", "action", "name"].contains($0) }) else { throw UsageError("Nothing to change. See corral help") }
        case "say":
            let said = text(rest)
            guard !said.isEmpty else { throw UsageError("Nothing to say") }
            request["text"] = said
            rest = []
            call.thenWait = false
            if flags.contains("wait") {
                request["wait"] = true
                call.statusFromState = true
            }
            if let t = values["timeout"] {
                guard flags.contains("wait") else { throw UsageError("--timeout goes with --wait") }
                guard let seconds = Double(t), seconds > 0, seconds < 1e6 else { throw UsageError("--timeout takes seconds") }
                request["timeout"] = seconds
            }
        case "tell" where command == "bot":
            let said = text(rest)
            guard !said.isEmpty else { throw UsageError("Nothing to tell") }
            request["text"] = said
            rest = []
        case "read":
            if let n = values["last"] {
                guard let count = Int(n), count > 0 else { throw UsageError("--last takes a number") }
                request["last"] = count
            }
        case "trigger-add", "trigger-edit", "trigger-remove":
            try take("trigger", "trigger")
            guard action != "trigger-remove" else { break }
            let prompt = text(rest)
            rest = []
            guard !prompt.isEmpty || action == "trigger-edit" else { throw UsageError("Say what the bot should do: corral bot trigger add BOT NAME PROMPT WHEN") }
            if !prompt.isEmpty { request["prompt"] = prompt }
            if let when = try when(values, call: flags.contains("call"), path: place) {
                request["when"] = BotWire.object(when)
            } else if action == "trigger-add" {
                throw UsageError("Say when: --every 30m, --at 09:00, --file PATH, --command CMD or --call")
            }
            for (yes, no, key) in [("quiet", "loud", "quiet"), ("on", "off", "on")] {
                guard !flags.isSuperset(of: [yes, no]) else { throw UsageError("--\(yes) or --\(no), not both") }
                if flags.contains(yes) { request[key] = true } else if flags.contains(no) { request[key] = false }
            }
            if action == "trigger-edit", !request.keys.contains(where: { ["prompt", "when", "quiet", "on", "channel", "newName"].contains($0) }) {
                throw UsageError("Nothing to change. See corral help")
            }
        default: throw UsageError("Unknown: corral \(command) \(positional[0]). See corral help")
        }
        guard rest.isEmpty else { throw UsageError("Too much: \(rest.joined(separator: " ")). Names with spaces need quotes.") }
        // A change may ask the user first; an answer takes as long as it takes.
        if request["wait"] != nil { call.timeout = nil } else if !["list", "show", "read", "trigger-list"].contains(action) { call.timeout = asked }
    }

    /// When a trigger goes off, as its options say; nil: none of them given.
    static func when(_ values: [String: String], call: Bool, path: (String) -> String) throws -> BotTrigger.When? {
        let given = ["at", "file", "command"].filter { values[$0] != nil } + (call ? ["call"] : [])
        guard given.count <= 1, values["every"] == nil || given.isEmpty || given == ["command"] else { throw UsageError("One of --every, --at, --file, --command and --call") }
        guard values["days"] == nil || given == ["at"] else { throw UsageError("--days goes with --at") }
        let every = try values["every"].map { raw in
            guard let m = minutes(raw) else { throw UsageError("--every takes a time like 30m, 2h or 1d") }
            return m
        }
        switch given.first {
        case "call": return .call
        case "file": return .file(path(values["file"]!))
        case "command": return .output(command: values["command"]!, minutes: every ?? 15)
        case "at":
            let parts = values["at"]!.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
            guard parts.count == 2, let h = parts[0], let m = parts[1], (0..<24).contains(h), (0..<60).contains(m) else { throw UsageError("--at takes a time like 09:00") }
            guard let days = days(values["days"] ?? "daily") else { throw UsageError("--days takes daily, weekdays, weekends or days like mon-thu,sat") }
            return .daily(minute: h * 60 + m, days: days)
        default: return every.map { .every(minutes: $0) }
        }
    }

    /// "30m", "2h", "1d", "45" (minutes); at most a year.
    static func minutes(_ raw: String) -> Int? {
        let units: [Character: Int] = ["m": 1, "h": 60, "d": 1440]
        let unit = raw.last.flatMap { units[$0] }
        guard let n = Int(unit == nil ? raw : String(raw.dropLast())), n > 0, n <= 525_600 / (unit ?? 1) else { return nil }
        return n * (unit ?? 1)
    }

    /// `Calendar`'s weekdays, 1 is Sunday.
    static func days(_ raw: String) -> Set<Int>? {
        switch raw.lowercased() {
        case "daily": return Set(1...7)
        case "weekdays": return Set(2...6)
        case "weekends": return [1, 7]
        default: break
        }
        let names = ["sun", "mon", "tue", "wed", "thu", "fri", "sat"]
        var out: Set<Int> = []
        for part in raw.lowercased().split(separator: ",") {
            let ends = part.split(separator: "-", omittingEmptySubsequences: false).map { names.firstIndex(of: $0.trimmingCharacters(in: .whitespaces)) }
            guard ends.count <= 2, let from = ends.first ?? nil, let to = ends.last ?? nil else { return nil }
            // Over the weekend too: fri-mon.
            var day = from
            while true {
                out.insert(day + 1)
                if day == to { break }
                day = (day + 1) % 7
            }
        }
        return out.isEmpty ? nil : out
    }

    // MARK: Output

    /// "Scout  idle  claude  asks first  2 triggers  @box"
    static func botLine(_ b: [String: Any]) -> String {
        let n = b["triggers"] as? Int ?? (b["triggers"] as? [Any])?.count ?? 0
        var parts = [b["name"] as? String ?? "?", b["state"] as? String ?? "?", b["agent"] as? String ?? "?", b["access"] as? String == "full" ? "full access" : "asks first"]
        if n > 0 { parts.append(n == 1 ? "1 trigger" : "\(n) triggers") }
        if let host = b["host"] as? String { parts.append("@\(host)") }
        return parts.joined(separator: "  ")
    }

    static func triggerLine(_ t: [String: Any]) -> String {
        "\(t["name"] as? String ?? "?")\(t["on"] as? Bool == false ? " (off)" : "")  \(t["summary"] as? String ?? "")"
            + (t["channel"] as? String).map { "  in #\($0)" }.orEmpty + (t["quiet"] as? Bool == true ? "  quiet" : "") + "\n    \(t["prompt"] as? String ?? "")"
    }

    static func channelLine(_ c: [String: Any]) -> String {
        "#\(c["name"] as? String ?? "?")  \((c["bots"] as? [String] ?? []).joined(separator: ", "))" + (c["lead"] as? String).map { "  lead: \($0)" }.orEmpty
    }

    static func botRender(_ answer: [String: Any]) -> [String] {
        var out: [String] = []
        if let bots = answer["bots"] as? [[String: Any]] { out += bots.isEmpty ? ["No bots."] : bots.map(botLine) }
        if let channels = answer["channels"] as? [[String: Any]] { out += channels.isEmpty ? ["No channels."] : channels.map(channelLine) }
        if let c = answer["channel"] as? [String: Any] {
            out.append(channelLine(c))
            if let cwd = c["cwd"] as? String { out.append("cwd: \(cwd)") }
        }
        if let b = answer["bot"] as? [String: Any] {
            out.append(botLine(b))
            for key in ["model", "cwd", "session"] { if let v = b[key] as? String { out.append("\(key): \(v)") } }
            for (key, title) in [("soul", "soul"), ("memory", "memory")] { if let v = b[key] as? String { out.append("\(title):\n\(v)") } }
        }
        let triggers = answer["triggers"] as? [[String: Any]] ?? (answer["bot"] as? [String: Any])?["triggers"] as? [[String: Any]]
        if let triggers { out += triggers.isEmpty ? ["No triggers."] : ["triggers:"] + triggers.map(triggerLine) }
        for m in answer["messages"] as? [[String: Any]] ?? [] { out.append("[\(m["date"] as? String ?? "")] \(m["from"] as? String ?? "?"):\n\(m["text"] as? String ?? "")") }
        if (answer["messages"] as? [Any])?.isEmpty == true { out.append("No messages.") }
        return out
    }
}

private extension Optional where Wrapped == String {
    var orEmpty: String { self ?? "" }
}
