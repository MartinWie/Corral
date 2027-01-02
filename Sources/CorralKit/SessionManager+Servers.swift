import AppKit
import CorralCore
import Synchronization

/// The session server here and on remote hosts: launch, recovery, restarts, host sessions in the sidebar.
extension SessionManager {
    /// Asked once at launch. Sessions running there without an open record (their close never got
    /// through) are ended: nothing could show them again, and they would keep the server running. So
    /// are all of a server speaking another wire version (an update left it running): they resume. In one that only
    /// lacks a feature they go on, but it gets no new ones (`RemoteHost.serves`) until the user restarts it.
    func liveServerSessions() -> Set<UUID> {
        guard let socket = env.serverSocket,
              workspace.settings.keepSessionsRunning || workspace.sessions.values.contains(where: { $0.serverHosted == true })
                || FileManager.default.fileExists(atPath: socket),
              let list = serverSessions(socket) else { return [] }
        // Without the saved sessions every one there looks like an orphan: left running.
        guard stateProblem == nil else { return [] }
        guard list.version == ServerWire.version else {
            // Off now, but a server answered: its sessions are another version's, or lost closes.
            if !list.alive.isEmpty { askServer(["t": "close", "sessions": list.alive.map(\.uuidString)]) }
            return []
        }
        launchInstance = list.instance
        let orphans = list.alive.filter { id in workspace.sessions[id].map { $0.closedAt != nil || $0.serverHosted != true } ?? true }
        if !orphans.isEmpty { askServer(["t": "close", "sessions": orphans.map(\.uuidString)]) }
        let kept = list.alive.subtracting(orphans)
        if let hello = env.serverRequest(socket, ["t": "hello", "version": ServerWire.version]), !RemoteHost.serves(hello) {
            if kept.isEmpty {
                // Nothing to lose: the next session starts the new one.
                _ = env.serverRequest(socket, ["t": "quit"])
                launchInstance = nil
            } else {
                // Once the window is up.
                DispatchQueue.main.async { [weak self] in self?.offerServerRestart(sessions: kept.count) }
            }
        }
        return kept
    }

    private func offerServerRestart(sessions n: Int) {
        ui?.choose(title: "Restart the background server?",
                   message: "It is from an earlier version of Corral. Until it restarts, new sessions end when you quit Corral, and iPhones can't connect to this Mac. "
                       + ServerRestart.text(sessions: n) + " You can also restart it later in Settings › Sessions.",
                   buttons: ["Restart", "Not Now"]) { [weak self] in if $0 == 0 { self?.restartServer() } }
    }

    /// What the server runs; nil when none answers.
    private func serverSessions(_ socket: String) -> (alive: Set<UUID>, instance: String?, version: Int?)? {
        Self.sessionList(env.serverRequest(socket, ["t": "list"]))
    }

    private static func sessionList(_ reply: [String: Any]?) -> (alive: Set<UUID>, instance: String?, version: Int?)? {
        guard let reply, let sessions = reply["sessions"] as? [[String: Any]] else { return nil }
        let alive = Set(sessions.compactMap { s in (s["alive"] as? Bool) == true ? (s["session"] as? String).flatMap(UUID.init) : nil })
        return (alive, reply["instance"] as? String, reply["version"] as? Int)
    }

    /// A request answered off the main thread: the server may be busy sending a long snapshot.
    func askServer(_ message: [String: Any], done: @escaping ([String: Any]?) -> Void = { _ in }) {
        guard let socket = env.serverSocket else { return done(nil) }
        let request = env.serverRequest
        nonisolated(unsafe) let m = message
        env.serverAsync({ request(socket, m) }, done)
    }

    func startServer(_ binary: String, _ socket: String) -> String? {
        // Connected already: no handshake on the main thread for every new session.
        if let sub = subscription, sub.isOpen, sub.serves, !sub.instance.isEmpty { return sub.instance }
        if let instance = env.ensureServer(binary, socket) {
            ensureSubscribed(instance: instance)
            return instance
        }
        Diag.log("Corral: no usable session server, sessions run in the app")
        serverStart = .failed
        return nil
    }

    /// After a failed start: tries again off the main thread (a busy Mac starts it late, an outdated one
    /// may be gone), for the sessions after this one.
    func retryServer() {
        guard serverStart == .failed, workspace.settings.keepSessionsRunning,
              let binary = env.serverBinary, let socket = env.serverSocket else { return }
        serverStart = .retrying
        let ensure = env.ensureServer
        env.serverAsync({ ensure(binary, socket).map { ["instance": $0] } }) { [weak self] found in
            guard let self, self.serverStart == .retrying else { return }
            self.serverStart = found == nil ? .failed : .usable
        }
    }

    /// New sessions go to the server: the setting is on, it is bundled, and the login shell is zsh (the
    /// pane's command can only stand in for what the direct launch runs).
    var usesServer: Bool {
        workspace.settings.keepSessionsRunning && serverStart == .usable && env.serverBinary != nil && env.serverSocket != nil
            && AgentLaunch.supportsDirect(shell: env.loginShell)
    }

    /// The terminal's foreground process: a server session's own (its pane's is the attach client), asked
    /// off the main thread.
    func agentPid(_ id: UUID, _ ls: LiveSession, _ done: @escaping (pid_t) -> Void) {
        guard workspace.sessions[id]?.serverHosted == true else { return done(ls.terminal.foregroundPid) }
        askServer(["t": "foreground", "session": id.uuidString]) { done(pid_t($0?["pid"] as? Int ?? 0)) }
    }

    /// The background commands Claude left running in `id`, where the session runs. On a server: watched
    /// there too (nothing when it can't watch them all; the end then applies at once). nil: no answer.
    func backgroundCommands(_ id: UUID, _ ls: LiveSession, _ done: @escaping ([pid_t]?) -> Void) {
        guard let host = workspace.sessions[id]?.host else {
            return agentPid(id, ls) { [env] in done(env.backgroundShells($0)) }
        }
        hosts.request(host, ["t": "foreground", "session": id.uuidString, "background": true]) { [weak self] reply in
            guard let self, let reply else { return done(nil) }
            let pids = (reply["background"] as? [Int] ?? []).compactMap(pid_t.init(exactly:))
            guard !pids.isEmpty else { return done([]) }
            self.hosts.request(host, ["t": "watch", "pids": pids.map(Int.init)]) { reply in
                guard let reply else { return done(nil) }
                done(reply["t"] as? String == "watching" && reply["refused"] == nil ? pids : [])
            }
        }
    }

    /// A command `host` watches for us ended.
    func hostGone(_ pid: pid_t, on host: UUID) {
        for (id, hold) in backgroundHolds where hold.remote.contains(pid) && workspace.sessions[id]?.host == host { backgroundExited(id) }
    }

    /// Watches end with the connection: asked again on the next one.
    func recheckHolds(on host: UUID) {
        for id in backgroundHolds.keys where workspace.sessions[id]?.host == host { backgroundExited(id) }
    }

    /// When a server session's pane ends, the session may still run there: its client was dropped, or
    /// the server quit or crashed. Attach again or resume; false when it ended (closes as usual). Bounded:
    /// a pane that keeps ending closes after `serverRecoveryLimit` tries in 30 s.
    /// The server is asked off the main thread; the ended pane stays until it answers.
    func recoverServerPane(_ id: UUID, _ terminal: TerminalSurface) -> Bool {
        guard !terminating, let record = workspace.sessions[id], record.serverHosted == true,
              env.serverSocket != nil, allowRecovery(id) else { return false }
        askServer(["t": "list"]) { [weak self, weak terminal] reply in
            guard let self, !self.terminating, let terminal, let ls = self.live[id], ls.terminal === terminal,
                  let record = self.workspace.sessions[id] else { return }
            let list = Self.sessionList(reply)
            // Answered by the instance it runs in: still there (attach again) or ended (close).
            if let list, list.instance != nil, list.instance == ls.run.serverInstance {
                guard list.alive.contains(id) else {
                    self.apply(.processExited, to: id)
                    return self.close(id)
                }
                let status = ls.status
                self.spawn(record, input: nil, resuming: true, attachOnly: true).status = status
            } else {
                // Its server is gone (crashed, quit, or replaced by another), the session with it: resume,
                // as at launch.
                let previous = ls.status
                self.resumeAgain(record, showing: previous)
            }
            self.paneReplaced(id)
        }
        return true
    }

    /// A host's pane ended: its session may still run there (the connection was replaced, the pane was
    /// dropped). Attached again while it runs; started (or its agent resumed) when the host can't say or
    /// it ended with its agent running: the host only starts a session it doesn't have. Gives up like
    /// `recoverServerPane`, closing it here only: a local hiccup never ends a session on its host.
    func recoverRemotePane(_ id: UUID, _ terminal: TerminalSurface) -> Bool {
        guard !terminating, let host = workspace.sessions[id]?.host else { return false }
        guard workspace.settings.hosts.contains(where: { $0.id == host }), allowRecovery(id) else {
            if workspace.settings.hosts.contains(where: { $0.id == host }) { parked[id] = .gaveUp }
            close(id, endingOnHost: false)
            return true
        }
        recoverRemotePane(id, terminal, on: host, retried: false)
        return true
    }

