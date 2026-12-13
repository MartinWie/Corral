import CorralCore
import CorralNative
import Foundation

/// The session server: owns terminal sessions (PTY + process + libghostty-vt state) so they outlive the
/// app, and serves them over `ServerWire` to any number of clients. Everything runs on one serial queue.
///
/// Control messages (`{"t": ..., "id": n}`, replies echo `id`):
///   hello → hello {version, server, pid, instance, sessions, memory, os, home, shell, features, agents}
///   list → list {version, instance, sessions: [{session, pid, cwd, command, cols, rows, alive}]}
///   spawn {path, args, env, cwd, cols, rows, session?} → spawned {session, pid}
///   spawn {terminal: {features?, version?}, command?, env?, cwd, cols, rows, session?}: the server sets up
///   the terminal environment itself (`TerminalEnvironment`; `env` adds to it; CORRAL_SURFACE_ID is the
///   session, so its hooks arrive), for clients on another machine; no command runs the login shell
///   attach {session} → attached, then output frames: a snapshot (reset + scrollback + screen), then live
///   detach {session} · resize {session, cols, rows} · text {session} → text {text}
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
///   subscribe → subscribed, then the hooks held so far (hook {line, held}) and every new one (hook {line})
///   unsubscribe → unsubscribed: hooks are held again (the app quitting); every hook sent before comes first
///   quit → quitting: ends every session and the server (Settings › Restart)
///   skills → skills {present: [agent], skills: [{agent, name, description, enabled, source?, version?, corral, scripts}]}
///   skill-put {agent, name, files: [{path, data, executable}], enabled} · skill-set {agent, name, enabled} ·
///   skill-remove {agent, name} → skill {ok} (`SkillFolders`; Corral's own skill also links ~/.local/bin/corral)
///   controlReply {control, reply, more?}: the app's answer to a relayed `corral` request (no reply)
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
    /// What sessions it sets up start from (the server's own).
    public var environment = ProcessInfo.processInfo.environment
    public var home = NSHomeDirectory()
    /// LANG for sessions it sets up when its own environment has none (an SSH login often doesn't).
    public lazy var locale: String? = SessionServer.systemLocale()
    /// What this server does beyond the first protocol (`hello`), for clients that need it.
    static let features = ["codex", "terminal", "watch", "ls", "transcripts", "control", "skills", RemoteIO.feature]
    lazy var remoteIO = RemoteIOService(queue: queue)
    /// The agents' conversation files it hands out (`transcripts`, `read`, `forget`).
    public var transcripts = TranscriptFiles.standard()
    /// The agents' skills here (`skills`, `skill-*`), and the binary `corral` links to.
    public var skills = SkillFolders.standard()
    public var executable: URL?
    static let maxListing = 5000
    /// One listing at a time: a hung mount holds this queue, not a thread per request.
    private let listing = DispatchQueue(label: "corral.server.ls")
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

    /// Reads the login shell's PATH in the background (cached in `cache`, refreshed each run) for hello's `agents`.
    public func learnShellPath(cache: URL) {
        let shell = loginShell, env = environment
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let path = ShellEnvironment.resolve(shell: shell, cache: cache, wait: 10, environment: env)["PATH"]
            self?.queue.async { self?.shellPath = path }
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
                let hooks = lines.compactMap { line in HookWire.decode(line: line).map { (line, $0.surface) } }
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
        queue.async { self.scheduleIdleCheck() }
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
            self.remoteIO.disconnected(client.remoteIOID)
            // Hooks it never got are held again for the next app, unless another one listens.
            if !client.unsentHooks.isEmpty, !self.clients.values.contains(where: \.subscribed) {
                self.requeue(client.unsentHooks)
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
            guard let (id, bytes) = ServerWire.parseInput(frame.payload), let s = sessions[id] else { return }
            s.input(bytes)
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
        switch m["t"] as? String {
        case "hello":
            reply(["t": "hello", "version": ServerWire.version, "server": "corral-server", "pid": Int(getpid()),
                   "instance": instance, "sessions": sessions.count, "memory": Self.footprintMB(), "os": Self.os,
                   "home": home, "shell": loginShell, "features": Self.features,
                   "agents": AgentCommands.present(home: home, path: [shellPath, environment["PATH"]].compactMap { $0 }.joined(separator: ":")),
                   "build": manifest?.build ?? NSNull(), "app": manifest?.version ?? NSNull(),
                   "logoutEnds": Logind.logoutEndsServer(user: NSUserName()) ?? NSNull()])
        case "subscribe":
            client.subscribed = true
            reply(["t": "subscribed"])
            for line in held[heldHead...] { client.send(Self.hookFrame(line, held: true), hook: line) }
            held.removeAll()
            heldHead = 0
            heldBytes = 0
            scheduleIdleCheck()
        case "unsubscribe":
            client.subscribed = false
            remoteIO.disconnected(client.remoteIOID)
            client.remoteIOID = UUID()
            dropControls(of: client)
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
                   "sessions": sessions.values.sorted { $0.started < $1.started }.map(\.info)])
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
                let s = try Session(id: sid, path: launch.path, argv0: launch.argv0, args: launch.args, env: launch.env,
                                    cwd: cwd, cols: cols, rows: rows, queue: queue)
                s.onOutput = { [weak self, weak s] data, seq in
                    guard let self, let s else { return }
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
                    self.hooked([(line, s.id)])
                }
                s.onResume = { [weak self, weak s] command in
                    guard let self, let s, self.sessions[s.id] === s,
                          let line = ProgramResume.hookLine(session: s.id, command) else { return }
                    self.hooked([(line, s.id)])
                }
                s.onExit = { [weak self, weak s] code in
                    guard let self, let s, self.sessions[s.id] === s else { return }
                    self.sessions[s.id] = nil
                    let note = ServerWire.json(["t": "exited", "session": s.id.uuidString, "code": Int(code)])
                    for c in self.clients.values { c.forget(s.id); c.send(note, after: s.id) }
                    self.scheduleIdleCheck()
                }
                sessions[sid] = s
                idleWork?.cancel()
                s.start()
                reply(["t": "spawned", "session": sid.uuidString, "pid": Int(s.pid)])
            } catch {
                fail("spawn failed: \(error)")
            }
        case "attach":
            guard let session, let s = sessions[session] else { return fail("no session") }
            client.attached.insert(session)
            reply(["t": "attached", "session": session.uuidString, "seq": s.seq])
            snapshot(s, to: client)
        case "detach":
            if let session { client.forget(session) }
            reply(["t": "detached"])
        case "resize":
            guard let session, let s = sessions[session] else { return fail("no session") }
            s.resize(cols: UInt16(clamping: m["cols"] as? Int ?? 0), rows: UInt16(clamping: m["rows"] as? Int ?? 0))
            reply(["t": "resized"])
        case "close":
            let ids = session.map { [$0] } ?? (m["sessions"] as? [String] ?? []).compactMap(UUID.init(uuidString:))
            let found = ids.compactMap { sessions[$0] }
            guard !found.isEmpty else { return fail("no session") }
            found.forEach(end)
            reply(["t": "closing"])
        case "interrupt":
            // Ctrl-C, written here: a pane about to go may not get it through.
            guard let session, let s = sessions[session] else { return fail("no session") }
            s.input(Data([0x03]))
            reply(["t": "ok"])
        case "text":
            guard let session, let s = sessions[session] else { return fail("no session") }
            let text = s.screen.text()
            reply(["t": "text", "text": text.utf8.count > Self.maxText ? String(decoding: text.utf8.suffix(Self.maxText), as: UTF8.self) : text])
        case "foreground":
            // The app's agent detection reads the terminal's foreground process: its own pane's is the
            // attach client.
            guard let session, let s = sessions[session] else { return fail("no session") }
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
            listing.async { [weak self, weak client] in
                let fm = FileManager.default
                let names = try? fm.contentsOfDirectory(atPath: path)
                let dirs = (names ?? []).filter { name in
                    var isDir: ObjCBool = false
                    return (hidden || !name.hasPrefix(".")) && fm.fileExists(atPath: path + "/" + name, isDirectory: &isDir) && isDir.boolValue
                }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                self?.queue.async {
                    guard let client else { return }
                    var o: [String: Any] = names == nil
                        ? ["t": "error", "error": "can't read \(path)"]
                        : ["t": "ls", "path": path, "home": home, "dirs": Array(dirs.prefix(Self.maxListing)),
                           "truncated": dirs.count > Self.maxListing]
                    o["id"] = id
                    client.send(ServerWire.json(o))
                }
            }
        case "skills", "skill-put", "skill-set", "skill-remove":
            let skills = self.skills, executable = self.executable
            listing.async { [weak self, weak client] in
                var o = Self.skillReply(m, skills, executable: executable)
                o["id"] = id
                self?.queue.async { client?.send(ServerWire.json(o)) }
            }
        case "transcripts", "read", "forget":
            let files = transcripts
            listing.async { [weak self, weak client] in
                var o = Self.transcriptReply(m, files) ?? ["t": "error", "error": "no such transcript"]
                o["id"] = id
                self?.queue.async { client?.send(ServerWire.json(o)) }
            }
        default:
            fail("unknown message")
        }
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
        // Who the hooks are for: the server takes only its own sessions' (`hooked`).
        l.env["CORRAL_SURFACE_ID"] = session.uuidString
        l.env["CORRAL_SOCKET"] = hookPath
        l.env["CORRAL_CONTROL"] = controlPath
        l.env["CORRAL_HOOK"] = hookBinary
        l.env["PWD"] = dir
        return (l, dir)
    }

    /// Gone at once, so the same id can start again (undo close) while its process still ends.
    private func end(_ s: Session) {
        sessions[s.id] = nil
        closing[ObjectIdentifier(s)] = s
        s.onOutput = { _, _ in }
        s.onStatus = { _ in }
        s.onResume = { _ in }
        s.onExit = { [weak self, weak s] _ in
            guard let self, let s else { return }
            self.closing[ObjectIdentifier(s)] = nil
            self.scheduleIdleCheck()
        }
        let note = ServerWire.json(["t": "exited", "session": s.id.uuidString, "code": 128 + Int(SIGHUP)])
        for c in clients.values { c.forget(s.id); c.send(note, after: s.id) }
        s.terminate()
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
        let bytes = Data("\u{1b}c".utf8) + s.screen.snapshot()
        let frames = stride(from: 0, to: bytes.count, by: snapshotChunk).map {
            ServerWire.output(session: s.id, seq: s.seq, bytes: bytes.subdata(in: $0..<min($0 + snapshotChunk, bytes.count)))
        }
        client.sendSnapshot(frames, of: s.id)
    }

    // MARK: corral

    /// A `corral` request from this machine, for an app connected to it.
    private func relay(_ request: [String: Any], _ connection: ControlServer.Connection, _ ticket: ControlTicket) {
        guard let app = clients.values.first(where: \.subscribed) else {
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

    /// Its client left before the answer: the app stops working on it.
    private func controlGone(_ ticket: ControlTicket) {
        guard let n = ticket.number, let c = controls.removeValue(forKey: n) else { return }
        clients[c.client]?.send(ServerWire.json(["t": "control-gone", "control": n]))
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

    /// Only hooks of sessions it runs: a closed session's process, still ending, mustn't reach the app
    /// (its id may already be running again there).
    private func hooked(_ hooks: [(line: Data, surface: UUID)]) {
        let subscribers = clients.values.filter(\.subscribed)
        for (line, surface) in hooks where sessions[surface] != nil {
            if subscribers.isEmpty {
                hold(line)
            } else {
                let frame = Self.hookFrame(line, held: false)
                subscribers.forEach { $0.send(frame, hook: line) }
            }
        }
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

    // MARK: Idle exit

    /// Nothing to keep: no session, and no client but an app listening for hooks (it reconnects to the
    /// next server it starts).
    private var idle: Bool { sessions.isEmpty && closing.isEmpty && clients.values.allSatisfy(\.subscribed) }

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
        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        read.setEventHandler { [weak self] in self?.readAvailable() }
        masterFD.watch(read)
        read.resume()
        readSource = read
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
                    let w = DispatchSource.makeWriteSource(fileDescriptor: master, queue: queue)
                    w.setEventHandler { [weak self] in self?.flushInput() }
                    masterFD.watch(w)
                    w.resume()
                    writeSource = w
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

    private func reap() {
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return }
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
    private let maxBacklog: Int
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
        let r = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        r.setEventHandler { [weak self] in self?.readAvailable() }
        socket.watch(r)
        r.resume()
        readSource = r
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

    /// A control message about `session` (its end): sent after what is queued of its output.
    func send(_ data: Data, after session: UUID) {
        enqueue(Pending(data: data, session: nil, snapshot: false, after: session))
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
                    let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                    w.setEventHandler { [weak self] in self?.flush() }
                    socket.watch(w)
                    w.resume()
                    writeSource = w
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
