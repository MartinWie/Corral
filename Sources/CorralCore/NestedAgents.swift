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
