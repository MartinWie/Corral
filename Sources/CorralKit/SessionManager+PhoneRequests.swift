import CorralCore
import Foundation

/// A phone's requests for Corral on this Mac, relayed by the server it's connected to (`app` there,
/// `phone` here): what only the app knows or should do, so the sidebar, search and Closed stay one.
/// Approve-only phones may only search. What a saved server relays acts on that server only: anything
/// running there can send it, not just a phone.
extension SessionManager {
    /// Results per search, the Mac's panel and the phone alike.
    static let searchLimit = 80

    /// `host`: the server that relayed it (nil: this Mac's own). Answers once, on the main queue.
    func phoneRequest(_ request: [String: Any], from host: UUID?, phone: UUID? = nil, restricted: Bool, chats: Bool = false, answer: @escaping ([String: Any]) -> Void) {
        func fail(_ message: String) { answer(["ok": false, "error": message]) }
        let cmd = request["cmd"] as? String ?? ""
        // Whoever only chats: by this Mac's list, and by how their connection was let in. Either is enough to hold them to it.
        let record = host == nil ? workspace.settings.phones.first { $0.id == phone } : nil
        // Removed, paired again or over: what it still has open counts for nothing.
        if host == nil, phone != nil, record.map({ $0.expires.map { $0 <= Date() } ?? false }) ?? true {
            return fail("This iPhone’s access has ended.")
        }
        let viewer = PhoneViewer(author: author(phone), rooms: record?.rooms)
        if chats || viewer.rooms != nil {
            guard viewer.rooms != nil, cmd == PushOrder.feature || cmd == "bots" || cmd.hasPrefix("bot-") else {
                return fail("This iPhone may only use the chats shared with it.")
            }
        }
        if cmd == PushOrder.feature { return answer(phonePush(request, phone: phone, from: host)) }
        guard !restricted || cmd == "search" || viewer.rooms != nil else { return fail("This phone may only watch sessions and answer their prompts.") }
        if cmd == "bot-file" { return phoneFile(request, from: host, viewer, answer: answer) }
        if let reply = phoneBots(request, from: host, viewer) { return answer(reply) }
        // The machine it names, else the one it asked through.
        let machine: UUID?
        switch request["machine"] as? String {
        case nil: machine = host
        case PairingInfo.Machine.thisMac?: machine = nil
        case let named?:
            guard let id = UUID(uuidString: named) else { return fail("Corral doesn't know that machine.") }
            machine = id
        }
        if let host, machine != host { return fail("Ask through that machine’s own connection.") }
        if let machine, !workspace.settings.hosts.contains(where: { $0.id == machine }) { return fail("That server was removed from Corral.") }
        switch cmd {
        case "places":
            answer(["ok": true, "agents": phoneAgents(on: machine).map(\.rawValue), "dirs": recentDirectories(limit: 20, host: machine)])
        case "new":
            guard let agent = (request["agent"] as? String).flatMap(AgentKind.init(rawValue:)), phoneAgents(on: machine).contains(agent) else {
                return fail("That agent isn't available there.")
            }
            guard machine != nil || usesServer else { return fail("Background sessions are off on the Mac, so a phone can't see new ones.") }
            let cwd = (request["cwd"] as? String).flatMap { $0.isEmpty ? nil : phonePath($0, on: machine) }
            let id = newSession(agent: agent, cwd: cwd, select: false, host: .some(machine))
            answer(["ok": true, "session": id.uuidString])
        case "close":
            guard let id = (request["session"] as? String).flatMap(UUID.init(uuidString:)), let r = workspace.sessions[id],
                  r.closedAt == nil, r.host == machine else { return fail("That session isn't open anymore.") }
            close(id, undoable: true)
            answer(["ok": true])
        case "search":
            let scope = request["scope"] as? String ?? "all"
            index.search(request["query"] as? String ?? "", limit: Self.searchLimit, context: searchContext()) { [weak self] hits in
                guard let self else { return }
                let results = self.phoneResults(hits, scope: scope)
                answer(["ok": true, "results": host.map { h in results.filter { $0["machine"] as? String == h.uuidString } } ?? results])
            }
        case "open":
            guard let key = request["key"] as? String else { return fail("Nothing to open.") }
            index.lookup(key: key) { [weak self] hit in
                guard let self else { return }
                guard let hit else { return fail("That conversation isn't in Search anymore.") }
                self.phoneOpen(hit, from: host, answer: answer)
            }
        default:
            fail("Corral on the Mac doesn't know “\(cmd)”. Update it.")
        }
    }

