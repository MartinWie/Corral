import Foundation

/// Program running in a session's terminal.
public enum AgentKind: String, Codable, CaseIterable, Sendable {
    case shell, claude, opencode, pi, codex

    public var displayName: String {
        switch self {
        case .shell: return "Shell"
        case .claude: return "Claude Code"
        case .opencode: return "OpenCode"
        case .codex: return "Codex"
        case .pi: return "PI"
        }
    }

    /// Command that starts the agent in a new session's terminal (see `AgentLaunch`).
    public var launchCommand: String? {
        switch self {
        case .shell: return nil
        case .claude: return "claude"
        case .opencode: return "opencode"
        case .codex: return "codex"
        case .pi: return "pi"
        }
    }

    /// The command line that starts the agent: on `model`, with `extra` arguments and a first prompt.
    public func startInput(sessionId: String? = nil, model: String? = nil, prompt: String? = nil,
                           extra: [String] = []) -> String? {
        guard var command = launchCommand else { return nil }
        if self == .claude, let sessionId { command += " --session-id \(shellQuote(sessionId))" }
        if let model, !model.isEmpty { command += " --model \(shellQuote(model))" }
        for arg in extra { command += " \(shellQuote(arg))" }
        if let prompt, !prompt.isEmpty { command += promptArgument(prompt) }
        return command
    }

    private func promptArgument(_ prompt: String) -> String {
        // A prompt starting with "-" (a list) must not read as an option.
        if self == .codex { return " -- \(shellQuote(prompt))" }
        let text = prompt.hasPrefix("-") ? " " + prompt : prompt
        return self == .opencode ? " --prompt=\(shellQuote(text))" : " \(shellQuote(text))"
    }

    /// Command that resumes an existing agent session; the terminal falls back to a shell when the
    /// agent exits.
    /// `prompt`: what it goes on with (a bot's next message).
    public func resumeCommand(sessionId: String, model: String? = nil, extra: [String] = [], prompt: String? = nil) -> String? {
        let base = resumeBase(sessionId: sessionId, model: model, extra: extra)
        guard let base, let prompt, !prompt.isEmpty else { return base }
        return base + promptArgument(prompt)
    }

    private func resumeBase(sessionId: String, model: String?, extra: [String]) -> String? {
        let id = shellQuote(sessionId)
        let on = (model.flatMap { $0.isEmpty ? nil : " --model \(shellQuote($0))" } ?? "")
            + extra.map { " " + shellQuote($0) }.joined()
        switch self {
        case .shell: return nil
        case .claude: return "claude --resume \(id)\(on)"
        case .opencode: return "opencode -s \(id)\(on)"
        case .codex: return "codex resume \(id)\(on)"
        case .pi: return "pi --session \(id)\(on)"
        }
    }
}

/// The three model slots `corral spawn --model` names, set per agent in Settings › Agents.
public enum ModelTier: String, Codable, CaseIterable, Sendable {
    case easy, medium, high

    public var title: String { rawValue.capitalized }
}

/// An agent's model per tier ("" = the agent's own default) and the tier new sessions start on.
public struct AgentModels: Codable, Equatable, Sendable {
    public var easy = ""
    public var medium = ""
    public var high = ""
    /// Tier for sessions started without one (menu, `corral spawn` without `--model`); nil = the agent decides.
    public var standard: ModelTier?

    public init(easy: String = "", medium: String = "", high: String = "", standard: ModelTier? = nil) {
        self.easy = easy
        self.medium = medium
        self.high = high
        self.standard = standard
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        easy = try c.decodeIfPresent(String.self, forKey: .easy) ?? ""
        medium = try c.decodeIfPresent(String.self, forKey: .medium) ?? ""
        high = try c.decodeIfPresent(String.self, forKey: .high) ?? ""
        standard = try? c.decodeIfPresent(ModelTier.self, forKey: .standard)
    }

    public subscript(tier: ModelTier) -> String {
        get {
            switch tier {
            case .easy: return easy
            case .medium: return medium
            case .high: return high
            }
        }
        set {
            switch tier {
            case .easy: easy = newValue
            case .medium: medium = newValue
            case .high: high = newValue
            }
        }
    }

    /// Until the user sets them: Claude Code's own aliases; the other agents name models per provider.
    public static func defaults(for agent: AgentKind) -> AgentModels {
        agent == .claude ? AgentModels(easy: "haiku", medium: "sonnet", high: "opus") : AgentModels()
    }
}

/// What a session is doing right now, as shown by the sidebar icon.
public enum Activity: String, Codable, Sendable {
    /// Shell prompt or agent waiting for its first prompt.
    case idle
    case working
    /// Agent blocked on the user: permission prompt, question, elicitation.
    case needsInput
    /// Agent finished its turn and waits for the next prompt.
    case done
    case error
    /// Terminal process exited.
    case exited

    /// Higher sorts first when jumping to the next session that wants attention.
    public var attentionRank: Int {
        switch self {
        case .needsInput: return 3
        case .error: return 2
        case .done: return 1
        default: return 0
        }
    }
}

