import Foundation
import Testing
@testable import CorralCore

/// What may end an open permission prompt, and whose hooks count.
struct PromptAndNestingTests {
    private func hook(_ name: String, tool: String? = nil, input: [String: Any] = [:], agent: AgentKind = .claude, pid: Int? = nil,
                      subagent: String? = nil, extra: [String: Any] = [:]) throws -> HookEvent {
        var payload: [String: Any] = ["hook_event_name": name, "session_id": "s"].merging(extra) { $1 }
        if let tool { payload["tool_name"] = tool; payload["tool_input"] = input }
        payload["agent_id"] = subagent
        var o: [String: Any] = ["surface": UUID().uuidString, "agent": agent.rawValue, "event": name, "payload": payload]
        o["pid"] = pid
        return try #require(HookWire.decode(line: JSONSerialization.data(withJSONObject: o))).event
    }

    private func apply(_ s: inout LiveStatus, _ e: HookEvent) { StatusReducer.reduce(&s, .hook(e), focused: false) }

    @Test func anotherToolFinishingKeepsThePrompt() throws {
        var s = LiveStatus()
        apply(&s, try hook("UserPromptSubmit"))
        apply(&s, try hook("PermissionRequest", tool: "Bash", input: ["command": "git push"]))
        let prompt = s.prompt?.id
        #expect(prompt != nil)
        apply(&s, try hook("PostToolUse", tool: "Read", input: ["file_path": "/a"]))
        apply(&s, try hook("PostToolUse", tool: "Bash", input: ["command": "ls"]))
        #expect(s.activity == .needsInput && s.prompt?.id == prompt && s.detail == "Bash: git push" && s.unread)
        // The one asked about ran.
        apply(&s, try hook("PostToolUse", tool: "Bash", input: ["command": "git push"]))
        #expect(s.activity == .working && s.detail == nil)
    }

    @Test func otherSignsStillEndThePrompt() throws {
        let request = try hook("PermissionRequest", tool: "Bash", input: ["command": "x"])
        for name in ["UserPromptSubmit", "Stop"] {
            var s = LiveStatus()
            apply(&s, request)
            apply(&s, try hook(name))
            #expect(s.activity != .needsInput, "\(name)")
        }
        var s = LiveStatus()
        apply(&s, request)
        StatusReducer.reduce(&s, .userSubmitted, focused: true)
        apply(&s, try hook("PostToolUse", tool: "Read"))
        #expect(s.activity == .working)
    }

    /// Denied by Claude itself or by a hook: nothing but the end of its batch says so.
    @Test func aDeniedCallsBatchEndsThePrompt() throws {
        var s = LiveStatus()
        apply(&s, try hook("UserPromptSubmit"))
        apply(&s, try hook("PermissionRequest", tool: "Bash", input: ["command": "x"]))
        apply(&s, try hook("PostToolUse", tool: "Bash", input: ["command": "ls"]))
        #expect(s.activity == .needsInput)
        apply(&s, try hook("PostToolBatch"))
        #expect(s.activity == .working && s.prompt == nil && !s.unread)
        // It says nothing else: not after an interrupt, nor about a notice whose call isn't known.
        s.phase = .idle
        apply(&s, try hook("PostToolBatch"))
        #expect(s.activity == .idle)
        s.phase = .needsInput(Prompt(.permission, "Needs input"))
        apply(&s, try hook("PostToolBatch"))
        #expect(s.activity == .needsInput)
    }

    /// A background subagent asks while the main agent, or another one, goes on.
    @Test func anotherAgentsBatchKeepsThePrompt() throws {
        for asker in [nil, "a1"] {
            var s = LiveStatus()
            apply(&s, try hook("PermissionRequest", tool: "Bash", input: ["command": "x"], subagent: asker))
            let prompt = s.prompt
            for other in [nil, "a1", "a2"] where other != asker {
                apply(&s, try hook("PostToolBatch", subagent: other))
                #expect(s.prompt == prompt, "\(asker ?? "main") \(other ?? "main")")
            }
            // Too big to come along: whose it is isn't known.
            apply(&s, HookEvent(agent: .claude, event: "PostToolBatch"))
            #expect(s.prompt == prompt)
            apply(&s, try hook("PostToolBatch", subagent: asker))
            #expect(s.activity == .working)
        }
    }

    private func ask(_ agent: String?, _ command: String) throws -> HookEvent {
        try hook("PermissionRequest", tool: "Bash", input: ["command": command], subagent: agent)
    }

    private func stop(running: [String]?, _ event: String = "Stop") throws -> HookEvent {
        let tasks = running?.map { ["id": $0, "type": "subagent", "status": "running"] }
        return try hook(event, extra: tasks.map { ["background_tasks": $0] } ?? [:])
    }

    private func notice(_ agent: String) throws -> HookEvent {
        try hook("UserPromptSubmit", extra: ["prompt": "<task-notification>\n<task-id>\(agent)</task-id>\n<status>killed</status>"])
    }

