import Foundation

/// One line on the Corral socket, written by corral-hook and the OpenCode/PI integrations.
///
///     {"surface":"<session uuid>","agent":"claude","event":"Stop","payload":{...raw hook JSON...}}
public enum HookWire {
    /// A JSON true/false (Foundation hands those over as NSNumber too).
    static func isBool(_ n: NSNumber) -> Bool {
        #if canImport(Darwin)
        CFGetTypeID(n) == CFBooleanGetTypeID()
        #else
        String(cString: n.objCType) == "c"
        #endif
    }

    public struct Message: Equatable, Sendable {
        public var surface: UUID
        public var event: HookEvent
    }

    public static func decode(line: Data) -> Message? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let surfaceStr = obj["surface"] as? String, let surface = UUID(uuidString: surfaceStr),
              let agentStr = obj["agent"] as? String, let agent = AgentKind(rawValue: agentStr)
        else { return nil }
        let payload = obj["payload"] as? [String: Any] ?? [:]
        guard let name = (obj["event"] as? String).flatMap({ $0.isEmpty ? nil : $0 })
            ?? payload["hook_event_name"] as? String else { return nil }

        var e = HookEvent(agent: agent, event: name)
        if let pid = obj["pid"] as? NSNumber, !isBool(pid), pid.int32Value > 1 { e.agentPid = pid.int32Value }
        e.sessionId = str(payload["session_id"])
        e.cwd = str(payload["cwd"]).flatMap(cleanPath)
        e.title = str(payload["title"])
        e.message = str(payload["message"]).map { String($0.prefix(maxMessage)) }
        e.notificationType = str(payload["notification_type"])
        e.status = str(payload["status"])
        e.source = str(payload["source"])
        e.trigger = str(payload["trigger"])
        if (agent == .claude || agent == .codex) && name == "PermissionRequest" || agent == .claude && name.hasPrefix("PostToolUse"),
           let tool = str(payload["tool_name"]) {
            e.tool = tool
            if e.message == nil, name == "PermissionRequest" { e.message = permissionDetail(tool: tool, input: payload["tool_input"] as? [String: Any]) }
            if let input = payload["tool_input"], JSONSerialization.isValidJSONObject(input),
               let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]) {
                e.toolInput = String(String(decoding: data, as: UTF8.self).prefix(maxToolInput))
            }
        }
        if agent == .claude || agent == .codex { e.transcriptPath = str(payload["transcript_path"]) }
        if agent == .claude {
            e.subagent = str(payload["agent_id"])
            if name == "PostToolUse", e.tool == "TaskStop" {
                e.endedAgents = str((payload["tool_input"] as? [String: Any])?["task_id"]).map { [$0] }
            } else if name == "UserPromptSubmit", let prompt = str(payload["prompt"]), prompt.hasPrefix("<task-notification>") {
                e.endedAgents = prompt.components(separatedBy: "<task-id>").dropFirst().prefix(maxTasks)
                    .compactMap { $0.components(separatedBy: "</task-id>").first }
            } else if name.hasPrefix("Stop"), let tasks = payload["background_tasks"] as? [[String: Any]] {
                e.runningAgents = tasks.prefix(maxTasks).filter { $0["type"] as? String == "subagent" }.compactMap { str($0["id"]) }
            }
            // "API Error: Rate limit reached", else the error kind ("rate_limit").
            if name == "StopFailure", e.message == nil {
                e.message = (str(payload["last_assistant_message"]) ?? str(payload["error_details"]) ?? str(payload["error"]))
                    .map { String($0.prefix(maxMessage)) }
            }
        }
        if agent == .claude || agent == .codex, name == "Stop" {
            e.lastMessage = str(payload["last_assistant_message"]).map { String($0.prefix(maxResult)) }
        }
        e.isSubSession = str(payload["parent_id"]) != nil || (agent == .codex && str(payload["agent_id"]) != nil)
        if name == ProgramResume.event, let argv = payload["argv"] as? [String], !argv.isEmpty {
            e.resume = ProgramResume.Command(argv: argv, cwd: payload["cwd"] as? String)
        }
        if name == AgentLaunch.exitEvent, let code = payload["exit"] as? NSNumber,
           !HookWire.isBool(code) {
            e.exitCode = code.intValue
        }
        return Message(surface: surface, event: e)
    }

    /// Caps on what a hook may leave in memory per session.
    static let maxToolInput = 8_000, maxTasks = 200
    public static let maxResult = 20_000

    public static func encode(surface: String, agent: String, event: String, payload: Any?) -> Data? {
        var obj: [String: Any] = ["surface": surface, "agent": agent, "event": event]
        if let payload { obj["payload"] = payload }
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        data.append(0x0A)
        return data
    }

    /// What a permission prompt is about, in one line: "Bash: git push", "Edit: Model.swift", the question
    /// AskUserQuestion puts. Falls back to "Permission: <tool>".
    public static func permissionDetail(tool: String, input: [String: Any]?) -> String {
        let input = input ?? [:]
        let text: String?
        switch tool {
        case "AskUserQuestion":
            let first = (input["questions"] as? [[String: Any]])?.first
            return line(str(first?["question"]) ?? str(first?["header"])) ?? "Has a question"
        case "ExitPlanMode":
            return "Plan ready for review"
        case "Edit", "MultiEdit", "Write", "Read", "NotebookEdit":
            text = (str(input["file_path"]) ?? str(input["notebook_path"])).map { URL(fileURLWithPath: $0).lastPathComponent }
        case "WebFetch":
            text = str(input["url"]).flatMap { URL(string: $0)?.host } ?? str(input["url"])
        default:
            text = ["command", "description", "url", "pattern", "query", "path", "prompt"].lazy.compactMap { str(input[$0]) }.first
        }
        guard let detail = line(text) else { return "Permission: \(tool)" }
        return "\(displayTool(tool)): \(detail)"
    }

    /// `mcp__server__tool` reads as "server tool".
    private static func displayTool(_ tool: String) -> String {
        guard tool.hasPrefix("mcp__") else { return tool }
        return tool.dropFirst(5).split(separator: "_", omittingEmptySubsequences: true).joined(separator: " ")
    }

    /// One line (whitespace collapsed), at most 200 characters.
    private static func line(_ s: String?) -> String? {
        guard let s else { return nil }
        let words = s.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return nil }
        let joined = words.joined(separator: " ")
        return joined.count > 200 ? String(joined.prefix(199)) + "…" : joined
    }

    static let maxMessage = 300

    /// A directory as an agent reported it: stray surrounding quotes dropped (a session once stored
    /// `"/Users/…` with the quote), and only absolute paths taken.
    public static func cleanPath(_ raw: String) -> String? {
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        return p.hasPrefix("/") ? p : nil
    }

    private static func str(_ v: Any?) -> String? {
        guard let s = v as? String, !s.isEmpty else { return nil }
        return s
    }
}
