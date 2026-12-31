import AppKit
import CorralCore

/// `CORRAL_BENCH=<out.json> Corral` runs this instead of normal startup: launch, creation,
/// shell-ready, command round trip, switching, status updates, idle CPU, close and memory,
/// against throwaway state. Also drives the perf tests with fake terminals.
final class BenchRunner {
    struct Metric: Codable, Equatable {
        var name: String
        var unit: String
        var samples: [Double]
        var p50: Double { Self.percentile(samples, 0.5) }
        var p95: Double { Self.percentile(samples, 0.95) }
        var max: Double { samples.max() ?? 0 }

        static func percentile(_ xs: [Double], _ p: Double) -> Double {
            guard !xs.isEmpty else { return 0 }
            let sorted = xs.sorted()
            return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
        }

        enum CodingKeys: String, CodingKey { case name, unit, samples, p50, p95, max }
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name)
            try c.encode(unit, forKey: .unit)
            try c.encode(samples, forKey: .samples)
            try c.encode(p50, forKey: .p50)
            try c.encode(p95, forKey: .p95)
            try c.encode(max, forKey: .max)
        }
        init(name: String, unit: String, samples: [Double]) {
            self.name = name
            self.unit = unit
            self.samples = samples
        }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            unit = try c.decode(String.self, forKey: .unit)
            samples = try c.decode([Double].self, forKey: .samples)
        }
    }

    let manager: SessionManager
    weak var window: MainWindowController?
    let output: URL?
    var sessionCount: Int
    var commandRounds: Int
    var idleSeconds: Double
    var readyTimeout: Double
    /// Direct agent launch check with a stub agent (CORRAL_BENCH_AGENT=0 skips it).
    var agentLaunchCheck: Bool
    /// Tab completion through the real key path (CORRAL_BENCH_TAB=0 skips it).
    var tabCheck: Bool
    /// Sessions in the session server, when bundled (CORRAL_BENCH_SERVER=0 skips it).
    var serverCheck: Bool
    /// A server's conversations copied here (CORRAL_BENCH_COPY=0 skips it).
    var copyCheck: Bool
    private(set) var metrics: [Metric] = []
    private var readyWaiters: [UUID: () -> Void] = [:]
    private var commandWaiters: [UUID: () -> Void] = [:]
    private var exitWaiters: [UUID: (Int?) -> Void] = [:]

    init(manager: SessionManager, window: MainWindowController?, output: URL?) {
        let e = ProcessInfo.processInfo.environment
        self.manager = manager
        self.window = window
        self.output = output
        sessionCount = Int(e["CORRAL_BENCH_SESSIONS"] ?? "") ?? 20
        commandRounds = Int(e["CORRAL_BENCH_COMMANDS"] ?? "") ?? 10
        idleSeconds = Double(e["CORRAL_BENCH_IDLE"] ?? "") ?? 10
        readyTimeout = 8
        agentLaunchCheck = e["CORRAL_BENCH_AGENT"] != "0"
        tabCheck = e["CORRAL_BENCH_TAB"] != "0"
        serverCheck = e["CORRAL_BENCH_SERVER"] != "0"
        copyCheck = e["CORRAL_BENCH_COPY"] != "0"
        manager.onTerminalAction = { [weak self] id, action in self?.observe(id, action) }
        manager.onHook = { [weak self] msg in
            guard msg.event.event == AgentLaunch.exitEvent else { return }
            self?.exitWaiters.removeValue(forKey: msg.surface)?(msg.event.exitCode)
        }
    }

    /// Throwaway state with empty agent folders (watched like real ones: an OpenCode database in WAL
    /// mode, Claude projects and jobs), no background agents, no notifications.
    static var benchDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("corral-bench-\(getpid())")
    }

    static func environment() -> ManagerEnvironment {
        let dir = benchDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let claude = dir.appendingPathComponent("claude"), opencode = dir.appendingPathComponent("opencode")
        let pi = dir.appendingPathComponent("pi")
        for d in [claude.appendingPathComponent("projects"), claude.appendingPathComponent("jobs"), opencode, pi] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        let ocDB = opencode.appendingPathComponent("opencode.db")
        if let db = try? SQLiteDB(path: ocDB.path) {
            try? db.exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS session(id TEXT PRIMARY KEY, parent_id TEXT, directory TEXT, title TEXT,
                time_created INTEGER, time_updated INTEGER);
            CREATE TABLE IF NOT EXISTS message(id TEXT PRIMARY KEY, session_id TEXT, data TEXT);
            CREATE TABLE IF NOT EXISTS part(id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT);
            """)
        }
        var env = ManagerEnvironment.standard
        env.store = WorkspaceStore(url: dir.appendingPathComponent("state.json"))
        env.indexPath = dir.appendingPathComponent("index.sqlite").path
        env.socketPath = NSTemporaryDirectory() + "corral-bench-\(getpid()).sock"
        env.asksForDirectory = false
        // Never the running app's control socket, session server or skill link.
        env.controlPath = nil
        env.skillHome = nil
        // It reads the user's hooks (agents count as set up), but never updates one.
        env.upgradesPlugins = false
        env.serverSocket = dir.appendingPathComponent("server.sock").path
        env.roots = SearchIndex.Roots(claudeProjects: claude.appendingPathComponent("projects"), opencodeDB: ocDB, piSessions: pi)
        env.jobsDir = claude.appendingPathComponent("jobs")
        env.claudeBinary = nil
        env.notifications = false
        env.openURL = { _ in }
        env.alert = { _, _ in }
        env.setBadge = { _ in }
        env.setAppIcon = { _ in }
        return env
    }

    // MARK: Signals from terminals

    private func observe(_ id: UUID?, _ action: TerminalAction) {
        guard let id else { return }
        switch action {
        case .pwd, .setTitle:
            readyWaiters.removeValue(forKey: id)?()
        case .commandFinished:
            readyWaiters.removeValue(forKey: id)?()
            commandWaiters.removeValue(forKey: id)?()
        default:
            break
        }
    }

    // MARK: Run

    func run(completion: @escaping () -> Void) {
        record("launch_to_ready", "ms", [Self.msSinceProcessStart()])
        record("memory_baseline", "MB", [Self.footprintMB()])
        createSessions(remaining: sessionCount, create: [], ready: []) { [weak self] in
            guard let self else { return }
            self.record("memory_with_sessions", "MB", [Self.footprintMB()])
            self.commandRoundTrips(remaining: self.commandRounds, samples: []) {
                self.measureSwitching()
                self.measureStatusUpdates()
                self.measureIdle {
                    self.measureAgentLaunch {
                        self.measureTabCompletion {
                          self.measureFind {
                            self.measureSplit {
                                self.measureResumeReveal { self.finish(completion) }
                            }
                          }
                        }
                    }
                }
            }
        }
    }

    private func finish(_ completion: @escaping () -> Void) {
        measureClose()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            // Before the server pass: its sessions' churn adds ~25 MB here, which the last release lacks.
            self.record("memory_after_close", "MB", [Self.footprintMB()])
            self.measureServerMode {
              self.measureConversationCopy {
                self.write()
                // Throwaway state only: never touch a real state directory.
                if self.manager.env.store.url.path.hasPrefix(Self.benchDirectory.path) {
                    self.manager.prepareForTermination()
                    try? FileManager.default.removeItem(at: Self.benchDirectory)
                }
                completion()
              }
            }
        }
    }

    /// A server's conversations copied to this Mac (`HostMirrorSync`): a host through `via` running the
    /// bundled server in a home of its own with `copyFiles` transcripts. The first pass (throughput, and
    /// requests on the same link meanwhile, which is what typing in its sessions shares), the Closed rows
    /// it adds, a pass with nothing new, one with a little appended, a search over the copies, memory kept.
    func measureConversationCopy(done: @escaping () -> Void) {
        guard copyCheck, let binary = manager.env.serverBinary else { return done() }
        let home = Self.benchDirectory.appendingPathComponent("copy-home")
        let socket = Self.benchDirectory.appendingPathComponent("copy.sock").path
        let files = Self.writeConversations(home: home, count: copyFiles)
        let host = RemoteHost(name: "bench", target: "bench",
                              via: "exec env -i HOME=\(shellQuote(home.path)) CORRAL_SUPPORT_DIR=\(shellQuote(home.path + "/support")) PATH=/usr/bin:/bin \(shellQuote(binary)) stdio --socket \(shellQuote(socket))")
        let mirrors = manager.mirrors
        let memory0 = Self.footprintMB()
        let quiet = manager.foundQuiet
        manager.foundQuiet = 0
        var passes: [(bytes: Int64, seconds: TimeInterval)] = []
        mirrors.onPass = { _, bytes, seconds in passes.append((bytes, seconds)) }
        manager.hosts.connects = true
        manager.setHosts(manager.workspace.settings.hosts + [host])
        var during: [Double] = []
        // Requests on the link while the copy runs, as a session's keys would share it.
        func probe() {
            guard passes.isEmpty else { return }
            let t0 = Self.now()
            manager.hosts.request(host.id, ["t": "list"]) { reply in
                if reply != nil, passes.isEmpty, mirrors.busy { during.append(Self.ms(since: t0)) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { probe() }
            }
        }
        func waitPass(_ count: Int, _ deadline: Date, _ then: @escaping () -> Void) {
            if passes.count >= count || Date() > deadline { return then() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { waitPass(count, deadline, then) }
        }
        func end() {
            mirrors.onPass = nil
            self.manager.foundQuiet = quiet
            self.manager.setHosts(self.manager.workspace.settings.hosts.filter { $0.id != host.id })
            // Disconnected first: a connection would start the server again.
            _ = ServerClient.request(["t": "quit"], path: socket)
            done()
        }
        func connected() -> Bool { manager.hosts.state(host.id).isConnected }
        func whenConnected(_ deadline: Date, _ then: @escaping () -> Void) {
            if connected() || Date() > deadline { return then() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { whenConnected(deadline, then) }
        }
        func allFound() -> Bool { manager.workspace.closedSessions.filter { $0.host == host.id }.count == files.count }
        // The pass ends before the index has answered which conversations are new.
        func whenFound(_ deadline: Date, _ then: @escaping () -> Void) {
            if allFound() || Date() > deadline { return then() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { whenFound(deadline, then) }
        }
        whenConnected(Date() + 20) {
            guard connected() else { self.record("mirror_found_closed", "bool", [0]); return end() }
            probe()
            waitPass(1, Date() + 120) {
                guard let first = passes.first else { self.record("mirror_found_closed", "bool", [0]); return end() }
                self.record("mirror_first_pass", "ms", [first.seconds * 1000])
                self.record("mirror_copy_rate", "MB/s", [Double(first.bytes) / 1e6 / max(first.seconds, 0.001)])
                self.record("host_request_during_copy", "ms", during.isEmpty ? [-1] : during)
                whenFound(Date() + 5) {
                    self.record("mirror_found_closed", "bool", [allFound() ? 1 : 0])
                    mirrors.sync(host.id)
                    waitPass(2, Date() + 30) {
                        self.record("mirror_noop_pass", "ms", [passes.count > 1 ? passes[1].seconds * 1000 : -1])
                        for url in files.prefix(5) {
                            if let h = try? FileHandle(forWritingTo: url) {
                                _ = try? h.seekToEnd()
                                try? h.write(contentsOf: Data(Self.conversationLine(9999).utf8))
                                try? h.close()
                            }
                        }
                        mirrors.sync(host.id)
                        waitPass(3, Date() + 30) {
                            self.record("mirror_delta_pass", "ms", [passes.count > 2 ? passes[2].seconds * 1000 : -1])
                            let t0 = Self.now()
                            self.manager.index.search("zebrafish") { hits in
                                self.record("mirror_search", "ms", [Self.ms(since: t0)])
                                self.record("mirror_search_hits", "count", [Double(hits.count)])
                                // Memory freed meanwhile reads as none: negative values mean a failed measurement.
                                self.record("mirror_memory_delta", "MB", [max(0, Self.footprintMB() - memory0)])
                                end()
                            }
                        }
                    }
                }
            }
        }
    }

    /// Conversations in the bench server's home: Claude's and PI's, ~50 KB each, a year old.
    var copyFiles: Int { Int(ProcessInfo.processInfo.environment["CORRAL_BENCH_COPY_FILES"] ?? "") ?? 250 }

    static func writeConversations(home: URL, count: Int) -> [URL] {
        var out: [URL] = []
        let body = (0..<120).map { conversationLine($0) }.joined()
        for i in 0..<count {
            let pi = i % 5 == 0
            let dir = home.appendingPathComponent(pi ? ".pi/agent/sessions/--srv--" : ".claude/projects/-srv-p\(i % 10)")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(pi ? "2025-12-01T10-00-00-000Z_\(i).jsonl" : "\(UUID().uuidString.lowercased()).jsonl")
            let head = pi ? #"{"type":"session","id":"\#(UUID().uuidString)","cwd":"/srv","timestamp":"2025-12-01T10:00:00.000Z"}"# + "\n" : ""
            try? Data((head + body).utf8).write(to: url)
            out.append(url)
        }
        return out
    }

    static func conversationLine(_ n: Int) -> String {
        let words = "the walrus checks zebrafish counts in the reef survey and the deploy log for build \(n) "
        let text = String(repeating: words, count: 4)
        return #"{"type":"user","cwd":"/srv","timestamp":"2025-12-01T10:00:00.000Z","message":{"role":"user","content":"\#(text)"}}"# + "\n"
    }

    private func record(_ name: String, _ unit: String, _ samples: [Double]) {
        metrics.append(Metric(name: name, unit: unit, samples: samples))
    }

    /// `model`: the session and its terminal without drawing the window (diagnostics, no budget).
    private func createSessions(remaining: Int, create: [Double], model: [Double] = [], ready: [Double],
                                done: @escaping () -> Void) {
        guard remaining > 0 else {
            record("session_create_sync", "ms", create)
            record("session_create_model", "ms", model)
            record("session_shell_ready", "ms", ready)
            done()
            return
        }
        let t0 = Self.now()
        manager.newSession(agent: .shell)
        let modelMs = Self.ms(since: t0)
        window?.window?.displayIfNeeded()
        let syncMs = Self.ms(since: t0)
        guard let id = manager.workspace.selected else { done(); return }
        wait(for: id, in: \.readyWaiters) { [weak self] in
            self?.createSessions(remaining: remaining - 1, create: create + [syncMs], model: model + [modelMs],
                                 ready: ready + [Self.ms(since: t0)], done: done)
        }
    }

    /// Settings › Run sessions in the background: a session in the session server, its pane running the attach
    /// client. Shell ready and command round trips through it (`commandFinished` comes from the shell
    /// integration the session prints, so the environment handed over works), then what the server costs.
    func measureServerMode(done: @escaping () -> Void) {
        guard serverCheck, manager.env.serverBinary != nil, let socket = manager.env.serverSocket,
              AgentLaunch.supportsDirect(shell: manager.env.loginShell) else { done(); return }
        manager.setKeepSessionsRunning(true)
        let t0 = Self.now()
        manager.newSession(agent: .shell)
        guard let id = manager.workspace.selected, manager.workspace.sessions[id]?.serverHosted == true else {
            record("server_mode", "bool", [0])
            manager.setKeepSessionsRunning(false)
            done()
            return
        }
        record("server_mode", "bool", [1])
        wait(for: id, in: \.readyWaiters) { [weak self] in
            guard let self else { return }
            self.record("server_session_ready", "ms", [Self.ms(since: t0)])
            self.serverRoundTrips(id, remaining: 5, samples: []) {
              self.serverHookTrip(id, socket: socket) {
               self.checkFind(id, "server_find_counts_matches") {
                let pid = pid_t(self.manager.env.serverRequest(socket, ["t": "hello"])?["pid"] as? Int ?? 0)
                let cpu0 = Self.processCPUSeconds(pid), wall0 = Self.now()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if pid > 0 {
                        let wall = Double(Self.now() - wall0) / 1e9
                        self.record("server_idle_cpu", "%", [100 * (Self.processCPUSeconds(pid) - cpu0) / max(wall, 0.001)])
                        self.record("server_memory", "MB", [Self.processFootprintMB(pid)])
                    }
                    self.serverSessionsSurvive(id) { ids in
                        // Restart started another server: the bench's own (its socket is in the bench
                        // folder), never the user's.
                        let now = pid_t(self.manager.env.serverRequest(socket, ["t": "hello"])?["pid"] as? Int ?? 0)
                        ids.forEach { self.manager.close($0) }
                        self.manager.setKeepSessionsRunning(false)
                        for p in Set([pid, now]) where p > 0 { kill(p, SIGTERM) }
                        done()
                    }
                }
               }
              }
            }
        }
    }

    /// Losing open sessions is the worst failure there is. With several in the server: Settings › Restart
    /// (they resume in a new server) and turning the setting off with End and Continue (they continue in
    /// the app) keep every one open, in its place (a pane's queued child-exited message once reached the
    /// replacement surface at the same address and closed it).
    private func serverSessionsSurvive(_ first: UUID, done: @escaping ([UUID]) -> Void) {
        var ids = [first]
        let order = { [unowned self] in self.manager.workspace.openSessionsInOrder.filter(ids.contains) }
        let kept: ([UUID]) -> Bool = { [unowned self] before in
            ids.allSatisfy { self.manager.live[$0] != nil && self.manager.workspace.sessions[$0]?.closedAt == nil }
                && order() == before
        }
        func more(_ n: Int, then: @escaping () -> Void) {
            guard n > 0 else { return then() }
            manager.newSession(agent: .shell)
            guard let id = manager.workspace.selected, !ids.contains(id) else { return then() }
            ids.append(id)
            wait(for: id, in: \.readyWaiters) { more(n - 1, then: then) }
        }
        more(7) { [weak self] in
            guard let self else { return }
            let before = order()
            self.manager.restartServer()
            self.poll(timeout: 4, until: { !kept(before) }) {
                self.record("server_restart_keeps_sessions", "bool", [kept(before) ? 1 : 0])
                self.manager.setKeepSessionsRunning(false)
                self.manager.endServerSessions()
                self.poll(timeout: 4, until: { !kept(before) }) {
                    let inApp = ids.allSatisfy { self.manager.workspace.sessions[$0]?.serverHosted != true }
                    self.record("server_end_keeps_sessions", "bool", [kept(before) && inApp ? 1 : 0])
                    done(ids)
                }
            }
        }
    }

    /// A hook sent to the server's hook socket, as a server session's agent sends it: how long until it
    /// reaches the app through its subscription (-1: never).
    private func serverHookTrip(_ id: UUID, socket: String, done: @escaping () -> Void) {
        let t0 = Self.now()
        let previous = manager.onHook
        var finished = false
        let finish: (Double) -> Void = { [weak self] ms in
            guard let self, !finished else { return }
            finished = true
            self.manager.onHook = previous
            self.record("server_hook_delivery", "ms", [ms])
            done()
        }
        manager.onHook = { msg in
            previous?(msg)
            if msg.surface == id, msg.event.event == "CorralBench" { finish(Self.ms(since: t0)) }
        }
        let line = Data(#"{"surface":"\#(id.uuidString)","agent":"shell","event":"CorralBench","payload":{}}"#.utf8)
        EventClient.send(line + Data([0x0A]), to: ServerWire.hookPath(forSocket: socket))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { finish(-1) }
    }

    private func serverRoundTrips(_ id: UUID, remaining: Int, samples: [Double], done: @escaping () -> Void) {
        guard remaining > 0, let ls = manager.live[id] else {
            record("server_command_round_trip", "ms", samples)
            done()
            return
        }
        let t0 = Self.now()
        wait(for: id, in: \.commandWaiters) { [weak self] in
            self?.serverRoundTrips(id, remaining: remaining - 1, samples: samples + [Self.ms(since: t0)], done: done)
        }
        ls.terminal.perform(binding: "text:true\\n")
    }

    /// Another process's footprint and CPU time (the session server).
    static func processFootprintMB(_ pid: pid_t) -> Double {
        pidUsage(pid).map { Double($0.ri_phys_footprint) / 1_048_576 } ?? 0
    }

    static func processCPUSeconds(_ pid: pid_t) -> Double {
        guard let r = pidUsage(pid) else { return 0 }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(r.ri_user_time + r.ri_system_time) * Double(tb.numer) / Double(tb.denom) / 1e9
    }

    private static func pidUsage(_ pid: pid_t) -> rusage_info_v2? {
        var info = rusage_info_v2()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return rc == 0 ? info : nil
    }

    private func commandRoundTrips(remaining: Int, samples: [Double], done: @escaping () -> Void) {
        guard remaining > 0, let id = manager.workspace.selected, let ls = manager.live[id] else {
            record("command_round_trip", "ms", samples)
            done()
            return
        }
        let t0 = Self.now()
        wait(for: id, in: \.commandWaiters) { [weak self] in
            self?.commandRoundTrips(remaining: remaining - 1, samples: samples + [Self.ms(since: t0)], done: done)
        }
        ls.terminal.perform(binding: "text:true\\n")
    }

    /// Calls `then` when the waiter fires or after `readyTimeout` (timeouts are recorded as such).
    private func wait(for id: UUID, in path: ReferenceWritableKeyPath<BenchRunner, [UUID: () -> Void]>,
                      then: @escaping () -> Void) {
        var fired = false
        self[keyPath: path][id] = {
            guard !fired else { return }
            fired = true
            then()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + readyTimeout) { [weak self] in
            guard let self, !fired else { return }
            fired = true
            self[keyPath: path][id] = nil
            then()
        }
    }

    /// Cold: to terminals hidden long enough to have given back their frame and the copy of their screen.
    func measureSwitching(_ name: String = "switch_session", rounds: Int = 3) {
        var samples: [Double] = []
        let n = max(1, manager.workspace.openSessionsInOrder.count) * rounds
        for _ in 0..<n {
            let t0 = Self.now()
            manager.selectRelative(1)
            window?.window?.displayIfNeeded()
            samples.append(Self.ms(since: t0))
        }
        record(name, "ms", samples)
    }

    func measureStatusUpdates() {
        guard let id = manager.workspace.selected else { return }
        var samples: [Double] = []
        for i in 0..<200 {
            let t0 = Self.now()
            manager.apply(.progress(i % 2 == 0 ? .active : .removed), to: id)
            samples.append(Self.ms(since: t0))
        }
        record("status_update", "ms", samples)
    }

    /// After the switching burst has settled (hidden terminals drop their frames after 5 s): CPU, file
    /// watch batches (must be none: no loops), frames hidden terminals still hold, and memory.
    private func measureIdle(done: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
            guard let self else { return }
            let cpu0 = Self.cpuSeconds(), wakes0 = Self.wakeups(), events0 = self.manager.watcherEvents, writes0 = self.manager.stateWrites
            let t0 = Self.now()
            DispatchQueue.main.asyncAfter(deadline: .now() + self.idleSeconds) { [weak self] in
                guard let self else { return }
                let wall = Double(Self.now() - t0) / 1e9
                self.record("idle_cpu", "%", [100 * (Self.cpuSeconds() - cpu0) / max(wall, 0.001)])
                self.record("idle_wakeups", "/s", [Double(Self.wakeups() - wakes0) / max(wall, 0.001)])
                self.record("idle_watch_events", "count", [Double(self.manager.watcherEvents - events0)])
                self.record("idle_state_writes", "count", [Double(self.manager.stateWrites - writes0)])
                self.record("hidden_frames_held", "count", [Double(self.hiddenFramesHeld())])
                self.record("memory_settled", "MB", [Self.footprintMB()])
                self.record("iosurface_settled", "MB", [Self.iosurfaceMB()])
                self.measureSwitching("switch_session_cold", rounds: 1)
                self.measureBackground(done: done)
            }
        }
    }

    /// Sessions never clicked, as after a restart: hidden terminals must not poll or keep frames, also
    /// not for a window that changes its size.
    private func measureBackground(done: @escaping () -> Void) {
        let ids = (0..<8).map { _ in manager.newSession(agent: .shell, select: false) }
        window?.window?.setContentSize(NSSize(width: Self.windowSize.width - 40, height: Self.windowSize.height - 30))
        window?.window?.displayIfNeeded()
        // Past `frameDropDelay`: until then each may keep its last frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in
            guard let self else { return }
            self.record("iosurface_background", "MB", [Self.iosurfaceMB()])
            let wakes0 = Self.wakeups(), t0 = Self.now(), seconds = min(self.idleSeconds, 3)
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self else { return }
                self.record("background_wakeups", "/s", [Double(Self.wakeups() - wakes0) / max(Self.ms(since: t0) / 1000, 0.001)])
                ids.forEach { self.manager.close($0) }
                self.window?.window?.setContentSize(Self.windowSize)
                done()
            }
        }
    }

    /// The bench window (points): a 14" MacBook screen's, which the budgets were measured at.
    static let windowSize = NSSize(width: 1512, height: 949)

    /// Before the idle measurement: longer than `TerminalView.frameDropDelay` (5 s).
    var settle: TimeInterval = 6.5

    /// Hidden terminals whose layer still holds a frame (`renderReport`; fake terminals report none).
    private func hiddenFramesHeld() -> Int {
        manager.live.filter { id, ls in
            id != manager.workspace.selected
                && (ls.terminal.renderReport()["layer"] as? String).map { $0.contains("frame=") && !$0.contains("frame=none") } == true
        }.count
    }

    func measureClose() {
        var samples: [Double] = [], closeFree: [Double] = []
        for id in manager.workspace.openSessionsInOrder {
            let t0 = Self.now()
            // Freeing the terminal, measured apart (diagnostics, no budget). destroy() is idempotent: close's own call then finds the terminal ended.
            manager.live[id]?.terminal.destroy()
            closeFree.append(Self.ms(since: t0))
            manager.close(id)
            window?.window?.displayIfNeeded()
            samples.append(Self.ms(since: t0))
        }
        record("session_close", "ms", samples)
        record("session_close_free", "ms", closeFree)
    }

    // MARK: Direct agent launch

    /// Prints the marker, then exits 3.
    static let stubMarker = "CORRAL-STUB-READY"
    static let stubAgent = "printf '%s\\n' \(stubMarker); sleep 0.5; (exit 3)"
    static let integrationProbe = "print -r -- INTEG=${+functions[_ghostty_precmd]}"

    /// A Claude session running a stub agent: time to the marker and to the cover dropping, nothing
    /// shown before the marker (no prompt, no echoed command), exit report, and Ghostty shell
    /// integration in the follow-up shell. Then the old typed path for comparison.
    func measureAgentLaunch(done: @escaping () -> Void) {
        guard agentLaunchCheck else { done(); return }
        guard AgentLaunch.supportsDirect(shell: manager.env.loginShell) else {
            record("agent_launch_direct", "bool", [0])
            done()
            return
        }
        let t0 = Self.now()
        var readyMs: Double?
        let token = UUID()
        manager.newSession(agent: .claude, input: Self.stubAgent)
        window?.window?.displayIfNeeded()
        guard let id = manager.workspace.selected, manager.launchKind(id) != nil else { done(); return }
        launchObservers[token] = { [weak self] changed in
            guard changed == id, readyMs == nil, self?.manager.launchKind(id) == nil else { return }
            readyMs = Self.ms(since: t0)
        }
        var exitCode: Int?
        var exitMs: Double?
        exitWaiters[id] = { code in
            exitCode = code
            exitMs = Self.ms(since: t0)
        }
        poll(timeout: readyTimeout, until: { [weak self] in self?.text(id).contains(Self.stubMarker) == true }) { [weak self] in
            guard let self else { return }
            let markerMs = Self.ms(since: t0)
            let screen = self.text(id)
            let before = screen.components(separatedBy: Self.stubMarker).first ?? screen
            let clean = screen.contains(Self.stubMarker) && !SessionManager.hasVisibleText(before)
            self.poll(timeout: self.readyTimeout, until: { exitMs != nil && readyMs != nil }) {
                self.record("agent_launch_marker", "ms", [markerMs])
                self.record("agent_launch_ready", "ms", [readyMs ?? -1])
                self.record("agent_launch_clean", "bool", [clean ? 1 : 0])
                self.record("agent_exit_report", "ms", [exitMs ?? -1])
                self.record("agent_exit_code", "code", [Double(exitCode ?? -1)])
                self.launchObservers[token] = nil
                self.exitWaiters[id] = nil
                self.checkFollowUpShell(id) {
                    self.checkFollowUpExitCloses(id) {
                        self.checkNoOrphans { self.measureTypedLaunch(done: done) }
                    }
                }
            }
        }
    }

    /// After the stub exits: wait for the follow-up shell's prompt, then ask it whether Ghostty's
    /// shell integration is loaded (its command-finished report is the second proof).
    private func checkFollowUpShell(_ id: UUID, done: @escaping () -> Void) {
        poll(timeout: readyTimeout, until: { [weak self] in self?.manager.status(id)?.agent == .shell }) { [weak self] in
            guard let self else { return }
            let t0 = Self.now()
            self.wait(for: id, in: \.readyWaiters) {
                let promptMs = Self.ms(since: t0)
                var finished = false
                self.wait(for: id, in: \.commandWaiters) { finished = true }
                self.manager.live[id]?.terminal.perform(binding: "text:\(Self.integrationProbe)\\n")
                self.poll(timeout: self.readyTimeout, until: { finished || self.text(id).contains("INTEG=1") }) {
                    self.poll(timeout: 1, until: { finished }) {
                        self.record("followup_prompt", "ms", [promptMs])
                        self.record("followup_integration", "bool", [self.text(id).contains("INTEG=1") ? 1 : 0])
                        self.record("followup_command_finished", "bool", [finished ? 1 : 0])
                        done()
                    }
                }
            }
        }
    }

    /// `exit` in the follow-up shell closes the session like a plain shell's (libghostty must not
    /// hold a command-started surface open with "Process exited. Press any key…").
    private func checkFollowUpExitCloses(_ id: UUID, done: @escaping () -> Void) {
        let t0 = Self.now()
        manager.live[id]?.terminal.perform(binding: "text:exit\\n")
        poll(timeout: readyTimeout, until: { [weak self] in self?.manager.live[id] == nil }) { [weak self] in
            guard let self else { return }
            let closed = self.manager.live[id] == nil
            self.record("followup_exit_closes", "bool", [closed ? 1 : 0])
            if closed { self.record("followup_exit_close", "ms", [Self.ms(since: t0)]) }
            done()
        }
    }

    /// Nothing of the launch outlives the session: a launch shell that never prompts must not leave
    /// processes behind (gitstatus/p10k left one zsh per launch blocked on its FIFO).
    private func checkNoOrphans(done: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.record("agent_launch_orphans", "count", [Double(Self.orphans(matching: Self.stubMarker))])
            done()
        }
    }

    /// Processes reparented to launchd whose command line contains `marker`.
    static func orphans(matching marker: String) -> Int {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-Ao", "ppid=,command="]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { line in
            let t = line.drop { $0 == " " }
            return t.hasPrefix("1 ") && t.contains(marker)
        }.count
    }

    /// Tab completion in a plain shell: a real Tab key event (AppKit keyDown → libghostty → the user's
    /// zsh completion) must complete a unique directory prefix; a raw tab byte is the comparison that
    /// tells a key-path problem from a shell one.
    func measureTabCompletion(done: @escaping () -> Void) {
        guard tabCheck else { done(); return }
        let target = "corral-tab-probe-target"
        try? FileManager.default.createDirectory(at: Self.benchDirectory.appendingPathComponent(target),
                                                 withIntermediateDirectories: true)
        sampleTabCompletion(target: target, samples: [], done: done)
    }

    // Fresh shells keep each first completion independent. Only the last joins the close benchmark.
    private func sampleTabCompletion(target: String, samples: [Double], done: @escaping () -> Void) {
        manager.newSession(agent: .shell, cwd: Self.benchDirectory.path)
        guard let id = manager.workspace.selected, let ls = manager.live[id] else { done(); return }
        let completed = { [weak self] in self?.text(id).contains("\(target)/") == true }
        wait(for: id, in: \.readyWaiters) { [weak self] in
            guard let self else { return }
            ls.terminal.perform(binding: "text:cd corral-tab-pro")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let view = ls.terminal.view
                self.window?.window?.makeFirstResponder(view)
                let t0 = Self.now()
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let tab = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: self.window?.window?.windowNumber ?? 0, context: nil,
                                                  characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) {
                        type == .keyDown ? view.keyDown(with: tab) : view.keyUp(with: tab)
                    }
                }
                // A 10 ms poll would round a large fraction of the latency up to the next tick.
                self.poll(timeout: 3, interval: 0.001, until: completed) {
                    let elapsed = Self.ms(since: t0)
                    if completed() {
                        let times = samples + [elapsed]
                        if times.count < 7 {
                            self.manager.close(id)
                            self.sampleTabCompletion(target: target, samples: times, done: done)
                            return
                        }
                        self.record("tab_completion_key", "bool", [1])
                        self.record("tab_completion_key_ms", "ms", times)
                        self.measureTabMenu(done: done)
                        return
                    }
                    self.record("tab_completion_key", "bool", [0])
                    // Same line, raw tab byte straight to the pty.
                    ls.terminal.perform(binding: "text:\\t")
                    self.poll(timeout: 3, until: completed) {
                        self.record("tab_completion_raw", "bool", [completed() ? 1 : 0])
                        done()
                    }
                }
            }
        }
    }

    /// ⌘F through the window: the find bar's query must count the printed text.
    func measureFind(done: @escaping () -> Void) {
        manager.newSession(agent: .shell, cwd: Self.benchDirectory.path)
        guard let id = manager.workspace.selected else { done(); return }
        wait(for: id, in: \.readyWaiters) { [weak self] in
            self?.checkFind(id, "find_counts_matches") {
                self?.manager.close(id)
                done()
            }
        }
    }

    /// The matches are scrolled out of view: the search must reach the scrollback.
    private func checkFind(_ id: UUID, _ metric: String, done: @escaping () -> Void) {
        guard let ls = manager.live[id], let w = window else { done(); return }
        let needle = "corral-find-probe"
        ls.terminal.perform(binding: "text:echo \(needle)-1 \(needle)-2; seq 1 400\\n")
        poll(timeout: 5, until: { [weak self] in
            let t = self?.text(id) ?? ""
            return t.contains("400") && !t.contains(needle)
        }) {
            w.findInTerminal(nil)
            let bar = w.container.findBar
            bar.field.stringValue = needle
            bar.fieldChanged()
            self.poll(timeout: 3, until: { bar.total >= 4 }) {
                self.record(metric, "bool", [bar.total >= 4 ? 1 : 0])
                self.record(metric + "_total", "count", [Double(bar.total)])
                w.container.endFind()
                done()
            }
        }
    }

    /// Several matches: the user's completion menu (e.g. fzf-tab) must list them. In a shell of its own:
    /// clearing the last check's line with Ctrl-C didn't always land on a busy machine, and the typing
    /// then went onto that line.
    private func measureTabMenu(done: @escaping () -> Void) {
        for n in ["corral-tab-menu-alpha", "corral-tab-menu-beta"] {
            try? FileManager.default.createDirectory(at: Self.benchDirectory.appendingPathComponent(n), withIntermediateDirectories: true)
        }
        manager.newSession(agent: .shell, cwd: Self.benchDirectory.path)
        guard let id = manager.workspace.selected, let ls = manager.live[id] else { done(); return }
        let listed = { [weak self] in
            let t = self?.text(id) ?? ""
            return t.contains("alpha") && t.contains("beta")
        }
        wait(for: id, in: \.readyWaiters) { [weak self] in
            guard let self else { return }
            ls.terminal.perform(binding: "text:cd corral-tab-menu-")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                let view = ls.terminal.view
                self.window?.window?.makeFirstResponder(view)
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let tab = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: self.window?.window?.windowNumber ?? 0, context: nil,
                                                  characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48) {
                        type == .keyDown ? view.keyDown(with: tab) : view.keyUp(with: tab)
                    }
                }
                // Correctness, not speed (that is tab_completion_key_ms): room for a busy machine's shell.
                self.poll(timeout: 8, until: listed) {
                    self.record("tab_menu_lists_matches", "bool", [listed() ? 1 : 0])
                    // What the screen showed instead, next to the results (the shell is the user's own).
                    if !listed(), let output = self.output {
                        try? self.text(id).write(to: output.appendingPathExtension("tab-menu.txt"), atomically: true, encoding: .utf8)
                    }
                    ls.terminal.perform(binding: "text:\\x1b")
                    done()
                }
            }
        }
    }

    /// ⌘D: a split pane's shell comes up next to the session's terminal, and `exit` closes the pane.
    func measureSplit(done: @escaping () -> Void) {
        guard let id = manager.workspace.selected, manager.live[id] != nil else { done(); return }
        let t0 = Self.now()
        manager.split(id, direction: .right)
        guard let pane = manager.panes.values.first(where: { $0.owner == id }) else { done(); return }
        wait(for: pane.id, in: \.readyWaiters) { [weak self] in
            guard let self else { return }
            self.record("split_pane_ready", "ms", [Self.ms(since: t0)])
            self.record("split_hosted", "bool", [self.window?.container.splitHosts[id] != nil ? 1 : 0])
            pane.terminal.perform(binding: "text:exit\\n")
            self.poll(timeout: self.readyTimeout, until: { self.manager.panes[pane.id] == nil }) {
                self.record("split_exit_closes", "bool", [self.manager.panes[pane.id] == nil ? 1 : 0])
                self.record("split_unhosted", "bool", [self.window?.container.splitHosts[id] == nil ? 1 : 0])
                done()
            }
        }
    }

    static let replayMarker = "CORRAL-REPLAY-DONE"
    /// Stands in for `claude --resume` drawing a transcript: 40 lines over ~1 s, then the end.
    static let replayStub = "for i in $(seq 1 40); do echo history line $i; sleep 0.025; done; echo \(replayMarker); sleep 3"

    /// A resume replays its transcript top to bottom; the cover must lift only once that is done,
    /// so the finished screen appears at once (never a half-drawn one).
    func measureResumeReveal(done: @escaping () -> Void) {
        guard agentLaunchCheck, AgentLaunch.supportsDirect(shell: manager.env.loginShell) else { done(); return }
        let t0 = Self.now()
        let token = UUID()
        manager.newSession(agent: .claude, input: Self.replayStub, agentSessionId: "corral-bench-replay")
        guard let id = manager.workspace.selected, manager.launchKind(id) == .resuming else { done(); return }
        var completeAtReveal: Bool?
        launchObservers[token] = { [weak self] changed in
            guard let self, changed == id, completeAtReveal == nil, self.manager.launchKind(id) == nil else { return }
            completeAtReveal = self.manager.live[id]?.terminal.viewportText().contains(Self.replayMarker) == true
            self.record("resume_reveal", "ms", [Self.ms(since: t0)])
        }
        poll(timeout: readyTimeout, until: { completeAtReveal != nil }) { [weak self] in
            guard let self else { return }
            self.launchObservers[token] = nil
            self.record("resume_reveal_complete", "bool", [completeAtReveal == true ? 1 : 0])
            self.manager.close(id)
            done()
        }
    }

    /// The old path for comparison: the stub typed into a fresh shell's first prompt.
    private func measureTypedLaunch(done: @escaping () -> Void) {
        let t0 = Self.now()
        manager.newSession(agent: .shell)
        guard let id = manager.workspace.selected else { done(); return }
        manager.live[id]?.terminal.perform(binding: "text:\(Self.stubAgent.replacingOccurrences(of: "\\", with: "\\\\"))\\n")
        poll(timeout: readyTimeout, until: { [weak self] in
            (self?.text(id).components(separatedBy: Self.stubMarker).count ?? 0) > 2
        }) { [weak self] in
            guard let self else { return }
            let ms = Self.ms(since: t0)
            let before = self.text(id).components(separatedBy: Self.stubMarker).first ?? ""
            self.record("typed_launch_marker", "ms", [ms])
            self.record("typed_launch_clean", "bool", [SessionManager.hasVisibleText(before) ? 0 : 1])
            done()
        }
    }

    private var launchObservers: [UUID: (UUID) -> Void] = [:]
    private var observing = false

    private func text(_ id: UUID) -> String { manager.live[id]?.terminal.screenText() ?? "" }

    /// Bench-only polling for screen contents; calls `then` once on success or timeout.
    private func poll(timeout: Double, interval: Double = 0.01, until condition: @escaping () -> Bool,
                      then: @escaping () -> Void) {
        if !observing {
            observing = true
            manager.observe { [weak self] change in
                if case .status(let id) = change { self?.launchObservers.values.forEach { $0(id) } }
            }
        }
        let deadline = Self.now() + UInt64(timeout * 1e9)
        func tick() {
            if condition() || Self.now() >= deadline { then(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: tick)
        }
        tick()
    }

    private func write() {
        guard let output else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(metrics).write(to: output)
    }

    // MARK: Measurement helpers

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
    static func ms(since t0: UInt64) -> Double { Double(now() - t0) / 1e6 }

    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    /// Resident IOSurface memory (terminal frames) in this process.
    static func iosurfaceMB() -> Double {
        var address: mach_vm_address_t = 0, size: mach_vm_size_t = 0, depth: natural_t = 0, total: UInt64 = 0
        while true {
            var info = vm_region_submap_info_data_64_t()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_data_64_t>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    mach_vm_region_recurse(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard kr == KERN_SUCCESS else { break }
            if info.is_submap != 0 { depth += 1; continue }
            if info.user_tag == VM_MEMORY_IOSURFACE { total += UInt64(info.pages_resident) * UInt64(vm_page_size) }
            address += size
        }
        return Double(total) / 1_048_576
    }

    /// Times this process woke the CPU so far.
    static func wakeups() -> UInt64 {
        var info = rusage_info_v4()
        let ok = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        // Those that woke the whole package too are counted in it.
        return ok == 0 ? info.ri_interrupt_wkups : 0
    }

    static func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }

    static func msSinceProcessStart() -> Double {
        var kp = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &kp, &size, nil, 0) == 0 else { return 0 }
        let start = kp.kp_proc.p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1e6
        return (Date().timeIntervalSince1970 - started) * 1000
    }
}