public struct SessionRecord: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    /// Name the user gave the session; wins over everything else.
    public var customName: String?
    /// Name set inside the agent (Claude's /rename, PI's session name); below `customName`. "" once
    /// synced while the conversation has none, nil before (`Workspace.setAgentName`).
    public var agentName: String?
    /// An automatic fallback from the first prompt of a local PI conversation.
    public var promptTitle: String?
    /// Latest title reported by the agent or terminal.
    public var autoTitle: String
    public var cwd: String
    /// Last agent seen in this session (kept after the agent exits so it can be resumed).
    public var agent: AgentKind {
        get { extendedAgent ?? legacyAgent }
        set {
            legacyAgent = newValue == .codex ? .shell : newValue
            extendedAgent = newValue == .codex ? .codex : nil
        }
    }
    private var legacyAgent: AgentKind = .shell
    private var extendedAgent: AgentKind?
    var requiresCodexMigration: Bool { legacyAgent == .codex }
    private enum CodingKeys: String, CodingKey {
        case legacyAgent = "agent", extendedAgent
        case id, customName, agentName, promptTitle, autoTitle, cwd, agentSessionId, agentCwd, bgJobId, model, extra, env
        case parent, spawned, unreported, lastActivity, lastUnread, lastDetail, lastHeld, serverHosted, host, hostInstance, agentRunning
        case createdAt, lastActiveAt, closedAt, lastFolder, app, resume, bot, fromBot
    }
    public var agentSessionId: String?
    /// Directory the agent session started in. Claude finds conversations by project
    /// directory, so resume runs here even if the shell has moved on.
    public var agentCwd: String?
    /// Claude background job this session is attached to (`claude attach`).
    public var bgJobId: String?
    /// Model the session was started on (a tier's or one named to `corral spawn`): resumes keep it.
    public var model: String?
    /// Agent arguments given to `corral spawn`: resumes pass them again.
    public var extra: [String]?
    /// Variables given to `corral spawn --env`, set again whenever the session's terminal starts.
    public var env: [String: String]?
    /// Session that started this one through `corral spawn`; it hears about this one's prompts and end.
    public var parent: UUID?
    /// Started by a bot's session, or one started there: it stays so when that session's record goes.
    public var fromBot: Bool?
    /// Started through `corral spawn` (by a session or a script): what auto-close and quiet notifications apply to.
    public var spawned: Bool?
    /// How the session ended a turn ("done", "error", "exited") while nobody waited for it with
    /// `corral wait`: reported by the next wait, also after a restart.
    public var unreported: String?
    /// What the session showed when Corral quit (finished, failed or waiting, and not yet looked at):
    /// shown again after the restart until the session does something new.
    public var lastActivity: Activity?
    public var lastUnread: Bool?
    /// What it asked then.
    public var lastDetail: String?
    /// It was done but for commands it left running.
    public var lastHeld: Bool?
    /// Runs in the session server (`corral-server`), not in the app: survives Corral quitting, and the
    /// next launch attaches to it instead of resuming.
    public var serverHosted: Bool?
    /// Runs on that host (`AppSettings.hosts`) through its server; nil: this Mac. `cwd` is a path there.
    public var host: UUID?
    /// The host's server it was last seen running in (`HostInfo.instance`): another one there means
    /// the session ended with the old one (a crash, a reboot) instead of exiting.
    public var hostInstance: String?
    /// True while the agent process was running; decides whether restore resumes it.
    public var agentRunning: Bool
    public var createdAt: Date
    public var lastActiveAt: Date
    public var closedAt: Date?
    /// Folder the session sat in when it was closed, so reopening puts it back.
    public var lastFolder: UUID?
    /// The application it was started as (`TerminalApp.id`): its icon shows in the sidebar.
    public var app: String?
    /// What a program in this shell session reported to start it again (OSC 7577).
    public var resume: ProgramResume.Command?
    /// The bot answering through this session (`BotManager`).
    public var bot: UUID?

    public init(id: UUID = UUID(), cwd: String, agent: AgentKind = .shell, title: String = "",
                agentSessionId: String? = nil, now: Date = Date()) {
        self.id = id
        self.autoTitle = title
        self.cwd = cwd
        self.agentSessionId = agentSessionId
        self.agentRunning = agent != .shell
        self.createdAt = now
        self.lastActiveAt = now
        self.agent = agent
    }

    /// The search index's key for the agent conversation (Claude, OpenCode: session id; PI: session file).
    public static func transcriptKey(agent: AgentKind, id: String, host: UUID?) -> String {
        scopedKey("\(agent.rawValue):\(id)", host: host)
    }

    static func scopedKey(_ key: String, host: UUID?) -> String {
        host.map { "host:\($0.uuidString):\(key)" } ?? key
    }

    public var searchKey: String? {
        agentSessionId.map { Self.transcriptKey(agent: agent, id: $0, host: host) }
    }

    /// A name someone picked: the user's in Corral, else the one given inside the agent.
    public var givenName: String? {
        if let customName, !customName.isEmpty { return customName }
        if let agentName, !agentName.isEmpty { return agentName }
        return nil
    }

    public var displayTitle: String {
        if let givenName { return givenName }
        if let promptTitle { return promptTitle }
        if !autoTitle.isEmpty { return autoTitle }
        return cwd.pathLeaf
    }

    /// Whether a terminal title names this session. An agent's titles do. Once a session ran an agent,
    /// the shell around it doesn't: Ghostty's shell integration titles every prompt with the
    /// directory, which would rename the session "~/Documents/Code" as soon as the agent exits.
    public func takesTerminalTitle(fromAgent: Bool) -> Bool {
        fromAgent || agent == .shell
    }

    /// Agent command for a new terminal when this session is reopened or restored.
    public var restoreInput: String? { agentRunning ? reopenInput : nil }

    /// Working directory for a new terminal that runs `input`.
    public func launchDirectory(resuming: Bool) -> String {
        resuming ? (agentCwd ?? cwd) : cwd
    }

    /// Like `restoreInput` but also resumes an agent that already exited (explicit reopen).
    public var reopenInput: String? {
        if let job = bgJobId { return Self.attachOrResume(job: job, sessionId: agentSessionId) }
        guard let sid = agentSessionId else { return nil }
        return agent.resumeCommand(sessionId: sid, model: model, extra: extra ?? [])
    }

    /// Attach to a background job; after a reboot the job is gone, so restart it in the background first.
    /// `a || ! b || a` is `a || { b && a; }` without the braces: a job suspended (Ctrl-Z) inside a
    /// `{ }` group can't be resumed by the launch script, the agent would be lost.
    static func attachOrResume(job: String, sessionId: String?) -> String {
        let attach = "claude attach \(shellQuote(job))"
        guard let sid = sessionId else { return attach }
        return "\(attach) || ! claude --bg --resume \(shellQuote(sid)) || \(attach)"
    }
}

