import CorralCore
import CorralNative
import Foundation

/// The session server: owns terminal sessions (PTY + process + libghostty-vt state) so they outlive the
/// app, and serves them over `ServerWire` to any number of clients. Everything runs on one serial queue.
///
/// Control messages (`{"t": ..., "id": n}`, replies echo `id`):
///   hello → hello {version, server, pid, instance, sessions, memory, os, home, shell, features, agents, restricted}
///   list → list {version, instance, sessions: [{session, pid, cwd, command, cols, rows, alive}]}
///   spawn {path, args, env, cwd, cols, rows, session?} → spawned {session, pid}
///   spawn {terminal: {features?, version?}, command?, env?, cwd, cols, rows, session?}: the server sets up
///   the terminal environment itself (`TerminalEnvironment`; `env` adds to it; CORRAL_SURFACE_ID is the
///   session, so its hooks arrive), for clients on another machine; no command runs the login shell
///   attach {session} → attached {seq, cols, rows}, then output frames: a snapshot (reset + scrollback + screen), then live
///   detach {session} · resize {session, cols, rows} · text {session, history?} → text {text}, or {history} (only what scrolled off)
///   close {session | sessions} → closing: the sessions leave at once (their ids can start again), their
///   processes end
///   foreground {session, background?} → foreground {pid, agent?, background?}: the terminal's foreground
///   process group, the agent it is, Claude's background shells under it (asked for)
///   watch {pids} → watching, then gone {pid} once each has ended
///   ls {path, hidden?} → ls {path, home, dirs, truncated?}: the directories in path (relative to home)
///   transcripts → transcripts {claude, pi, files: [{agent, path, size, modified, inode}], truncated}: the
///   agents' conversation files (paths relative to their folder), newest first
///   read {agent, path, offset, length} → read {data (base64), size, inode}: part of one of them
///   forget {files: [{agent, path}]} → forgot {count}: deletes them
///   subscribe {stays?} → subscribed, then the hooks held so far (hook {line, held}) and every new one (hook {line})
///   unsubscribe → unsubscribed: hooks are held again (the app quitting); every hook sent before comes first
///   quit → quitting: ends every session and the server (Settings › Restart)
///   skills → skills {present: [agent], skills: [{agent, name, description, enabled, source?, version?, corral, scripts}]}
///   skill-put {agent, name, files: [{path, data, executable}], enabled} · skill-set {agent, name, enabled} ·
///   skill-remove {agent, name} → skill {ok} (`SkillFolders`; Corral's own skill also links ~/.local/bin/corral)
///   controlReply {control, reply, more?}: the app's answer to a relayed `corral` request (no reply)
///   observe → observing {sessions: [status]}, then status {…} whenever one changes (`StatusBoard.entry`) and
///   size {session, cols, rows} when a session it's attached to is resized;
///   an ended session comes as exited
///   meta {sessions: [{session, title?, name?, folder?, agent?, conversation?, hidden?}]} → meta {unknown}: what the
///   app shows for them, for observers ("" removes a field); gone with the session, so the app sends it again
///   for every new server run and connection
///   answer {session, prompt, allow} → answered: Allow (1) or Deny (Esc) for the permission prompt `prompt`
///   names, only while that one is up
///   phones {set: [PairedPhone.wire], remove: [id]} → phones {installed: [id]}: the iPhones' lines in this
///   user's authorized_keys (`AuthorizedKeys`, running this binary); subscribed connections only (any full
///   client may subscribe: it already runs commands as this user)
///   seen {phone} (no reply): the stdio bridge of an iPhone's line (`--phone`) reports it connected ·
///   phones-seen → phones-seen {seen: {id: time}}: when each last did (`PhoneSeen`, kept beside the socket)
///   attach {viewport: true}: snapshots of the screen only, a smaller backlog (phones) · ping → pong
///   media {session} → media {files: [{path, size, modified, kind}], truncated, incomplete, note?}: images and videos
///   its conversation names, changed in its folder since it started (`SessionMedia`; `note` instead for `/`, home and above) ·
///   media-read {session, path, offset, length} → media-read {data (base64), size, modified}: part of one ·
///   media-thumb {session, path, pixels} → media-thumb {data (base64 JPEG), modified} (macOS); full connections only
///   attach-file {file, name, size, offset?, data?, session?} → attach-file {have, path?, mention?}: a part of a file that
///   goes with a message (`AttachmentStore`), and how that message names it for the session's agent; full connections only
///   machines-set {lists: [{phone, code, known}]} (the app, never a phone) · machines → machines {code?, known}: the
///   asking phone's current pairing code and the machine ids it may keep (servers added or removed since it scanned)
///   app {request} → app {…} (the app's answer): a phone's request for Corral on the Mac, pushed to the subscribed app as
///   phone {phone, request, restricted}, answered with phoneReply {phone, reply}; with no app there an error {closed} · conversation {session, since?} →
///   conversation {agent, messages: [{role, text, title?, images?, ts?}] | unchanged, queued?, size?, note?, missing?}: the transcript's end
///   (`Conversation`), and what the agent has yet to read · conversation-image {session, file, at, n, pixels?} →
///   conversation-image {data (base64)}: the `n`th image of the message at `at`; full connections only
///   bots {op: pull | done | set, owner, …} → bots (`BotWire`): the bots that run here for one Mac, pushed as bots when
///   something happened to them (`BotDesk`)
///   restrict {to: watching | chats} → restricted {to}: from now on only `watchingRequests` (`stdio --approve-only` sends it
///   first) or `chatRequests` (`chats`); input frames are dropped
///   startup {on?} → startup {on, linger, why?}: whether the installed server starts after a restart of this machine, changed
///   first when `on` is given (`Autostart`; `linger`: needs `loginctl enable-linger` first; `why` it can't be turned on)
///   phones-check: ends the connections of iPhones whose authorized_keys line is gone, over or says something else now ·
///   bots-changed: from the app, pushed to the iPhones, which then ask again
/// Pushed: exited {session, code} to every client. Input frames carry keyboard bytes for a session.
/// Hooks: its sessions' CORRAL_SOCKET is `hookPath` (the app's line protocol, `EventServer`); lines
/// wait here while no app is subscribed, so a status change while Corral is closed isn't lost.
/// `corral` here asks at `controlPath`; each request goes to a subscribed app (pushed control {control,
/// request}, control-gone {control} when its client left) and its answers come back as `controlReply`.
public final class SessionServer {
    public let path: String
    public let hookPath: String?
    public let controlPath: String?
    let queue = DispatchQueue(label: "corral.server")
    private var hooks: EventServer?
    private var controlServer: ControlServer?
    /// Relayed `corral` requests waiting for the app, and the client that has each.
    private var controls: [Int: (connection: ControlServer.Connection, client: ObjectIdentifier)] = [:]
    /// Phones' `app` requests waiting for the app: who asked (their request id) and which app has it.
    private var phoneAsks: [Int: (asker: ObjectIdentifier, id: Any, app: ObjectIdentifier)] = [:]
    private var nextControl = 0
    var pendingControls: Int { controls.count }
    static let maxControls = 256
    /// Hook lines that came while no app was subscribed, oldest first from `heldHead`, at most
    /// `maxHeldHooks` bytes.
    private var held: [Data] = []
    private var heldHead = 0
    private var heldBytes = 0
    public var maxHeldHooks = 4 << 20
    var heldHooks: [Data] { Array(held[heldHead...]) }
    private let listener: UnixListener
    private(set) var sessions: [UUID: Session] = [:]
    private var clients: [ObjectIdentifier: Client] = [:]
    /// Closed sessions whose process hasn't ended yet.
    private var closing: [ObjectIdentifier: Session] = [:]
    /// Output a client may have unsent before its backlog is dropped (`Client.send`).
    public var maxBacklog = 16 << 20
    /// Largest output frame a snapshot is cut into (the decoder takes up to `ServerWire.maxFrame`).
    public var snapshotChunk = 1 << 20
    /// Unsent replies (a `text` one holds a screen and its scrollback) past which a client is taken as
    /// not reading.
    public var maxReplies = 64 << 20
    /// This run of the server: a session the app saw in another one has ended with it.
    public let instance = UUID().uuidString
    /// A `text` reply keeps this much of the end (a frame holds at most `ServerWire.maxFrame`, and
    /// JSON escaping can grow it).
    static let maxText = 512 << 10
    /// How long a snapshot waits for the session's output to reach a sequence boundary.
    public var boundaryWait = 0.25
    /// See `BackgroundHold`.
    public var backgroundGrace = BackgroundHold.grace
    private var holds: [UUID: BackgroundHold] = [:]
    /// Quits once nothing is left (no session, no client) for this long; nil never (tests).
    public var idleExit: TimeInterval?
    private var idleWork: DispatchWorkItem?
    /// Runs when the server goes (idle, or `quit`).
    public var onExit: () -> Void = { exit(0) }
    /// Ghostty's resources folder (shell integration; its terminfo next to it), for `spawn` with
    /// `terminal`; nil: TERM falls back to xterm-256color.
    public var resources: String?
    /// corral-hook next to the server: CORRAL_HOOK for sessions it sets up.
    public var hookBinary: String?
    /// The Corral it came with (hello: `build`, `app`).
    public var manifest: InstallManifest?
    public var loginShell = SessionServer.userShell()
    /// The login shell's PATH (sessions start there; a server started over ssh may lack rc files' folders).
    private var shellPath: String?
    /// The login shell's PATH ahead of the server's own.
    var searchPath: String { [shellPath, environment["PATH"]].compactMap { $0 }.joined(separator: ":") }
    /// What sessions it sets up start from (the server's own).
    public var environment = ProcessInfo.processInfo.environment
    /// HOME first (a sandboxed server's), as NSHomeDirectory ignores it on macOS.
    public var home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSHomeDirectory()
    /// LANG for sessions it sets up when its own environment has none (an SSH login often doesn't).
    public lazy var locale: String? = SessionServer.systemLocale()
    /// What this server does beyond the first protocol (`hello`), for clients that need it.
    static let features = RemoteHost.serverFeatures + thumbnails
    #if canImport(ImageIO)
    private static let thumbnails = ["media-thumb"]
    #else
    private static let thumbnails: [String] = []
    #endif
    /// A recent export answers again (each starts a whole OpenCode): longer while it works, never past a state change.
    static func reusesExport(taken: Date, status: LiveStatus?, now: Date = Date()) -> Bool {
        if let status, status.since > taken { return false }
        return now.timeIntervalSince(taken) < (status?.activity == .working ? 10 : 3)
    }
    /// Between keys `choose` types: Claude's menu reads a burst as one input.
    static let keyGap: TimeInterval = 0.12
    /// What a restricted client (`restrict`) may ask.
    static let watchingRequests: Set<String> = ["hello", "ping", "list", "observe", "attach", "detach", "text", "answer", "choose", "restrict", "machines", "app", "conversation"]
    /// What one that only chats may ask: Corral on the Mac answers `app`, and knows which chats are its.
    static let chatRequests: Set<String> = ["hello", "ping", "restrict", "machines", "app", AttachedFile.feature]
    /// Backlog of a client that shows only the screen (`viewport` attaches): past it a fresh, small snapshot
    /// beats replaying stale output.
    public var viewportBacklog = 1 << 20
    let board = StatusBoard()
    lazy var phoneSeen = PhoneSeen(socket: path)
    static let maxMetaBatch = 1000
    private let boardFlush = Coalesced()
    /// Sessions whose Pi confirmation waits for the screen to be read again.
    private var piReviewsQueued: Set<UUID> = []
    lazy var remoteIO = RemoteIOService(queue: queue)
    /// The agents' conversation files it hands out (`transcripts`, `read`, `forget`).
    public var transcripts = TranscriptFiles.standard()
    /// The agents' skills here (`skills`, `skill-*`), and the binary `corral` links to.
    public var skills = SkillFolders.standard()
    /// Folders of the bots that run here.
    public var botHomes = BotHomes()
    private var phoneExpiry: DispatchWorkItem?
    /// What each phone that only chats has uploaded in the last day.
    private var guestUploads: [UUID: (since: Date, bytes: Int)] = [:]
    static let maxGuestUploads = 1 << 30
    /// Where the bots' triggers are kept; nil: only while it runs.
    public var botOrders: URL?
    private(set) lazy var desk = BotDesk(self, file: botOrders)
    /// Tests swap it before `start`.
    public var pushSender = PushSender()
    private(set) lazy var pushDesk = PushDesk(self, file: botOrders?.deletingLastPathComponent().appendingPathComponent(".push.json"), sender: pushSender)
    let skillQueue = DispatchQueue(label: "corral.server.skills", qos: .utility)
    public var executable: URL?
    /// Whether the installed server starts after a restart of this machine (`startup`).
    lazy var autostart = Autostart(home: home, socket: path, environment: environment)
    static let maxListing = 5000
    /// One listing at a time: a hung mount holds this queue, not a thread per request.
    private let listing = DispatchQueue(label: "corral.server.ls")
    /// Media walks and reads: a slow walk doesn't hold transcript copies.
    private let mediaQueue = DispatchQueue(label: "corral.server.media")
    private let attachmentQueue = DispatchQueue(label: "corral.server.attachments")
    public var attachments = AttachmentStore()
    /// Transcript reads, apart from `ls` (a hung mount there doesn't stall them).
    private let conversationQueue = DispatchQueue(label: "corral.server.conversation")
    /// Sends of the `conversation` requests waiting for a session's running OpenCode export; emptied when it ends.
    private var exportWaiters: [UUID: [([String: Any]) -> Void]] = [:]
    lazy var phoneMachines = PhoneMachines(socket: path)
    /// `media` lists running or waiting, per folder and start.
    private var mediaWalks: [String: Int] = [:]
#if os(macOS)
    static let os = "darwin"
    static let isDarwin = true
#else
    static let os = "linux"
    static let isDarwin = false
#endif

