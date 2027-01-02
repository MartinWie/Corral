import AppKit
import CorralCore
import LocalAuthentication

/// Settings › Servers: the machines Corral reaches over SSH, where each connection stands and what moves
/// it on (log in, install, retry). Adding offers the hosts in the ssh config and on the tailnet.
final class ServersPane: NSObject {
    let manager: SessionManager
    private(set) var page: SettingsPage!
    private(set) var list: SettingsList!
    private(set) var rows: [UUID: HostRow] = [:]
    private(set) var emptyRow: SettingsRow!
    private(set) var addRow: SettingsRow!
    let addField = ChoiceField()
    let addButton = QuietButton(title: "Add", kind: .prominent)
    private(set) var addList: SettingsList!
    private(set) var sandboxRow: SettingsRow!
    let sandboxButton = QuietButton(title: ServersPane.newSandboxTitle)
    /// What Docker still has of sandboxes that are gone.
    private(set) var leftoverRow: SettingsRow!
    let leftoverButton = QuietButton(title: "Remove…")
    /// The sandbox sheet while it shows.
    var sandboxForm: SandboxForm?
    var checkingDocker = false
    /// The sandboxes that ran when their memory was asked.
    var measured: Set<UUID> = []
    private(set) var suggestions: [HostDiscovery.Suggestion] = []
    /// What the field lists: suggestions not saved yet, by title.
    private(set) var offered: [(title: String, suggestion: HostDiscovery.Suggestion)] = []
    private(set) var asking: Set<UUID> = []
    private func isBusy(_ id: UUID) -> Bool { asking.contains(id) || manager.hosts.isCopying(id) }
    /// The Add or Edit sheet while it shows.
    private(set) var form: HostForm?
    /// Where the key menu looks.
    var sshDir = NSHomeDirectory() + "/.ssh"
    private var loading = false
    /// Whether each connected server starts after a restart, as it said itself (nil: no answer yet), and the run of it that was asked.
    private(set) var starts: [UUID: (instance: String, status: Autostart.Status?)] = [:]
    /// Being changed.
    private var changing: Set<UUID> = []
    /// Just installed: asked about a start after a restart once the server says it can.
    private var fresh: Set<UUID> = []
    /// Chosen in Edit: done once the server answers, which a new address delays.
    private var wanted: [UUID: Bool] = [:]
    /// Name and address per saved host: the rows are rebuilt when it changes.
    private var signature: [String]?

