import Foundation

/// Agents run by another agent's tools (`codex exec` from Claude's Bash, `claude -p` from PI) inherit the
/// session's id: their hooks say nothing about the session. The same agent nested in itself is
/// `StatusReducer.accepts`' part.
public struct NestedAgents {
    /// Processes found below another agent, by session: its last hook may arrive after it exited.
    private var known: [UUID: Set<Int32>] = [:]
    /// Whether an agent of that kind runs above a process.
    let isBelow: (Int32, AgentKind) -> Bool

    public init() { self.init { Self.runs($0, below: $1) } }
    init(isBelow: @escaping (Int32, AgentKind) -> Bool) { self.isBelow = isBelow }

    /// The hook comes from an agent that the session's own one started.
    public mutating func covers(_ e: HookEvent, in session: UUID, running s: LiveStatus) -> Bool {
        guard s.hooksSeen, s.agent != .shell, e.agent != .shell, e.agent != s.agent, let pid = e.agentPid else { return false }
        if known[session]?.contains(pid) == true { return true }
        guard isBelow(pid, s.agent) else { return false }
        known[session, default: []].insert(pid)
        return true
    }

    public mutating func forget(_ session: UUID) { known[session] = nil }

    /// A new agent at the prompt of the terminal `shell` runs in, where the one before is gone without a hook saying so
    /// (killed, crashed). Not one the agent before left behind (no longer below the shell), nor a nested one of the new agent's.
    public static func replaces(_ e: HookEvent, _ s: LiveStatus, shell: Int32) -> Bool {
        guard e.event == "SessionStart", !e.isSubSession, !StatusReducer.accepts(s, e), let old = s.agentPid, let pid = e.agentPid,
              kill(old, 0) != 0, errno == ESRCH else { return false }
        let above = sequence(first: pid) { ProcessInspector.parent(of: $0) }.dropFirst().prefix(16).prefix { $0 > 1 }
        // What runs in tmux is below its server, not the shell.
        guard let end = above.firstIndex(where: { $0 == shell || ProcessInspector.executablePath(pid: $0)?.hasSuffix("/tmux") == true }) else { return false }
        return !above[..<end].contains { ProcessInspector.agent(pid: $0) == e.agent }
    }

    /// Past the shells and wrappers in between (`codex` ← `node codex.js` ← `zsh -c` ← `claude`).
    static func runs(_ pid: Int32, below agent: AgentKind, parent: (Int32) -> Int32? = { ProcessInspector.parent(of: $0) },
                     kind: (Int32) -> AgentKind? = { ProcessInspector.agent(pid: $0) }) -> Bool {
        var pid = pid
        for _ in 0..<16 {
            guard let up = parent(pid), up > 1 else { return false }
            if kind(up) == agent { return true }
            pid = up
        }
        return false
    }
}