public struct Folder: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var expanded: Bool
    /// Default working directory for sessions created inside this folder.
    public var directory: String?
    /// Made by the `corral` command: removed again once auto-close has emptied it.
    public var auto: Bool?
    /// The session whose `corral spawn`s go here when they name no folder.
    public var owner: UUID?
    /// A folder `--folder` named for its owner: theirs (placed below them), but not where their
    /// spawns without a folder go (`spawnFolder`).
    public var named: Bool?
    /// New sessions in it start on that host (`AppSettings.hosts`).
    public var host: UUID?

    public init(id: UUID = UUID(), name: String, expanded: Bool = true, directory: String? = nil) {
        self.id = id
        self.name = name
        self.expanded = expanded
        self.directory = directory
    }
}

/// Defaults for new sessions of one agent kind ("default folder for agent sessions").
public struct AgentDefaults: Codable, Equatable, Sendable {
    /// Start directory, e.g. ~/Documents/Code.
    public var directory: String?
    /// Sidebar folder new sessions are placed in.
    public var folder: UUID?
    /// The saved server its shortcut starts it on (nil: this Mac).
    public var host: UUID?
    /// Its shortcut asks where (New Session…, narrowed to the agent).
    public var askWhere: Bool?

    public init(directory: String? = nil, folder: UUID? = nil, host: UUID? = nil, askWhere: Bool? = nil) {
        self.directory = directory
        self.folder = folder
        self.host = host
        self.askWhere = askWhere
    }

    public var isEmpty: Bool { directory == nil && folder == nil && host == nil && askWhere != true }
}

/// Sidebar order: sessions and (nestable) folders.
public indirect enum TreeItem: Codable, Equatable, Sendable {
    case session(UUID)
    case folder(UUID, [TreeItem])

    public var id: UUID {
        switch self {
        case .session(let id), .folder(let id, _): return id
        }
    }

    public var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }
}

public func shellQuote(_ s: String) -> String {
    let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./:=@%+,")
    // zsh expands a word starting with `=` (`=cmd` is cmd's path).
    if !s.isEmpty, !s.hasPrefix("="), s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

public extension String {
    /// `NSString.lastPathComponent` as a native Swift string. The bridged result (NSPathStore2)
    /// compares through Swift's slow normalizing path, which dominated sidebar refreshes.
    /// Works on UTF-8 bytes: a `/` followed by a combining mark is one Character in Swift, but
    /// still a separator for NSString.
    var pathLeaf: String {
        let u = utf8, slash = UInt8(ascii: "/")
        var end = u.endIndex
        while end != u.startIndex, u[u.index(before: end)] == slash { end = u.index(before: end) }
        if end == u.startIndex { return u.isEmpty ? "" : "/" }
        let start = u[..<end].lastIndex(of: slash).map { u.index(after: $0) } ?? u.startIndex
        return String(decoding: u[start..<end], as: UTF8.self)
    }
}