    /// A typed folder there: `~` is that machine's home.
    func phonePath(_ path: String, on host: UUID?) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        // A server's while connected (nil otherwise), else this Mac's.
        let home = host.map { hosts.state($0).info?.home } ?? (ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory())
        guard let home, !home.isEmpty else { return path }
        return home + path.dropFirst()
    }

    /// Agents a phone may start there: installed here, or reported by the server.
    func phoneAgents(on host: UUID?) -> [AgentKind] {
        let agents = AgentKind.allCases.filter { $0 != .shell }
        guard let host else { return agents.filter(installedAgents.contains) + [.shell] }
        guard case .connected(let info) = hosts.state(host) else { return [] }
        return agents.filter { info.has($0) } + [.shell]
    }

    /// Hits as the phone lists them, in `scope` (open, closed, all): the Mac panel's order and titles.
    func phoneResults(_ hits: [SearchHit], scope: String) -> [[String: Any]] {
        var byAgent: [String: SessionRecord]?
        var out: [[String: Any]] = []
        for hit in hits {
            let (place, record) = searchPlace(hit, byAgent: &byAgent)
            switch scope {
            case "open": guard place == .open else { continue }
            case "closed": guard place != .open else { continue }
            default: break
            }
            let host = record?.host ?? hit.origin
            var e: [String: Any] = ["key": hit.key, "agent": hit.agent.rawValue, "title": hit.title,
                                    "place": place == .open ? "open" : place == .closed ? "closed" : "outside",
                                    "machine": host?.uuidString ?? PairingInfo.Machine.thisMac]
            if let host { e["server"] = serverName(host) }
            if let r = record { e["session"] = r.id.uuidString }
            if let d = hit.updated { e["updated"] = d.timeIntervalSince1970 }
            if let s = hit.snippets.first { e["snippet"] = s.text }
            if !hit.cwd.isEmpty { e["cwd"] = hit.cwd }
            out.append(e)
        }
        return out
    }

    /// As the Mac's search opens a hit, without taking the Mac's screen: the session to show and where.
    func phoneOpen(_ hit: SearchHit, from relay: UUID? = nil, answer: @escaping ([String: Any]) -> Void) {
        func fail(_ message: String) { answer(["ok": false, "error": message]) }
        var byAgent: [String: SessionRecord]?
        let (place, record) = searchPlace(hit, byAgent: &byAgent)
        let target = record.map(\.host) ?? hit.origin
        if let relay, target != relay { return fail("Ask through that machine’s own connection.") }
        if let target, !workspace.settings.hosts.contains(where: { $0.id == target }) {
            return fail("Its server was removed from Corral. Continue it on the Mac.")
        }
        // A session on this Mac shows on the phone only when the background server runs it.
        if target == nil {
            if place == .open, record?.serverHosted != true {
                return fail("It runs in Corral’s window on the Mac, not in the background, so this iPhone can’t show it.")
            }
            if place != .open, !usesServer { return fail("Background sessions are off on the Mac, so this iPhone couldn’t show it.") }
        }
        let id: UUID
        switch (place, record) {
        case (.open, let r?): id = r.id
        case (.closed, let r?):
            reopen(r.id, select: false)
            id = r.id
        default:
            guard hit.corralSessionId == nil else { return answer(["ok": false, "error": "Nothing to resume for that one."]) }
            id = resume(hit, select: false)
        }
        let host = workspace.sessions[id]?.host
        answer(["ok": true, "session": id.uuidString, "machine": host?.uuidString ?? PairingInfo.Machine.thisMac])
    }
}