    public init(path: String, hookPath: String? = nil, controlPath: String? = nil) {
        self.path = path
        listener = UnixListener(path: path)
        self.hookPath = hookPath
        self.controlPath = controlPath
    }

    static let agentFolders = ["CLAUDE_CONFIG_DIR", "CODEX_HOME", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"]
    private var shellFolders: [String: String] = [:]
    /// The server's environment with the login shell's agent folders where it has none itself.
    var agentEnvironment: [String: String] { environment.merging(shellFolders) { own, _ in own } }

    /// Queue the probe before accepting skill requests so even the first install uses PI's login profile.
    public func learnShellPath(cache: URL) {
        let shell = loginShell, env = environment
        skillQueue.async { [weak self] in
            let login = ShellEnvironment.resolve(shell: shell, cache: cache, wait: 10, environment: env)
            guard let self else { return }
            // A server started by launchd or sshd has none of the shell's folders for the agents.
            var agents = env
            for key in Self.agentFolders { agents[key] = ShellEnvironment.value(key, process: env, shell: login) }
            let transcripts = TranscriptFiles.standard(agents)
            self.queue.async { [weak self] in
                guard let self else { return }
                self.shellPath = login["PATH"]
                self.shellFolders = login.filter { Self.agentFolders.contains($0.key) }
                self.transcripts = transcripts
            }
            let found = SkillFolders.standard(agents)
            self.skills.claude = found.claude
            self.skills.codex = found.codex
            self.skills.pi = found.pi
        }
    }

    public func start() throws {
        try listener.start(queue: queue, nonBlocking: true) { [weak self] fd in
            guard let self else { _ = close(fd); return }
            self.accepted(fd)
        }
        if let hookPath {
            let hooks = EventServer(linesAt: hookPath) { [weak self] lines in
                // Parsed here, on the socket's own queue, not the one that pumps the terminals.
                let hooks = lines.compactMap { line in HookWire.decode(line: line).map { (line, $0.surface, $0.event) } }
                if !hooks.isEmpty { self?.queue.async { self?.hooked(hooks) } }
            }
            do { try hooks.start() } catch { stop(); throw error }
            self.hooks = hooks
        }
        if let controlPath {
            // Handler and onClose run on the main queue.
            let control = ControlServer(path: controlPath) { [weak self] request, connection in
                guard let self else { return connection.reply(["ok": false, "error": "Corral's server is stopping."]) }
                // Set before anything can close it (both on main, in order); the relay runs first on `queue`.
                let ticket = ControlTicket()
                connection.onClose = { [weak self] in self?.queue.async { self?.controlGone(ticket) } }
                self.queue.async { self.relay(request, connection, ticket) }
            }
            do { try control.start() } catch { stop(); throw error }
            controlServer = control
        }
        queue.async { [self] in
            self.desk.start()
            self.board.onChange = { [weak self] in self?.pushDesk.changed($0, $1, $2) }
            self.scheduleIdleCheck()
        }
    }

    /// Ends every session and stops listening.
    public func stop() { queue.sync { shutdown() } }

    private func shutdown() {
        // Unreachable first: a client that notices it going must not find it still answering.
        listener.stop()
        hooks?.stop()
        hooks = nil
        controlServer?.stop()
        controlServer = nil
        for c in controls.values { c.connection.reply(["ok": false, "error": "Corral's server stopped."]) }
        controls.removeAll()
        idleWork?.cancel()
        desk.stop()
        pushDesk.stop()
        for s in sessions.values { s.terminate() }
        for s in closing.values { s.terminate() }
        sessions.removeAll()
        closing.removeAll()
        for c in clients.values { c.close() }
        clients.removeAll()
    }

    // MARK: Clients

    private func accepted(_ fd: Int32) {
        let client = Client(fd: fd, queue: queue, maxBacklog: maxBacklog, maxReplies: maxReplies)
        client.onFrame = { [weak self, weak client] frame in
            guard let self, let client else { return }
            self.handle(frame, from: client)
        }
        client.onFellBehind = { [weak self, weak client] ids in
            guard let self, let client else { return }
            for id in ids where client.attached.contains(id) {
                if let s = self.sessions[id] { self.snapshot(s, to: client) }
            }
        }
        client.onClose = { [weak self, weak client] in
            guard let self, let client else { return }
            self.clients[ObjectIdentifier(client)] = nil
            self.dropControls(of: client)
            self.dropPhoneAsks(of: client)
            self.remoteIO.disconnected(client.remoteIOID)
            // Hooks it never got are held again for the next app, unless another one listens.
            if !client.unsentHooks.isEmpty, !self.clients.values.contains(where: \.subscribed) {
                self.requeue(client.unsentHooks)
            }
            if client.subscribed { self.appLeft() }
            if let owner = client.botOwner {
                self.desk.left(owner)
                self.pushDesk.left(owner)
            }
            self.scheduleIdleCheck()
        }
        clients[ObjectIdentifier(client)] = client
        idleWork?.cancel()
        client.start()
    }

    private func handle(_ frame: ServerWire.Frame, from client: Client) {
        switch frame.kind {
        case .input:
            guard client.reach == .everything, let (id, bytes) = ServerWire.parseInput(frame.payload), let s = sessions[id] else { return }
            s.input(bytes)
            typed(bytes, into: id)
        case .json:
            guard let message = ServerWire.parseJSON(frame.payload) else { return client.close() }
            handle(message, from: client, bytes: frame.payload.count)
        case .output:
            client.close()  // only the server sends output
        }
    }

    private func handle(_ m: [String: Any], from client: Client, bytes: Int) {
        let id = m["id"] as Any? ?? NSNull()
        func reply(_ object: [String: Any]) {
            var o = object
            o["id"] = id
            client.send(ServerWire.json(o))
        }
        func fail(_ error: String) { reply(["t": "error", "error": error]) }
        let session = (m["session"] as? String).flatMap(UUID.init(uuidString:))
        /// The request's session, or an error reply.
        func running(_ gone: String = "no session") -> (UUID, Session)? {
            guard let session, let s = sessions[session] else { fail(gone); return nil }
            return (session, s)
        }
        let serverQueue = queue
        /// A reply made off this queue, sent from it.
        func later(_ object: [String: Any], bulk: Bool = false) {
            var o = object
            o["id"] = id
            let frame = ServerWire.json(o)
            serverQueue.async { [weak client] in bulk ? client?.sendBulk(frame) : client?.send(frame) }
        }
        switch client.reach {
        case .everything: break
        case .watching where !Self.watchingRequests.contains(m["t"] as? String ?? ""):
            return fail("This connection may only watch sessions and answer their prompts.")
        case .chats where !Self.chatRequests.contains(m["t"] as? String ?? ""):
            return fail("This connection may only use the chats shared with it.")
        default: break
        }
        let first = !client.spoke
        client.spoke = true
        switch m["t"] as? String {
        case "ping":
            reply(["t": "pong"])
        case "restrict":
            let to = (m["to"] as? String).flatMap(ClientReach.init(rawValue:)) ?? .watching
            // Once, and never to more.
            if client.reach == .everything, to != .everything { client.reach = to }
            reply(["t": "restricted", "to": client.reach.rawValue])
        case "phones":
            // Not a phone's own connection either (full access): its key would outlast its removal.
            guard client.subscribed, !client.isPhone else { return fail("Only the app's connection may change iPhone keys") }
            guard let server = executable?.path else { return fail("can't tell where corral-server is") }
            guard AuthorizedKeys.usable(server: server) else { return fail("corral-server's path has characters ssh's command can't take: \(server)") }
            var set: [UUID: String] = [:]
            for w in (m["set"] as? [[String: Any]] ?? []) {
                guard let phone = PhoneGrant(wire: w), let line = AuthorizedKeys.line(for: phone, server: server) else {
                    return fail("not an iPhone key")
                }
                set[phone.id] = line
            }
            let remove = Set((m["remove"] as? [String] ?? []).compactMap(UUID.init(uuidString:)))
            do {
                try AuthorizedKeys.apply(home: home, set: set, remove: remove)
                phoneSeen.forget(remove)
                checkPhones()
                reply(["t": "phones", "installed": AuthorizedKeys.phones(in: phoneLines).map(\.uuidString)])
            } catch {
                fail("can't write ~/.ssh/authorized_keys: \(error.localizedDescription)")
            }
        case Autostart.feature:
            guard !client.isPhone else { return fail("Only the app may change whether the server starts after a restart") }
            let autostart = autostart, on = m["on"] as? Bool
            Task {
                do {
                    if let on { try await autostart.set(on) }
                    later(await autostart.status().wire)
                } catch {
                    later(["t": "error", "error": error.localizedDescription])
                }
            }
        case "phones-check":
            checkPhones()
            reply(["t": "phones-check"])
        case "bots-changed":
            guard client.subscribed, client.isApp, !client.isPhone else { return }
            tellPhones()
        case "seen":
            // The stdio bridge of an iPhone's line sends it first; only phones with a line here. No reply.
            guard first, let phone = (m["phone"] as? String).flatMap(UUID.init(uuidString:)) else { return }
            // An ssh connection kept open runs its line again, also once that is gone or over.
            guard let rule = AuthorizedKeys.rule(of: phone, in: phoneLines), !rule.isOver else { return client.close() }
            // Let in by a line that was changed a moment ago.
            if let reach = m["reach"] as? String, reach != (rule.onlyChats ? ClientReach.chats : rule.onlyWatches ? .watching : .everything).rawValue { return client.close() }
            client.isPhone = true
            client.phone = phone
            client.rule = rule
            awaitExpiry()
            phoneSeen.record(phone)
            return
        case "machines-set":
            // The app's current pairing code per phone; the phone fetches its own (`machines`).
            guard !client.isPhone else { return fail("Only the app may change what iPhones reach") }
            let lists = m["lists"] as? [[String: Any]] ?? []
            // Refused whole rather than cut: a shortened `known` would make phones drop machines.
            guard lists.count <= PhoneMachines.maxPhones else { return fail("too many iPhones") }
            var next: [UUID: PhoneMachines.List] = [:]
            for w in lists {
                guard let phone = (w["phone"] as? String).flatMap(UUID.init(uuidString:)), let code = w["code"] as? String,
                      code.utf8.count <= PhoneMachines.maxCode, PairingInfo(qr: code)?.phone == phone,
                      let known = w["known"] as? [String], known.count <= PhoneMachines.maxKnown else { return fail("not a pairing code") }
                next[phone] = .init(code: code, known: known)
            }
            phoneMachines.set(next)
            reply(["t": "machines-set"])
        case "machines":
            // Only the phone this line belongs to (`seen`), only its own list.
            guard let phone = client.phone, let list = phoneMachines.all[phone] else { return reply(["t": "machines"]) }
            reply(["t": "machines", "code": list.code, "known": list.known])
        case "phones-seen":
            // "now": the Mac reads times against this clock, not its own.
            reply(["t": "phones-seen", "seen": phoneSeen.wire, "now": Date().timeIntervalSince1970])
        case "observe":
            client.observing = true
            reply(["t": "observing", "sessions": sessions.values.sorted { $0.started < $1.started }.compactMap { statusEntry($0.id) }])
        case "meta":
            var unknown: [String] = []
            for entry in (m["sessions"] as? [[String: Any]] ?? []).prefix(Self.maxMetaBatch) {
                guard let s = entry["session"] as? String, let id = UUID(uuidString: s), sessions[id] != nil else {
                    unknown.append(entry["session"] as? String ?? "")
                    continue
                }
                board.setMeta(entry, for: id)
                if !client.isPhone, let owner = m["owner"] as? String { pushDesk.told(id, by: owner) }
            }
            flushBoardSoon()
            reply(["t": "meta", "unknown": unknown])
        case "answer":
            guard let (session, s) = running() else { return }
            guard let prompt = m["prompt"] as? String, let allow = m["allow"] as? Bool else { return fail("Invalid answer.") }
            if board.piConfirmation(session) == prompt {
                // The extension also checks the prompt ID at the point of input, after any local keys.
                guard let nonce = PiConfirmation.nonce(prompt), let reviewed = m["reviewed"] as? String,
                      let current = PiConfirmation.request(lines: s.screen.text(viewport: true).components(separatedBy: "\n"), token: prompt),
                      (!allow || current.yesSelected), current.text.utf8.elementsEqual(reviewed.utf8) else { return fail("The Pi prompt changed. Review it again.") }
                s.input(Data("\u{1b}[?7501;\(nonce);\(allow ? 1 : 0)z".utf8))
                board.dropPiConfirmation(session)
            } else if board.prompt(session) == prompt {
                s.input(Data((allow ? "1" : "\u{1b}").utf8))
                board.apply(allow ? .userSubmitted : .userCancelled, to: session)
            } else {
                return fail("That prompt is no longer up.")
            }
            flushBoardSoon()
            reply(["t": "answered"])
        case "choose":
            // Claude's question: the picks typed one key at a time, as a hand would (a burst reads as text).
            guard let (session, s) = running() else { return }
            guard let q = board.question(session), m["question"] as? String == q.id.uuidString,
                  let questions = ClaudeQuestion.parse(q.json), let picks = m["picks"] as? [[Int]],
                  let keys = ClaudeQuestion.keys(questions, picks: picks) else {
                return fail("That question is no longer up.")
            }
            board.apply(.userSubmitted, to: session)
            flushBoardSoon()
            for (i, key) in keys.enumerated() {
                queue.asyncAfter(deadline: .now() + Self.keyGap * Double(i)) { [weak self] in
                    if self?.sessions[session] === s { s.input(key) }
                }
            }
            reply(["t": "chosen"])
        case "hello":
            if client.reach == .chats {
                // Nothing about the machine and its sessions.
                return reply(["t": "hello", "version": ServerWire.version, "server": "corral-server", "instance": instance, "features": Self.features,
                              "restricted": true, "reach": client.reach.rawValue])
            }
            if m["client"] as? String == "app" { client.isApp = true }
            reply(["t": "hello", "version": ServerWire.version, "server": "corral-server", "pid": Int(getpid()),
                   "instance": instance, "sessions": sessions.count, "memory": Self.footprintMB(), "os": Self.os,
                   "home": home, "shell": loginShell, "features": Self.features,
                   "agents": AgentCommands.present(home: home, path: searchPath),
                   "build": manifest?.build ?? NSNull(), "app": manifest?.version ?? NSNull(),
                   "logoutEnds": Logind.logoutEndsServer(user: NSUserName()) ?? NSNull(),
                   "hostKeys": SSHHostKeys.local(), "tailnet": NetworkAddresses.local().tailnet,
                   "restricted": client.reach != .everything, "reach": client.reach.rawValue])
        case "subscribe":
            client.subscribed = true
            client.stays = m["stays"] as? Bool == true
            reply(["t": "subscribed"])
            for line in held[heldHead...] { client.send(Self.hookFrame(line, held: true), hook: line) }
            held.removeAll()
            heldHead = 0
            heldBytes = 0
            scheduleIdleCheck()
        case "unsubscribe":
            client.subscribed = false
            appLeft()
            if let owner = client.botOwner { desk.left(owner) }
            remoteIO.disconnected(client.remoteIOID)
            client.remoteIOID = UUID()
            dropControls(of: client)
            dropPhoneAsks(of: client)
            reply(["t": "unsubscribed"])
        case RemoteIO.feature:
            guard client.subscribed else { return fail("Transfers need the app connection") }
            let owner = client.remoteIOID
            remoteIO.request(m, bytes: bytes, client: owner, home: home) { [weak client] answer in
                guard let client, client.remoteIOID == owner else { return }
                var answer = answer
                answer["id"] = id
                answer["t"] = RemoteIO.feature
                client.send(ServerWire.json(answer))
            }
        case "app":
            guard let request = m["request"] as? [String: Any] else { return fail("Nothing asked.") }
            // Bots that run here: also with their Mac away.
            if client.isPhone, client.reach != .watching, let answer = desk.phone(request, client.phone, guest: client.reach == .chats) { return reply(answer) }
            // Corral's own connection, never a phone's.
            guard let app = clients.values.first(where: { $0.subscribed && $0.isApp && !$0.isPhone }) else {
                guard client.reach == .everything, let answer = standIn(request) else { return reply(Self.closed("Corral on your Mac isn't connected here right now.")) }
                return reply(answer)
            }
            guard phoneAsks.count < Self.maxControls else { return fail("Too many requests at once.") }
            nextControl += 1
            phoneAsks[nextControl] = (ObjectIdentifier(client), id, ObjectIdentifier(app))
            app.send(ServerWire.json(["t": "phone", "phone": nextControl, "request": request, "restricted": client.reach != .everything, "reach": client.reach.rawValue,
                                       "by": client.phone?.uuidString ?? ""]))
        case "phoneReply":
            guard let n = m["phone"] as? Int, let ask = phoneAsks[n], ask.app == ObjectIdentifier(client) else { return }
            phoneAsks[n] = nil
            var answer = m["reply"] as? [String: Any] ?? ["ok": false, "error": "No answer from Corral."]
            answer["t"] = answer["ok"] as? Bool == false ? "error" : "app"
            answer["id"] = ask.id
            clients[ask.asker]?.send(ServerWire.json(answer))
        case "controlReply":
            guard let n = m["control"] as? Int, let c = controls[n], c.client == ObjectIdentifier(client) else { return }
            let answer = m["reply"] as? [String: Any] ?? ["ok": false, "error": "No answer from Corral."]
            if m["more"] as? Bool == true {
                c.connection.push(answer)
            } else {
                controls[n] = nil
                c.connection.reply(answer)
            }
        case "quit":
            reply(["t": "quitting"])
            queue.async { [weak self] in
                guard let self else { return }
                let groups = self.sessions.values.map(\.pid) + self.closing.values.map(\.pid)
                self.shutdown()
                // What ignored the hangup goes too (terminate's own SIGKILL would come after the exit).
                self.queue.asyncAfter(deadline: .now() + 2) {
                    for pid in groups where pid > 1 { kill(-pid, SIGKILL) }
                    self.onExit()
                }
            }
        case "list":
            reply(["t": "list", "version": ServerWire.version, "instance": instance,
                   "sessions": sessions.values.sorted { $0.started < $1.started }.map { $0.info.merging(desk.has($0.id) ? ["bot": true] : [:]) { $1 } }])
        case "spawn":
            let sid = session ?? UUID()
            guard sessions[sid] == nil else {
                return reply(["t": "error", "code": "exists", "error": "session \(sid.uuidString) exists"])
            }
            var cwd = TerminalEnvironment.resolve(m["cwd"] as? String ?? home, home: home)
            let launch: TerminalEnvironment.Launch
            if let terminal = m["terminal"] as? [String: Any] {
                (launch, cwd) = terminalLaunch(m, terminal: terminal, session: sid, cwd: cwd)
            } else {
                guard let path = m["path"] as? String, !path.isEmpty else { return fail("spawn needs a path") }
                launch = .init(path: path, args: m["args"] as? [String] ?? [], env: m["env"] as? [String: String] ?? [:])
            }
            let cols = UInt16(clamping: m["cols"] as? Int ?? 80), rows = UInt16(clamping: m["rows"] as? Int ?? 24)
            do {
                let s = try open(sid, launch, cwd: cwd, cols: cols, rows: rows)
                reply(["t": "spawned", "session": sid.uuidString, "pid": Int(s.pid)])
            } catch {
                fail("spawn failed: \(error)")
            }
        case "attach":
            guard let (session, s) = running() else { return }
            if m["viewport"] as? Bool == true { client.showsViewport(backlog: viewportBacklog) }
            client.attached.insert(session)
            reply(["t": "attached", "session": session.uuidString, "seq": s.seq, "cols": Int(s.screen.cols), "rows": Int(s.screen.rows)])
            snapshot(s, to: client)
        case "detach":
            if let session { client.forget(session) }
            reply(["t": "detached"])
        case "resize":
            guard let (session, s) = running() else { return }
            s.resize(cols: UInt16(clamping: m["cols"] as? Int ?? 0), rows: UInt16(clamping: m["rows"] as? Int ?? 0))
            reply(["t": "resized"])
            // Observers draw the screen themselves: they need the new grid, behind the output before it.
            let size = ServerWire.json(["t": "size", "session": session.uuidString, "cols": Int(s.screen.cols), "rows": Int(s.screen.rows)])
            for c in clients.values where c.observing && c.attached.contains(session) && c !== client {
                c.send(size, after: session)
            }
        case "close":
            let ids = session.map { [$0] } ?? (m["sessions"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
            let found = ids.compactMap { sessions[$0] }
            guard !found.isEmpty else { return fail("no session") }
            found.forEach(end)
            reply(["t": "closing"])
        case "interrupt":
            // Ctrl-C, written here: a pane about to go may not get it through.
            guard let (session, s) = running() else { return }
            s.input(Data([0x03]))
            holds[session] = nil
            board.apply(.interrupted, to: session)
            flushBoardSoon()
            reply(["t": "ok"])
        case "text":
            guard let (_, s) = running() else { return }
            // `history`: only what scrolled off the screen.
            let past = m["history"] as? Bool == true, text = past ? s.screen.history() : s.screen.text()
            reply(["t": "text", past ? "history" : "text": text.utf8.count > Self.maxText ? String(decoding: text.utf8.suffix(Self.maxText), as: UTF8.self) : text])
        case "foreground":
            // The app's agent detection reads the terminal's foreground process: its own pane's is the
            // attach client.
            guard let (_, s) = running() else { return }
            var pid = s.foregroundPid
            var agent = pid > 0 ? ProcessInspector.agent(pid: pid) : nil
            // A shell that didn't exec its command (dash's `sh -c`): the agent is its child, in its group
            // (a job stopped or in the background at a prompt has a group of its own).
            if agent == nil || agent == .shell, pid > 0, let child = ProcessInspector.children(of: pid).lazy
                .filter({ getpgid($0) == getpgid(pid) })
                .compactMap({ c in ProcessInspector.agent(pid: c).map { (c, $0) } }).first(where: { $0.1 != .shell }) {
                (pid, agent) = child
            }
            var answer: [String: Any] = ["t": "foreground", "pid": Int(pid)]
            // A client on another machine can't look at this one's processes.
            if let agent { answer["agent"] = agent.rawValue }
            if pid > 0, m["background"] as? Bool == true {
                answer["background"] = ProcessInspector.claudeBackgroundShells(agent: pid).map { Int($0) }
            }
            reply(answer)
        case "watch":
            let pids = (m["pids"] as? [Int] ?? []).compactMap(pid_t.init(exactly:)).filter { $0 > 0 }
            // Over the client's limit: named, so it doesn't wait for a gone that never comes.
            let refused = pids.filter { !client.watch($0) }
            reply(refused.isEmpty ? ["t": "watching"] : ["t": "watching", "refused": refused.map(Int.init)])
        case "ls":
            let path = TerminalEnvironment.resolve(m["path"] as? String ?? "~", home: self.home)
            let hidden = m["hidden"] as? Bool == true, home = self.home
            // Off the queue that pumps the terminals: a slow mount mustn't stall them.
            listing.async {
                let fm = FileManager.default
                let names = try? fm.contentsOfDirectory(atPath: path)
                let dirs = (names ?? []).filter { name in
                    var isDir: ObjCBool = false
                    return (hidden || !name.hasPrefix(".")) && fm.fileExists(atPath: path + "/" + name, isDirectory: &isDir) && isDir.boolValue
                }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                later(names == nil
                    ? ["t": "error", "error": "can't read \(path)"]
                    : ["t": "ls", "path": path, "home": home, "dirs": Array(dirs.prefix(Self.maxListing)),
                       "truncated": dirs.count > Self.maxListing])
            }
        case "skills", "skill-put", "skill-set", "skill-remove":
            let executable = self.executable
            skillQueue.async { [weak self] in
                guard let self else { return }
                later(Self.skillReply(m, self.skills, executable: executable))
            }
        case "bot-home":
            let homes = botHomes, home = self.home
            // Behind the login shell's look for the agents' folders, those it found included.
            skillQueue.async { [weak self] in
                guard let self else { return }
                let conversations = Conversation.Roots.standard(self.queue.sync { self.agentEnvironment })
                later(homes.reply(m, home: home, conversations: conversations) { Integrations.hostHooks($0, self.skills) })
            }
        case BotWire.feature:
            guard client.subscribed, !client.isPhone, let owner = m["owner"] as? String, !owner.isEmpty else { return fail("Only the app's connection may change bots") }
            client.botOwner = owner
            reply(desk.request(m, owner: owner))
        case PushOrder.feature:
            guard client.subscribed, !client.isPhone, let owner = m["owner"] as? String, !owner.isEmpty else { return fail("Only the app's connection may set up notifications") }
            client.botOwner = owner
            pushDesk.set(BotWire.value(PushOrder.self, m["order"]), owner: owner)
            reply(["t": PushOrder.feature, "can": PushSender.canSend])
        case "push-taken":
            if client.subscribed, !client.isPhone, let n = m["push"] as? Int { pushDesk.taken(n) }
        case "media", "media-read", "media-thumb":
            // The agent's folder (its hooks report it), else where the session started.
            guard let (session, s) = running("This session has ended.") else { return }
            let root = board.statuses[session]?.cwd ?? s.cwd, since = s.started, home = self.home
            // A walk stuck on a hung mount holds the queue: one more list of that folder may wait (it then
            // gets the first's result), later ones don't pile up.
            let walk = m["t"] as? String == "media" ? root + "|" + String(since.timeIntervalSince1970) : nil
            if let walk {
                guard mediaWalks[walk, default: 0] < 2 else { return fail("Still looking through the session’s folder. Try again in a moment.") }
                mediaWalks[walk, default: 0] += 1
            }
            let talk = conversation(session), earlier = board.earlier[session] ?? [], env = agentEnvironment
            mediaQueue.async { [weak self, weak client] in
                let of: SessionMedia.Of = walk == nil || !["claude", "codex", "pi"].contains(talk.agent) ? .folder
                    : .conversations(session, Conversation.all(agent: talk.agent, path: talk.path, id: talk.id, earlier: earlier, roots: .standard(env)))
                var o = Self.mediaReply(m, root: root, home: home, since: since, of: of)
                o["id"] = id
                self?.queue.async {
                    // Closed meanwhile: what was read for it goes too.
                    if self?.sessions[session] == nil { MediaMentions.forget(session) }
                    if let walk, let self {
                        self.mediaWalks[walk, default: 1] -= 1
                        if self.mediaWalks[walk] == 0 { self.mediaWalks[walk] = nil }
                    }
                    // Parts go behind keys' echo and pings.
                    client?.sendBulk(ServerWire.json(o))
                }
            }
        case BotFiles.feature:
            // For the Mac whose bot it is; phones get it from there.
            guard !client.isPhone else { return fail("Ask the Mac for it.") }
            let home = home, homes = botHomes
            attachmentQueue.async { later(BotFiles.reply(m, home: home, homes: homes), bulk: true) }
        case AttachedFile.feature:
            if client.reach == .chats {
                // On the Mac it is paired with (its Corral left the phone's list here), or where a bot shared with it runs.
                guard let phone = client.phone, phoneMachines.all[phone] != nil || desk.shares(with: phone) else { return fail("Files need the Mac this chat was shared from.") }
                var used: (since: Date, bytes: Int) = guestUploads[phone].flatMap { $0.since.timeIntervalSinceNow > -86_400 ? $0 : nil } ?? (Date(), 0)
                used.bytes += (m["data"] as? String)?.utf8.count ?? 0
                guard used.bytes <= Self.maxGuestUploads else { return fail("That is enough for today. Try again tomorrow.") }
                guestUploads[phone] = used
            }
            let agent = (m["session"] as? String).flatMap(UUID.init(uuidString:)).map { conversation($0).agent }
            attachmentQueue.async { [attachments] in
                var o = attachments.reply(m)
                if let path = o["path"] as? String { o["mention"] = AttachedFile.split("\"\(path)\"").files.first?.mention(agent: agent) }
                later(o)
            }
        case "conversation", "conversation-image":
            // What the terminal shows over time, as messages: watching, so approve-only phones may too.
            guard let (session, s) = running("This session has ended.") else { return }
            let status = board.statuses[session]
            let (agent, conversationId, path) = conversation(session)
            let image = (m["t"] as? String == "conversation-image" ? m["at"] as? NSNumber : nil)?.int64Value, n = m["n"] as? Int ?? 0, side = m["pixels"] as? Int
            if m["t"] as? String != "conversation", image == nil || agent == "opencode" { return fail("No image there.") }
            // `before`: an earlier page, ending where the phone's first message starts. `since`: the size of `file` at the
            // phone's last look; it keeps what it has of that one and gets only what is new.
            let had = m["file"] as? String
            let since = (m["since"] as? NSNumber)?.int64Value, before = (m["before"] as? NSNumber)?.int64Value
            let started = s.started.timeIntervalSince1970
            var env = agentEnvironment
            env["PATH"] = searchPath
            let send: ([String: Any]) -> Void = { fields in
                var o = fields
                o["t"] = fields["error"] == nil ? "conversation" : "error"
                o["agent"] = agent
                later(o, bulk: true)
            }
            guard agent == "opencode" else {
                let key = [agent, path ?? "", conversationId ?? ""].joined(separator: "\u{0}")
                let found = board.places[session].flatMap { $0.key == key ? $0.place : nil }
                // Something was said there (Claude writes the first message after its hook), or taken up again: no file
                // then isn't an empty conversation.
                let isBegun = status.map { $0.turn > ($0.activity == .working ? 1 : 0) } == true || board.resumed.contains(session)
                return conversationQueue.async { [weak self] in
                    // Found elsewhere, until the file its hooks name is written.
                    let known = found.flatMap { k in k.path == path || path.map(FileManager.default.fileExists(atPath:)) != true ? k : nil }
                    let place = known ?? Conversation.locate(agent: agent, path: path, id: conversationId, roots: .standard(env))
                    if image == nil, isBegun, place?.isThere != true {
                        return send(["messages": [], "missing": true, "note": "Its transcript wasn’t found on this computer. The agent may have moved or deleted it. The terminal still shows the session."])
                    }
                    if let image {
                        // `file`: the conversation the phone means; after a `/clear` the same place is in another.
                        guard let place, place.parts.last == m["file"] as? String, let data = Conversation.picture(agent: agent, place, at: image, n: n, side: side) else {
                            return later(["t": "error", "error": "This image can’t be shown."])
                        }
                        return later(["t": "conversation-image", "data": data.base64EncodedString()], bulk: true)
                    }
                    guard let place, let page = Conversation.read(agent: agent, place, before: before, since: since, newOnly: had != nil && had == place.parts.last) else { return send(["messages": []]) }
                    if known == nil { self?.queue.async { if self?.sessions[session] === s { self?.board.places[session] = (key, place) } } }
                    // `file`: a new conversation (Claude's /clear) starts the phone's list over.
                    let file = place.parts.last ?? ""
                    guard let messages = page.messages else { return send(["unchanged": true, "size": page.size, "file": file]) }
                    var o: [String: Any] = ["messages": messages.map(\.wire), "size": page.size, "start": page.start, "file": file]
                    // What an agent that was ended left in its queue isn't waiting any more.
                    let queued = page.queued.filter { ($0.ts ?? .infinity) >= started }
                    if !queued.isEmpty { o["queued"] = queued.map(\.wire) }
                    send(o)
                }
            }
            guard let conversationId else { return send(["messages": []]) }
            if let last = board.exports[session], last.conversation == conversationId, Self.reusesExport(taken: last.at, status: status) {
                return send(["messages": last.messages.map(\.wire)])
            }
            // One export per session at a time; later asks wait for it.
            let running = exportWaiters[session] != nil
            exportWaiters[session, default: []].append(send)
            guard !running else { return }
            // As of its start: what changes meanwhile isn't in it.
            let asked = Date()
            exportOpenCode(conversationId, env) { [weak self] messages in
                guard let self else { return }
                let waiting = self.exportWaiters.removeValue(forKey: session) ?? []
                guard self.sessions[session] === s else { return waiting.forEach { $0(["error": "This session has ended."]) } }
                if let messages { self.board.exports[session] = (conversationId, asked, messages) }
                let reply: [String: Any] = messages.map { ["messages": $0.map(\.wire)] }
                    ?? ["messages": [], "note": "OpenCode didn’t hand out this conversation."]
                waiting.forEach { $0(reply) }
            }
        case "transcripts", "read", "forget":
            let files = transcripts
            listing.async { later(Self.transcriptReply(m, files) ?? ["t": "error", "error": "no such transcript"]) }
        default:
            fail("unknown message")
        }
    }

    private func open(_ id: UUID, _ launch: TerminalEnvironment.Launch, cwd: String, cols: UInt16, rows: UInt16) throws -> Session {
        let s = try Session(id: id, path: launch.path, argv0: launch.argv0, args: launch.args, env: launch.env,
                            cwd: cwd, cols: cols, rows: rows, queue: queue)
        s.onOutput = { [weak self, weak s] data, seq in
            guard let self, let s else { return }
            if self.board.piReviewDue(s.id) != nil { self.reviewPiSoon(s.id) }
            // Built once, and only when a client shows the session.
            var frame: Data?
            for c in self.clients.values where c.attached.contains(s.id) {
                // A snapshot waiting for a boundary goes now if this output reached one (it
                // holds this output).
                if c.waiting.contains(s.id) {
                    if s.atBoundary { self.sendSnapshot(s, to: c) }
                } else {
                    if frame == nil { frame = ServerWire.output(session: s.id, seq: seq, bytes: data) }
                    c.send(frame!, output: s.id)
                }
            }
        }
        s.onStatus = { [weak self, weak s] report in
            guard let self, let s, self.sessions[s.id] === s,
                  let line = ProgramStatus.hookLine(session: s.id, report) else { return }
            self.hooked([(line, s.id, HookWire.decode(line: line)?.event)])
        }
        s.onResume = { [weak self, weak s] command in
            guard let self, let s, self.sessions[s.id] === s,
                  let line = ProgramResume.hookLine(session: s.id, command) else { return }
            self.hooked([(line, s.id, HookWire.decode(line: line)?.event)])
        }
        // An agent killed or crashed says no end: its status would stay, and the app (closed meanwhile, maybe) refuse the next
        // one's hooks. One stopped (Ctrl-Z) or in the background still runs.
        s.onPrompt = { [weak self, weak s] in
            guard let self, let s, self.sessions[s.id] === s, let status = self.board.statuses[s.id], status.agent == .claude || status.agent == .codex,
                  let pid = status.agentPid, kill(pid, 0) != 0, errno == ESRCH,
                  let line = HookWire.encode(surface: s.id.uuidString, agent: status.agent.rawValue, event: AgentLaunch.exitEvent, payload: [:]) else { return }
            self.hooked([(line, s.id, HookWire.decode(line: line)?.event)])
        }
        s.onExit = { [weak self, weak s] code in
            guard let self, let s, self.sessions[s.id] === s else { return }
            self.sessions[s.id] = nil
            self.holds[s.id] = nil
            self.board.remove(s.id)
            self.pushDesk.gone(s.id)
            self.desk.gone(s.id)
            let note = ServerWire.json(["t": "exited", "session": s.id.uuidString, "code": Int(code)])
            for c in self.clients.values where c.reach != .chats { c.forget(s.id); c.send(note, after: s.id) }
            self.scheduleIdleCheck()
        }
        sessions[id] = s
        board.open(id)
        flushBoardSoon()
        idleWork?.cancel()
        s.start()
        return s
    }

    /// Keys that went into a session, from whoever.
    func typed(_ bytes: Data, into id: UUID) {
        board.typed(bytes, into: id)
        if ClaudeInterrupt.mayStop(bytes) { checkInterrupt(id) }
        flushBoardSoon()
    }

    /// Off the terminals' queue.
    static func skillReply(_ m: [String: Any], _ skills: SkillFolders, executable: URL?) -> [String: Any] {
        let agent = m["agent"] as? String ?? "", name = m["name"] as? String ?? ""
        do {
            switch m["t"] as? String {
            case "skills":
                skills.sweep()
                return ["t": "skills", "present": SkillFolders.agents.filter(skills.present), "skills": skills.list().map(\.wire)]
            case "skill-put":
                let files = (m["files"] as? [[String: Any]] ?? []).compactMap(SkillFolders.File.init(wire:))
                try skills.put(agent: agent, name: name, files: files, enabled: m["enabled"] as? Bool ?? true)
                if name == AgentSkill.name, files.contains(where: { String(decoding: $0.data, as: UTF8.self).contains(AgentSkill.marker) }) {
                    _ = try? CommandLineLink.ensure(home: URL(fileURLWithPath: skills.home), executable: executable)
                }
            case "skill-set":
                try skills.set(agent: agent, name: name, enabled: m["enabled"] as? Bool ?? true)
            case "skill-remove":
                try skills.remove(agent: agent, name: name)
            default: break
            }
            return ["t": "skill", "ok": true]
        } catch {
            return ["t": "error", "error": error.localizedDescription]
        }
    }

    /// A session's agent ("" for a shell), and what tells where its transcript is.
    func conversation(_ session: UUID) -> (agent: String, id: String?, path: String?) {
        let status = board.statuses[session], meta = board.metas[session] ?? [:]
        return (status.flatMap { $0.agent == .shell ? nil : $0.agent.rawValue } ?? meta["agent"] ?? "",
                status?.agentSessionId ?? meta["conversation"], board.transcripts[session])
    }

    /// Off the terminals' queue.
    static func mediaReply(_ m: [String: Any], root: String, home: String, since: Date, of: SessionMedia.Of = .folder) -> [String: Any] {
        if m["t"] as? String == "media" {
            switch SessionMedia.list(root: root, home: home, since: since, of: of) {
            case .success(let r):
                return ["t": "media", "files": r.entries.map(\.wire), "truncated": r.truncated, "incomplete": r.incomplete]
            case .failure(.tooBroad):
                // Not an error: nothing to retry.
                return ["t": "media", "files": [Any](), "truncated": false,
                        "note": "This session runs in the home folder or above it. Images and videos show here for sessions in a project folder."]
            case .failure: return ["t": "error", "error": "The session’s folder can’t be read."]
            }
        }
        if m["t"] as? String == "media-thumb" {
            #if canImport(ImageIO)
            if let path = m["path"] as? String,
               let r = SessionMedia.thumbnail(root: root, home: home, since: since, path: path,
                                              pixels: (m["pixels"] as? NSNumber)?.intValue ?? 312) {
                return ["t": "media-thumb", "data": r.data.base64EncodedString(), "modified": r.modified]
            }
            #endif
            return ["t": "error", "error": "No preview."]
        }
        guard let path = m["path"] as? String, let offset = (m["offset"] as? NSNumber)?.int64Value,
              let r = SessionMedia.read(root: root, home: home, since: since, path: path, offset: offset,
                                        length: (m["length"] as? NSNumber)?.intValue ?? SessionMedia.maxRead) else {
            return ["t": "error", "error": "It was moved, changed or deleted. Pull down to refresh."]
        }
        return ["t": "media-read", "data": r.data.base64EncodedString(), "size": r.size, "modified": r.modified]
    }

    /// Off the terminals' queue: file reads may be slow.
    static func transcriptReply(_ m: [String: Any], _ files: TranscriptFiles) -> [String: Any]? {
        switch m["t"] as? String {
        case "transcripts":
            let (entries, truncated) = files.list()
            return ["t": "transcripts", "claude": files.claude, "pi": files.pi, "files": entries.map(\.wire), "truncated": truncated]
        case "read":
            guard let agent = m["agent"] as? String, let path = m["path"] as? String,
                  let offset = (m["offset"] as? NSNumber)?.int64Value,
                  let r = files.read(agent: agent, rel: path, offset: offset,
                                     length: (m["length"] as? NSNumber)?.intValue ?? TranscriptFiles.maxRead) else { return nil }
            return ["t": "read", "data": r.data.base64EncodedString(), "size": r.size, "inode": r.inode]
        case "forget":
            let list = (m["files"] as? [[String: Any]] ?? []).compactMap { f -> (agent: String, rel: String)? in
                guard let a = f["agent"] as? String, let p = f["path"] as? String else { return nil }
                return (a, p)
            }
            return ["t": "forgot", "count": files.remove(list)]
        default:
            return nil
        }
    }

    /// A session set up here (`spawn` with `terminal`), and the directory it starts in (home when the
    /// one asked for isn't there, as the app does).
    private func terminalLaunch(_ m: [String: Any], terminal: [String: Any], session: UUID,
                                cwd: String) -> (TerminalEnvironment.Launch, String) {
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue ? cwd : home
        var l = TerminalEnvironment.launch(
            command: (m["command"] as? String).flatMap { $0.isEmpty ? nil : $0 }, shell: loginShell, base: environment,
            resources: resources, features: terminal["features"] as? String, version: terminal["version"] as? String,
            home: home, darwin: Self.isDarwin, locale: locale)
        l.env[CorralCLI.sessionVariable] = session.uuidString
        l.env.merge(m["env"] as? [String: String] ?? [:]) { $1 }
        if let settings = Integrations.hostClaudeSettings(environment: environment) {
            // Corral starts Claude fullscreen; picking the classic renderer on this machine wins.
            if Integrations.claudePicksClassic(settings: settings) { l.env[AgentLaunch.claudeFullscreen] = nil }
            if (m["command"] as? String)?.contains(AgentLaunch.claudeFollows) == true,
               Integrations.claudeFollowsTerminal(settings: settings) { l.env[AgentLaunch.claudeFollows] = "1" }
        }
        // Who the hooks are for: the server takes only its own sessions' (`hooked`).
        l.env["CORRAL_SURFACE_ID"] = session.uuidString
        l.env["CORRAL_SOCKET"] = hookPath
        l.env["CORRAL_CONTROL"] = controlPath
        l.env["CORRAL_HOOK"] = hookBinary
        l.env["PWD"] = dir
        return (l, dir)
    }

    private var phoneLines: String { (try? String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8)) ?? "" }

    /// sshd reads a line only as a connection begins: one whose line is gone, over or changed since ends here.
    private func checkPhones() {
        let text = phoneLines
        for c in clients.values {
            guard let phone = c.phone, let rule = c.rule else { continue }
            if rule.isOver || AuthorizedKeys.rule(of: phone, in: text) != rule { c.close() }
        }
        awaitExpiry()
    }

    /// Looks again when the next open one's key ends.
    private func awaitExpiry() {
        phoneExpiry?.cancel()
        phoneExpiry = nil
        guard let next = clients.values.compactMap({ $0.rule?.expires }).min() else { return }
        let work = DispatchWorkItem { [weak self] in self?.checkPhones() }
        phoneExpiry = work
        queue.asyncAfter(wallDeadline: .now() + max(1, next.timeIntervalSinceNow + 1), execute: work)
    }

    /// How many connections `phone` has.
    func phoneClients(_ phone: UUID) -> Int { clients.values.count { $0.phone == phone } }

    /// A phone's request while no Corral is connected here: a new session starts all the same, and the Mac lists it once
    /// it is back. Not on the Mac itself, whose Corral ends what it doesn't know.
    private func standIn(_ request: [String: Any]) -> [String: Any]? {
        guard let machine = request["machine"] as? String, machine != PairingInfo.Machine.thisMac else { return nil }
        let agents = AgentKind.allCases.filter { $0.launchCommand.map(AgentCommands.present(home: home, path: searchPath).contains) ?? true }
        switch request["cmd"] as? String {
        case "places":
            var dirs: [String] = []
            for s in sessions.values.sorted(by: { $0.started > $1.started }) where board.metas[s.id]?["bot"] == nil && !dirs.contains(s.cwd) { dirs.append(s.cwd) }
            return ["t": "app", "ok": true, "agents": agents.filter { $0 != .shell }.map(\.rawValue) + ["shell"], "dirs": Array(dirs.prefix(20))]
        case "new":
            guard let agent = (request["agent"] as? String).flatMap(AgentKind.init(rawValue:)), agents.contains(agent) else {
                return ["t": "error", "error": "That agent isn't available there."]
            }
            let asked = (request["cwd"] as? String ?? "").trimmingCharacters(in: .whitespaces), cwd = TerminalEnvironment.resolve(asked.isEmpty ? "~" : asked, home: home)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else { return ["t": "error", "error": "There is no folder \(asked) there."] }
            let conversation = agent == .claude ? UUID().uuidString.lowercased() : nil
            let env = agent == .claude ? [AgentLaunch.claudeFullscreen: "1"] : [:]
            let id = UUID()
            let input = agent.startInput(sessionId: conversation).map { AgentLaunch.followingTerminal($0, extra: [], onHost: true) }
            let (launch, dir) = terminalLaunch(["command": input.map(AgentLaunch.remoteCommand(input:)) ?? "", "env": env], terminal: [:], session: id, cwd: cwd)
            do { _ = try open(id, launch, cwd: dir, cols: 100, rows: 40) } catch { return ["t": "error", "error": "It couldn't start: \(error)"] }
            var meta = ["title": agent.displayName, "agent": agent.rawValue]
            meta["conversation"] = conversation
            _ = board.setMeta(meta, for: id)
            return ["t": "app", "ok": true, "session": id.uuidString]
        default: return nil
        }
    }

    /// Gone at once, so the same id can start again (undo close) while its process still ends.
    func end(_ s: Session) {
        sessions[s.id] = nil
        holds[s.id] = nil
        board.remove(s.id)
        pushDesk.gone(s.id)
        desk.gone(s.id)
        closing[ObjectIdentifier(s)] = s
        s.onOutput = { _, _ in }
        s.onStatus = { _ in }
        s.onResume = { _ in }
        s.onPrompt = {}
        s.onExit = { [weak self, weak s] _ in
            guard let self, let s else { return }
            self.closing[ObjectIdentifier(s)] = nil
            self.scheduleIdleCheck()
        }
        let note = ServerWire.json(["t": "exited", "session": s.id.uuidString, "code": 128 + Int(SIGHUP)])
        for c in clients.values where c.reach != .chats { c.forget(s.id); c.send(note, after: s.id) }
        s.terminate()
    }

    /// Esc / Ctrl-C in a working Claude session: its notice on screen ends the turn for observers too
    /// (as the app's `checkInterrupt`). Bounded: three looks, only after those keys.
    private func checkInterrupt(_ id: UUID) {
        guard let st = board.statuses[id], st.agent == .claude, st.activity == .working else { return }
        let turn = st.turn
        for delay in ClaudeInterrupt.checks {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, let s = self.sessions[id], let st = self.board.statuses[id],
                      st.agent == .claude, st.activity == .working, st.turn == turn, ClaudeInterrupt.shown(s.screen.text(viewport: true)) else { return }
                self.holds[id] = nil
                self.board.apply(.interrupted, to: id)
                self.flushBoardSoon()
            }
        }
    }

    /// A snapshot for `client`, taken where the session's output sits between terminal sequences: in
    /// the middle of one, the rest of it would arrive after the reset as text. Its output for this
    /// client waits meanwhile; after `boundaryWait` it goes regardless (a program stuck mid-sequence).
    private func snapshot(_ s: Session, to client: Client) {
        if s.atBoundary { return sendSnapshot(s, to: client) }
        client.awaitSnapshot(of: s.id)
        queue.asyncAfter(deadline: .now() + boundaryWait) { [weak self, weak client, weak s] in
            guard let self, let client, let s, client.waiting.contains(s.id), client.attached.contains(s.id),
                  self.sessions[s.id] === s else { return }
            self.sendSnapshot(s, to: client)
        }
    }

    /// A fresh terminal state, then what `s` shows now: the client looks as if it had been there all
    /// along. Live output follows from `s.seq` on.
    private func sendSnapshot(_ s: Session, to client: Client) {
        let bytes = Data("\u{1b}c".utf8) + s.screen.snapshot(viewport: client.viewportOnly)
        let frames = stride(from: 0, to: bytes.count, by: snapshotChunk).map {
            ServerWire.output(session: s.id, seq: s.seq, bytes: bytes.subdata(in: $0..<min($0 + snapshotChunk, bytes.count)))
        }
        client.sendSnapshot(frames, of: s.id)
    }

    // MARK: corral

    /// A `corral` request from this machine, for an app connected to it.
    private func relay(_ asked: [String: Any], _ connection: ControlServer.Connection, _ ticket: ControlTicket) {
        var request = asked
        // The session it comes from, whatever it names (the app's `named`).
        if let id = session(under: connection.terminals) { request["caller"] = id.uuidString }
        // Its bots' triggers are here, also with no app connected.
        if request["cmd"] as? String == "trigger" {
            let bot = request["bot"] as? String ?? ""
            let why = desk.call(bot, request["name"] as? String ?? "", input: request["input"] as? String,
                                caller: (request["caller"] as? String).flatMap(UUID.init(uuidString:)))
            return connection.reply(why.map { ["ok": false, "error": $0] } ?? ["ok": true, "note": "Told \(bot)."])
        }
        let mac = clients.values.first(where: \.subscribed)
        if request["cmd"] as? String == "bot", request["action"] as? String == "tell",
           case let caller = (request["caller"] as? String).flatMap(UUID.init(uuidString:)), mac == nil || caller.map(desk.knows) == true {
            let why = desk.tell(request["text"] as? String ?? "", caller: caller)
            return connection.reply(why.map { ["ok": false, "error": $0] } ?? ["ok": true, "note": "Told."])
        }
        guard let app = mac else {
            return connection.reply(["ok": false, "error": "Corral isn't connected to this machine. Open Corral on the Mac "
                + "that has it in Settings › Servers."])
        }
        guard controls.count < Self.maxControls else { return connection.reply(["ok": false, "error": "Too many corral commands at once."]) }
        nextControl += 1
        let n = nextControl
        controls[n] = (connection, ObjectIdentifier(app))
        ticket.number = n
        app.send(ServerWire.json(["t": "control", "control": n, "request": request]))
    }

    private func session(under terminals: [Int]) -> UUID? {
        guard !terminals.isEmpty else { return nil }
        let here = Dictionary(sessions.values.compactMap { s in ProcessInspector.terminal(of: s.pid).map { ($0, s.id) } }) { a, _ in a }
        return terminals.lazy.compactMap { here[$0] }.first
    }

    /// Its client left before the answer: the app stops working on it.
    private func controlGone(_ ticket: ControlTicket) {
        guard let n = ticket.number, let c = controls.removeValue(forKey: n) else { return }
        clients[c.client]?.send(ServerWire.json(["t": "control-gone", "control": n]))
    }

    /// A phone left: its questions go. The app answering them left: they fail.
    private func dropPhoneAsks(of client: Client) {
        let id = ObjectIdentifier(client)
        for (n, ask) in phoneAsks where ask.asker == id || ask.app == id {
            phoneAsks[n] = nil
            if ask.app == id {
                clients[ask.asker]?.send(ServerWire.json(Self.closed("Corral on your Mac disconnected.").merging(["id": ask.id]) { $1 }))
            }
        }
    }

    /// Nobody was there to answer. The phone keeps what it has, unlike after a refusal by the app.
    private static func closed(_ error: String) -> [String: Any] { ["t": "error", "error": error, "closed": true] }

    private func appLeft() {
        guard !clients.values.contains(where: \.subscribed) else { return }
        board.appLeft()
        flushBoardSoon()
    }

    /// The app that had them went: their commands end.
    private func dropControls(of client: Client) {
        let id = ObjectIdentifier(client)
        for (n, c) in controls where c.client == id {
            controls[n] = nil
            c.connection.reply(["ok": false, "error": "Corral disconnected from this machine."])
        }
    }

    // MARK: Hooks

    /// Whether `e` ends a Claude turn that left commands running: held until they are done, so a phone sees the
    /// session at work meanwhile. The app gets the hook and holds it itself.
    private func holdEnd(_ e: HookEvent, of id: UUID) -> Bool {
        guard let s = board.statuses[id], BackgroundHold.applies(to: e, in: s), let pid = e.agentPid ?? s.agentPid else { return false }
        let shells = ProcessInspector.claudeBackgroundShells(agent: pid)
        guard !shells.isEmpty else { return false }
        // The first end stays: an idle notice later must not replace the Stop.
        holds[id] = BackgroundHold(end: holds[id]?.end ?? e, .running(watches: shells.map { shell in
            ExitWatch(pid: shell, queue: queue) { [weak self] in self?.backgroundExited(id, agent: pid) }
        }, remote: []))
        board.apply(.backgroundCommands, to: id)
        return true
    }

    private func backgroundExited(_ id: UUID, agent pid: pid_t) {
        guard let hold = holds[id], hold.isRunning, ProcessInspector.claudeBackgroundShells(agent: pid).isEmpty else { return }
        let ending = BackgroundHold(end: hold.end, .ending)
        holds[id] = ending
        queue.asyncAfter(deadline: .now() + backgroundGrace) { [weak self] in
            guard let self, self.holds[id]?.generation == ending.generation else { return }
            self.holds[id] = nil
            self.board.apply(.hook(ending.end), to: id)
            self.flushBoardSoon()
        }
    }

    /// Only hooks of sessions it runs: a closed session's process, still ending, mustn't reach the app
    /// (its id may already be running again there).
    private func hooked(_ hooks: [(line: Data, surface: UUID, event: HookEvent?)]) {
        let subscribers = clients.values.filter(\.subscribed)
        for (line, surface, event) in hooks {
            guard let shell = sessions[surface]?.pid else { continue }
            if let event {
                if let s = board.statuses[surface], NestedAgents.replaces(event, s, shell: shell) {
                    board.apply(.hook(HookEvent(agent: .shell, event: AgentLaunch.exitEvent)), to: surface)
                }
                if let s = board.statuses[surface], board.nested.covers(event, in: surface, running: s) { continue }
                desk.note(event, in: surface)
                if !holdEnd(event, of: surface) {
                    board.apply(.hook(event), to: surface)
                    // A hook that changes nothing (a compaction, a nested run's) leaves the end held.
                    if board.statuses[surface]?.inBackground != true { holds[surface] = nil }
                }
                if board.piReviewDue(surface) != nil { reviewPiSoon(surface) }
            }
            if subscribers.isEmpty {
                hold(line)
            } else {
                let frame = Self.hookFrame(line, held: false)
                subscribers.forEach { $0.send(frame, hook: line) }
            }
        }
        flushBoardSoon()
    }

    // MARK: Observers

    /// Pi's hook can beat its redraw: its confirmation is offered once this screen shows the selector
    /// the token hashes. Output-driven and bounded (`StatusBoard.maxPiReviews`), only until it's found.
    private func reviewPiSoon(_ id: UUID) {
        guard piReviewsQueued.insert(id).inserted else { return }
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.piReviewsQueued.remove(id)
            guard let s = self.sessions[id], let token = self.board.piReviewDue(id) else { return }
            let review = PiConfirmation.request(lines: s.screen.text(viewport: true).components(separatedBy: "\n"), token: token)
            if self.board.review(id, token: token, review) { self.flushBoardSoon() }
        }
    }

