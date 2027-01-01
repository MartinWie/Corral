import Foundation

/// Runtime state of an open session (not persisted).
public struct LiveStatus: Equatable, Sendable {
    public var agent: AgentKind = .shell
    public var phase: Phase = .idle
    /// Finished or blocked while the user was looking elsewhere.
    public var unread = false
    public var agentSessionId: String?
    /// The agent process whose hooks drive this session (`HookEvent.agentPid`): a new conversation id
    /// from it is this session going on, one from another process a nested run.
    public var agentPid: Int32?
    /// Directory the agent session started in; resume must run there.
    public var agentCwd: String?
    public var title: String?
    /// `title` is an agent's: set while one runs, or wearing an agent's status mark ("✳ …") when it
    /// arrives just before the agent is detected. A shell's titles (the directory, the command line)
    /// never name an agent session.
    public var titleFromAgent = false
    public var cwd: String?
    public var since = Date()
    /// Agent integration hooks reported for this session; terminal heuristics then stay quiet.
    public var hooksSeen = false
    /// Counts the agent's turns: a look at the screen scheduled in an earlier one is void.
    public var turn = 0
    /// A restored session's phase from before the restart (`SessionRecord.lastActivity`): the resume's
    /// SessionStart shows it instead of going idle; anything else the agent does ends it.
    public fileprivate(set) var restored: Phase?

    public init() {}

    /// Shows what the session did before a restart.
    public mutating func restore(_ activity: Activity, detail: String? = nil) {
        phase = Phase(activity, detail: detail)
        restored = phase
    }

    // What `phase` says, for whoever only shows it.
    public var activity: Activity { phase.activity }
    /// Short reason, e.g. the permission prompt's text.
    public var detail: String? { phase.detail }
    public var prompt: Prompt? { if case .needsInput(let p, _) = phase { p } else { nil } }
    /// What other Claude agents ask meanwhile: each comes up once those before it are answered.
    public var waiting: [Prompt] { if case .needsInput(_, let others) = phase { others } else { [] } }
    var open: [Prompt] { (prompt.map { [$0] } ?? []) + waiting }
    /// What the session waits for while `needsInput`.
    public var need: Need { prompt?.kind == .permission ? .permission : .input }
    /// The turn is over but commands it started still run: at its prompt, and going on once they end.
    public var inBackground: Bool { phase == .working(.background) }
    public var isCompacting: Bool { if case .working(.compacting) = phase { true } else { false } }
}

/// What a session is doing, each state with what only it has: nothing of an old prompt or error outlives it.
public enum Phase: Equatable, Sendable {
    case idle
    case working(Work)
    case needsInput(Prompt, then: [Prompt] = [])
    case done(String?)
    case error(String?)
    case exited

    /// Where a `/compact` returns to.
    public enum Rest: Equatable, Sendable {
        case idle, done(String?), error(String?)

        init(_ phase: Phase) {
            switch phase {
            case .done(let d): self = .done(d)
            case .error(let d): self = .error(d)
            default: self = .idle
            }
        }

        var phase: Phase {
            switch self {
            case .idle: .idle
            case .done(let d): .done(d)
            case .error(let d): .error(d)
            }
        }
    }

    public enum Work: Equatable, Sendable {
        /// A turn, or a program; with what it says it does.
        case turn(String?)
        /// Commands (`Signal.backgroundCommands`) or subagents a finished turn left running.
        case background
        /// `/compact` between turns: its SessionStart returns to what was before, as no Stop follows.
        case compacting(Rest)
    }

    /// At work, with nothing to say about it.
    public static let busy = Phase.working(.turn(nil))

    public init(_ activity: Activity, detail: String? = nil) {
        switch activity {
        case .idle: self = .idle
        case .working: self = .working(.turn(detail))
        case .needsInput: self = .needsInput(Prompt(.input, detail))
        case .done: self = .done(detail)
        case .error: self = .error(detail)
        case .exited: self = .exited
        }
    }

    public var activity: Activity {
        switch self {
        case .idle: .idle
        case .working: .working
        case .needsInput: .needsInput
        case .done: .done
        case .error: .error
        case .exited: .exited
        }
    }

