import AppKit
import CorralCore

/// Settings › Applications: what the Applications button, the Session menu and their shortcuts start.
extension SessionManager {
    var applications: [TerminalApp] { workspace.settings.applications }

    func application(_ id: String) -> TerminalApp? { applications.first { $0.id == id } }

    /// What menus, the runner and Settings list: the user's own always, a shipped one once installed
    /// (an agent also when a server may run it).
    var shownApplications: [TerminalApp] {
        applications.filter { app in
            // An edited one is the user's own.
            guard TerminalApp.defaults.contains(where: { $0.id == app.id && $0.command == app.command }) else { return true }
            if let agent = app.agent { return offeredAgents.contains(agent) }
            return installedCommands.contains(app.command)
        }
    }

    /// Starts `app` as a new session (in `folder`, else where new sessions go). Returns its id.
    @discardableResult
    func launch(_ app: TerminalApp, folder: UUID?? = nil) -> UUID {
        newSession(agent: app.agent ?? .shell, cwd: app.directory, folder: folder,
                   title: app.agent == nil ? app.name : "", input: app.agent == nil ? app.command : nil,
                   application: app.id)
    }

    /// The icon a session shows: its application's, else the agent's it runs (`agent`). Nil while hidden.
    func appIcon(for record: SessionRecord, agent: AgentKind? = nil) -> String? {
        guard workspace.settings.appIcons else { return nil }
        if let id = record.app, let app = application(id) { return app.icon }
        return agentIcon(agent ?? record.agent)
    }

    func agentIcon(_ agent: AgentKind) -> String? {
        guard workspace.settings.appIcons, agent != .shell else { return nil }
        return applications.first { $0.agent == agent }?.icon ?? TerminalApp.defaults.first { $0.agent == agent }?.icon
    }

    /// Adds or replaces (same id) an application.
    func saveApplication(_ app: TerminalApp) {
        var list = applications
        let old = list.first { $0.id == app.id }?.icon
        if let i = list.firstIndex(where: { $0.id == app.id }) {
            list[i] = app
        } else {
            guard list.count < TerminalApp.maxApps else { return }
            list.append(app)
        }
        setApplications(list)
        if let old, old != app.icon { removeIconFile(old) }
    }

    func removeApplication(_ id: String) {
        guard let app = application(id) else { return }
        setApplications(applications.filter { $0.id != id })
        if let p = app.program, !applications.contains(where: { $0.program == p }) { setResumes(p, false) }
        removeIconFile(app.icon)
    }

    func moveApplication(from: Int, to: Int) {
        var list = applications
        guard list.indices.contains(from) else { return }
        let app = list.remove(at: from)
        list.insert(app, at: min(max(0, to), list.count))
        setApplications(list)
    }

    /// Back to the ones Corral ships (the user's own stay, after them).
    func restoreDefaultApplications() {
        var own = applications.filter { a in !TerminalApp.defaults.contains { $0.id == a.id } }
        // Saved before tags skipped the defaults': one sharing a default's tag gets its own.
        var next = (TerminalApp.defaults + own).nextTag
        for i in own.indices where TerminalApp.defaults.contains(where: { $0.tag == own[i].tag }) {
            own[i].tag = next
            next += 1
        }
        setApplications(TerminalApp.defaults + own)
    }

    private func setApplications(_ list: [TerminalApp]) {
        guard list != applications else { return }
        workspace.settings.applications = list
        scheduleSave()
        emit(.settings)
    }

    // MARK: Resume (OSC 7577)

    /// A program in a shell session reported its resume command, or cleared it (nil).
    func noteResume(_ command: ProgramResume.Command?, session id: UUID) {
        guard let r = workspace.sessions[id], r.closedAt == nil, r.agent == .shell,
              live[id]?.status.agent ?? .shell == .shell, r.resume != command else { return }
        workspace.sessions[id]?.resume = command
        scheduleSave()
    }

    /// The command to start a restored shell session with: reported, trusted, its directory still there.
    /// Trust is by name: a bare one found on PATH, no path that could be anything called nvim, and no
    /// argument that runs commands (`-c`, `--cmd`, `+cmd`). Typed only into POSIX shells.
    func resumable(_ r: SessionRecord) -> ProgramResume.Command? {
        guard r.agent == .shell, r.host == nil, let c = r.resume, let first = c.argv.first, !first.contains("/"),
              workspace.settings.resumePrograms.contains(first),
              !c.argv.dropFirst().contains(where: { ["-c", "--cmd"].contains($0) || $0.hasPrefix("+") }),
              AgentLaunch.posixShells.contains(env.loginShell.pathLeaf) else { return nil }
        if let dir = c.cwd {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
        }
        return c
    }

    /// An application's "Start again after a restart": its program in `resumePrograms`.
    func setResumes(_ program: String, _ on: Bool) {
        let list = workspace.settings.resumePrograms
        setResumePrograms(on ? list + [program] : list.filter { $0 != program })
    }

    func setResumePrograms(_ names: [String]) {
        var clean: [String] = []
        for n in names.map({ $0.trimmingCharacters(in: .whitespaces) }) where !n.isEmpty && !n.contains("/") && !clean.contains(n) {
            clean.append(n)
        }
        guard clean != workspace.settings.resumePrograms else { return }
        workspace.settings.resumePrograms = clean
        scheduleSave()
        emit(.settings)
    }

    // MARK: Icon files

    /// Where picked icon images are kept (next to the workspace state).
    var iconsFolder: URL { env.store.url.deletingLastPathComponent().appendingPathComponent("icons", isDirectory: true) }

    /// Copies a picked image into the icons folder; returns its `image:` icon, nil if it isn't an image.
    func importIcon(_ url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.size] as? Int ?? 0) <= Self.maxIconBytes, NSImage(contentsOf: url) != nil else { return nil }
        let name = UUID().uuidString + "." + (url.pathExtension.isEmpty ? "png" : url.pathExtension.lowercased())
        do {
            try FileManager.default.createDirectory(at: iconsFolder, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: iconsFolder.appendingPathComponent(name))
        } catch { return nil }
        return "image:" + name
    }

    static let maxIconBytes = 2 << 20

    /// A picked image no application uses any more.
    func removeIconFile(_ icon: String) {
        guard icon.hasPrefix("image:"), !applications.contains(where: { $0.icon == icon }) else { return }
        let name = String(icon.dropFirst(6))
        guard !name.isEmpty, !name.contains("/") else { return }
        try? FileManager.default.removeItem(at: iconsFolder.appendingPathComponent(name))
        AppIcons.forget(icon)
    }
}
