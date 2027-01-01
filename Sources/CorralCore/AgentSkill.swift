import Foundation

/// The SKILL.md that teaches agents the `corral` command, and where it goes.
public enum AgentSkill {
    public static let name = "corral"

    public enum Target: String, CaseIterable, Sendable {
        case claudeCode = "claude", openCode = "opencode", pi, codex

        public var title: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .openCode: return "OpenCode"
            case .pi: return "PI"
            case .codex: return "Codex"
            }
        }

        /// The agent's skills folder. `claudeDir`: Claude's config folder when it isn't `~/.claude`.
        public func skillsFolder(home: URL, claudeDir: URL? = nil, piDir: URL? = nil) -> URL {
            switch self {
            case .claudeCode: return (claudeDir ?? home.appendingPathComponent(".claude")).appendingPathComponent("skills", isDirectory: true)
            case .pi: return (piDir ?? home.appendingPathComponent(".pi/agent")).appendingPathComponent("skills", isDirectory: true)
            case .codex: return home.appendingPathComponent(".agents/skills", isDirectory: true)
            case .openCode: return home.appendingPathComponent(".config/opencode/skills", isDirectory: true)
            }
        }
    }

    public struct InstallError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    static func file(in skills: URL) -> URL { skills.appendingPathComponent("\(name)/SKILL.md") }

    /// In the text, so another tool's skill of the same name is never taken for this one.
    public static let marker = "<!-- Written by the Corral app; reinstalled on updates. -->"

    static func isOurs(_ file: URL) -> Bool {
        (try? String(contentsOf: file, encoding: .utf8))?.contains(marker) == true
    }

    public static func isInstalled(_ target: Target, home: URL, claudeDir: URL? = nil, piDir: URL? = nil) -> Bool {
        isOurs(file(in: target.skillsFolder(home: home, claudeDir: claudeDir, piDir: piDir)))
    }

    /// Writes the skill into `skills` and points `~/.local/bin/corral` at `executable`. Returns SKILL.md.
    @discardableResult
    public static func install(into skills: URL, home: URL, executable: URL? = CommandLineLink.executable) throws -> URL {
        let file = file(in: skills)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: file.path) || isOurs(file) else {
            throw InstallError(message: "\(file.path) belongs to another skill named \(name).")
        }
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        for f in files { try Data(f.text.utf8).write(to: file.deletingLastPathComponent().appendingPathComponent(f.path), options: .atomic) }
        guard try CommandLineLink.ensure(home: home, executable: executable) else {
            throw InstallError(message: "The skill is in place, but the corral command couldn't be linked at "
                + "~/.local/bin/corral: something else is there, or Corral runs from a disk image. Move Corral to "
                + "Applications or remove that file, then install again.")
        }
        return file
    }

    /// `corral skill install [claude|opencode|pi|codex|FOLDER]`, from the command line (no login-shell lookup:
    /// CLAUDE_CONFIG_DIR is in the caller's environment).
    static func install(named target: String?, env: [String: String] = ProcessInfo.processInfo.environment,
                        home: URL = FileManager.default.homeDirectoryForCurrentUser,
                        support: URL = CorralPaths.support) throws -> URL {
        let name = target ?? Target.claudeCode.rawValue
        if let agent = Target(rawValue: name) {
            var environment = env
            environment["HOME"] = home.path
            return try SkillFolders.standard(environment, support: support).installCorralSkill(for: agent)
        }
        let folder = URL(fileURLWithPath: (name as NSString).expandingTildeInPath, isDirectory: true)
        return try install(into: folder, home: home)
    }

    /// At launch: installed copies follow the app's version of the text, and the link its location.
    public static func refreshInstalled(home: URL, claudeDir: URL? = nil, piDir: URL? = nil,
                                        executable: URL? = CommandLineLink.executable) {
        var installed = false
        for target in Target.allCases {
            let file = file(in: target.skillsFolder(home: home, claudeDir: claudeDir, piDir: piDir))
            guard isOurs(file) else { continue }
            installed = true
            for f in files {
                let url = file.deletingLastPathComponent().appendingPathComponent(f.path), text = Data(f.text.utf8)
                if (try? Data(contentsOf: url)) != text { try? text.write(to: url, options: .atomic) }
            }
        }
        let linked = (try? FileManager.default.destinationOfSymbolicLink(atPath: CommandLineLink.url(home: home).path)) != nil
        if installed || linked { _ = try? CommandLineLink.ensure(home: home, executable: executable) }
    }

    /// SKILL.md and what it points to, read only when needed.
    public static let files: [(path: String, text: String)] = [("SKILL.md", markdown), ("bots.md", bots)]

    /// Static on purpose: no paths, user names or other details of this Mac (agents send skill text
    /// to their model provider).
    public static let markdown = """
    ---
    name: \(name)
    description: Start, watch and steer other agent sessions in Corral.
    ---
    \(marker)

    `c=~/.local/bin/corral` (starts Corral if needed; missing or "control is off": the user fixes it in Corral › Settings › Agents). `$c help` lists all; `--json` on any command; ids shorten to a unique prefix.

    ```sh
    $c spawn --model easy|medium|high --cwd DIR --name "Fix login test" --folder "Job/Checks" "PROMPT"   # prints the id, returns at once
    $c wait [ID…] [--done] [--timeout S]   # blocks until one needs permission or input, is done, failed or gone
    $c approve ID | deny ID                # permission prompt of Claude Code or OpenCode, or Claude's folder trust question
    $c send ID "follow-up"                 # --raw 2: press keys only (menus)
    $c status ID | output ID [--screen] [--lines N] | list [--mine] [--host NAME] | rename ID NAME | close ID   # 40 lines by default
    $c hosts [retry NAME]                  # servers (Settings › Servers); spawn --host NAME --cwd /path/there runs on one
    $c folder list | move PATH ID… | collapse PATH | expand PATH | rename PATH NAME | delete PATH
    $c events [ID…] [--mine] [--json]      # every state change as a line, until interrupted (one watcher for many sessions)
    $c stats [ID]                          # Claude Code's tokens and flagged waste, if the user turned measuring on
    $c cp box:PATH DEST | cp FILE box:PATH | forward box 3000[:LOCAL]   # one file, never overwrites | a server's port, until interrupted; if the user allowed both
    $c trigger BOT NAME ["input"]          # wake one of the user's bots through a trigger made for it
    $c bot … | channel …                   # make, change and ask the user's bots and channels: read bots.md first
    $c report [--fail] "one-line result"   # when another session started you: once, before your final answer; at most 4000 characters
    ```

    - Spawn: the prompt must stand alone (goal, paths, what done looks like, what to report). Pick the cheapest tier that does the job, or name a model. `--trust` answers Claude's folder trust question with yes (only in a folder the user has their own session open in). `--prompt-file F`, `--agent claude|opencode|pi|codex` (default: your own agent), `--focus`, `--beside`/`--below` (on your card, next to you; `--target ID` on that session's card), agent arguments after `--` (kept for resumes). `--app NAME` starts an application from Settings › Applications instead of an agent. `--command CMD`, `--env KEY=VALUE`, the user's own applications and most agent arguments work only if the user allowed them (Settings › Agents › Requests that skip permission prompts); don't ask them to change it. Always fine: for Claude Code `--permission-mode plan`, `--append-system-prompt`, `--effort`; for Codex `--search`, `--image`, `--sandbox read-only|workspace-write`.
    - In PI, if you have the tools, use `corral_spawn_watch` to start a child and `corral_watch` for a direct child that runs already, instead of `spawn` and `wait`. They wake you on input, completion, error or timeout, and never answer a prompt. Don't also `wait` on that child; after handling its input, `corral_watch` it again.
    - Wait: without ids it watches what you started. Run it as a background command, handle the event, run it again; each event comes once. `--done` returns only at the end and leaves prompts to the user.
    - Events: `needs_permission` shows `request:` (tool and input); `needs_input` is a question (read it with `output ID --screen`); `done` has `result:` and the child's `report:`. Other states: `starting`, `idle`, `working`, `error`, `exited` (the agent quit), `closed`. From scripts `spawn --wait --done` blocks. Exit status, also of `wait`: 0 done, 3 reported failed, 10 permission, 11 input, 12 error, 13 gone, 124 timeout. An `error` whose detail names a rate or usage limit isn't a failed task: the session stays open, Claude Code usually continues it itself at the reset; if it is still idle after the reset, `send ID "continue"`.
    - A prompt of Codex or PI, and any menu: read it with `output ID --screen`, press keys with `send ID --raw`. `send` without `--raw` is refused while a permission prompt is up.
    - You may approve, type into, rename and close only sessions you started, and theirs. Approve what you would run yourself for the task you gave; deny or leave the rest for the user.
    - Without `--folder` what you start goes in a folder of yours below you; collapse what the user needn't see. Close sessions you are done with; don't spawn what you can do faster yourself.
    - On a server Corral connects to, the same commands reach Corral on the user's Mac: you see and steer that server's sessions only, what you spawn runs there, and `--cwd` is a path there. `hosts`, `folder`, `channel`, `stats`, `cp` and `forward` work only on the Mac; `trigger` and `bot` there mean that server's bots.
    """

    /// Static like `markdown`.
    public static let bots = """
    # Bots in Corral

    A bot is a long-lived agent the user talks to in a chat in Corral. It has a soul (SOUL.md: who it is and its job), a memory it keeps itself, and triggers that wake it without the user. In a channel several bots answer. `c=~/.local/bin/corral`; `--json` on any command; names with spaces in quotes.

    ```sh
    $c bot list | show BOT                 # show: settings, soul, memory, triggers
    $c bot create "Scout" --soul-file F --access ask [--agent claude|opencode|pi|codex] [--model easy|medium|high|NAME] [--host NAME] [--cwd DIR] [--soul-rule asked|own|never] [--picture NAME]
    $c bot edit BOT [--name NEW] [--soul-file F] [--memory-file F] [same options]   # --host mac, --cwd none, --model default
    $c bot delete BOT
    $c bot say BOT "question" --wait       # prints its answer; exit status 0 answered, 3 failed, 124 timeout (--timeout S)
    $c bot read BOT --last 20
    $c bot tell "TEXT"                     # if you are a bot: write to the user now, before your turn ends
    $c bot trigger list BOT
    $c bot trigger add BOT "Morning report" "PROMPT" --at 09:00 --days weekdays [--quiet] [--off] [--channel NAME]
    $c bot trigger edit BOT NAME ["PROMPT"] [WHEN] [--name NEW] [--on|--off] [--quiet|--loud] [--channel NAME|none]
    $c bot trigger remove BOT NAME
    $c channel list | show NAME | create NAME --bots A,B [--lead A] [--cwd DIR] | edit NAME [--name NEW] [same options] | say NAME "TEXT" --wait | read NAME | delete NAME
    ```

    - WHEN is one of `--every 30m|2h|1d`, `--at 09:00 [--days weekdays|weekends|mon-thu,sat]`, `--file PATH` (a file or folder changes), `--command CMD [--every 15m]` (what it prints changes), `--call` (`$c trigger BOT NAME "input"` from a script). Give only what changes to `edit`; a new WHEN replaces the old one whole.
    - A trigger's prompt must stand alone: nobody is there to ask. `--quiet`: the bot posts only when there is something worth telling, right for checks that mostly find nothing. `--channel NAME` says it in a channel the bot is in.
    - Write a soul as instructions to the bot: what it is for, what it should and shouldn't do, how it reports. Read the old one with `show` before replacing it: `--soul-file` replaces all of it. Leave the memory to the bot unless the user asks.
    - Paths (`--cwd`, `--file`) and commands are those of the machine the bot runs on. Quote `'~/notes'` so it means the home there. A bot on a server has its triggers there, and they go off also while the Mac is off.
    - `--access ask`: the agent's permission prompts show in the bot's chat (PI has none: always full). `--access full` works without them, and is usually what a bot gets without `--access`. Making such a bot, writing to one you didn't make or giving it a trigger, and `--command` triggers work only if the user allowed them (Settings › Agents › Requests that skip permission prompts). Don't ask them to change it.
    - You may change and delete bots you made. For the others, and always if you are a bot yourself, Corral asks the user: say in your answer that a dialog waits on their Mac. Make or change bots only when the user wants it.
    - A bot whose agent is `hermes` or `openclaw` runs on its own: only its name, picture, triggers and chat are changed here. The user connects one in Corral (New Bot); its triggers go off while Corral is open.
    - A bot sends a picture, video or document with a line of its own in its answer: `![](/path/to/file)`.
    - Bots can't write to or trigger each other this way; in a channel they mention each other with `@Name`.
    - `tell` works only in a bot's own session, if the user lets bots write first (Settings › Bots). It posts in that chat and notifies them, on their iPhone too. At most 20 an hour, and only what they would want to know at once.
    - On a server you see that server's bots only, and `bot` (except `tell`) needs the user's Mac connected; `trigger` doesn't.
    """
}

