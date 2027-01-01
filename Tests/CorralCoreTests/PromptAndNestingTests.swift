import Foundation
import Testing
@testable import CorralCore

/// What may end an open permission prompt, and whose hooks count.
struct PromptAndNestingTests {
    private func hook(_ name: String, tool: String? = nil, input: [String: Any] = [:], agent: AgentKind = .claude, pid: Int? = nil,
                      subagent: String? = nil) throws -> HookEvent {
        var payload: [String: Any] = ["hook_event_name": name, "session_id": "s"]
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
