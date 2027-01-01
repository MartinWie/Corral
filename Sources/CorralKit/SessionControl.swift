import AppKit
import CorralCore

/// Set when a `corral` client leaves before its request was answered.
final class LeftFlag { var gone = false }

/// Per-session facts the `corral` command reports that the status doesn't carry, and who waits for what.
final class ControlState {
    /// What `corral wait` already reported for a session: each event goes out once.
    struct Token: Equatable {
        var state: String
        var since: Date
        var prompt: UUID?
        var detail: String?
    }

    final class Waiter {
        enum Scope {
            case ids(Set<UUID>)
            /// The sessions started from this one.
            case children(UUID)
            /// Every session on this server (asked from there).
            case host(UUID)
            /// Started from this one and on that server (asked from there).
            case hostChildren(UUID, UUID)
        }

        let scope: Scope
        /// Only a session's end counts (`wait --done`): prompts on the way are left for someone else.
        let final: Bool
        let reply: ([String: Any]) -> Void
        var timeout: DispatchWorkItem?

        init(scope: Scope, final: Bool, reply: @escaping ([String: Any]) -> Void) {
            self.scope = scope
            self.final = final
            self.reply = reply
        }
    }

    var waiters: [Waiter] = []
    var delivered: [UUID: Token] = [:]
    /// Tool input of the permission prompt that is up.
    var requests: [UUID: String] = [:]
    /// Closing message of the last turn.
    var results: [UUID: String] = [:]
    var transcripts: [UUID: String] = [:]
    /// What a started session handed back with `corral report` this turn.
    var reports: [UUID: (text: String, failed: Bool)] = [:]
    /// Sessions whose agent quit (the terminal is back at its shell).
    var quit: Set<UUID> = []
    /// Started with `corral spawn --trust`: Claude's folder trust question is answered with yes.
    var trusted: Set<UUID> = []
    /// A `corral spawn` waiting for the user's Allow or Deny: one at a time, so asks can't pile up.
    var spawnAsking = false
    /// `corral events` listeners, and the state each session was last announced in.
    final class Subscriber {
        let scope: Waiter.Scope?
        let push: ([String: Any]) -> Void
        init(scope: Waiter.Scope?, push: @escaping ([String: Any]) -> Void) {
            self.scope = scope
            self.push = push
        }
    }
    var subscribers: [Subscriber] = []
    var announced: [UUID: String] = [:]
    /// Pending auto-close of a finished session, and the held-back notification of a quiet one.
    var tidy: [UUID: DispatchWorkItem] = [:]
    var quiet: [UUID: DispatchWorkItem] = [:]

    func forget(_ id: UUID) {
        delivered[id] = nil
        requests[id] = nil
        results[id] = nil
        transcripts[id] = nil
        reports[id] = nil
        quit.remove(id)
        trusted.remove(id)
        announced[id] = nil
        tidy.removeValue(forKey: id)?.cancel()
        quiet.removeValue(forKey: id)?.cancel()
    }
}

/// The `corral` command's requests (`ControlServer`): start sessions, read them, answer their prompts,
/// and wait for them.
extension SessionManager {
    static let controlOff = "Command line control is off. Turn it on in Corral › Settings › Agents."
    /// States `corral wait` returns for.
    static let attentionStates: Set<String> = ["needs_permission", "needs_input", "done", "error", "exited"]
    static let screenLines = 40
    static let finalStates: Set<String> = ["done", "error", "exited"]
    static let measureOff = "Session measurement is off. Turn it on in Corral › Settings › Agents."
    static let diagnosticsOff = "Diagnostics are off. Turn them on in Corral › Settings › General."
    static let maxReport = 4_000
    /// The prompt rides on the agent's command line, quoted three shells deep.
    static let maxPrompt = 32_000

    // MARK: State

    func controlState(_ id: UUID) -> String {
        guard let ls = live[id] else { return workspace.sessions[id]?.closedAt == nil ? "starting" : "closed" }
        if control.quit.contains(id) { return "exited" }
        switch ls.status.activity {
        case .idle: return ls.launch != nil ? "starting" : "idle"
        case .working: return "working"
        case .needsInput: return ls.status.need == .permission ? "needs_permission" : "needs_input"
        case .done: return "done"
        case .error: return "error"
        case .exited: return "exited"
        }
    }

    func controlSession(_ id: UUID) -> [String: Any]? {
        guard let r = workspace.sessions[id] else { return nil }
        var s: [String: Any] = ["id": id.uuidString.lowercased(), "name": r.displayTitle, "agent": r.agent.rawValue,
                                "state": controlState(id), "cwd": live[id]?.status.cwd ?? r.cwd]
        if let detail = live[id]?.status.detail { s["detail"] = detail }
        if let model = r.model { s["model"] = model }
        if let parent = r.parent { s["parent"] = parent.uuidString.lowercased() }
        if let folder = workspace.parent(of: id) ?? nil { s["folder"] = folderPath(folder) }
        if let host = r.host { s["host"] = workspace.settings.hosts.first { $0.id == host }?.name ?? "removed server" }
        return s
    }

    /// The session with what its state is about: the pending request, or the turn's result.
    private func controlReport(_ id: UUID) -> [String: Any] {
        var out: [String: Any] = ["ok": true]
        guard let session = controlSession(id) else { return out }
        out["session"] = session
        if let report = control.reports[id] { out["report"] = ["text": report.text, "failed": report.failed] }
        switch session["state"] as? String {
        case "needs_permission":
            if let input = control.requests[id] { out["request"] = input }
        case "done":
            if let result = controlResult(id) { out["result"] = result }
        case "starting", "idle":
            // Maybe a prompt Corral can't see (a folder trust question): what the terminal shows.
            if let ls = live[id], ls.status.agent != .shell || ls.launch != nil {
                let screen = Self.tail(ls.terminal.viewportText(), lines: 12)
                if !screen.isEmpty { out["screen"] = screen }
            }
        default: break
        }
        return out
    }

    private func controlResult(_ id: UUID) -> String? {
        control.results[id] ?? control.transcripts[id].flatMap { TranscriptTail.lastAssistantText(path: $0) }
    }

    private func attention(_ id: UUID) -> ControlState.Token? {
        guard let ls = live[id] else { return nil }
        let state = controlState(id)
        guard Self.attentionStates.contains(state) else { return nil }
        // The shell left behind keeps changing (commands end): the agent's exit is still one event.
        if state == "exited" { return .init(state: state, since: .distantPast, prompt: nil, detail: nil) }
        return .init(state: state, since: ls.status.since, prompt: ls.status.prompt?.id, detail: ls.status.detail)
    }

    // MARK: Hooks into the manager

    /// What a hook carries beyond the status.
    func controlNote(_ msg: HookWire.Message) {
        guard workspace.settings.control, live[msg.surface] != nil else { return }
        let e = msg.event
        // A new turn: the last one's closing message is no longer the result.
        if e.event == "UserPromptSubmit" {
            control.results[msg.surface] = nil
            control.reports[msg.surface] = nil
        }
        // A host's path is on the host, and a host mustn't choose what the app reads here.
        if e.agent == .claude, let path = e.transcriptPath, workspace.sessions[msg.surface]?.host == nil { control.transcripts[msg.surface] = path }
        if e.event == "PermissionRequest" { control.requests[msg.surface] = e.toolInput }
        if e.event == "Stop" { control.results[msg.surface] = e.lastMessage }
    }

    func controlStatusChanged(_ id: UUID, before: LiveStatus, after: LiveStatus) {
        if after.agent != .shell {
            control.quit.remove(id)
        } else if before.agent != .shell {
            control.quit.insert(id)
        }
        if after.activity != .needsInput { control.requests[id] = nil }
        if after.activity == .working, workspace.sessions[id]?.unreported != nil { setUnreported(nil, for: id) }
        // A new turn (also where no UserPromptSubmit hook says so): the last one's report is history.
        if after.activity == .working, [.done, .idle, .error].contains(before.activity) { control.reports[id] = nil }
    }