    /// Changed statuses go out once per queue turn, the latest of each.
    private func flushBoardSoon() {
        boardFlush.run(on: queue) { [weak self] in
            guard let self else { return }
            let changed = self.board.takeChanged()
            changed.forEach(self.desk.changed)
            guard !changed.isEmpty else { return }
            let observers = self.clients.values.filter(\.observing)
            guard !observers.isEmpty else { return }
            for id in changed {
                guard var entry = self.statusEntry(id) else { continue }
                entry["t"] = "status"
                let frame = ServerWire.json(entry)
                for c in observers { c.send(frame, status: id) }
            }
        }
    }

    /// With the pid: a session started again under the same id is told apart from the one that ended.
    private func statusEntry(_ id: UUID) -> [String: Any]? {
        guard var entry = board.entry(id), let s = sessions[id] else { return nil }
        entry["pid"] = Int(s.pid)
        return entry
    }

    private func hold(_ line: Data) {
        held.append(line)
        heldBytes += line.count
        while heldBytes > maxHeldHooks, heldHead < held.count {
            heldBytes -= held[heldHead].count
            heldHead += 1
        }
        if heldHead > 256, heldHead * 2 > held.count {
            held.removeFirst(heldHead)
            heldHead = 0
        }
    }

    /// Hooks a subscriber never got, back in front of the held ones.
    private func requeue(_ lines: [Data]) {
        let later = Array(held[heldHead...])
        held = []
        heldHead = 0
        heldBytes = 0
        (lines + later).forEach(hold)
    }

