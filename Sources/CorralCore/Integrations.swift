import Foundation

/// Installs the small agent-side pieces that report status to Corral.
/// All of them are no-ops outside Corral terminals (they check CORRAL_SURFACE_ID / CORRAL_HOOK).
public enum Integrations {
    public enum PiHook: Equatable, Sendable { case missing, current, older, custom }

    public struct Status: Equatable, Sendable {
        public var claude: Bool
        public var opencode: Bool
        public var codex = false
        /// Agents with some of Corral's hooks but not all: an earlier version's.
        public var older: Set<AgentKind> = []
        public var piHook: PiHook
        public var pi: Bool { piHook == .current || piHook == .older }
        public var allInstalled: Bool { claude && opencode && pi && codex }

        public init(claude: Bool, opencode: Bool, pi: Bool) {
            self.claude = claude
            self.opencode = opencode
            self.piHook = pi ? .current : .missing
        }

        public func installed(_ agent: AgentKind) -> Bool {
            switch agent {
            case .shell: return true
            case .codex: return codex
            case .claude: return claude
            case .opencode: return opencode
            case .pi: return pi
            }
        }
    }

    /// Hook events Corral listens to.
    public static let claudeEvents = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "PermissionRequest",
        "Notification", "Stop", "StopFailure", "PreCompact",
    ]
    /// Runs only inside Corral, where CORRAL_HOOK points at the bundled corral-hook binary.
    /// The event name is passed as an argument so the hook never has to parse JSON.
    public static func claudeCommand(_ event: String) -> String {
        "[ -z \"$CORRAL_HOOK\" ] || \"$CORRAL_HOOK\" claude \(event)"
    }
    static let marker = "CORRAL_HOOK"

    public struct Paths {
        public var claudeSettings: URL
        public var opencodePluginDir: URL
        public var codexHooks: URL
        public var piExtensionDir: URL

        public init(claudeSettings: URL, opencodePluginDir: URL, piExtensionDir: URL, codexHooks: URL? = nil) {
            self.claudeSettings = claudeSettings
            self.opencodePluginDir = opencodePluginDir
            self.codexHooks = codexHooks ?? claudeSettings.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".codex/hooks.json")
            self.piExtensionDir = piExtensionDir
        }

        public static var standard: Paths {
            standard(home: Integrations.hostHome(ProcessInfo.processInfo.environment)) { ShellEnvironment.value($0) }
        }

        static func standard(home: URL, value: (String) -> String?) -> Paths {
            let claudeDir = ClaudePaths.config(home, value: value)
            let ocConfig = home.appendingPathComponent(".config/opencode")
            // OpenCode loads "plugin" or "plugins"; this machine uses "Plugins" (case-insensitive FS).
            let existing = ["Plugins", "plugins", "plugin"].map { ocConfig.appendingPathComponent($0) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
            return Paths(
                claudeSettings: claudeDir.appendingPathComponent("settings.json"),
                opencodePluginDir: existing ?? ocConfig.appendingPathComponent("plugins"),
                piExtensionDir: PiPaths.agent(home: home, value: value).appendingPathComponent("extensions"),
                codexHooks: CodexPaths.home(home, value: value).appendingPathComponent("hooks.json"))
        }
    }

    /// Whether the agent seems to be set up on this Mac: its config folder exists (~/.claude,
    /// ~/.config/opencode, ~/.pi). Integrations are only offered for agents that are.
    public static func toolPresent(_ agent: AgentKind, paths: Paths = .standard) -> Bool {
        let fm = FileManager.default
        switch agent {
        case .shell: return true
        case .codex: return CodexPaths.isConfigured(paths.codexHooks.deletingLastPathComponent())
        case .claude: return fm.fileExists(atPath: paths.claudeSettings.deletingLastPathComponent().path)
        case .opencode: return fm.fileExists(atPath: paths.opencodePluginDir.deletingLastPathComponent().path)
        case .pi: return fm.fileExists(atPath: paths.piExtensionDir.deletingLastPathComponent().path)
        }
    }
    #if canImport(Darwin)
    /// Installed on this Mac: its config folder exists or its command is on `path` (the login shell's
    /// PATH) or in `fallbacks`. Menus offer only installed agents; Settings greys out the rest. Hooks
    /// are offered by the stricter `toolPresent` (the agent has run here).
    public static func installed(_ agent: AgentKind, paths: Paths = .standard,
                                 path: String? = ShellEnvironment.value("PATH"),
                                 fallbacks: [String] = BackgroundAgents.defaultFallbacks) -> Bool {
        guard let command = agent.launchCommand else { return true }
        return (agent != .codex && toolPresent(agent, paths: paths)) || BackgroundAgents.command(command, path: path, fallbacks: fallbacks) != nil
    }
    #endif

    public static func status(paths: Paths = .standard) -> Status {
        let settings = (try? String(contentsOf: paths.claudeSettings, encoding: .utf8)) ?? ""
        let fm = FileManager.default
        var status = Status(
            claude: claudeEvents.allSatisfy { ev in hooksJSON(settings, event: ev) },
            opencode: fm.fileExists(atPath: paths.opencodePluginDir.appendingPathComponent("corral.js").path),
            pi: false)
        status.codex = codexInstalled(paths.codexHooks)
        if !status.claude, claudeEvents.contains(where: { hooksJSON(settings, event: $0) }) { status.older.insert(.claude) }
        if !status.codex, codexPartly(paths.codexHooks) { status.older.insert(.codex) }
        status.piHook = piHook(extensionDir: paths.piExtensionDir)
        return status
    }

    /// The user picked Claude's classic renderer (`"tui": "default"`, what `/tui classic` saves).
    public static func claudePicksClassic(settings: URL) -> Bool {
        guard let data = try? Data(contentsOf: settings),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["tui"] as? String == "default"
    }

    /// Claude's theme is its dark one, or none is saved (the same to Claude): unreadable on a light terminal. Claude's first setup
    /// saved "dark" unless another was picked until 2.1.326, so it says little about what the user wants. `directory`: where Claude
    /// starts; a theme of the project's own stays.
    public static func claudeFollowsTerminal(settings: URL, directory: String) -> Bool {
        func theme(_ file: URL) -> String? {
            guard let data = try? Data(contentsOf: file), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return o["theme"] as? String
        }
        let folder = settings.deletingLastPathComponent(), project = URL(fileURLWithPath: directory).appendingPathComponent(".claude")
        if project.resolvingSymlinksInPath().path != folder.resolvingSymlinksInPath().path,
           ["settings.json", "settings.local.json"].contains(where: { theme(project.appendingPathComponent($0)) != nil }) { return false }
        // Before 2.1.119 it was in `.claude.json`: next to the folder, or in one of the user's choice.
        let older = (folder.lastPathComponent == ".claude" ? folder.deletingLastPathComponent() : folder).appendingPathComponent(".claude.json")
        return ["dark", nil].contains(theme(settings) ?? theme(older))
    }

    private static func hooksJSON(_ settings: String, event: String) -> Bool {
        guard let data = settings.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = obj["hooks"] as? [String: Any], let groups = hooks[event] as? [[String: Any]] else { return false }
        return groups.contains { group in
            (group["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains(marker) == true }
        }
    }

    public struct InstallError: LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// A host's Claude settings (`corral-server hooks`): CLAUDE_CONFIG_DIR or ~/.claude, nil while Claude
    /// hasn't run there (no folder).
    public static func hostClaudeSettings(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let dir = ClaudePaths.config(hostHome(environment)) { environment[$0] }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        return dir.appendingPathComponent("settings.json")
    }

    /// Whether `agent` reports its status on this host, with its folders as `folders` found them.
    public static func hostHooks(_ agent: AgentKind, _ folders: SkillFolders) -> Bool {
        var paths = Paths.standard(home: URL(fileURLWithPath: folders.home)) { _ in nil }
        paths.claudeSettings = URL(fileURLWithPath: folders.claude).appendingPathComponent("settings.json")
        paths.codexHooks = URL(fileURLWithPath: folders.codex).appendingPathComponent("hooks.json")
        paths.piExtensionDir = URL(fileURLWithPath: folders.pi).appendingPathComponent("extensions")
        return status(paths: paths).installed(agent)
    }

    /// HOME first: macOS's homeDirectoryForCurrentUser ignores it (tests set it).
    static func hostHome(_ environment: [String: String]) -> URL {
        environment["HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil } ?? FileManager.default.homeDirectoryForCurrentUser
    }

    /// On a host (`corral-server hooks`): Corral's reporters for each agent that has run there (its config
    /// folder exists under HOME), added or removed. A plugin already as Corral's is left untouched.
    public static func updateHost(remove: Bool, upgradePi: Bool = false, environment: [String: String] = ProcessInfo.processInfo.environment) throws {
        let fm = FileManager.default
        let home = hostHome(environment)
        var failure: Error?
        func attempt(_ body: () throws -> Void) { do { try body() } catch { failure = failure ?? error } }
        if let settings = hostClaudeSettings(environment: environment) {
            attempt { _ = remove ? try uninstallClaude(settingsURL: settings) : try installClaude(settingsURL: settings) }
        }
        func plugin(_ dir: URL, _ name: String, _ text: String) {
            let file = dir.appendingPathComponent(name)
            if remove { return attempt { try removeOwnFile(file) } }
            if (try? String(contentsOf: file, encoding: .utf8)) == text { return }
            attempt {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try writePrivately(Data(text.utf8), to: file, mode: 0o644)
            }
        }
        let codex = CodexPaths.home(home) { environment[$0] }
        if CodexPaths.isConfigured(codex) || fm.fileExists(atPath: codex.appendingPathComponent("hooks.json").path) {
            attempt { try updateCodex(hooksURL: codex.appendingPathComponent("hooks.json"), remove: remove) }
        }
        let pi = PiPaths.agent(home: home) { environment[$0] }
        if fm.fileExists(atPath: pi.path) {
            let dir = pi.appendingPathComponent("extensions")
            attempt {
                if remove { try uninstallPi(extensionDir: dir) }
                else if upgradePi || piHook(extensionDir: dir) == .missing {
                    try installPi(extensionDir: dir, upgrade: upgradePi)
                }
            }
        }
        let oc = home.appendingPathComponent(".config/opencode")
        if fm.fileExists(atPath: oc.path) {
            let dir = ["plugins", "plugin"].map { oc.appendingPathComponent($0) }.first { fm.fileExists(atPath: $0.path) }
            plugin(dir ?? oc.appendingPathComponent("plugins"), "corral.js", opencodePlugin)
        }
        if let failure { throw failure }
    }

    /// Merges Corral's hooks into Claude's settings.json (backup kept next to it). Idempotent.
    /// Refuses rather than guesses: unreadable files and unexpected shapes throw and leave the file alone.
    /// Symlinks are followed (dotfile setups) and the original permissions are kept.
    public static func installClaude(settingsURL: URL) throws -> URL? {
        try rewriteSettings(settingsURL, mergeHooks(into:))
    }

    /// Takes Corral's hooks out of Claude's settings.json (backup kept next to it); everything else stays
    /// as it was. Returns the backup, or nil when there were none.
    public static func uninstallClaude(settingsURL: URL) throws -> URL? {
        try rewriteSettings(settingsURL, removeHooks(from:))
    }

    /// Applies `change` to settings.json (nil: nothing to do) with a backup of the old file.
    static func rewriteSettings(_ settingsURL: URL, _ change: ([String: Any]) throws -> [String: Any]?) throws -> URL? {
        let target = settingsURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var attempts = 0
        while true {
            attempts += 1
            let original = try readIfPresent(target)
            var root: [String: Any] = [:]
            if let original, !original.isEmpty {
                guard let obj = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                    throw InstallError(message: "\(target.path) is not a JSON object")
                }
                root = obj
            }
            guard let merged = try change(root) else { return nil }
            let out = try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])

            // Claude may rewrite settings.json (e.g. "don't ask again"); merge again if it changed meanwhile.
            if try readIfPresent(target) != original {
                if attempts < 3 { continue }
                throw InstallError(message: "\(target.path) keeps changing; try again")
            }
            let perms = (try? fm.attributesOfItem(atPath: target.path)[.posixPermissions]) as? NSNumber
            var backup: URL?
            // One backup per content: hooks re-added on every host connection don't pile them up.
            if let original, let same = sameBackup(of: target, original) {
                backup = same
            } else if let original {
                let b = target.deletingLastPathComponent()
                    .appendingPathComponent("\(target.lastPathComponent).corral-backup-\(Int(Date().timeIntervalSince1970))")
                try writePrivately(original, to: b, mode: mode_t(perms?.uint16Value ?? 0o600))
                backup = b
            }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writePrivately(out, to: target, mode: mode_t(perms?.uint16Value ?? 0o600))
            return backup
        }
    }

    /// Replaces `url` through a temp file that has `mode` from creation on: settings.json may hold tokens
    /// in "env", and a file chmod-ed after writing can be opened by others in between.
    static func writePrivately(_ data: Data, to url: URL, mode: mode_t) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).corral-\(getpid())-\(UInt32.random(in: 0...UInt32.max))")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode & 0o7777)
        guard fd >= 0 else { throw InstallError(message: "\(tmp.path): \(String(cString: strerror(errno)))") }
        var ok = fchmod(fd, mode & 0o7777) == 0
        ok = ok && data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = write(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { return false }
                off += n
            }
            return true
        }
        let err = errno
        close(fd)
        guard ok, rename(tmp.path, url.path) == 0 else {
            let e = ok ? errno : err
            unlink(tmp.path)
            throw InstallError(message: "\(url.path): \(String(cString: strerror(e)))")
        }
    }

    /// An existing backup of `target` holding exactly `data`.
    static func sameBackup(of target: URL, _ data: Data) -> URL? {
        let dir = target.deletingLastPathComponent()
        let prefix = "\(target.lastPathComponent).corral-backup-"
        return (try? FileManager.default.contentsOfDirectory(atPath: dir.path))?
            .filter { $0.hasPrefix(prefix) }.sorted().reversed()
            .map { dir.appendingPathComponent($0) }
            .first { (try? Data(contentsOf: $0)) == data }
    }

    /// nil when the file doesn't exist; throws for any other read problem.
    static func readIfPresent(_ url: URL) throws -> Data? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw InstallError(message: "\(url.path): \(String(cString: strerror(errno)))")
        }
        return try Data(contentsOf: url)
    }

    /// Returns the settings with Corral's hooks added, or nil when nothing is missing.
    static func mergeHooks(into root: [String: Any]) throws -> [String: Any]? {
        var root = root
        var hooks: [String: Any] = [:]
        if let existing = root["hooks"] {
            guard let dict = existing as? [String: Any] else {
                throw InstallError(message: "\"hooks\" in settings.json is not an object; not touching it")
            }
            hooks = dict
        }
        var changed = false
        for event in claudeEvents {
            var groups: [[String: Any]] = []
            if let existing = hooks[event] {
                guard let list = existing as? [[String: Any]] else {
                    throw InstallError(message: "hooks.\(event) in settings.json is not a list; not touching it")
                }
                groups = list
            }
            let present = groups.contains { g in
                (g["hooks"] as? [[String: Any]] ?? []).contains { ($0["command"] as? String)?.contains(marker) == true }
            }
            if present { continue }
            var group: [String: Any] = ["hooks": [["type": "command", "command": claudeCommand(event), "timeout": 5]]]
            if event.hasPrefix("PostToolUse") { group["matcher"] = "*" }
            groups.append(group)
            hooks[event] = groups
            changed = true
        }
        guard changed else { return nil }
        root["hooks"] = hooks
        return root
    }

    /// Returns the settings without Corral's hook commands (groups and events left empty go too), or nil
    /// when there are none.
    static func removeHooks(from root: [String: Any]) throws -> [String: Any]? {
        guard let existing = root["hooks"] else { return nil }
        guard var hooks = existing as? [String: Any] else {
            throw InstallError(message: "\"hooks\" in settings.json is not an object; not touching it")
        }
        var changed = false
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            let kept = groups.compactMap { group -> [String: Any]? in
                guard let list = group["hooks"] as? [[String: Any]] else { return group }
                let others = list.filter { ($0["command"] as? String)?.contains(marker) != true }
                guard others.count != list.count else { return group }
                changed = true
                if others.isEmpty { return nil }
                var group = group
                group["hooks"] = others
                return group
            }
            hooks[event] = kept.isEmpty ? nil : kept
        }
        guard changed else { return nil }
        var root = root
        root["hooks"] = hooks.isEmpty ? nil : hooks
        return root
    }

    public static func installOpenCode(pluginDir: URL) throws {
        try FileManager.default.createDirectory(at: pluginDir, withIntermediateDirectories: true)
        try opencodePlugin.write(to: pluginDir.appendingPathComponent("corral.js"), atomically: true, encoding: .utf8)
    }

    public static func piHook(extensionDir: URL) -> PiHook {
        piHook(at: extensionDir.appendingPathComponent("corral.ts"))
    }

    private static func piHook(at url: URL) -> PiHook {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return errno == ENOENT ? .missing : .custom }
        guard st.st_mode & S_IFMT == S_IFREG, st.st_size <= 1 << 16,
              let bytes = try? Data(contentsOf: url) else { return .custom }
        if bytes.elementsEqual(piExtension.utf8) { return .current }
        // Only byte-identical shipped hooks are eligible for replacement.
        return olderPiHashes.contains(SHA256Digest.hex(Array(bytes))) ? .older : .custom
    }

    /// SHA-256 of every PI extension Corral shipped before `piExtension`. A change to it adds the one it
    /// replaces here, or installed copies stop updating and count as the user's own.
    static let olderPiHashes: Set<String> = [
        "fac65a0fffd2744fe3efc35bbd9fced015f9ac7709cf48a11bbbcb24075cc5cf",
        "4745a95db31a89e032a93ab754514a9b26e8ae1631281578e1e7d17b879d1b98",
        "5b75b4c01dca7b50425eef10434f765e6f31ca0afd57426f7a7d05117cf83dc0",
        "469172e33286f6979c7a5936a8c4e522a3432d1ad278ab5c76b0855ee844353f",
    ]

    /// Writes `data` complete beside `url`, then links it in: never over an existing file, and never a
    /// half-written one at `url` if Corral stops midway.
    private static func placeNew(_ data: Data, at url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".corral-\(UUID().uuidString).new")
        try data.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard link(temp.path, url.path) == 0 else { throw CocoaError(.fileWriteFileExists) }
    }

    public static func installPi(extensionDir: URL, upgrade: Bool = false) throws {
        let url = extensionDir.appendingPathComponent("corral.ts")
        if FileManager.default.fileExists(atPath: extensionDir.appendingPathComponent("corral-watch.ts").path) {
            throw InstallError(message: "Move corral-watch.ts outside the PI extensions folder first. Corral now supplies both watch tools.")
        }
        switch piHook(extensionDir: extensionDir) {
        case .current: return
        case .missing:
            try FileManager.default.createDirectory(at: extensionDir, withIntermediateDirectories: true)
            try placeNew(Data(piExtension.utf8), at: url)
        case .older where upgrade:
            // Move first, then check the displaced file: an editor may have saved after the UI check.
            // Exclusive creation also protects anything saved at the original path during the upgrade.
            let fm = FileManager.default
            let saved = extensionDir.appendingPathComponent(".corral-\(UUID().uuidString).ts.bak")
            try fm.moveItem(at: url, to: saved)
            do {
                guard piHook(at: saved) == .older else { throw InstallError(message: "PI extension changed during upgrade.") }
                try placeNew(Data(piExtension.utf8), at: url)
                // Byte-identical to a version Corral shipped: nothing of the user's to keep.
                try? fm.removeItem(at: saved)
            } catch {
                if link(saved.path, url.path) == 0 { try? fm.removeItem(at: saved); throw error }
                throw InstallError(message: "Could not update the PI extension. Its previous file is preserved at \(saved.path).")
            }
        case .older: throw InstallError(message: "Use Update Hooks to upgrade the older PI extension.")
        case .custom: throw InstallError(message: "Move the existing file at \(url.path) aside before installing Corral’s extension.")
        }
    }

    /// Corral's own older PI extension, unchanged since it was installed, is replaced by the current one;
    /// a missing, current or edited one is left alone (and so is one the watcher conflict blocks).
    /// True when it was replaced.
    @discardableResult
    public static func upgradeOlderPi(extensionDir: URL) -> Bool {
        guard piHook(extensionDir: extensionDir) == .older else { return false }
        return (try? installPi(extensionDir: extensionDir, upgrade: true)) != nil
    }

    /// SHA-256 of every OpenCode plugin Corral shipped before `opencodePlugin` (as `olderPiHashes`).
    static let olderOpenCodeHashes: Set<String> = ["6f4ba066227351377074b9f1188e723a05613df9b1a9a08caeaaa1b248740d7f"]

    /// Corral's own older plugin, unchanged since it was installed, is replaced; anything else stays.
    @discardableResult
    public static func upgradeOlderOpenCode(pluginDir: URL) -> Bool {
        let url = pluginDir.appendingPathComponent("corral.js")
        guard let bytes = try? Data(contentsOf: url), olderOpenCodeHashes.contains(SHA256Digest.hex(Array(bytes))) else { return false }
        return (try? installOpenCode(pluginDir: pluginDir)) != nil
    }

    public static func uninstallOpenCode(pluginDir: URL) throws {
        try removeOwnFile(pluginDir.appendingPathComponent("corral.js"))
    }

    public static func uninstallPi(extensionDir: URL) throws {
        switch piHook(extensionDir: extensionDir) {
        case .missing: return
        case .current, .older:
            let fm = FileManager.default, url = extensionDir.appendingPathComponent("corral.ts")
            let saved = extensionDir.appendingPathComponent(".corral-\(UUID().uuidString).ts.bak")
            try fm.moveItem(at: url, to: saved)
            switch piHook(at: saved) {
            case .current, .older: try fm.removeItem(at: saved)
            default:
                guard link(saved.path, url.path) == 0 else {
                    throw InstallError(message: "PI extension changed during removal. The displaced file is preserved at \(saved.path).")
                }
                try fm.removeItem(at: saved)
                throw InstallError(message: "PI extension changed during removal; the modified file was restored.")
            }
        case .custom: throw InstallError(message: "The PI extension isn't an unmodified Corral hook; not removing it.")
        }
    }

    /// Deletes a plugin file only when it is Corral's (its first line says so); a missing one is fine.
    static func removeOwnFile(_ url: URL) throws {
        guard let data = try readIfPresent(url) else { return }
        let first = String(decoding: data.prefix(200), as: UTF8.self)
        guard first.hasPrefix("// Corral status reporter") else {
            throw InstallError(message: "\(url.path) isn't Corral's; not removing it")
        }
        try FileManager.default.removeItem(at: url)
    }

    // MARK: Agent-side sources

    public static let opencodePlugin = #"""
    // Corral status reporter for OpenCode. Installed by Corral; no-op outside Corral terminals.
    import net from "node:net"

    export const CorralPlugin = async ({ client }) => {
      const surface = process.env.CORRAL_SURFACE_ID
      const socketPath = process.env.CORRAL_SOCKET
      if (!surface || !socketPath) return {}

      const roots = new Map()
      const isRoot = async (id) => {
        if (!id) return false
        if (roots.has(id)) return roots.get(id)
        const r = await client.session.get({ path: { id } }).catch(() => undefined)
        if (!r?.data) return false  // unknown: never let it replace the resumable session id
        const root = !r.data.parentID
        roots.set(id, root)
        return root
      }
      const send = (event, payload) => {
        try {
          const s = net.createConnection(socketPath)
          s.on("error", () => {})
          s.end(JSON.stringify({ surface, agent: "opencode", event, payload: { cwd: process.cwd(), ...payload } }) + "\n")
        } catch {}
      }

      return {
        event: async ({ event }) => {
          const p = event.properties ?? {}
          const sid = p.sessionID ?? p.info?.id
          switch (event.type) {
            case "session.created":
            case "session.updated":
              if (p.info && !p.info.parentID) send(event.type, { session_id: p.info.id, title: p.info.title })
              break
            case "session.status":
              if (await isRoot(sid)) send(event.type, { session_id: sid, status: p.status?.type })
              break
            case "session.error":
              // The user stopped it: the idle that follows says so.
              if (p.error?.name === "MessageAbortedError") break
            case "session.idle":
              if (await isRoot(sid)) send(event.type, { session_id: sid, message: p.error?.data?.message ?? p.error?.name })
              break
            // Sub-agents ask too: keep the needs-input signal, but only a root id may become the resume id.
            case "permission.asked":
            case "permission.updated":
              send(event.type, { session_id: (await isRoot(sid)) ? sid : undefined, message: p.title ?? p.permission ?? "Permission needed" })
              break
            case "permission.replied":
            case "question.asked":
            case "question.replied":
              send(event.type, { session_id: (await isRoot(sid)) ? sid : undefined, message: p.questions?.[0]?.question })
              break
          }
        },
      }
    }
    """#

    public static let piExtension = #"""
    // Corral status reporter for PI. Installed by Corral; no-op outside Corral terminals.
    import net from "node:net"
    import { homedir } from "node:os"
    import { createHash } from "node:crypto"
    import { stripVTControlCharacters } from "node:util"
    import * as runtime from "@mariozechner/pi-coding-agent"
    import { Type } from "@sinclair/typebox"

    export default function (pi: any) {
      const surface = process.env.CORRAL_SURFACE_ID
      const socketPath = process.env.CORRAL_SOCKET
      if (!surface || !socketPath) return

      const send = (event: string, ctx?: any, extra: Record<string, unknown> = {}) => {
        try {
          const sessionFile = ctx?.sessionManager?.getSessionFile?.()
          const s = net.createConnection(socketPath)
          s.on("error", () => {}).setTimeout(1000, () => s.destroy())
          s.end(JSON.stringify({
            surface, agent: "pi", event,
            payload: { session_id: sessionFile, cwd: ctx?.cwd ?? process.cwd(), ...extra },
          }) + "\n")
        } catch {}
      }

      const [major, minor, patch] = String(runtime.VERSION ?? "0.0.0").split(".").map(Number)
      const settles = major >= 1 || minor > 80 || (minor === 80 && patch >= 4)
      const compactEvents = major >= 1 || minor > 84 || (minor === 84 && patch >= 3)
      const watches = new Map<AbortController, string>()
      // Hold only the most recent event per child while the parent is busy. A completion
      // supersedes an earlier prompt; never pass child output or approve anything here.
      const pending = new Map<string, string>()
      // Each unresolved lookup reserves a slot, even before it has a child ID.
      const full = () => {
        const slots = new Set<string | AbortController>(pending.keys())
        for (const [controller, id] of watches) slots.add(id || controller)
        return slots.size >= 8
      }
      const notices = new Set(["needs_input", "needs_permission", "done", "exited", "closed", "error"])
      let running = false, compacting = false, waiting = false, stopped = false
      let failure = "", attempt = "", last = ""
      let scripts = 0, session: any
      let scheduled: ReturnType<typeof setImmediate> | undefined
      let launching: ReturnType<typeof setTimeout> | undefined
      let batch: Map<string, string> | undefined
      const reason = (text: unknown) => {
        // Never put raw provider errors (possibly request bodies) on the wire.
        const s = String(text ?? "")
        if (/quota|usage limit|rate.?limit|\b429\b/i.test(s)) return "Quota or rate limit reached"
        if (/time[ -]?out|timed out|no response|did not respond|empty response/i.test(s)) return "API did not respond"
        return "Provider request failed"
      }
      const report = (ctx: any) => {
        if (stopped || waiting) return
        const background = watches.size + scripts > 0
        const detail = compacting ? "Compacting" : running ? "" : failure || (background ? "Waiting for background work" : "")
        const busy = compacting || running || (!failure && background)
        const key = `${busy}:${detail}`
        if (last === key) return
        last = key
        send(busy ? "agent_start" : "agent_end", ctx, {message: detail || undefined, status: !busy && failure ? "error" : undefined})
      }
      const acknowledge = () => {
        if (launching) clearTimeout(launching)
        launching = undefined
        // A newer notice can arrive while Pi prepares the callback turn.
        for (const [id, line] of batch ?? []) if (pending.get(id) === line) pending.delete(id)
        batch = undefined
      }
      // Let all settled handlers run first: another extension may start compaction.
      // Do not announce done between a watch finishing and its follow-up starting.
      const schedule = (ctx: any) => {
        if (stopped || scheduled) return
        scheduled = setImmediate(() => {
          scheduled = undefined
          if (stopped || waiting || running || compacting || batch) return
          if (pending.size) {
            batch = new Map(pending)
            const message = {customType: "corral-child", display: true, content: [...batch.values()].join("\n")}
            // Pi returns void and logs startup rejections internally. A manual turn
            // can race the launch, so only the matching message acknowledges it.
            const check = () => {
              if (!ctx.isIdle()) { launching = setTimeout(check, 1000); return }
              failure = "Background callback failed"
              batch = undefined; launching = undefined
              schedule(ctx)
            }
            try {
              if (!failure) {
                launching = setTimeout(check, 1000)
                pi.sendMessage(message, {triggerTurn: true, deliverAs: "followUp"})
                return
              }
              // Show and persist the notices, without retrying a failed provider.
              pi.sendMessage(message, {triggerTurn: false})
            } catch {
              failure = "Background callback failed"
              ctx.ui?.notify(message.content, "warning")
            }
            acknowledge()
          }
          report(ctx)
        })
      }
      // A phone answer travels as one private CSI, never a bare Return. Translate it only
      // while this exact confirmation still owns the keyboard, even if the server is behind.
      let confirmation = "", heading = ""
      let detachInput: (() => void) | undefined
      let tui: any, selector: any, digest = ""
      // A new hook may beat its redraw to both server and phone. Bind the ID to the body
      // Pi is actually showing, without putting the command itself in the hook stream.
      const bodyDigest = () => {
        if (!selector || tui?.getFocusedComponent?.() !== selector) return ""
        try {
          const rows = selector.render(tui.terminal.columns).map((s: string) => stripVTControlCharacters(s).trimEnd())
          const body = rows.slice(2, -7).map((s: string) => s.replace(/^ /, "")).join("\n")
          return body ? createHash("sha256").update(body).digest("hex") : ""
        } catch { return "" }
      }
      const announce = (ctx: any, confirm: boolean) => {
        digest = confirm ? bodyDigest() : ""
        confirmation = digest && detachInput
          ? Array.from(crypto.getRandomValues(new Uint32Array(3)), n => String(n).padStart(10, "0")).join("") : ""
        send("needs_input", ctx, { message: heading, notification_type: confirmation ? `confirm:${confirmation}:${digest}` : undefined })
      }
      // Kitty key releases, focus and mouse reports and terminal replies choose nothing. Arrows may come as kitty repeats.
      const passive = (data: string) =>
        /^\x1b\[[\d;:]*:3[A-Za-z~]$/.test(data) || data === "\x1b[I" || data === "\x1b[O" || /^\x1b\[<[\d;]+[Mm]$/.test(data) ||
        /^\x1b\[[?>][\d;:$]*[A-Za-z]$/.test(data) || /^\x1b[\]P][\s\S]*(\x07|\x1b\\)$/.test(data)
      const navigation = (data: string) => /^\x1b(?:\[(?:1;1(?::[12])?)?|O)[AB]$/.test(data) || data === "j" || data === "k"
      const terminalInput = (data: string) => {
        if (data.startsWith("\x1b[?7501;")) {
          if (!confirmation || !waiting || stopped) return { consume: true }
          const prefix = `\x1b[?7501;${confirmation};`
          if (data !== prefix + "1z" && data !== prefix + "0z") return { consume: true }
          // The server checked a screen Pi has since redrawn: ask for a fresh review.
          if (bodyDigest() !== digest) { announce(session, true); return { consume: true } }
          confirmation = ""
          return { data: data === prefix + "1z" ? "\r" : "\x1b" }
        }
        // Local selection or dismissal takes precedence over an in-flight answer.
        // Navigation leaves the selector open but invalidates taps on the previous selection.
        if (confirmation && !passive(data)) announce(session, navigation(data))
      }
      // A resize rewraps the body, so the phone and server would never match the old digest.
      let resizing: ReturnType<typeof setTimeout> | undefined
      const resized = () => {
        clearTimeout(resizing)
        resizing = setTimeout(() => { if (waiting && selector && !stopped) announce(session, true) }, 200)
      }
      const forget = () => {
        clearTimeout(resizing)
        selector = undefined
        confirmation = heading = digest = ""
      }
      const reset = () => {
        forget()
        if (scheduled) clearImmediate(scheduled)
        scheduled = undefined
        acknowledge()
        for (const watch of watches.keys()) watch.abort()
        watches.clear(); pending.clear(); scripts = 0
        running = compacting = waiting = false
        last = failure = attempt = ""
      }
      pi.on("session_start", (_: any, ctx: any) => {
        reset(); session = ctx; stopped = false
        detachInput?.()
        detachInput = ctx.ui?.onTerminalInput?.(terminalInput)
        process.stdout?.off?.("resize", resized)
        if (detachInput) process.stdout?.on?.("resize", resized)
        // The widget factory exposes Pi's TUI. Keep no widget or rendered rows.
        tui = undefined
        if (detachInput && ctx.ui.setWidget) {
          ctx.ui.setWidget("corral-focus", (ui: any) => { tui = ui; return { render: () => [], invalidate() {} } })
          ctx.ui.setWidget("corral-focus", undefined)
        }
        send("session_start", ctx)
      })
      // Pi owns script execution and follow-ups. Only observe the outstanding count.
      pi.events.on("pi:background", ({count}: any) => {
        if (stopped || !session || !Number.isSafeInteger(count) || count < 0 || count === scripts) return
        scripts = count
        if (!running && !compacting) schedule(session)
      })
      pi.on("session_shutdown", (_: any, ctx: any) => {
        stopped = true; reset(); detachInput?.(); detachInput = undefined
        process.stdout?.off?.("resize", resized)
        send("session_shutdown", ctx)
      })
      pi.on("session_tree", (_: any, ctx: any) => {
        // A runner loaded first may already have queued a zero-count update.
        const busy = watches.size || pending.size || scripts || scheduled
        reset()
        if (busy) report(ctx)
      })
      pi.on("message_start", ({message}: any) => {
        if (batch && message.role === "custom" && message.customType === "corral-child" &&
            message.content === [...batch.values()].join("\n")) acknowledge()
      })
      pi.on("agent_start", (_: any, ctx: any) => {
        running = true; failure = attempt = ""; report(ctx)
      })
      const settle = (e: any, ctx: any) => {
        running = false
        if (!e.aborted && attempt) failure = attempt
        attempt = ""
        schedule(ctx)
      }
      pi.on("agent_end", (e: any, ctx: any) => {
        const reply = e.messages?.findLast((m: any) => m.role === "assistant")
        attempt = reply?.stopReason === "error" ? reason(reply.errorMessage) : ""
        if (!settles) settle(e, ctx)
      })
      if (settles) pi.on("agent_settled", settle)
      if (compactEvents) pi.on("session_before_compact", (_: any, ctx: any) => { compacting = true; report(ctx) })
      pi.on("session_compact", (_: any, ctx: any) => {
        if (!compacting) return
        compacting = false
        if (running) report(ctx); else schedule(ctx)
      })
      pi.on("session_compact_failed", (e: any, ctx: any) => {
        if (!compacting) return
        compacting = false
        if (!e.aborted) failure = `Compaction failed: ${reason(e.errorMessage)}`
        if (running) report(ctx); else schedule(ctx)
      })
      pi.on("ui_prompt_start", (e: any, ctx: any) => {
        waiting = true; last = ""
        heading = String(e.title || "Pi needs input").split("\n")[0].slice(0, 160)
        // A timed confirm cancels itself while the phone reviews it, and its countdown changes the body.
        const focused = e.kind === "confirm" ? tui?.getFocusedComponent?.() : undefined
        selector = focused?.countdown ? undefined : focused
        announce(ctx, !!selector)
      })
      pi.on("ui_prompt_end", (_: any, ctx: any) => {
        if (!waiting) return
        forget()
        waiting = false
        if (running || compacting) report(ctx); else schedule(ctx)
      })

      const parent = process.env.CORRAL_SESSION?.toLowerCase()
      const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/
      if (!parent || !uuid.test(parent)) return
      pi.registerTool({
        name: "corral_watch", label: "Watch Corral child",
        description: "Watch an existing direct child once for input or completion. Never answers prompts. Use an eight-character ID or full UUID.",
        parameters: Type.Object({id: Type.String()}),
        async execute(_: string, {id}: {id: string}, signal: AbortSignal, _update: any, ctx: any) {
          const key = id.toLowerCase()
          if (!/^[a-f0-9]{8}$/.test(key) && !uuid.test(key)) throw Error("Invalid Corral child ID")
          return watch(["status", key, "--json"], signal, ctx, key)
        },
      })
      pi.registerTool({
        name: "corral_spawn_watch", label: "Delegate in Corral",
        description: "Spawn a child and wake this session on input requests and completion. Watches for up to one hour. Never answers a prompt.",
        promptGuidelines: ["Use corral_spawn_watch for delegation. Continue independent work, then end the turn to wait. A follow-up wakes you; do not poll or also run corral wait. Check current status before acting on a prompt."],
        parameters: Type.Object({prompt: Type.String(), name: Type.Optional(Type.String()), model: Type.Optional(Type.String()),
          cwd: Type.Optional(Type.String()), agent: Type.Optional(Type.String())}),
        async execute(_: string, p: any, signal: AbortSignal, _update: any, ctx: any) {
          if (!p.prompt.trim() || p.prompt.startsWith("--")) throw Error("Give a prompt, not a CLI option")
          const args = ["spawn", "--json"]
          for (const k of ["name", "model", "agent", "cwd"]) if (p[k]) {
            if (p[k] === "--") throw Error("Invalid option value")
            args.push("--" + k, p[k])
          }
          return watch([...args, p.prompt], signal, ctx)
        },
      })
      async function watch(args: string[], signal: AbortSignal, ctx: any, existing?: string) {
          if (stopped || full() || signal?.aborted) throw Error("Cannot start another watch")
          const controller = new AbortController()
          watches.set(controller, "")
          const abort = () => controller.abort()
          signal?.addEventListener("abort", abort, { once: true })
          const run = (argv: string[], timeout: number) => pi.exec(homedir() + "/.local/bin/corral", argv,
            {cwd: ctx.cwd, timeout, signal: controller.signal, maxBuffer: 128 * 1024})
          let child: any
          try {
            const reply = await run(args, existing ? 10000 : 30000)
            let body
            try { body = JSON.parse(reply.stdout) } catch { throw Error("Invalid Corral response") }
            child = body?.session
            if (controller.signal.aborted || reply.code !== 0 || !body?.ok || child?.parent !== parent ||
                !uuid.test(child.id) || typeof child.id !== "string" || (existing && !child.id.startsWith(existing))) {
              throw Error("No verified direct child returned")
            }
            if ([...watches.values()].includes(child.id)) throw Error("Already watching that child")
            if (pending.has(child.id)) throw Error("A callback is pending for that child; wait for delivery before rearming")
            if (existing && notices.has(child.state)) {
              watches.delete(controller)
              return {content: [{type: "text", text: `Already ${child.state}: ${child.id}.`}], details: {id: child.id, state: child.state}}
            }
            watches.set(controller, child.id)
          } catch (e) { watches.delete(controller); throw e }
          finally { signal?.removeEventListener("abort", abort) }
          const notify = (state: string) => {
            if (controller.signal.aborted) return
            pending.set(child.id, `Corral child ${child.id}: ${state}.`)
            schedule(ctx)
          }
          void (async () => {
            const end = Date.now() + 3600000
            try {
              while (!controller.signal.aborted) {
                const seconds = Math.ceil((end - Date.now()) / 1000)
                if (seconds < 1) { notify("watch expired"); break }
                const r = await run(["wait", child.id, "--json", "--timeout", String(seconds)], seconds * 1000 + 10000)
                const a = JSON.parse(r.stdout), state = a.session?.state
                if (a.timeout) { notify("watch expired"); break }
                if (!a.ok || a.session?.id !== child.id || !notices.has(state)) throw Error()
                notify(state)
                if (existing || (state !== "needs_input" && state !== "needs_permission")) break
              }
            } catch { notify("watch stopped; check status") }
            finally { watches.delete(controller) }
          })().catch(() => {})
          return {content: [{type: "text", text: `Watching ${child.id}. Continue other work or end this turn to wait for the callback.` }], details: {id: child.id}}
      }
    }
    """#
}

/// Claude's config folder: CLAUDE_CONFIG_DIR when absolute (a relative one is ignored), else ~/.claude.
public enum ClaudePaths {
    public static func config(_ home: URL, value: (String) -> String?) -> URL {
        guard let path = value("CLAUDE_CONFIG_DIR"), path.hasPrefix("/") else { return home.appendingPathComponent(".claude") }
        return URL(fileURLWithPath: path)
    }
}
