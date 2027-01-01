import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Budgets for everything Corral does around the terminal (fake terminals, debug build).
/// Real-terminal numbers (surface creation, shell ready, rendering) come from `CORRAL_BENCH`.
/// Debug builds are ~3-5x slower than release, so passing here means release has headroom.
/// Budgets are enforced by scripts/perf.sh (CORRAL_PERF=1, release, serial). In the normal parallel
/// test run the numbers are only printed: other suites share the main thread and skew them.
@MainActor
@Suite(.serialized)
struct PerformanceTests {
    static let enforce = ProcessInfo.processInfo.environment["CORRAL_PERF"] != nil

    func p95(_ xs: [Double]) -> Double { BenchRunner.Metric.percentile(xs, 0.95) }

    func budget(_ name: String, _ value: Double, below limit: Double) {
        print("PERF \(name): \(String(format: "%.3f", value)) (budget \(limit))")
        if Self.enforce { #expect(value < limit, "\(name) over budget") }
    }

    func time(_ body: () -> Void) -> Double {
        let t0 = BenchRunner.now()
        body()
        return BenchRunner.ms(since: t0)
    }

    /// CPU time of this thread: what else the Mac is doing doesn't count.
    func cpu(_ body: () -> Void) -> Double {
        let t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        body()
        return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - t0) / 1e6
    }

    /// Manager + sidebar + container + window, like the real app.
    func makeApp(sessions: Int, folders: Int = 10, closed: Int = 0) -> (Fixture, MainWindowController) {
        let f = Fixture()
        let w = MainWindowController(manager: f.manager)
        var folderIds: [UUID] = []
        for i in 0..<folders { folderIds.append(f.manager.newFolder(name: "Folder \(i)")) }
        for i in 0..<(sessions + closed) {
            let folder: UUID? = folders > 0 && i % 3 != 0 ? folderIds[i % folders] : nil
            f.manager.newSession(agent: i % 2 == 0 ? .claude : .shell, cwd: f.dir.path, folder: .some(folder))
        }
        for id in f.manager.workspace.openSessionsInOrder.prefix(closed) { f.manager.close(id) }
        return (f, w)
    }

    /// `corral output` of a session with a long scrollback, on the main thread.
    @Test func tailOfALongScrollback() {
        let screen = (0..<50_000).map { "line \($0) of some build output with a few words in it: ok   " }.joined(separator: "\n") + "\n\n\n"
        let xs = (0..<9).map { _ in cpu { _ = SessionManager.tail(screen, lines: 40) } }.sorted()
        print("PERF   corral output: min \(String(format: "%.3f", xs[0])), max \(String(format: "%.3f", xs[8])), n 9")
        budget("corral output, 40 of 50,000 lines, CPU ms", xs[4], below: 2)
    }