    static func hookFrame(_ line: Data, held: Bool) -> Data {
        var m: [String: Any] = ["t": "hook", "line": String(decoding: line, as: UTF8.self)]
        if held { m["held"] = true }
        return ServerWire.json(m)
    }

    /// The system's language as a LANG this Mac has (Ghostty's `ensureLocale`); elsewhere none.
    static func systemLocale() -> String? {
        guard isDarwin else { return nil }
        let id = Locale.current.identifier.split(separator: "@").first.map(String.init) ?? ""
        let candidate = id + ".UTF-8"
        return !id.isEmpty && FileManager.default.fileExists(atPath: "/usr/share/locale/" + candidate) ? candidate : "en_US.UTF-8"
    }

    static func userShell() -> String {
        if let pw = getpwuid(getuid()), let shell = pw.pointee.pw_shell, shell.pointee != 0 { return String(cString: shell) }
        return ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/sh"
    }

    static func footprintMB() -> Double {
        #if os(Linux)
        // Resident set (VmRSS, kB).
        let status = (try? String(contentsOfFile: "/proc/self/status", encoding: .utf8)) ?? ""
        let kb = status.split(separator: "\n").first { $0.hasPrefix("VmRSS:") }
            .flatMap { $0.split(separator: " ").dropFirst().first.flatMap { Double($0) } } ?? 0
        return (kb / 1024 * 10).rounded() / 10
        #else
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? (Double(info.phys_footprint) / 1_048_576 * 10).rounded() / 10 : 0
        #endif
    }

