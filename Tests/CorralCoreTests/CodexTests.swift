import Foundation
import Testing
@testable import CorralCore

private func recording(_ name: String) throws -> Data {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "jsonl", subdirectory: "Codex-0.177.1"))
    return try Data(contentsOf: url)
}

struct CodexTests {
    @Test func launchAndRestore() throws {
        #expect(AgentKind.codex.startInput(model: "model", prompt: "- fix this", extra: ["--profile", "work profile"])
                == "codex --model model --profile 'work profile' -- '- fix this'")
        var record = SessionRecord(cwd: "/repo", agent: .codex, agentSessionId: "thread")
        record.extra = ["--sandbox", "read-only"]
        record.env = ["LANG": "C"]
        let restored = try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(record))
        #expect(restored.restoreInput == "codex resume thread --sandbox read-only")
        #expect(restored.env == record.env)
        #expect(AgentDetector.detect(path: "/bin/codex", args: []) == .codex)
        #expect(AgentDetector.detect(path: "/bin/node", args: ["node", "/lib/@openai/codex/bin/codex.js"]) == .codex)
    }

    @Test func migratesApplicationsOnceAndKeepsExistingShortcuts() throws {
        let custom = TerminalApp(id: "custom", name: "Custom", command: "custom", icon: "text:C", tag: 7)
        let data = try JSONEncoder().encode(["applications": [custom]])
        var settings = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(settings.applications.map(\.id) == ["custom", "codex"])
        #expect(Set(settings.applications.map(\.tag)).count == 2 && settings.applications.first?.tag == 7)
        settings.applications.removeLast()
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(AppSettings.self, from: saved).applications == [custom])
    }

    @Test func oldLoginShellCacheIsProbedOnFirstLaunch() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let url = home.appendingPathComponent("shell-env.json")
        try Data(#"{"PATH":"/old"}"#.utf8).write(to: url)
        let values = ShellEnvironment.resolve(shell: "/bin/sh", cache: url, environment: ["CODEX_HOME": home.path, "HOME": home.path])
        #expect(values["CODEX_HOME"] == home.path)
        #expect(ShellEnvironment.load(url) == values)
    }

    @Test func olderReadersSeeShellAndNewReadersResumeCodex() throws {
        struct OldRecord: Decodable {
            enum Agent: String, Decodable { case shell, claude, opencode, pi }
            let agent: Agent
            let agentSessionId: String?
        }
        let record = SessionRecord(cwd: "/repo", agent: .codex, agentSessionId: "thread")
        let data = try JSONEncoder().encode(record)
        let legacy = try JSONDecoder().decode(OldRecord.self, from: data)
        #expect(legacy.agent == .shell && legacy.agentSessionId == "thread")
        #expect(try JSONDecoder().decode(SessionRecord.self, from: data) == record)
    }

    @Test func hooksCoexistWithUserHooks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let paths = Integrations.Paths.standard(home: home) { $0 == "CODEX_HOME" ? home.path : nil }
        let url = paths.codexHooks
        #expect(url == home.appendingPathComponent("hooks.json"))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let original = Data(#"{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"my-hook"}]}]}}"#.utf8)
        let legacyCommand = #"[ -z "$CORRAL_HOOK" ] || "$CORRAL_HOOK" codex"#
        let stale: [String: Any] = ["hooks": ["Stop": [["hooks": [
            ["type": "command", "command": "my-hook"], ["type": "command", "command": legacyCommand]
        ]]]]]
        try JSONSerialization.data(withJSONObject: stale).write(to: url)
        try Integrations.updateCodex(hooksURL: url)
        let installed = try Data(contentsOf: url)
        #expect(Integrations.status(paths: paths).codex)
        let config = try #require(try JSONSerialization.jsonObject(with: installed) as? [String: Any])
        let hooks = try #require(config["hooks"] as? [String: [[String: Any]]])
        let commands = try #require(hooks["Stop"]).flatMap { group in
            (group["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
        }
        #expect(commands == ["my-hook", Integrations.codexCommand("Stop")])
        try Integrations.updateCodex(hooksURL: url)
        #expect(try Data(contentsOf: url) == installed)
        try Integrations.updateCodex(hooksURL: url, remove: true)
        #expect(!Integrations.status(paths: paths).codex)
        let remaining = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary
        #expect(remaining == (try JSONSerialization.jsonObject(with: original) as? NSDictionary))
    }

    @Test func recordedHookLifecycle() throws {
        let activities: [Activity] = [.idle, .working, .needsInput, .working, .done, .idle, .working, .idle, .idle]
        let payloads = try recording("hooks").split(separator: 10)
        #expect(payloads.count == activities.count)
        var state = LiveStatus()
        var first: String?
        for (i, line) in payloads.enumerated() {
            let payload = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
            let event = try #require(payload["hook_event_name"] as? String)
            let wire = try #require(HookWire.encode(surface: UUID().uuidString, agent: "codex", event: event, payload: payload))
            let hook = try #require(HookWire.decode(line: wire)?.event)
            StatusReducer.reduce(&state, .hook(hook), focused: true)
            #expect(state.activity == activities[i])
            #expect(state.agentSessionId == hook.sessionId)
            if i == 0 { first = hook.sessionId }
            if i == 5 { #expect(hook.sessionId != first && hook.source == "startup") }
            if event == "Stop" { #expect(hook.lastMessage == "quartz") }
        }
    }

    @Test func forkAndSubagentHooks() throws {
        var state = LiveStatus()
        for source in ["startup", "fork", "resume"] {
            let hook = HookEvent(agent: .codex, event: "SessionStart", sessionId: source, source: source)
            StatusReducer.reduce(&state, .hook(hook), focused: true)
            #expect(state.agentSessionId == source)
        }
        let payload = ["agent_id": "child", "session_id": "nested", "source": "startup"]
        let wire = try #require(HookWire.encode(surface: UUID().uuidString, agent: "codex", event: "SessionStart", payload: payload))
        StatusReducer.reduce(&state, .hook(try #require(HookWire.decode(line: wire)).event), focused: true)
        #expect(state.agentSessionId == "resume")
        let empty = try #require(HookWire.encode(surface: UUID().uuidString, agent: "codex", event: "PostToolUse", payload: nil))
        StatusReducer.reduce(&state, .hook(try #require(HookWire.decode(line: empty)).event), focused: true)
        #expect(state.activity == .working && state.agentSessionId == "resume")
    }

    @Test func rejectsInvalidHooksWithoutRewriting() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("hooks.json")
        for text in [#"{"hooks":[]}"#, #"{"hooks":{"Stop":1}}"#] {
            let bytes = Data(text.utf8)
            try bytes.write(to: file)
            #expect(throws: Integrations.InstallError.self) { try Integrations.updateCodex(hooksURL: file) }
            #expect(try Data(contentsOf: file) == bytes)
        }
    }

    @Test func lifecycle() throws {
        let surface = UUID().uuidString
        var state = LiveStatus()
        for (event, activity): (String, Activity) in [("SessionStart", .idle), ("UserPromptSubmit", .working),
                ("PermissionRequest", .needsInput), ("PostToolUse", .working), ("Stop", .done), ("SessionEnd", .idle)] {
            let payload = ["hook_event_name": event, "session_id": "thread", "cwd": "/repo"]
            let data = try #require(HookWire.encode(surface: surface, agent: "codex", event: "", payload: payload))
            let msg = try #require(HookWire.decode(line: data))
            StatusReducer.reduce(&state, .hook(msg.event), focused: false)
            #expect(state.activity == activity)
            #expect(state.agentSessionId == "thread")
        }
        #expect(state.agent == .shell)
    }
}

extension SearchIndexTests {
    @Test func searchesCodexConversation() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.dir) }
        let root = f.dir.appendingPathComponent("sessions")
        let day = root.appendingPathComponent("2026/01/02")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let id = UUID().uuidString.lowercased()
        let file = day.appendingPathComponent("rollout-2026-01-02T03-04-05-\(id).jsonl")
        try recording("rollout").write(to: file)
        var roots = f.roots
        roots.codexSessions = root
        await withCheckedContinuation { c in f.index.refresh([.codex], roots: roots) { c.resume() } }
        let hit = try #require(try search(f, "quartz").first)
        #expect(hit.agent == .codex && hit.sessionId == id && hit.cwd == "/repo")
        #expect(hit.matchCount == 2 && hit.created != nil && hit.updated != nil)

        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        for kind in ["user_message", "agent_message"] {
            let entry = line(["type": "event_msg", "payload": ["type": kind, "message": "amethyst"]])
            try handle.write(contentsOf: Data(entry.utf8))
        }
        try handle.close()
        await withCheckedContinuation { c in f.index.refresh([.codex], roots: roots, codexChanged: [file.path]) { c.resume() } }
        #expect(try search(f, "amethyst").first?.matchCount == 2)
        #expect(try search(f, "quartz").first?.matchCount == 2)
    }
}
