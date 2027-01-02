import CorralCore
import Foundation

/// `corral bot` and `corral channel`: bots, their triggers and chats for scripts and agents. Reading is free. What a
/// bot without permission prompts is made to do, and commands of triggers, follow `AppSettings.unrestrictedSpawn`;
/// changing what the calling session didn't make asks the user, and a bot's own session always does.
struct BotControl {
    let manager: SessionManager
    let request: [String: Any]
    let caller: UUID?
    /// A session asks that isn't open here.
    let stranger: Bool
    /// Asked on that server: its bots only.
    let origin: RemoteHost?
    let reply: ([String: Any]) -> Void

    private struct Refusal: Error { let why: String }
    private final class Ticket {
        var gone = false
        var cancel: (() -> Void)?
    }

    static let gatedOff = "Bots that work without permission prompts, and commands of triggers, are off for corral. "
        + "A bot with --access ask is allowed. " + SessionManager.gateHint
    static let maxSoul = 32_000, lastMessages = 20, maxMessages = 200, maxTriggers = 50

    private var bots: BotManager { manager.bots }
    private var settings: AppSettings { manager.workspace.settings }
    private func string(_ key: String) -> String? { request[key] as? String }
    private func refuse(_ why: String) -> Refusal { Refusal(why: why) }

    /// Answers through `reply`. Returns what to run when the client leaves before that.
    func run() -> (() -> Void)? {
        do {
            return try string("cmd") == "channel" ? channelCommand() : botCommand()
        } catch {
            fail(error)
            return nil
        }
    }

    private func fail(_ error: Error) { reply(["ok": false, "error": (error as? Refusal)?.why ?? "Couldn't save: \(error.localizedDescription)"]) }

    private func answer(_ fields: [String: Any]) -> (() -> Void)? {
        reply(fields.merging(["ok": true]) { a, _ in a })
        return nil
    }

    // MARK: Who may

    /// A bot's session could wake itself or give itself more than it has: never by itself.
    private var isBot: Bool { stranger || caller.map(manager.isBots) ?? false }

    /// The calling session, or one it started, made it.
    private func made(_ maker: UUID?) -> Bool {
        guard let caller, let maker, !isBot else { return false }
        return maker == caller || manager.descends(maker, from: caller)
    }

    /// May change it without the user's yes: a script, the session that made it, or any if the user lets them steer all.
    private func owns(_ maker: UUID?) -> Bool { !isBot && (caller == nil || settings.controlAll || made(maker)) }

    /// Runs commands without asking anyone.
    private func isFree(_ bot: Bot) -> Bool { bots.access(bot) == .full }

    /// `gated`: what the setting decides on; `confirm`: what only the user does. `apply` runs once allowed, and checks
    /// again what may have changed meanwhile.
    private func allowed(gated: [String], confirm: [String], _ apply: @escaping (@escaping (@escaping () -> Void) -> Void) throws -> [String: Any]?) throws -> (() -> Void)? {
        if settings.unrestrictedSpawn == .off, !gated.isEmpty { throw refuse(Self.gatedOff) }
        let asks = !confirm.isEmpty || settings.unrestrictedSpawn == .ask && !gated.isEmpty
        if asks, manager.control.spawnAsking { throw refuse("Another request is waiting for an answer in Corral.") }
        let ticket = Ticket()
        manager.authorizeSpawn(gated, always: confirm, caller: caller, host: origin) { yes in
            guard !ticket.gone else { return }
            guard yes, manager.workspace.settings.control else { return reply(["ok": false, "error": "Not allowed in Corral."]) }
            do {
                guard let out = try apply({ ticket.cancel = $0 }) else { return }
                reply(out.merging(["ok": true]) { a, _ in a })
            } catch { fail(error) }
        }
        return {
            ticket.gone = true
            ticket.cancel?()
        }
    }

    private func shown(_ s: String, limit: Int = 60) -> String { SessionManager.shown(s, limit: limit) }

    // MARK: Lookups

    private var visible: [Bot] { origin.map { o in bots.bots.filter { $0.host == o.id } } ?? bots.bots }