    public var detail: String? {
        switch self {
        case .working(.turn(let d)), .done(let d), .error(let d): d
        case .working(.background): "Background command"
        case .needsInput(let p, _): p.text
        case .working(.compacting), .idle, .exited: nil
        }
    }
}

/// What a session asks.
public struct Prompt: Equatable, Sendable {
    /// `trust`: Claude's question about a folder it hasn't worked in, before any hook.
    public enum Kind: Equatable, Sendable { case permission, input, trust }

    public var kind: Kind
    public var text: String?
    /// A Claude PermissionRequest prompt (new for every one): what a notification's Allow / Deny may
    /// answer. Nil for prompts known only from heuristics or Claude's generic notice.
    public var id: UUID?
    /// Which call it is about (`HookEvent.call`): another tool or subagent finishing meanwhile doesn't
    /// answer it.
    public var call: String?
    /// The Claude subagent that asks (`HookEvent.subagent`); nil: the session's own agent.
    public var subagent: String?
    /// The tool's input as JSON (`HookEvent.toolInput`).
    public var input: String?

    public static let trustText = "Trust this folder?"

    public init(_ kind: Kind, _ text: String?, id: UUID? = nil, call: String? = nil, subagent: String? = nil, input: String? = nil) {
        self.kind = kind
        self.text = text
        self.id = id
        self.call = call
        self.subagent = subagent
        self.input = input
    }
}

/// Why a session needs the user: an agent asking to use a tool, or anything else that waits on them
/// (a question, a plan to review, a prompt).
public enum Need: Equatable, Sendable { case permission, input }

/// Everything that can change a session's status: integration hooks and terminal signals.
public enum Signal: Equatable, Sendable {
    case hook(HookEvent)
    case terminalTitle(String)
    case pwd(String)
    case desktopNotification(title: String, body: String)
    /// Claude's folder trust question is on screen.
    case trustPrompt
    case bell
    case progress(ProgressState)
    case commandFinished(exitCode: Int?, seconds: Double)
    case foregroundProcess(AgentKind)
    case processExited
    /// User answered in the terminal (Return or a menu digit).
    case userSubmitted
    /// User pressed Escape, which dismisses an agent's prompt.
    case userCancelled
    /// Session became visible and focused.
    case viewed
    /// State of the Claude background job this session is attached to (`claude attach`).
    case backgroundJob(Activity, detail: String?)
    /// The turn ended with commands still running in the background: Claude goes on once they end.
    case backgroundCommands
    /// The user stopped the agent's turn (Esc, Ctrl-C), which Claude reports with no hook.
    case interrupted

    public enum ProgressState: Equatable, Sendable { case active, removed, error }
}

/// Hook payload normalized across Claude Code, OpenCode and PI.
public struct HookEvent: Codable, Equatable, Sendable {
    public var agent: AgentKind
    public var event: String
    public var sessionId: String?
    public var cwd: String?
    public var title: String?
    public var message: String?
    public var notificationType: String?
    public var status: String?
    /// Claude SessionStart source: startup, resume, clear, compact.
    public var source: String?
    /// Claude PreCompact trigger: manual (`/compact`), auto, idle.
    public var trigger: String?
    /// Claude PermissionRequest and PostToolUse tool (AskUserQuestion and ExitPlanMode ask, they don't
    /// need permission).
    public var tool: String?
    /// Claude PermissionRequest: the tool's input as JSON, for whoever answers through `corral`.
    public var toolInput: String?
    /// Claude Stop: the turn's closing message.
    public var lastMessage: String?
    /// Claude and Codex: the conversation's transcript file.
    public var transcriptPath: String?
    /// The agent process that ran the hook (corral-hook's nearest ancestor that isn't a shell).
    public var agentPid: Int32?
    public var isSubSession: Bool
    /// Claude: the subagent the hook is about; nil for the session's own agent.
    public var subagent: String?
    /// Claude: subagents this says have ended (`TaskStop`, or the notice that starts a turn).
    public var endedAgents: [String]?
    /// Claude Stop: the subagents still at work; nil when it doesn't say.
    public var runningAgents: [String]?
    /// Agent exit status (`CorralAgentExit`, sent by the direct launch script).
    public var exitCode: Int?
    /// `ProgramResume.event`: the command a program reported (nil: it cleared it).
    public var resume: ProgramResume.Command?