    // MARK: Bots

    /// The connection of the Mac whose bots these are.
    func botClient(_ owner: String) -> Client? { clients.values.first { $0.subscribed && $0.botOwner == owner } }

    func botsChanged() { scheduleIdleCheck() }

    /// Something in the bots' chats changed: they ask again.
    func tellPhones() {
        let news = ServerWire.json(["t": "bots-changed"])
        for c in clients.values where c.isPhone && c.reach != .watching { c.send(news) }
    }

    /// Shown to someone: an app's pane or a phone.
    func isWatched(_ session: UUID) -> Bool { clients.values.contains { $0.attached.contains(session) } }

    /// A session of its own, at a size any client changes when it shows it.
    func open(command: String, env: [String: String], cwd: String) throws -> UUID {
        let id = UUID()
        let (launch, dir) = terminalLaunch(["command": command, "env": env], terminal: [:], session: id, cwd: cwd)
        return try open(id, launch, cwd: dir, cols: 120, rows: 40).id
    }

    /// The last thing its agent said, from its transcript; nil when that isn't the last thing in it (yet).
    func lastAnswer(_ session: UUID, _ done: @escaping (String?) -> Void) {
        let (agent, id, path) = conversation(session)
        var env = agentEnvironment
        env["PATH"] = searchPath
        guard agent == "opencode" else {
            let queue = queue
            return conversationQueue.async {
                let place = Conversation.locate(agent: agent, path: path, id: id, roots: .standard(env))
                let text = Conversation.lastAnswer(place.flatMap { Conversation.read(agent: agent, $0)?.messages })
                queue.async { done(text) }
            }
        }
        guard let id else { return done(nil) }
        exportOpenCode(id, env) { done(Conversation.lastAnswer($0)) }
    }