    private func bot(_ raw: String?) throws -> Bot {
        let raw = Bot.cleanName(raw ?? ""), all = visible
        if let named = all.first(where: { $0.name.caseInsensitiveCompare(raw) == .orderedSame }) { return named }
        let byId = raw.count < 4 ? [] : all.filter { $0.id.uuidString.lowercased().hasPrefix(raw.lowercased()) }
        guard byId.count == 1 else {
            throw refuse("No bot is named “\(raw)”\(origin == nil ? "" : " on this server")." + (all.isEmpty ? "" : " There are: \(all.map(\.name).joined(separator: ", "))."))
        }
        return byId[0]
    }

    private func channel(_ raw: String?) throws -> BotChannel {
        let raw = (raw ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard let c = bots.channels.first(where: { $0.name.caseInsensitiveCompare(raw) == .orderedSame }) else {
            throw refuse("No channel is named “\(raw)”." + (bots.channels.isEmpty ? "" : " There are: \(bots.channels.map(\.name).joined(separator: ", "))."))
        }
        return c
    }

    private func trigger(_ raw: String?, of bot: Bot) throws -> BotTrigger {
        let raw = Bot.cleanName(raw ?? ""), all = bots.triggers(of: bot.id)
        let named = all.filter { $0.name.caseInsensitiveCompare(raw) == .orderedSame }
        guard named.count < 2 else { throw refuse("\(bot.name) has \(named.count) triggers named “\(raw)”: rename one in its settings.") }
        guard let t = named.first else {
            throw refuse("\(bot.name) has no trigger “\(raw)”." + (all.isEmpty ? "" : " It has: \(all.map(\.name).joined(separator: ", "))."))
        }
        return t
    }

    // MARK: What is told

    private func wire(_ bot: Bot) -> [String: Any] {
        let state = switch bots.activity(bot.id) { case .idle: "idle"; case .working: "working"; case .background: "background"; case .needsInput: "needs_input" }
        var out: [String: Any] = ["name": bot.name, "id": bot.id.uuidString.lowercased(), "agent": bot.connection?.kind.rawValue ?? bot.agent.rawValue, "state": state,
                                  "access": bots.access(bot).rawValue, "triggers": bots.triggers(of: bot.id).count, "unread": bots.unread(bot.id)]
        if !bot.model.isEmpty { out["model"] = bot.model }
        if let dir = bot.directory { out["cwd"] = dir }
        if let host = bot.host { out["host"] = manager.serverName(host) }
        if let session = bots.seats(BotPlace(room: bot.id)).first?.session { out["session"] = session.uuidString.lowercased() }
        return out
    }

    private func wire(_ t: BotTrigger) -> [String: Any] {
        var out: [String: Any] = ["name": t.name, "prompt": t.prompt, "summary": t.summary(), "on": t.on, "quiet": t.quiet]
        out["when"] = BotWire.object(t.when)
        if let c = t.channel.flatMap(bots.channel) { out["channel"] = c.name }
        return out
    }

    private func wire(_ c: BotChannel) -> [String: Any] {
        var out: [String: Any] = ["name": c.name, "id": c.id.uuidString.lowercased(), "bots": bots.members(c).map(\.name), "unread": bots.unread(c.id)]
        if let lead = bots.bot(c.lead) { out["lead"] = lead.name }
        if let dir = c.directory { out["cwd"] = dir }
        return out
    }

    private func wire(_ m: BotMessage) -> [String: Any] {
        var out: [String: Any] = ["from": m.trigger?.name ?? m.from ?? m.author?.name ?? (m.bot == nil ? m.notice == true ? "Corral" : "You" : bots.bot(m.bot)?.name ?? m.name ?? "Bot"),
                                  "text": m.text, "date": ISO8601DateFormatter().string(from: m.date)]
        if m.notice == true { out["notice"] = true }
        if m.trigger != nil { out["trigger"] = true }
        return out
    }

    private func read(_ room: UUID) -> (() -> Void)? {
        let count = min(max(1, request["last"] as? Int ?? Self.lastMessages), Self.maxMessages)
        return answer(["messages": bots.shownMessages(BotPlace(room: room)).suffix(count).map(wire)])
    }

    // MARK: Bots

    private func botCommand() throws -> (() -> Void)? {
        switch string("action") {
        case "list": return answer(["bots": visible.map(wire)])
        case "show":
            let b = try bot(string("name"))
            var out = wire(b)
            out["soul"] = bots.store.read("SOUL.md", of: b)
            out["memory"] = bots.store.read("MEMORY.md", of: b)
            out["soulRule"] = (b.soulRule ?? .asked).rawValue
            out["triggers"] = bots.triggers(of: b.id).map(wire)
            return answer(["bot": out])
        case "read": return read(try bot(string("name")).id)
        case "say":
            let b = try bot(string("name"))
            return try say(in: BotPlace(room: b.id), to: "the bot “\(shown(b.name))”", free: isFree(b) && !made(b.madeBy))
        case "tell": return try tell()
        case "create", "edit": return try change()
        case "delete":
            let b = try bot(string("name"))
            return try allowed(gated: [], confirm: owns(b.madeBy) ? [] : ["delete the bot “\(shown(b.name))” (its files are put aside)"]) { _ in
                bots.delete(bot: try bot(b.id.uuidString).id)
                return ["note": "Deleted. Its files are in bots/removed."]
            }
        case "trigger-list": return answer(["triggers": bots.triggers(of: try bot(string("name")).id).map(wire)])
        case "trigger-add", "trigger-edit": return try changeTrigger()
        case "trigger-remove":
            let b = try bot(string("name")), t = try trigger(string("trigger"), of: b)
            return try allowed(gated: [], confirm: owns(b.madeBy) ? [] : ["remove the trigger “\(shown(t.name))” of the bot “\(shown(b.name))”"]) { _ in
                bots.save(triggers: bots.triggers(of: b.id).filter { $0.id != t.id }, of: b.id)
                return ["note": "Removed."]
            }
        default: throw refuse("Unknown: corral bot \(string("action") ?? "")")
        }
    }

    /// The bot as asked for, checked. Run again after the user's yes: it may take a while.
    private func wanted(_ id: UUID?) throws -> (bot: Bot, soul: String?, memory: String?) {
        let old = try id.map { try bot($0.uuidString) }
        var b = old ?? Bot(name: "", host: origin?.id)
        if let name = old == nil ? string("name") : string("newName") {
            b.name = Bot.cleanName(name)
            guard !b.name.isEmpty else { throw refuse("Give the bot a name.") }
        }
        if let c = b.connection, let what = ["host", "agent", "model", "access", "soulRule", "cwd", "soul", "memory"].first(where: { request[$0] != nil }) {
            throw refuse("\(b.name) is a \(c.kind.displayName) with settings of its own: \(what) is changed there, or in its settings in Corral.")
        }
        guard !bots.nameTaken(b.name, except: b.id) else { throw refuse("“\(b.name)” is taken. Mentions need different names.") }
        if let raw = string("host") {
            if let origin {
                guard SessionManager.names(origin, raw) else { throw refuse("From a server, bots run on that server.") }
            } else if ["mac", "this mac"].contains(raw.lowercased()) {
                b.host = nil
            } else {
                switch manager.resolveHost(raw) {
                case .success(let h): b.host = h.id
                case .failure(let error): throw refuse(error.message)
                }
            }
        }
        if let raw = string("agent") {
            guard let agent = AgentKind(rawValue: raw), agent != .shell else { throw refuse("Unknown agent. Use claude, opencode, pi or codex.") }
            // Another agent has other models.
            if agent != b.agent, string("model") == nil { b.model = "" }
            b.agent = agent
        }
        let machine = b.host.map(manager.serverName) ?? "this Mac"
        if old == nil || b.agent != old?.agent || b.host != old?.host {
            guard bots.agents(on: b.host).contains(b.agent) else { throw refuse("\(b.agent.displayName) isn't installed on \(machine).") }
        }
        if let raw = string("model") { b.model = raw == "default" ? "" : settings.model(for: b.agent, named: raw) ?? "" }
        if let raw = string("access") {
            guard let access = BotAccess(rawValue: raw) else { throw refuse("--access takes full or ask") }
            guard access == .full || Bot.asks(b.agent) else { throw refuse("\(b.agent.displayName) has no permission prompts: it always works without asking.") }
            b.access = access
        } else if old == nil {
            // Written down: a changed default mustn't give more to what an agent made.
            b.access = settings.botAccess
        }
        if let raw = string("soulRule") {
            guard let rule = SoulRule(rawValue: raw) else { throw refuse("--soul-rule takes asked, own or never") }
            b.soulRule = rule == .asked ? nil : rule
        }
        if old?.host != b.host, string("cwd") == nil { b.directory = nil }
        if let raw = string("cwd") { b.directory = raw == "none" ? nil : try folder(raw, on: b.host) }
        if let raw = string("picture") {
            let shipped = MainActor.assumeIsolated { BotPictures.shipped }
            guard shipped.contains("art:\(raw)") else {
                throw refuse("No picture “\(raw)”. There are: \(shipped.map { String($0.dropFirst(4)) }.joined(separator: ", ")).")
            }
            b.picture = "art:\(raw)"
        } else if old == nil {
            let all = bots.bots, new = b
            b.picture = MainActor.assumeIsolated { BotPictures.free(all) ?? BotPictures.picture(new) }
        }
        let soul = string("soul")?.trimmingCharacters(in: .whitespacesAndNewlines), memory = string("memory")
        guard max(soul?.count ?? 0, memory?.count ?? 0) <= Self.maxSoul else { throw refuse("That is too long: at most \(Self.maxSoul) characters.") }
        return (b, soul.map { $0.isEmpty ? Bot.plainSoul(b.name) : $0 } ?? (old == nil ? Bot.plainSoul(b.name) : nil), memory)
    }

    /// Here it has to exist; on a server its start says so.
    private func folder(_ raw: String, on host: UUID?) throws -> String {
        guard host == nil else {
            guard raw.hasPrefix("/") || raw == "~" || raw.hasPrefix("~/") else { throw refuse("--cwd is a path on that server: /srv/app or ~/app") }
            return raw
        }
        let path = TerminalEnvironment.resolve(raw, home: NSHomeDirectory())
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { throw refuse("No such directory: \(path)") }
        return path
    }

    private func change() throws -> (() -> Void)? {
        let old = string("action") == "edit" ? try bot(string("name")) : nil
        let new = try wanted(old?.id), name = shown(new.bot.name), moves = old.map { $0.host != new.bot.host } ?? false
        let commands = bots.triggers(of: new.bot.id).map(\.when)
        var gated: [String] = [], confirm: [String] = []
        if isFree(new.bot) {
            if old.map(isFree) != true {
                gated.append(old == nil ? "make the bot “\(name)”, which runs commands and edits files without asking, and tell it what to do"
                    : "let the bot “\(name)” run commands and edit files without asking")
            } else if let old, !made(old.madeBy) {
                gated.append("change the bot “\(name)”, which runs commands and edits files without asking")
            } else if moves {
                gated.append("run the bot “\(name)”, which runs commands and edits files without asking, on another machine")
            }
        }
        if moves {
            for case .output(let command, _) in bots.triggers(of: new.bot.id).filter(\.on).map(\.when) {
                gated.append("run this command of the bot “\(name)” again and again on \(machine(new.bot)):\n\(shown(command, limit: 1_000))")
            }
        }
        if let old, let ask = manager.leavingSandbox(old, to: new.bot.host) {
            confirm.append("move the bot “\(shown(old.name))” out of the sandbox “\(machine(old))”. \(ask.text)")
        }
        if isBot || old.map({ !owns($0.madeBy) }) == true { confirm.append(old == nil ? "make the bot “\(name)”" : "change the bot “\(shown(old!.name))”") }
        if !gated.isEmpty || !confirm.isEmpty { describe(new, old, into: &confirm, or: &gated) }
        return try allowed(gated: gated, confirm: confirm) { _ in
            var (b, soul, memory) = try wanted(old?.id)
            // The one that was asked about.
            guard same(b, new.bot), bots.triggers(of: b.id).map(\.when) == commands else { throw refuse("Its settings changed meanwhile. Try again.") }
            if old == nil { b.madeBy = caller }
            try bots.save(b, soul: soul, memory: memory)
            return ["bot": wire(try bot(b.id.uuidString)), "note": old == nil ? "Made." : "Saved."]
        }
    }

    /// Nothing of it changed while the user was asked, but what Corral keeps for itself.
    private func same(_ a: Bot, _ b: Bot) -> Bool {
        func plain(_ b: Bot) -> Bot {
            var b = b
            (b.unsent, b.memoryEdited, b.picture, b.madeBy) = (nil, nil, nil, nil)
            if string("action") == "create" { b.id = caller ?? BotControl.nobody }
            return b
        }
        return isFree(a) == isFree(b) && plain(a) == plain(b)
    }

    private static let nobody = UUID()
    private func machine(_ bot: Bot) -> String { shown(bot.host.map(manager.serverName) ?? "this Mac") }

    /// What the user is asked about in full: the words it will follow, and where.
    private func describe(_ new: (bot: Bot, soul: String?, memory: String?), _ old: Bot?, into confirm: inout [String], or gated: inout [String]) {
        var details: [String] = []
        if old == nil || old?.host != new.bot.host { details.append("Runs on: \(machine(new.bot))") }
        if old == nil || old?.agent != new.bot.agent { details.append("Agent: \(new.bot.agent.displayName)") }
        if old.map({ bots.access($0) != bots.access(new.bot) }) ?? true { details.append("Access: \(bots.access(new.bot) == .full ? "commands and edits without asking" : "asks first")") }
        if let old, old.name != new.bot.name { details.append("New name: \(shown(new.bot.name))") }
        if new.bot.directory != old?.directory { details.append("Works in: \(shown(new.bot.directory ?? "its own folder", limit: 200))") }
        if let old, old.soulRule != new.bot.soulRule { details.append("May change its soul: \((new.bot.soulRule ?? .asked).rawValue)") }
        if let soul = new.soul { details.append("Soul:\n\(shown(soul, limit: 1_000))") }
        if let memory = new.memory { details.append("Memory:\n\(shown(memory, limit: 1_000))") }
        guard !details.isEmpty else { return }
        if confirm.isEmpty { gated[gated.count - 1] += "\n" + details.joined(separator: "\n") } else { confirm[confirm.count - 1] += "\n" + details.joined(separator: "\n") }
    }

    // MARK: Triggers

    private func wantedTrigger(_ b: Bot, _ id: UUID?) throws -> BotTrigger {
        let all = bots.triggers(of: b.id)
        var t = BotTrigger(bot: b.id, name: Bot.cleanName(string("trigger") ?? ""))
        if let id {
            guard let old = all.first(where: { $0.id == id }) else { throw refuse("That trigger is gone.") }
            t = old
        }
        if let name = string("newName") { t.name = Bot.cleanName(name) }
        guard !t.name.isEmpty else { throw refuse("Give the trigger a name.") }
        guard !all.contains(where: { $0.id != t.id && $0.name.caseInsensitiveCompare(t.name) == .orderedSame }) else { throw refuse("\(b.name) already has a trigger “\(t.name)”.") }
        guard id != nil || all.count < Self.maxTriggers else { throw refuse("\(b.name) has \(all.count) triggers: remove one first.") }
        if let prompt = string("prompt") { t.prompt = prompt }
        guard t.prompt.count <= BotTalk.maxMessage else { throw refuse("The prompt is too long: at most \(BotTalk.maxMessage) characters.") }
        if let raw = request["when"] {
            guard let when = BotWire.value(BotTrigger.When.self, raw) else { throw refuse("Say when: --every, --at, --file, --command or --call.") }
            t.when = when
        }
        if let quiet = request["quiet"] as? Bool { t.quiet = quiet }
        if let on = request["on"] as? Bool { t.on = on }
        if let raw = string("channel") {
            guard origin == nil else { throw refuse("Channels are on the Mac: leave out --channel.") }
            if raw == "none" { t.channel = nil } else {
                let c = try channel(raw)
                guard c.members.contains(b.id) else { throw refuse("\(b.name) isn't in #\(c.name).") }
                t.channel = c.id
            }
        }
        if let why = t.problem { throw refuse(why) }
        return t
    }

    private func changeTrigger() throws -> (() -> Void)? {
        let b = try bot(string("name")), old = string("action") == "trigger-edit" ? try trigger(string("trigger"), of: b) : nil
        let new = try wantedTrigger(b, old?.id)
        // Those of a connected bot go off on the Mac: its files and commands aren't a server's to use.
        let place = b.connection == nil ? machine(b) : "this Mac"
        if origin != nil, b.connection != nil {
            switch new.when {
            case .output, .file: throw refuse("\(b.name)'s triggers run on the user's Mac: from a server only --every, --at and --call.")
            default: break
            }
        }
        let what = "“\(shown(new.name))”: \(shown(new.summary(), limit: 200))\nPrompt:\n\(shown(new.prompt, limit: 1_000))"
        var gated: [String] = [], confirm: [String] = [], full = what
        if case .output(let command, _) = new.when { full += "\nCommand:\n\(shown(command, limit: 1_000))" }
        // Off, or only quieter: it does nothing it didn't do before.
        let wakes = new.on && (old.map { !$0.on || $0.when != new.when || $0.prompt != new.prompt || $0.channel != new.channel } ?? true)
        if wakes || old?.prompt != new.prompt || old?.when != new.when {
            if case .output(let command, _) = new.when, old?.on != true || old?.when != new.when {
                gated.append("run this command again and again on \(place):\n\(shown(command, limit: 1_000))")
            }
            if isFree(b), !made(b.madeBy) { gated.append("wake the bot “\(shown(b.name))”, which runs commands and edits files without asking, by the trigger \(what)") }
        }
        if !owns(b.madeBy) { confirm.append("\(old == nil ? "add a trigger to" : "change a trigger of") the bot “\(shown(b.name))”, \(full)") }
        return try allowed(gated: gated, confirm: confirm) { _ in
            let now = try bot(b.id.uuidString), t = try wantedTrigger(now, old?.id)
            guard same(now, b), t.when == new.when, t.prompt == new.prompt, t.channel == new.channel, t.on == new.on else { throw refuse("Its settings changed meanwhile. Try again.") }
            var all = bots.triggers(of: b.id)
            if let i = all.firstIndex(where: { $0.id == t.id }) { all[i] = t } else { all.append(t) }
            bots.save(triggers: all, of: b.id)
            return ["triggers": [wire(t)], "note": old == nil ? "Added." : "Saved."]
        }
    }

    // MARK: Channels

    private func wantedChannel(_ id: UUID?) throws -> BotChannel {
        var c = BotChannel(name: "", members: [])
        if let id {
            guard let old = bots.channel(id) else { throw refuse("That channel is gone.") }
            c = old
        }
        if let name = id == nil ? string("name") : string("newName") {
            c.name = BotChannel.cleanName(name)
            guard !c.name.isEmpty else { throw refuse("Give the channel a name.") }
        }
        guard !bots.channels.contains(where: { $0.id != c.id && $0.name.caseInsensitiveCompare(c.name) == .orderedSame }) else { throw refuse("There is a channel #\(c.name) already.") }
        if let names = request["bots"] as? [String] { c.members = try names.map { try bot($0).id }.reduce(into: []) { if !$0.contains($1) { $0.append($1) } } }
        guard !c.members.isEmpty else { throw refuse("Which bots are in it? --bots A,B") }
        if let raw = string("lead") { c.lead = raw == "none" ? nil : try bot(raw).id }
        if let lead = c.lead, !c.members.contains(lead) {
            guard string("lead") == nil else { throw refuse("The lead has to be one of its bots.") }
            c.lead = nil
        }
        if let raw = string("cwd") { c.directory = raw == "none" ? nil : try folder(raw, on: nil) }
        return c
    }

    private func channelCommand() throws -> (() -> Void)? {
        switch string("action") {
        case "list": return answer(["channels": bots.channels.map(wire)])
        case "show": return answer(["channel": wire(try channel(string("name")))])
        case "read": return read(try channel(string("name")).id)
        case "say":
            let c = try channel(string("name"))
            return try say(in: BotPlace(room: c.id), to: "the channel #\(shown(c.name))", free: bots.members(c).contains { isFree($0) && !made($0.madeBy) })
        case "create", "edit":
            let old = string("action") == "edit" ? try channel(string("name")) : nil, new = try wantedChannel(old?.id)
            let about = "#\(shown(new.name)) with \(shown(bots.members(new).map(\.name).joined(separator: ", "), limit: 200))"
                + (new.directory.map { ", working in \(shown($0, limit: 200))" } ?? "")
            // They would work there from now on.
            let moved = new.directory != nil && bots.members(new).contains { isFree($0) && !made($0.madeBy) && (new.directory != old?.directory || old?.members.contains($0.id) != true) }
            return try allowed(gated: moved ? ["let bots that run commands and edit files without asking work in \(shown(new.directory!, limit: 200))"] : [],
                               confirm: !isBot && (old.map { owns($0.madeBy) } ?? true) ? [] : ["\(old == nil ? "make the channel" : "change a channel to") \(about)"]) { _ in
                var c = try wantedChannel(old?.id)
                guard (c.name, c.directory, c.lead) == (new.name, new.directory, new.lead), c.members == new.members else { throw refuse("It changed meanwhile. Try again.") }
                if old == nil { c.madeBy = caller }
                bots.save(c)
                return ["channel": wire(c), "note": old == nil ? "Made." : "Saved."]
            }
        case "delete":
            let c = try channel(string("name"))
            return try allowed(gated: [], confirm: owns(c.madeBy) ? [] : ["delete the channel #\(shown(c.name)) (its messages are put aside)"]) { _ in
                bots.delete(channel: c.id)
                return ["note": "Deleted."]
            }
        default: throw refuse("Unknown: corral channel \(string("action") ?? "")")
        }
    }

    // MARK: Talking

    /// A bot writes to the user by itself.
    private func tell() throws -> (() -> Void)? {
        guard let seat = caller.flatMap(bots.seat(session:)) else { throw refuse("Only a bot can use it, from its own session.") }
        guard settings.botsTell else { throw refuse("Bots may not write first here (Settings › Bots). Put it in your final message.") }
        let text = (string("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw refuse("Nothing to tell.") }
        guard text.count <= BotTalk.maxMessage else { throw refuse("That is too long: at most \(BotTalk.maxMessage) characters.") }
        guard bots.tell(text, from: seat.bot, in: seat.place) else { throw refuse(BotTells.tooMany) }
        return answer(["note": "Told."])
    }

    private func say(in place: BotPlace, to whom: String, free: Bool) throws -> (() -> Void)? {
        guard !isBot else { throw refuse(stranger ? "The session this runs in isn't open in Corral." : "Bots can't write to each other this way. In a channel, mention the other bot with @.") }
        let text = string("text") ?? ""
        guard !text.isEmpty else { throw refuse("Nothing to say.") }
        guard text.count <= BotTalk.maxMessage else { throw refuse("That is too long: at most \(BotTalk.maxMessage) characters.") }
        let from = caller.flatMap { manager.workspace.sessions[$0]?.displayTitle } ?? "Script"
        return try allowed(gated: free ? ["tell \(whom), which works without permission prompts:\n\(shown(text, limit: 1_000))"] : [], confirm: []) { onLeave in
            guard bots.bot(place.room) != nil || bots.channel(place.room) != nil, let id = bots.post(text, in: place, from: from) else { throw refuse("That chat is gone.") }
            guard request["wait"] as? Bool == true else { return ["note": "Sent."] }
            var timer: DispatchWorkItem?
            let cancel = bots.waitForAnswer(to: id, in: place, ended: {
                timer?.cancel()
                reply(["ok": false, "error": SessionManager.controlOff])
            }) { answers in
                timer?.cancel()
                reply(["ok": true, "state": "done", "failed": answers.isEmpty || answers.contains { $0.notice == true }, "messages": answers.map(wire)])
            }
            if let seconds = request["timeout"] as? Double {
                let work = DispatchWorkItem {
                    cancel()
                    reply(["ok": true, "timeout": true])
                }
                timer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
            }
            onLeave {
                timer?.cancel()
                cancel()
            }
            return nil
        }
    }
}