    /// Seams for tests.
    var state: (UUID) -> HostState
    var discover: @MainActor () async -> [HostDiscovery.Suggestion]
    var probe: @MainActor (RemoteHost) async -> Result<HostInstaller.Probe, HostInstaller.Failure>
    var install: @MainActor (RemoteHost, HostInstaller.Probe) async -> Result<Void, HostInstaller.Failure>
    /// Deletes Corral from the host (`HostInstaller.uninstall`).
    var uninstall: @MainActor (RemoteHost) async -> Result<Void, HostInstaller.Failure>
    /// Lets the host's user manager outlive logins (`loginctl enable-linger`).
    var keepRunning: @MainActor (RemoteHost) async -> Result<Void, HostInstaller.Failure>
    /// Asks a server whether it starts after a restart, or changes that first (`Autostart`).
    var startup: (UUID, Bool?, @escaping ([String: Any]?) -> Void) -> Void
    var passwords: Passwords
    /// Touch ID or the password before iPhones may reach a server from more networks (tests: a stub).
    var authenticate: (String, @escaping (Bool) -> Void) -> Void = { reason, done in
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    /// Where passwords go (tests keep theirs in memory).
    struct Passwords {
        var save: (String, RemoteHost) -> Void
        /// One saved for the host's current address.
        var has: (RemoteHost) -> Bool
        var remove: (UUID) -> Void

        static let keychain = Passwords(save: { HostPasswords.save($0, for: $1) }, has: { HostPasswords.password(for: $0) != nil },
                                        remove: { HostPasswords.remove($0) })

        /// Never the Keychain (tests).
        static func memory() -> Passwords {
            final class Box { var saved: [UUID: String] = [:] }
            let box = Box()
            final class Bound { var at: [UUID: String] = [:] }
            let bound = Bound()
            return Passwords(save: { box.saved[$1.id] = $0; bound.at[$1.id] = $1.binding },
                             has: { box.saved[$0.id] != nil && bound.at[$0.id] == $0.binding },
                             remove: { box.saved[$0] = nil })
        }
    }

    /// A session on a host as its server lists it.
    final class HostRow {
        let id: UUID
        let row: SettingsRow
        let action = QuietButton(title: "", kind: .prominent)
        let retry = QuietButton(title: "Retry", target: nil, action: nil)
        let edit = QuietButton(title: "Edit", target: nil, action: nil)
        /// Deletes copies of PI folders the host no longer uses, once its copy limit is reached.
        let free = QuietButton(title: "Free Up Space…", target: nil, action: nil)
        let remove: GhostButton
        var kind: Action?

        init(id: UUID, row: SettingsRow, remove: GhostButton) {
            self.id = id
            self.row = row
            self.remove = remove
        }
    }

    enum Action: Equatable {
        case logIn, install, update, restart, keepRunning

        var title: String {
            switch self {
            case .logIn: return "Log In"
            case .install: return "Install"
            case .update: return "Update"
            case .restart: return "Restart Server"
            case .keepRunning: return "Keep Running"
            }
        }
    }

    static let startTitle = "Start after a restart"
    static let emptyCaption = "Add a computer that you can reach with SSH. Corral asks you before it installs anything there."
    static let addCaption = "Enter a host from your SSH settings, user@host or a computer on your Tailscale network."

    init(manager: SessionManager) {
        self.manager = manager
        // Off in tests (no ssh): nor the Keychain.
        passwords = manager.hosts.connects ? .keychain : .memory()
        state = { [unowned manager] in manager.hosts.state($0) }
        discover = { @MainActor [unowned manager] in
            guard manager.hosts.connects else { return [] }
            let env = manager.hosts.environment()
            return await HostDiscovery.suggestions(environment: env)
        }
        probe = { @MainActor [unowned manager] host in await HostInstaller(host: host, environment: manager.hosts.environment(for: host)).probe() }
        install = { @MainActor [unowned manager] host, probe in await manager.hosts.installServer(on: host, probe: probe) }
        uninstall = { @MainActor [unowned manager] host in
            guard manager.hosts.connects else { return .failure(.failed("Not connecting to servers")) }
            return await HostInstaller(host: host, environment: manager.hosts.environment(for: host)).uninstall()
        }
        keepRunning = { @MainActor [unowned manager] host in
            guard manager.hosts.connects else { return .failure(.failed("Not connecting to servers")) }
            return await HostInstaller(host: host, environment: manager.hosts.environment(for: host)).enableLinger()
        }
        startup = { [unowned manager] id, on, reply in
            var m: [String: Any] = ["t": Autostart.feature]
            m["on"] = on
            manager.hosts.request(id, m, reply)
        }
        super.init()
        build()
        refresh()
    }

    private func build() {
        page = SettingsPage(title: SettingsPane.servers.title, subtitle: SettingsPane.servers.subtitle)
        emptyRow = SettingsRow(title: "No servers yet", caption: Self.emptyCaption)
        list = SettingsList([emptyRow])
        page.addSection("Servers", list)

        addField.placeholderString = "host or user@host"
        // Return adds; picking from its list only fills it in.
        addField.onReturn = { [weak self] in self?.addClicked(nil) }
        addField.setAccessibilityLabel("Server to add")
        addField.translatesAutoresizingMaskIntoConstraints = false
        addField.widthAnchor.constraint(equalToConstant: FieldBox.width).isActive = true
        addButton.wire(self, #selector(addClicked(_:)))
        let accessory = SettingsRow.controls([addField, addButton])
        addRow = SettingsRow(title: "Add a server", caption: Self.addCaption, accessory: accessory)
        sandboxButton.wire(self, #selector(newSandboxClicked(_:)))
        sandboxRow = SettingsRow(title: "Add a sandbox", caption: Self.newSandboxCaption, accessory: sandboxButton)
        leftoverButton.wire(self, #selector(leftoversClicked(_:)))
        leftoverRow = SettingsRow(title: "Left over in Docker", caption: "", accessory: leftoverButton)
        addList = SettingsList([addRow, sandboxRow])
        page.addSection(nil, addList)
    }

    // MARK: State

    private var hosts: [RemoteHost] { manager.workspace.settings.hosts }

    private func sessionCounts() -> [UUID: Int] { manager.openSessionsPerHost() }

    /// Rows from the saved hosts, captions and buttons from their connections.
    func refresh() {
        let hosts = hosts
        askStarts()
        let sig = hosts.map { "\($0.id) \($0.name) \($0.target)" }
        if sig != signature {
            signature = sig
            var next: [UUID: HostRow] = [:]
            for host in hosts { next[host.id] = rows[host.id] ?? makeRow(host) }
            for host in hosts { next[host.id]?.row.titleLabel.stringValue = host.name }
            rows = next
            list.setRows(hosts.isEmpty ? [emptyRow] : hosts.compactMap { rows[$0.id]?.row })
            fillField()
        }
        let counts = sessionCounts()
        for host in hosts {
            guard let r = rows[host.id] else { continue }
            guard host.box == nil else {
                refresh(r, sandbox: host, sessions: counts[host.id] ?? 0)
                continue
            }
            let s = state(host.id), busy = isBusy(host.id)
            let behind = manager.hosts.behind(host.id), restart = manager.hosts.awaitsRestart(host.id)
            let usage = manager.mirrors.usage[host.id]
            r.row.caption = host.target + " · " + Self.status(s, installing: busy, sessions: counts[host.id] ?? 0)
                + (busy ? "" : restart ? " · Update installed. Restart the server to use it" : behind ? " · Update available" : "")
                + (starts[host.id]?.status?.on == true ? " · Starts after a restart" : "")
                + (usage?.full == true ? " · Copy limit reached. Corral copies no new conversations (Settings › Sessions)" : "")
            r.free.isHidden = usage?.full != true || (usage?.old ?? 0) == 0
            r.free.setAccessibilityLabel("Free up space for \(host.name)")
            r.kind = busy ? nil : Self.action(s, host: host, behind: behind, awaitsRestart: restart)
            r.action.title = r.kind?.title ?? ""
            r.action.isHidden = r.kind == nil
            r.action.setAccessibilityLabel("\(r.kind?.title ?? "") \(host.name)")
            r.retry.isHidden = busy || !Self.retries(s)
            r.retry.setAccessibilityLabel("Retry \(host.name)")
            r.remove.setAccessibilityLabel("Remove \(host.name)")
            r.edit.setAccessibilityLabel("Edit \(host.name)")
        }
        refreshSandboxRows()
    }

    // MARK: Start after a restart

    private static func startsAt(_ host: RemoteHost, _ info: HostInfo?) -> String {
        info?.os == "darwin" ? "when you log in on \(host.name)" : "when \(host.name) starts"
    }

    /// Edit's checkbox: on or off, whether it can be changed now, and a note below it.
    func startChoice(_ host: RemoteHost) -> HostForm.Start {
        guard let status = starts[host.id]?.status else { return .init(on: false, enabled: false, note: "You can change this while the server is connected.") }
        let note = "Corral's server starts \(Self.startsAt(host, state(host.id).info)), so triggers of its bots also run before this Mac connects."
        return .init(on: status.on, enabled: (status.on || status.why == nil) && !changing.contains(host.id), note: status.on ? note : status.why ?? note)
    }

    /// Asks each server once per connection, or again (`again`: the page shows, it may have been changed there).
    func askStarts(again: Bool = false) {
        starts = starts.filter { id, _ in hosts.contains { $0.id == id } && state(id).isConnected }
        guard !page.windowClosed || again else { return }
        for host in hosts where host.box == nil {
            let id = host.id
            guard let instance = state(id).info?.instance, again || starts[id]?.instance != instance, !changing.contains(id) else { continue }
            starts[id] = (instance, starts[id]?.instance == instance ? starts[id]?.status : nil)
            startup(id, nil) { [weak self] in self?.started(host, instance, $0) }
        }
    }

    private func started(_ host: RemoteHost, _ instance: String, _ reply: [String: Any]?) {
        guard starts[host.id]?.instance == instance, !changing.contains(host.id), let status = Autostart.Status(wire: reply) else { return }
        if starts[host.id]?.status != status {
            starts[host.id]?.status = status
            refresh()
        }
        if let on = wanted.removeValue(forKey: host.id), on != status.on {
            if on, status.needsLinger { return askStart(host, needsLinger: true, decline: "Cancel") }
            return setStart(host, on, linger: false)
        }
        guard fresh.remove(host.id) != nil, !status.on, status.why == nil, !page.windowClosed else { return }
        askStart(host, needsLinger: status.needsLinger, decline: "Not Now")
    }

    private func askStart(_ host: RemoteHost, needsLinger: Bool, decline: String) {
        let a = NSAlert("Start Corral's server on \(host.name) after a restart?",
                        "It starts \(Self.startsAt(host, state(host.id).info)). Triggers of its bots then run, and your iPhones can get notifications, before "
                        + "this Mac connects. It ends by itself when it has nothing to do."
                        + (needsLinger ? " For this, Corral also lets your programs on \(host.name) run while you are not logged in, with the command "
                            + "“loginctl enable-linger”." : ""),
                        buttons: ["Start After a Restart", decline])
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self, self.saved(host) else { return }
            self.setStart(host, true, linger: needsLinger)
        }
    }

    private func setStart(_ host: RemoteHost, _ on: Bool, linger: Bool) {
        guard changing.insert(host.id).inserted else { return }
        Task { @MainActor [weak self] in
            if linger, case .failure(let f)? = await self?.keepRunning(host) {
                return self?.changed(host, nil, why: Self.describe(f)) ?? ()
            }
            self?.startup(host.id, on) { [weak self] reply in
                self?.changed(host, Autostart.Status(wire: reply), why: reply?["error"] as? String ?? "\(host.name) didn't answer.")
            }
        }
    }

    /// Shown is what the server says now, or what it said last.
    private func changed(_ host: RemoteHost, _ status: Autostart.Status?, why: String) {
        changing.remove(host.id)
        if let status, starts[host.id] != nil { starts[host.id]?.status = status }
        refresh()
        if status == nil { alert("Couldn't change \(host.name)", why) }
    }

    private func makeRow(_ host: RemoteHost) -> HostRow {
        let remove = GhostButton.remove(self, #selector(removeClicked(_:)))
        let accessory = SettingsRow.controls()
        let row = SettingsRow(title: host.name, caption: host.target, accessory: accessory)
        let r = HostRow(id: host.id, row: row, remove: remove)
        r.action.wire(self, #selector(actionClicked(_:)))
        r.retry.wire(self, #selector(retryClicked(_:)))
        r.edit.wire(self, #selector(editClicked(_:)))
        r.free.wire(self, #selector(freeClicked(_:)))
        r.free.isHidden = true
        for v in [r.free, r.action, r.retry, r.edit, remove] { accessory.addArrangedSubview(v) }
        return r
    }

    /// `sessions`: what runs there now (hello's count is from when it connected).
    static func status(_ s: HostState, installing: Bool = false, sessions: Int? = nil) -> String {
        if installing { return "Installing Corral's server…" }
        switch s {
        case .connecting: return "Connecting…"
        case .connected(let info):
            let logout = info.logoutEnds ? "sessions end when you log out there" : nil
            let n = sessions ?? info.sessions
            return (["Connected", info.osName].compactMap { $0 } + [n == 1 ? "1 session" : "\(n) sessions", logout].compactMap { $0 })
                .joined(separator: " · ")
        case .offline(let why): return "Offline. \(sentence(why)) Corral tries again."
        case .needsLogin(let why): return "SSH needs you to log in: \(sentence(why))"
        case .needsInstall: return "Corral isn't installed on this server yet."
        case .needsUpdate: return "Corral on this server needs an update before you can use it here. Its sessions keep running."
        case .stopped: return "Not connected."
        }
    }

    /// `behind`: connected to an older server than this app's; `awaitsRestart`: its new files are in place.
    static func action(_ s: HostState, host: RemoteHost, behind: Bool = false, awaitsRestart: Bool = false) -> Action? {
        if awaitsRestart { return .restart }
        if case .connected = s, behind { return .update }
        switch s {
        case .needsLogin: return host.via == nil ? .logIn : nil
        case .needsInstall: return .install
        case .needsUpdate: return .update
        case .connected(let info) where info.logoutEnds: return .keepRunning
        default: return nil
        }
    }

    static func retries(_ s: HostState) -> Bool {
        switch s {
        case .offline, .needsLogin, .needsUpdate: return true
        default: return false
        }
    }

    private static func sentence(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.hasSuffix(".") ? t : t + "."
    }

    /// A short name for what was typed: the host of `user@host:port` or `ssh://…`.
    static func name(for target: String) -> String {
        var s = Substring(target)
        if s.hasPrefix("ssh://") { s = s.dropFirst(6) }
        if let at = s.lastIndex(of: "@") { s = s[s.index(after: at)...] }
        if s.hasPrefix("["), let end = s.firstIndex(of: "]") { s = s[s.index(after: s.startIndex)..<end] }
        else if let colon = s.firstIndex(of: ":") { s = s[..<colon] }
        if s.hasSuffix("/") { s = s.dropLast() }
        return s.isEmpty ? target : String(s)
    }

    /// ssh destinations only: Log In types the target at a shell prompt, and a peer names itself on the tailnet.
    static func isTarget(_ t: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@:%+/[]-")
        return !t.isEmpty && !t.hasPrefix("-") && t.unicodeScalars.allSatisfy(allowed.contains)
    }

    /// `name`: instead of the suggestion's own (two peers can share one).
    static func title(_ s: HostDiscovery.Suggestion, name: String? = nil) -> String {
        let n = name ?? s.name
        switch s.source {
        case .sshConfig: return n
        case .tailscale: return n + (s.online ? " · Tailscale" : " · Tailscale, offline")
        }
    }

    // MARK: Suggestions

    /// Reads the ssh config and the tailnet again (each time the page shows: either may have changed).
    func loadSuggestions() {
        guard !loading else { return }
        loading = true
        Task { @MainActor [weak self] in
            guard let found = await self?.discover(), let self else { return }
            self.loading = false
            self.suggestions = found
            self.fillField()
        }
    }

    private func fillField() {
        let saved = Set(hosts.map { $0.target.lowercased() })
        let fresh = suggestions.filter { !saved.contains($0.target.lowercased()) && Self.isTarget($0.target) }
        let counts = Dictionary(fresh.map { (Self.title($0), 1) }, uniquingKeysWith: +)
        offered = fresh.map { s in (counts[Self.title(s), default: 0] > 1 ? Self.title(s, name: s.target) : Self.title(s), s) }
        addField.offer(offered.map(\.title))
    }

    // MARK: Actions

    @objc func addClicked(_ sender: Any?) {
        let text = addField.stringValue.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        let draft: RemoteHost
        if let s = offered.first(where: { $0.title == text })?.suggestion {
            draft = RemoteHost(name: s.name, target: s.target)
        } else {
            draft = RemoteHost(name: Self.isTarget(text) ? Self.name(for: text) : "", target: text)
        }
        edit(draft, new: true)
    }

    @objc func editClicked(_ sender: NSButton) {
        guard let host = host(for: sender, { $0.edit }) else { return }
        if host.box != nil { return edit(sandbox: host, new: false) }
        edit(host, new: false)
    }

    /// The sheet with name, address, port and key; saves when they make an ssh destination.
    private func edit(_ draft: RemoteHost, new: Bool) {
        guard form == nil else { return }
        let f = HostForm(host: draft, keys: HostDiscovery.privateKeys(in: sshDir), hasPassword: !new && passwords.has(draft),
                         start: new ? nil : startChoice(draft))
        form = f
        let a = NSAlert(new ? "Add a server" : "Edit \(draft.name)",
                        "To use your own SSH settings, leave User empty and keep “SSH settings and agent”.",
                        buttons: [new ? "Add" : "Save", "Cancel"])
        a.accessoryView = f.view
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self else { return }
            self.form = nil
            guard r == .alertFirstButtonReturn else { return }
            switch f.host(draft) {
            case .failure(let e):
                self.alert("Couldn't save the server", e.why)
            case .success(let (host, password)):
                if self.hosts.contains(where: { $0.id != host.id && $0.target.lowercased() == host.target.lowercased() && $0.port == host.port }) {
                    return self.alert("\(host.target) is already a server", "")
                }
                let order = PhoneReach.allCases
                if (order.firstIndex(of: host.phoneReach) ?? 0) > (order.firstIndex(of: draft.phoneReach) ?? 0) {
                    let wider = host.phoneReach == .anywhere ? "from any network" : "from local networks too"
                    return self.authenticate("let iPhones reach \(host.name) \(wider)") { [weak self] ok in
                        if ok { self?.save(host, password: password, new: new, start: f.startChange) }
                    }
                }
                self.save(host, password: password, new: new, start: f.startChange)
            }
        }
    }

    private func save(_ host: RemoteHost, password: String?, new: Bool, start: Bool?) {
        // Before the connection starts: ssh asks for it at once.
        if let password { passwords.save(password, host) }
        else if !host.usesPassword { passwords.remove(host.id) }
        if new {
            addField.stringValue = ""
            manager.setHosts(hosts + [host])
        } else {
            manager.setHosts(hosts.map { $0.id == host.id ? host : $0 })
            // A new password for the same address: no reconnect from the change itself.
            if password != nil { manager.hosts.retry(host.id) }
            if let start {
                wanted[host.id] = start
                askStarts(again: true)
            }
        }
    }

    private func host(for sender: NSView, _ match: (HostRow) -> NSView) -> RemoteHost? {
        guard let id = rows.values.first(where: { match($0) === sender })?.id else { return nil }
        return hosts.first { $0.id == id }
    }

    @objc func actionClicked(_ sender: NSButton) {
        if let host = host(for: sender, { $0.action }), host.box != nil { return sandboxClicked(host, main: true) }
        guard let host = host(for: sender, { $0.action }), let kind = rows[host.id]?.kind else { return }
        switch kind {
        case .logIn: logIn(host)
        case .install, .update: installOn(host, update: kind == .update)
        case .restart: askRestart(host)
        case .keepRunning: askKeepRunning(host)
        }
    }

    /// The updated server takes over: the old one ends with its sessions (agents resume, shells start
    /// again where they were).
    private func askRestart(_ host: RemoteHost) {
        let a = NSAlert("Restart Corral's server on \(host.name)?")
        var sessions = ""
        let runs = switch state(host.id) { case .connected, .needsUpdate: true; default: false }
        if runs, let n = sessionCounts()[host.id], n > 0 {
            sessions = n == 1 ? "Its session there ends: " : "Its \(n) sessions there end: "
        }
        a.informativeText = sessions + (sessions.isEmpty ? "" : "agents continue their conversation and shells start new in the same folder. ")
            + "The server then runs the new version."
        a.addButton(withTitle: "Restart")
        a.addButton(withTitle: "Cancel")
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self, self.saved(host) else { return }
            self.manager.restartHostServer(host.id)
        }
    }

    @objc func retryClicked(_ sender: NSButton) {
        guard let host = host(for: sender, { $0.retry }) else { return }
        if host.box != nil { return sandboxClicked(host, main: false) }
        manager.hosts.retry(host.id)
    }

    @objc func freeClicked(_ sender: NSButton) {
        guard let host = host(for: sender, { $0.free }), let old = manager.mirrors.usage[host.id]?.old, old > 0 else { return }
        let size = ByteCountFormatter.string(fromByteCount: old, countStyle: .file)
        Presenter.confirm("Delete old copies from \(host.name)?",
                          "They take up \(size): copies of PI conversations from folders that \(host.name) no longer uses. Search on this Mac "
                          + "will no longer find them. Nothing changes on \(host.name).", button: "Delete", on: page.window) { [weak self] in
            self?.manager.mirrors.deleteOldCopies(host.id) { [weak self] in
                self?.manager.mirrors.sync(host.id)
                self?.refresh()
            }
        }
    }

    @objc func removeClicked(_ sender: NSButton) {
        guard let host = host(for: sender, { $0.remove }) else { return }
        if host.box != nil { return remove(sandbox: host) }
        let a = NSAlert("Remove \(host.name)?", "Corral disconnects, and its sessions on that server end. “Uninstall and Remove” also deletes "
            + "Corral's files there." + (manager.bots.hasTriggers(on: host.id) && !manager.hosts.state(host.id).isConnected
                ? " The server isn't connected, so triggers of its bots keep running. To stop them, connect it first." : "")
            + (manager.push.isOn && !manager.hosts.state(host.id).isConnected ? " It can also keep notifying your iPhones until you connect it again." : "")
            + (!manager.workspace.settings.phones.isEmpty && !manager.hosts.state(host.id).isConnected ? " The keys of your iPhones stay on that server." : "")
            + (starts[host.id]?.status?.on == true ? " Corral's server no longer starts after a restart there."
                : !manager.hosts.state(host.id).isConnected ? " If Corral's server starts after a restart there, it keeps doing so." : ""),
            buttons: ["Remove", "Uninstall and Remove", "Cancel"])
        let here = NSButton(checkboxWithTitle: "Remove its sessions from this Mac (Closed, search, copies)", target: nil, action: nil)
        let there = NSButton(checkboxWithTitle: "Delete its Claude and PI conversations on \(host.name)", target: nil, action: nil)
        if !manager.hosts.state(host.id).isConnected { there.isEnabled = false }
        let box = NSStackView(views: [here, there])
        box.orientation = .vertical
        box.alignment = .leading
        box.frame.size = box.fittingSize
        a.accessoryView = box
        Presenter.alert(a, page.window) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn || r == .alertSecondButtonReturn else { return }
            let uninstall = r == .alertSecondButtonReturn, purge = here.state == .on
            let remove = { [weak self] in
                guard let self else { return }
                if uninstall { self.uninstallFrom(host, purge: purge) } else { self.forget(host, purge: purge) }
            }
            guard there.state == .on, there.isEnabled else { return remove() }
            self.manager.deleteConversations(on: host.id) { [weak self] count in
                guard count == nil else { return remove() }
                self?.alert("Couldn't delete the conversations on \(host.name)",
                            "\(host.name) didn't confirm that it deleted them all. The server stays in the list.")
            }
        }
    }

    private func forget(_ host: RemoteHost, purge: Bool = false) {
        manager.setHosts(hosts.filter { $0.id != host.id })
        passwords.remove(host.id)
        fresh.remove(host.id)
        wanted[host.id] = nil
        if purge { manager.forgetHost(host.id) }
    }

    /// Uninstalled while still saved (a password host's ssh needs it), removed once done; kept on failure.
    private func uninstallFrom(_ host: RemoteHost, purge: Bool = false) {
        guard !isBusy(host.id) else { return }
        asking.insert(host.id)
        refresh()
        Task { @MainActor [weak self] in
            guard let result = await self?.uninstall(host), let self else { return }
            self.asking.remove(host.id)
            switch result {
            case .success: self.forget(host, purge: purge)
            case .failure(let f):
                self.refresh()
                self.alert("Couldn't uninstall from \(host.name)", Self.describe(f))
            }
        }
    }

    private func askKeepRunning(_ host: RemoteHost) {
        Presenter.confirm("Keep sessions on \(host.name) running after you log out?", "\(host.name) stops your programs when you log out. Corral can change that with the command “loginctl enable-linger”. "
            + "This works for new sessions. Sessions that run now still end when you log out.", button: "Keep Running", on: page.sheetWindow) { [weak self] in
            Task { @MainActor [weak self] in
                guard let result = await self?.keepRunning(host), let self else { return }
                if case .failure(let f) = result { self.alert("Couldn't change \(host.name)", Self.describe(f)) }
            }
        }
    }

    static func describe(_ f: HostInstaller.Failure) -> String {
        switch f {
        case .unreachable(.needsLogin(let why)): return "SSH needs you to log in: \(sentence(why))"
        case .unreachable(.offline(let why)): return sentence(why)
        case .unreachable(let s): return status(s)
        case .failed(let why): return sentence(why)
        }
    }

    /// ssh in a terminal session: there the user can answer what Corral's connection can't (a password, a
    /// passphrase, a new host key), then Retry.
    private func logIn(_ host: RemoteHost) {
        guard Self.isTarget(host.target) else { return }
        _ = manager.newSession(agent: .shell, input: host.loginCommand, name: "Log in to \(host.name)", host: .some(nil))
        manager.ui?.window?.makeKeyAndOrderFront(nil)
    }

    /// Checks what the host is, asks, copies the server there, then connects again.
    private func installOn(_ host: RemoteHost, update: Bool) {
        guard !isBusy(host.id) else { return }
        asking.insert(host.id)
        refresh()
        Task { @MainActor [weak self] in
            guard let probed = await self?.probe(host), let self else { return }
            guard self.saved(host) else { return self.finish(host, nil) }
            switch probed {
            case .failure(let f):
                self.finish(host, f)
            case .success(let p) where !p.supported:
                self.finish(host, .failed("Corral's server needs a Mac with Apple silicon or 64-bit Linux (ARM or Intel). \(host.name) runs \(p.os) on \(p.arch)."))
            case .success(let p):
                let a = NSAlert(update ? "Update Corral's server on \(host.name)?" : "Install Corral's server on \(host.name)?",
                                update ? SessionManager.updateNote(host.name)
                                    : "Corral copies its server and hooks to \(host.name), where they run as your user.",
                                buttons: [update ? "Update" : "Install", "Cancel"])
                // Settings closed meanwhile: nobody to ask.
                guard !self.page.windowClosed else { return self.finish(host, nil) }
                Presenter.alert(a, self.page.window) { [weak self] r in
                    guard let self else { return }
                    guard r == .alertFirstButtonReturn, self.saved(host) else { return self.finish(host, nil) }
                    Task { @MainActor [weak self] in
                        guard let result = await self?.install(host, p), let self else { return }
                        switch result {
                        case .success:
                            if update { self.manager.restartHostServer(host.id) } else {
                                self.fresh.insert(host.id)
                                self.manager.hosts.retry(host.id)
                            }
                            self.finish(host, nil)
                        case .failure(let f):
                            self.finish(host, f)
                        }
                    }
                }
            }
        }
    }

    private func finish(_ host: RemoteHost, _ failure: HostInstaller.Failure?) {
        asking.remove(host.id)
        refresh()
        switch failure {
        case nil: break
        case .unreachable(.needsLogin(let why))?: alert("Couldn't reach \(host.name)", "SSH needs you to log in: \(Self.sentence(why))")
        case .unreachable(.offline(let why))?: alert("Couldn't reach \(host.name)", Self.sentence(why))
        case .unreachable(let s)?: alert("Couldn't reach \(host.name)", Self.status(s))
        case .failed(let why)?: alert("Couldn't install Corral's server on \(host.name)", Self.sentence(why))
        }
    }

    /// Still saved at the same address (it may be removed or changed while the host answers).
    private func saved(_ host: RemoteHost) -> Bool {
        hosts.contains { $0.id == host.id && $0.target == host.target && $0.via == host.via }
    }

    /// On the Settings window, or app-modal while it's closed.
    private func alert(_ title: String, _ text: String) { Presenter.tell(title, text, on: page.sheetWindow) }

    /// Rows shown are recolored with the window's; these may be off screen.
    func applyTheme() {
        for r in rows.values {
            r.remove.surface = .card
        }
        emptyRow.applyColors()
    }
}

/// Add and Edit's fields: name, host, user, port, and how ssh signs in (its config and agent, a key file,
/// or a password Corral keeps in the Keychain).
final class HostForm: NSObject {
    let name = BoxField()
    let hostname = BoxField()
    let user = BoxField()
    let port = BoxField()
    let auth = Dropdown()
    let key = Dropdown()
    let password = BoxSecureField()
    let phones = Dropdown()
    /// Whether the server starts after a restart (Edit only).
    struct Start {
        var on: Bool, enabled: Bool, note: String
    }
    private let start: Start?
    let startBox = NSButton(checkboxWithTitle: ServersPane.startTitle, target: nil, action: nil)
    let startNote = NSTextField(wrappingLabelWithString: "")
    /// What the user changed it to; nil: nothing.
    var startChange: Bool? { start.flatMap { $0.on == (startBox.state == .on) ? nil : !$0.on } }
    private(set) var view: NSView!
    private var grid: NSGridView!
    /// A password is saved for this host: an empty field keeps it.
    private let hasPassword: Bool
    static let sshKeys = "SSH settings and agent"
    static let keyFile = "Key file"
    static let passwordAuth = "Password"
    static let choose = "Choose…"

    enum Auth: Int { case ssh, key, password }
    static let phoneTitles: [PhoneReach: String] = [.tailnet: "Tailscale only", .lan: "Tailscale and local network", .anywhere: "Any network"]

    init(host: RemoteHost, keys: [String], hasPassword: Bool, start: Start? = nil) {
        self.hasPassword = hasPassword
        self.start = start
        super.init()
        name.stringValue = host.name
        name.placeholderString = "Name in Corral"
        hostname.stringValue = host.hostname
        hostname.placeholderString = "example.com, an IP address or an SSH host name"
        user.stringValue = host.user ?? ""
        user.placeholderString = "From your SSH settings"
        port.stringValue = host.port.map(String.init) ?? ""
        port.placeholderString = "22"
        auth.addItems(withTitles: [Self.sshKeys, Self.keyFile, Self.passwordAuth])
        auth.selectItem(at: host.usesPassword ? Auth.password.rawValue : host.identityFile != nil ? Auth.key.rawValue : Auth.ssh.rawValue)
        auth.target = self
        auth.action = #selector(authChosen(_:))
        for path in keys { addKey(path) }
        if let current = host.identityFile, !keys.contains(current) { addKey(current) }
        key.addItem(withTitle: Self.choose)
        if let current = host.identityFile, let i = key.itemArray.firstIndex(where: { $0.representedObject as? String == current }) {
            key.selectItem(at: i)
        }
        key.target = self
        key.action = #selector(keyChosen(_:))
        password.placeholderString = hasPassword ? "Saved in your Keychain" : "Corral saves it in your Keychain"
        for reach in PhoneReach.allCases {
            phones.addItem(withTitle: Self.phoneTitles[reach] ?? reach.rawValue)
            phones.lastItem?.representedObject = reach.rawValue
        }
        phones.selectItem(at: PhoneReach.allCases.firstIndex(of: host.phoneReach) ?? 0)
        phones.setAccessibilityLabel("iPhones connect from")
        for (field, label) in [(name, "Name"), (hostname, "Host"), (user, "User"), (port, "Port"), (password, "Password")] {
            field.setAccessibilityLabel(label)
        }
        auth.setAccessibilityLabel("Sign in with")
        key.setAccessibilityLabel("Key")
        grid = NSGridView(views: [
            [NSTextField(labelWithString: "Name"), name],
            [NSTextField(labelWithString: "Host"), hostname],
            [NSTextField(labelWithString: "User"), user],
            [NSTextField(labelWithString: "Port"), port],
            [NSTextField(labelWithString: "Sign in with"), auth],
            [NSTextField(labelWithString: "Key"), key],
            [NSTextField(labelWithString: "Password"), password],
            [NSTextField(labelWithString: "iPhones from"), phones],
        ])
        if let start {
            startBox.state = start.on ? .on : .off
            startBox.isEnabled = start.enabled
            startNote.stringValue = start.note
            startNote.font = Fonts.caption
            startNote.isSelectable = false
            startNote.textColor = .secondaryLabelColor
            startNote.preferredMaxLayoutWidth = 260
            startNote.widthAnchor.constraint(equalToConstant: 260).isActive = true
            grid.addRow(with: [NSGridCell.emptyContentView, startBox])
            grid.addRow(with: [NSGridCell.emptyContentView, startNote]).topPadding = -4
        }
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for f in [name, hostname, auth, key, password, phones] as [NSView] { f.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        user.widthAnchor.constraint(equalToConstant: 160).isActive = true
        port.widthAnchor.constraint(equalToConstant: 70).isActive = true
        // Sized once for the taller of the key and password rows: the alert lays out its accessory only when
        // shown, so a grid growing afterwards would spill over the text above it.
        var size = NSSize.zero
        for row in [5, 6] {
            grid.row(at: 5).isHidden = row != 5
            grid.row(at: 6).isHidden = row != 6
            let s = grid.fittingSize
            size = NSSize(width: max(size.width, s.width), height: max(size.height, s.height))
        }
        // Room below the last row: the alert puts its buttons right under the accessory.
        let box = NSView(frame: NSRect(origin: .zero, size: NSSize(width: size.width, height: size.height + 12)))
        grid.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(grid)
        NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: box.topAnchor), grid.leadingAnchor.constraint(equalTo: box.leadingAnchor)])
        view = box
        showAuth()
    }

    var chosenAuth: Auth { Auth(rawValue: auth.indexOfSelectedItem) ?? .ssh }

    /// Only the key or password row of the chosen way; the sheet keeps its size (no jump).
    private func showAuth() {
        grid.row(at: 5).isHidden = chosenAuth != .key
        grid.row(at: 6).isHidden = chosenAuth != .password
    }

    @objc func authChosen(_ sender: NSPopUpButton) {
        showAuth()
        view.window?.makeFirstResponder(chosenAuth == .password ? password : chosenAuth == .key ? key : auth)
    }

    /// Before Choose…, the shown path abbreviated with `~`.
    private func addKey(_ path: String) {
        let i = key.itemArray.last?.title == Self.choose ? key.numberOfItems - 1 : key.numberOfItems
        key.insertItem(withTitle: (path as NSString).abbreviatingWithTildeInPath, at: i)
        key.item(at: i)?.representedObject = path
    }

    @objc func keyChosen(_ sender: NSPopUpButton) {
        guard sender.titleOfSelectedItem == Self.choose else { return }
        sender.selectItem(at: 0)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh")
        panel.prompt = "Use Key"
        Presenter.openPanel(panel, nil) { [weak self] url in
            guard let self, let path = url?.path else { return }
            if !self.key.itemArray.contains(where: { $0.representedObject as? String == path }) { self.addKey(path) }
            if let i = self.key.itemArray.firstIndex(where: { $0.representedObject as? String == path }) { self.key.selectItem(at: i) }
        }
    }

    /// `draft` with the fields applied, or why they don't make a server.
    struct Invalid: Error { let why: String }

    /// The host, and a password typed for it (nil: none typed, keep what's saved).
    func host(_ draft: RemoteHost) -> Result<(host: RemoteHost, password: String?), Invalid> {
        let h = hostname.stringValue.trimmingCharacters(in: .whitespaces)
        let u = user.stringValue.trimmingCharacters(in: .whitespaces)
        let target = u.isEmpty ? h : u + "@" + h
        guard !h.isEmpty, !h.contains("@"), !u.contains("@"), ServersPane.isTarget(target) else {
            return .failure(Invalid(why: "SSH can't use “\(h)”. Enter a name, an IP address or a host from your SSH settings."))
        }
        let portText = port.stringValue.trimmingCharacters(in: .whitespaces)
        var p: Int?
        if !portText.isEmpty {
            guard let n = Int(portText), (1...65535).contains(n) else { return .failure(Invalid(why: "Enter a port from 1 to 65535.")) }
            p = n == 22 ? nil : n
        }
        var out = draft
        out.target = target
        out.port = p
        out.identityFile = chosenAuth == .key ? key.selectedItem?.representedObject as? String : nil
        out.password = chosenAuth == .password ? true : nil
        let reach = (phones.selectedItem?.representedObject as? String).flatMap(PhoneReach.init(rawValue:)) ?? .tailnet
        out.phones = reach == .tailnet ? nil : reach
        if chosenAuth == .key, out.identityFile == nil { return .failure(Invalid(why: "Choose the key file to sign in with.")) }
        let typed = password.stringValue
        if chosenAuth == .password, typed.isEmpty {
            guard hasPassword, draft.usesPassword else { return .failure(Invalid(why: "Enter the password to sign in with.")) }
            // It's kept for one address only.
            guard out.binding == draft.binding else {
                return .failure(Invalid(why: "Enter the password again. The saved one is for \(draft.target)\(draft.port.map { " port \($0)" } ?? "")."))
            }
        }
        let given = name.stringValue.trimmingCharacters(in: .whitespaces)
        out.name = given.isEmpty ? h : given
        return .success((out, chosenAuth == .password && !typed.isEmpty ? typed : nil))
    }
}
