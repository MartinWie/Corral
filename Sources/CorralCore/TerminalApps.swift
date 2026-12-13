import Foundation

/// Something that runs in a terminal, started from the sidebar's Applications button, the Session menu
/// or its shortcut (Settings › Applications). Agents start as their agent (hooks, resume); anything
/// else runs its command in a shell, which stays when it quits.
public struct TerminalApp: Codable, Equatable, Identifiable, Sendable {
    /// "claude", "vim"… for the ones Corral ships, a UUID string for the user's.
    public var id: String
    public var name: String
    public var command: String
    /// "builtin:<name>", "symbol:<SF Symbol>", "image:<file in the icons folder>" or "text:<emoji>".
    public var icon: String
    public var agent: AgentKind? {
        get { extendedAgent ?? legacyAgent }
        set {
            legacyAgent = newValue == .codex ? nil : newValue
            extendedAgent = newValue == .codex ? .codex : nil
        }
    }
    private var legacyAgent: AgentKind?
    private var extendedAgent: AgentKind?
    private enum CodingKeys: String, CodingKey {
        case legacyAgent = "agent", extendedAgent
        case id, name, command, icon, directory, tag
    }
    /// Optional working directory, instead of the normal session defaults.
    public var directory: String?
    /// Its menu item's tag: what its shortcut is stored under, so it stays with the app across renames.
    public var tag: Int

    public init(id: String = UUID().uuidString, name: String, command: String, icon: String,
                agent: AgentKind? = nil, tag: Int, directory: String? = nil) {
        self.id = id
        self.name = name
        self.command = command
        self.icon = icon
        self.tag = tag
        self.agent = agent
        self.directory = directory
    }

    static let codex = TerminalApp(id: "codex", name: "Codex", command: "codex", icon: "symbol:curlybraces", agent: .codex, tag: -7)

    static func migratingCodex(in saved: [TerminalApp]) -> [TerminalApp] {
        var apps = saved
        if let i = apps.firstIndex(where: { $0.id == codex.id }) {
            apps[i].agent = .codex
            apps[i].tag = codex.tag
            if apps[i].icon == "symbol:terminal" { apps[i].icon = codex.icon }
        } else if apps.count < maxApps {
            apps.append(codex)
        }
        return apps
    }

    public static let defaults: [TerminalApp] = [
        TerminalApp(id: "claude", name: "Claude Code", command: "claude", icon: "builtin:claude", agent: .claude, tag: 1),
        TerminalApp(id: "pi", name: "PI", command: "pi", icon: "builtin:pi", agent: .pi, tag: 2),
        TerminalApp(id: "opencode", name: "OpenCode", command: "opencode", icon: "builtin:opencode", agent: .opencode, tag: 3),
        codex,
        TerminalApp(id: "vim", name: "Vim", command: "vim", icon: "builtin:vim", tag: 4),
        TerminalApp(id: "nvim", name: "Neovim", command: "nvim", icon: "builtin:nvim", tag: 5),
        TerminalApp(id: "grok", name: "Grok", command: "grok", icon: "builtin:grok", tag: 6),
    ]

    public static let maxApps = 64

    /// The program its command runs, as a resume report names it (`AppSettings.resumePrograms`). Nil for
    /// agents and for a path, which resume never trusts.
    public static func program(of command: String) -> String? {
        guard let first = command.split(whereSeparator: \.isWhitespace).first.map(String.init), !first.contains("/") else { return nil }
        return first
    }

    public var program: String? { agent == nil ? Self.program(of: command) : nil }
}

extension [TerminalApp] {
    /// Past the defaults' too: one of them restored later keeps its own.
    public var nextTag: Int { Swift.max(map(\.tag).max() ?? 0, TerminalApp.defaults.map(\.tag).max() ?? 0) + 1 }
}