    /// Stopped while it asks: Claude takes the prompt down and runs no hook for that call.
    @Test func aStoppedSubagentsPromptEnds() throws {
        for says in [try hook("PostToolUse", tool: "TaskStop", input: ["task_id": "a1"]), try notice("a1")] {
            var s = LiveStatus()
            apply(&s, try ask("a1", "x"))
            apply(&s, try hook("PostToolUse", tool: "TaskStop", input: ["task_id": "a2"]))
            apply(&s, try notice("a2"))
            #expect(s.activity == .needsInput)
            apply(&s, says)
            #expect(s.activity == .working && s.prompt == nil && !s.unread)
        }
        // Whoever stopped it, the turn's end no longer counts it.
        var s = LiveStatus()
        apply(&s, try ask("a1", "x"))
        apply(&s, try stop(running: ["a2"]))
        #expect(s.prompt == nil && s.inBackground)
    }

    /// The main agent is done, its background subagent waits for the user.
    @Test func aTurnsEndKeepsABackgroundSubagentsPrompt() throws {
        for event in ["Stop", "StopFailure"] {
            for running in [["a1"], nil] {
                var s = LiveStatus()
                apply(&s, try ask("a1", "x"))
                let prompt = s.prompt
                apply(&s, try stop(running: running, event))
                #expect(s.prompt == prompt && s.need == .permission && s.unread)
                // Nor does a command still running, or a turn Claude starts by itself.
                StatusReducer.reduce(&s, .backgroundCommands, focused: false)
                apply(&s, try notice("a2"))
                #expect(s.prompt == prompt && s.turn == 1)
                apply(&s, try hook("PostToolBatch", subagent: "a1"))
                apply(&s, try stop(running: []))
                #expect(s.activity == .done)
            }
        }
        // The session's own prompt ends with its turn.
        var s = LiveStatus()
        apply(&s, try ask(nil, "x"))
        apply(&s, try stop(running: []))
        #expect(s.activity == .done)
    }

    /// Done only once they reported. A command still running is the hold's to watch.
    @Test func aTurnThatLeftSubagentsRunningIsAtWork() throws {
        var s = LiveStatus()
        apply(&s, try hook("UserPromptSubmit"))
        apply(&s, try stop(running: ["a1"]))
        #expect(s.activity == .working && s.inBackground && !s.unread)
        apply(&s, try hook("PostToolUse", tool: "Read", subagent: "a1"))
        #expect(s.activity == .working)
        apply(&s, try notice("a1"))
        apply(&s, try stop(running: []))
        #expect(s.activity == .done && s.unread)
        apply(&s, try hook("UserPromptSubmit"))
        apply(&s, try hook("Stop", extra: ["background_tasks": [["id": "b1", "type": "shell", "status": "running"]]]))
        #expect(s.activity == .done)
        apply(&s, try hook("UserPromptSubmit"))
        apply(&s, try stop(running: ["a1"], "StopFailure"))
        #expect(s.activity == .error)
    }

    /// Claude shows the first one's prompt and then the next.
    @Test func promptsOfSeveralAgentsComeUpInTurn() throws {
        func asking() throws -> LiveStatus {
            var s = LiveStatus()
            for (agent, command) in [("a1", "same"), (nil, "same"), ("a2", "z")] { apply(&s, try ask(agent, command)) }
            #expect(s.prompt?.subagent == "a1" && s.waiting.map(\.subagent) == [nil, "a2"])
            return s
        }
        // Answered with a key, by its call, by its batch.
        let answers: [[Signal]] = [[.userSubmitted], [.userCancelled], [.userSubmitted, .hook(try hook("PostToolUse", tool: "Bash", input: ["command": "same"], subagent: "a1"))],
                                   [.hook(try hook("PostToolUseFailure", tool: "Bash", input: ["command": "same"], subagent: "a1"))], [.hook(try hook("PostToolBatch", subagent: "a1"))]]
        for answer in answers {
            var s = try asking()
            s.unread = false
            for signal in answer { StatusReducer.reduce(&s, signal, focused: false) }
            #expect(s.prompt?.subagent == nil && s.prompt?.input == #"{"command":"same"}"# && s.prompt?.id != nil && s.unread, "\(answer)")
            // One further back can go first.
            apply(&s, try hook("PostToolBatch", subagent: "a2"))
            #expect(s.need == .permission && s.waiting.isEmpty)
            StatusReducer.reduce(&s, .userSubmitted, focused: false)
            #expect(s.activity == .working)
        }
        // A result too big to come along could be anyone's.
        var s = try asking()
        apply(&s, HookEvent(agent: .claude, event: "PostToolUse"))
        #expect(s.prompt?.subagent == "a1")
        // Asking anew takes the agent's own place only.
        apply(&s, try ask(nil, "new"))
        #expect(s.prompt?.subagent == "a1" && s.waiting.map(\.text) == ["Bash: new", "Bash: z"])
        // Each answer of a question is a key: what waits behind it must not get them.
        s = LiveStatus()
        apply(&s, try hook("PermissionRequest", tool: "AskUserQuestion", input: ["questions": []]))
        apply(&s, try ask("a1", "x"))
        let before = s
        StatusReducer.reduce(&s, .userSubmitted, focused: false)
        #expect(s.need == .input && s.waiting.count == 1)
        apply(&s, try hook("PostToolUse", tool: "AskUserQuestion", input: ["answers": [:]]))
        #expect(s.need == .permission && NotificationKind(before: before, after: s) == .permission)
        apply(&s, try hook("SessionEnd"))
        #expect(s.activity == .idle && s.waiting.isEmpty)
    }

