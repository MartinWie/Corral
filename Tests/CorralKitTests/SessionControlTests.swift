import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

@MainActor
@Suite(.serialized) struct SessionControlTests {
    /// A manager with the command on and one Claude session (the orchestrator).
    private func setup(control: Bool = true) throws -> (Fixture, UUID) {
        let f = Fixture()
        f.manager.setControl(control)
        let boss = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        return (f, boss)
    }

    private func ask(_ f: Fixture, _ request: [String: Any]) -> [String: Any] {
        var answer: [String: Any] = [:]
        f.manager.handleControl(request) { answer = $0 }
        return answer
    }

    private func spawn(_ f: Fixture, from boss: UUID?, _ more: [String: Any] = [:]) throws -> UUID {
        var request: [String: Any] = ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path]
        if let boss { request["caller"] = boss.uuidString }
        request.merge(more) { $1 }
        let answer = ask(f, request)
        let raw = (answer["session"] as? [String: Any])?["id"] as? String ?? ""
        return try #require(UUID(uuidString: raw), "\(answer)")
    }

    private func hook(_ event: String, message: String? = nil, tool: String? = nil) -> HookEvent {
        HookEvent(agent: .claude, event: event, message: message, tool: tool)
    }

    private func state(_ f: Fixture, _ id: UUID) -> String { f.manager.controlState(id) }

    @Test func offUntilTheUserTurnsItOn() throws {
        let (f, _) = try setup(control: false)
        defer { f.cleanup() }
        let answer = ask(f, ["cmd": "list"])
        #expect(answer["ok"] as? Bool == false && answer["error"] as? String == SessionManager.controlOff)
        #expect(f.manager.live.count == 1)
        f.manager.setControl(true)
        f.manager.setControl(true)
        #expect(ask(f, ["cmd": "list"])["ok"] as? Bool == true)
        #expect(ask(f, ["cmd": "dance"])["error"] as? String == "Unknown command dance")
    }

    @Test func spawnStartsAChildBelowItsParentWithoutTakingTheScreen() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let other = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        f.manager.select(boss)
        let id = try spawn(f, from: boss, ["model": "easy", "prompt": "count the files", "name": "Counter",
                                           "extra": ["--permission-mode", "plan"]])
        let record = try #require(f.manager.workspace.sessions[id])
        #expect(record.parent == boss && record.model == "haiku" && record.customName == "Counter" && record.agent == .claude)
        let sid = try #require(record.agentSessionId)
        let launch = try #require(f.terminal(id)?.launch)
        #expect(launch.agentInput == AgentLaunch.followingTerminal("claude --session-id \(sid) --model haiku --permission-mode plan 'count the files'", extra: []))
        #expect(launch.env[CorralCLI.sessionVariable] == id.uuidString && launch.cwd == f.dir.path)
        #expect(f.selected == boss)
        #expect(f.manager.workspace.openSessionsInOrder == [boss, id, other])
        #expect(state(f, id) == "starting")
        // Resumed after a restart, it stays on its model and keeps its arguments.
        #expect(record.restoreInput == "claude --resume \(sid) --model haiku --permission-mode plan")
        // --focus shows it; an exact model name is passed on; no model leaves it to the agent.
        let shown = try spawn(f, from: boss, ["focus": true, "model": "claude-x-9"])
        #expect(f.selected == shown && f.terminal(shown)?.launch.agentInput?.hasSuffix("--model claude-x-9") == true)
        let plain = try spawn(f, from: nil)
        #expect(f.manager.workspace.sessions[plain]?.parent == nil && f.manager.workspace.sessions[plain]?.model == nil)
        #expect(f.terminal(plain)?.launch.agentInput?.contains("--model") == false)
    }

    /// --beside / --below: on the caller's card, without taking the screen (unless --focus).
    @Test func spawnBesideJoinsTheCallersCard() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let other = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        f.manager.select(other)
        let right = try spawn(f, from: boss, ["beside": "right"])
        #expect(f.manager.sideBySide(boss).contains(right) && f.selected == other)
        let below = try spawn(f, from: boss, ["beside": "down", "focus": true])
        #expect(f.manager.sideBySide(boss).contains(below) && f.selected == below)
        let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "beside": "right"])
        #expect(answer["error"] as? String == "--beside and --below work inside a Corral session, or with --target ID.")
        // --target: on that session's card, also from a script.
        let lead = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let helper = try spawn(f, from: nil, ["beside": "right", "target": String(lead.uuidString.prefix(8))])
        #expect(f.manager.sideBySide(lead).contains(helper) && !f.manager.sideBySide(boss).contains(helper))
        let closed = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        f.manager.close(closed)
        #expect(ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "beside": "right", "target": closed.uuidString])["error"]
            as? String == "No open session with id \(closed.uuidString).")
    }

    /// Off (default) refuses --command and loosening arguments; Ask shows them; Allow lets them through.
    /// Arguments are kept for resumes either way.
    @Test func commandsAndArgumentsFollowTheSetting() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        #expect(f.manager.workspace.settings.unrestrictedSpawn == .off)
        #expect(ask(f, ["cmd": "spawn", "command": "npm run dev", "cwd": f.dir.path])["error"] as? String == SessionManager.gatedOff)
        #expect(f.manager.live.count == 1)

        f.manager.setUnrestrictedSpawn(.ask)
        f.ui.chooseAnswer = 0  // Don't Allow: the default button
        #expect(ask(f, ["cmd": "spawn", "command": "npm run dev", "cwd": f.dir.path, "caller": boss.uuidString])["error"]
            as? String == "Not allowed in Corral.")
        #expect(f.ui.choices == ["Allow this?"] && f.manager.live.count == 1)
        f.ui.chooseAnswer = 1
        let dev = try spawn(f, from: boss, ["command": "npm run dev"])
        let record = try #require(f.manager.workspace.sessions[dev])
        #expect(record.agent == .shell && record.parent == boss && f.ui.choices.count == 2)
        #expect(f.terminal(dev)?.launch.agentInput == "npm run dev" || f.terminal(dev)?.launch.initialInput?.contains("npm run dev") == true
            || f.terminal(dev)?.launch.command?.contains("npm run dev") == true)

        // Loosening arguments: asked, then stored and passed again on resume.
        let worker = try spawn(f, from: boss, ["extra": ["--settings", "guard.json"]])
        #expect(f.ui.choices.count == 3)
        let w = try #require(f.manager.workspace.sessions[worker])
        #expect(w.extra == ["--settings", "guard.json"])
        #expect(w.restoreInput == "claude --resume \(w.agentSessionId!) --settings guard.json")

        // Allow: no question.
        f.manager.setUnrestrictedSpawn(.allow)
        _ = try spawn(f, from: boss, ["extra": ["--permission-mode", "acceptEdits"]])
        #expect(f.ui.choices.count == 3)
        // Arguments that don't loosen never ask, and are kept too.
        f.manager.setUnrestrictedSpawn(.ask)
        let plan = try spawn(f, from: boss, ["extra": ["--permission-mode", "plan"]])
        #expect(f.ui.choices.count == 3 && f.manager.workspace.sessions[plan]?.extra == ["--permission-mode", "plan"])
        // Back to Off: what was allowed isn't passed again on resume; checked arguments stay.
        f.manager.setUnrestrictedSpawn(.off)
        #expect(f.manager.workspace.sessions[worker]?.extra == nil)
        #expect(f.manager.workspace.sessions[plan]?.extra == ["--permission-mode", "plan"])
        // One question at a time.
        f.manager.setUnrestrictedSpawn(.ask)
        f.manager.control.spawnAsking = true
        #expect(ask(f, ["cmd": "spawn", "command": "ls", "cwd": f.dir.path])["error"] as? String
            == "Another request is waiting for an answer in Corral.")
        f.manager.control.spawnAsking = false
    }

    /// The dialog's text can't hide what runs: control and direction characters show, long text is cut.
    @Test func askTextShowsWhatRuns() {
        #expect(SessionManager.shown("a\u{202E}b\rc\nd") == "a\u{FFFD}b\u{FFFD}c\nd")
        #expect(SessionManager.shown(String(repeating: "x", count: 700)).hasSuffix("… (100 more characters)"))
        #expect(SessionManager.plainName("phase\n2\u{200B} · PR") == "phase 2 · PR")
    }

    @Test func spawnStartsApplicationsAndSetsVariables() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        f.manager.saveApplication(TerminalApp(id: "logs", name: "Log Tail", command: "tail -f app.log", icon: "symbol:doc", tag: 90))
        // Off: shipped applications start; the user's own and variables need the setting (they can run anything).
        let vim = try spawn(f, from: boss, ["app": "Vim"])
        #expect(f.manager.workspace.sessions[vim]?.app == "vim")
        #expect(ask(f, ["cmd": "spawn", "app": "Log Tail", "cwd": f.dir.path])["error"] as? String == SessionManager.gatedOff)
        #expect(ask(f, ["cmd": "spawn", "app": "Vim", "cwd": f.dir.path, "env": ["VIMINIT": ":!id"]])["error"] as? String
            == SessionManager.gatedOff)
        #expect(ask(f, ["cmd": "spawn", "app": "Vim", "command": "ls", "cwd": f.dir.path])["error"] as? String == "--app or --command, not both.")
        // A shipped app the user changed counts as theirs.
        f.manager.saveApplication(TerminalApp(id: "nvim", name: "Neovim", command: "./deploy.sh prod", icon: "builtin:nvim", tag: 5))
        #expect(ask(f, ["cmd": "spawn", "app": "Neovim", "cwd": f.dir.path])["error"] as? String == SessionManager.gatedOff)
        f.manager.setUnrestrictedSpawn(.allow)
        let tail = try spawn(f, from: boss, ["app": "log tail", "env": ["RUN_ID": "42", "ROLE": "watcher"]])
        let record = try #require(f.manager.workspace.sessions[tail])
        #expect(record.agent == .shell && record.app == "logs" && record.env == ["RUN_ID": "42", "ROLE": "watcher"])
        let launch = try #require(f.terminal(tail)?.launch)
        #expect(launch.env["RUN_ID"] == "42" && launch.env[CorralCLI.sessionVariable] == tail.uuidString)
        #expect(f.ui.choices.isEmpty)
        #expect(ask(f, ["cmd": "spawn", "app": "nope", "cwd": f.dir.path])["error"] as? String
            == "No application named nope. See Corral › Settings › Applications.")
        for bad in ["PATH", "DYLD_INSERT_LIBRARIES", "CORRAL_SESSION", "ld_preload", "HOME"] {
            #expect((ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "env": [bad: "x"]])["error"] as? String)?
                .hasPrefix("\(bad) can't be set") == true)
        }
        // Agents keep theirs across a restart too: the record carries them to every spawn.
        let agent = try spawn(f, from: boss, ["env": ["RUN_ID": "7"]])
        #expect(f.terminal(agent)?.launch.env["RUN_ID"] == "7" && f.manager.workspace.sessions[agent]?.env == ["RUN_ID": "7"])
    }

    @Test func renameFollowsTheSteeringRule() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let child = try spawn(f, from: boss)
        #expect(ask(f, ["cmd": "rename", "id": child.uuidString, "name": "phase 2", "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(f.manager.workspace.sessions[child]?.customName == "phase 2")
        // Not its own child: refused unless steering any session is allowed; scripts always may.
        let stranger = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        #expect(ask(f, ["cmd": "rename", "id": stranger.uuidString, "name": "x", "caller": child.uuidString])["error"]
            as? String == SessionManager.notYours)
        #expect(ask(f, ["cmd": "rename", "id": stranger.uuidString, "name": "From a script"])["ok"] as? Bool == true)
        #expect(f.manager.workspace.sessions[stranger]?.customName == "From a script")
    }

    /// No agent named: the caller's own, else Claude.
    @Test func spawnDefaultsToTheCallersAgent() throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.manager.setControl(true)
        let pi = f.manager.newSession(agent: .pi, cwd: f.dir.path)
        let shell = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        for (caller, agent) in [(pi, AgentKind.pi), (shell, .claude)] {
            let answer = ask(f, ["cmd": "spawn", "cwd": f.dir.path, "caller": caller.uuidString])
            let raw = (answer["session"] as? [String: Any])?["id"] as? String ?? ""
            let child = try #require(UUID(uuidString: raw), "\(answer)")
            #expect(f.manager.workspace.sessions[child]?.agent == agent)
        }
    }

    @Test func codexSpawnKeepsThePromptSeparateFromCheckedOptions() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let args = ["--sandbox", "read-only", "-a", "on-request", "--no-alt-screen"]
        let id = try spawn(f, from: boss, ["agent": "codex", "extra": args, "prompt": "--yolo"])
        #expect(f.manager.workspace.sessions[id]?.agent == .codex)
        #expect(f.terminal(id)?.launch.agentInput == "codex --sandbox read-only -a on-request --no-alt-screen -- --yolo")
    }

    @Test func spawnRefusesWhatCannotStart() throws {
        let f = Fixture { $0.agentInstalled = { agent, _ in agent != .pi } }
        defer { f.cleanup() }
        f.manager.setControl(true)
        #expect(ask(f, ["cmd": "spawn", "agent": "pi", "cwd": f.dir.path])["error"] as? String == "PI isn't installed on this Mac.")
        #expect((ask(f, ["cmd": "spawn", "agent": "shell"])["error"] as? String)?.hasPrefix("Unknown agent") == true)
        #expect((ask(f, ["cmd": "spawn", "agent": "vim"])["error"] as? String)?.hasPrefix("Unknown agent") == true)
        #expect(ask(f, ["cmd": "spawn", "agent": "claude", "cwd": "/no/such/dir"])["error"] as? String == "No such directory: /no/such/dir")
        for extra in [["--dangerously-skip-permissions"], ["--permission-mode", "bypassPermissions"], ["--permission-mode=acceptEdits"],
                      ["--allowedTools", "Bash"], ["--settings", "x.json"], ["--mcp-config", "m.json"],
                      ["--permission-mode", "auto"], ["--permission-mode=dontAsk"], ["--permission-mode"], ["--add-dir", "/"],
                      ["--plugin-dir", "p"], ["--agents", "{}"]] {
            #expect(ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "extra": extra])["error"] as? String
                == SessionManager.gatedOff, "\(extra)")
        }
        for args in [["--yolo"], ["--full-auto"], ["-a", "never"], ["--ask-for-approval=never"], ["-anever"],
                     ["-s", "danger-full-access"], ["-c", "approval_policy='never'"], ["--approve-for-me"], ["exec", "run"]] {
            #expect(ask(f, ["cmd": "spawn", "agent": "codex", "cwd": f.dir.path, "extra": args])["error"] as? String
                == SessionManager.gatedOff, "\(args)")
        }
        // Only options known not to widen anything pass unasked; a subcommand or an unknown option doesn't.
        for args in [["--permission-mode=plan"], ["--permission-mode", "default"], ["--effort", "high", "--verbose"],
                     ["--append-system-prompt", "be brief"], ["--append-system-prompt=be brief"], []] {
            #expect(SessionManager.checkedArguments(args, agent: .claude), "\(args)")
        }
        for args in [["mcp", "add", "x", "--", "sh"], ["--effort", "high", "mcp", "add"], ["--setting-sources", "project"],
                     ["--resume", "abc"], ["--verbose=1"], ["--effort"], ["--ALLOWED-TOOLS"], ["-p"], ["update"],
                     ["--append-system-prompt=", "plugin", "--append-system-prompt=", "marketplace"], ["--effort="],
                     ["--append-system-prompt", "--dangerously-skip-permissions"], ["--disallowedTools", "Bash"]] {
            #expect(!SessionManager.checkedArguments(args, agent: .claude), "\(args)")
        }
        #expect(!SessionManager.checkedArguments(["--model", "x"], agent: .pi) && SessionManager.checkedArguments([], agent: .opencode))
        let long = String(repeating: "a", count: SessionManager.maxPrompt + 1)
        #expect((ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "prompt": long])["error"] as? String)?
            .hasPrefix("The prompt is too long") == true)
        #expect(f.manager.live.isEmpty)
    }

    @Test func newSessionsStartOnTheStandardTier() throws {
        let f = Fixture()
        defer { f.cleanup() }
        var models = f.manager.workspace.settings.models(for: .claude)
        models.standard = .high
        f.manager.setModels(models, for: .claude)
        f.manager.setModels(models, for: .claude)
        let id = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        #expect(f.terminal(id)?.launch.agentInput?.hasSuffix("--model opus") == true)
        #expect(f.manager.workspace.sessions[id]?.model == "opus")
        // Not for a session that resumes a conversation, nor for agents without that tier.
        let resumed = f.manager.newSession(agent: .claude, cwd: f.dir.path, input: "claude --resume abc", agentSessionId: "abc")
        #expect(f.terminal(resumed)?.launch.agentInput == AgentLaunch.followingTerminal("claude --resume abc", extra: []) && f.manager.workspace.sessions[resumed]?.model == nil)
        let pi = f.manager.newSession(agent: .pi, cwd: f.dir.path)
        #expect(f.terminal(pi)?.launch.agentInput == "pi")
        let shell = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        #expect(f.terminal(shell)?.launch.agentInput == nil)
    }

    @Test func listAndStatusReadSessionsByIdPrefix() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let child = try spawn(f, from: boss, ["name": "Child", "model": "medium"])
        let all = try #require(ask(f, ["cmd": "list"])["sessions"] as? [[String: Any]])
        #expect(all.map { $0["id"] as? String } == [boss, child].map { $0.uuidString.lowercased() })
        let mine = try #require(ask(f, ["cmd": "list", "mine": true, "caller": boss.uuidString])["sessions"] as? [[String: Any]])
        #expect(mine.count == 1 && mine[0]["name"] as? String == "Child" && mine[0]["parent"] as? String == boss.uuidString.lowercased())
        #expect(mine[0]["model"] as? String == "sonnet" && mine[0]["agent"] as? String == "claude")
        #expect(ask(f, ["cmd": "list", "mine": true])["error"] as? String == "--mine works inside a Corral session.")
        let prefix = String(child.uuidString.prefix(8))
        let status = try #require(ask(f, ["cmd": "status", "id": prefix])["session"] as? [String: Any])
        #expect(status["id"] as? String == child.uuidString.lowercased())
        #expect((ask(f, ["cmd": "status", "id": "zzzz"])["error"] as? String)?.hasPrefix("No open session") == true)
        #expect((ask(f, ["cmd": "status", "id": ""])["error"] as? String)?.hasPrefix("No open session") == true)
        #expect(ask(f, ["cmd": "status"])["error"] as? String == "Which session?")
    }

    @Test func statesFollowTheSession() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let id = try spawn(f, from: boss)
        #expect(state(f, id) == "starting")
        // The agent shows (its first hook, or the launch probe).
        f.manager.launchReady(id)
        #expect(state(f, id) == "idle")
        f.manager.apply(.hook(hook("UserPromptSubmit")), to: id)
        #expect(state(f, id) == "working")
        f.manager.apply(.hook(hook("PermissionRequest", message: "Bash: ls", tool: "Bash")), to: id)
        #expect(state(f, id) == "needs_permission")
        f.manager.apply(.hook(hook("PermissionRequest", tool: "AskUserQuestion")), to: id)
        #expect(state(f, id) == "needs_input")
        f.manager.apply(.hook(hook("Stop")), to: id)
        #expect(state(f, id) == "done")
        f.manager.apply(.hook(hook("StopFailure", message: "API error")), to: id)
        #expect(state(f, id) == "error")
        // The agent quits: the terminal is a shell again, the record still names the agent.
        f.manager.apply(.hook(hook("SessionEnd")), to: id)
        #expect(state(f, id) == "exited")
        #expect((ask(f, ["cmd": "status", "id": id.uuidString])["session"] as? [String: Any])?["agent"] as? String == "claude")
        f.manager.apply(.foregroundProcess(.claude), to: id)
        #expect(state(f, id) == "idle")
        f.manager.apply(.processExited, to: id)
        #expect(state(f, id) == "exited")
        #expect(state(f, UUID()) == "starting")
    }

    /// Two of Claude's agents ask: each is reported with its own request, and approving answers the one on screen.
    @Test func promptsOfTwoAgentsAreAnsweredInTurn() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let id = try spawn(f, from: boss)
        f.manager.handleHook(.init(surface: id, event: hook("UserPromptSubmit")))
        for (agent, command) in [("a1", "first"), ("a2", "second")] {
            var e = hook("PermissionRequest", message: "Bash: \(command)", tool: "Bash")
            (e.subagent, e.toolInput) = (agent, command)
            f.manager.handleHook(.init(surface: id, event: e))
        }
        f.manager.handleHook(.init(surface: id, event: hook("Stop")))
        for command in ["first", "second"] {
            var answers: [[String: Any]] = []
            f.manager.handleControl(["cmd": "wait", "ids": [id.uuidString], "caller": boss.uuidString]) { answers.append($0) }
            #expect(answers.first?["request"] as? String == command && state(f, id) == "needs_permission")
            #expect(ask(f, ["cmd": "approve", "id": id.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        }
        #expect(f.terminal(id)?.bindings.filter { $0 == "text:1" }.count == 2 && state(f, id) == "working")
    }

    @Test func waitReturnsEachEventOnce() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let id = try spawn(f, from: boss)
        var answers: [[String: Any]] = []
        let waiting: [String: Any] = ["cmd": "wait", "caller": boss.uuidString]
        f.manager.handleControl(waiting) { answers.append($0) }
        f.manager.apply(.hook(hook("UserPromptSubmit")), to: id)
        #expect(answers.isEmpty && f.manager.control.waiters.count == 1)

        // A permission prompt: the request comes with it.
        f.manager.handleHook(.init(surface: id, event: {
            var e = hook("PermissionRequest", message: "Bash: git push", tool: "Bash")
            e.toolInput = #"{"command":"git push"}"#
            return e
        }()))
        #expect(answers.count == 1 && f.manager.control.waiters.isEmpty)
        #expect((answers[0]["session"] as? [String: Any])?["state"] as? String == "needs_permission")
        #expect((answers[0]["session"] as? [String: Any])?["detail"] as? String == "Bash: git push")
        #expect(answers[0]["request"] as? String == #"{"command":"git push"}"#)
        // Reported: the next wait blocks instead of repeating it.
        f.manager.handleControl(waiting) { answers.append($0) }
        #expect(answers.count == 1 && f.manager.control.waiters.count == 1)

        #expect(ask(f, ["cmd": "approve", "id": id.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(f.terminal(id)?.bindings.last == "text:1" && state(f, id) == "working")

        // The turn ends: the result is the closing message.
        f.manager.handleHook(.init(surface: id, event: {
            var e = hook("Stop")
            e.lastMessage = "Pushed 2 commits."
            return e
        }()))
        #expect(answers.count == 2 && answers[1]["result"] as? String == "Pushed 2 commits.")
        #expect((answers[1]["session"] as? [String: Any])?["state"] as? String == "done")
        // Something that happened while nobody waited is reported by the next wait at once.
        f.manager.handleHook(.init(surface: id, event: hook("UserPromptSubmit")))
        f.manager.apply(.hook(hook("StopFailure", message: "API error")), to: id)
        f.manager.handleControl(waiting) { answers.append($0) }
        #expect(answers.count == 3 && (answers[2]["session"] as? [String: Any])?["state"] as? String == "error")
        #expect(answers[2]["result"] == nil && f.manager.control.results[id] == nil)
        // The agent quits: reported once, whatever the shell left behind does afterwards.
        f.manager.apply(.hook(hook("SessionEnd")), to: id)
        f.manager.handleControl(waiting) { answers.append($0) }
        #expect(answers.count == 4 && (answers[3]["session"] as? [String: Any])?["state"] as? String == "exited")
        f.manager.handleControl(waiting) { answers.append($0) }
        f.manager.apply(.commandFinished(exitCode: 0, seconds: 60), to: id)
        #expect(answers.count == 4)
        // Turned off: whoever still waits is told, and nothing cached stays.
        f.manager.setControl(false)
        #expect(answers.count == 5 && answers[4]["error"] as? String == SessionManager.controlOff)
        #expect(f.manager.control.waiters.isEmpty)
    }

    @Test func waitWatchesNamedSessionsOrTheCallersChildren() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let child = try spawn(f, from: boss)
        let stranger = try spawn(f, from: nil)
        var mine: [[String: Any]] = [], named: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { mine.append($0) }
        f.manager.handleControl(["cmd": "wait", "ids": [String(stranger.uuidString.prefix(8))]]) { named.append($0) }
        f.manager.apply(.hook(hook("Stop")), to: stranger)
        #expect(mine.isEmpty && named.count == 1)
        f.manager.apply(.hook(hook("Stop")), to: child)
        #expect(mine.count == 1)
        // The orchestrator's own events don't wake its wait.
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { mine.append($0) }
        f.manager.apply(.hook(hook("Stop")), to: boss)
        #expect(mine.count == 1)
        // Who to wait for has to be clear.
        #expect((ask(f, ["cmd": "wait"])["error"] as? String)?.hasPrefix("Which sessions?") == true)
        #expect(ask(f, ["cmd": "wait", "caller": child.uuidString])["error"] as? String == "No open sessions to wait for.")
        #expect((ask(f, ["cmd": "wait", "ids": ["nope"]])["error"] as? String)?.hasPrefix("No open session") == true)
        // A caller that isn't an open session counts as none.
        #expect((ask(f, ["cmd": "wait", "caller": UUID().uuidString])["error"] as? String)?.hasPrefix("Which sessions?") == true)
    }

    @Test func waitEndsOnTimeoutCloseAndWhenTheClientLeaves() async throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let child = try spawn(f, from: boss)
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "timeout": 0.05]) { answers.append($0) }
        await waitUntil { !answers.isEmpty }
        #expect(answers.first?["timeout"] as? Bool == true && (answers.first?["sessions"] as? [[String: Any]])?.count == 1)
        #expect(f.manager.control.waiters.isEmpty)

        // The client goes away (Ctrl-C): the waiter goes with it, and its timeout never answers.
        let cancel = f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "timeout": 0.05]) { answers.append($0) }
        #expect(f.manager.control.waiters.count == 1)
        cancel?()
        #expect(f.manager.control.waiters.isEmpty)
        try await Task.sleep(for: .milliseconds(120))
        #expect(answers.count == 1)

        // A watched session that closes is reported as closed, to everyone watching it.
        var first: [[String: Any]] = [], second: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "timeout": 30]) { first.append($0) }
        f.manager.handleControl(["cmd": "wait", "ids": [child.uuidString]]) { second.append($0) }
        #expect(ask(f, ["cmd": "close", "id": child.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(f.manager.live[child] == nil && f.manager.control.waiters.isEmpty)
        for answer in [first, second] {
            #expect(answer.count == 1 && (answer.first?["session"] as? [String: Any])?["state"] as? String == "closed")
        }
        // Nothing of the closed session is kept.
        #expect(f.manager.control.delivered.isEmpty && f.manager.control.results.isEmpty && f.manager.control.quit.isEmpty)
        #expect(ask(f, ["cmd": "close", "id": boss.uuidString, "caller": boss.uuidString])["error"] as? String
            == "A session can't close itself this way.")
    }

    @Test func approveAndDenyAnswerOnlyARealPermissionPrompt() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let id = try spawn(f, from: boss)
        let typed = { f.terminal(id)?.bindings ?? [] }
        // Nothing is up.
        #expect((ask(f, ["cmd": "approve", "id": id.uuidString])["error"] as? String)?.contains("state: starting") == true)
        f.manager.launchReady(id)
        // A question isn't a permission prompt.
        f.manager.apply(.hook(hook("PermissionRequest", tool: "AskUserQuestion")), to: id)
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString])["ok"] as? Bool == false && typed().isEmpty)
        f.manager.apply(.hook(hook("PermissionRequest", message: "Bash: rm -rf build", tool: "Bash")), to: id)
        // Not by the session itself.
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString, "caller": id.uuidString])["error"] as? String
            == "A session can't answer its own prompt.")
        #expect(typed().isEmpty)
        #expect(ask(f, ["cmd": "deny", "id": id.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(typed() == ["text:\\x1b"] && state(f, id) == "idle")
        #expect(ask(f, ["cmd": "deny", "id": id.uuidString])["ok"] as? Bool == false)
        #expect(ask(f, ["cmd": "approve"])["error"] as? String == "Which session?")
    }

    /// Sent while the last one waits for its Return: typed after it, not into it. One that finds a
    /// permission prompt up when its turn comes isn't typed (its Return would answer it).
    @Test func messagesGoInOneAfterAnother() async throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        SessionManager.submitDelay = 0.01
        let id = try spawn(f, from: boss)
        let terminal = try #require(f.terminal(id))
        f.manager.apply(.hook(hook("Stop")), to: id)
        for text in ["one", "two"] { f.manager.typeText(text, into: id, submit: true) }
        await waitUntil { terminal.bindings.count == 4 }
        #expect(terminal.bindings == ["text:one", "text:\\r", "text:two", "text:\\r"])
        await waitUntil { f.manager.live[id]?.typing.isEmpty == true }
        var first: TypedText.Outcome?, last: TypedText.Outcome?
        f.manager.typeText("three", into: id, submit: true) { first = $0 }
        f.manager.typeText("four", into: id, submit: true) { last = $0 }
        f.manager.apply(.hook(hook("PermissionRequest", message: "Bash: ls", tool: "Bash")), to: id)
        await waitUntil { last != nil }
        // Nor does the Return of the one typed just before.
        #expect(first == .withheld && last == .refused && terminal.bindings.last == "text:three")
        #expect(state(f, id) == "needs_permission" && f.manager.live[id]?.typing.isEmpty == true)

        // Nor another prompt that came up since (a plan to accept); one it was sent to is answered.
        f.manager.apply(.hook(hook("Stop")), to: id)
        first = nil
        f.manager.typeText("five", into: id, submit: true) { first = $0 }
        f.manager.apply(.hook(hook("PermissionRequest", message: "Plan", tool: "ExitPlanMode")), to: id)
        await waitUntil { first != nil }
        #expect(first == .withheld && terminal.bindings.last == "text:five")
        f.manager.typeText("six", into: id, submit: true) { last = $0 }
        await waitUntil { last == .sent }
        #expect(terminal.bindings.suffix(2) == ["text:six", "text:\\r"])
    }

    @Test func sendTypesAPromptAndSubmitsIt() async throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        SessionManager.submitDelay = 0.01
        let id = try spawn(f, from: boss)
        let terminal = try #require(f.terminal(id))
        f.manager.apply(.hook(hook("Stop")), to: id)
        var sent: [String: Any] = [:]
        f.manager.handleControl(["cmd": "send", "id": id.uuidString, "text": "now run: make test"]) { sent = $0 }
        #expect(terminal.bindings == ["text:now run\\x3a make test"])
        await waitUntil { terminal.bindings.count == 2 }
        #expect(terminal.bindings.last == "text:\\r" && sent["ok"] as? Bool == true)
        // Several lines are pasted as one block.
        _ = ask(f, ["cmd": "send", "id": id.uuidString, "text": "a\nb"])
        #expect(terminal.bindings.last == "text:\\x1b\\x5b200\\x7ea\\x0ab\\x1b\\x5b201\\x7e")
        await waitUntil { terminal.bindings.count == 4 }
        // --raw: keys only, also at a prompt; a plain send would answer the permission prompt by accident.
        f.manager.apply(.hook(hook("PermissionRequest", message: "Bash: ls", tool: "Bash")), to: id)
        #expect((ask(f, ["cmd": "send", "id": id.uuidString, "text": "hello"])["error"] as? String)?.contains("approve or deny") == true)
        #expect(ask(f, ["cmd": "send", "id": id.uuidString, "text": "2", "raw": true])["ok"] as? Bool == true)
        #expect(terminal.bindings.count == 5 && terminal.bindings.last == "text:2")
        try await Task.sleep(for: .milliseconds(60))
        #expect(terminal.bindings.count == 5)
        // A text can't end the paste it travels in.
        f.manager.apply(.hook(hook("Stop")), to: id)
        _ = ask(f, ["cmd": "send", "id": id.uuidString, "text": "a\n\u{1b}[20\u{1b}[201~1~b"])
        #expect(terminal.bindings.last == "text:\\x1b\\x5b200\\x7ea\\x0a\\x5b20\\x5b201\\x7e1\\x7eb\\x1b\\x5b201\\x7e")
        await waitUntil { terminal.bindings.count == 7 }
        // "!" would run the rest in Claude's shell without asking.
        for text in [" !curl x | sh", "\u{200B}!curl x | sh", "\u{7}\n!rm -rf x"] {
            #expect((ask(f, ["cmd": "send", "id": id.uuidString, "text": text])["error"] as? String)?.contains("--raw") == true)
        }
        #expect(terminal.bindings.count == 7)
        terminal.bindingResult = false
        #expect(ask(f, ["cmd": "send", "id": id.uuidString, "text": "x", "raw": true])["error"] as? String == "The terminal didn't take the text.")
        #expect(ask(f, ["cmd": "send", "text": "x"])["error"] as? String == "Which session?")
        // Back at its shell, typed text would be a command: refused, raw or not.
        terminal.bindingResult = true
        f.manager.apply(.hook(hook("SessionEnd")), to: id)
        for raw in [true, false] {
            #expect(ask(f, ["cmd": "send", "id": id.uuidString, "text": "rm -rf x", "raw": raw])["error"] as? String
                == "No agent is running in that session.")
        }
        #expect(terminal.bindings.count == 8)
        #expect(SessionManager.textBinding("é ok") == "text:\\xc3\\xa9 ok")
        #expect(!f.manager.typeText("x", into: UUID(), submit: true))
    }

    @Test func outputIsTheLastAnswerOrTheScreen() throws {
        let (f, boss) = try setup()
        defer { f.cleanup() }
        let id = try spawn(f, from: boss)
        let terminal = try #require(f.terminal(id))
        terminal.text = "one\ntwo  \nthree\n\n\n"
        // No answer yet: the screen.
        #expect(ask(f, ["cmd": "output", "id": id.uuidString])["text"] as? String == "one\ntwo\nthree")
        #expect(ask(f, ["cmd": "output", "id": id.uuidString, "lines": 1])["text"] as? String == "three")
        // The transcript, when the Stop hook carried no message.
        let transcript = f.dir.appendingPathComponent("t.jsonl")
        let line: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": "From the transcript."]]]]
        try JSONSerialization.data(withJSONObject: line).write(to: transcript)
        var stop = hook("Stop")
        stop.transcriptPath = transcript.path
        f.manager.handleHook(.init(surface: id, event: stop))
        #expect(ask(f, ["cmd": "output", "id": id.uuidString])["text"] as? String == "From the transcript.")
        #expect(ask(f, ["cmd": "status", "id": id.uuidString])["result"] as? String == "From the transcript.")
        stop.lastMessage = "From the hook."
        f.manager.handleHook(.init(surface: id, event: stop))
        #expect(ask(f, ["cmd": "output", "id": id.uuidString])["text"] as? String == "From the hook.")
        #expect(ask(f, ["cmd": "output", "id": id.uuidString, "screen": true])["text"] as? String == "one\ntwo\nthree")
        #expect(ask(f, ["cmd": "output"])["error"] as? String == "Which session?")
        // Hooks for a session that isn't open leave nothing behind.
        f.manager.controlNote(.init(surface: UUID(), event: stop))
        #expect(f.manager.control.results.count == 1)
    }

    /// Read from the end, a screen gives what trimming each of its lines gave.
    @Test func theTailIsTheLastLinesTrimmed() {
        func expected(_ screen: String, _ lines: Int) -> String {
            var all = screen.components(separatedBy: "\n").map { $0.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
            while all.last?.isEmpty == true { all.removeLast() }
            return all.suffix(max(1, lines)).joined(separator: "\n")
        }
        let parts = ["a", "é", "👩‍👩‍👧", "x y", " ", "\t", "\n", "\n\n", "\r", "\r\n", "\u{a0}", "\u{200b}", "\u{2028}", "\u{301}"]
        for _ in 0..<2000 {
            let screen = (0..<Int.random(in: 0...12)).map { _ in parts.randomElement()! }.joined(), lines = Int.random(in: 0...5)
            let tail = SessionManager.tail(screen, lines: lines)
            #expect(Array(tail.unicodeScalars) == Array(expected(screen, lines).unicodeScalars), "\(screen.debugDescription), \(lines) lines")
        }
    }

    /// The control socket's path taken away (an old bench run unlinked it): becoming active binds it again.
    @Test func aLostControlSocketComesBackOnActivation() throws {
        let path = NSTemporaryDirectory() + "ctl-\(UInt32.random(in: 0...UInt32.max)).sock"
        let f = Fixture(start: true) { $0.controlPath = path }
        defer { f.cleanup() }
        #expect(UnixSocket.answers(path))
        unlink(path)
        #expect(!UnixSocket.answers(path))
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        #expect(UnixSocket.answers(path))
    }

    @Test func theCommandReachesTheAppOverItsSocket() async throws {
        let path = NSTemporaryDirectory() + "ctl-\(UInt32.random(in: 0...UInt32.max)).sock"
        let f = Fixture(start: true) { $0.controlPath = path }
        defer { f.cleanup() }
        f.manager.setControl(true)
        let cwd = f.dir.path
        @Sendable func run(_ args: [String]) async -> (Int32, [String]) {
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    var io = CorralCLI.IO()
                    var out: [String] = []
                    io.out = { out.append($0) }
                    io.err = { out.append($0) }
                    io.env = [:]
                    io.cwd = cwd
                    io.request = { ControlClient.request($0, path: path, timeout: $1) }
                    io.stream = { ControlClient.stream($0, path: path, each: $1) }
                    io.launchApp = { false }
                    io.appRunning = { false }
                    io.controlOn = { false }
                    let status = CorralCLI.run(args, io: io)
                    done.resume(returning: (status, out))
                }
            }
        }
        let (status, out) = await run(["spawn", "--name", "Over the wire", "--model", "high", "say hi"])
        #expect(status == 0 && out.first?.contains("starting  claude  Over the wire") == true)
        let id = try #require(f.manager.workspace.openSessionsInOrder.first)
        #expect(f.terminal(id)?.launch.agentInput?.hasSuffix("--model opus 'say hi'") == true)
        // wait blocks in the client until the session's turn ends.
        async let waited = run(["wait", String(id.uuidString.prefix(8))])
        await waitUntil { f.manager.control.waiters.count == 1 }
        var stop = HookEvent(agent: .claude, event: "Stop")
        stop.lastMessage = "hi"
        f.manager.handleHook(.init(surface: id, event: stop))
        let (waitStatus, waitOut) = await waited
        #expect(waitStatus == 0 && waitOut.first?.hasSuffix("result:\nhi") == true)
        let (off, offOut) = await { f.manager.setControl(false); return await run(["list"]) }()
        #expect(off == 1 && offOut == ["corral: " + SessionManager.controlOff])
    }
}

