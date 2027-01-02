import AppKit
@testable import CorralCore
@testable import CorralKit
import Synchronization
import Testing

/// Settings › Run sessions in the background: sessions run in the session server; the app's pane runs the
/// attach client. The server is faked here (its own tests run the real one).
@MainActor
struct ServerModeTests {
    final class FakeServer {
        var requests: [[String: Any]] = []
        var alive: Set<UUID> = []
        var starts = 0
        var startable = true
        /// Answers nothing (crashed or quit); the next start brings up a new instance.
        var down = false
        var instance = "first"
        var version = ServerWire.version
        var features = RemoteHost.serverFeatures
        var serves: Bool { version == ServerWire.version && Set(features).isSuperset(of: RemoteHost.serverFeatures) }
        /// What the app's subscription would deliver.
        var hookHandler: ((HookWire.Message, Bool) -> Void)?
        func closed(_ id: UUID) -> Bool {
            requests.contains {
                $0["t"] as? String == "close"
                    && ($0["session"] as? String == id.uuidString || ($0["sessions"] as? [String])?.contains(id.uuidString) == true)
            }
        }
    }

    func fixture(_ server: FakeServer, start: Bool = true, more: @escaping (inout ManagerEnvironment) -> Void = { _ in }) -> Fixture {
        Fixture(start: start) {
            $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server"
            $0.serverSocket = "/tmp/support/server.sock"
            $0.ensureServer = { _, _ in
                server.starts += 1
                if server.down, server.startable {
                    server.down = false
                    server.instance = UUID().uuidString
                    server.alive = []
                    server.features = RemoteHost.serverFeatures
                }
                return server.startable && !server.down && server.serves ? server.instance : nil
            }
            $0.serverAsync = { work, done in done(work()) }
            $0.serverSubscribe = { _, handler in server.hookHandler = handler; return nil }
            $0.serverRequest = { _, m in
                server.requests.append(m)
                if server.down { return nil }
                switch m["t"] as? String {
                case "list": return ["t": "list", "instance": server.instance, "version": server.version,
                                     "sessions": server.alive.map { ["session": $0.uuidString, "alive": true] }]
                case "foreground": return ["t": "foreground", "pid": 4242]
                case "hello": return ["t": "hello", "version": server.version, "instance": server.instance,
                                      "sessions": server.alive.count, "memory": 3.2, "features": server.features]
                default: return ["t": "ok"]
                }
            }
            more(&$0)
        }
    }

    /// With background sessions on, a phone opens, reopens and starts sessions there without moving the
    /// Mac's selection, and closes like the Mac.
    @Test func phoneActsWithoutTakingTheMacsScreen() {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        #expect(f.manager.usesServer)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shown = f.selected!
        f.manager.newSession(agent: .opencode, cwd: f.dir.path, agentSessionId: "ses_1", select: false)
        let closed = f.manager.workspace.sessions.values.first { $0.agentSessionId == "ses_1" }!.id
        f.manager.select(shown)
        var answers: [[String: Any]] = []
        f.manager.phoneRequest(["cmd": "close", "session": closed.uuidString], from: nil, restricted: false) { answers.append($0) }
        #expect(answers.last?["ok"] as? Bool == true && f.manager.workspace.sessions[closed]?.closedAt != nil)

        let hit = SearchHit(key: "opencode:ses_1", agent: .opencode, sessionId: "ses_1", cwd: f.dir.path, title: "t", updated: nil, snippets: [])
        f.manager.phoneOpen(hit) { answers.append($0) }
        #expect(answers.last?["session"] as? String == closed.uuidString && f.manager.workspace.sessions[closed]?.closedAt == nil)
        let outside = SearchHit(key: "claude:new", agent: .claude, sessionId: "new", cwd: f.dir.path, title: "Old work", updated: nil, snippets: [])
        f.manager.phoneOpen(outside) { answers.append($0) }
        let resumed = (answers.last?["session"] as? String).flatMap(UUID.init(uuidString:))
        #expect(resumed.map { f.manager.workspace.sessions[$0]?.agentSessionId } == "new")
        f.manager.phoneRequest(["cmd": "new", "agent": "shell", "cwd": f.dir.path], from: nil, restricted: false) { answers.append($0) }
        #expect(answers.last?["ok"] as? Bool == true && answers.last?["machine"] == nil)
        #expect(f.selected == shown, "the Mac keeps showing what it showed")
    }