    @Test func benchRunnerEndToEndWithFakeTerminals() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.factory.emitReady = true
        let marker = BenchRunner.stubMarker
        f.factory.onBinding = { t, binding in
            guard binding.hasPrefix("text:") else { return }
            // `exit` in the follow-up shell: libghostty (patched, no forced wait-after-command) closes it.
            if binding == "text:exit\\n" {
                DispatchQueue.main.async { f.manager.closeRequested(t, processAlive: false) }
                return
            }
            // Typed stub (old path): echoed command line, then its output.
            if binding.contains(marker) { t.text = "~ ❯ printf '%s\\n' \(marker); sleep 0.5\n\(marker)\n" }
            if binding.contains("INTEG") { t.text += "INTEG=1\n" }
            DispatchQueue.main.async {
                _ = f.manager.perform(.commandFinished(exitCode: 0, seconds: 0.01), terminal: t)
            }
        }
        // Direct stub agent: first frame, exit report, then the follow-up shell's prompt.
        f.factory.onMake = { t in
            guard t.launch.command != nil else { return }
            t.text = "\n\(marker)\n"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                f.manager.handleHook(HookWire.Message(surface: t.sessionId,
                                                      event: HookEvent(agent: .claude, event: AgentLaunch.exitEvent, exitCode: 3)))
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    _ = f.manager.perform(.pwd(f.dir.path), terminal: t)
                }
            }
        }
        let w = MainWindowController(manager: f.manager)
        let out = f.dir.appendingPathComponent("bench.json")
        let bench = BenchRunner(manager: f.manager, window: w, output: out)
        bench.tabCheck = false  // needs a real shell (scripts/perf.sh --app)
        bench.sessionCount = 12
        bench.commandRounds = 5
        bench.idleSeconds = Self.enforce ? 5 : 0.2
        bench.settle = Self.enforce ? 1 : 0
        await withCheckedContinuation { c in bench.run { c.resume() } }

        let metrics = try JSONDecoder().decode([BenchRunner.Metric].self, from: Data(contentsOf: out))
        let byName = Dictionary(uniqueKeysWithValues: metrics.map { ($0.name, $0) })
        for name in ["launch_to_ready", "memory_baseline", "session_create_sync", "session_shell_ready",
                     "memory_with_sessions", "command_round_trip", "switch_session", "status_update",
                     "idle_cpu", "idle_watch_events", "hidden_frames_held", "memory_settled", "iosurface_settled",
                     "idle_wakeups", "iosurface_background", "background_wakeups",
                     "session_close", "memory_after_close"] {
            #expect(byName[name] != nil, "\(name) missing")
        }
        #expect(byName["session_create_sync"]?.samples.count == 12)
        #expect(byName["agent_launch_clean"]?.p50 == 1)
        #expect((byName["agent_launch_ready"]?.p50 ?? -1) >= 0)
        #expect(byName["agent_exit_code"]?.p50 == 3)
        #expect(byName["followup_integration"]?.p50 == 1)
        #expect(byName["followup_command_finished"]?.p50 == 1)
        #expect(byName["followup_exit_closes"]?.p50 == 1)
        #expect(byName["agent_launch_orphans"]?.p50 == 0)
        #expect(byName["split_hosted"]?.p50 == 1)
        #expect(byName["split_exit_closes"]?.p50 == 1)
        #expect(byName["typed_launch_clean"]?.p50 == 0)
        #expect(byName["command_round_trip"]?.samples.count == 5)
        #expect(byName["idle_watch_events"]?.p50 == 0 && byName["hidden_frames_held"]?.p50 == 0)
        #expect(f.manager.live.isEmpty)
        // No polling: idle CPU is ~0. In-test this includes the test harness's own threads;
        // the real number comes from `scripts/perf.sh --app`.
        budget("idle CPU % (incl. test harness)", byName["idle_cpu"]?.p50 ?? 100, below: 0.5)
        print("PERF bench(fake terminals):", metrics.map { "\($0.name)=p50 \(String(format: "%.2f", $0.p50)) p95 \(String(format: "%.2f", $0.p95))\($0.unit)" }.joined(separator: ", "))

        // Benchmark environment never touches real state.
        let benchEnv = BenchRunner.environment()
        defer { try? FileManager.default.removeItem(at: BenchRunner.benchDirectory) }
        #expect(benchEnv.claudeBinary == nil)
        // Never the running app's control socket or skill link (a bench once took control.sock).
        #expect(benchEnv.controlPath == nil && benchEnv.skillHome == nil)
        #expect(benchEnv.roots.opencodeDB.path.contains("corral-bench-") && benchEnv.jobsDir.path.contains("corral-bench-"))
        #expect(!benchEnv.notifications)
        #expect(benchEnv.store.url.path.contains("corral-bench-"))
        benchEnv.openURL(URL(fileURLWithPath: "/"))
        benchEnv.alert("", "")
        benchEnv.setBadge(nil)
        #expect(BenchRunner.footprintMB() > 0)
        #expect(BenchRunner.msSinceProcessStart() > 0)
        #expect(BenchRunner.Metric.percentile([], 0.5) == 0)
    }

    @Test func creatingSessionsStaysFast() {
        let (f, w) = makeApp(sessions: 0)
        defer { f.cleanup() }
        _ = w
        var samples: [Double] = []
        for _ in 0..<150 {
            samples.append(time { f.manager.newSession(agent: .shell, cwd: f.dir.path) })
        }
        budget("create session p95 ms (150 sessions, sidebar+container live)", p95(samples), below: 2.5)
    }

    @Test func switchingSessionsIsInstant() {
        let (f, w) = makeApp(sessions: 120)
        defer { f.cleanup() }
        var samples: [Double] = []
        for _ in 0..<300 {
            samples.append(time {
                f.manager.selectRelative(1)
                w.window?.contentView?.layoutSubtreeIfNeeded()
            })
        }
        budget("switch session p95 ms (120 sessions)", p95(samples), below: 3)
    }

    @Test func statusUpdatesAreCheap() {
        let (f, w) = makeApp(sessions: 120)
        defer { f.cleanup() }
        _ = w
        let ids = f.manager.workspace.openSessionsInOrder
        var samples: [Double] = []
        for i in 0..<1000 {
            let id = ids[i % ids.count]
            samples.append(time { f.manager.apply(.progress(i % 2 == 0 ? .active : .removed), to: id) })
        }
        budget("status update p95 ms", p95(samples), below: 0.3)
    }

    /// The list narrowed to working sessions: a change that moves no row doesn't cost a second look at all of them.
    @Test func statusUpdatesAreCheapInTheNarrowedList() {
        let (f, w) = makeApp(sessions: 400)
        defer { f.cleanup() }
        _ = w
        f.manager.setShownStates([.working])
        let ids = f.manager.workspace.openSessionsInOrder
        let samples = (0..<400).map { i in cpu { f.manager.apply(.terminalTitle("Title \(i)"), to: ids[i]) } }
        budget("status update p95 CPU ms (narrowed list, 400 sessions)", p95(samples), below: 0.9)
    }

    @Test func sidebarFullReloadScales() {
        let (f, w) = makeApp(sessions: 200, folders: 20, closed: 40)
        defer { f.cleanup() }
        var samples: [Double] = []
        for _ in 0..<30 {
            samples.append(time { w.sidebar.reload() })
        }
        budget("sidebar in-place refresh p95 ms (200 open, 20 folders, 40 closed)", p95(samples), below: 2)

        // Structural change through the animated diff path (one row in, one row out).
        var ops: [Double] = []
        for i in 0..<20 {
            ops.append(time {
                let id = f.manager.newFolder(name: "tmp \(i)")
                f.manager.deleteFolder(id)
            })
        }
        budget("sidebar insert+remove via diff p95 ms (2 structural updates)", p95(ops), below: 7)

        // Worst case: the diff gives up and the outline reloads everything.
        w.sidebar.planner = { _, _ in .reload }
        var full: [Double] = []
        for i in 0..<20 {
            full.append(time {
                let id = f.manager.newFolder(name: "tmp \(i)")
                f.manager.deleteFolder(id)
            })
        }
        budget("sidebar full reloadData p95 ms (2 full reloads, 280 rows)", p95(full), below: 7)
    }

    @Test func closingSessionsIncludingScrollback() {
        let (f, w) = makeApp(sessions: 60)
        defer { f.cleanup() }
        _ = w
        let scrollback = (0..<10_000).map { "line \($0): ./gradlew test --tests Foo" }.joined(separator: "\n")
        for t in f.factory.made { t.text = scrollback }
        var samples: [Double] = []
        for id in f.manager.workspace.openSessionsInOrder {
            samples.append(time { f.manager.close(id) })
        }
        budget("close session p95 ms (10k-line scrollback, indexed off-main)", p95(samples), below: 2.5)
    }

    @Test func hookToStatusLatency() async throws {
        let f = Fixture(start: true)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = f.selected!
        // Timestamp the status change itself instead of polling for it.
        var changedAt: UInt64 = 0
        f.manager.observe { change in
            if case .status(let s) = change, s == id { changedAt = BenchRunner.now() }
        }
        var samples: [Double] = []
        for i in 0..<50 {
            let event = i % 2 == 0 ? "UserPromptSubmit" : "Stop"
            let line = try #require(HookWire.encode(surface: id.uuidString, agent: "claude", event: event, payload: nil))
            changedAt = 0
            let t0 = BenchRunner.now()
            EventClient.send(line, to: f.env.socketPath)
            await waitUntil(timeout: 2) { changedAt != 0 }
            samples.append(Double(changedAt &- t0) / 1e6)
        }
        budget("hook→status p95 ms (socket → reducer → sidebar)", p95(samples), below: 4)
    }

    @Test func workspaceSaveAndLoad() throws {
        let f = Fixture()
        defer { f.cleanup() }
        var ws = Workspace()
        for i in 0..<500 {
            var r = SessionRecord(cwd: "/repo/\(i)", agent: .claude, title: "Session \(i)", agentSessionId: UUID().uuidString)
            if i % 5 == 0 { r.closedAt = Date() }
            ws.addSession(r)
        }
        ws.repair()
        let store = f.env.store
        let save = time { try? store.save(ws) }
        var loaded = Workspace()
        let load = time { loaded = store.load() }
        #expect(loaded.sessions.count == 500)
        budget("save state ms (500 sessions)", save, below: 30)
        budget("load state ms (500 sessions)", load, below: 30)
    }

    /// After every index refresh, on the main thread, over every saved session.
    @Test func syncingNamesOfManySavedSessions() {
        let f = Fixture()
        defer { f.cleanup() }
        var titles: [String: SearchIndex.AgentTitle] = [:], ids: [String: [UUID]] = [:]
        for i in 0..<600 {
            let r = SessionRecord(cwd: "/repo/\(i)", agent: i % 2 == 0 ? .claude : .pi, title: "Session \(i)",
                                  agentSessionId: i % 2 == 0 ? UUID().uuidString : "/pi/\(i).jsonl")
            f.manager.workspace.addSession(r)
            guard let key = r.searchKey else { continue }
            ids[key] = [r.id]
            titles[key] = .init(name: "Name \(i)", firstPrompt: String(repeating: "word \(i) ", count: 200))
        }
        f.manager.applyAgentTitles(titles, to: ids)
        #expect(f.manager.workspace.sessions.values.filter { $0.agentName != nil }.count == 600)
        var again: [Double] = []
        for _ in 0..<20 { again.append(time { f.manager.applyAgentTitles(titles, to: ids) }) }
        budget("name sync, nothing new p95 ms (600 saved)", p95(again), below: 2)
        // One renamed in its agent: that one only.
        let key = ids.keys.first!, id = ids[key]![0]
        titles[key] = .init(name: "Renamed", firstPrompt: nil)
        f.manager.applyAgentTitles(titles, to: ids)
        #expect(f.manager.workspace.sessions[id]?.agentName == "Renamed")
        // Its name was reset since: applied again.
        f.manager.workspace.sessions[id]?.agentName = nil
        f.manager.applyAgentTitles(titles, to: ids)
        #expect(f.manager.workspace.sessions[id]?.agentName == "Renamed")
    }

    @Test func searchPanelQueryLatency() async throws {
        let f = Fixture(start: true)
        defer { f.cleanup() }
        for i in 0..<300 {
            f.manager.index.addScrollback(session: UUID(), title: "s\(i)", cwd: "/r",
                                          text: (0..<200).map { "row \($0) token\(i % 7) kafka consumer lag" }.joined(separator: "\n"),
                                          created: Date(), closed: Date())
        }
        f.manager.index.queue.sync {}
        var samples: [Double] = []
        for q in ["kafka", "token3 lag", "consumer", "row 42", "zzz"] {
            let t0 = BenchRunner.now()
            _ = try f.manager.index.readQueue.sync { try f.manager.index.searchSync(q) }
            samples.append(BenchRunner.ms(since: t0))
        }
        budget("search p95 ms (300 sessions × 200 lines)", p95(samples), below: 15)
    }

    /// Opening Settings builds every page and checks which apps are installed; switching pages refreshes one.
    @Test func settingsOpenAndSwitchPages() {
        let (f, _) = makeApp(sessions: 50, closed: 200)
        defer { f.cleanup() }
        var w: SettingsWindowController?
        let open = time {
            w = SettingsWindowController(manager: f.manager)
            w?.refresh()
        }
        var switches: [Double] = []
        for _ in 0..<3 {
            for pane in SettingsPane.allCases { switches.append(time { w?.show(pane, animated: false) }) }
        }
        budget("settings open ms (every page built)", open, below: 200)
        budget("settings page switch p95 ms", p95(switches), below: 5)
    }

    /// A full chat opened, one more message, and a refresh that changes nothing.
    @Test func botChatOpensAndGrows() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        let place = BotPlace(room: bots.bots[0].id), view = BotChatView(bots)
        let text = "Here is **what** I found:\n\n- `one` thing\n- another\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n" + String(repeating: "More words. ", count: 30)
        func add() { bots.store.append(BotMessage(bot: place.room, name: "Ada", text: text), to: place.room) }
        for _ in 0..<BotChatView.shown { add() }
        // In a window (never on screen): without one every layout pass starts from nothing.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = window.contentView!.bounds
        view.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(view)
        let open = cpu { view.show(place); window.layoutIfNeeded() }
        var grown: [Double] = [], same: [Double] = []
        for _ in 0..<10 {
            add()
            grown.append(cpu { view.refresh(); window.layoutIfNeeded() })
            same.append(cpu { view.refresh(); window.layoutIfNeeded() })
        }
        let resized = [600, 1000, 700].map { w in cpu { window.setContentSize(NSSize(width: w, height: 700)); window.layoutIfNeeded() } }
        // Older ones on the way up, in the middle of scrolling.
        let older = (0..<4).map { _ in cpu { view.scroll.contentView.scroll(to: .zero); view.fill(); window.layoutIfNeeded() } }
        budget("bot chat older messages p95 ms", p95(older), below: 60)
        budget("bot chat resized p95 ms", p95(resized), below: 60)
        budget("bot chat open ms (the newest of 200 messages)", open, below: 300)
        budget("bot chat one more message p95 ms", p95(grown), below: 20)
        budget("bot chat unchanged refresh p95 ms", p95(same), below: 3)
    }

    @Test func hookProcessOverhead() throws {
        // The C binary every Claude hook runs synchronously; the agent waits for it.
        // posix_spawn directly: Foundation.Process adds tens of ms of its own in a busy test process.
        guard let hook = HookBinary.path else { return }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent("hook-in-\(UUID().uuidString)")
        try Data(#"{"hook_event_name":"Stop","session_id":"x"}"#.utf8).write(to: input)
        defer { try? FileManager.default.removeItem(at: input) }
        var samples: [Double] = []
        for _ in 0..<40 {
            let t0 = BenchRunner.now()
            #expect(Self.spawn(hook.path, ["claude", "Stop"], stdin: input.path,
                               env: ["CORRAL_SURFACE_ID=\(UUID().uuidString)", "CORRAL_SOCKET=/nonexistent.sock", "LLVM_PROFILE_FILE=/dev/null"]) == 0)
            samples.append(BenchRunner.ms(since: t0))
        }
        budget("corral-hook p95 ms per hook (incl. spawn)", p95(samples), below: 10)
    }

    static func spawn(_ path: String, _ args: [String], stdin: String, env: [String]) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, 0, stdin, O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        defer { posix_spawn_file_actions_destroy(&actions) }
        let argv = ([path] + args).map { strdup($0) } + [nil]
        let envp = env.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, path, &actions, nil, argv, envp) == 0 else { return -1 }
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        return (status >> 8) & 0xff
    }
}
