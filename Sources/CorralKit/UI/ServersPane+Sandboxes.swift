import AppKit
import CorralCore

/// Sandboxes among the servers: each is a row like theirs, made and edited in a sheet of its own.
extension ServersPane {
    static let newSandboxCaption = "Keep an agent away from this Mac: it runs in a container with its own files, out of reach of your home network. Needs Docker."
    static let newSandboxTitle = "New Sandbox…"

    private var sandboxes: SandboxManager { manager.sandboxes }
    private var hosts: [RemoteHost] { manager.workspace.settings.hosts }
    private func tell(_ title: String, _ text: String) { Presenter.tell(title, text, on: page.sheetWindow) }

    enum SandboxAction: Equatable {
        case start, stop, cancel, restart, update

        var title: String {
            switch self {
            case .start: "Start"
            case .stop: "Stop"
            case .cancel: "Cancel"
            case .restart: "Restart"
            case .update: "Update"
            }
        }
    }

    /// What its row offers: the prominent button for what is new or stuck, the plain one for the rest.
    static func actions(_ phase: SandboxManager.Phase, state: HostState, outdated: Bool, unbuilt: Bool, cut: Bool = false) -> (main: SandboxAction?, other: SandboxAction?) {
        switch phase {
        case .starting, .building, .copying: return (nil, .cancel)
        case .stopping, .removing: return (nil, nil)
        case .unknown, .stopped, .failed: return (unbuilt ? .update : nil, .start)
        case .running:
            if case .offline = state { return (.restart, .stop) }
            if cut { return (.restart, .stop) }
            return (unbuilt ? .update : outdated ? .restart : nil, .stop)
        }
    }

    static func status(_ host: RemoteHost, _ phase: SandboxManager.Phase, state: HostState, sessions: Int, use: Docker.Use?,
                       outdated: Bool, unbuilt: Bool, cut: Bool = false, expiry: Date?, now: Date = Date()) -> String {
        var parts: [String] = []
        switch phase {
        case .unknown, .stopped: parts.append(sessions == 0 ? "Stopped, starts with its next session" : "Stopped, starts when you open one of its sessions")
        case .running:
            if case .offline = state { parts.append("Running, but it doesn't answer. Restart it") }
            else if cut { parts.append("Running, but its internet is gone. Restart it") }
            else if case .needsUpdate = state { parts.append("Running, but it needs an update before you can use it here") } else {
                parts += ["Running", sessions == 1 ? "1 session" : "\(sessions) sessions"]
            }
            if let m = use?.memory { parts.append("\(SandboxForm.size(m)) memory") }
        default: parts.append(phase.text)
        }
        if let d = use?.disk { parts.append("\(ByteCountFormatter.string(fromByteCount: d, countStyle: .file)) on disk") }
        if let expiry {
            let days = max(0, Int((expiry.timeIntervalSince(now) / 86400).rounded(.up)))
            parts.append(days <= 1 ? "Removed within a day" : "Removed in \(days) days")
        } else if host.box?.keep == .session { parts.append("For one session") }
        if !phase.isBusy {
            if unbuilt { parts.append("Update available") } else if outdated, !cut, phase == .running { parts.append("Restart it to use what is new") }
        }
        return parts.joined(separator: " · ")
    }

    func refresh(_ r: HostRow, sandbox host: RemoteHost, sessions: Int) {
        let phase = sandboxes.phase(host.id), s = state(host.id)
        let outdated = sandboxes.outdated.contains(host.id), unbuilt = sandboxes.unbuilt.contains(host.id), cut = sandboxes.cut.contains(host.id)
        r.row.caption = Self.status(host, phase, state: s, sessions: sessions, use: sandboxes.use[host.id], outdated: outdated, unbuilt: unbuilt, cut: cut,
                                    expiry: sandboxes.expiry(host))
        let (main, other) = Self.actions(phase, state: s, outdated: outdated, unbuilt: unbuilt, cut: cut)
        r.free.isHidden = true
        for (button, action) in [(r.action, main), (r.retry, other)] {
            button.title = action?.title ?? ""
            button.isHidden = action == nil
            button.setAccessibilityLabel("\(action?.title ?? "") \(host.name)")
        }
        r.edit.isEnabled = phase != .removing
        r.remove.isEnabled = phase != .removing
        r.remove.setAccessibilityLabel("Remove \(host.name)")
        r.edit.setAccessibilityLabel("Edit \(host.name)")
    }

    func refreshSandboxRows() {
        let left = sandboxes.leftovers
        leftoverRow.caption = Self.describe(left) + " of sandboxes that Corral doesn't know any more."
        let rows = [addRow, sandboxRow] + (left.isEmpty ? [] : [leftoverRow])
        if addList.rows.count != rows.count { addList.setRows(rows.compactMap { $0 }) }
        // One started or stopped while the page shows: once for each such change.
        let running = Set(hosts.map(\.id).filter { sandboxes.phase($0) == .running })
        guard !page.windowClosed, running != measured else { return }
        measured = running
        sandboxes.measure()
    }

    /// "1 container, 2 volumes and 1 image".
    static func describe(_ things: [Docker.Thing]) -> String {
        let parts = Docker.Thing.Kind.allCases.compactMap { kind -> String? in
            let n = things.filter { $0.kind == kind }.count
            return n == 0 ? nil : n == 1 ? "1 \(kind.rawValue)" : "\(n) \(kind.rawValue)s"
        }
        return parts.count < 2 ? parts.first ?? "" : parts.dropLast().joined(separator: ", ") + " and " + (parts.last ?? "")
    }

    /// The page shows: what runs, what it uses, what is left over.
    func lookAtSandboxes() {
        sandboxes.look()
        sandboxes.measure()
    }