    /// A session changed: the first waiter watching it hears about a new event.
    func controlCheck(_ id: UUID) {
        guard workspace.settings.control, let token = attention(id), control.delivered[id] != token else { return }
        guard let i = control.waiters.firstIndex(where: { watches($0, id) && takes($0, token.state) }) else {
            // Nobody waits: an end is kept with the session, so the next wait hears of it even after a restart.
            if Self.finalStates.contains(token.state) { setUnreported(token.state, for: id) }
            return
        }
        deliver(id, token)
        finish(control.waiters.remove(at: i), controlReport(id))
    }

    private func deliver(_ id: UUID, _ token: ControlState.Token) {
        control.delivered[id] = token
        setUnreported(nil, for: id)
    }

    /// A bot's session, or one started from there.
    func isBots(_ id: UUID) -> Bool {
        var current: UUID? = id, seen: Set<UUID> = []
        while let id = current, seen.insert(id).inserted {
            if let r = workspace.sessions[id], r.bot != nil || r.fromBot == true { return true }
            current = workspace.sessions[id]?.parent
        }
        return false
    }

    /// A session may act on (approve, type into, close) the sessions it started, and theirs. Commands
    /// from outside any session (the user's scripts) and, when the user allows it, every session may
    /// act on all.
    func mayAct(_ caller: UUID?, on target: UUID) -> Bool {
        guard let caller, !workspace.settings.controlAll else { return true }
        return descends(target, from: caller)
    }

    /// It was started from that one, or from one started there.
    func descends(_ target: UUID, from caller: UUID) -> Bool {
        var current = workspace.sessions[target]?.parent
        var seen: Set<UUID> = [target]
        while let parent = current, seen.insert(parent).inserted {
            if parent == caller { return true }
            current = workspace.sessions[parent]?.parent
        }
        return false
    }

    static let notYours = "That session wasn't started from this one. The user can allow steering any session in "
        + "Corral › Settings › Agents."

    /// Answers the permission prompt that is up: Claude's (1 / Esc) or OpenCode's (Return on its
    /// preselected "Allow once" / Esc).
    func answerPermission(_ id: UUID, allow: Bool) -> Bool {
        guard let ls = live[id] else { return false }
        if ls.status.prompt?.kind == .trust { return answerTrust(id, yes: allow) }
        if let prompt = Self.promptToken(ls.status) {
            return answerPrompt(allow ? .allow : .deny, session: id, prompt: prompt)
        }
        guard ls.status.agent == .opencode, ls.status.activity == .needsInput, ls.status.need == .permission,
              ls.terminal.perform(binding: allow ? "text:\\r" : "text:\\x1b") else { return false }
        apply(allow ? .userSubmitted : .userCancelled, to: id)
        return true
    }

    // MARK: Events

    /// Tells `corral events` listeners when a session's state changed.
    func controlPublish(_ id: UUID, closed: Bool = false) {
        guard !control.subscribers.isEmpty else { return }
        let state = closed ? "closed" : controlState(id)
        guard control.announced[id] != state else { return }
        control.announced[id] = state
        var event = controlReport(id)
        event["ok"] = nil
        event["screen"] = nil
        event["event"] = state
        if closed, var session = event["session"] as? [String: Any] {
            session["state"] = state
            event["session"] = session
        }
        for s in control.subscribers where s.scope.map({ inScope($0, id) }) ?? true { s.push(event) }
    }

    private func subscribe(_ request: [String: Any], caller: UUID?, origin: UUID?, push: (([String: Any]) -> Void)?,
                           reply: @escaping ([String: Any]) -> Void) -> (() -> Void)? {
        guard let push else {
            reply(["ok": false, "error": "Events need a connection that stays open."])
            return nil
        }
        var scope: ControlState.Waiter.Scope?
        if let raw = request["ids"] as? [String], !raw.isEmpty {
            var ids = Set<UUID>()
            for r in raw {
                guard case .success(let id) = resolveSession(r, on: origin) else {
                    reply(["ok": false, "error": "No open session with id \(r)."])
                    return nil
                }
                ids.insert(id)
            }
            scope = .ids(ids)
        } else if request["mine"] as? Bool == true {
            guard let caller else {
                reply(["ok": false, "error": "--mine works inside a Corral session."])
                return nil
            }
            scope = origin.map { .hostChildren(caller, $0) } ?? .children(caller)
        } else if let origin {
            scope = .host(origin)
        }
        // Only changes from here on are announced.
        if control.subscribers.isEmpty { for id in live.keys { control.announced[id] = controlState(id) } }
        let subscriber = ControlState.Subscriber(scope: scope, push: push)
        control.subscribers.append(subscriber)
        push(["ok": true])
        return { [weak self, weak subscriber] in
            guard let self, let subscriber else { return }
            self.control.subscribers.removeAll { $0 === subscriber }
            if self.control.subscribers.isEmpty { self.control.announced = [:] }
        }
    }

    // MARK: Auto-close

    /// Minutes become seconds; tests shorten it.
    static var tidyUnit: TimeInterval = 60

    /// After every status change: listeners hear of it, and a finished session started through
    /// `corral` gets (or loses) its date with auto-close.
    func controlSettled(_ id: UUID) {
        controlPublish(id)
        scheduleTidy(id)
    }

    func scheduleTidy(_ id: UUID) {
        control.tidy.removeValue(forKey: id)?.cancel()
        let minutes = workspace.settings.tidyMinutes
        guard minutes > 0, workspace.sessions[id]?.spawned == true, ["done", "exited"].contains(controlState(id)) else { return }
        let work = DispatchWorkItem { [weak self] in self?.tidy(id) }
        control.tidy[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(minutes) * Self.tidyUnit, execute: work)
    }

    /// Closes the session (it stays in Closed, with its conversation; `close` removes folders the
    /// command made that are empty now). Not one on the card the user is looking at: that one gets another round.
    private func tidy(_ id: UUID) {
        control.tidy[id] = nil
        guard live[id] != nil, ["done", "exited"].contains(controlState(id)) else { return }
        guard !(workspace.selected.map(sideBySide) ?? []).contains(id) else { return scheduleTidy(id) }
        close(id)
    }

    /// Before `close` takes the session apart.
    func controlClosed(_ id: UUID) {
        controlPublish(id, closed: true)
        defer { control.forget(id) }
        setUnreported(nil, for: id)
        guard var session = controlSession(id) else { return }
        session["state"] = "closed"
        // Everyone watching it: a waiter left with nothing to watch would never return.
        for waiter in control.waiters.filter({ watches($0, id) }) {
            control.waiters.removeAll { $0 === waiter }
            finish(waiter, ["ok": true, "session": session])
        }
    }

    private func takes(_ waiter: ControlState.Waiter, _ state: String) -> Bool {
        !waiter.final || Self.finalStates.contains(state)
    }

    /// Someone waits to hear what this session does next: the user needn't be told as well.
    func controlWatched(_ id: UUID) -> Bool {
        guard let token = attention(id), control.delivered[id] != token else { return false }
        return control.waiters.contains { watches($0, id) && takes($0, token.state) }
    }

    /// The session's Claude transcript: where its hooks said, once Claude wrote it there, else found by conversation id.
    func transcriptPath(_ id: UUID) -> String? {
        if let path = control.transcripts[id], FileManager.default.fileExists(atPath: path) { return path }
        guard let r = workspace.sessions[id], r.host == nil, r.agent == .claude, let sid = r.agentSessionId else { return nil }
        return Self.claudeTranscript(sid, dir: r.agentCwd ?? r.cwd, root: env.roots.claudeProjects)
    }

    private func watches(_ waiter: ControlState.Waiter, _ id: UUID) -> Bool { inScope(waiter.scope, id) }