    /// Tells one tool call from another; a question's input changes with its answer, so it goes by the tool.
    var call: String? {
        tool.map { StatusReducer.askingTools.contains($0) ? $0 : "\($0) \(toolInput ?? "")" }
    }

    public init(agent: AgentKind, event: String, sessionId: String? = nil, cwd: String? = nil,
                title: String? = nil, message: String? = nil, notificationType: String? = nil,
                status: String? = nil, source: String? = nil, trigger: String? = nil, tool: String? = nil,
                isSubSession: Bool = false, exitCode: Int? = nil) {
        self.agent = agent
        self.event = event
        self.sessionId = sessionId
        self.cwd = cwd
        self.title = title
        self.message = message
        self.notificationType = notificationType
        self.status = status
        self.source = source
        self.trigger = trigger
        self.tool = tool
        self.isSubSession = isSubSession
        self.exitCode = exitCode
    }
}

public enum StatusReducer {
    /// Long-running shell commands get a "done" marker; quick ones do not.
    public static let shellCommandThreshold: Double = 10

    /// Applies a signal. `focused` = session is visible in a key window right now.
    public static func reduce(_ s: inout LiveStatus, _ signal: Signal, focused: Bool, now: Date = Date()) {
        let before = s.activity
        switch signal {
        case .hook(let e) where e.event == AgentLaunch.exitEvent:
            // Reported by Corral's own launch script, not an agent integration: same outcome as the
            // terminal noticing the agent quit, and it must not switch terminal heuristics off.
            agentQuit(&s)
        case .hook(let e) where e.event == ProgramStatus.event:
            programStatus(&s, e, focused: focused)
        case .hook(let e):
            guard accepts(s, e) else { break }
            let known = s.hooksSeen
            s.hooksSeen = true
            applyHook(&s, e, known: known, focused: focused)
        case .terminalTitle(let t):
            let clean = cleanTitle(t)
            if !clean.isEmpty {
                s.title = clean
                s.titleFromAgent = s.agent != .shell || clean != t.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        case .pwd(let p):
            if let p = HookWire.cleanPath(p) { s.cwd = p }
        case .desktopNotification(_, let body):
            // Without hooks, an agent's terminal notification is the best "needs you" signal we get.
            // Claude's idle notice ("Claude is waiting for your input") only says the turn is over,
            // also while its background shells run: done, not a question.
            if !s.hooksSeen && s.agent != .shell {
                if isIdleNotice(body) {
                    if s.activity != .needsInput { finish(&s, focused: focused) }
                } else {
                    let permission = body.range(of: "permission", options: .caseInsensitive) != nil
                    s.phase = .needsInput(Prompt(permission ? .permission : .input, body.isEmpty ? nil : body))
                }
            }
            if !focused { s.unread = true }
        case .trustPrompt:
            guard !s.hooksSeen, s.agent == .claude else { break }
            block(&s, Prompt(.trust, Prompt.trustText), focused: focused)
        case .bell:
            if !focused { s.unread = true }
            if !s.hooksSeen, s.agent != .shell, s.activity == .working { s.phase = .needsInput(Prompt(.input, nil)) }
        case .progress(let p):
            guard !s.hooksSeen else { break }
            switch p {
            // Repeated while it runs: what a program said it does stays.
            case .active: if s.activity != .working { s.phase = .busy }
            case .error: if s.activity != .error { s.phase = .error(nil) }
            case .removed: if s.activity == .working { finish(&s, focused: focused) }
            }
        case .commandFinished(let code, let seconds):
            guard s.agent == .shell else { break }
            if let code, code != 0, seconds >= shellCommandThreshold {
                failed(&s, "exit \(code)", focused: focused)
            } else if seconds >= shellCommandThreshold {
                finish(&s, focused: focused)
            } else if s.activity == .working {
                s.phase = .idle
            }
        case .foregroundProcess(let kind):
            if kind == .shell {
                // Agent quit without telling us (OpenCode/PI have no exit hook).
                agentQuit(&s)
            } else if s.agent != kind {
                s.agent = kind
                s.phase = .idle
                s.agentSessionId = nil
                s.agentCwd = nil
                // The new agent may not have an integration installed.
                s.hooksSeen = false
            }
        case .processExited:
            s.phase = .exited
        case .userSubmitted:
            // Answering a permission prompt: assume the agent continues until a hook says otherwise.
            if let prompt = s.prompt {
                // A question may have more to ask: with others waiting, its hook says when it is through.
                if !s.waiting.isEmpty, askingTools.contains(prompt.call ?? "") { break }
                if !drop(&s, focused: focused, { $0 == prompt }) { s.phase = .busy }
            } else if s.agent == .shell, s.activity == .done || s.activity == .error {
                // The next command: its own end (if long) is news again.
                s.phase = .idle
            } else if s.agent != .shell, s.activity == .done || s.activity == .idle, !s.hooksSeen {
                s.turn &+= 1
                s.phase = .busy
            }
        case .userCancelled:
            switch s.phase {
            case .needsInput(let prompt, _): if !drop(&s, focused: focused, { $0 == prompt }) { s.phase = .idle }
            // Esc stops a `/compact`: no SessionStart follows.
            case .working(.compacting(let rest)): s.phase = rest.phase
            default: break
            }
        case .viewed:
            s.unread = false
        case .backgroundCommands:
            if drop(&s, focused: focused, { $0.subagent == nil }) { break }
            s.phase = .working(.background)
            s.unread = false
        case .interrupted:
            // The user is at the prompt: nothing to announce.
            if s.activity == .working { s.phase = .idle }
        case .backgroundJob(let activity, let detail):
            // Hooks report turns; once one ended, only the job knows when its scripts are done.
            guard !s.hooksSeen || s.inBackground, s.activity != activity else { break }
            s.phase = Phase(activity, detail: activity == .needsInput ? detail : nil)
            if !focused, activity == .needsInput || activity == .done || activity == .error { s.unread = true }
        }
        if s.activity != before { s.since = now }
    }

    /// Session-lifecycle events that legitimately switch the terminal to another agent session.
    static let sessionSwitchSources: Set<String> = ["resume", "clear", "compact"]

    /// Rejects events from a different session of the same agent while one is active, e.g. a
    /// nested `claude -p` run by the agent's own Bash tool, which inherits CORRAL_SURFACE_ID.
    public static func accepts(_ s: LiveStatus, _ e: HookEvent) -> Bool {
        if e.isSubSession { return false }
        // Only Claude gets nested runs in practice (`claude -p` from Bash, skills). OpenCode and PI
        // switch sessions inside one process (/sessions, /new), so their events always apply.
        guard s.agent == e.agent, e.agent == .claude || e.agent == .codex, let current = s.agentSessionId,
              let incoming = e.sessionId, !incoming.isEmpty, incoming != current else { return true }
        // Its own agent process in a new conversation (a summary continues without SessionStart): follow.
        // The pid is learned only from hooks already accepted, so a nested run can't claim it.
        if let pid = e.agentPid, pid == s.agentPid { return true }
        // Another or unknown process: only a new agent in this terminal starting (resume, clear) takes over.
        return e.event == "SessionStart" && (sessionSwitchSources.contains(e.source ?? "") || (e.agent == .codex && (e.source == "fork" || e.source == "startup")))
    }

    /// `known`: its hooks reported before, so "working" isn't a guess from the terminal.
    private static func applyHook(_ s: inout LiveStatus, _ e: HookEvent, known: Bool, focused: Bool) {
        if e.agent != .shell, s.agent != e.agent {
            s.agent = e.agent
            // Never carry the previous agent's session over to the new one.
            s.agentSessionId = nil
            s.agentCwd = nil
        }
        if let pid = e.agentPid, e.agent == .claude || e.agent == .codex { s.agentPid = pid }
        if let sid = e.sessionId, !sid.isEmpty {
            if sid != s.agentSessionId || s.agentCwd == nil { s.agentCwd = e.cwd ?? s.agentCwd ?? s.cwd }
            s.agentSessionId = sid
        }
        if let cwd = e.cwd, !cwd.isEmpty { s.cwd = cwd }
        if let t = e.title, !t.isEmpty { s.title = t }
        let restored = s.restored
        s.restored = nil

        switch (e.agent, e.event) {
        // Claude Code
        case (.claude, "SessionStart"), (.codex, "SessionStart"):
            if e.source == "compact" {
                // Any other compaction changed nothing: mid-turn it's part of the work, and an idle session
                // (compacted before its prompt cache expires) keeps what it shows.
                if case .working(.compacting(let rest)) = s.phase { s.phase = rest.phase }
            } else {
                s.phase = (e.source == "resume" ? restored : nil) ?? .idle
            }
        case (.claude, "PreCompact") where e.trigger == "manual":
            // `/compact` runs between turns (typed during one, it waits for the turn to end), so
            // "working" here is only its own UserPromptSubmit, and the user typing it is at the
            // prompt (any earlier question is gone).
            if !s.isCompacting { s.phase = .working(.compacting(Phase.Rest(s.phase))) }
        case (.claude, "PreCompact"):
            break
        case (.claude, "PostToolUse"), (.claude, "PostToolUseFailure"):
            // Allowed, then failed: Claude goes on. Any other failure says nothing new.
            if s.prompt == nil, e.event == "PostToolUseFailure" { break }
            // A call without its tool (a payload too big to pass on) may be the one asked about.
            let alone = s.waiting.isEmpty
            if drop(&s, focused: focused, { p in
                ended(p, e) || p.call == nil || (e.call == nil ? alone : p.call == e.call && p.subagent == e.subagent)
            }) { break }
            s.phase = .busy
            s.unread = false
        // All calls of one answer have a result, denied ones too (those get no hook of their own). Only the
        // agent that asked: others go on while a subagent's prompt is up. Without its payload it could be any.
        case (.claude, "PostToolBatch"):
            guard e.sessionId != nil, s.prompt != nil,
                  !drop(&s, focused: focused, { $0.call != nil && $0.subagent == e.subagent }) else { break }
            s.phase = .busy
            s.unread = false
        case (.claude, "UserPromptSubmit"):
            // Also Claude's own, when a background subagent ends: others may still ask.
            s.turn &+= 1
            if drop(&s, focused: focused, { $0.subagent == nil || ended($0, e) }) { break }
            s.phase = .busy
            s.unread = false
        case (.codex, "UserPromptSubmit"), (.codex, "PostToolUse"):
            if e.event == "UserPromptSubmit" { s.turn &+= 1 }
            s.phase = .busy
            s.unread = false
        case (.codex, "Interrupt"):
            s.phase = .idle
        case (.codex, "PermissionRequest"):
            block(&s, Prompt(.permission, e.message ?? "Permission needed", input: e.toolInput), focused: focused)
        case (.claude, "PermissionRequest"):
            let asks = askingTools.contains(e.tool ?? "")
            let prompt = Prompt(asks ? .input : .permission, e.message ?? "Permission needed",
                                id: !asks && e.tool != nil ? UUID() : nil, call: e.call, subagent: e.subagent, input: e.toolInput)
            // Claude shows one at a time, the first first. Of one agent only the newest is known to be open.
            var open = s.open.filter { $0.call != nil }
            if let i = open.firstIndex(where: { $0.subagent == prompt.subagent }) { open[i] = prompt } else { open.append(prompt) }
            s.phase = .needsInput(open[0], then: Array(open.dropFirst()))
            s.unread = !focused
        case (.claude, "Notification"):
            switch e.notificationType ?? "" {
            case "idle_prompt":
                if s.activity != .needsInput { finish(&s, focused: focused) }
            case "auth_success":
                break
            default:
                // Claude's own notice follows PermissionRequest a few seconds later: keep the
                // request's details ("Bash: git push") over its generic text.
                if s.prompt?.text != nil { break }
                let permission = e.notificationType == "permission_prompt"
                block(&s, Prompt(permission ? .permission : .input, e.message ?? "Needs input"), focused: focused)
            }
        // Background subagents go on after the turn, and so do their prompts.
        case (.claude, "Stop"), (.codex, "Stop"):
            if drop(&s, focused: focused, { over($0, atStop: e) }) { break }
            // Claude goes on by itself once they report.
            if e.runningAgents?.isEmpty == false { s.phase = .working(.background); s.unread = false } else { finish(&s, focused: focused) }
        case (.claude, "StopFailure"):
            if !drop(&s, focused: focused, { over($0, atStop: e) }) { failed(&s, e.message, focused: focused) }
        case (.claude, "SessionEnd"), (.codex, "SessionEnd"):
            agentQuit(&s)

        // OpenCode plugin events
        case (.opencode, "session.status"):
            switch e.status {
            case "busy", "retry":
                if !known || s.activity != .working { s.turn &+= 1 }
                s.phase = .busy
            case "idle": if s.activity == .working { finish(&s, focused: focused) }
            default: break
            }
        case (.opencode, "session.idle"):
            // Follows a failed turn's error too: that stays.
            if s.activity != .needsInput, s.activity != .error { finish(&s, focused: focused) }
        case (.opencode, "permission.asked"), (.opencode, "permission.updated"):
            block(&s, Prompt(.permission, e.message ?? "Permission needed"), focused: focused)
        case (.opencode, "question.asked"):
            block(&s, Prompt(.input, e.message ?? "Question"), focused: focused)
        case (.opencode, "permission.replied"), (.opencode, "question.replied"):
            s.phase = .busy
        // The user stopped it (plugins before this app's still send that); the idle that follows ends the turn.
        case (.opencode, "session.error") where openCodeAborts.contains(e.message ?? ""):
            break
        case (.opencode, "session.error"):
            failed(&s, e.message, focused: focused)
        case (.opencode, "exit"), (.pi, "session_shutdown"):
            agentQuit(&s)

        // PI extension events
        case (.pi, "session_start"):
            if s.activity == .exited || s.activity == .error { s.phase = .idle }
        case (.pi, "agent_start"), (.pi, "turn_start"), (.pi, "tool_call"):
            if e.event == "agent_start" { s.turn &+= 1 }
            s.phase = .working(.turn(e.event == "agent_start" ? e.message : nil))
        case (.pi, "agent_end") where e.status == "error":
            failed(&s, e.message, focused: focused)
        case (.pi, "agent_end"):
            finish(&s, focused: focused)
        case (.pi, "needs_input"):
            block(&s, Prompt(.input, e.message ?? "Needs input"), focused: focused)

        default:
            break
        }
    }

    /// An agent's "turn finished, your move" notice, as opposed to a question or permission prompt.
    public static func isIdleNotice(_ body: String) -> Bool {
        body.range(of: "waiting for your input", options: .caseInsensitive) != nil
    }

    /// Back at the shell: the agent is gone, its session id stays for resume.
    private static func agentQuit(_ s: inout LiveStatus) {
        guard s.agent != .shell else { return }
        s.agent = .shell
        s.phase = .idle
        s.hooksSeen = false
    }

    /// OSC 7501, forwarded by the session server: what a program in a shell says. A session running an
    /// agent goes by the agent's own signals.
    private static func programStatus(_ s: inout LiveStatus, _ e: HookEvent, focused: Bool) {
        guard s.agent == .shell else { return }
        switch e.status {
        case "working":
            s.phase = .working(.turn(e.message))
        case "blocked":
            let fallback = e.notificationType == "permission" ? "Asks permission" : e.notificationType == "auth" ? "Needs a login" : "Has a question"
            block(&s, Prompt(e.notificationType == "permission" ? .permission : .input, e.message ?? fallback), focused: focused)
        case "done":
            finish(&s, e.message, focused: focused)
        case "error":
            failed(&s, e.message, focused: focused)
        default:
            s.phase = .idle
        }
    }

    static let openCodeAborts: Set<String> = ["MessageAbortedError", "Aborted", "The operation was aborted.", "This operation was aborted"]
    /// PermissionRequest tools that put a question to the user rather than ask to act.
    static let askingTools: Set<String> = ["AskUserQuestion", "ExitPlanMode"]

    /// Takes the open prompts that are `over` away; the next one comes up. False when none is left: the caller says what follows.
    private static func drop(_ s: inout LiveStatus, focused: Bool, _ over: (Prompt) -> Bool) -> Bool {
        let left = s.open.filter { !over($0) }
        guard let next = left.first else { return false }
        if next != s.prompt { s.unread = !focused }
        s.phase = .needsInput(next, then: Array(left.dropFirst()))
        return true
    }

    private static func ended(_ p: Prompt, _ e: HookEvent) -> Bool {
        p.subagent.map { e.endedAgents?.contains($0) == true } ?? false
    }

    private static func over(_ p: Prompt, atStop e: HookEvent) -> Bool {
        guard let agent = p.subagent else { return true }
        return e.runningAgents.map { !$0.contains(agent) } ?? false
    }

    private static func block(_ s: inout LiveStatus, _ prompt: Prompt, focused: Bool) {
        s.phase = .needsInput(prompt)
        // Needs-input always counts as unread until the user looks at it.
        s.unread = !focused
    }

    private static func finish(_ s: inout LiveStatus, _ detail: String? = nil, focused: Bool) {
        s.phase = .done(detail)
        if !focused { s.unread = true }
    }

    private static func failed(_ s: inout LiveStatus, _ detail: String?, focused: Bool) {
        s.phase = .error(detail)
        if !focused { s.unread = true }
    }

    /// Strips spinner glyphs and status prefixes agents put into the terminal title.
    public static func cleanTitle(_ raw: String) -> String {
        var t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let decorations = CharacterSet(charactersIn: "✳✻✽✶✢·*⠁⠂⠄⡀⢀⠠⠐⠈⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏◐◓◑◒●○•")
        while let first = t.unicodeScalars.first, decorations.contains(first) || first == " " {
            t.removeFirst()
        }
        return t
    }
}

/// Maps a process to the agent it runs. `path` = executable path, `args` = argv.
public enum AgentDetector {
    public static func detect(path: String, args: [String]) -> AgentKind? {
        let exe = (path as NSString).lastPathComponent.lowercased()
        if exe == "claude" || path.contains("/claude/versions/") { return .claude }
        if exe == "opencode" || path.contains("/.opencode/") { return .opencode }
        if exe == "codex" || exe == "codex-aarch64-apple-darwin" || exe == "codex-x86_64-apple-darwin" { return .codex }
        if exe == "pi" { return .pi }
        if exe == "node" || exe == "bun" || exe == "deno" {
            for arg in args.dropFirst().prefix(3) {
                let base = (arg as NSString).lastPathComponent.lowercased()
                if base == "codex" || arg.hasSuffix("/@openai/codex/bin/codex.js") { return .codex }
                if base == "pi" || arg.contains("pi-coding-agent") { return .pi }
                if base == "opencode" || arg.contains("opencode-ai") { return .opencode }
                if base == "claude" || arg.contains("@anthropic-ai/claude-code") { return .claude }
            }
        }
        let shells: Set<String> = ["zsh", "-zsh", "bash", "-bash", "fish", "-fish", "sh", "dash", "ash", "nu", "login"]
        if shells.contains(exe) { return .shell }
        return nil
    }
}

/// Claude ends a turn stopped with Esc / Ctrl-C without a Stop hook; its notice on screen is the sign.
public enum ClaudeInterrupt {
    /// When to look after the key (it redraws within a moment).
    public static let checks: [TimeInterval] = [0.3, 1, 2]

    /// The notice near the bottom of the screen (older ones scroll up).
    public static func shown(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n").suffix(15)
        return lines.contains { $0.contains("Interrupted") && $0.contains("What should Claude do") }
    }

    /// Keys that may stop a working turn: Esc (also kitty-encoded) or Ctrl-C.
    public static func mayStop(_ bytes: Data) -> Bool {
        bytes == Data([0x1b]) || bytes == Data("\u{1b}[27u".utf8) || bytes == Data("\u{1b}[27;1u".utf8)
            || bytes.contains(0x03) || bytes == Data("\u{1b}[99;5u".utf8)
    }
}