    /// OpenCode's messages, answered on `queue`.
    private func exportOpenCode(_ id: String, _ env: [String: String], _ done: @escaping ([Conversation.Message]?) -> Void) {
        let queue = queue, home = home
        Task {
            let messages = await Conversation.openCode(id: id, home: home, environment: env)
            queue.async { done(messages) }
        }
    }

    // MARK: Idle exit

    /// Nothing to keep: no session, no bot's trigger, and no client but the app on this machine listening for hooks (it
    /// starts the next server when it needs one). A Mac connected from elsewhere `stays`: it would log in and start one
    /// again right away, every minute.
    private var idle: Bool {
        !desk.isNeeded && sessions.isEmpty && closing.isEmpty && clients.values.allSatisfy { $0.subscribed && !$0.stays }
    }

    private func scheduleIdleCheck() {
        idleWork?.cancel()
        guard let idleExit, idle else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.idle else { return }
            self.shutdown()
            self.onExit()
        }
        idleWork = work
        queue.asyncAfter(deadline: .now() + idleExit, execute: work)
    }

    /// For tests: run `body` on the server's queue.
    func sync<T>(_ body: () -> T) -> T { queue.sync(execute: body) }
}

/// One terminal session: its process on a PTY, and the state of what it printed.
final class Session {
    let id: UUID
    let pid: pid_t
    let master: Int32
    private let masterFD: SourceFD
    let screen: VTScreen
    let cwd: String
    let command: [String]
    let started = Date()
    /// Output bytes so far: a client that saw up to `seq` has everything before it.
    private(set) var seq: UInt64 = 0
    private var sequences = SequenceTracker()
    /// The output so far ends between terminal sequences (a snapshot can be taken).
    var atBoundary: Bool { sequences.atBoundary }
    var onOutput: (Data, UInt64) -> Void = { _, _ in }
    var onExit: (Int32) -> Void = { _ in }
    /// OSC 7577: the token its reports are signed with (in its first process's environment, so its
    /// children inherit it), the command's owner pid and each owner's last accepted time.
    let resumeToken = ProgramResume.makeToken()
    private var queryAnsweredAt: TimeInterval = -1
    private var resumeOwner: Int32?
    private var resumeTimes: [Int32: Int] = [:]
    var onResume: (ProgramResume.Command?) -> Void = { _ in }
    /// The shell is back at its prompt.
    var onPrompt: () -> Void = {}
    /// What OSC 7501 reports say now (nil: nothing); at most every `statusInterval`, the latest wins.
    var onStatus: (ProgramStatus.Report?) -> Void = { _ in }
    private var statusRecords = ProgramStatus.Records()
    private var statusSent: ProgramStatus.Report?
    private var statusSentAt: TimeInterval = 0
    private var statusDue = false
    static let statusInterval: TimeInterval = 0.25
    private let queue: DispatchQueue
    private var readSource: DispatchSourceRead?
    private var exitSource: ExitWatch?
    private var writeSource: DispatchSourceWrite?
    private var pendingInput = Data()
    /// Written so far of `pendingInput` (compacted once it's all out: no memmove per partial write).
    private var inputHead = 0
    /// Over the cap: input is dropped until what waits got through (no paste with a hole in the middle).
    private var droppingInput = false
    var pendingInputBytes: Int { pendingInput.count - inputHead }
    private var exitStatus: Int32?
    private var masterOpen = true