    /// Quit › End Sessions: the server quits with its sessions (the next start brings the installed version);
    /// their records stay open.
    @Test func quittingCanEndBackgroundSessions() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        #expect(f.manager.serverSessionsLive == [id])
        f.manager.endBackgroundSessionsForQuit()
        #expect(server.requests.last?["t"] as? String == "quit" && f.manager.workspace.sessions[id]?.closedAt == nil)
        f.manager.setAskOnQuit(false)
        #expect(!f.manager.workspace.settings.askOnQuit)
    }

    /// An update left a server running that lacks a feature: its sessions go on in it, new ones don't start there,
    /// and a restart, offered at launch and in Settings, brings the new one.
    @Test func aServerLackingAFeatureGetsNoNewSessions() async throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        let kept = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        server.alive = [kept]
        server.features.removeLast()
        server.requests = []
        f.ui.chooseAnswer = 1
        f.relaunch()
        await waitUntil { !f.ui.choices.isEmpty }
        #expect(f.ui.choices == ["Restart the background server?"] && f.ui.messages.last?.contains("Its session restarts with it.") == true)
        #expect(!server.requests.contains { ["quit", "close"].contains($0["t"] as? String) })
        let pane = try #require(f.terminal(kept)), command = try #require(pane.launch.command)
        #expect(command.contains("corral-server attach") && !command.contains("--spawn"))
        let inApp = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        #expect(f.terminal(inApp)?.launch.command?.contains("corral-server") == false)
        let w = SettingsWindowController(manager: f.manager)
        w.refreshServer()
        #expect(w.serverRow?.caption.contains("from an earlier version of Corral. Restart it") == true && w.restartServerButton.isEnabled)

        f.manager.restartServer()
        #expect(server.requests.last?["t"] as? String == "quit")
        server.down = true
        f.manager.closeRequested(pane, processAlive: false)
        await waitUntil { f.terminal(kept) !== pane }
        #expect(f.terminal(kept)?.launch.command?.contains("--spawn") == true && f.manager.workspace.sessions[kept]?.serverHosted == true)
        #expect(f.manager.workspace.sessions[f.manager.newSession(agent: .codex, cwd: f.dir.path)]?.serverHosted == true)
    }

    /// Not Now: once the old server ends by itself (its last session closed), new sessions run in the new one.
    @Test func anOutdatedServerThatEndsMakesRoomForTheNewOne() async throws {
        let server = FakeServer()
        let path = NSTemporaryDirectory() + "cs-\(UUID().uuidString.prefix(8)).sock"
        let listener = UnixListener(path: path)
        defer { listener.stop() }
        // The old server's side of the app's connection.
        let connection = Mutex<Int32?>(nil)
        try listener.start(queue: DispatchQueue(label: "old-server"), nonBlocking: false) { fd in
            _ = UnixSocket.write(ServerWire.json(["t": "hello", "id": 1, "version": ServerWire.version, "instance": "first", "features": []])
                + ServerWire.json(["t": "subscribed", "id": 2]), to: fd)
            connection.withLock { $0 = fd }
        }
        let f = fixture(server) { $0.serverSubscribe = { _, handler in ServerSubscription(path: path, handler: handler) } }
        defer { f.cleanup() }
        let kept = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        server.alive = [kept]
        server.features.removeLast()
        f.ui.chooseAnswer = 1
        f.relaunch()
        await waitUntil { !f.ui.choices.isEmpty }
        let inApp = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        #expect(f.manager.workspace.sessions[inApp]?.serverHosted == nil && !f.manager.usesServer)

        f.manager.close(kept)
        server.down = true
        listener.stop()
        Sys.close(try #require(connection.withLock { fd in defer { fd = nil }; return fd }))
        await waitUntil { f.manager.usesServer }
        let next = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        #expect(f.manager.workspace.sessions[next]?.serverHosted == true && server.instance != "first")
        #expect(f.manager.workspace.sessions[inApp]?.serverHosted == nil, "the one in the app stays there")
    }

    /// Without sessions nothing is lost: it is replaced unasked.
    @Test func anIdleServerLackingAFeatureIsReplaced() async {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        server.features.removeLast()
        f.relaunch()
        #expect(server.requests.contains { $0["t"] as? String == "quit" } && f.manager.launchInstance == nil)
        // A question would come in the main queue's next turn.
        try? await Task.sleep(for: .milliseconds(50))
        #expect(f.ui.choices.isEmpty)
    }

    @Test func onByDefaultOffKeepsSessionsInTheApp() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        #expect(f.manager.workspace.settings.keepSessionsRunning && AppSettings().keepSessionsRunning)
        // An older state file's "off" was the old default: the new key turns it on once.
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"keepSessionsRunning":false}"#.utf8))
        #expect(old.keepSessionsRunning)
        f.manager.setKeepSessionsRunning(false)
        server.starts = 0
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        #expect(f.terminal(id)?.launch.command?.contains("corral-server") == false)
        #expect(f.manager.workspace.sessions[id]?.serverHosted == nil && server.starts == 0)
    }

    /// On: the pane runs the attach client, which starts the session's own command (the direct launch's
    /// zsh script, or a login shell) in the server.
    @Test func newSessionsRunInTheServer() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let agent = try #require(f.selected)
        let command = try #require(f.terminal(agent)?.launch.command)
        #expect(command.hasPrefix("/Apps/Corral.app/Contents/MacOS/corral-server attach --socket /tmp/support/server.sock --session \(agent.uuidString) --spawn -- "))
        #expect(command.contains("zsh -fc") && command.contains("claude"))
        // Its hooks go to the server, which keeps them while Corral is closed.
        #expect(f.terminal(agent)?.launch.env["CORRAL_SOCKET"] == "/tmp/support/server-hooks.sock")
        #expect(f.manager.workspace.sessions[agent]?.serverHosted == true && server.starts == 1)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shell = try #require(f.selected)
        #expect(f.terminal(shell)?.launch.command?.hasSuffix("--spawn -- '/bin/zsh -l'") == true)
        // An application's shell starts with its command there (a pane can't type it).
        let htop = f.manager.launch(TerminalApp(name: "htop", command: "htop -d 5", icon: "symbol:terminal", tag: 99))
        let started = try #require(f.terminal(htop)?.launch)
        #expect(started.initialInput == nil && started.command?.contains("--spawn -- ") == true)
        #expect(started.command?.contains("htop -d 5") == true && started.command?.contains("exec") == true)
        // The app's agent detection asks the server: its pane's foreground process is the attach client.
        var pid: pid_t = 0
        f.manager.agentPid(shell, try #require(f.manager.live[shell])) { pid = $0 }
        #expect(pid == 4242)
        // Closing ends it in the server, not only the pane.
        f.manager.close(shell)
        #expect(server.closed(shell))
    }

    /// A server session's turn end waits for the server to name its agent, off the main thread: hooks
    /// coming meanwhile wait too and apply in order once it answers.
    @Test func hooksWaitForTheServersAnswerInOrder() throws {
        let server = FakeServer()
        var later: [() -> Void] = []
        let f = fixture(server) {
            $0.backgroundShells = { _ in [] }
            $0.serverAsync = { work, done in later.append { done(work()) } }
        }
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        func hook(_ event: String) { f.manager.handleHook(HookWire.Message(surface: id, event: HookEvent(agent: .claude, event: event))) }
        hook("UserPromptSubmit")
        #expect(f.manager.live[id]?.status.activity == .working)
        func answer() { let now = later; later = []; now.forEach { $0() } }
        answer()
        hook("Stop")
        hook("UserPromptSubmit")
        // Nothing applied before the answer: the Stop isn't overtaken by the next prompt.
        #expect(f.manager.live[id]?.status.activity == .working && !later.isEmpty)
        answer()
        #expect(f.manager.live[id]?.status.activity == .working)
        hook("Stop")
        #expect(f.manager.live[id]?.status.activity == .working)
        answer()
        #expect(f.manager.live[id]?.status.activity == .done)
    }

    /// A server session's pane ended (its client was dropped, the server quit): the session isn't
    /// closed. Still running there: a new pane attaches, keeping what the session showed. Server gone:
    /// it resumes. Ended there: it closes as any session would. A pane that keeps ending closes.
    @Test func aPaneThatEndsReattachesOrResumes() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.launchReady(id)
        f.transcripts(try #require(f.manager.workspace.sessions[id]?.agentSessionId))
        f.manager.live[id]?.status.phase = Phase(.working)
        server.alive = [id]
        let first = try #require(f.terminal(id))
        f.manager.closeRequested(first, processAlive: false)
        let second = try #require(f.terminal(id))
        #expect(second !== first && second.launch.command?.hasSuffix("--session \(id.uuidString)") == true)
        #expect(f.manager.workspace.sessions[id]?.closedAt == nil && f.manager.live[id]?.status.activity == .working)
        // A stale close from the old pane changes nothing.
        f.manager.closeRequested(first, processAlive: false)
        #expect(f.terminal(id) === second)

        server.down = true
        f.manager.closeRequested(second, processAlive: false)
        let third = try #require(f.terminal(id))
        #expect(third.launch.command?.contains("--resume") == true && f.manager.launchKind(id) == .resuming)
        #expect(server.starts == 2 && !server.down)

        server.alive = [id]  // the resume runs in the new server
        f.manager.closeRequested(third, processAlive: false)
        let fourth = try #require(f.terminal(id))
        #expect(fourth !== third)
        // Three tries within 30 s: the next end closes it.
        f.manager.closeRequested(fourth, processAlive: false)
        #expect(f.manager.workspace.sessions[id]?.closedAt != nil && f.manager.live[id] == nil && server.closed(id))
    }

    /// The server crashed under several sessions: the first pane to notice starts a new one, and the
    /// others, missing from it, still resume (their server is gone), never close.
    @Test func aServerCrashResumesEverySession() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        var ids: [UUID] = []
        for _ in 0..<3 {
            f.manager.newSession(agent: .claude, cwd: f.dir.path)
            let id = try #require(f.selected)
            f.manager.launchReady(id)
            f.transcripts(try #require(f.manager.workspace.sessions[id]?.agentSessionId))
            ids.append(id)
        }
        let panes = try ids.map { try #require(f.terminal($0)) }
        server.down = true
        for (id, pane) in zip(ids, panes) { f.manager.closeRequested(pane, processAlive: false); _ = id }
        for id in ids {
            #expect(f.manager.workspace.sessions[id]?.closedAt == nil && f.manager.live[id] != nil)
            #expect(f.terminal(id)?.launch.command?.contains("--resume") == true)
        }
        #expect(!ids.contains(where: server.closed))
    }

    /// An update left a server of another wire version running: its sessions end and resume in the app,
    /// and it isn't used.
    @Test func aServerOfAnotherVersionIsLeftAlone() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.launchReady(id)
        f.transcripts(try #require(f.manager.workspace.sessions[id]?.agentSessionId))
        server.alive = [id]
        server.version = ServerWire.version + 1
        f.relaunch()
        #expect(server.closed(id))
        let command = try #require(f.terminal(id)?.launch.command)
        #expect(!command.contains("corral-server") && command.contains("--resume"))
    }

    /// Corral restarts while an agent works in the server: the pane attaches showing it at work, and the
    /// hooks the server held (it finished meanwhile) arrive through the subscription.
    @Test func aRelaunchKeepsWorkAndCatchesUpOnHooks() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.launchReady(id)
        f.manager.handleHook(HookWire.Message(surface: id, event: HookEvent(agent: .claude, event: "UserPromptSubmit", message: nil, tool: nil)))
        #expect(f.manager.live[id]?.status.activity == .working)
        server.alive = [id]
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        server.hookHandler = nil
        f.makeManager()
        f.manager.start()
        #expect(f.manager.live[id]?.status.activity == .working)
        let deliver = try #require(server.hookHandler)
        deliver(HookWire.Message(surface: id, event: HookEvent(agent: .claude, event: "Stop")), true)
        #expect(f.manager.live[id]?.status.activity == .done)
    }

    /// What a server session showed is kept across a restart only where hooks keep it current: a
    /// turn end held for background commands counts as done (the hold lives in the app), and an agent
    /// without hooks doesn't stay working.
    @Test func onlyHookDrivenWorkIsKept() throws {
        let server = FakeServer()
        let f = fixture(server) {
            $0.backgroundShells = { _ in [99_999] }
            $0.watchExit = { _, _ in NSObject() }
        }
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let held = try #require(f.selected)
        f.manager.newSession(agent: .opencode, cwd: f.dir.path)
        let quiet = try #require(f.selected)
        for id in [held, quiet] { f.manager.launchReady(id) }
        f.manager.handleHook(HookWire.Message(surface: held, event: HookEvent(agent: .claude, event: "UserPromptSubmit", message: nil, tool: nil)))
        f.manager.handleHook(HookWire.Message(surface: held, event: HookEvent(agent: .claude, event: "Stop")))
        #expect(f.manager.backgroundHolds[held] != nil && f.manager.live[held]?.status.activity == .working)
        f.manager.live[quiet]?.status.phase = Phase(.working)  // from progress reports, no hooks
        server.alive = [held, quiet]
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        #expect(f.manager.workspace.sessions[held]?.lastActivity == .done)
        #expect(f.manager.workspace.sessions[quiet]?.lastActivity == nil)
    }

    /// Quitting asks only about busy agents it would stop: the server keeps its own running.
    @Test func quitAsksOnlyAboutSessionsItStops() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let kept = try #require(f.selected)
        f.manager.live[kept]?.status.phase = Phase(.working)
        #expect(f.manager.workspace.sessions[kept]?.serverHosted == true && f.manager.busyStoppedByQuit == 0)
        f.manager.setKeepSessionsRunning(false)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let local = try #require(f.selected)
        f.manager.live[local]?.status.phase = Phase(.needsInput)
        #expect(f.manager.workspace.sessions[local]?.serverHosted != true && f.manager.busyStoppedByQuit == 1)
    }

    /// Off with sessions still in the server: the user keeps them (they outlive quitting) or ends them,
    /// and they continue in the app.
    @Test(.ownsGlobals) func turningOffAsksAboutRunningSessions() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        var asked: [String] = []
        Presenter.alert = { alert, _, done in asked.append(alert.messageText); done(answer) }
        f.manager.setKeepSessionsRunning(true)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shell = try #require(f.selected)
        let w = SettingsWindowController(manager: f.manager)
        w.keepRunningSwitch.state = .off
        w.keepRunningChanged(w.keepRunningSwitch)
        #expect(asked == ["1 session runs in the background"] && !server.closed(shell))
        f.manager.prepareForTermination()
        #expect(!server.closed(shell))

        f.makeManager()
        server.alive = [shell]
        f.manager.start()
        #expect(f.terminal(shell)?.launch.command?.contains("corral-server") == true)
        let w2 = SettingsWindowController(manager: f.manager)
        f.manager.setKeepSessionsRunning(true)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let agent = try #require(f.selected)
        let order = f.manager.workspace.openSessionsInOrder
        answer = .alertSecondButtonReturn
        w2.keepRunningSwitch.state = .off
        w2.keepRunningChanged(w2.keepRunningSwitch)
        // Every one continues in the app, in its place: never closed (see BenchRunner.serverSessionsSurvive).
        #expect(f.manager.workspace.openSessionsInOrder == order && [shell, agent].allSatisfy { f.manager.live[$0] != nil })
        #expect(f.manager.workspace.sessions[agent]?.closedAt == nil && f.terminal(agent)?.launch.command?.contains("--resume") == true)
        #expect(server.closed(shell))
        #expect(f.terminal(shell)?.launch.command?.contains("corral-server") != true)
        #expect(f.manager.workspace.sessions[shell]?.serverHosted == nil && f.manager.serverSessionsLive.isEmpty)
    }

    /// On with sessions open in the app: they move to the server with a restart, offered right away.
    @Test(.ownsGlobals) func turningOnOffersARestart() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        var asked: [String] = []
        Presenter.alert = { alert, _, done in asked.append(alert.messageText); done(answer) }
        let w = SettingsWindowController(manager: f.manager)
        var restarts = 0
        w.restartApp = { restarts += 1 }
        w.keepRunningSwitch.state = .on
        w.keepRunningChanged(w.keepRunningSwitch)
        #expect(asked.isEmpty)  // nothing open: new sessions go there anyway
        f.manager.setKeepSessionsRunning(false)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        w.keepRunningSwitch.state = .on  // the window follows the setting back to off
        w.keepRunningChanged(w.keepRunningSwitch)
        #expect(asked == ["Restart Corral?"] && restarts == 0)
        f.manager.setKeepSessionsRunning(false)
        answer = .alertFirstButtonReturn
        w.keepRunningSwitch.state = .on
        w.keepRunningChanged(w.keepRunningSwitch)
        #expect(restarts == 1 && f.manager.workspace.settings.keepSessionsRunning)
    }

    /// Settings shows the server and restarts it (asking first while it has sessions).
    @Test(.ownsGlobals) func settingsShowAndRestartTheServer() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        var asked: [String] = []
        Presenter.alert = { alert, _, done in asked.append(alert.messageText); done(.alertFirstButtonReturn) }
        let w = SettingsWindowController(manager: f.manager)
        server.down = true
        w.refreshServer()
        #expect(w.serverRow?.caption.hasPrefix("Not running") == true && !w.restartServerButton.isEnabled)
        server.down = false
        server.alive = [UUID(), UUID()]
        w.refreshServer()
        #expect(w.serverRow?.caption.hasPrefix("Running: 2 sessions, 3 MB") == true && w.restartServerButton.isEnabled)
        w.restartServer(nil)
        #expect(asked == ["Restart the background server?"])
        #expect(server.requests.contains { $0["t"] as? String == "quit" })
    }

    /// Quit with background sessions: Cancel stays, Keep Running leaves them (and with "Don't ask again" stops
    /// asking), End Sessions quits the server too.
    @Test func quitKeepsOrEndsBackgroundSessions() {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        let env = f.env
        let d = AppDelegate(makeTerminals: { f.factory }, environment: { env })
        var answer = NSApplication.ModalResponse.alertThirdButtonReturn
        var dontAsk = false
        var asked = 0
        d.runAlert = { alert in
            asked += 1
            alert.suppressionButton?.state = dontAsk ? .on : .off
            return answer
        }
        _ = NSApplication.shared
        d.launch(showWindow: false)
        defer { d.manager.prepareForTermination() }
        d.manager.newSession(agent: .shell, cwd: f.dir.path)
        server.alive = Set(d.manager.serverSessionsLive)
        let quits = { server.requests.filter { $0["t"] as? String == "quit" }.count }
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateCancel && quits() == 0)
        answer = .alertFirstButtonReturn
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow && quits() == 0)
        #expect(d.manager.workspace.settings.askOnQuit)
        dontAsk = true
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow && quits() == 0)
        #expect(!d.manager.workspace.settings.askOnQuit)
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow && asked == 3)
        d.manager.setAskOnQuit(true)
        answer = .alertSecondButtonReturn
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow && quits() == 1 && asked == 4)
        // Ending isn't remembered.
        #expect(d.manager.workspace.settings.askOnQuit)
    }

    /// An update restarts everything: Update or Later, no keep-running choice, and its server quits too.
    @Test func updatingRestartsTheBackgroundSessions() {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        let updater = FakeUpdater()
        let env = f.env
        let d = AppDelegate(makeTerminals: { f.factory }, environment: { env }, updater: updater)
        var asked: [String] = []
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        d.runAlert = { asked.append($0.messageText); return answer }
        d.launch(showWindow: false)
        defer { d.manager.prepareForTermination() }
        d.manager.newSession(agent: .shell, cwd: f.dir.path)
        server.alive = Set(d.manager.serverSessionsLive)
        updater.installing = true
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        #expect(asked == ["Update Corral now?"] && !server.requests.contains { $0["t"] as? String == "quit" })
        answer = .alertFirstButtonReturn
        #expect(d.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        #expect(server.requests.contains { $0["t"] as? String == "quit" })
    }

    @Test func aSessionThatEndedInTheServerCloses() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.closeRequested(try #require(f.terminal(id)), processAlive: false)
        #expect(f.manager.live[id] == nil && f.manager.workspace.sessions[id] == nil)
    }

    /// Sessions the server runs without an open record (a close that never got through) end at launch.
    @Test func launchEndsOrphanedServerSessions() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let kept = try #require(f.selected)
        let stray = UUID()
        server.alive = [kept, stray]
        f.relaunch()
        #expect(server.closed(stray) && !server.closed(kept))
        #expect(f.terminal(kept)?.launch.command?.contains("--spawn") == false)
    }

    /// A server that won't start holds up one session; later tries run in the background, one at a time.
    /// Changing the setting tries again at once.
    @Test func aServerThatWontStartHoldsUpOneSession() throws {
        let server = FakeServer()
        server.startable = false
        var later: [() -> Void] = []
        let f = fixture(server) { $0.serverAsync = { work, done in later.append { done(work()) } } }
        defer { f.cleanup() }
        later = []
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        #expect(server.starts == 1 && later.count == 1 && !f.manager.usesServer)
        later.removeFirst()()
        #expect(server.starts == 2 && !f.manager.usesServer)
        f.manager.setKeepSessionsRunning(false)
        f.manager.setKeepSessionsRunning(true)
        server.startable = true
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let hosted = try #require(f.selected)
        #expect(server.starts == 3 && f.manager.workspace.sessions[hosted]?.serverHosted == true)
    }

    /// It starts after all (the Mac was busy): found when Corral comes to the front, or after the next session.
    @Test(arguments: [true, false]) func aServerThatStartsLateIsFound(activated: Bool) throws {
        let server = FakeServer()
        server.startable = false
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        #expect(!f.manager.usesServer)
        server.startable = true
        if activated {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        } else {
            f.manager.newSession(agent: .shell, cwd: f.dir.path)
            #expect(f.manager.workspace.sessions[try #require(f.selected)]?.serverHosted == nil)
        }
        #expect(f.manager.usesServer)
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        #expect(f.manager.workspace.sessions[try #require(f.selected)]?.serverHosted == true)
    }

    /// Corral restarts: a session the server still runs gets a pane that only attaches (no resume, no
    /// launch cover); one that ended there resumes as before, in the server again.
    @Test func aRelaunchAttachesToWhatStillRuns() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let alive = try #require(f.selected)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let gone = try #require(f.selected)
        for id in [alive, gone] { f.manager.launchReady(id) }
        f.transcripts(try #require(f.manager.workspace.sessions[gone]?.agentSessionId))
        server.alive = [alive]
        f.relaunch()
        let attach = try #require(f.terminal(alive)?.launch.command)
        #expect(attach == "/Apps/Corral.app/Contents/MacOS/corral-server attach --socket /tmp/support/server.sock --session \(alive.uuidString)")
        #expect(f.manager.launchKind(alive) == nil)
        let resumed = try #require(f.terminal(gone)?.launch.command)
        #expect(resumed.contains("--spawn --") && resumed.contains("--resume"))
        #expect(f.manager.launchKind(gone) == .resuming)
    }

    /// A server that won't start: the session runs in the app, as with the setting off.
    @Test func noServerMeansAnAppSession() throws {
        let server = FakeServer()
        server.startable = false
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        #expect(f.terminal(id)?.launch.command?.contains("corral-server") == false)
        #expect(f.manager.workspace.sessions[id]?.serverHosted == nil)
    }

    @Test func settingsToggleIt() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        f.manager.setKeepSessionsRunning(false)
        let w = SettingsWindowController(manager: f.manager)
        #expect(w.keepRunningSwitch.state == .off && w.keepRunningSwitch.isEnabled)
        w.keepRunningSwitch.state = .on
        w.keepRunningChanged(w.keepRunningSwitch)
        #expect(f.manager.workspace.settings.keepSessionsRunning)
        f.manager.setKeepSessionsRunning(false)
        #expect(w.keepRunningSwitch.state == .off)
    }

    /// Another login shell can't start sessions in the server: the switch is off limits and says why, unless it is on.
    @Test func otherShellsCantTurnItOn() throws {
        let f = fixture(FakeServer()) { $0.loginShell = "/bin/bash" }
        defer { f.cleanup() }
        f.manager.setKeepSessionsRunning(false)
        let w = SettingsWindowController(manager: f.manager)
        _ = w.window
        w.refreshDiagnostics()
        #expect(!w.keepRunningSwitch.isEnabled && w.keepRunningRow?.caption == "This needs zsh as your login shell.")
        f.manager.setKeepSessionsRunning(true)
        w.refreshDiagnostics()
        #expect(w.keepRunningSwitch.isEnabled, "on from before the shell changed: can still be turned off")
    }

    /// Reopened from Undo Close it still knows which server it runs in, also one started after Corral: its pane
    /// ending there closes it, as for any session, instead of resuming its agent.
    @Test func aReopenedHeldSessionClosesWhenItEnds() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        server.down = true
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        #expect(server.instance != f.manager.launchInstance)
        f.manager.launchReady(id)
        f.transcripts(try #require(f.manager.workspace.sessions[id]?.agentSessionId))
        server.alive = [id]
        f.manager.close(id, undoable: true)
        #expect(f.manager.isHeld(id))
        f.manager.reopen(id)
        #expect(f.manager.live[id]?.run.serverInstance == server.instance && !f.manager.isHeld(id))
        server.alive = []
        f.manager.closeRequested(try #require(f.terminal(id)), processAlive: false)
        #expect(f.manager.live[id] == nil && f.manager.workspace.sessions[id]?.closedAt != nil)
    }

    /// Undo Close: a closed agent session stays in the server (interrupted if working) for the set minutes;
    /// reopening it attaches, the time running out or a quit closes it there.
    @Test func undoCloseAttachesToAHeldSession() throws {
        let server = FakeServer()
        let f = fixture(server)
        defer { f.cleanup() }
        #expect(AppSettings().undoCloseMinutes == 5)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        f.manager.launchReady(id)
        f.transcripts(try #require(f.manager.workspace.sessions[id]?.agentSessionId))
        server.alive = [id]
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "UserPromptSubmit", message: nil, tool: nil)), to: id)
        let pane = try #require(f.terminal(id))
        f.manager.close(id, undoable: true)
        #expect(server.requests.contains { $0["t"] as? String == "interrupt" && $0["session"] as? String == id.uuidString })
        #expect(!server.closed(id) && f.manager.heldCloses[id] != nil)
        #expect(f.manager.reopenLastClosed(within: 600))
        let attached = try #require(f.terminal(id))
        #expect(attached !== pane && attached.launch.command?.contains("--spawn") == false && !server.closed(id))
        #expect(f.manager.heldCloses.isEmpty && f.manager.heldCloseTimer == nil)

        // Time up: closed there.
        f.manager.close(id, undoable: true)
        f.manager.endHeldCloses(now: Date().addingTimeInterval(299))
        #expect(!server.closed(id))
        f.manager.endHeldCloses(now: Date().addingTimeInterval(301))
        #expect(server.closed(id) && f.manager.heldCloses.isEmpty)

        // Gone from the server meanwhile: reopening resumes.
        f.manager.reopen(id)
        server.requests = []
        server.alive = []
        f.manager.close(id, undoable: true)
        f.manager.reopen(id)
        #expect(f.terminal(id)?.launch.command?.contains("--resume") == true)

        // A quit ends what is held; Off closes at once.
        server.alive = [id]
        f.manager.close(id, undoable: true)
        f.manager.endHeldClosesForQuit()
        #expect(server.closed(id) && f.manager.heldCloses.isEmpty)
        f.manager.reopen(id)
        server.requests = []
        f.manager.setUndoCloseMinutes(0)
        f.manager.close(id, undoable: true)
        #expect(server.closed(id) && f.manager.heldCloses.isEmpty)
    }
}