    private func inScope(_ scope: ControlState.Waiter.Scope, _ id: UUID) -> Bool {
        switch scope {
        case .ids(let ids): return ids.contains(id)
        case .children(let parent): return workspace.sessions[id]?.parent == parent
        case .host(let host): return workspace.sessions[id]?.host == host
        case .hostChildren(let parent, let host): return workspace.sessions[id]?.parent == parent && workspace.sessions[id]?.host == host
        }
    }

    /// The command was turned off: nobody keeps waiting, nothing cached stays.
    func controlStopped() {
        let waiting = control.waiters
        control.waiters = []
        waiting.forEach { finish($0, ["ok": false, "error": Self.controlOff]) }
        control.requests = [:]
        control.results = [:]
        control.reports = [:]
        let listening = control.subscribers
        control.subscribers = []
        control.announced = [:]
        listening.forEach { $0.push(["ok": false, "error": Self.controlOff]) }
        bots.stopWaiting()
    }

    private func finish(_ waiter: ControlState.Waiter, _ answer: [String: Any]) {
        waiter.timeout?.cancel()
        waiter.timeout = nil
        waiter.reply(answer)
    }

    // MARK: Requests

    /// `request` with the session it comes from as its `caller`: the one whose terminal the asking process, or one
    /// it runs under, sits in, whatever the request names. Where none is above it (the user's scripts, tmux) the
    /// request's own word stands. Keeps sessions out of each other's way; the boundary is the socket.
    func named(_ request: [String: Any], from terminals: [Int], _ done: @escaping ([String: Any]) -> Void) {
        guard !terminals.isEmpty else { return done(request) }
        func caller(_ sessions: [Int: UUID]) -> Bool {
            guard let id = terminals.lazy.compactMap({ sessions[$0] }).first else { return false }
            done(request.merging(["caller": id.uuidString]) { $1 })
            return true
        }
        let shown = live.map { ($0.key, $0.value.terminal) } + panes.map { ($0.key, $0.value.terminal) }
        if caller(Dictionary(shown.compactMap { id, t in t.device.map { ($0, id) } }) { a, _ in a }) { return }
        guard live.keys.contains(where: { workspace.sessions[$0]?.serverHosted == true }) else { return done(request) }
        // Those of this Mac's server have their terminal there.
        askServer(["t": "list"]) { reply in
            let there = (reply?["sessions"] as? [[String: Any]] ?? []).compactMap { s -> (Int, UUID)? in
                guard let id = (s["session"] as? String).flatMap(UUID.init(uuidString:)), let pid = (s["pid"] as? Int).flatMap(pid_t.init(exactly:)),
                      let device = ProcessInspector.terminal(of: pid) else { return nil }
                return (device, id)
            }
            if !caller(Dictionary(there) { a, _ in a }) { done(request) }
        }
    }