/// `~/.local/bin/corral` → the app binary: a fixed command for agents that names no user or folder.
/// Created with the skill, repointed at launch when the app moved. A real file there, or a link to
/// something that isn't a Corral app, is left alone.
public enum CommandLineLink {
    public static func url(home: URL) -> URL { home.appendingPathComponent(".local/bin/corral") }

    public static var executable: URL? { Bundle.main.executableURL?.resolvingSymlinksInPath() }

    @discardableResult
    public static func ensure(home: URL, executable: URL? = executable) throws -> Bool {
        // From the disk image or Downloads macOS runs the app from a temporary copy.
        guard let executable, !executable.path.contains("/AppTranslocation/") else { return false }
        let fm = FileManager.default
        let link = url(home: home)
        if let destination = try? fm.destinationOfSymbolicLink(atPath: link.path) {
            let target = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent()).resolvingSymlinksInPath()
            if target.path == executable.path { return true }
            let dangling = !fm.fileExists(atPath: target.path)
            // An app's, or on a host an install's server.
            guard dangling || target.path.hasSuffix(".app/Contents/MacOS/\(executable.lastPathComponent)")
                || target.path.hasSuffix("/corral/bin/corral-server") else { return false }
            try fm.removeItem(at: link)
        } else if fm.fileExists(atPath: link.path) {
            return false
        }
        try fm.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: link, withDestinationURL: executable)
        return true
    }
}