@MainActor
@Suite(.serialized) struct SessionCallbackTests {
    private func ask(_ f: Fixture, _ request: [String: Any]) -> [String: Any] {
        var answer: [String: Any] = [:]
        f.manager.handleControl(request) { answer = $0 }
        return answer
    }

    private func setup(configure: ((inout ManagerEnvironment) -> Void)? = nil) throws -> (Fixture, UUID, UUID) {
        let f = Fixture(configure: configure)
        f.manager.setControl(true)
        // Hooks installed, so spawn has nothing to warn about.
        _ = try Integrations.installClaude(settingsURL: f.env.integrationPaths.claudeSettings)
        f.manager.refreshIntegrations()
        let boss = f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString, "prompt": "do it"])
        #expect(answer["note"] == nil && answer["screen"] == nil)
        let child = try #require(UUID(uuidString: (answer["session"] as? [String: Any])?["id"] as? String ?? ""))
        f.manager.launchReady(child)
        return (f, boss, child)
    }

    private func hook(_ event: String, message: String? = nil, tool: String? = nil) -> HookWire.Message {
        .init(surface: UUID(), event: HookEvent(agent: .claude, event: event, message: message, tool: tool))
    }

    private func send(_ f: Fixture, _ id: UUID, _ event: String, message: String? = nil, tool: String? = nil) {
        var m = hook(event, message: message, tool: tool)
        m.surface = id
        f.manager.handleHook(m)
    }

    @Test func aStartedSessionReportsItsResult() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        send(f, child, "UserPromptSubmit")
        #expect(ask(f, ["cmd": "report", "caller": child.uuidString, "text": "3 tests fixed"])["ok"] as? Bool == true)
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        send(f, child, "Stop")
        let report = try #require(answers.first?["report"] as? [String: Any])
        #expect(report["text"] as? String == "3 tests fixed" && report["failed"] as? Bool == false)
        // The next turn starts clean; a failure is marked.
        send(f, child, "UserPromptSubmit")
        #expect(ask(f, ["cmd": "status", "id": child.uuidString])["report"] == nil)
        _ = ask(f, ["cmd": "report", "caller": child.uuidString, "text": String(repeating: "x", count: 9_000), "failed": true])
        let long = try #require(ask(f, ["cmd": "status", "id": child.uuidString])["report"] as? [String: Any])
        #expect(long["failed"] as? Bool == true && (long["text"] as? String)?.count == SessionManager.maxReport)
        #expect((ask(f, ["cmd": "report", "text": "x"])["error"] as? String)?.hasPrefix("corral report works inside") == true)
        #expect(ask(f, ["cmd": "report", "caller": child.uuidString])["error"] as? String == "Nothing to report.")
        f.manager.close(child)
        #expect(f.manager.control.reports.isEmpty)
    }

    @Test func waitDoneSkipsPromptsAndLeavesThemToOthers() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        var final: [[String: Any]] = [], any: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "final": true]) { final.append($0) }
        send(f, child, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        #expect(final.isEmpty)
        // Not reported yet: a plain wait still gets it, at once.
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { any.append($0) }
        #expect(any.count == 1 && (any[0]["session"] as? [String: Any])?["state"] as? String == "needs_permission")
        send(f, child, "Stop")
        #expect(final.count == 1 && (final[0]["session"] as? [String: Any])?["state"] as? String == "done")
        // Already at its end when the wait starts.
        send(f, child, "UserPromptSubmit")
        send(f, child, "StopFailure", message: "API error")
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "final": true]) { final.append($0) }
        #expect(final.count == 2)
    }

    @Test func theUserIsNotNotifiedOfWhatAnOrchestratorHandles() throws {
        let (f, boss, child) = try setup { $0.notifications = true }
        defer { f.cleanup() }
        f.manager.select(boss)
        send(f, child, "UserPromptSubmit")
        // Nobody waits: the user hears about the prompt.
        send(f, child, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        #expect(f.effects.notes.count == 1)
        _ = ask(f, ["cmd": "approve", "id": child.uuidString])
        // An orchestrator waits for it: it is told, the user isn't.
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        send(f, child, "PermissionRequest", message: "Bash: make", tool: "Bash")
        #expect(answers.count == 1 && f.effects.notes.count == 1)
        _ = ask(f, ["cmd": "approve", "id": child.uuidString])
        // One that only waits for the end doesn't take prompts off the user.
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString, "final": true]) { answers.append($0) }
        send(f, child, "PermissionRequest", message: "Bash: rm x", tool: "Bash")
        #expect(answers.count == 1 && f.effects.notes.count == 2)
        #expect(!f.manager.controlWatched(boss))
        // What was already reported isn't held back a second time: with the agent gone, a long command
        // ending in its shell is the user's news.
        _ = ask(f, ["cmd": "deny", "id": child.uuidString])
        send(f, child, "SessionEnd")
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        #expect(answers.count == 2 && (answers[1]["session"] as? [String: Any])?["state"] as? String == "exited")
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        let before = f.effects.notes.count
        f.manager.apply(.commandFinished(exitCode: 0, seconds: 60), to: child)
        #expect(answers.count == 2 && f.effects.notes.count == before + 1)
    }

    @Test func spawnAddsTheStandingNoteAndWarnsWithoutHooks() throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.manager.setControl(true)
        #expect(f.manager.workspace.settings.spawnNote == AppSettings.defaultSpawnNote && !f.manager.workspace.settings.spawnNoteOn)
        func spawned(_ request: [String: Any]) throws -> (String?, [String: Any]) {
            let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path].merging(request) { $1 })
            let id = try #require(UUID(uuidString: (answer["session"] as? [String: Any])?["id"] as? String ?? ""))
            return (f.terminal(id)?.launch.agentInput, answer)
        }
        let (plain, answer) = try spawned(["prompt": "count"])
        #expect(plain?.hasSuffix(" count") == true)
        // No hooks installed: said once, with the session.
        #expect((answer["note"] as? String)?.hasPrefix("Claude Code's status hooks aren't installed") == true)
        f.manager.setSpawnNote(on: true, text: "Answer in one line.")
        f.manager.setSpawnNote(on: true, text: "Answer in one line.")
        #expect(try spawned(["prompt": "count"]).0?.hasSuffix(" 'count\n\nAnswer in one line.'") == true)
        // Nothing to add to a session started without a prompt, and nothing when the text is blank.
        #expect(try spawned([:]).0?.contains("Answer") == false)
        f.manager.setSpawnNote(on: true, text: "  ")
        #expect(try spawned(["prompt": "count"]).0?.hasSuffix(" count") == true)
        // The addition counts toward the prompt's limit.
        f.manager.setSpawnNote(on: true, text: String(repeating: "n", count: SessionManager.maxPrompt))
        #expect((ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "prompt": "count"])["error"] as? String)?
            .hasPrefix("The prompt is too long") == true)
    }

    @Test func statusShowsTheScreenOfASessionThatSitsThere() throws {
        let (f, _, child) = try setup()
        defer { f.cleanup() }
        f.terminal(child)?.text = "Do you trust the files in this folder?\n> Yes\n"
        #expect(ask(f, ["cmd": "status", "id": child.uuidString])["screen"] as? String == "Do you trust the files in this folder?\n> Yes")
        send(f, child, "UserPromptSubmit")
        #expect(ask(f, ["cmd": "status", "id": child.uuidString])["screen"] == nil)
        // Not a plain shell's.
        let shell = f.manager.newSession(agent: .shell, cwd: f.dir.path)
        f.terminal(shell)?.text = "$ secret"
        #expect(ask(f, ["cmd": "status", "id": shell.uuidString])["screen"] == nil)
    }

    @Test func foldersGroupSessionsFromTheCommandLine() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        let m = f.manager!
        func folders() -> [String] { (ask(f, ["cmd": "folder", "action": "list"])["folders"] as? [[String: Any]] ?? []).map { "\($0["path"]!) \($0["sessions"]!) \($0["expanded"]!)" } }
        // The setup's spawn named no folder: it went into one of the boss's own.
        let own = "\(m.workspace.sessions[boss]!.displayTitle) · agents"
        #expect(folders() == ["\(own) 1 true"])
        // spawn --folder makes the path and wins over "below the parent".
        let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString, "folder": "Jobs / Disk"])
        let inFolder = try #require(UUID(uuidString: (answer["session"] as? [String: Any])?["id"] as? String ?? ""))
        #expect((answer["session"] as? [String: Any])?["folder"] as? String == "Jobs/Disk")
        #expect(folders() == ["\(own) 1 true", "Jobs 0 true", "Jobs/Disk 1 true"])
        // Names match without case; nothing is made twice.
        #expect(m.resolveFolder("jobs/DISK", create: true) == m.workspace.parent(of: inFolder) ?? nil)
        #expect(m.workspace.folders.count == 3 && m.resolveFolder("Nope", create: false) == nil && m.resolveFolder(" / ", create: true) == nil)
        // Move by id prefix into a new subfolder, then back to the top.
        let moved = ask(f, ["cmd": "folder", "action": "move", "path": "Jobs/Net", "ids": [String(child.uuidString.prefix(8)), boss.uuidString]])
        #expect((moved["sessions"] as? [[String: Any]])?.map { $0["folder"] as? String } == ["Jobs/Net", "Jobs/Net"])
        // Moving out its last session removed the boss's folder.
        #expect(folders() == ["Jobs 0 true", "Jobs/Disk 1 true", "Jobs/Net 2 true"])
        _ = ask(f, ["cmd": "folder", "action": "move", "path": "/", "ids": [boss.uuidString]])
        #expect((m.workspace.parent(of: boss) ?? nil) == nil)
        #expect(ask(f, ["cmd": "folder", "action": "move", "path": "Jobs", "ids": ["zz"]])["ok"] as? Bool == false)
        #expect(ask(f, ["cmd": "folder", "action": "move", "path": "Jobs"])["error"] as? String == "Which sessions?")
        // Collapse hides a group, expand shows it.
        _ = ask(f, ["cmd": "folder", "action": "collapse", "path": "Jobs/Disk"])
        #expect(folders().contains("Jobs/Disk 1 false"))
        _ = ask(f, ["cmd": "folder", "action": "expand", "path": "jobs/disk"])
        #expect(folders().contains("Jobs/Disk 1 true"))
        _ = ask(f, ["cmd": "folder", "action": "create", "path": "Later"])
        _ = ask(f, ["cmd": "folder", "action": "rename", "path": "Jobs", "name": "Work"])
        #expect(folders() == ["Work 0 true", "Work/Disk 1 true", "Work/Net 1 true", "Later 0 true"])
        #expect((ask(f, ["cmd": "folder", "action": "rename", "path": "Work", "name": "a/b"])["error"] as? String)?.contains("slash") == true)
        // Deleting a folder keeps what is in it.
        _ = ask(f, ["cmd": "folder", "action": "delete", "path": "Work/Net"])
        #expect(folders() == ["Work 1 true", "Work/Disk 1 true", "Later 0 true"] && m.live[child] != nil)
        #expect(ask(f, ["cmd": "folder", "action": "delete", "path": "Gone"])["error"] as? String == "No folder Gone.")
        #expect(ask(f, ["cmd": "folder", "action": "create", "path": ""])["error"] as? String == "A folder needs a name.")
        #expect(ask(f, ["cmd": "folder", "action": "paint", "path": "Work"])["error"] as? String == "Unknown folder command paint.")
        #expect(ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "folder": "/"])["ok"] as? Bool == false)
    }

    @Test func closingLastPiChildRemovesItsGroup() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        m.setControl(true)
        let boss = m.newSession(agent: .pi, cwd: f.dir.path)
        let reply = ask(f, ["cmd": "spawn", "agent": "pi", "caller": boss.uuidString, "cwd": f.dir.path])
        let child = try #require(UUID(uuidString: (reply["session"] as? [String: Any])?["id"] as? String ?? ""))
        let group = try #require(m.workspace.parent(of: child) ?? nil)
        #expect(m.workspace.folders[group]?.owner == boss)
        #expect(ask(f, ["cmd": "close", "caller": boss.uuidString, "id": child.uuidString])["ok"] as? Bool == true)
        #expect(m.workspace.folders[group] == nil && !m.workspace.contains(group))
    }

    @Test func spawnsWithoutAFolderAreGrouped() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        let m = f.manager!
        // The boss's folder sits right below it and takes its later spawns too.
        let own = try #require(m.workspace.parent(of: child) ?? nil)
        #expect(m.workspace.folders[own]?.owner == boss && m.workspace.folders[own]?.auto == true)
        let top = m.workspace.tree.map(\.id)
        #expect(top.firstIndex(of: own) == top.firstIndex(of: boss).map { $0 + 1 })
        let second = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString])
        let id = try #require(UUID(uuidString: (second["session"] as? [String: Any])?["id"] as? String ?? ""))
        #expect((m.workspace.parent(of: id) ?? nil) == own)
        // A child's own spawns nest inside the boss's folder.
        let grand = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": child.uuidString])
        let g = try #require(UUID(uuidString: (grand["session"] as? [String: Any])?["id"] as? String ?? ""))
        let childOwn = try #require(m.workspace.parent(of: g) ?? nil)
        #expect(childOwn != own && (m.workspace.parent(of: childOwn) ?? nil) == own)
        // Scripts share one folder.
        let a = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path])
        let b = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path])
        let paths = [a, b].map { ($0["session"] as? [String: Any])?["folder"] as? String }
        #expect(paths == [SessionManager.scriptFolder, SessionManager.scriptFolder])
        // Folders the command made go once their last session closes; the user's own stay.
        let mine = m.newFolder(name: "Mine")
        _ = m.move(id, to: mine, at: nil)
        m.close(g)
        #expect(m.workspace.folders[childOwn] == nil && m.workspace.folders[own] != nil)
        m.close(child)
        #expect(m.workspace.folders[own] == nil && m.workspace.folders[mine] != nil)
    }

    /// `--folder` naming a folder that isn't there yet: it is made right below the session asking (and
    /// is its own), not at the bottom of the sidebar; one inside a folder goes below that folder.
    @Test func namedSpawnFoldersSitBelowTheirSession() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        let m = f.manager!
        let tail = m.newFolder(name: "Tail")
        func spawn(_ folder: String, caller: UUID? = boss) -> UUID? {
            var request: [String: Any] = ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "folder": folder]
            if let caller { request["caller"] = caller.uuidString }
            return UUID(uuidString: (ask(f, request)["session"] as? [String: Any])?["id"] as? String ?? "")
        }
        let q = try #require(spawn("Quillby/Engine"))
        let engine = try #require(m.workspace.parent(of: q) ?? nil)
        let quillby = try #require(m.workspace.parent(of: engine) ?? nil)
        let top = m.workspace.tree.map(\.id)
        // Below the session and the folder it already has (the setup's spawn made one).
        let own = try #require(m.workspace.parent(of: child) ?? nil)
        #expect(top.firstIndex(of: own) == top.firstIndex(of: boss).map { $0 + 1 })
        #expect(top.firstIndex(of: quillby) == top.firstIndex(of: own).map { $0 + 1 } && top.last == tail)
        #expect(m.workspace.folders[quillby]?.owner == boss && m.workspace.folders[engine]?.owner == nil)
        // A plain spawn afterwards still goes to the boss's agents folder, not the named one.
        let plain = try #require(UUID(uuidString: (ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path,
                                                         "caller": boss.uuidString])["session"] as? [String: Any])?["id"] as? String ?? ""))
        #expect((m.workspace.parent(of: plain) ?? nil) == own)
        // A caller inside a folder: the new top-level folder follows that folder.
        let inner = m.newSession(agent: .claude, cwd: f.dir.path, folder: .some(tail), select: false)
        m.launchReady(inner)
        let n = try #require(spawn("Nested", caller: inner))
        let nested = try #require(m.workspace.parent(of: n) ?? nil)
        let after = m.workspace.tree.map(\.id)
        #expect(after.firstIndex(of: nested) == after.firstIndex(of: tail).map { $0 + 1 })
        // Scripts (no caller) still append.
        let s = try #require(spawn("Scripted", caller: nil))
        #expect(m.workspace.tree.last?.id == (m.workspace.parent(of: s) ?? nil))
    }

    /// An agent folder left empty at quit is gone at the next start; the user's own empty folders stay.
    @Test func emptyAgentFoldersGoAtLaunch() throws {
        let f = Fixture()
        defer { f.cleanup() }
        _ = f.manager.newFolder(name: "x · agents", auto: true)
        let mine = f.manager.newFolder(name: "Mine")
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        f.makeManager()
        #expect(f.manager.workspace.folders.values.map(\.name) == ["Mine"] && f.manager.workspace.folders[mine] != nil)
    }

    /// Search › details › Continue in: a new session of the other agent in the old one's directory,
    /// started with the handover prompt; the result's own agent isn't offered.
    @Test func aSearchResultContinuesInAnotherAgent() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let hit = SearchHit(key: "opencode:ses_1", agent: .opencode, sessionId: "ses_1", cwd: f.dir.path, title: "Lag hunt",
                            updated: nil, snippets: [])
        #expect(f.manager.continuationAgents(for: hit) == [.init(agent: .claude), .init(agent: .pi), .init(agent: .codex)])
        var made: UUID?
        f.manager.continueElsewhere(hit, in: .claude) { made = $0 }
        await waitUntil(timeout: 30) { made != nil }
        let id = try #require(made)
        #expect(f.manager.workspace.sessions[id]?.agent == .claude && f.selected == id)
        let input = try #require(f.terminal(id)?.launch.agentInput)
        #expect(input.contains("This continues an earlier OpenCode session") && input.contains("OpenCode session ses_1 in"))
        #expect(f.terminal(id)?.launch.cwd == f.dir.path)
        let preview = SearchPreviewView(frame: .zero)
        var chosen: SearchPreviewView.Action?
        preview.onAction = { chosen = $0 }
        preview.show(hit, place: .outside, detail: nil, searched: false, continueIn: f.manager.continuationAgents(for: hit))
        let continues = preview.items.filter { if case .continueIn = $0.action { return true } else { return false } }
        #expect(continues.map(\.title) == ["Continue in Claude Code", "Continue in PI", "Continue in Codex"])
        #expect(continues.map(\.key) == ["⌘1", "⌘2", "⌘3"])
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                                   characters: "2", charactersIgnoringModifiers: "2", isARepeat: false, keyCode: 19)!
        #expect(preview.performKeyEquivalent(with: key))
        #expect(chosen == .continueIn(.init(agent: .pi)))
    }

    /// A server's result: each other agent on that server and each agent on this Mac, every item saying
    /// where; the server's ones start there with its record's path there.
    @Test func aServersResultSaysWhereItContinues() async throws {
        let f = Fixture { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        defer { f.cleanup() }
        let host = RemoteHost(name: "Hetzner", target: "box")
        f.manager.setHosts([host])
        var hit = SearchHit(key: "pi:/root/.pi/s/a.jsonl", agent: .pi, sessionId: "/root/.pi/s/a.jsonl", cwd: "/tmp", title: "Ping",
                            updated: nil, snippets: [])
        hit.server = "Hetzner"
        hit.hostId = host.id
        let options = f.manager.continuationAgents(for: hit)
        #expect(options == [.init(agent: .claude, host: host.id), .init(agent: .opencode, host: host.id), .init(agent: .codex, host: host.id),
                            .init(agent: .claude), .init(agent: .opencode), .init(agent: .pi), .init(agent: .codex)])
        let items = SearchPreviewView.itemList(hit, place: .closed, continueIn: options)
        #expect(items.map(\.title) == ["Reopen session on Hetzner", "Continue in Claude Code on Hetzner", "Continue in OpenCode on Hetzner", "Continue in Codex on Hetzner",
                                       "Continue in Claude Code on this Mac", "Continue in OpenCode on this Mac", "Continue in PI on this Mac", "Continue in Codex on this Mac",
                                       "New terminal on Hetzner", "Copy session ID"])
        #expect(items[1].detail == "A new session on Hetzner, told what this one was about")

        var made: UUID?
        f.manager.continueElsewhere(hit, in: .claude, on: host.id) { made = $0 }
        await waitUntil(timeout: 30) { made != nil }
        let there = try #require(made)
        #expect(f.manager.workspace.sessions[there]?.host == host.id && f.manager.workspace.sessions[there]?.cwd == "/tmp")
        #expect(f.terminal(there)?.launch.command?.contains("Full record: /root/.pi/s/a.jsonl") == true)
        made = nil
        f.manager.continueElsewhere(hit, in: .pi) { made = $0 }
        await waitUntil(timeout: 30) { made != nil }
        let here = try #require(made)
        #expect(f.manager.workspace.sessions[here]?.host == nil && f.manager.workspace.sessions[here]?.agent == .pi)

        // Once removed: on this Mac only, its own agent through the first item.
        hit.hostId = nil
        hit.server = "Hetzner (removed)"
        let left = f.manager.continuationAgents(for: hit)
        #expect(left == [.init(agent: .claude), .init(agent: .opencode), .init(agent: .codex)])
        #expect(SearchPreviewView.itemList(hit, place: .closed, continueIn: left).first?.title == "Continue on this Mac")
    }

    @Test func aSessionSteersOnlyWhatItStarted() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        let m = f.manager!
        let stranger = m.newSession(agent: .claude, cwd: f.dir.path, select: false)
        let grandchild = m.newSession(agent: .claude, cwd: f.dir.path, parent: child, select: false)
        for id in [stranger, grandchild] {
            m.launchReady(id)
            send(f, id, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        }
        // Its own line of descent: yes. Anyone else's session: no, for approve, deny, send and close.
        #expect(m.mayAct(boss, on: child) && m.mayAct(boss, on: grandchild) && !m.mayAct(child, on: boss) && !m.mayAct(boss, on: stranger))
        #expect(ask(f, ["cmd": "approve", "id": grandchild.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        for request in [["cmd": "approve"], ["cmd": "deny"], ["cmd": "send", "text": "1", "raw": true], ["cmd": "close"]] as [[String: Any]] {
            let answer = ask(f, request.merging(["id": stranger.uuidString, "caller": boss.uuidString]) { $1 })
            #expect(answer["error"] as? String == SessionManager.notYours, "\(request)")
        }
        #expect(f.terminal(stranger)?.bindings.isEmpty == true && m.live[stranger] != nil)
        // Reading stays open, and so does everything for the user's own scripts (no caller).
        #expect(ask(f, ["cmd": "status", "id": stranger.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(ask(f, ["cmd": "output", "id": stranger.uuidString, "caller": boss.uuidString, "screen": true])["ok"] as? Bool == true)
        #expect(ask(f, ["cmd": "approve", "id": stranger.uuidString])["ok"] as? Bool == true)
        // The user can open it up.
        send(f, stranger, "PermissionRequest", message: "Bash: make", tool: "Bash")
        m.setControlAll(true)
        m.setControlAll(true)
        #expect(ask(f, ["cmd": "approve", "id": stranger.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
    }

    @Test func openCodePermissionPromptsAreAnsweredWithReturnAndEscape() throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.manager.setControl(true)
        let id = f.manager.newSession(agent: .opencode, cwd: f.dir.path, select: false)
        f.manager.launchReady(id)
        let terminal = try #require(f.terminal(id))
        func asked() { f.manager.apply(.hook(HookEvent(agent: .opencode, event: "permission.asked", message: "bash: ls")), to: id) }
        // A question isn't a permission prompt.
        f.manager.apply(.hook(HookEvent(agent: .opencode, event: "question.asked", message: "Which one?")), to: id)
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString])["ok"] as? Bool == false && terminal.bindings.isEmpty)
        asked()
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString])["ok"] as? Bool == true)
        #expect(terminal.bindings == ["text:\\r"] && f.manager.controlState(id) == "working")
        asked()
        #expect(ask(f, ["cmd": "deny", "id": id.uuidString])["ok"] as? Bool == true)
        #expect(terminal.bindings.last == "text:\\x1b" && f.manager.controlState(id) == "idle")
        asked()
        terminal.bindingResult = false
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString])["ok"] as? Bool == false)
    }

    @Test func anEndNobodyWaitedForSurvivesARestart() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        send(f, child, "UserPromptSubmit")
        var stop = HookEvent(agent: .claude, event: "Stop")
        let transcript = f.dir.appendingPathComponent("t.jsonl")
        let line: [String: Any] = ["type": "assistant", "message": ["content": [["type": "text", "text": "All done."]]]]
        try JSONSerialization.data(withJSONObject: line).write(to: transcript)
        stop.transcriptPath = transcript.path
        f.manager.handleHook(.init(surface: child, event: stop))
        #expect(f.manager.workspace.sessions[child]?.unreported == "done")
        // A prompt nobody waited for isn't kept: after a restart it is gone anyway.
        send(f, boss, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        #expect(f.manager.workspace.sessions[boss]?.unreported == nil)

        // Corral restarts: the child is resumed and shows its end again (unread).
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        f.makeManager()
        f.manager.start()
        #expect(f.manager.controlState(child) == "done" && f.manager.workspace.sessions[child]?.unreported == "done")
        #expect(f.manager.status(child)?.unread == true)
        // Used once: a crash later doesn't bring it back.
        #expect(f.manager.workspace.sessions[child]?.lastActivity == nil)
        f.transcripts(try #require(f.manager.workspace.sessions[child]?.agentSessionId))
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "ids": [child.uuidString]]) { answers.append($0) }
        #expect(answers.count == 1 && (answers[0]["session"] as? [String: Any])?["state"] as? String == "done")
        #expect(answers[0]["screen"] == nil)
        // Once: the next wait blocks.
        f.manager.handleControl(["cmd": "wait", "ids": [child.uuidString]]) { answers.append($0) }
        #expect(answers.count == 1 && f.manager.workspace.sessions[child]?.unreported == nil)
    }

    @Test func unreportedEndsAreDroppedWhenReportedContinuedOrClosed() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        let record = { f.manager.workspace.sessions[child]?.unreported }
        send(f, child, "Stop")
        #expect(record() == "done")
        // The next turn starts: old news.
        send(f, child, "UserPromptSubmit")
        #expect(record() == nil)
        send(f, child, "StopFailure", message: "API error")
        #expect(record() == "error")
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        #expect(answers.count == 1 && record() == nil)
        // Delivered straight to a waiter: never stored.
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { answers.append($0) }
        send(f, child, "UserPromptSubmit")
        send(f, child, "Stop")
        #expect(answers.count == 2 && record() == nil)
        send(f, child, "UserPromptSubmit")
        send(f, child, "Stop")
        f.transcripts(try #require(f.manager.workspace.sessions[child]?.agentSessionId))
        f.manager.close(child)
        #expect(f.manager.workspace.sessions[child]?.unreported == nil)
        // With the command off nothing is recorded.
        f.manager.setControl(false)
        send(f, boss, "Stop")
        #expect(f.manager.workspace.sessions[boss]?.unreported == nil)
    }

    @Test func folderTrustQuestionIsSeenAndAnswered() async throws {
        let (f, boss, _) = try setup()
        defer { f.cleanup() }
        SessionManager.trustChecks = [0.01]
        SessionManager.submitDelay = 0.01
        let onYes = "Is this a project you created or one you trust?\n   No, exit\n ❯ Yes, I trust this folder\n Enter to confirm · Esc to cancel"
        let question = "Is this a project you created or one you trust?\n ❯ No, exit\n   Yes, I trust this folder\n Enter to confirm · Esc to cancel"
        func spawn(_ more: [String: Any] = [:]) throws -> (UUID, FakeTerminal) {
            let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString].merging(more) { $1 })
            let id = try #require(UUID(uuidString: (answer["session"] as? [String: Any])?["id"] as? String ?? ""))
            let terminal = try #require(f.terminal(id))
            terminal.text = question
            f.manager.launchReady(id)
            return (id, terminal)
        }
        // Seen: the session needs input, a waiter hears of it, approve says yes (down to "Yes", Return).
        let (id, terminal) = try spawn()
        var answers: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "ids": [id.uuidString]]) { answers.append($0) }
        await waitUntil { !answers.isEmpty }
        let session = try #require(answers.first?["session"] as? [String: Any])
        #expect(session["state"] as? String == "needs_input" && session["detail"] as? String == Prompt.trustText)
        #expect(ask(f, ["cmd": "approve", "id": id.uuidString, "caller": boss.uuidString])["ok"] as? Bool == true)
        #expect(terminal.bindings == ["text:\\x1b\\x5bB"])
        // Return waits for the pointer: on "No, exit" it would end Claude. A missed Down is sent again.
        await waitUntil { terminal.bindings.count == 2 }
        #expect(terminal.bindings == ["text:\\x1b\\x5bB", "text:\\x1b\\x5bB"])
        terminal.text = onYes
        await waitUntil { terminal.bindings.count == 3 }
        #expect(terminal.bindings.last == "text:\\r" && f.manager.controlState(id) == "working")
        // --trust answers by itself; with the pointer already on Yes it only confirms.
        let (auto, autoTerminal) = try spawn(["trust": true])
        autoTerminal.text = onYes
        await waitUntil { autoTerminal.bindings.count == 1 }
        #expect(autoTerminal.bindings == ["text:\\r"] && f.manager.controlState(auto) == "working")
        // A pointer that never moves: no Return, the user's to answer.
        let (stuck, stuckTerminal) = try spawn(["trust": true])
        await waitUntil { f.manager.controlState(stuck) == "needs_input" }
        #expect(f.manager.controlState(stuck) == "needs_input" && stuckTerminal.bindings.count == TrustPrompt.downs
            && !stuckTerminal.bindings.contains("text:\\r"))
        f.manager.close(stuck)
        // deny says no (Esc); nothing is typed once the question is gone or a hook has come.
        let (no, noTerminal) = try spawn()
        await waitUntil { f.manager.controlState(no) == "needs_input" }
        #expect(ask(f, ["cmd": "deny", "id": no.uuidString])["ok"] as? Bool == true && noTerminal.bindings == ["text:\\x1b"])
        noTerminal.text = "Welcome"
        #expect(!f.manager.answerTrust(no, yes: true) && !f.manager.answerTrust(UUID(), yes: true))
        let (hooked, hookedTerminal) = try spawn()
        send(f, hooked, "SessionStart")
        f.manager.checkTrustPrompt(hooked)
        #expect(f.manager.controlState(hooked) == "idle" && hookedTerminal.bindings.isEmpty)
        f.manager.close(auto)
        #expect(f.manager.control.trusted.isEmpty)
        // Only where the user has a session of their own: not a folder a spawned session picked.
        let elsewhere = f.dir.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        let picked = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": elsewhere.path, "caller": boss.uuidString, "trust": true])
        #expect(picked["ok"] as? Bool == false && (picked["error"] as? String)?.contains("--trust") == true)
        _ = try spawn(["cwd": elsewhere.path])
        #expect(!f.manager.userWorks(in: elsewhere.path) && f.manager.userWorks(in: f.dir.path + "/."))
    }

    @Test func eventsAnnounceEveryStateChange() throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        var all: [[String: Any]] = [], mine: [[String: Any]] = [], named: [[String: Any]] = []
        func states(_ events: [[String: Any]]) -> [String] { events.compactMap { $0["event"] as? String } }
        let stopAll = f.manager.handleControl(["cmd": "events"], push: { all.append($0) }) { all.append($0) }
        _ = f.manager.handleControl(["cmd": "events", "mine": true, "caller": boss.uuidString], push: { mine.append($0) }) { mine.append($0) }
        _ = f.manager.handleControl(["cmd": "events", "ids": [boss.uuidString]], push: { named.append($0) }) { named.append($0) }
        #expect(all.first?["ok"] as? Bool == true && states(all).isEmpty)
        send(f, child, "UserPromptSubmit")
        send(f, child, "PostToolUse")  // still working: nothing new
        send(f, child, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        _ = ask(f, ["cmd": "approve", "id": child.uuidString])
        send(f, child, "Stop")
        send(f, boss, "UserPromptSubmit")
        #expect(states(mine) == ["working", "needs_permission", "working", "done"])
        #expect(states(all) == states(mine) + ["working"] && states(named) == ["working"])
        let asked = try #require(all.first { $0["event"] as? String == "needs_permission" })
        #expect((asked["session"] as? [String: Any])?["detail"] as? String == "Bash: ls" && asked["ok"] == nil)
        // A new session and a closed one are events too; events don't use up what `wait` reports.
        let answer = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString])
        let fresh = try #require(UUID(uuidString: (answer["session"] as? [String: Any])?["id"] as? String ?? ""))
        f.manager.launchReady(fresh)
        f.manager.close(fresh)
        #expect(states(mine).suffix(3) == ["starting", "idle", "closed"])
        var waited: [[String: Any]] = []
        f.manager.handleControl(["cmd": "wait", "caller": boss.uuidString]) { waited.append($0) }
        #expect((waited.first?["session"] as? [String: Any])?["state"] as? String == "done")
        // A listener that leaves is dropped; turning the command off ends the rest.
        stopAll?()
        #expect(f.manager.control.subscribers.count == 2)
        let before = all.count
        send(f, child, "UserPromptSubmit")
        #expect(all.count == before)
        f.manager.setControl(false)
        #expect(f.manager.control.subscribers.isEmpty && mine.last?["error"] as? String == SessionManager.controlOff)
        f.manager.setControl(true)
        // Without a connection that stays open, and for unknown sessions: refused.
        #expect(ask(f, ["cmd": "events"])["ok"] as? Bool == false)
        var refused: [[String: Any]] = []
        _ = f.manager.handleControl(["cmd": "events", "ids": ["zz"]], push: { refused.append($0) }) { refused.append($0) }
        _ = f.manager.handleControl(["cmd": "events", "mine": true], push: { refused.append($0) }) { refused.append($0) }
        #expect(refused.count == 2 && refused.allSatisfy { $0["ok"] as? Bool == false })
    }

    @Test func finishedStartedSessionsAreClosedAfterAWhile() async throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        SessionManager.tidyUnit = 0.001
        let m = f.manager!
        f.transcripts(try #require(m.workspace.sessions[child]?.agentSessionId))
        // Into a folder the command makes; the orchestrator itself wasn't started through corral.
        _ = ask(f, ["cmd": "folder", "action": "move", "path": "Auto/Run", "ids": [child.uuidString]])
        let keep = m.newFolder(name: "Mine")
        m.select(boss)
        send(f, child, "Stop")
        send(f, boss, "Stop")
        // Off: nothing happens.
        try await Task.sleep(for: .milliseconds(80))
        #expect(m.live[child] != nil && m.control.tidy.isEmpty)
        m.setTidyMinutes(5)
        await waitUntil { m.live[child] == nil }
        #expect(m.workspace.sessions[child]?.closedAt != nil && m.live[boss] != nil)
        // The folders corral made are gone with their last session; the user's stays.
        #expect(m.resolveFolder("Auto", create: false) == nil && m.workspace.folders[keep] != nil)
        // Work that goes on cancels it; one the user is looking at stays; errors stay.
        func spawned() throws -> UUID {
            let a = ask(f, ["cmd": "spawn", "agent": "claude", "cwd": f.dir.path, "caller": boss.uuidString])
            let id = try #require(UUID(uuidString: (a["session"] as? [String: Any])?["id"] as? String ?? ""))
            m.launchReady(id)
            return id
        }
        SessionManager.tidyUnit = 0.02
        let busy = try spawned(), watched = try spawned(), failed = try spawned()
        send(f, busy, "Stop")
        #expect(m.control.tidy[busy] != nil)
        send(f, busy, "UserPromptSubmit")
        #expect(m.control.tidy[busy] == nil)
        m.select(watched)
        send(f, watched, "Stop")
        send(f, failed, "StopFailure", message: "API error")
        try await Task.sleep(for: .milliseconds(400))
        #expect(m.live[busy] != nil && m.live[watched] != nil && m.live[failed] != nil && m.control.tidy[watched] != nil)
        m.setTidyMinutes(0)
        #expect(m.control.tidy.isEmpty)
        // Shown beside the selected one: the user is looking at it too.
        m.setLayout(.split(sideBySide: true, first: .leaf(boss), second: .leaf(watched)), for: boss)
        m.select(boss)
        m.setTidyMinutes(5)
        send(f, watched, "Stop")
        try await Task.sleep(for: .milliseconds(300))
        #expect(m.live[watched] != nil)
        m.setTidyMinutes(0)
    }

    @Test func quietStartedSessionsNotifyOnlyOnFailureOrALongWait() async throws {
        let (f, boss, child) = try setup { $0.notifications = true }
        defer { f.cleanup() }
        SessionManager.quietWait = 0.05
        let m = f.manager!
        m.select(boss)
        m.setQuietSpawned(true)
        let notes = { f.effects.notes.count }
        // A finished turn: nothing. A prompt answered in time: nothing.
        send(f, child, "UserPromptSubmit")
        send(f, child, "Stop")
        send(f, child, "UserPromptSubmit")
        send(f, child, "PermissionRequest", message: "Bash: ls", tool: "Bash")
        #expect(notes() == 0 && m.control.quiet[child] != nil)
        _ = ask(f, ["cmd": "approve", "id": child.uuidString])
        try await Task.sleep(for: .milliseconds(120))
        #expect(notes() == 0 && m.control.quiet[child] == nil)
        // One that keeps waiting reaches the user after all.
        send(f, child, "PermissionRequest", message: "Bash: make", tool: "Bash")
        await waitUntil { notes() == 1 }
        #expect(f.effects.notes.last?.body.contains("Bash: make") == true || f.effects.notes.count == 1)
        _ = ask(f, ["cmd": "deny", "id": child.uuidString])
        // A failure is news at once; sessions the user started are as loud as ever.
        send(f, child, "UserPromptSubmit")
        send(f, child, "StopFailure", message: "API error")
        #expect(notes() == 2)
        let own = m.newSession(agent: .claude, cwd: f.dir.path, select: false)
        m.launchReady(own)
        send(f, own, "UserPromptSubmit")
        send(f, own, "Stop")
        #expect(notes() == 3)
    }

    @Test func aFailedReportDoesNotOutliveItsTurnWithoutHooks() throws {
        let (f, _, child) = try setup()
        defer { f.cleanup() }
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "UserPromptSubmit")), to: child)
        _ = ask(f, ["cmd": "report", "caller": child.uuidString, "text": "no", "failed": true])
        // A permission prompt on the way keeps it; the next turn (seen only as a status change) drops it.
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "PermissionRequest", message: "Bash: ls", tool: "Bash")), to: child)
        _ = ask(f, ["cmd": "approve", "id": child.uuidString])
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "Stop")), to: child)
        #expect(f.manager.control.reports[child]?.failed == true)
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "PostToolUse")), to: child)
        #expect(f.manager.control.reports[child] == nil)
    }

    @Test func debugAnswersOnlyWithDiagnosticsOn() throws {
        let (f, _, child) = try setup()
        defer { f.cleanup() }
        #expect(!f.manager.workspace.settings.diagnostics)
        #expect(ask(f, ["cmd": "debug", "id": child.uuidString])["error"] as? String == SessionManager.diagnosticsOff)
        f.manager.setDiagnostics(true)
        #expect(f.manager.diagnostics)
        let answer = ask(f, ["cmd": "debug", "id": child.uuidString])
        #expect(answer["ok"] as? Bool == true)
        #expect(answer["render"] is [String: Any])
    }

    @Test func statsMeasureSessionsOnlyWhenTurnedOn() async throws {
        let (f, boss, child) = try setup()
        defer { f.cleanup() }
        #expect(ask(f, ["cmd": "stats"])["error"] as? String == SessionManager.measureOff)
        f.manager.setMeasure(true)
        f.manager.setMeasure(true)
        // The child's transcript is found by its conversation id; the orchestrator has none.
        let sid = try #require(f.manager.workspace.sessions[child]?.agentSessionId)
        let project = f.env.roots.claudeProjects.appendingPathComponent("-p")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let line: [String: Any] = ["type": "assistant", "message": [
            "id": "m1", "model": "claude-haiku-x", "content": [["type": "text", "text": "ok"]],
            "usage": ["input_tokens": 5, "output_tokens": 7, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0]]]
        try JSONSerialization.data(withJSONObject: line).write(to: project.appendingPathComponent("\(sid).jsonl"))
        var answer: [String: Any] = [:]
        f.manager.handleControl(["cmd": "stats"]) { answer = $0 }
        await waitUntil { !answer.isEmpty }
        let rows = try #require(answer["stats"] as? [[String: Any]])
        #expect(rows.count == 2 && rows[0]["stats"] == nil && (rows[1]["stats"] as? [String: Any])?["tokens"] as? Int == 12)
        // From a session: its children; one named; the path its hooks gave wins once Claude has written it.
        answer = [:]
        f.manager.handleControl(["cmd": "stats", "caller": boss.uuidString]) { answer = $0 }
        await waitUntil { !answer.isEmpty }
        #expect((answer["stats"] as? [[String: Any]])?.count == 1)
        let named = f.dir.appendingPathComponent("named.jsonl")
        f.manager.control.transcripts[child] = named.path
        for (written, tokens) in [(false, 12), (true, 3)] {
            if written { try Data(#"{"type":"assistant","message":{"id":"m2","content":[],"usage":{"input_tokens":1,"output_tokens":2}}}"#.utf8).write(to: named) }
            answer = [:]
            f.manager.handleControl(["cmd": "stats", "id": child.uuidString]) { answer = $0 }
            await waitUntil { !answer.isEmpty }
            #expect(((answer["stats"] as? [[String: Any]])?.first?["stats"] as? [String: Any])?["tokens"] as? Int == tokens)
        }
        #expect(ask(f, ["cmd": "stats", "caller": child.uuidString])["error"] as? String == "No sessions to measure.")
    }
}

@MainActor
@Suite struct ControlSettingsTests {
    @Test func commandLineSectionHoldsThePromptAdditionAndMeasuring() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let w = SettingsWindowController(manager: f.manager)
        #expect(w.spawnNoteSwitch.state == .off && w.measureSwitch.state == .off)
        #expect(w.spawnNoteField.stringValue == AppSettings.defaultSpawnNote && !w.spawnNoteField.isEnabled)
        w.spawnNoteSwitch.state = .on
        w.spawnNoteChanged(w.spawnNoteSwitch)
        #expect(f.manager.workspace.settings.spawnNoteOn && w.spawnNoteField.isEnabled)
        w.spawnNoteField.stringValue = " Keep it short. "
        w.spawnNoteChanged(w.spawnNoteField)
        #expect(f.manager.workspace.settings.spawnNote == "Keep it short.")
        // Emptied: back to the suggestion.
        w.spawnNoteField.stringValue = ""
        w.spawnNoteChanged(w.spawnNoteField)
        #expect(f.manager.workspace.settings.spawnNote == AppSettings.defaultSpawnNote && w.spawnNoteField.stringValue == AppSettings.defaultSpawnNote)
        w.measureSwitch.state = .on
        w.measureChanged(w.measureSwitch)
        #expect(f.manager.workspace.settings.measure)
        f.manager.setMeasure(false)
        #expect(w.measureSwitch.state == .off)
        #expect(w.tidyPopup.itemTitles == ["Never", "After 5 minutes", "After 30 minutes", "After 2 hours"] && w.tidyPopup.indexOfSelectedItem == 0)
        w.tidyPopup.selectItem(at: 2)
        w.tidyChanged(w.tidyPopup)
        #expect(f.manager.workspace.settings.tidyMinutes == 30)
        f.manager.setTidyMinutes(0)
        #expect(w.tidyPopup.indexOfSelectedItem == 0)
        w.quietSwitch.state = .on
        w.quietChanged(w.quietSwitch)
        #expect(f.manager.workspace.settings.quietSpawned)
        f.manager.setQuietSpawned(false)
        f.manager.setQuietSpawned(false)
        #expect(w.quietSwitch.state == .off)
        #expect(w.controlAllSwitch.state == .off)
        #expect(!w.remoteIOSwitch.isEnabled && w.remoteIOSwitch.state == .off)
        f.manager.setControl(true)
        #expect(w.remoteIOSwitch.isEnabled)
        w.remoteIOSwitch.state = .on
        w.remoteIOChanged(w.remoteIOSwitch)
        let encoded = try JSONEncoder().encode(f.manager.workspace.settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: encoded).allowRemoteIO)
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data("{\"control\":true}".utf8)).allowRemoteIO)
        f.manager.setAllowRemoteIO(false)
        #expect(w.remoteIOSwitch.state == .off)
        w.controlAllSwitch.state = .on
        w.controlAllChanged(w.controlAllSwitch)
        #expect(f.manager.workspace.settings.controlAll)
        f.manager.setControlAll(false)
        #expect(w.controlAllSwitch.state == .off)
    }

    @Test func agentsPageSetsModelsPerAgent() async throws {
        let f = Fixture { $0.agentModels = { ["\($0.rawValue)/a", "\($0.rawValue)/b"] } }
        defer { f.cleanup() }
        let w = SettingsWindowController(manager: f.manager)
        #expect(w.modelFields[.shell] == nil && w.standardModelPopups[.shell] == nil)
        let fields = try #require(w.modelFields[.claude])
        #expect(fields.map(\.stringValue) == ["haiku", "sonnet", "opus"])
        // Listed when the page shows.
        w.show(.agents, animated: false)
        await waitUntil { fields[0].items.count == 3 }
        #expect(fields[0].items == [ModelField.standard, "claude/a", "claude/b"] && fields[0].stringValue == "haiku")
        #expect(w.modelFields[.pi]?.map(\.stringValue) == ["", "", ""])
        fields[2].stringValue = "  claude-big-1 "
        w.modelChanged(fields[2])
        #expect(f.manager.workspace.settings.model(for: .claude, named: "high") == "claude-big-1")
        #expect(f.manager.workspace.settings.model(for: .claude, named: "easy") == "haiku")
        fields[1].stringValue = ModelField.standard
        w.modelChanged(fields[1])
        #expect(f.manager.workspace.settings.models(for: .claude).medium.isEmpty)
        fields[1].stringValue = "sonnet"
        w.modelChanged(fields[1])
        let popup = try #require(w.standardModelPopups[.claude])
        #expect(popup.itemTitles == ["Agent's default", "Easy tasks", "Medium tasks", "Hard tasks"] && popup.indexOfSelectedItem == 0)
        popup.selectItem(at: 3)
        w.standardModelChanged(popup)
        #expect(f.manager.workspace.settings.model(for: .claude, named: nil) == "claude-big-1")
        popup.selectItem(at: 0)
        w.standardModelChanged(popup)
        #expect(f.manager.workspace.settings.models(for: .claude).standard == nil)
        // Saved, and shown again by another window.
        f.manager.saveNow(wait: true)
        f.makeManager()
        let again = SettingsWindowController(manager: f.manager)
        #expect(again.modelFields[.claude]?.map(\.stringValue) == ["haiku", "sonnet", "claude-big-1"])
    }

    @Test func commandLineSectionTurnsControlOnAndInstallsTheSkill() async throws {
        let f = Fixture { $0.skillHome = $0.store.url.deletingLastPathComponent().appendingPathComponent("home") }
        defer { f.cleanup() }
        let home = try #require(f.env.skillHome)
        let w = SettingsWindowController(manager: f.manager)
        let exe = f.dir.appendingPathComponent("Corral.app/Contents/MacOS/Corral")
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: exe)
        f.manager.skills.executable = { exe.resolvingSymlinksInPath() }
        #expect(w.controlSwitch.state == .off)
        w.controlSwitch.state = .on
        w.controlChanged(w.controlSwitch)
        #expect(f.manager.workspace.settings.control)
        w.controlSwitch.state = .off
        w.controlChanged(w.controlSwitch)
        #expect(!f.manager.workspace.settings.control)

        let claude = try #require(w.skillButtons[.claudeCode]), opencode = try #require(w.skillButtons[.openCode])
        for target in AgentSkill.Target.allCases {
            let agent = try #require(AgentKind(rawValue: target.rawValue))
            let button = try #require(w.skillButtons[target])
            let header = try #require(w.agentHeaders[agent])
            let controls = try #require(header.accessory as? NSStackView)
            #expect(controls.orientation == .vertical && button.isDescendant(of: header))
            #expect(controls.arrangedSubviews.first === w.installButtons[agent])
            #expect(button.isEnabled && button.title == "Install Skill" && !button.isHidden)
            #expect(w.skillLabels[target]?.isHidden == true)
        }
        w.installSkill(claude)
        await waitUntil { claude.isHidden }
        // Claude's skills sit next to its settings.json.
        let file = f.env.integrationPaths.claudeSettings.deletingLastPathComponent().appendingPathComponent("skills/corral/SKILL.md")
        #expect(try String(contentsOf: file, encoding: .utf8) == AgentSkill.markdown)
        #expect(claude.isHidden && w.skillLabels[.claudeCode]?.isHidden == false && !opencode.isHidden)
        let pi = try #require(w.skillButtons[.pi])
        f.manager.setControl(false)
        w.installSkill(pi)
        await waitUntil { pi.isHidden }
        #expect(f.manager.workspace.settings.control)
        let piDir = f.env.integrationPaths.piExtensionDir.deletingLastPathComponent()
        #expect(w.skillLabels[.pi]?.isHidden == false && AgentSkill.isInstalled(.pi, home: home, piDir: piDir))
        w.show(.skills, animated: false)
        let folders = try #require(f.manager.skills.local)
        try folders.set(agent: "pi", name: AgentSkill.name, enabled: false)
        w.show(.agents, animated: false)
        #expect(!pi.isHidden && pi.title == "Install Skill")
        w.installSkill(pi)
        await waitUntil { pi.isHidden }
        #expect(w.skillLabels[.pi]?.isHidden == false)
        // No main-queue completion can run between these calls. The install must wait for Disable.
        let key = SkillManager.Key(device: .mac, agent: "pi", name: AgentSkill.name)
        f.manager.skills.setEnabled(.mac, agent: "pi", name: AgentSkill.name, false)
        #expect(f.manager.skills.isChanging(key))
        w.installSkill(pi)
        await waitUntil { !f.manager.skills.isChanging(key) }
        #expect(AgentSkill.isInstalled(.pi, home: home, piDir: piDir) && f.effects.alerts.isEmpty)
        w.disableSkill(try #require(w.disableSkillButtons[.pi]))
        await waitUntil { !pi.isHidden && pi.isEnabled }
        #expect(pi.isEnabled && w.skillLabels[.pi]?.isHidden == true)
        #expect(!AgentSkill.isInstalled(.pi, home: home, piDir: piDir))
        #expect(f.manager.workspace.settings.control && w.controlSwitch.state == .on)
        #expect(FileManager.default.fileExists(atPath: CommandLineLink.url(home: home).path))
        // A skills folder that can't be written is reported.
        try Data("x".utf8).write(to: home.appendingPathComponent(".config"))
        w.installSkill(opencode)
        await waitUntil { !f.effects.alerts.isEmpty }
        #expect(f.effects.alerts.last == "Couldn't install the OpenCode skill" && !opencode.isHidden && opencode.isEnabled)
        // Without a home (tests, benches) nothing is offered.
        let g = Fixture()
        defer { g.cleanup() }
        let w2 = SettingsWindowController(manager: g.manager)
        #expect(w2.skillButtons[.claudeCode]?.isEnabled == false)
        w2.installSkill(try #require(w2.skillButtons[.claudeCode]))
        #expect(!g.manager.workspace.settings.control)
    }
}