    struct SpawnError: Error, CustomStringConvertible {
        let code: Int32
        var description: String { String(cString: strerror(code)) }
    }

    init(id: UUID, path: String, argv0: String? = nil, args: [String], env: [String: String], cwd: String,
         cols: UInt16, rows: UInt16, queue: DispatchQueue) throws {
        guard let screen = VTScreen(cols: cols, rows: rows) else { throw SpawnError(code: ENOMEM) }
        self.id = id
        self.screen = screen
        self.cwd = cwd
        self.command = [path] + args
        self.queue = queue
        // This session's own (never one inherited from the server's environment).
        var env = env
        env[ProgramResume.tokenVariable] = resumeToken
        let argv = ([argv0 ?? path] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var master: Int32 = -1, pid: pid_t = 0
        let rc = corral_pty_spawn(path, argv, envp, cwd, max(cols, 1), max(rows, 1), &master, &pid)
        guard rc == 0 else { throw SpawnError(code: rc) }
        self.master = master
        self.masterFD = SourceFD(master)
        self.pid = pid
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
    }

    var info: [String: Any] {
        ["session": id.uuidString, "pid": Int(pid), "cwd": cwd, "command": command, "cols": Int(screen.cols),
         "rows": Int(screen.rows), "alive": exitStatus == nil, "seq": seq]
    }

    func start() {
        readSource = masterFD.onReadable(queue) { [weak self] in self?.readAvailable() }
        exitSource = ExitWatch(pid: pid, queue: queue) { [weak self] in self?.reap() }
    }

    /// `drain`: everything left (it exited), not a few reads per wakeup.
    private func readAvailable(drain: Bool = false) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var reads = 0
        while masterOpen {
            // A few reads per wakeup: the source fires again, and other work (typed keys) gets a turn.
            reads += 1
            if !drain, reads > ServerWire.readsPerWakeup { return }
            let n = Sys.read(master, &buffer, buffer.count)
            if n > 0 {
                let data = Data(buffer[0..<n])
                screen.write(data)
                sequences.feed(data)
                if !sequences.caught.isEmpty { handleOSC(sequences.takeCaught()) }
                let from = seq
                seq += UInt64(n)
                onOutput(data, from)
                continue
            }
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            // EOF or EIO: every holder of the terminal is gone.
            closeMaster()
            return
        }
    }

    private func handleOSC(_ list: [[UInt8]]) {
        for o in list {
            if o.starts(with: Array("133;".utf8)) {
                // A new prompt: whatever worked or waited is over, and a program that reported how to
                // resume it but is gone (killed, crashed) without clearing it doesn't come back.
                statusRecords.promptShown()
                onPrompt()
                if let owner = resumeOwner, kill(owner, 0) != 0 || !ProcessInspector.descends(owner, from: pid) {
                    resumeOwner = nil
                    onResume(nil)
                }
            } else if o.starts(with: Array("7577;".utf8)) {
                resumeReport(Array(o.dropFirst(5)))
            } else {
                switch ProgramStatus.parse(Data(o.dropFirst(5))) {
                case .query:
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - queryAnsweredAt >= 1 { queryAnsweredAt = now; input(ProgramStatus.reply) }
                case .report(let r): statusRecords.apply(r)
                case nil: break
                }
            }
        }
        sendStatus()
    }

    private func resumeReport(_ body: [UInt8]) {
        switch ProgramResume.parse(body, token: resumeToken, last: { [resumeTimes] in resumeTimes[$0] }) {
        case .ignored: return
        case .rejected(let owner):
            if let owner, owner == resumeOwner { resumeOwner = nil; onResume(nil) }
        case .set(let owner, let time, let command):
            // The pid is only claimed: it must be a program the shell runs in the foreground now, not
            // the shell itself (what any process holding the token could name).
            guard owner != pid, ProcessInspector.descends(owner, from: pid), getpgid(owner) == tcgetpgrp(master) else {
                if owner == resumeOwner { resumeOwner = nil; onResume(nil) }
                return
            }
            noteTime(owner, time)
            resumeOwner = owner
            onResume(command)
        case .clear(let owner, let time):
            noteTime(owner, time)
            if owner == resumeOwner { resumeOwner = nil; onResume(nil) }
        }
    }

    private func noteTime(_ owner: Int32, _ time: Int) {
        if resumeTimes[owner] == nil, resumeTimes.count >= 64, let oldest = resumeTimes.min(by: { $0.value < $1.value })?.key {
            resumeTimes[oldest] = nil
        }
        resumeTimes[owner] = time
    }

    private func sendStatus() {
        let current = statusRecords.current
        guard current != statusSent, !statusDue else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let wait = statusSentAt + Self.statusInterval - now
        guard wait <= 0 else {
            statusDue = true
            queue.asyncAfter(deadline: .now() + wait) { [weak self] in
                self?.statusDue = false
                self?.sendStatus()
            }
            return
        }
        statusSent = current
        statusSentAt = now
        onStatus(current)
    }

    /// Input a program that doesn't read can hold here; more is dropped (a paste into a hung program).
    static let maxPendingInput = 4 << 20

    func input(_ bytes: Data) {
        guard masterOpen else { return }
        // Ctrl-C typed meanwhile: what is unsent of the paste goes, the interrupt gets through.
        if inputHead < pendingInput.count, bytes.count <= 16, bytes.contains(0x03) {
            pendingInput.removeAll()
            inputHead = 0
            droppingInput = false
        }
        if droppingInput || pendingInputBytes + bytes.count > Self.maxPendingInput { return droppingInput = true }
        // The written half goes before more is added (amortized: each byte moves at most once more).
        if inputHead > 0, inputHead * 2 >= pendingInput.count {
            pendingInput.removeSubrange(0..<inputHead)
            inputHead = 0
        }
        pendingInput.append(bytes)
        flushInput()
    }

    private func flushInput() {
        while masterOpen, inputHead < pendingInput.count {
            let n = pendingInput.withUnsafeBytes { Sys.write(master, $0.baseAddress! + inputHead, $0.count - inputHead) }
            if n > 0 { inputHead += n; continue }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                // The program isn't reading its input yet: wait until the terminal takes more.
                if writeSource == nil {
                    writeSource = masterFD.onWritable(queue) { [weak self] in self?.flushInput() }
                }
                return
            }
            break
        }
        pendingInput.removeAll()
        inputHead = 0
        droppingInput = false
        writeSource?.cancel()
        writeSource = nil
    }

    var foregroundPid: pid_t {
        guard masterOpen else { return 0 }
        let pgrp = tcgetpgrp(master)
        return pgrp > 0 ? pgrp : pid
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard cols > 0, rows > 0, masterOpen else { return }
        var ws = winsize(ws_row: rows, ws_col: cols, ws_xpixel: 0, ws_ypixel: 0)
        _ = ioctl(master, .init(TIOCSWINSZ), &ws)
        screen.resize(cols: cols, rows: rows)
    }

    /// Ends the session: hang up its process group (as a closing terminal does), kill what stays.
    func terminate() {
        guard exitStatus == nil, pid > 1 else { return }
        kill(-pid, SIGHUP)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.exitStatus == nil else { return }
            kill(-self.pid, SIGKILL)
        }
    }

    private func reap(retry delay: TimeInterval = 0.005) {
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG)
        // macOS reports an exit a moment before the process can be reaped, and only once. Not waited for
        // here: its exit may wait for us to read its terminal.
        if reaped == 0 {
            return queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.reap(retry: min(delay * 2, 1)) }
        }
        guard reaped == pid else { return }
        exitStatus = status & 0x7F == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
        exitSource?.cancel()
        exitSource = nil
        // What it printed last is still in the terminal: read it before the session goes.
        readAvailable(drain: true)
        #if os(Linux)
        // Linux hands the pty's output over asynchronously: wait for its end (EIO once nothing holds the
        // terminal), briefly, as a child left in the background may keep it open.
        let deadline = Date().addingTimeInterval(0.1)
        while masterOpen, case let left = deadline.timeIntervalSinceNow, left > 0 {
            var p = pollfd(fd: master, events: Int16(POLLIN), revents: 0)
            guard poll(&p, 1, Int32(left * 1000) + 1) > 0 else { break }
            readAvailable(drain: true)
        }
        #endif
        closeMaster()
        onExit(exitStatus ?? -1)
    }

    private func closeMaster() {
        guard masterOpen else { return }
        masterOpen = false
        writeSource?.cancel()
        writeSource = nil
        readSource?.cancel()
        readSource = nil
        masterFD.release()
    }

    deinit { closeMaster() }
}