    /// A question comes back with its answers in the input.
    @Test func anAnsweredQuestionEndsWhateverItsInput() throws {
        var s = LiveStatus()
        apply(&s, try hook("PermissionRequest", tool: "AskUserQuestion", input: ["questions": []]))
        apply(&s, try hook("PostToolUse", tool: "Read"))
        #expect(s.activity == .needsInput)
        apply(&s, try hook("PostToolUse", tool: "AskUserQuestion", input: ["questions": [], "answers": ["a": "b"]]))
        #expect(s.activity == .working)
    }

    @Test func promptsCountTurns() throws {
        var s = LiveStatus()
        apply(&s, try hook("UserPromptSubmit"))
        let first = s.turn
        apply(&s, try hook("PostToolUse", tool: "Read"))
        #expect(s.turn == first)
        apply(&s, try hook("UserPromptSubmit"))
        #expect(s.turn != first)
    }

    @Test func agentsRunByAnotherAgentDontCount() throws {
        nonisolated(unsafe) var asked = 0
        nonisolated(unsafe) var answer = true
        var nested = NestedAgents { _, agent in asked += 1; return answer && agent == .claude }
        let id = UUID()
        var s = LiveStatus()
        apply(&s, try hook("UserPromptSubmit"))
        let codex = try hook("SessionStart", agent: .codex, pid: 500)
        let first = nested.covers(codex, in: id, running: s)
        #expect(first)
        // Its last hook, after it exited: nothing to look up any more.
        answer = false
        let last = nested.covers(codex, in: id, running: s)
        #expect(last && asked == 1)
        // One started at the prompt after the first agent went (no exit hook): it takes over.
        let next = nested.covers(try hook("SessionStart", agent: .codex, pid: 600), in: id, running: s)
        let own = nested.covers(try hook("Stop", pid: 1), in: id, running: s)
        nested.forget(id)
        let forgotten = nested.covers(codex, in: id, running: s)
        #expect(!next && !own && !forgotten)
        #expect(!NestedAgents.runs(-1, below: .claude))
    }

    /// Between them sit the shell of the Bash tool and, for an npm install, node running the same agent.
    @Test func nestedAgentsAreFoundPastShellsAndWrappers() {
        let parents: [Int32: Int32] = [50: 40, 40: 30, 30: 20, 20: 10, 10: 1]
        let kinds: [Int32: AgentKind] = [50: .codex, 40: .codex, 30: .shell, 20: .claude, 10: .shell]
        #expect(NestedAgents.runs(50, below: .claude, parent: { parents[$0] }, kind: { kinds[$0] }))
        #expect(!NestedAgents.runs(50, below: .pi, parent: { parents[$0] }, kind: { kinds[$0] }))
        #expect(!NestedAgents.runs(20, below: .claude, parent: { parents[$0] }, kind: { kinds[$0] }), "not itself")
        #expect(!NestedAgents.runs(5, below: .claude, parent: { $0 }, kind: { _ in nil }), "ends")
    }

    @Test func anAllowedCallThatFailsEndsThePrompt() throws {
        var s = LiveStatus()
        apply(&s, try hook("PermissionRequest", tool: "Bash", input: ["command": "npm test"]))
        apply(&s, try hook("PostToolUseFailure", tool: "Read", input: ["file_path": "/gone"]))
        #expect(s.activity == .needsInput)
        apply(&s, try hook("PostToolUseFailure", tool: "Bash", input: ["command": "npm test"]))
        #expect(s.activity == .working && s.detail == nil)
        // After an interrupt a failure changes nothing.
        s.phase = Phase(.idle)
        apply(&s, try hook("PostToolUseFailure", tool: "Bash", input: ["command": "npm test"]))
        #expect(s.activity == .idle)
        // Its payload was too big to come along.
        apply(&s, try hook("PermissionRequest", tool: "Write", input: ["file_path": "/a"]))
        apply(&s, try hook("PostToolUse"))
        #expect(s.activity == .working)
    }

    @Test func stoppingOpenCodeIsNoError() {
        var s = LiveStatus()
        apply(&s, HookEvent(agent: .opencode, event: "session.status", status: "busy"))
        apply(&s, HookEvent(agent: .opencode, event: "session.error", message: "The operation was aborted."))
        apply(&s, HookEvent(agent: .opencode, event: "session.idle"))
        #expect(s.activity == .done)
    }
}