    func recoverRemotePane(_ id: UUID, _ terminal: TerminalSurface, on host: UUID, retried: Bool) {
        hosts.request(host, ["t": "list"]) { [weak self] reply in
            guard let self, !self.terminating, let ls = self.live[id], ls.terminal === terminal,
                  let record = self.workspace.sessions[id] else { return }
            let alive = (reply?["sessions"] as? [[String: Any]])?.contains {
                $0["session"] as? String == id.uuidString && $0["alive"] as? Bool == true
            }
            // No answer: a shell may just have exited; ask once more before starting it again.
            if alive == nil, !record.agentRunning, !retried {
                DispatchQueue.main.asyncAfter(deadline: .now() + self.remoteRetryDelay) { [weak self] in
                    guard let self, self.live[id]?.terminal === terminal else { return }
                    self.recoverRemotePane(id, terminal, on: host, retried: true)
                }
                return
            }
            let previous = ls.status
            let resumesAgent = ls.run.resumesAgent
            ls.run.resumesAgent = false
            if resumesAgent, alive != true, record.agent != .shell {
                self.workspace.sessions[id]?.agentRunning = true
                let record = self.workspace.sessions[id] ?? record
                self.resumeAgain(record, showing: previous)
            } else if alive == true {
                self.noteInstance(id, on: host)
                self.spawn(record, input: nil, resuming: true, attachOnly: true).status = previous
            } else if alive == nil || record.agentRunning {
                self.resumeAgain(record, showing: previous)
            } else if self.lostWithServer(record) {
                // It went with the host's old server: a shell where it was (an agent that had already
                // exited isn't started again, as after any shell exit).
                if let cwd = previous.cwd, !cwd.isEmpty { self.workspace.sessions[id]?.cwd = cwd }
                self.spawn(self.workspace.sessions[id] ?? record, input: nil, resuming: false)
                self.scheduleSave()
            } else {
                self.apply(.processExited, to: id)
                self.close(id, endingOnHost: false)
                return
            }
            self.paneReplaced(id)
        }
    }

    /// Records the host's current server as `id`'s, or none while it's out of reach: a stale one would
    /// make a shell that exits look lost with a server.
    func noteInstance(_ id: UUID, on host: UUID) {
        let now = hosts.state(host).info?.instance
        guard workspace.sessions[id] != nil, workspace.sessions[id]?.hostInstance != now else { return }
        workspace.sessions[id]?.hostInstance = now
        scheduleSave()
    }

    /// The host runs another server than the one `record` was seen in.
    private func lostWithServer(_ record: SessionRecord) -> Bool {
        guard let host = record.host, let seen = record.hostInstance, case .connected(let info) = hosts.state(host) else { return false }
        return info.instance != seen
    }

    /// What runs on `host` comes into the sidebar: each session there that Corral doesn't list (another
    /// Mac started it, or it's from before) is listed and attached, one closed here but still running
    /// there is reopened. Records which server the open ones run in (`lostWithServer`).
    /// `once`: skipped while an earlier one waits (hooks of an unlisted session come in bursts).
    func syncHostSessions(_ host: UUID, once: Bool = false) {
        guard case .connected(let info) = hosts.state(host), !(once && hostSyncing.contains(host)) else { return }
        if once { hostSyncing.insert(host) }
        let instance = info.instance
        hosts.request(host, ["t": "list"]) { [weak self] reply in
            if once { self?.hostSyncing.remove(host) }
            guard let self, !self.terminating, case .connected(let now) = self.hosts.state(host), now.instance == instance,
                  let listed = reply?["sessions"] as? [[String: Any]] else { return }
            // Replies come in order: a close sent before this answer still counts as leaving.
            let closing = self.hosts.leaving(host)
            // A sandbox adds none: what Corral didn't start there, or closed, stays away.
            let adds = !self.isSandbox(host)
            var changed = false, added = false
            // Each listed one becomes a terminal here: a host (or a broken one) can't flood the app with them.
            for s in listed.prefix(64) where s["alive"] as? Bool == true {
                guard let id = (s["session"] as? String).flatMap(UUID.init(uuidString:)), !closing.contains(id) else { continue }
                if let r = self.workspace.sessions[id] {
                    guard r.host == host else { continue }
                    if r.closedAt != nil {
                        guard adds, self.parked[id] != .gaveUp else { continue }
                        self.workspace.reopen(id)
                        guard let reopened = self.workspace.sessions[id] else { continue }
                        self.noteInstance(id, on: host)
                        self.spawn(reopened, input: nil, resuming: true, attachOnly: true)
                        self.detectForeground(id)
                        changed = true
                        added = true
                    } else if self.live[id] != nil, r.hostInstance != instance {
                        self.workspace.sessions[id]?.hostInstance = instance
                        changed = true
                    }
                } else if adds, s["bot"] as? Bool != true {
                    // A bot's comes with what its server did (`BotServers`).
                    self.adoptHostSession(id, on: host, cwd: s["cwd"] as? String ?? "", command: s["command"] as? String ?? "")
                    added = true
                }
            }
            if changed { self.scheduleSave() }
            if added { self.emit(.structure) }
        }
    }

    /// Lists a session found running on `host` and attaches to it, in a folder bound to the host, else
    /// at the top level of its device group.
    private func adoptHostSession(_ id: UUID, on host: UUID, cwd: String, command: String) {
        let folder = hostFolder(host)
        var record = SessionRecord(id: id, cwd: cwd, agent: Self.agent(running: command))
        record.host = host
        workspace.addSession(record, in: folder, at: nil)
        noteInstance(id, on: host)
        spawn(record, input: nil, resuming: true, attachOnly: true)
        detectForeground(id)
        scheduleSave()
    }

    /// The first folder bound to `host` in sidebar order, top level first.
    private func hostFolder(_ host: UUID) -> UUID? {
        func folders(_ items: [TreeItem]) -> [UUID] {
            items.flatMap { item -> [UUID] in
                guard case .folder(let id, let c) = item else { return [] }
                return [id] + folders(c)
            }
        }
        let top = workspace.children(of: nil).compactMap { item -> UUID? in
            if case .folder(let id, _) = item { return id }
            return nil
        }
        return (top + folders(workspace.children(of: nil))).first { workspace.folders[$0]?.host == host }
    }

    /// The agent a host session was started with, from its command (the host's foreground check corrects it).
    static func agent(running command: String) -> AgentKind {
        let words = command.split(whereSeparator: { " '\";|&".contains($0) }).map { $0.split(separator: "/").last.map(String.init) ?? "" }
        return AgentKind.allCases.first { kind in kind.launchCommand.map { words.contains($0) } ?? false } ?? .shell
    }