/// A connected client: framed reads, buffered non-blocking writes.
final class Client {
    var remoteIOID = UUID()
    let fd: Int32
    private let socket: SourceFD
    private let queue: DispatchQueue
    private var maxBacklog: Int
    /// Shows only the screen: snapshots without scrollback.
    private(set) var viewportOnly = false
    private var decoder = ServerWire.Decoder()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    fileprivate struct Pending {
        let data: Data
        /// Output of this session (nil: a control message).
        let session: UUID?
        let snapshot: Bool
        /// The hook line this frame carries (put back in the server's held hooks if never sent).
        var hook: Data? = nil
        /// A control message about this session: it must not pass the session's output (`exited`).
        var after: UUID? = nil
        /// Queued behind the urgent frames (its session prints a lot).
        var bulk = false
        /// A `status` push: a newer one for the same session replaces it.
        var status: UUID? = nil
        var live: Bool { session != nil && !snapshot }
    }
    /// Frames not written yet, in two lanes: `urgent` (control and sessions with little unsent) goes
    /// first, then the `bulk` of sessions printing a lot, so a key's echo doesn't wait behind another
    /// session's flood. A session's frames keep their order: once some of it is bulk, the rest follows
    /// there. `current` is being written, `sent` bytes of it are out; each lane is read from its head.
    private var current: Pending?
    private var sent = 0
    private var urgent = Lane()
    private var bulk = Lane()
    /// Unsent bytes per session in each lane.
    private var urgentBytes: [UUID: Int] = [:]
    private var bulkBytes: [UUID: Int] = [:]
    /// A session with more than this unsent in the urgent lane goes to the bulk one.
    static let urgentShare = 64 << 10
    private var liveBytes = 0
    private var controlBytes = 0
    var attached: Set<UUID> = []
    /// An app listening for hooks.
    var subscribed = false
    /// Subscribed over a connection the app keeps open (`idle`).
    var stays = false
    /// Gets `status` pushes (`observe`).
    var observing = false
    /// Narrowed by `restrict`; never undone.
    var reach = ClientReach.everything
    /// Sent a request already (`seen` counts only as the first).
    var spoke = false
    /// The line that let it in, as it was then.
    var rule: AuthorizedKeys.Rule?
    /// An iPhone's line opened it (`seen`).
    var isPhone = false
    /// Which phone (`seen`), fixed by its authorized_keys line.
    var phone: UUID?
    /// Corral's app (hello `client`): phones' `app` requests go to it.
    var isApp = false
    /// The Mac it is, once it asked about its bots.
    var botOwner: String?
    /// Sessions whose snapshot waits for a sequence boundary: their live output is left out meanwhile.
    private(set) var waiting: Set<UUID> = []
    var onFrame: (ServerWire.Frame) -> Void = { _ in }
    /// Live output of these sessions was dropped: they need a snapshot.
    var onFellBehind: (Set<UUID>) -> Void = { _ in }
    var onClose: () -> Void = {}
    private var open = true
    private let maxReplies: Int
    /// Processes it asked about (`watch`), until they end or it goes.
    private var watches: [pid_t: ExitWatch] = [:]
    /// An app watches a few agents and their background commands per session.
    static let maxWatches = 1024

    init(fd: Int32, queue: DispatchQueue, maxBacklog: Int, maxReplies: Int) {
        self.fd = fd
        self.socket = SourceFD(fd)
        self.queue = queue
        self.maxBacklog = maxBacklog
        self.maxReplies = maxReplies
    }

    func start() {
        readSource = socket.onReadable(queue) { [weak self] in self?.readAvailable() }
    }

    private func readAvailable() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var reads = 0
        while open {
            reads += 1
            if reads > ServerWire.readsPerWakeup { return }
            let n = Sys.read(fd, &buffer, buffer.count)
            if n > 0 {
                do {
                    // A frame may close the client: nothing after it runs.
                    for frame in try decoder.feed(Data(buffer[0..<n])) where open { onFrame(frame) }
                } catch {
                    return close()
                }
                continue
            }
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            return close()
        }
    }

    /// A control message.
    func send(_ data: Data) {
        enqueue(Pending(data: data, session: nil, snapshot: false))
    }

    /// A big reply (`media-read`): behind the urgent lane, so keys' echo and pings pass it.
    func sendBulk(_ data: Data) {
        var p = Pending(data: data, session: nil, snapshot: false)
        p.bulk = true
        enqueue(p)
    }

    /// A control message about `session` (its end): sent after what is queued of its output.
    func send(_ data: Data, after session: UUID) {
        enqueue(Pending(data: data, session: nil, snapshot: false, after: session))
    }

    /// A session's status for an observer: only the latest one waits (a slow phone isn't dropped).
    func send(_ data: Data, status session: UUID) {
        prune { $0.status == session }
        enqueue(Pending(data: data, session: nil, snapshot: false, status: session))
    }

    /// A hook for a subscribed app.
    func send(_ data: Data, hook: Data) {
        enqueue(Pending(data: data, session: nil, snapshot: false, hook: hook))
    }

    /// Hook lines queued when it closed, not (completely) written.
    private(set) var unsentHooks: [Data] = []

    /// Live output of `session`.
    func send(_ data: Data, output session: UUID) {
        guard !waiting.contains(session) else { return }  // the snapshot to come has it
        enqueue(Pending(data: data, session: session, snapshot: false))
    }

    /// A snapshot of `session` in frames: it replaces whatever of the session's output is still unsent.
    func sendSnapshot(_ frames: [Data], of session: UUID) {
        guard open else { return }
        waiting.remove(session)
        prune { $0.session == session }
        for f in frames { enqueue(Pending(data: f, session: session, snapshot: true)) }
    }

    /// Attached with `viewport`: snapshots of the screen only, and a smaller backlog.
    func showsViewport(backlog: Int) {
        viewportOnly = true
        maxBacklog = min(maxBacklog, backlog)
    }

    /// Not attached to `session` any more (detached, or it ended).
    func forget(_ session: UUID) {
        attached.remove(session)
        waiting.remove(session)
    }

    /// A snapshot of `session` is on its way: what is unsent of the session goes, and so does its output
    /// until then.
    func awaitSnapshot(of session: UUID) {
        guard open else { return }
        waiting.insert(session)
        prune { $0.session == session }
    }

    private func enqueue(_ p: Pending) {
        guard open else { return }
        var p = p
        if let s = p.after, bulkBytes[s] != nil {
            p.bulk = true
        } else if let s = p.session, bulkBytes[s] != nil || urgentBytes[s, default: 0] + p.data.count > Self.urgentShare {
            p.bulk = true
        }
        if p.bulk { bulk.append(p) } else { urgent.append(p) }
        count(p, +1)
        // Reading slower than its sessions print (`yes`, a stalled pane): live output goes instead of
        // piling up here, and each session concerned is sent anew as a snapshot (one at a time: a newer
        // one replaces what is unsent of the last).
        if liveBytes > maxBacklog {
            var dropped: Set<UUID> = []
            for f in queued where f.live { if let s = f.session { dropped.insert(s) } }
            prune(\.live)
            onFellBehind(dropped)
        }
        // Not even reading its replies.
        if controlBytes > maxReplies { return close() }
        // A write source is waiting for room: writing now would only meet EAGAIN.
        if writeSource == nil { flush() }
    }

    private func count(_ p: Pending, _ sign: Int) {
        if p.live { liveBytes += sign * p.data.count } else if p.session == nil { controlBytes += sign * p.data.count }
        guard let s = p.session else { return }
        let n = sign * p.data.count
        if p.bulk {
            bulkBytes[s, default: 0] += n
            if bulkBytes[s]! <= 0 { bulkBytes[s] = nil }
        } else {
            urgentBytes[s, default: 0] += n
            if urgentBytes[s]! <= 0 { urgentBytes[s] = nil }
        }
    }

    /// Everything unsent, in the order it goes out.
    private var queued: [Pending] { (current.map { [$0] } ?? []) + urgent.unsent + bulk.unsent }

    /// Drops unsent frames matching `drop` (a frame partly out stays: the stream must stay whole).
    private func prune(_ drop: (Pending) -> Bool) {
        if let c = current, sent == 0, drop(c) { count(c, -1); current = nil }
        for f in urgent.remove(drop) + bulk.remove(drop) { count(f, -1) }
    }

    private func flush() {
        while open {
            if current == nil { current = urgent.next() ?? bulk.next() }
            guard let frame = current else { break }
            let n = frame.data.withUnsafeBytes { Sys.write(fd, $0.baseAddress! + sent, $0.count - sent) }
            if n > 0 {
                sent += n
                if sent == frame.data.count {
                    count(frame, -1)
                    sent = 0
                    current = nil
                }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                if writeSource == nil {
                    writeSource = socket.onWritable(queue) { [weak self] in self?.flush() }
                }
                return
            }
            return close()
        }
        writeSource?.cancel()
        writeSource = nil
    }

    /// Pushes gone {pid} once `pid` has ended (at once if it already has: ExitWatch fires for those too).
    /// False when over `maxWatches`.
    @discardableResult
    func watch(_ pid: pid_t) -> Bool {
        guard open, watches[pid] == nil else { return true }
        guard watches.count < Self.maxWatches else { return false }
        watches[pid] = ExitWatch(pid: pid, queue: queue) { [weak self] in self?.gone(pid) }
        return true
    }

    private func gone(_ pid: pid_t) {
        guard let source = watches.removeValue(forKey: pid) else { return }
        source.cancel()
        send(ServerWire.json(["t": "gone", "pid": Int(pid)]))
    }

    func close() {
        guard open else { return }
        open = false
        watches.values.forEach { $0.cancel() }
        watches = [:]
        writeSource?.cancel()
        writeSource = nil
        readSource?.cancel()
        readSource = nil
        socket.release()
        unsentHooks = queued.compactMap(\.hook)
        current = nil
        urgent = Lane()
        bulk = Lane()
        onClose()
    }
}

/// A FIFO of frames read from a head index: taking one is O(1), the taken ones are dropped in batches.
private struct Lane {
    private var items: [Client.Pending] = []
    private var head = 0

    var unsent: ArraySlice<Client.Pending> { items[head...] }

    mutating func append(_ p: Client.Pending) { items.append(p) }

    mutating func next() -> Client.Pending? {
        guard head < items.count else { return nil }
        let p = items[head]
        head += 1
        if head == items.count { items.removeAll(keepingCapacity: true); head = 0 }
        else if head >= 256, head * 2 >= items.count { items.removeFirst(head); head = 0 }
        return p
    }

    /// Takes out the unsent frames matching `drop` and returns them.
    mutating func remove(_ drop: (Client.Pending) -> Bool) -> [Client.Pending] {
        var removed: [Client.Pending] = []
        var kept: [Client.Pending] = []
        for p in items[head...] { if drop(p) { removed.append(p) } else { kept.append(p) } }
        guard !removed.isEmpty else { return [] }
        items = kept
        head = 0
        return removed
    }
}

/// Where a byte stream stands between terminal sequences (escape, CSI, OSC/DCS strings, UTF-8): a
/// snapshot taken in the middle of one would leave its rest to arrive as text.
/// Also catches the OSC strings the server acts on (`caught`): program status (7501), resume (7577) and
/// prompt marks (133;A).
struct SequenceTracker {
    private enum State { case ground, escape, csi, string, stringEscape }
    private var state = State.ground
    private var utf8Left = 0
    /// The OSC being read while it can still be one of `watched`.
    private var osc: [UInt8]?
    private(set) var caught: [[UInt8]] = []
    private static let watched: [[UInt8]] = [Array("7501;".utf8), Array("7577;".utf8), Array("133;A".utf8)]
    static let maxCaught = 16

    mutating func takeCaught() -> [[UInt8]] {
        defer { caught = [] }
        return caught
    }

    var atBoundary: Bool { state == .ground && utf8Left == 0 }

    mutating func feed(_ data: Data) {
        data.withUnsafeBytes { for b in $0.bindMemory(to: UInt8.self) { step(b) } }
    }

    private mutating func step(_ b: UInt8) {
        if b == 0x18 || b == 0x1A {  // CAN, SUB abort a sequence
            state = .ground
            utf8Left = 0
            osc = nil
            return
        }
        switch state {
        case .ground:
            if b == 0x1B { state = .escape; utf8Left = 0 }
            else if b & 0xC0 == 0x80 { utf8Left = max(0, utf8Left - 1) }
            else { utf8Left = b >= 0xF0 ? 3 : b >= 0xE0 ? 2 : b >= 0xC0 ? 1 : 0 }
        case .escape:
            switch b {
            case 0x5B: state = .csi                                    // [
            case 0x5D: state = .string; osc = []                       // ]
            case 0x50, 0x5F, 0x5E, 0x58: state = .string               // P _ ^ X
            case 0x1B, 0x20...0x2F: break                              // intermediates
            default: state = .ground
            }
        case .csi:
            if (0x40...0x7E).contains(b) { state = .ground } else if b == 0x1B { state = .escape }
        case .string:
            if b == 0x07 { state = .ground; endOSC() } else if b == 0x1B { state = .stringEscape } else if osc != nil { collect(b) }
        case .stringEscape:
            // ESC \ ends the string; any other ESC starts a new sequence.
            if b == 0x5C { state = .ground; endOSC() } else { osc = nil; state = .escape; step(b) }
        }
    }
}

extension SequenceTracker {
    private mutating func collect(_ b: UInt8) {
        osc!.append(b)
        let n = osc!.count
        if n <= 5 {
            if !Self.watched.contains(where: { $0[n - 1] == b && $0.starts(with: osc!) }) { osc = nil }
        } else if n > ProgramStatus.maxSequence {
            osc = nil
        }
    }

    private mutating func endOSC() {
        if let o = osc, o.count >= 5, caught.count < Self.maxCaught { caught.append(o) }
        osc = nil
    }
}

/// A relayed request's number (server queue).
final class ControlTicket {
    var number: Int?
}