    /// Answers through `reply`, at once or (wait) later. Returns what to run when the client leaves
    /// before it was answered.
    /// `origin`: a `corral` on that server asked (relayed by its server): it sees and steers only that
    /// server's sessions, and what it starts runs there.
    @discardableResult
    func handleControl(_ request: [String: Any], from origin: UUID? = nil, push: (([String: Any]) -> Void)? = nil,
                       reply: @escaping ([String: Any]) -> Void) -> (() -> Void)? {
        func fail(_ message: String) -> (() -> Void)? {
            reply(["ok": false, "error": message])
            return nil
        }
        guard workspace.settings.control else { return fail(Self.controlOff) }
        let caller = (request["caller"] as? String).flatMap(UUID.init(uuidString:)).flatMap {
            live[$0] != nil && (origin == nil || workspace.sessions[$0]?.host == origin) ? $0 : nil
        }
        let command = request["cmd"] as? String ?? ""
        var originHost: RemoteHost?
        if let origin {
            guard let h = workspace.settings.hosts.first(where: { $0.id == origin }) else { return fail("This server was removed from Corral.") }
            guard Self.serverCommands.contains(command) else { return fail("corral \(command) works on the Mac, not on a server.") }
            originHost = h
        }

        var target: UUID?
        if let raw = request["id"] as? String {
            switch resolveSession(raw, on: origin) {
            case .success(let id): target = id
            case .failure(let error): return fail(error.message)
            }
        }

        switch command {
        case RemoteIO.feature:
            guard origin == nil else { return fail("File copies and port forwards work on the Mac, not on a server.") }
            guard workspace.settings.allowRemoteIO else {
                return fail("File copies and port forwarding are off. Enable them in Corral › Settings › Agents.")
            }
            let host: RemoteHost
            switch resolveHost(request["host"] as? String ?? "") {
            case .failure(let error): return fail(error.message)
            case .success(let match): host = match
            }
            guard case .connected(let info) = hosts.state(host.id) else { return fail("\(host.name) is not connected.") }
            guard info.features.contains(RemoteIO.feature) else { return fail("Update \(host.name)'s Corral server in Settings › Servers.") }
            var message: [String: Any] = ["t": RemoteIO.feature]
            for key in ["op", "channel", "parent", "path", "leaf", "data", "port", "fin", "receive"] { message[key] = request[key] }
            hosts.request(host.id, message, timeout: 8) { answer in
                reply(answer ?? ["ok": false, "error": "The server connection was lost or timed out."])
            }
            return nil
        case "spawn":
            let callerAgent = caller.flatMap { workspace.sessions[$0]?.agent }.flatMap { $0 == .shell ? nil : $0 }
            let shellCommand = request["command"] as? String
            var application: TerminalApp?
            if let name = request["app"] as? String {
                guard shellCommand == nil else { return fail("--app or --command, not both.") }
                guard let app = applications.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame || $0.id == name }) else {
                    return fail("No application named \(name). See Corral › Settings › Applications.")
                }
                application = app
            }
            let agent: AgentKind
            if shellCommand != nil || (application != nil && application?.agent == nil) {
                agent = .shell
            } else if let appAgent = application?.agent {
                // An agent's application starts that agent, as its shortcut does.
                agent = appAgent
                application = nil
            } else {
                guard let a = (request["agent"] as? String).flatMap(AgentKind.init(rawValue:)) ?? (request["agent"] == nil ? callerAgent ?? .claude : nil),
                      a != .shell else {
                    return fail("Unknown agent. Use claude, opencode, pi or codex.")
                }
                agent = a
            }
            let extra = request["extra"] as? [String] ?? []
            guard extra.count <= 64, extra.reduce(0, { $0 + $1.utf8.count }) <= 8192 else {
                return fail("Too many agent arguments.")
            }
            if let shellCommand, shellCommand.utf8.count > Self.maxPrompt { return fail("The command is too long.") }
            let vars = request["env"] as? [String: String] ?? [:]
            if let bad = vars.keys.sorted().first(where: { !Self.settableVariable($0) }) {
                return fail("\(bad) can't be set with --env: Corral or the shell needs it.")
            }
            guard vars.count <= 32, vars.values.allSatisfy({ $0.utf8.count <= 4096 && !$0.contains("\0") }) else {
                return fail("--env takes at most 32 variables of up to 4 KB each.")
            }
            // A guard rail, not a boundary: what corral starts keeps its permission prompts, unless the user
            // lets it (Settings › Agents › Requests that skip permission prompts). Variables can run code too
            // (VIMINIT, NODE_OPTIONS, GIT_CONFIG_*), and the user's own applications run anything.
            var asks: [String] = []
            if let shellCommand { asks.append("run this command in a new terminal:\n\(Self.shown(shellCommand))") }
            if let app = application, app.agent == nil, !TerminalApp.defaults.contains(where: { $0.id == app.id && $0.command == app.command }) {
                asks.append("start your application “\(Self.shown(app.name, limit: 60))”:\n\(Self.shown(app.command))")
            }
            if agent != .shell, !Self.checkedArguments(extra, agent: agent) {
                asks.append("start \(agent.displayName) with arguments Corral can't check (they may skip its permission prompts):\n"
                    + Self.shown(extra.joined(separator: " ")))
            }
            if !vars.isEmpty {
                asks.append("set these variables:\n" + Self.shown(vars.keys.sorted().map { "\($0)=\(vars[$0]!)" }.joined(separator: "\n")))
            }
            if workspace.settings.unrestrictedSpawn == .off, !asks.isEmpty { return fail(Self.gatedOff) }
            let prompt = agent == .shell ? nil : Self.spawnPrompt(request["prompt"] as? String, settings: workspace.settings)
            if let prompt, prompt.utf8.count > Self.maxPrompt {
                return fail("The prompt is too long for a command line. Put it in a file and tell the session to read it.")
            }
            var host: RemoteHost?
            if let originHost {
                // Only its own name: a server learns nothing of the others.
                if let raw = request["host"] as? String, !Self.names(originHost, raw) { return fail("From a server, sessions start on that server.") }
                host = originHost
            } else if let raw = request["host"] as? String {
                switch resolveHost(raw) {
                case .success(let h): host = h
                case .failure(let error): return fail(error.message)
                }
            }
            var cwd = request["cwd"] as? String
            // A folder that runs on a server takes the session there, unless a directory here was asked for.
            let folderPath = request["folder"] as? String
            // One on this Mac wins: spawns make same-named folders on each device.
            if host == nil, request["cwdDefault"] as? Bool == true, let folderPath, resolveFolder(folderPath, create: false, on: .some(nil)) == nil,
               let existing = resolveFolder(folderPath, create: false), let id = workspace.folders[existing]?.host,
               let h = workspace.settings.hosts.first(where: { $0.id == id }) {
                host = h
                cwd = nil
            }
            if application != nil, request["cwdDefault"] as? Bool == true, host == nil {
                cwd = application?.directory.map { TerminalEnvironment.resolve($0, home: NSHomeDirectory()) } ?? cwd
            }
            if host == nil {
                guard agent == .shell || installedAgents.contains(agent) else { return fail("\(agent.displayName) isn't installed on this Mac.") }
                var isDir: ObjCBool = false
                if let cwd, !FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) || !isDir.boolValue {
                    return fail("No such directory: \(cwd)")
                }
            }
            var anchor = caller
            if let raw = request["target"] as? String {
                switch resolveSession(raw, on: origin) {
                case .success(let id): anchor = id
                case .failure(let error): return fail(error.message)
                }
            }
            if request["beside"] != nil, anchor == nil { return fail("--beside and --below work inside a Corral session, or with --target ID.") }
            if let folderPath, folderPath.split(separator: "/").allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
                return fail("--folder needs a name, like Monitoring/Disk.")
            }
            // Runs once everything is checked (on a server: after its answer), so a refusal leaves no folder
            // behind, and anything that changed meanwhile is checked again.
            let start: (String?) -> Void = { [weak self] dir in
                guard let self else { return }
                func refuse(_ message: String) { reply(["ok": false, "error": message]) }
                guard !self.terminating, self.workspace.settings.control else { return refuse(Self.controlOff) }
                if let host, !self.workspace.settings.hosts.contains(where: { $0.id == host.id }) {
                    return refuse("\(host.name) was removed from Settings › Servers.")
                }
                if let caller, self.live[caller] == nil { return refuse("The session that asked has closed.") }
                if let anchor, request["beside"] != nil, self.live[anchor] == nil { return refuse("That session isn't open anymore.") }
                // Trust only where the user already works: a spawned session can't vouch for a folder it picked.
                if request["trust"] as? Bool == true, agent != .shell {
                    let place = dir ?? self.workspace.placement(for: agent, folder: .none, cwd: nil,
                                                                currentDirectory: self.currentDirectory, home: NSHomeDirectory()).directory
                    guard self.userWorks(in: place, on: host?.id) else {
                        return refuse("--trust works only in a folder you have a session open in yourself.")
                    }
                }
                // Where it runs: a folder on this Mac would lose it to `keepDevicesApart`, left empty.
                let folder = folderPath.flatMap { self.resolveFolder($0, create: true, for: caller, on: .some(host?.id)) }
                    ?? self.spawnFolder(for: caller, on: host?.id)
                var note: String?
                if host == nil, agent != .shell, !self.integrations.installed(agent) {
                    note = "\(agent.displayName)'s status hooks aren't installed, so Corral can't tell when this session needs "
                        + "you or is done. Install them in Corral › Settings › Agents."
                }
                let named = request["model"] as? String
                let select = origin == nil && request["focus"] as? Bool == true
                let id: UUID
                if agent == .shell {
                    let input = shellCommand ?? application?.command
                    id = self.newSession(agent: .shell, cwd: dir, folder: folder,
                                         title: application?.name ?? input.map { String($0.prefix(40)) } ?? "",
                                         input: input, parent: caller, name: (request["name"] as? String).map(Self.plainName), spawned: true,
                                         select: select, host: .some(host?.id), application: application?.id, vars: vars)
                } else {
                    id = self.newSession(agent: agent, cwd: dir, folder: folder,
                                         model: self.workspace.settings.model(for: agent, named: named),
                                         prompt: prompt, extra: extra, parent: caller, name: (request["name"] as? String).map(Self.plainName),
                                         spawned: true, select: select, host: .some(host?.id), application: application?.id,
                                         vars: vars)
                }
                // On the caller's (or --target's) card; what the user looked at stays in front unless --focus.
                if let anchor, let side = request["beside"] as? String {
                    let shown = self.workspace.selected
                    self.showBeside(id, of: anchor, direction: side == "down" ? .down : .right)
                    if request["focus"] as? Bool != true, let shown { self.select(shown) }
                }
                self.controlPublish(id)
                if request["trust"] as? Bool == true, agent != .shell { self.control.trusted.insert(id) }
                var answer = self.controlReport(id)
                answer["screen"] = nil
                if let note { answer["note"] = note }
                reply(answer)
            }
            if let host {
                guard case .connected = hosts.state(host.id) else {
                    return fail("\(host.name) isn't connected: \(ServersPane.status(hosts.state(host.id))) See corral hosts.")
                }
            }
            // Asked first: the user answers what runs, before anything is made for it. A client that leaves
            // meanwhile gets nothing started.
            if !asks.isEmpty, workspace.settings.unrestrictedSpawn == .ask, control.spawnAsking {
                return fail("Another request is waiting for an answer in Corral.")
            }
            let left = LeftFlag()
            authorizeSpawn(asks, caller: caller, host: host) { [weak self] allowed in
                guard let self, !left.gone else { return }
                guard allowed else { return reply(["ok": false, "error": "Not allowed in Corral."]) }
                guard let host else { return start(cwd) }
                // On a server: the directory must be there (its own check, `ls`).
                self.hosts.request(host.id, ["t": "ls", "path": cwd ?? "~"]) { answer in
                    guard !left.gone else { return }
                    guard let answer else { return reply(["ok": false, "error": "\(host.name) didn't answer. See corral hosts."]) }
                    guard answer["t"] as? String == "ls", let path = answer["path"] as? String, path.hasPrefix("/") else {
                        return reply(["ok": false, "error": "No such directory on \(host.name): \(cwd ?? "~")"])
                    }
                    start(path)
                }
            }
            return { left.gone = true }
        case "list":
            let mine = request["mine"] as? Bool == true
            if mine, caller == nil { return fail("--mine works inside a Corral session.") }
            var on: UUID?
            if let originHost {
                if let raw = request["host"] as? String, !Self.names(originHost, raw) { return fail("From a server, corral lists that server's sessions.") }
                on = originHost.id
            } else if let raw = request["host"] as? String {
                switch resolveHost(raw) {
                case .success(let h): on = h.id
                case .failure(let error): return fail(error.message)
                }
            }
            let ids = workspace.openSessionsInOrder.filter {
                (!mine || workspace.sessions[$0]?.parent == caller) && (on == nil || workspace.sessions[$0]?.host == on)
            }
            reply(["ok": true, "sessions": ids.compactMap(controlSession)])
        case "hosts":
            return hostsCommand(request, caller: caller, reply: reply)
        case "status":
            guard let target else { return fail("Which session?") }
            reply(controlReport(target))
        case "wait":
            return wait(request, caller: caller, origin: origin, reply: reply)
        case "approve", "deny":
            guard let target, live[target] != nil else { return fail("Which session?") }
            guard target != caller else { return fail("A session can't answer its own prompt.") }
            guard mayAct(caller, on: target) else { return fail(Self.notYours) }
            guard answerPermission(target, allow: command == "approve") else {
                return fail("No permission prompt Corral can answer is up there (state: \(controlState(target))). "
                    + "Read the screen with corral output ID --screen and press keys with corral send ID --raw.")
            }
            reply(controlReport(target))
        case "send":
            guard let target, let ls = live[target], let text = request["text"] as? String else { return fail("Which session?") }
            // At a shell prompt the text would run as a command, with no permission prompt in between.
            guard ls.status.agent != .shell else { return fail("No agent is running in that session.") }
            guard mayAct(caller, on: target) else { return fail(Self.notYours) }
            // `bot say` has its own rules on who may, and says who wrote.
            guard bots.seat(session: target) == nil else { return fail("That is a bot's session. Use corral bot say.") }
            let raw = request["raw"] as? Bool == true
            if !raw, controlState(target) == "needs_permission" {
                return fail("That session waits on a permission prompt: approve or deny it first.")
            }
            // Claude runs a line starting with "!" in its shell, without asking.
            if !raw, ls.status.agent == .claude, Self.messageText(text).trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("!") {
                return fail("Text starting with ! would run as a shell command in Claude. Use --raw if that is meant.")
            }
            // No state with it: the session only moves on once it has read what was typed.
            typeText(text, into: target, submit: !raw) { outcome in
                switch outcome {
                case .sent: reply(["ok": true, "note": raw ? "Typed." : "Sent."])
                case .refused: reply(["ok": false, "error": "The terminal didn't take the text."])
                case .withheld: reply(["ok": false, "error": "A prompt came up as it was typed: the text is in the agent's input, not sent."])
                }
            }
        case "debug":
            guard workspace.settings.diagnostics else { return fail(Self.diagnosticsOff) }
            guard let id = target ?? workspace.selected, let ls = live[id] else { return fail("Which session?") }
            var answer: [String: Any] = ["ok": true, "render": ls.terminal.renderReport()]
            if let session = controlSession(id) { answer["session"] = session }
            reply(answer)
        case "output":
            guard let target, let ls = live[target] else { return fail("Which session?") }
            let lines = request["lines"] as? Int ?? Self.screenLines
            if request["screen"] as? Bool != true, let result = controlResult(target) {
                reply(["ok": true, "text": result])
            } else {
                reply(["ok": true, "text": Self.tail(ls.terminal.screenText(), lines: lines)])
            }
        case "trigger":
            // It could wake itself for ever, or one with more access than its own.
            if caller.map(isBots) ?? (request["caller"] != nil) { return fail("Bots can't set off triggers. In a channel, mention the other bot with @.") }
            if let why = bots.call(request["bot"] as? String ?? "", request["name"] as? String ?? "", input: request["input"] as? String) { return fail(why) }
            reply(["ok": true, "note": "Told \(bots.bots.first { $0.name.caseInsensitiveCompare(request["bot"] as? String ?? "") == .orderedSame }?.name ?? "the bot")."])
        case "bot", "channel":
            // One that isn't open here may be a bot's, started by a server: no script of the user's.
            let stranger = caller == nil && request["caller"] != nil
            return BotControl(manager: self, request: request, caller: caller, stranger: stranger, origin: originHost, reply: reply).run()
        case "folder":
            return folderRequest(request, reply: reply)
        case "events":
            return subscribe(request, caller: caller, origin: origin, push: push, reply: reply)
        case "report":
            guard let caller else { return fail("corral report works inside a session Corral started.") }
            guard let text = request["text"] as? String, !text.isEmpty else { return fail("Nothing to report.") }
            control.reports[caller] = (String(text.prefix(Self.maxReport)), request["failed"] as? Bool == true)
            reply(["ok": true, "note": "Reported."])
        case "stats":
            guard workspace.settings.measure else { return fail(Self.measureOff) }
            let ids = target.map { [$0] } ?? workspace.openSessionsInOrder.filter {
                workspace.sessions[$0]?.agent == .claude && (caller == nil || workspace.sessions[$0]?.parent == caller)
            }
            guard !ids.isEmpty else { return fail("No sessions to measure.") }
            let rows = ids.compactMap { id in controlSession(id).map { (session: $0, path: transcriptPath(id)) } }
            // Transcripts can be large: read off the main thread.
            DispatchQueue.global(qos: .userInitiated).async {
                let stats = rows.map { row -> [String: Any] in
                    var out: [String: Any] = ["session": row.session]
                    if let s = row.path.flatMap(SessionAnalysis.analyze(path:)) { out["stats"] = s.json }
                    return out
                }
                DispatchQueue.main.async { reply(["ok": true, "stats": stats]) }
            }
        case "rename":
            guard let target else { return fail("Which session?") }
            guard mayAct(caller, on: target) else { return fail(Self.notYours) }
            guard let name = (request["name"] as? String).map(Self.plainName), !name.isEmpty,
                  name.count <= 200 else { return fail("corral rename ID NAME (up to 200 characters)") }
            rename(target, to: name)
            controlPublish(target)
            reply(["ok": true, "note": "Renamed."])
        case "close":
            guard let target else { return fail("Which session?") }
            guard target != caller else { return fail("A session can't close itself this way.") }
            guard mayAct(caller, on: target) else { return fail(Self.notYours) }
            close(target)
            reply(["ok": true, "note": "Closed."])
        default:
            return fail("Unknown command \(command)")
        }
        return nil
    }

    /// What a `corral` on a server may ask: its own sessions only (no folders, hosts, channels, stats or debug; triggers are its server's).
    static let serverCommands: Set<String> = ["spawn", "list", "status", "wait", "approve", "deny", "send", "output",
                                              "events", "report", "close", "rename", "bot"]

    static func names(_ host: RemoteHost, _ raw: String) -> Bool {
        host.name.caseInsensitiveCompare(raw) == .orderedSame || host.target == raw
    }

    /// A `corral` request relayed by `host`'s server; answers go back the same way.
    func hostControl(_ host: UUID, _ message: [String: Any]) {
        if message["t"] as? String == "phone", let n = message["phone"] as? Int {
            let restricted = message["restricted"] as? Bool != false
            return phoneRequest(message["request"] as? [String: Any] ?? [:], from: host, restricted: restricted, chats: message["reach"] as? String == "chats") { [weak self] reply in
                self?.hosts.post(host, ["t": "phoneReply", "phone": n, "reply": reply])
            }
        }
        if message["t"] as? String == "push-offer", let n = message["push"] as? Int {
            if push.takes { hosts.post(host, ["t": "push-taken", "push": n]) }
            return
        }
        if message["t"] as? String == "push-sent", let what = message["collapse"] as? String { return push.toldElsewhere(what, message["said"] as? String) }
        if message["t"] as? String == BotWire.feature {
            // Stopped on an iPhone there.
            if let id = (message["stop"] as? String).flatMap(UUID.init(uuidString:)), bots.bot(id)?.host == host { bots.stop(BotPlace(room: id)) }
            return bots.servers.pushed(host)
        }
        if message["t"] as? String == "gone", let pid = (message["pid"] as? Int).flatMap(pid_t.init(exactly:)) {
            return hostGone(pid, on: host)
        }
        guard let n = message["control"] as? Int else { return }
        switch message["t"] as? String {
        case "control":
            let request = message["request"] as? [String: Any] ?? [:]
            // A restarted server numbers from 1 again: what had the number ends.
            hostControls[host]?.removeValue(forKey: n)?()
            var answered = false
            let cancel = handleControl(request, from: host, push: { [weak self] in
                self?.hosts.post(host, ["t": "controlReply", "control": n, "reply": $0, "more": true])
            }) { [weak self] answer in
                answered = true
                self?.hostControls[host]?[n] = nil
                if self?.hostControls[host]?.isEmpty == true { self?.hostControls[host] = nil }
                self?.hosts.post(host, ["t": "controlReply", "control": n, "reply": answer])
            }
            if let cancel, !answered { hostControls[host, default: [:]][n] = cancel }
        case "control-gone":
            hostControls[host]?.removeValue(forKey: n)?()
            if hostControls[host]?.isEmpty == true { hostControls[host] = nil }
        default: break
        }
    }

    /// The link to `host` dropped: its server already ended those commands.
    func dropHostControls(_ host: UUID) {
        hostControls.removeValue(forKey: host)?.values.forEach { $0() }
    }

    // MARK: Folders

    /// "Monitoring/Disk": the folder's names from the top.
    func folderPath(_ id: UUID) -> String {
        var names: [String] = []
        var current: UUID? = id
        while let folder = current {
            names.insert(workspace.folders[folder]?.name ?? "Folder", at: 0)
            current = workspace.parent(of: folder) ?? nil
        }
        return names.joined(separator: "/")
    }

    static let scriptFolder = "Automated"

    /// Where a spawn without `--folder` goes, so started sessions are always grouped: a folder of the
    /// caller's own, right below it (reused while it exists), or "Automated" for scripts. Always on
    /// `device`, where the session runs (nil: this Mac); a caller elsewhere gets its folder there.
    func spawnFolder(for caller: UUID?, on device: UUID? = nil) -> UUID {
        guard let caller, workspace.contains(caller), let record = workspace.sessions[caller] else {
            return resolveFolder(Self.scriptFolder, create: true, on: .some(device))!
        }
        if let own = workspace.folders.values.first(where: {
            $0.owner == caller && $0.named != true && $0.host == device && workspace.contains($0.id)
        }) {
            return own.id
        }
        let beside = record.host == device
        let parent = beside ? workspace.parent(of: caller) ?? nil : nil
        let index = beside ? workspace.children(of: parent).firstIndex { $0.id == caller }.map { $0 + 1 } : nil
        return newFolder(name: "\(record.displayTitle) · agents", in: parent, at: index, auto: true, owner: caller, host: device)
    }

    /// The folder at `path` (names separated by "/", matched without case), made on the way with
    /// `create`. Nil when there is none, or for an empty path (the top level). A top-level folder made
    /// for a session's request goes right below that session and is its own, like `spawnFolder`'s.
    /// `device`: only that device's folders (nil inside: this Mac), and new ones are its; nil: any, new ones here.
    func resolveFolder(_ path: String, create: Bool, for caller: UUID? = nil, on device: UUID?? = nil) -> UUID? {
        var parent: UUID?
        for name in path.split(separator: "/").map({ $0.trimmingCharacters(in: .whitespaces) }) where !name.isEmpty {
            let existing = workspace.children(of: parent).first { item in
                guard item.isFolder, let f = workspace.folders[item.id], f.name.caseInsensitiveCompare(name) == .orderedSame else { return false }
                if case .some(let d) = device { return f.host == d }
                return true
            }
            if let existing {
                parent = existing.id
            } else if create {
                let below = parent == nil ? caller.flatMap(slotBelow) : nil
                parent = newFolder(name: name, in: parent, at: below, auto: true, owner: below == nil ? nil : caller,
                                   named: below != nil, host: device ?? nil)
            } else {
                return nil
            }
        }
        return parent
    }

    /// The top-level index right below `caller` (its outermost folder when it sits in one) and the
    /// folders it already owns there.
    private func slotBelow(_ caller: UUID) -> Int? {
        guard workspace.contains(caller) else { return nil }
        var item = caller
        while let up = workspace.parent(of: item) ?? nil { item = up }
        let top = workspace.children(of: nil)
        guard var index = top.firstIndex(where: { $0.id == item }).map({ $0 + 1 }) else { return nil }
        while index < top.count, top[index].isFolder, workspace.folders[top[index].id]?.owner == caller { index += 1 }
        return index
    }

    private func folderRequest(_ request: [String: Any], reply: @escaping ([String: Any]) -> Void) -> (() -> Void)? {
        func fail(_ message: String) -> (() -> Void)? {
            reply(["ok": false, "error": message])
            return nil
        }
        let path = request["path"] as? String ?? ""
        let action = request["action"] as? String ?? ""
        let caller = (request["caller"] as? String).flatMap(UUID.init(uuidString:)).flatMap { live[$0] != nil ? $0 : nil }
        func listing() -> [[String: Any]] {
            var rows: [[String: Any]] = []
            func walk(_ items: [TreeItem]) {
                for case .folder(let id, let children) in items {
                    rows.append(["path": folderPath(id), "sessions": children.filter { !$0.isFolder }.count,
                                 "expanded": workspace.folders[id]?.expanded ?? true])
                    walk(children)
                }
            }
            walk(workspace.tree)
            return rows
        }
        if action == "list" {
            reply(["ok": true, "folders": listing()])
            return nil
        }
        if action == "move" {
            // "/" (or nothing) is the top level; a folder that isn't there yet is made.
            let folder = resolveFolder(path, create: true, for: caller)
            var ids: [UUID] = []
            for raw in request["ids"] as? [String] ?? [] {
                switch resolveSession(raw) {
                case .success(let id): ids.append(id)
                case .failure(let error): return fail(error.message)
                }
            }
            guard !ids.isEmpty else { return fail("Which sessions?") }
            ids.forEach { move($0, to: folder, at: nil) }
            reply(["ok": true, "sessions": ids.compactMap(controlSession)])
            return nil
        }
        if action == "create" {
            guard resolveFolder(path, create: true, for: caller) != nil else { return fail("A folder needs a name.") }
            reply(["ok": true, "folders": listing()])
            return nil
        }
        guard let folder = resolveFolder(path, create: false) else { return fail("No folder \(path).") }
        switch action {
        case "collapse", "expand": showFolder(folder, expanded: action == "expand")
        case "rename":
            guard let name = (request["name"] as? String)?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                  !name.contains("/") else { return fail("A folder name can't be empty or hold a slash.") }
            rename(folder, to: name)
        case "delete": deleteFolder(folder)
        default: return fail("Unknown folder command \(action).")
        }
        reply(["ok": true, "folders": listing()])
        return nil
    }

    struct ControlError: Error { let message: String }

    /// A saved server by name (any case), else by its ssh target.
    func resolveHost(_ raw: String) -> Result<RemoteHost, ControlError> {
        let hosts = workspace.settings.hosts
        let named = hosts.filter { $0.name.caseInsensitiveCompare(raw) == .orderedSame }
        let matches = named.isEmpty ? hosts.filter { $0.target == raw } : named
        guard let host = matches.first else {
            let names = hosts.map(\.name).joined(separator: ", ")
            return .failure(.init(message: "No server named \(raw)." + (names.isEmpty ? " Add one in Corral › Settings › Servers." : " There are: \(names).")))
        }
        guard matches.count == 1 else { return .failure(.init(message: "\(matches.count) servers are called \(raw): rename one in Settings › Servers.")) }
        return .success(host)
    }

    /// `hosts`: every server with its state; `retry` connects now; `restart` restarts its server
    /// (every session there restarts, so only from outside a session or with control over all of them).
    private func hostsCommand(_ request: [String: Any], caller: UUID?, reply: @escaping ([String: Any]) -> Void) -> (() -> Void)? {
        func fail(_ message: String) -> (() -> Void)? {
            reply(["ok": false, "error": message])
            return nil
        }
        guard let action = request["action"] as? String else {
            let counts = openSessionsPerHost()
            reply(["ok": true, "hosts": workspace.settings.hosts.map { controlHost($0, sessions: counts[$0.id] ?? 0) }])
            return nil
        }
        let host: RemoteHost
        switch resolveHost(request["host"] as? String ?? "") {
        case .success(let h): host = h
        case .failure(let error): return fail(error.message)
        }
        switch action {
        case "retry":
            hosts.retry(host.id)
        case "restart":
            if caller != nil, !workspace.settings.controlAll {
                return fail("Restarting a server restarts every session there. Run it outside Corral, or allow control of all sessions in Settings › Agents.")
            }
            if let caller, workspace.sessions[caller]?.host == host.id {
                return fail("This session runs on \(host.name): restarting its server would restart it too.")
            }
            guard hosts.state(host.id).isConnected || hosts.awaitsRestart(host.id) else {
                return fail("\(host.name) isn't connected: \(ServersPane.status(hosts.state(host.id)))")
            }
            restartHostServer(host.id)
        default:
            return fail("Unknown action \(action). Use retry or restart.")
        }
        reply(["ok": true, "hosts": [controlHost(host, sessions: openSessionsPerHost()[host.id] ?? 0)]])
        return nil
    }

    /// Open sessions per server (every one running there is in the sidebar, `syncHostSessions`).
    func openSessionsPerHost() -> [UUID: Int] {
        var counts: [UUID: Int] = [:]
        for id in workspace.openSessionsInOrder {
            if let host = workspace.sessions[id]?.host { counts[host, default: 0] += 1 }
        }
        return counts
    }

    func controlHost(_ host: RemoteHost, sessions: Int) -> [String: Any] {
        let state = hosts.state(host.id)
        var h: [String: Any] = ["name": host.name, "target": host.target, "sessions": sessions]
        switch state {
        case .connecting: h["state"] = "connecting"
        case .connected(let info):
            h["state"] = "connected"
            if let os = info.osName { h["os"] = os }
            if let build = info.build { h["build"] = build }
            if info.logoutEnds { h["detail"] = "sessions end when you log out there" }
            if hosts.awaitsRestart(host.id) { h["awaitsRestart"] = true } else if hosts.behind(host.id) { h["behind"] = true }
        case .offline(let why): h["state"] = "offline"; h["detail"] = why
        case .needsLogin(let why): h["state"] = "needs_login"; h["detail"] = why
        case .needsInstall: h["state"] = "needs_install"
        case .needsUpdate:
            h["state"] = "needs_update"
            if hosts.awaitsRestart(host.id) { h["awaitsRestart"] = true }
        case .stopped: h["state"] = "stopped"
        }
        return h
    }

    /// An open session by id or unique id prefix.
    /// `on`: asked from that server, which sees only its own sessions.
    func resolveSession(_ raw: String, on origin: UUID? = nil) -> Result<UUID, ControlError> {
        let wanted = raw.lowercased()
        let matches = workspace.openSessionsInOrder.filter {
            $0.uuidString.lowercased().hasPrefix(wanted) && (origin == nil || workspace.sessions[$0]?.host == origin)
        }
        guard !wanted.isEmpty, let id = matches.first else { return .failure(.init(message: "No open session with id \(raw).")) }
        guard matches.count == 1 else { return .failure(.init(message: "\(raw) matches \(matches.count) sessions: use more of the id.")) }
        return .success(id)
    }

    private func wait(_ request: [String: Any], caller: UUID?, origin: UUID?, reply: @escaping ([String: Any]) -> Void) -> (() -> Void)? {
        let scope: ControlState.Waiter.Scope
        if let raw = request["ids"] as? [String], !raw.isEmpty {
            var ids = Set<UUID>()
            for r in raw {
                switch resolveSession(r, on: origin) {
                case .success(let id): ids.insert(id)
                case .failure(let error):
                    reply(["ok": false, "error": error.message])
                    return nil
                }
            }
            scope = .ids(ids)
        } else if let caller {
            scope = origin.map { .hostChildren(caller, $0) } ?? .children(caller)
        } else {
            reply(["ok": false, "error": "Which sessions? Outside a Corral session, name the ids to wait for."])
            return nil
        }
        let waiter = ControlState.Waiter(scope: scope, final: request["final"] as? Bool == true, reply: reply)
        let watched = workspace.openSessionsInOrder.filter { watches(waiter, $0) }
        guard !watched.isEmpty else {
            reply(["ok": false, "error": "No open sessions to wait for."])
            return nil
        }
        // Something that already happened and wasn't reported yet.
        for id in watched {
            if let token = attention(id), control.delivered[id] != token, takes(waiter, token.state) {
                deliver(id, token)
                reply(controlReport(id))
                return nil
            }
            // An end from before a restart: the session is back (resumed, idle), its last turn's news isn't out yet.
            if attention(id) == nil, let state = workspace.sessions[id]?.unreported {
                setUnreported(nil, for: id)
                var answer = controlReport(id)
                var session = answer["session"] as? [String: Any] ?? [:]
                session["state"] = state
                answer["session"] = session
                answer["screen"] = nil
                if state == "done", let result = controlResult(id) ?? transcriptPath(id).flatMap({ TranscriptTail.lastAssistantText(path: $0) }) {
                    answer["result"] = result
                }
                reply(answer)
                return nil
            }
        }
        control.waiters.append(waiter)
        if let seconds = request["timeout"] as? Double, seconds > 0 {
            let work = DispatchWorkItem { [weak self, weak waiter] in
                guard let self, let waiter, self.control.waiters.contains(where: { $0 === waiter }) else { return }
                self.control.waiters.removeAll { $0 === waiter }
                let open = self.workspace.openSessionsInOrder.filter { self.watches(waiter, $0) }
                waiter.reply(["ok": true, "timeout": true, "sessions": open.compactMap(self.controlSession)])
            }
            waiter.timeout = work
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }
        return { [weak self, weak waiter] in
            guard let waiter else { return }
            waiter.timeout?.cancel()
            self?.control.waiters.removeAll { $0 === waiter }
        }
    }

    /// The prompt a started session gets: the caller's, plus the user's standing addition.
    static func spawnPrompt(_ prompt: String?, settings: AppSettings) -> String? {
        let note = settings.spawnNote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let prompt, settings.spawnNoteOn, !note.isEmpty else { return prompt }
        return prompt + "\n\n" + note
    }

    // MARK: Typing

    /// Ghostty's `text:` binding for `text`: Zig string syntax, every byte outside plain letters,
    /// digits and spaces escaped.
    static func textBinding(_ text: String) -> String {
        var out = "text:"
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: " "):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            default:
                out += String(format: "\\x%02x", byte)
            }
        }
        return out
    }

    /// The setting; the CLI help and the skill name it too (`AgentSkill`, `CorralCLI`).
    static let gateTitle = "Requests that skip permission prompts"
    static let gateHint = "To allow it, change Corral › Settings › Agents › \(gateTitle)."
    static let gatedOff = "Sessions started through corral keep their permission prompts: --command, --env, your own "
        + "applications and agent arguments beyond --permission-mode plan, --append-system-prompt and --effort are off. " + gateHint

    /// Agent options known not to widen what a session may do, and whether each takes a value. Anything
    /// else (another option, a subcommand like `mcp add`) is unchecked and goes through the setting.
    static let checkedOptions: [AgentKind: [String: Bool]] = [
        .claude: ["--permission-mode": true, "--append-system-prompt": true, "--effort": true, "--verbose": false],
        .codex: ["--no-alt-screen": false, "--no-daemon": false, "--search": false,
                 "-m": true, "--model": true, "-i": true, "--image": true,
                 "-a": true, "--ask-for-approval": true, "-s": true, "--sandbox": true],
    ]

    static func checkedArguments(_ args: [String], agent: AgentKind) -> Bool {
        let known = checkedOptions[agent] ?? [:]
        var i = 0
        while i < args.count {
            // `--x=` is an empty value, not a missing one: the next word would be a subcommand.
            let parts = args[i].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let takesValue = known[parts[0]] else { return false }
            var value = parts.count == 2 ? parts[1] : nil
            if takesValue, value == nil {
                guard i + 1 < args.count, !args[i + 1].hasPrefix("-") else { return false }
                i += 1
                value = args[i]
            } else if !takesValue, value != nil {
                return false
            }
            if takesValue, value?.isEmpty != false { return false }
            if ["-a", "--ask-for-approval"].contains(parts[0]), value != "on-request" { return false }
            if ["-s", "--sandbox"].contains(parts[0]), !["read-only", "workspace-write"].contains(value ?? "") { return false }
            if parts[0] == "--permission-mode", !["plan", "default"].contains(value?.lowercased() ?? "") { return false }
            i += 1
        }
        return true
    }

    /// Text for the Ask dialog: line breaks and tabs kept visible, control and direction characters shown
    /// as �, cut at `limit` with what was left out counted.
    static func shown(_ text: String, limit: Int = 600) -> String { BotPrompt.shown(text, limit: limit) }

    /// A session name: one line, no control or direction characters.
    static func plainName(_ name: String) -> String {
        let kept = name.unicodeScalars.map { s -> String in
            switch s.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: return " "
            case .format: return ""
            default: return String(s)
            }
        }.joined()
        return kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Variables `--env` may set: not the ones the shell, the terminal or Corral itself rely on.
    static func settableVariable(_ name: String) -> Bool {
        let upper = name.uppercased()
        let fixed: Set<String> = Set(["PATH", "HOME", "SHELL", "USER", "LOGNAME", "TERM", "TERMINFO", "COLORTERM", "ZDOTDIR",
                                      "PWD", "OLDPWD", "TMPDIR"] + AgentLaunch.inheritedClaudeVariables)
        let prefixes = ["DYLD_", "LD_", "CORRAL_", "GHOSTTY_", "OSC7577", "__CF", "BASH_FUNC_"]
        return CorralCLI.validEnvName(name) && !fixed.contains(upper) && !prefixes.contains { upper.hasPrefix($0) }
    }

    /// `asks` (empty: nothing to ask about) per Settings › Agents › Requests that skip permission prompts: Ask shows
    /// them to the user (Return denies), Allow lets them through, Off never gets here. `always`: shown whatever is set.
    func authorizeSpawn(_ asks: [String], always: [String] = [], caller: UUID?, host: RemoteHost?, completion: @escaping (Bool) -> Void) {
        let gate = workspace.settings.unrestrictedSpawn, lines = always + (gate == .allow ? [] : asks)
        guard !lines.isEmpty else { return completion(true) }
        guard asks.isEmpty || gate != .off, let ui else { return completion(false) }
        let who = caller.flatMap { id in workspace.sessions[id].map { (id, $0) } }
            .map { "A session (\(Self.shown($0.1.displayTitle, limit: 60)), \($0.0.uuidString.prefix(8).lowercased()))" }
            ?? "A script or program"
        let place = host.map { "\n\nOn \(Self.shown($0.name, limit: 60))." } ?? ""
        control.spawnAsking = true
        ui.choose(title: "Allow this?", message: "\(who) wants to:\n\n" + lines.map { "• " + $0 }.joined(separator: "\n\n") + place,
                  buttons: ["Don't Allow", "Allow"]) { [weak self] answer in
            self?.control.spawnAsking = false
            // Turned off while the dialog was up: Off wins.
            completion(answer == 1 && (asks.isEmpty || self?.workspace.settings.unrestrictedSpawn != .off))
        }
    }

    /// A session the user opened (not spawned) is open in that folder, on `host` (nil: this Mac).
    /// An empty path never matches: it would stand for the app's own directory (`/`).
    func userWorks(in cwd: String, on host: UUID? = nil) -> Bool {
        guard cwd.hasPrefix("/") else { return false }
        let want = URL(fileURLWithPath: cwd).standardizedFileURL.path
        return workspace.sessions.values.contains { r in
            r.closedAt == nil && r.host == host && r.spawned != true
                && [r.cwd, r.agentCwd].contains { $0.map { $0.hasPrefix("/") && URL(fileURLWithPath: $0).standardizedFileURL.path == want } == true }
        }
    }

    /// Pause between a typed prompt and its Return, so the agent doesn't read both as one paste.
    static var submitDelay: TimeInterval = TypedMessage.submitDelay

    /// A message, not keys (`TypedMessage.clean`).
    static func messageText(_ text: String) -> String { TypedMessage.clean(text) }

    /// Types into the session's terminal as the user would; with `submit`, Return follows. One at a time
    /// per session: what comes meanwhile waits. False only when it is known not to go in.
    @discardableResult
    func typeText(_ text: String, into id: UUID, submit: Bool, done: @escaping (TypedText.Outcome) -> Void = { _ in }) -> Bool {
        guard let ls = live[id] else { done(.refused); return false }
        ls.typing.append(TypedText(text: text, submit: submit, asked: ls.status.prompt, done: done))
        return ls.typing.count > 1 || typeNext(id, ls)
    }

    /// Types the first of `typing`; the one after it once its Return went in, or the two would merge.
    @discardableResult
    private func typeNext(_ id: UUID, _ ls: LiveSession, waited: Bool = false) -> Bool {
        guard let next = ls.typing.first else { return true }
        // Its Return would answer a prompt that came up since (allow a command, trust a folder, accept a plan):
        // not typed, or left without it.
        func answers() -> Bool {
            guard next.submit, let prompt = ls.status.prompt else { return false }
            return prompt.kind == .permission || prompt != next.asked
        }
        func dropAll() {
            let waiting = ls.typing.dropFirst()
            ls.typing.removeAll()
            next.done(.withheld)
            waiting.forEach { $0.done(.refused) }
        }
        // Several lines go in as one paste, or each newline would submit.
        let payload = next.submit ? TypedMessage.payload(Self.messageText(next.text), bracketedPaste: true) : next.text
        let typed = live[id] === ls && !(waited && answers()) && ls.terminal.perform(binding: Self.textBinding(payload))
        guard typed, next.submit else {
            ls.typing.removeFirst()
            typeNext(id, ls, waited: true)
            next.done(typed ? .sent : .refused)
            return typed
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.submitDelay) { [weak self] in
            guard let self, self.live[id] === ls, !answers(), ls.terminal.perform(binding: "text:\\r") else { return dropAll() }
            next.done(.sent)
            self.apply(.userSubmitted, to: id)
            guard ls.typing.count > 1 else { return ls.typing.removeAll() }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.submitDelay) { [weak self] in
                ls.typing.removeFirst()
                guard let self else { return ls.typing.forEach { $0.done(.refused) } }
                self.typeNext(id, ls, waited: true)
            }
        }
        return true
    }

    /// The last `lines` lines of a screen, without the empty ones below the content. Read from the end: a
    /// scrollback can be huge.
    static func tail(_ screen: String, lines: Int) -> String {
        func trimmed(_ line: Substring) -> Substring {
            var line = line
            while line.unicodeScalars.last?.properties.isWhitespace == true { line.unicodeScalars.removeLast() }
            return line
        }
        var rest = trimmed(screen[...]), found: [Substring] = []
        while found.count < max(1, lines), let end = rest.unicodeScalars.lastIndex(of: "\n") {
            found.append(trimmed(rest[rest.unicodeScalars.index(after: end)...]))
            rest = rest[..<end]
        }
        if found.count < max(1, lines) { found.append(trimmed(rest)) }
        return found.reversed().joined(separator: "\n")
    }
}