    /// At most `serverRecoveryLimit` recoveries of a session's pane in `recoveryWindow`.
    private func allowRecovery(_ id: UUID) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let recent = (live[id]?.run.recoveries ?? []).filter { now - $0 < recoveryWindow }
        guard recent.count < Self.serverRecoveryLimit else { return false }
        live[id]?.run.recoveries = recent + [now]
        return true
    }

    /// Sessions given up on, whose host `where` names, may be opened by `syncHostSessions` again.
    func retryGivenUp(where back: (UUID) -> Bool) {
        parked = parked.filter { $0.value != .gaveUp || workspace.sessions[$0.key]?.host.map { !back($0) } ?? false }
    }

    private func paneReplaced(_ id: UUID) {
        emit(.structure)
        if let owner = layoutOwnerOf[id] { emit(.panes(owner)) }
        if workspace.selected == id { select(id) }
    }

    static let serverRecoveryLimit = 3
    static let keptResumed: Set<Activity> = [.done, .error]
    static let keptAttached: Set<Activity> = [.done, .error, .working, .needsInput]

    /// The server's sessions send their hooks to it (`serverPane`); they come here through this
    /// connection, first the ones held while no app was connected. One per server run: `instance`
    /// (when known) replaces a connection to an earlier run.
    func ensureSubscribed(instance: String? = nil) {
        if let sub = subscription, sub.isOpen, instance == nil || sub.instance == instance { return }
        subscription?.close()
        guard let socket = env.serverSocket else { return }
        subscription = env.serverSubscribe(socket) { [weak self] message, held in
            guard let self else { return }
            self.handleHook(message, held: held)
        }
        if subscription != nil { phonesServerConnected() }
        // A phone's request through this Mac's server; answered on the same connection.
        subscription?.onPush = { [weak self, weak sub = subscription] m in
            guard let self else { return }
            if m["t"] as? String == "push-offer", let n = m["push"] as? Int, self.push.takes { sub?.send(["t": "push-taken", "push": n]) }
            if m["t"] as? String == "push-sent", let what = m["collapse"] as? String { self.push.toldElsewhere(what, m["said"] as? String) }
            guard let n = m["phone"] as? Int else { return }
            self.phoneRequest(m["request"] as? [String: Any] ?? [:], from: nil, phone: (m["by"] as? String).flatMap(UUID.init(uuidString:)), restricted: m["restricted"] as? Bool != false, chats: m["reach"] as? String == "chats") { reply in
                sub?.send(["t": "phoneReply", "phone": n, "reply": reply])
            }
        }
        // Dropped by a server that still runs: back after a moment (a gone one answers nothing).
        subscription?.onClose = { [weak self] in
            // An outdated one that ended makes room for the new one; still there, the next start says so.
            self?.serverStart = .usable
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let self, !self.terminating else { return }
                self.ensureSubscribed()
            }
        }
    }

    /// Starts `record` again (its agent resumed, a shell fresh), keeping what it showed.
    func resumeAgain(_ record: SessionRecord, showing previous: LiveStatus) {
        var record = record
        let (input, resuming) = restartInput(&record)
        carryOver(previous, to: spawn(record, input: input, resuming: resuming))
        bots.sessionRestarted(record.id)
    }

    /// A resume (no attach) shows how the session's last turn ended and whether it was looked at, as
    /// after a relaunch.
    private func carryOver(_ previous: LiveStatus, to ls: LiveSession) {
        ls.status.unread = previous.unread
        guard previous.agent != .shell, Self.keptResumed.contains(previous.activity) else { return }
        ls.status.restore(previous.activity)
    }

    /// A session whose processes end with the app: the server's sessions and Claude's background jobs
    /// (the pane only views one) keep running.
    func endsWithApp(_ id: UUID) -> Bool {
        guard let r = workspace.sessions[id] else { return false }
        return r.serverHosted != true && r.bgJobId == nil && r.host == nil
    }

    /// Working or waiting agents that quitting stops.
    var busyStoppedByQuit: Int {
        live.filter { id, ls in (ls.status.activity == .working || ls.status.activity == .needsInput) && endsWithApp(id) }.count
    }

    /// What Settings shows: the server's session count and memory, and whether it is too old for new sessions; nil when none runs.
    func serverState(_ done: @escaping ((sessions: Int, memoryMB: Double, outdated: Bool)?) -> Void) {
        askServer(["t": "hello", "version": ServerWire.version]) { hello in
            done(hello.map { ($0["sessions"] as? Int ?? 0, $0["memory"] as? Double ?? 0, !RemoteHost.serves($0)) })
        }
    }

    /// Settings › Restart: the server ends with its sessions; their panes resume them (in a new one
    /// while the setting is on).
    func restartServer(done: @escaping () -> Void = {}) {
        askServer(["t": "quit"]) { [weak self] _ in
            // One too old took no new sessions: the next one does.
            self?.serverStart = .usable
            done()
        }
    }

    /// The setting turned off and the user chose to end them: the server's sessions end and continue
    /// in the app (agents resumed from their conversation, shells fresh).
    func endServerSessions() {
        let hosted = serverSessionsLive
        guard !hosted.isEmpty, !usesServer else { return }
        // Panes first: an attach client that exits on its own (its session ended) queues a child-exited
        // message, which closed replacement panes reusing its surface's address (fixed in Ghostty too).
        for id in hosted { live[id]?.terminal.destroy() }
        askServer(["t": "close", "sessions": hosted.map(\.uuidString)])
        for id in hosted {
            guard let record = workspace.sessions[id], let previous = live[id]?.status else { continue }
            live[id]?.run.serverInstance = nil
            resumeAgain(record, showing: previous)
        }
        emit(.structure)
        for owner in Set(hosted.compactMap { layoutOwnerOf[$0] }) { emit(.panes(owner)) }
        if let sel = workspace.selected, hosted.contains(sel) { select(sel) }
    }

    /// Quitting with End Sessions: the server goes with its sessions (`quit`), so the next start resumes them
    /// in a fresh one, of the version just installed (their records stay open). Closing them alone left an
    /// old server running for the relaunch.
    func endBackgroundSessionsForQuit() {
        guard !serverSessionsLive.isEmpty, let socket = env.serverSocket else { return }
        _ = env.serverRequest(socket, ["t": "quit"])
    }

    // MARK: Undo Close

    /// A closed agent session in this Mac's server keeps running for the set minutes (interrupted if it
    /// was working), so Undo Close attaches to it instead of resuming. False: close it now.
    private func holdClose(_ id: UUID, _ ls: LiveSession) -> Bool {
        let minutes = workspace.settings.undoCloseMinutes
        guard minutes > 0, !terminating, let r = workspace.sessions[id], r.host == nil, r.agent != .shell,
              !missingTranscript(r) else { return false }
        if ls.status.activity == .working { askServer(["t": "interrupt", "session": id.uuidString]) }
        parked[id] = .held(until: Date().addingTimeInterval(TimeInterval(minutes * 60)), instance: ls.run.serverInstance)
        scheduleHeldCloses()
        return true
    }

    /// Held and still running in the server: no longer held, the caller attaches (`instance`: where it runs).
    private func takeHeldClose(_ id: UUID) -> (attaches: Bool, instance: String?) {
        guard case .held(_, let instance)? = parked[id] else { return (false, nil) }
        parked[id] = nil
        scheduleHeldCloses()
        guard let socket = env.serverSocket, let list = serverSessions(socket) else { return (false, nil) }
        return (list.alive.contains(id), instance)
    }

    /// Ends held sessions: `ids`, or the ones past their time (nil).
    func endHeldCloses(_ ids: [UUID]? = nil, now: Date = Date()) {
        let due = ids?.filter(isHeld) ?? heldCloses.filter { $0.value <= now }.map(\.key)
        guard !due.isEmpty else { return }
        for id in due { parked[id] = nil }
        askServer(["t": "close", "sessions": due.map(\.uuidString)])
        scheduleHeldCloses()
    }

    /// Quitting: held sessions end with the app either way (they were closed).
    func endHeldClosesForQuit() {
        let held = Array(heldCloses.keys)
        guard !held.isEmpty, let socket = env.serverSocket else { return }
        _ = env.serverRequest(socket, ["t": "close", "sessions": held.map(\.uuidString)])
        for id in held { parked[id] = nil }
        scheduleHeldCloses()
    }

    private func scheduleHeldCloses() {
        heldCloseTimer?.cancel()
        heldCloseTimer = nil
        guard let next = heldCloses.values.min() else { return }
        let work = DispatchWorkItem { [weak self] in self?.endHeldCloses() }
        heldCloseTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, next.timeIntervalSinceNow), execute: work)
    }

    func setUndoCloseMinutes(_ minutes: Int) { update(\.undoCloseMinutes, minutes) { if minutes == 0 { endHeldCloses(Array(heldCloses.keys)) } } }

    func setBotAccess(_ access: BotAccess) { update(\.botAccess, access) }
    func setBotsWrite(_ on: Bool) {
        update(\.botsWrite, on)
        bots.servers.changed()
    }
    func setBotHost(_ host: UUID?) { update(\.botHost, host) }

    func setAskOnQuit(_ on: Bool) { update(\.askOnQuit, on) }

    func setAppIcons(_ on: Bool) { update(\.appIcons, on) }

    /// Settings › General › Sidebar position, View › Sidebar on Right: every main window follows.
    func setSidebarOnRight(_ on: Bool) { update(\.sidebarOnRight, on) }

    func setAppIcon(_ icon: String?) {
        guard icon != workspace.settings.appIcon else { return }
        update(\.appIcon, icon)
        showAppIcon()
    }

    func showAppIcon() { env.setAppIcon(MainActor.assumeIsolated { DockIcon.image(workspace.settings.appIcon) }) }

    func setMenuBarIcon(_ on: Bool) { update(\.menuBarIcon, on) }

    func setKeepSessionsRunning(_ on: Bool) { update(\.keepSessionsRunning, on) { serverStart = .usable } }

    /// What a pane runs for a session in the server: the attach client, starting `command` there first
    /// unless the session already runs. Ghostty doesn't see zsh in this command, so its zsh integration
    /// (what its own spawn sets for a zsh command) comes along in the environment.
    func serverPane(_ spec: inout LaunchSpec, session: UUID, command: String?) {
        guard let binary = env.serverBinary, let socket = env.serverSocket else { return }
        var pane = "\(shellQuote(binary)) attach --socket \(shellQuote(socket)) --session \(session.uuidString)"
        if let command { pane += " --spawn -- " + shellQuote(command) }
        spec.command = pane
        spec.initialInput = nil
        // Its hooks go to the server, which holds them while Corral is closed.
        spec.env["CORRAL_SOCKET"] = ServerWire.hookPath(forSocket: socket)
        let process = ProcessInfo.processInfo.environment
        if let resources = process["GHOSTTY_RESOURCES_DIR"] {
            if let old = process["ZDOTDIR"] { spec.env["GHOSTTY_ZSH_ZDOTDIR"] = old }
            spec.env["ZDOTDIR"] = resources + "/shell-integration/zsh"
        }
    }

    /// A host's session: the pane attaches through the host's relay (`HostManager`), and unless it only
    /// attaches, the host starts the session if it isn't there yet, with its own terminal environment,
    /// in the session's directory there (home when none) and its hooks going to its server.
    func remotePane(_ spec: inout LaunchSpec, host: UUID, record: SessionRecord, resuming: Bool, attachOnly: Bool) {
        spec.confined = isSandbox(host)
        spec.initialInput = nil
        spec.env = [:]
        guard let binary = env.serverBinary else {
            spec.command = "printf '%s\\n' 'This build of Corral runs outside its app and can'\\''t reach hosts.'; exec cat >/dev/null"
            return
        }
        // Wanted there: a close still waiting for the host must not end it.
        hosts.cancelClose(record.id, on: host)
        let waits = sandboxes.sleeps(host)
        sandboxes.need(host)
        var pane = waits ? "printf '%s\\n' \(shellQuote("Starting \(Sandbox.clip(serverName(host), 60))…")); " : ""
        pane += "\(shellQuote(binary)) attach --socket \(shellQuote(hosts.relayPath(host))) --session \(record.id.uuidString) --wait"
        if !attachOnly {
            pane += " --terminal"
            let dir = record.launchDirectory(resuming: resuming)
            if !dir.isEmpty { pane += " --cwd " + shellQuote(dir) }
            if let command = spec.command { pane += " --spawn -- " + shellQuote(command) }
        }
        // `--env` values reach the host's server in the spawn (the attach client reads them), not in argv.
        let vars = launchVariables(record, classic: false)
        if !attachOnly, !vars.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: vars) {
            spec.env[ServerWire.spawnEnvVariable] = String(decoding: data, as: UTF8.self)
        }
        spec.command = pane
    }

    /// Starts queued sessions: agent resumes while fewer than `restoreConcurrency` are launching,
    /// plain shells (cheap, nothing to replay) right away.
    func pumpRestores() {
        for id in pendingRestore {
            // Started meanwhile, with the session whose card it shares.
            guard case .queued(let attaches)? = parked[id], awaitsFolder(id) == nil, !sandboxes.sleeps(workspace.sessions[id]?.host) else { continue }
            // One still running in the server only attaches: nothing to replay, nothing to wait for.
            let resumes = !attaches && workspace.sessions[id]?.restoreInput != nil && AgentLaunch.supportsDirect(shell: env.loginShell)
            if !resumes || launchingCount < env.restoreConcurrency { restore(id) }
        }
    }

    /// The folder a queued session's agent can't read yet: started there it would quit at once.
    func awaitsFolder(_ id: UUID) -> String? {
        guard !blockedFolders.isEmpty, case .queued(attaches: false)? = parked[id], let r = workspace.sessions[id],
              r.host == nil, r.restoreInput != nil else { return nil }
        let dir = r.launchDirectory(resuming: true)
        return blockedFolders.contains(dir) ? dir : nil
    }

    /// At the start, before anything resumes: which folders are blocked. Off the main thread, since a read
    /// may also hang (a volume that is gone); what doesn't answer at once counts as blocked until it does.
    func lookAtFolders() {
        blockedFolders = Set(pendingRestore.compactMap { id in
            guard case .queued(attaches: false)? = parked[id], let r = workspace.sessions[id], r.host == nil, r.restoreInput != nil else { return nil }
            return r.launchDirectory(resuming: true)
        })
        guard !blockedFolders.isEmpty else { return }
        let open = Mutex<Set<String>>([]), answers = DispatchGroup()
        for dir in blockedFolders {
            answers.enter()
            look(at: dir) { blocked in
                if !blocked { open.withLock { _ = $0.insert(dir) } }
                answers.leave()
            }
        }
        _ = answers.wait(timeout: .now() + 0.25)
        blockedFolders.subtract(open.withLock { $0 })
        recheckFolders()
    }

    /// One look per folder at a time, each on its own: one that hangs holds up no other.
    private func look(at dir: String, _ answered: @escaping @Sendable (Bool) -> Void = { _ in }) {
        guard folderLooks.insert(dir).inserted else { return }
        let isBlocked = env.folderBlocked
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let blocked = isBlocked(dir)
            answered(blocked)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.folderLooks.remove(dir)
                if !blocked, !self.terminating { self.foldersOpened([dir]) }
            }
        }
    }

    /// Looks again for a while (macOS doesn't say when the user answered): after the start, when Corral comes
    /// forward and when a waiting session is selected.
    func recheckFolders() {
        guard !blockedFolders.isEmpty else { return }
        folderLooksLeft = env.folderLooks
        lookAgain()
    }

    private func lookAgain() {
        guard !terminating, !blockedFolders.isEmpty, folderLooksLeft > 0 else { return }
        folderLook.run(after: env.folderLookInterval) { [weak self] in
            guard let self else { return }
            // Only those a session still waits for.
            self.blockedFolders = Set(self.pendingRestore.compactMap(self.awaitsFolder))
            self.folderLooksLeft -= 1
            for dir in self.blockedFolders { self.look(at: dir) }
            self.lookAgain()
        }
    }

    private func foldersOpened(_ dirs: Set<String>) {
        guard !dirs.isDisjoint(with: blockedFolders) else { return }
        blockedFolders.subtract(dirs)
        let shown = workspace.selected.flatMap { isPendingRestore($0) && awaitsFolder($0) == nil ? $0 : nil }
        if let shown { restore(shown) }
        pumpRestores()
        if shown != nil { emit(.selection) }
    }

    /// The user starts what waits for `id`'s folder although Corral can't read it.
    func startAnyway(_ id: UUID) {
        guard let dir = awaitsFolder(id) else { return }
        foldersOpened([dir])
    }

    func restore(_ id: UUID) {
        guard case .queued(let attach)? = parked[id], awaitsFolder(id) == nil else { return }
        parked[id] = nil
        guard live[id] == nil, var record = workspace.sessions[id], record.closedAt == nil else { return }
        let (input, resuming) = attach ? (nil, true) : restartInput(&record)
        let ls = spawn(record, input: input, resuming: resuming, attachOnly: attach)
        // What it showed when Corral quit (finished, failed, waiting), until it does something new.
        if resuming, let last = record.lastActivity, (attach ? Self.keptAttached : Self.keptResumed).contains(last) {
            ls.status.restore(last, detail: record.lastDetail)
            ls.status.unread = record.lastUnread == true
            if attach || record.host != nil, record.lastHeld == true { holdAgain(id) }
        }
        // Used once: a crash later must not bring back this quit's state (a clean quit saves anew).
        if record.lastActivity != nil || record.lastUnread != nil {
            workspace.sessions[id]?.lastActivity = nil
            workspace.sessions[id]?.lastUnread = nil
            workspace.sessions[id]?.lastDetail = nil
            workspace.sessions[id]?.lastHeld = nil
            scheduleSave()
        }
        // Into the window now (hidden, at its real size): replaying at a default size would redraw
        // the whole transcript again when it is first shown.
        emit(.structure)
        // Sessions sharing a card start together, so the card never shows with a hole.
        if let owner = layoutOwnerOf[id], let layout = paneLayouts[owner] {
            for other in layout.leaves where live[other] == nil && isPendingRestore(other) { restore(other) }
            emit(.panes(owner))
        }
    }

    /// Bounded probe, the one exception to "no polling": libghostty's Metal renderer has no output
    /// callback, so a launching terminal's screen is checked every `launchProbeInterval`, only while
    /// some session is launching, each for at most `launchProbeCap`. One-shot, re-armed per tick.
    func scheduleLaunchProbe() {
        guard !terminating, live.values.contains(where: { $0.launch != nil }) else { return }
        launchProbe.run(after: env.launchProbeInterval) { [weak self] in
            guard let self else { return }
            self.probeLaunches()
        }
    }

    /// Fresh starts show on their first output. Resumes and attaches replay a transcript (drawn top
    /// to bottom, slowly when several start together): their cover stays until the screen has been
    /// unchanged for `launchSettleTicks` probes, so the finished screen appears at once.
    func probeLaunches(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !terminating else { return }
        for (id, ls) in live {
            guard let l = ls.launch else { continue }
            let replays = l.kind != .starting
            if now - l.started >= (replays ? env.launchResumeCap : env.launchProbeCap) { launchReady(id); continue }
            let screen = ls.terminal.viewportText()
            guard Self.hasVisibleText(screen) else { continue }
            guard replays else { launchReady(id); continue }
            let h = screen.hashValue
            ls.launch?.stableTicks = h == l.lastScreen ? l.stableTicks + 1 : 0
            ls.launch?.lastScreen = h
            if (ls.launch?.stableTicks ?? 0) >= env.launchSettleTicks { launchReady(id) }
        }
        scheduleLaunchProbe()
    }

    /// Claude sessions saved without their conversation's id (started before the status hooks were
    /// installed, or `claude` typed by hand without them) get it back from the conversation that has
    /// the session's title, when exactly one has it and no other session holds that id. They resume.
    func recoverSessionIds() {
        var held = Set(workspace.sessions.values.filter { $0.host == nil && $0.agent == .claude }.compactMap(\.agentSessionId))
        for id in workspace.openSessionsInOrder {
            guard var r = workspace.sessions[id], r.agent == .claude, r.agentSessionId == nil, r.bgJobId == nil, r.host == nil else { continue }
            let titles = [r.customName, r.autoTitle].compactMap { $0 }
            guard let found = titles.firstMap(index.claudeSession(titled:)),
                  !held.contains(found.sessionId) else { continue }
            r.agentSessionId = found.sessionId
            r.agentCwd = found.cwd.isEmpty ? r.cwd : found.cwd
            r.agentRunning = true
            workspace.sessions[id] = r
            held.insert(found.sessionId)
            scheduleSave()
        }
    }

    /// Names given inside the agents (Claude's /rename, PI's session name) follow into the sidebar: the
    /// rename lands in the transcript, FSEvents re-index it, this runs after every refresh.
    func syncAgentNames(for only: [UUID]? = nil, completion: (() -> Void)? = nil) {
        var ids: [String: [UUID]] = [:]
        func collect(_ r: SessionRecord) {
            guard r.agent == .claude || r.agent == .pi, let key = r.searchKey else { return }
            ids[key, default: []].append(r.id)
        }
        if let only { only.compactMap { workspace.sessions[$0] }.forEach(collect) }
        else { workspace.sessions.values.forEach(collect) }
        guard !ids.isEmpty else { completion?(); return }
        index.agentTitles(keys: Set(ids.keys)) { [weak self] names in
            guard let self, let names else { completion?(); return }
            self.applyAgentTitles(names, to: ids)
            completion?()
        }
    }

    /// Only what changed since the last look: this runs after every index refresh, over every saved session.
    func applyAgentTitles(_ all: [String: SearchIndex.AgentTitle], to ids: [String: [UUID]]) {
        let names = all.filter { key, title in
            (ids[key] ?? []).contains { id in
                guard let last = appliedTitles[id], last.key == key, last.title == title else { return true }
                // Reset since (another conversation and back), or not the one applied.
                return workspace.sessions[id].map { $0.agentName != title.name } ?? false
            }
        }
        for (key, title) in names { for id in ids[key] ?? [] { appliedTitles[id] = (key, title) } }
        if appliedTitles.count > workspace.sessions.count { appliedTitles = appliedTitles.filter { workspace.sessions[$0.key] != nil } }
        guard !names.isEmpty else { return }
        var changed = false
        // A new name another conversation has too was inherited (a Claude background job's), not a rename.
        var named: [String: Set<String>] = [:]
        for r in workspace.sessions.values {
            if let name = r.agentName, !name.isEmpty, let key = r.searchKey { named[name, default: []].insert(key) }
        }
        for (key, title) in names where !title.name.isEmpty {
            for id in ids[key] ?? [] {
                guard let r = workspace.sessions[id], r.searchKey == key, r.agentName != nil, r.agentName != title.name else { continue }
                named[title.name, default: []].insert(key)
            }
        }
        for (key, title) in names {
            // A record may have moved to another conversation meanwhile.
            for id in ids[key] ?? [] {
                guard let r = workspace.sessions[id], r.searchKey == key else { continue }
                let shared = named[title.name, default: []].subtracting([key]).count > 0
                let name = isSandbox(workspace.sessions[id]?.host) ? Sandbox.clip(title.name, Sandbox.maxName) : title.name
                if workspace.setAgentName(name, for: id, keepsCustomName: shared) { changed = true }
                guard r.agent == .pi, r.host == nil else { continue }
                let line = title.firstPrompt?.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
                let fallback = line.isEmpty ? nil : (line.count > 64 ? String(line.prefix(63)) + "…" : line)
                if r.promptTitle != fallback {
                    workspace.sessions[id]?.promptTitle = fallback
                    changed = true
                }
            }
        }
        if changed {
            emit(.structure)
            scheduleSave()
        }
    }

    /// After a restart (Corral's or its server's): the agent resumed, else a program that told how to start
    /// it again (and is trusted) does, in its directory.
    func restartInput(_ record: inout SessionRecord) -> (input: String?, resuming: Bool) {
        let (input, resuming) = relaunch(record, input: record.restoreInput)
        guard input == nil, let command = resumable(record) else { return (input, resuming) }
        if let dir = command.cwd { record.cwd = dir }
        return (ProgramResume.line(command), false)
    }

    /// What a restored or reopened session runs: its resume command, or for a Claude session that never
    /// wrote its conversation (opened, nothing typed) a fresh start under the same id, since resuming
    /// it would only print "No conversation found".
    func relaunch(_ record: SessionRecord, input: String?) -> (input: String?, resuming: Bool) {
        if input != nil, record.bgJobId == nil, let sid = record.agentSessionId, missingTranscript(record),
           record.agent == .claude, let fresh = record.agent.startInput(sessionId: sid, model: record.model, extra: record.extra ?? []) {
            return (fresh, false)
        }
        return (input, input != nil)
    }

    static func hasVisibleText(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    /// Where a new session starts: its sidebar folder and place, its server (nil: this Mac) and directory
    /// ("" on a server: its home). `host`: asked for (`.some(nil)`: this Mac), else the folder's. A path
    /// given with a folder's server is this Mac's (a search hit, a caller's): home there, unless `anywhere`
    /// (an application's own directory, `~` resolved where it runs). `located`: something said where.
    func startPlace(_ agent: AgentKind, folder: UUID??, cwd: String?, host: UUID??, anywhere: Bool = false)
        -> (folder: UUID?, index: Int?, host: UUID?, directory: String, located: Bool) {
        let placed = workspace.placement(for: agent, folder: folder, cwd: nil, currentDirectory: nil, home: "")
        let folderHost = placed.folder.flatMap { workspace.folders[$0]?.host }
        let wanted = host ?? folderHost
        // A build without the server binary can't reach hosts.
        let server = env.serverBinary == nil ? nil : wanted.flatMap { h in workspace.settings.hosts.contains { $0.id == h } ? h : nil }
        if let server {
            return (placed.folder, placed.index, server, server == host.flatMap({ $0 }) || anywhere ? cwd ?? "" : "", true)
        }
        // A server folder's directory is a path there.
        let set = cwd.map { anywhere ? TerminalEnvironment.resolve($0, home: NSHomeDirectory()) : $0 }
            ?? (folderHost == nil ? workspace.directory(forFolder: placed.folder) : nil) ?? workspace.defaults(for: agent).directory
        return (placed.folder, placed.index, nil, set ?? currentDirectory ?? NSHomeDirectory(), set != nil)
    }

    /// `model`: nil starts on the agent's standard tier from Settings (if any). `prompt` and `extra`
    /// go on the agent's command line. `application`: a non-agent application it runs (its icon; its
    /// directory goes as `cwd`). Returns the new session's id.
    @discardableResult
    func newSession(agent: AgentKind, cwd: String? = nil, folder: UUID?? = nil, title: String = "",
                    input: String? = nil, agentSessionId: String? = nil, bgJobId: String? = nil,
                    model: String? = nil, prompt: String? = nil, extra: [String] = [], parent: UUID? = nil,
                    name: String? = nil, spawned: Bool = false, select: Bool = true, host: UUID?? = nil,
                    application: String? = nil, vars: [String: String] = [:], bot: UUID? = nil) -> UUID {
        let place = startPlace(agent, folder: folder, cwd: cwd, host: host, anywhere: application != nil)
        let dir = place.directory, host = place.host
        let resuming = agentSessionId != nil
        var input = input, agentSessionId = agentSessionId
        let model = input == nil ? model ?? workspace.settings.model(for: agent, named: nil) : nil
        if input == nil, agentSessionId == nil {
            // A fresh Claude session gets its id now, so it resumes after a relaunch even without hooks.
            let sid = agent == .claude ? UUID().uuidString.lowercased() : nil
            input = agent.startInput(sessionId: sid, model: model, prompt: prompt, extra: extra)
            agentSessionId = sid
        }
        var record = SessionRecord(cwd: dir, agent: agent, title: title, agentSessionId: agentSessionId)
        record.app = application
        record.bgJobId = bgJobId
        record.model = model
        if !extra.isEmpty { record.extra = extra }
        if !vars.isEmpty { record.env = vars }
        record.parent = parent
        if parent.map(isBots) == true { record.fromBot = true }
        record.host = host
        if spawned { record.spawned = true }
        record.bot = bot
        if let name, !name.isEmpty { record.customName = name }
        if agentSessionId != nil { record.agentCwd = dir }
        workspace.addSession(record, in: place.folder, at: place.index)
        spawn(record, input: input ?? agent.launchCommand, resuming: resuming)
        emit(.structure)
        if select { self.select(record.id) } else { scheduleSave() }
        return record.id
    }

    /// What updating a host's server does to its sessions (the update question and Settings › Servers).
    static func updateNote(_ name: String) -> String {
        "Sessions on \(name) restart with it. \(ServerRestart.afterRestart)"
    }

    /// Restarts `host`'s server onto its installed build; its sessions end there and come back, agents
    /// resumed.
    func restartHostServer(_ host: UUID) {
        // Panes of a host that isn't linked wait: none of them ends with that server.
        let linked = hosts.state(host).isConnected || hosts.state(host) == .connecting
        for (id, r) in workspace.sessions where linked && r.host == host && r.agentRunning && r.agent != .shell {
            live[id]?.run.resumesAgent = true
        }
        hosts.restartServer(host)
    }

    /// Copies the bundled server to `server` and restarts onto it.
    @MainActor
    func updateServer(on server: RemoteHost) async -> Result<Void, HostInstaller.Failure> {
        let result = await hosts.installServer(on: server)
        if case .success = result { restartHostServer(server.id) }
        return result
    }

    func offerServerUpdate(_ host: UUID) {
        let cutOff = hosts.state(host) == .needsUpdate(nil)
        guard !isSandbox(host), cutOff || hosts.behind(host), !hosts.awaitsRestart(host), !hosts.askedToUpdate.contains(host),
              !hosts.isCopying(host), let build = hosts.bundledBuild,
              cutOff || workspace.settings.skippedServerBuilds[host.uuidString] != build,
              let server = workspace.settings.hosts.first(where: { $0.id == host }) else { return }
        hosts.askedToUpdate.insert(host)
        ui?.choose(title: "Update Corral's server on \(server.name)?",
                   message: (cutOff ? "It is from an earlier version, so you can't use it here until you update it. Its sessions keep running until then. " : "")
                       + Self.updateNote(server.name),
                   buttons: ["Update", "Not Now"] + (cutOff ? [] : ["Skip This Version"])) { [weak self] answer in
            guard let self else { return }
            if answer == 2 {
                self.workspace.settings.skippedServerBuilds[host.uuidString] = build
                self.scheduleSave()
            }
            guard answer == 0 else { return }
            self.emit(.hosts)
            Task { @MainActor [weak self] in
                guard let self, case .failure(let f) = await self.updateServer(on: server) else {
                    self?.emit(.hosts)
                    return
                }
                Presenter.tell("Couldn't update \(server.name)", ServersPane.describe(f), on: self.ui?.window)
            }
        }
    }

    /// Nothing says where a new agent session on this Mac starts: no default directory, no folder directory
    /// (a shown session doesn't count).
    func asksForDirectory(_ agent: AgentKind, folder: UUID??, host: UUID?? = nil) -> Bool {
        guard env.asksForDirectory, agent != .shell else { return false }
        let place = startPlace(agent, folder: folder, cwd: nil, host: host)
        return place.host == nil && !place.located
    }

    /// Folders this Mac's sessions ran in, for the folder question: the shown one's first, then open ones,
    /// then closed ones, each by last use; only ones that still exist.
    /// `host`: that server's folders (not checked there; its home is the server's to add).
    func recentDirectories(limit: Int = 30, host: UUID? = nil) -> [String] {
        var latest: [String: Date] = [:]
        for r in workspace.sessions.values where r.host == host && r.bot == nil {
            let path = r.closedAt == nil ? live[r.id]?.status.cwd ?? r.cwd : r.cwd
            // Closed ones rank after open ones.
            let used = r.closedAt.map { $0.addingTimeInterval(-1e9) } ?? r.lastActiveAt
            if !path.isEmpty, used > latest[path] ?? .distantPast { latest[path] = used }
        }
        let byUse = latest.sorted { $0.value > $1.value }.map(\.key)
        var seen = Set<String>(), out: [String] = []
        if host != nil {
            for path in byUse where seen.insert(path).inserted && out.count < limit { out.append(path) }
            return out
        }
        // Unmounted shares would block the stat: skipped.
        for path in [currentDirectory].compactMap({ $0 }) + byUse where !path.hasPrefix("/Volumes/") && !path.hasPrefix("/net/") {
            guard out.count < limit - 1, seen.count < 400 else { break }
            if seen.insert(path).inserted, Self.isDirectory(path) { out.append(path) }
        }
        if !out.contains(NSHomeDirectory()) { out.append(NSHomeDirectory()) }
        return out
    }

    nonisolated static func isDirectory(_ path: String) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
    }

    /// What Search ranks up: open sessions (their transcripts and screens) and the shown session's folder.
    func searchContext() -> SearchIndex.SearchContext {
        var open = Set<String>()
        for id in workspace.openSessionsInOrder {
            open.insert("corral:\(id.uuidString)")
            if let key = workspace.sessions[id]?.searchKey { open.insert(key) }
        }
        return SearchIndex.SearchContext(open: open, cwd: currentDirectory)
    }

    var currentDirectory: String? {
        guard let sel = workspace.selected, workspace.sessions[sel]?.host == nil else { return nil }
        return live[sel]?.status.cwd ?? workspace.sessions[sel]?.cwd
    }

    func requestClose(_ id: UUID) {
        guard let ls = live[id] else {
            if isPendingRestore(id) { close(id) }
            return
        }
        let busy = ls.status.activity == .working || ls.status.activity == .needsInput
        // Shells on a card shared with other sessions stay with them.
        let paneBusy = sideBySide(id).count == 1 && panes.values.contains { $0.owner == id && $0.terminal.needsConfirmQuit }
        guard busy || ls.terminal.needsConfirmQuit || paneBusy else { close(id, undoable: true); return }
        let name = workspace.sessions[id]?.displayTitle ?? "this session"
        ui?.confirm(title: "Close “\(name)”?",
                    message: "A process is still running. It stays searchable and can be reopened from Closed.",
                    button: "Close") { [weak self] ok in
            if ok { self?.close(id, undoable: true) }
        }
    }

    /// `endingOnHost` false: a host's session is closed here only (it already ended there, or can't be reached).
    /// `undoable`: the user closed it; one in this Mac's server may be held for Undo Close.
    func close(_ id: UUID, endingOnHost: Bool = true, undoable: Bool = false) {
        controlClosed(id)
        if isPendingRestore(id) { parked[id] = nil }
        forgetNested(id)
        // Also one still waiting to be restored: its host runs it.
        if endingOnHost, let host = workspace.sessions[id]?.host, workspace.settings.hosts.contains(where: { $0.id == host }) {
            hosts.close(id, on: host)
        }
        if let ls = live[id] {
            syncRecord(id, from: ls.status)
            // Plain shells vanish on close (below); agent sessions keep their final screen searchable (a host's
            // also with a conversation id: its transcript is on the host, out of the index's reach).
            if let record = workspace.sessions[id], record.agent != .shell, record.agentSessionId == nil || record.host != nil {
                let text = ls.terminal.screenText()
                if Self.hasVisibleText(text) {
                    index.addScrollback(session: id, title: record.displayTitle, cwd: record.cwd, text: text,
                                        created: record.createdAt, closed: Date(), agent: record.agent)
                }
            }
            if workspace.sessions[id]?.serverHosted == true, !(undoable && holdClose(id, ls)) {
                // Its process runs in the server: end it there (the pane alone would only detach).
                askServer(["t": "close", "session": id.uuidString])
            }
            ls.terminal.destroy()
            ls.terminal.view.removeFromSuperview()
            // Whoever still holds it (a timer, a request) finds nothing to go on with.
            ls.run = LiveSession.Run()
            live[id] = nil
        }
        let partners = sideBySide(id).filter { $0 != id }
        // Also one still waiting to be restored can be on a saved shared card.
        closePanes(of: id)
        // Also for one still waiting to be restored: its last run's notification may be up.
        removeNotification(id)
        let order = workspace.listedSessionsInOrder
        let wasSelected = workspace.selected == id, chat = bots.seat(session: id)?.place
        // Only sessions that ran an agent go to Closed; a plain terminal is simply gone, and so is a
        // session whose conversation doesn't exist (a resume that found nothing).
        let folder = workspace.parent(of: id) ?? nil
        if let r = workspace.sessions[id], r.agent == .shell || missingTranscript(r) {
            workspace.forget(id)
        } else {
            workspace.close(id)
            pruneClosed()
        }
        pruneAutoFolders(from: folder)
        emit(.structure)
        if wasSelected, let partner = partners.first(where: { live[$0] != nil }) {
            // Stay on the card.
            select(partner)
        } else if wasSelected, let chat, let ui {
            // Its terminal was up: its chat goes on.
            ui.showBots(chat, focus: true)
        } else if wasSelected, let back = previouslyShown() {
            select(back)
        } else if wasSelected, let i = order.firstIndex(of: id) {
            let remaining = order.filter { $0 != id }
            select(remaining.isEmpty ? nil : remaining[min(i, remaining.count - 1)])
        }
        updateBadge()
        scheduleSave()
    }

    /// `select: false`: reopened without taking the window's selection (a phone asked).
    func reopen(_ id: UUID, folder: UUID?? = nil, at index: Int? = nil, select shows: Bool = true) {
        guard let record = workspace.sessions[id], record.closedAt != nil else {
            if shows, live[id] != nil { select(id) }
            return
        }
        // Its server was removed from Settings: nowhere to run (a host added again is a new one); its
        // conversation goes on here.
        if let host = record.host, !workspace.settings.hosts.contains(where: { $0.id == host }) { return continueHere(record) }
        let held = takeHeldClose(id)
        workspace.reopen(id, in: folder, at: index)
        guard let reopened = workspace.sessions[id] else { return }
        if held.attaches {
            spawn(reopened, input: nil, resuming: true, attachOnly: true).run.serverInstance = held.instance
        } else {
            let (input, resuming) = relaunch(reopened, input: reopened.reopenInput)
            spawn(reopened, input: input, resuming: resuming)
        }
        emit(.structure)
        if shows { select(id) }
    }

    /// A bot's closed session goes on with `prompt`; false when it can't (no conversation left to resume).
    func resume(_ id: UUID, prompt: String, extra: [String], vars: [String: String], model: String?, folder: UUID?) -> Bool {
        guard let record = workspace.sessions[id], record.closedAt != nil, live[id] == nil, !isHeld(id),
              let sid = record.agentSessionId, !missingTranscript(record),
              let input = record.agent.resumeCommand(sessionId: sid, model: model, extra: extra, prompt: prompt) else { return false }
        workspace.reopen(id, in: .some(folder))
        workspace.sessions[id]?.extra = extra.isEmpty ? nil : extra
        workspace.sessions[id]?.env = vars.isEmpty ? nil : vars
        workspace.sessions[id]?.model = model
        guard let reopened = workspace.sessions[id] else { return false }
        spawn(reopened, input: input, resuming: true)
        emit(.structure)
        scheduleSave()
        return true
    }

    /// Undo-close: only for something closed moments ago, never a days-old session.
    @discardableResult
    func reopenLastClosed(within window: TimeInterval? = nil) -> Bool {
        guard let last = workspace.closedSessions.first(where: { $0.bot == nil }) else { return false }
        if let window, let closed = last.closedAt, Date().timeIntervalSince(closed) > window { return false }
        reopen(last.id)
        return true
    }

    func forget(_ id: UUID) {
        guard live[id] == nil else { return }
        forgetClosed([id])
    }

    func forgetAllClosed() { forgetClosed(workspace.closedSessions.filter { $0.bot == nil }.map(\.id)) }

    /// Closed sessions past what Settings › Sessions keeps (at launch, after a close, on a change).
    func pruneClosed(now: Date = Date()) { forgetClosed(workspace.pastKeeping(workspace.settings.keepClosed, now: now)) }

    private func forgetClosed(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        endHeldCloses(ids)
        drop(ids)
        emit(.structure)
        scheduleSave()
    }

    /// Records and search entries of sessions not running; removed servers' names that nothing uses go.
    private func drop(_ ids: [UUID]) {
        for id in ids where live[id] == nil {
            workspace.forget(id)
            index.removeSession(key: "corral:\(id.uuidString)")
        }
        dropUnusedFormerHosts()
    }

    /// A server's name for display: a removed one's as it was ("Box (removed)").
    func serverName(_ host: UUID) -> String {
        if let h = workspace.settings.hosts.first(where: { $0.id == host }) { return h.name }
        return workspace.settings.formerHosts[host.uuidString].map { "\($0) (removed)" } ?? HostManager.removedName
    }

    /// What was chosen for a sandbox.
    func setSandbox(_ host: UUID, _ box: SandboxSettings) {
        guard let i = workspace.settings.hosts.firstIndex(where: { $0.id == host }), workspace.settings.hosts[i].box != box else { return }
        workspace.settings.hosts[i].box = box
        scheduleSave()
        emit(.hosts)
    }

    /// Removed servers' names go once nothing listed is theirs.
    func dropUnusedFormerHosts() {
        guard !workspace.settings.formerHosts.isEmpty else { return }
        var used = Set(workspace.sessions.values.compactMap { $0.host?.uuidString })
        used.formUnion(workspace.folders.values.compactMap { $0.host?.uuidString })
        let saved = Set(workspace.settings.hosts.map(\.id.uuidString))
        workspace.settings.formerHosts = workspace.settings.formerHosts.filter { used.contains($0.key) && !saved.contains($0.key) }
    }

    /// Per-server size of copied conversations; a raised or removed limit copies what was left out.
    func setMirrorLimit(gigabytes: Int?) { update(\.mirrorLimitGB, gigabytes) { for h in workspace.settings.hosts { mirrors.sync(h.id) } } }

    func setKeepClosed(_ keep: KeepClosed) { update(\.keepClosed, keep) { pruneClosed() } }

    /// Where a search hit lives in Corral and its session (open wins over closed). `byAgent`: transcript
    /// keys → sessions, made on the first hit that needs it and kept for the rest.
    func searchPlace(_ hit: SearchHit, byAgent: inout [String: SessionRecord]?) -> (SearchPlace, SessionRecord?) {
        if let id = hit.corralSessionId, let r = workspace.sessions[id] { return (r.closedAt == nil ? .open : .closed, r) }
        if byAgent == nil {
            var out: [String: SessionRecord] = [:]
            for r in workspace.sessions.values {
                guard let key = r.searchKey else { continue }
                if let old = out[key], (old.closedAt == nil ? 1 : 0, old.lastActiveAt) >= (r.closedAt == nil ? 1 : 0, r.lastActiveAt) { continue }
                out[key] = r
            }
            byAgent = out
        }
        guard let r = byAgent?[hit.matchingTranscriptKey] else { return (.outside, nil) }
        return (r.closedAt == nil ? .open : .closed, r)
    }

    /// Opens a search result: focus it if open, reopen if closed, otherwise resume it in a new session.
    func open(hit: SearchHit) {
        // A copy of a removed server's conversation: on here.
        if let origin = hit.origin, !workspace.settings.hosts.contains(where: { $0.id == origin }), hit.corralSessionId == nil {
            if let r = workspace.sessions.values.first(where: { $0.host == origin && $0.searchKey == hit.key }) { return continueHere(r) }
            return continueHere(hit)
        }
        if let corral = hit.corralSessionId {
            if workspace.sessions[corral] == nil {
                // Its record is gone: a shell where it was (its id is Corral's, nothing an agent can resume).
                newSession(agent: .shell, cwd: hit.cwd.isEmpty ? nil : hit.cwd, title: hit.title)
            } else if live[corral] != nil { select(corral) } else { reopen(corral) }
            return
        }
        if let match = workspace.sessions.values
            .filter({ $0.host == hit.origin && $0.searchKey == hit.matchingTranscriptKey })
            .sorted(by: { ($0.closedAt == nil ? 1 : 0, $0.lastActiveAt) > ($1.closedAt == nil ? 1 : 0, $1.lastActiveAt) })
            .first {
            if live[match.id] != nil { select(match.id) } else { reopen(match.id) }
            return
        }
        resume(hit)
    }

    /// A conversation Corral has no session for, resumed in a new one where it ran: hit.cwd is the
    /// transcript's own directory, which is where resume must run (on its host for a copy).
    @discardableResult
    func resume(_ hit: SearchHit, select: Bool = true) -> UUID {
        newSession(agent: hit.agent, cwd: hit.cwd.isEmpty ? nil : hit.cwd, title: hit.title,
                   input: hit.agent.resumeCommand(sessionId: hit.sessionId), agentSessionId: hit.sessionId,
                   select: select, host: .some(hit.origin))
    }

    /// A removed server's session, continued in an agent on this Mac with what search has of it (its
    /// conversation copied here, else its last screen). A plain shell has nothing to go on.
    func continueHere(_ record: SessionRecord) {
        guard record.agent != .shell else { return NSSound.beep() }
        let keys = [record.searchKey, "corral:\(record.id.uuidString)"].compactMap { $0 }
        func next(_ i: Int) {
            guard i < keys.count else { return NSSound.beep() }
            index.lookup(key: keys[i]) { [weak self] hit in
                guard let self else { return }
                guard var hit else { return next(i + 1) }
                hit.hostId = hit.hostId ?? record.host
                if hit.agent == .shell { hit.agent = record.agent }
                if hit.title.isEmpty || hit.title == "Untitled" { hit.title = record.displayTitle }
                self.continueHere(hit)
            }
        }
        next(0)
    }

    /// In its own agent when this Mac has it; otherwise the user picks one of those it has.
    func continueHere(_ hit: SearchHit) {
        if installedAgents.contains(hit.agent) { return continueElsewhere(hit, in: hit.agent) }
        let agents = AgentKind.allCases.filter { $0 != .shell && installedAgents.contains($0) }
        guard !agents.isEmpty, let ui else { return NSSound.beep() }
        ui.choose(title: "Continue in another agent?",
                  message: "\(hit.agent.displayName) isn't installed on this Mac. A new session in the agent you pick is told what this one was about.",
                  buttons: agents.map { "Continue in \($0.displayName)" } + ["Cancel"]) { [weak self] i in
            guard let i, i < agents.count else { return }
            self?.continueElsewhere(hit, in: agents[i])
        }
    }

    /// Conversations found outside Corral (on this Mac, or copied from `host`) join Closed, as if
    /// closed when last active; `KeepClosed` applies as to any. Each is looked at once it's indexed
    /// (`foundUntil`: one forgotten comes back only when used again). One active in the last
    /// `foundQuiet` seconds waits (a session starting in Corral may not have told its id yet), and so
    /// is one in a folder where a session of that agent runs without an id (it may be that one's: `foundHeld`).
    func addFoundConversations(on host: UUID?) {
        guard !terminating, !isSandbox(host) else { return }
        let key = host?.uuidString ?? "mac"
        index.conversations(host: host, indexedAfter: workspace.foundUntil[key]?.timeIntervalSince1970,
                            also: workspace.foundHeld[key] ?? []) { [weak self] all in
            guard let self, !self.terminating, let all else { return }
            // Another look may have answered first (and its additions been forgotten since).
            let seen = self.workspace.foundUntil[key]?.timeIntervalSince1970 ?? -1
            let held = Set(self.workspace.foundHeld[key] ?? [])
            let rows = all.filter { $0.indexed > seen + SearchIndex.foundSlack || held.contains($0.hit.key) }
            guard !rows.isEmpty || !held.isEmpty else { return }
            if let host, !self.workspace.settings.hosts.contains(where: { $0.id == host }) { return }
            let quiet = Date().addingTimeInterval(-self.foundQuiet)
            let known = Set(self.workspace.sessions.values.lazy.filter { $0.host == host }.compactMap(\.searchKey))
            // Open sessions without an id, by agent and folder: when the first started (older conversations
            // can't be theirs).
            var unnamed: [String: Date] = [:]
            for r in self.workspace.sessions.values where r.closedAt == nil && r.agentSessionId == nil && r.host == host {
                let k = "\(r.agent.rawValue) \(r.agentCwd ?? r.cwd)"
                unnamed[k] = min(unnamed[k] ?? r.createdAt, r.createdAt)
            }
            var found: [SessionRecord] = [], waiting: [Double] = [], blocked: [String] = []
            for (hit, _) in rows where !known.contains(hit.matchingTranscriptKey) && !hit.sessionId.isEmpty {
                let last = hit.updated ?? quiet
                guard last <= quiet else { continue }
                // Maybe that session's: held and looked at again on every look, or it would never come.
                if let since = unnamed["\(hit.agent.rawValue) \(hit.cwd)"], (hit.created ?? last) > since.addingTimeInterval(-60) {
                    blocked.append(hit.key)
                    continue
                }
                var r = SessionRecord(cwd: hit.cwd, agent: hit.agent, title: hit.title == "Untitled" ? "" : hit.title,
                                      agentSessionId: hit.sessionId, now: hit.created ?? last)
                r.agentRunning = false
                r.agentCwd = hit.cwd.isEmpty ? nil : hit.cwd
                r.host = host
                r.lastActiveAt = last
                r.closedAt = last
                guard self.workspace.wouldKeep(closedAt: last, self.workspace.settings.keepClosed) else { continue }
                found.append(r)
            }
            for (hit, at) in rows where (hit.updated ?? .distantPast) > quiet && !known.contains(hit.matchingTranscriptKey) { waiting.append(at) }
            // Up to the first one still waiting: it's looked at again once quiet.
            let before = self.workspace.foundHeld[key]
            if let mark = waiting.min().map({ $0 - 0.001 }) ?? rows.map(\.indexed).max() {
                self.workspace.foundUntil[key] = Date(timeIntervalSince1970: max(mark, seen))
            }
            // Capped (also below SQLite's 999 bound parameters): past it, one comes back only when used again.
            self.workspace.foundHeld[key] = blocked.isEmpty ? nil : Array(blocked.suffix(Self.maxFoundHeld))
            if !waiting.isEmpty, self.foundRecheck.insert(key).inserted {
                DispatchQueue.main.asyncAfter(deadline: .now() + self.foundQuiet + 1) { [weak self] in
                    self?.foundRecheck.remove(key)
                    self?.addFoundConversations(on: host)
                }
            }
            self.workspace.addFound(found)
            if !found.isEmpty {
                self.pruneClosed()
                self.syncAgentNames(for: found.map(\.id))
                self.emit(.structure)
            }
            // `foundUntil` alone moves with every line an agent writes: it goes out with the next save
            // (lost in a crash, those rows are looked at again).
            if !found.isEmpty || before != self.workspace.foundHeld[key] { self.scheduleSave() }
        }
    }

    static let maxFoundHeld = 500

    /// A removed server's sessions leave this Mac: their records, search entries and copies.
    func forgetHost(_ host: UUID) {
        workspace.foundUntil[host.uuidString] = nil
        workspace.foundHeld[host.uuidString] = nil
        drop(workspace.sessions.values.filter { $0.host == host }.map(\.id))
        index.removeHost(host)
        mirrors.delete(host)
        // A bot that ran there still has what was written there.
        if !bots.bots.contains(where: { $0.host == host }) { workspace.settings.formerSandboxes.remove(host) }
        emit(.structure)
        scheduleSave()
    }

    /// Deletes the agents' conversations on `host` (what its server lists); how many went, nil when it
    /// couldn't ask or didn't answer (some may have gone).
    func deleteConversations(on host: UUID, rounds: Int = 10, deleted: Int = 0, _ done: @escaping (Int?) -> Void) {
        hosts.request(host, ["t": "transcripts"]) { [weak self] reply in
            guard let self, reply?["t"] as? String == "transcripts" else { return done(nil) }
            let files = (reply?["files"] as? [[String: Any]] ?? []).compactMap(TranscriptFiles.Entry.init(wire:))
            guard !files.isEmpty else { return done(deleted) }
            self.hosts.request(host, ["t": "forget", "files": files.map { ["agent": $0.agent, "path": $0.path] }], timeout: 120) { r in
                guard r?["t"] as? String == "forgot" else { return done(nil) }
                let count = deleted + (r?["count"] as? Int ?? 0)
                // A listing stops at `TranscriptFiles.maxFiles`: the rest next.
                guard reply?["truncated"] as? Bool == true, rounds > 1 else { return done(count) }
                self.deleteConversations(on: host, rounds: rounds - 1, deleted: count, done)
            }
        }
    }

    /// Search › details › Continue in: a new `agent` session, on `host` (nil: this Mac) in the old one's
    /// directory when it is there, opened with what the index knows about it (how it began, its latest
    /// messages, where its record is).
    func continueElsewhere(_ hit: SearchHit, in agent: AgentKind, on host: UUID? = nil, warned: Bool = false, done: ((UUID) -> Void)? = nil) {
        let origin = hit.origin ?? hit.hostId ?? hit.corralSessionId.flatMap { workspace.sessions[$0]?.host }
        if let origin, origin != host, isSandbox(origin), !warned {
            return warnOfSandbox(origin) { [weak self] in self?.continueElsewhere(hit, in: agent, on: host, warned: true, done: done) }
        }
        index.handover(for: hit, roots: env.roots) { [weak self] handover in
            guard let self else { return }
            var handover = handover
            let cwd: String?
            if host != nil {
                cwd = hit.cwd.isEmpty ? nil : hit.cwd
                // Its record there, not the copy here.
                handover.source = switch hit.agent {
                case .pi where hit.sessionId.hasPrefix("/"): "\(hit.sessionId) (JSON lines, one message per line)"
                case .claude where hit.corralSessionId == nil: "~/.claude/projects/*/\(hit.sessionId).jsonl (JSON lines, one message per line)"
                default: nil
                }
            } else {
                cwd = hit.server != nil || self.isSandbox(origin) || hit.cwd.isEmpty || !FileManager.default.fileExists(atPath: hit.cwd) ? nil : hit.cwd
            }
            let title = hit.title.isEmpty ? "" : "\(hit.title) (from \(hit.agent.displayName))"
            let id = self.newSession(agent: agent, cwd: cwd, title: title, prompt: handover.prompt(for: hit), host: .some(host))
            done?(id)
        }
    }

    /// The agent's command is on that server (as its last hello said); not connected: assumed.
    func hostHas(_ agent: AgentKind, _ host: UUID) -> Bool { hosts.state(host).info?.has(agent) ?? true }

    /// Where a search result can go on: in each other agent on its server (while saved), and in each
    /// agent installed on this Mac (its own too for a server's, unless the result opens here already).
    func continuationAgents(for hit: SearchHit) -> [SearchPreviewView.Continuation] {
        let all = AgentKind.allCases.filter { $0 != .shell }
        var out: [SearchPreviewView.Continuation] = []
        if let host = hit.hostId {
            out += all.filter { $0 != hit.agent && hostHas($0, host) }.map { .init(agent: $0, host: host) }
        }
        let ownHere = hit.server != nil && hit.hostId != nil
        out += all.filter { ($0 != hit.agent || ownHere) && installedAgents.contains($0) }.map { .init(agent: $0, host: nil) }
        return out
    }

    /// Background › End Job: sessions attached to it close, then Claude stops it and takes it off its
    /// list (the conversation stays). Claude's refusal (unsaved work in its worktree) is shown as is.
    func endBackgroundJob(_ job: String) {
        // Also one still waiting to be restored: it would attach, fail and resume the job anew.
        for (id, r) in workspace.sessions where r.bgJobId == job && r.closedAt == nil { close(id) }
        endingJobs.insert(job)
        emit(.background)
        BackgroundAgents.end(id: job, binary: env.claudeBinary) { [weak self] complaint in
            guard let self else { return }
            if let complaint { self.env.alert("Couldn't remove the background job", complaint) }
            self.reloadBackground { [weak self] in
                self?.endingJobs.remove(job)
                self?.emit(.background)
            }
        }
    }

    func attach(_ agent: BackgroundAgent) {
        if let existing = live.values.first(where: { workspace.sessions[$0.id]?.bgJobId == agent.id }) {
            select(existing.id)
            return
        }
        newSession(agent: .claude, cwd: agent.cwd, title: agent.name, input: agent.attachCommand,
                   agentSessionId: agent.sessionId, bgJobId: agent.id)
    }
}