    func sandboxClicked(_ host: RemoteHost, main: Bool) {
        let (first, other) = Self.actions(sandboxes.phase(host.id), state: state(host.id), outdated: sandboxes.outdated.contains(host.id),
                                          unbuilt: sandboxes.unbuilt.contains(host.id), cut: sandboxes.cut.contains(host.id))
        let n = manager.live.keys.filter { manager.workspace.sessions[$0]?.host == host.id }.count
        func ask(_ what: String, _ then: @escaping () -> Void) {
            guard n > 0 else { return then() }
            Presenter.confirm("\(what) \(host.name)?", (n == 1 ? "Its session ends" : "Its \(n) sessions end")
                + ". Agents continue their conversation and shells start new when the sandbox runs again.", button: what, on: page.sheetWindow, then: then)
        }
        let id = host.id, sandboxes = sandboxes
        switch main ? first : other {
        case .start: sandboxes.start(id) { [weak self] why in if why != .cancelled { self?.tell("Couldn't start \(host.name)", why.text) } }
        case .stop: ask("Stop") { sandboxes.stop(id) }
        case .cancel: sandboxes.cancel(id)
        case .restart: ask("Restart") { sandboxes.restart(id) }
        case .update: sandboxes.update(id)
        case nil: break
        }
    }

    // MARK: Making and editing

    @objc func newSandboxClicked(_ sender: Any?) {
        guard !checkingDocker else { return }
        checkingDocker = true
        // Without Docker all that is chosen now would be for nothing: said first.
        sandboxes.check { [weak self] why in
            guard let self else { return }
            self.checkingDocker = false
            if let why { return self.tell("Docker isn't ready", why.text) }
            let agents = [.claude, .codex, .opencode, .pi].filter(self.manager.installedAgents.contains)
            self.edit(sandbox: .sandbox(name: self.freeName()) { $0.agents = agents.isEmpty ? [.claude] : Array(agents.prefix(1)) }, new: true)
        }
    }

    private func freeName() -> String {
        let taken = Set(hosts.map { $0.name.lowercased() })
        return (["Sandbox"] + (2...hosts.count + 2).map { "Sandbox \($0)" }).first { !taken.contains($0.lowercased()) } ?? "Sandbox"
    }

    /// `form`: again, with what was typed.
    func edit(sandbox host: RemoteHost, new: Bool, form again: SandboxForm? = nil, problem: String = "") {
        let form = again ?? SandboxForm(host, new: new, machine: sandboxes.machine, own: sandboxes.ownFolders, others: sandboxes.given(besides: host.id))
        sandboxForm = form
        let running = sandboxes.phase(host.id) == .running
        let a = NSAlert(new ? "New sandbox" : "Edit \(host.name)", !problem.isEmpty ? problem
            : new ? "Corral builds it when its first session starts. That can take a few minutes." : running ? "Changes apply when it starts the next time." : "",
            buttons: [new ? "Create" : "Save", "Cancel"])
        a.accessoryView = form
        a.window.initialFirstResponder = form.name
        form.tell = { [weak a] in Presenter.tell("This folder can't be used like that", $0, on: a?.window) }
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self else { return }
            self.sandboxForm = nil
            guard r == .alertFirstButtonReturn else { return }
            switch form.host(taken: self.hosts.filter { $0.id != host.id }.map(\.name)) {
            case .failure(let e):
                form.removeFromSuperview()
                DispatchQueue.main.async { self.edit(sandbox: host, new: new, form: form, problem: e.why) }
            case .success(let changed):
                if new { self.manager.setHosts(self.hosts + [changed]) } else {
                    self.manager.setHosts(self.hosts.map { old in
                        guard old.id == changed.id else { return old }
                        // A session may have opened or closed meanwhile.
                        var next = changed
                        if next.box?.keep == .session { next.box?.closedAt = old.box?.closedAt }
                        return next
                    })
                }
                self.sandboxes.look()
                self.sandboxes.sessionsChanged()
            }
        }
    }

    // MARK: Removing

    func remove(sandbox host: RemoteHost) {
        let sessions = manager.workspace.sessions.values.filter { $0.host == host.id }.count
        let shared = host.box?.folders.contains { $0.access != .copy } == true
        Presenter.confirm("Remove \(host.name)?", "This deletes the sandbox with all its files"
            + (sessions == 0 ? "" : sessions == 1 ? ", its session and that conversation" : ", its \(sessions) sessions and their conversations")
            + ". You can't undo this." + (shared ? " The folders of this Mac that it uses stay." : ""),
            button: "Remove", destructive: true, on: page.sheetWindow) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let why = await self.sandboxes.remove(host.id) else { return }
                let a = NSAlert("Couldn't remove \(host.name)", why.text + "\n\nYou can also remove it only from Corral. What Docker still has of it is then listed here as left over.",
                                buttons: ["OK", "Remove Only from Corral"])
                Presenter.alert(a, self.page.sheetWindow) { [weak self] r in
                    guard r == .alertSecondButtonReturn, let self else { return }
                    self.sandboxes.forget(host.id)
                    self.sandboxes.look()
                }
            }
        }
    }

    @objc func leftoversClicked(_ sender: Any?) {
        let left = sandboxes.leftovers
        guard !left.isEmpty else { return }
        let names = left.prefix(8).map(\.name).joined(separator: "\n") + (left.count > 8 ? "\nand \(left.count - 8) more" : "")
        Presenter.confirm("Remove what is left over?", "This deletes \(Self.describe(left)) in Docker, with all files in them. You can't undo this.\n\n\(names)",
                          button: "Remove", destructive: true, on: page.sheetWindow) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let why = await self.sandboxes.removeLeftovers(left) else { return }
                self.tell("Couldn't remove everything", why.text)
            }
        }
    }
}
