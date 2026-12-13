import AppKit
import CorralCore

/// Settings › Skills: each device's skills with a switch per agent (off moves a skill out of the agent's
/// folder, on puts it back or installs it), copies to servers, and the sources skills come from. A row
/// opens into its details and actions.
final class SkillsPane: NSObject {
    let manager: SessionManager
    var skills: SkillManager { manager.skills }
    private(set) var page: SettingsPage!
    let devicesTabs = PillTabs()
    let filterTabs = PillTabs(small: true)
    let search = NSSearchField()
    private(set) var list: SettingsList!
    private(set) var sourcesList: SettingsList!
    /// The URL typed into Add Source….
    let addField = NSTextField()
    let addButton = QuietButton(title: "Add Source…")
    private(set) var device: SkillManager.Device = .mac
    private var deviceList: [SkillManager.Device] = []
    /// The open row's skill.
    private(set) var expanded: String?
    /// What each switch and button stands for.
    private var switches: [ObjectIdentifier: (name: String, agent: String)] = [:]
    private var actionButtons: [ObjectIdentifier: (name: String, action: Action)] = [:]
    private var sourceButtons: [ObjectIdentifier: UUID] = [:]
    /// Rows shown, by skill; rebuilt only when what they hold changes shape (`shape`).
    private var rows: [String: SkillRow] = [:]
    private var shape: [String] = []
    /// The rows as shown (tests).
    private(set) var entries: [Entry] = []

    static let agentTitles = ["claude": "Claude Code", "opencode": "OpenCode", "pi": "PI", "codex": "Codex"]
    /// Where each agent keeps skills, for servers (this Mac shows its real folders).
    static let agentFolders = ["claude": "~/.claude/skills", "opencode": "~/.config/opencode/skills", "pi": "~/.pi/agent/skills", "codex": "~/.agents/skills"]
    static let column: CGFloat = 78

    enum Filter: Int { case all, installed, sources }

    enum Action: String, CaseIterable {
        case installOnServers = "Install on Servers…"
        case showInFinder = "Show in Finder"
        case openSource = "Open Source"
        case uninstall = "Uninstall…"
    }

    /// One skill on the shown device: what each agent has of it.
    struct Entry: Equatable {
        var name: String
        var description: String
        var origin: SkillManager.Origin?
        var byAgent: [String: SkillFolders.Skill]
        var scripts: Bool
        var installed: Bool { !byAgent.isEmpty }
    }

    init(manager: SessionManager) {
        self.manager = manager
        super.init()
        build()
        skills.onChange = { [weak self] in self?.refreshSoon() }
    }

    private func build() {
        devicesTabs.setAccessibilityLabel("Device")
        devicesTabs.onSelect = { [weak self] i in
            guard let self, self.deviceList.indices.contains(i) else { return }
            self.select(self.deviceList[i])
        }
        page = SettingsPage(title: SettingsPane.skills.title, subtitle: SettingsPane.skills.subtitle, accessory: devicesTabs)

        filterTabs.items = ["All", "Installed", "From Sources"].map { PillTabs.Item(title: $0) }
        filterTabs.setAccessibilityLabel("Show")
        filterTabs.onSelect = { [weak self] _ in self?.refresh() }
        search.controlSize = .small
        search.placeholderString = "Search skills"
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(searchChanged)
        search.translatesAutoresizingMaskIntoConstraints = false
        search.widthAnchor.constraint(equalToConstant: 170).isActive = true
        list = SettingsList([])
        // Outside the list: rebuilt rows would take the search field's focus while typing.
        page.add(toolsRow(), after: 8)
        page.addSection(nil, list)

        addButton.target = self
        addButton.action = #selector(addSourceClicked)
        addField.placeholderString = "github.com/owner/repo, a .zip or a SKILL.md link"
        addField.setAccessibilityLabel("Source to add")
        addField.frame = NSRect(x: 0, y: 0, width: 380, height: 22)
        sourcesList = SettingsList([])
        page.add(sourcesHead(), after: 8)
        page.addSection(nil, sourcesList)
    }

    static let addCaption = "Corral reads what it holds before anything is installed. Skills can contain scripts your agents run."

    // MARK: State

    private var hostsChanged: DispatchWorkItem?

    /// Servers connected or went: listed again once things settle.
    func hostsDidChange() {
        hostsChanged?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            for d in self.skills.devices where d != .mac { self.skills.refresh(d) }
            self.refresh()
        }
        hostsChanged = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// The page opened: lists every device and asks the sources what changed.
    func appeared() {
        for d in skills.devices { skills.refresh(d) }
        skills.checkSources()
        refresh()
    }

    private var refreshQueued = false

    /// One refresh per run-loop pass, however many changes arrive in it.
    private func refreshSoon() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.refreshQueued else { return }
            self.refresh()
        }
    }

    func refresh() {
        refreshQueued = false
        rebuildDevices()
        entries = makeEntries()
        rebuildRows()
        rebuildSources()
    }

    private func rebuildDevices() {
        let next = skills.devices
        if !next.contains(device) { device = .mac }
        deviceList = next
        devicesTabs.items = next.map { d in
            guard case .host(let id) = d else { return PillTabs.Item(title: skills.name(d)) }
            let up: Bool
            if case .connected = manager.hosts.state(id) { up = true } else { up = false }
            return PillTabs.Item(title: skills.name(d), dot: up ? Theme.tokens.status.done.text : Theme.ramp(.card).tertiary)
        }
        devicesTabs.isHidden = next.count < 2
        devicesTabs.selected = next.firstIndex(of: device) ?? 0
    }

    func select(_ d: SkillManager.Device) {
        device = d
        expanded = nil
        skills.refresh(d)
        refresh()
    }

    @objc private func searchChanged() { refresh() }

    var filter: Filter {
        get { Filter(rawValue: filterTabs.selected) ?? .all }
        set { filterTabs.selected = newValue.rawValue; refresh() }
    }

    /// Installed ones on the device and what Corral and the sources offer that it lacks, by name: a switch
    /// never moves its row.
    func makeEntries() -> [Entry] {
        let listing = skills.listing(device)
        var byName: [String: Entry] = [:]
        for skill in listing?.skills ?? [] {
            var e = byName[skill.name] ?? Entry(name: skill.name, description: skill.description, origin: nil, byAgent: [:], scripts: false)
            e.byAgent[skill.agent] = skill
            e.scripts = e.scripts || skill.scripts
            if e.origin == nil { e.origin = skills.origin(of: skill, on: device) }
            if e.description.isEmpty { e.description = skill.description }
            byName[skill.name] = e
        }
        var offered: [Entry] = []
        if listing != nil, byName[AgentSkill.name] == nil {
            offered.append(Entry(name: AgentSkill.name, description: "Start, watch and steer other agent sessions in Corral.",
                                 origin: .corral, byAgent: [:], scripts: false))
        }
        for s in skills.sources where s.enabled {
            for f in skills.library[s.id] ?? [] where byName[f.name] == nil && !offered.contains(where: { $0.name == f.name }) {
                offered.append(Entry(name: f.name, description: f.description, origin: .source(s.id), byAgent: [:], scripts: f.scripts))
            }
        }
        var all: [Entry]
        switch filter {
        case .all: all = Array(byName.values) + offered
        case .installed: all = Array(byName.values)
        case .sources: all = offered.filter { if case .source = $0.origin { return true } else { return false } }
        }
        all.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { ($0.name + " " + $0.description).lowercased().contains(q) }
    }

    private var present: [String] { skills.listing(device)?.present ?? [] }

    /// What a row's views are built from; anything else updates in place.
    private func shape(of e: Entry) -> String {
        var parts = [e.name, present.joined(separator: ","), tag(e).0]
        if e.name == expanded { parts += [detailSignature(e)] }
        return parts.joined(separator: "|")
    }

    private func rebuildRows() {
        let status: String
        switch skills.states[device] {
        case .failed(let message)?: status = "failed:" + message
        case .loading?, nil: status = "loading"
        case .ready: status = entries.isEmpty ? "empty:\(filter.rawValue)" : "ready"
        }
        let next = ["\(device)", status, "\(filter.rawValue)"] + entries.map(shape)
        if next == shape {
            for e in entries { rows[e.name]?.update(switchStates: states(e), subtitle: subtitle(e), help: caption(e)) }
            return
        }
        shape = next
        switches = [:]
        actionButtons = [:]
        rows = [:]
        var views: [NSView] = [header()]
        switch skills.states[device] {
        case .failed(let message)?:
            views.append(SettingsRow(title: "Can't list skills", caption: message))
        case .loading?, nil:
            views.append(SettingsRow(title: "Looking…"))
        case .ready:
            if entries.isEmpty { views.append(SettingsRow(title: "No skills", caption: Self.emptyCaption(filter))) }
            for e in entries {
                let r = row(e)
                rows[e.name] = r
                views.append(r)
            }
        }
        list.setRows(views)
    }

    static func emptyCaption(_ f: Filter) -> String {
        f == .sources ? "Add a source below to install skills from it." : "Nothing matches."
    }

    private func toolsRow() -> NSView {
        let bar = NSStackView(views: [filterTabs, NSView(), search])
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 0)
        bar.translatesAutoresizingMaskIntoConstraints = false
        return bar
    }

    private func header() -> NSView {
        let r = Theme.ramp(.card)
        let title = NSTextField(labelWithString: "Skill")
        title.font = NSFont.systemFont(ofSize: 11)
        title.textColor = r.secondary
        let labels = SkillFolders.agents.map { agent -> NSView in
            let l = NSTextField(labelWithString: Self.agentTitles[agent] ?? agent)
            l.font = NSFont.systemFont(ofSize: 11)
            l.textColor = present.contains(agent) ? r.secondary : r.tertiary
            l.alignment = .center
            return Self.fixed(l)
        }
        let bar = NSStackView(views: [title, NSView(), Self.columns(labels + [Self.fixed(NSView(), width: SkillRow.chevronWidth)])])
        bar.edgeInsets = NSEdgeInsets(top: 4, left: SettingsRow.padding, bottom: 4, right: SettingsRow.padding)
        bar.translatesAutoresizingMaskIntoConstraints = false
        return bar
    }

    static func fixed(_ v: NSView, width: CGFloat = SkillsPane.column) -> NSView {
        let box = NSView()
        box.translatesAutoresizingMaskIntoConstraints = false
        v.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(v)
        NSLayoutConstraint.activate([box.widthAnchor.constraint(equalToConstant: width),
                                     box.heightAnchor.constraint(equalToConstant: 22),
                                     v.centerXAnchor.constraint(equalTo: box.centerXAnchor),
                                     v.centerYAnchor.constraint(equalTo: box.centerYAnchor),
                                     v.widthAnchor.constraint(lessThanOrEqualTo: box.widthAnchor)])
        return box
    }

    static func columns(_ views: [NSView]) -> NSStackView {
        let s = NSStackView(views: views)
        s.spacing = 0
        s.setHuggingPriority(.required, for: .horizontal)
        return s
    }

    /// The row's line in words (accessibility, tests): where it's from, what it does, servers.
    func caption(_ e: Entry) -> String {
        var parts: [String] = [origin(e)]
        if !e.description.isEmpty { parts.append(e.description) }
        if e.scripts { parts.append("Has scripts") }
        if device == .mac, e.installed { parts += serverNotes(e) }
        return parts.joined(separator: " · ")
    }

    /// Under the name: the source (its kind is the tag before it) and the description.
    func subtitle(_ e: Entry) -> String {
        var parts: [String] = []
        if case .source? = e.origin { parts.append(origin(e)) }
        if !e.description.isEmpty { parts.append(e.description) }
        return parts.joined(separator: " · ")
    }

    private func origin(_ e: Entry) -> String {
        switch e.origin {
        case .corral?: return "Corral"
        case .source(let id)?:
            return skills.source(id).flatMap { SkillSourceFetch.parse($0.url) }.map(SkillSourceFetch.title) ?? "Source"
        case .local?: return "Local"
        case nil: return "Only on \(skills.name(device))"
        }
    }

    func tag(_ e: Entry) -> (String, NSColor?) {
        switch e.origin {
        case .corral?: return ("Corral", Theme.tokens.accent)
        case .source?: return ("Source", Theme.tokens.status.done.text)
        case .local?: return ("Local", nil)
        case nil: return ("Only here", nil)
        }
    }

    /// Per server: which agents have it there, and whether it's behind this Mac's version.
    func serverNotes(_ e: Entry) -> [String] { serverChips(e).compactMap { $0.listed ? $0.text : nil } }

    private func serverChips(_ e: Entry) -> [(text: String, color: NSColor?, listed: Bool)] {
        skills.devices.filter { $0 != .mac }.map { d in
            guard let listing = skills.listing(d) else { return ("\(skills.name(d)): not connected", nil, false) }
            let there = listing.skills.filter { $0.name == e.name }
            guard !there.isEmpty else { return ("\(skills.name(d)): not installed", nil, false) }
            let on = there.filter(\.enabled).map { Self.agentTitles[$0.agent] ?? $0.agent }
            var note = "\(skills.name(d)): " + (on.isEmpty ? "off" : on.joined(separator: ", "))
            var older = false
            if case .source(let id)? = e.origin, let v = skills.source(id)?.version, there.contains(where: { $0.version != v }) {
                older = true
            } else if e.origin == .corral, there.contains(where: { !$0.corral }) {
                older = true
            }
            if older { note += ", older version" }
            return (note, older ? Theme.tokens.status.needsInput.text : Theme.tokens.status.done.text, true)
        }
    }

    /// Each agent column: nil (the agent never ran there), or the switch's state and whether it can change.
    private func states(_ e: Entry) -> [(on: Bool, enabled: Bool)?] {
        SkillFolders.agents.map { agent in
            guard present.contains(agent) else { return nil }
            let key = SkillManager.Key(device: device, agent: agent, name: e.name)
            let on = skills.wanted[key] ?? (e.byAgent[agent]?.enabled == true)
            // Nothing to install from: a skill only there can be turned off and on, not added.
            return (on, e.byAgent[agent] != nil || e.origin != nil || skills.isChanging(key))
        }
    }

    private func row(_ e: Entry) -> SkillRow {
        var cells: [NSView] = []
        for (i, agent) in SkillFolders.agents.enumerated() {
            guard present.contains(agent) else {
                let dash = NSTextField(labelWithString: "—")
                dash.textColor = Theme.ramp(.card).tertiary
                dash.toolTip = "\(Self.agentTitles[agent] ?? agent) hasn't run on \(skills.name(device))"
                cells.append(Self.fixed(dash))
                continue
            }
            let sw = NSSwitch()
            sw.controlSize = .small
            sw.target = self
            sw.action = #selector(switchFlipped(_:))
            sw.tag = i
            sw.setAccessibilityLabel("\(e.name) for \(Self.agentTitles[agent] ?? agent)")
            switches[ObjectIdentifier(sw)] = (e.name, agent)
            cells.append(Self.fixed(sw))
        }
        let (tagText, tagColor) = tag(e)
        let r = SkillRow(name: e.name, tag: tagText, tagColor: tagColor, cells: cells, expanded: e.name == expanded)
        r.setAccessibilityLabel(e.name)
        r.update(switchStates: states(e), subtitle: subtitle(e), help: caption(e))
        r.onToggle = { [weak self] in self?.toggle(e.name) }
        if e.name == expanded { r.setDetail(detail(e)) }
        return r
    }

    func toggle(_ name: String) {
        expanded = expanded == name ? nil : name
        refresh()
    }

    // MARK: Details

    /// Where each agent's copy is on the shown device.
    func files(_ e: Entry) -> [String] {
        e.byAgent.keys.sorted { SkillFolders.agents.firstIndex(of: $0) ?? 0 < SkillFolders.agents.firstIndex(of: $1) ?? 0 }.compactMap { agent in
            guard let skill = e.byAgent[agent] else { return nil }
            if device == .mac, let local = skills.local {
                let dir = skill.enabled ? local.root(agent) : local.off + "/" + agent
                return dir.map { (($0 + "/" + e.name) as NSString).abbreviatingWithTildeInPath }
            }
            return skill.enabled ? (Self.agentFolders[agent] ?? agent) + "/" + e.name : "Off, kept by Corral (\(Self.agentTitles[agent] ?? agent))"
        }
    }

    func actions(_ name: String) -> [Action] {
        guard let e = entries.first(where: { $0.name == name }) else { return [] }
        var out: [Action] = []
        if e.origin != nil, skills.devices.contains(where: { $0 != .mac && $0 != device }) { out.append(.installOnServers) }
        if device == .mac, e.installed { out.append(.showInFinder) }
        if case .source? = e.origin { out.append(.openSource) }
        if e.installed { out.append(.uninstall) }
        return out
    }

    private func detailSignature(_ e: Entry) -> String {
        ([e.description, origin(e), "\(e.scripts)"] + files(e) + (device == .mac ? serverChips(e).map(\.text) : [])
            + actions(e.name).map(\.rawValue)).joined(separator: "|")
    }

    private func detail(_ e: Entry) -> [NSView] {
        var lines: [NSView] = []
        let desc = SkillRow.text(e.description.isEmpty ? "No description." : e.description, wraps: true)
        lines.append(SkillRow.field("Description", desc))
        lines.append(SkillRow.field("From", SkillRow.text(origin(e))))
        let paths = files(e)
        if !paths.isEmpty {
            let f = SkillRow.text(paths.joined(separator: "\n"), wraps: true, mono: true)
            f.isSelectable = true
            lines.append(SkillRow.field("Files", f))
        }
        if e.scripts { lines.append(SkillRow.field("Scripts", SkillRow.text("Has scripts your agents can run.", wraps: true))) }
        if device == .mac, skills.devices.count > 1 {
            let chips = NSStackView(views: serverChips(e).map { SkillRow.chip($0.text, color: $0.color) })
            chips.spacing = 6
            lines.append(SkillRow.field("Servers", chips))
        }
        let buttons = actions(e.name).map { action -> NSView in
            let b = QuietButton(title: action.rawValue, kind: action == .uninstall ? .destructive : .plain, target: self,
                                action: #selector(actionClicked(_:)))
            b.setAccessibilityLabel("\(action.rawValue) \(e.name)")
            actionButtons[ObjectIdentifier(b)] = (e.name, action)
            return b
        }
        if !buttons.isEmpty {
            let bar = NSStackView(views: buttons)
            bar.spacing = 8
            lines.append(bar)
        }
        return lines
    }

    // MARK: Actions

    @objc func switchFlipped(_ sender: NSSwitch) {
        guard let (name, agent) = switches[ObjectIdentifier(sender)], let e = entries.first(where: { $0.name == name }) else { return }
        let on = sender.state == .on
        let key = SkillManager.Key(device: device, agent: agent, name: name)
        if e.byAgent[agent] != nil || skills.isChanging(key) {
            skills.setEnabled(device, agent: agent, name: name, on) { [weak self] in self?.report($0) }
        } else if let origin = e.origin {
            skills.install(name, from: origin, on: device, agents: [agent]) { [weak self] in self?.report($0) }
        }
        // Corral's skill is for the corral command.
        if on, e.origin == .corral { manager.setControl(true) }
    }

    private func report(_ error: String?) {
        if let error { manager.env.alert("Couldn't change the skill", error) }
    }

    @objc func actionClicked(_ sender: NSButton) {
        guard let (name, action) = actionButtons[ObjectIdentifier(sender)] else { return }
        perform(action, name)
    }

    func perform(_ action: Action, _ name: String) {
        switch action {
        case .installOnServers: installOnServers(name)
        case .showInFinder: showInFinder(name)
        case .openSource: openSource(name)
        case .uninstall: uninstall(name)
        }
    }

    func showInFinder(_ name: String) {
        guard let local = skills.local, let e = entries.first(where: { $0.name == name }), let skill = e.byAgent.values.first else { return }
        let dir = skill.enabled ? local.root(skill.agent) : local.off + "/" + skill.agent
        if let dir { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir + "/" + name)]) }
    }

    func openSource(_ name: String) {
        guard let e = entries.first(where: { $0.name == name }), case .source(let id)? = e.origin, let s = skills.source(id),
              let kind = SkillSourceFetch.parse(s.url) else { return }
        if let url = URL(string: "https://" + SkillSourceFetch.title(kind)) { NSWorkspace.shared.open(url) }
    }

    func uninstall(_ name: String) {
        guard let e = entries.first(where: { $0.name == name }) else { return }
        let d = device
        let alert = NSAlert("Uninstall \(name) from \(skills.name(d))?",
                            "It's deleted from every agent there, also where it's turned off.", buttons: ["Uninstall", "Cancel"])
        alert.buttons.first?.hasDestructiveAction = true
        Presenter.alert(alert, page.window) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            for agent in e.byAgent.keys { self.skills.remove(d, agent: agent, name: name) { [weak self] in self?.report($0) } }
        }
    }

    /// Servers × agents: what to install it for (agents that ran there; ones that have it already shown so).
    func installOnServers(_ name: String) {
        guard let e = entries.first(where: { $0.name == name }), let origin = e.origin else { return }
        let targets = skills.devices.filter { $0 != device && $0 != .mac }
        guard !targets.isEmpty else { return }
        let grid = NSGridView(numberOfColumns: SkillFolders.agents.count + 1, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 18
        let head = SkillFolders.agents.map { agent -> NSView in
            let l = NSTextField(labelWithString: Self.agentTitles[agent] ?? agent)
            l.font = NSFont.systemFont(ofSize: 11)
            l.textColor = .secondaryLabelColor
            return l
        }
        grid.addRow(with: [NSTextField(labelWithString: "")] + head)
        var boxes: [(SkillManager.Device, String, NSButton)] = []
        for d in targets {
            let listing = skills.listing(d)
            let title = NSTextField(labelWithString: skills.name(d) + (listing == nil ? " (not connected)" : ""))
            var cells: [NSView] = [title]
            for agent in SkillFolders.agents {
                guard let listing, listing.present.contains(agent) else {
                    let dash = NSTextField(labelWithString: "—")
                    dash.textColor = .tertiaryLabelColor
                    cells.append(dash)
                    continue
                }
                let has = listing.skills.contains { $0.name == name && $0.agent == agent }
                let box = NSButton(checkboxWithTitle: has ? "Installed" : "", target: nil, action: nil)
                box.state = .on
                box.isEnabled = !has
                box.setAccessibilityLabel("\(skills.name(d)) \(Self.agentTitles[agent] ?? agent)")
                if !has { boxes.append((d, agent, box)) }
                cells.append(box)
            }
            grid.addRow(with: cells)
        }
        for c in 1...SkillFolders.agents.count { grid.column(at: c).xPlacement = .center }
        let alert = NSAlert("Install “\(name)” on servers", "Corral copies it into each agent's skills folder there. "
            + "Agents that never ran on a server are left out.", buttons: ["Install", "Cancel"])
        grid.layoutSubtreeIfNeeded()
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        Presenter.alert(alert, page.window) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            for d in targets {
                let agents = boxes.filter { $0.0 == d && $0.2.state == .on }.map(\.1)
                if !agents.isEmpty { self.skills.install(name, from: origin, on: d, agents: agents) { [weak self] in self?.report($0) } }
            }
        }
    }

    // MARK: Sources

    /// What the Sources rows show; unchanged, they stay (a click may be landing on one).
    private var sourcesShape: [String]?

    private func rebuildSources() {
        let next = skills.sources.map { "\($0.id) \($0.enabled) \($0.updateAvailable) \(skills.fetching.contains($0.id)) " + sourceCaption($0) }
        guard next != sourcesShape else { return }
        sourcesShape = next
        sourceButtons = [:]
        var rows = skills.sources.map { s -> NSView in
            let title = SkillSourceFetch.parse(s.url).map(SkillSourceFetch.title) ?? s.url
            let action = QuietButton(title: s.updateAvailable ? "Update" : "Check", kind: s.updateAvailable ? .prominent : .plain,
                                     target: self, action: #selector(sourceAction(_:)))
            action.isEnabled = !skills.fetching.contains(s.id)
            // Check and Update take the same room: the switch stays in its column.
            action.widthAnchor.constraint(equalToConstant: 72).isActive = true
            action.setAccessibilityLabel("\(action.title) \(title)")
            let sw = NSSwitch()
            sw.controlSize = .small
            sw.state = s.enabled ? .on : .off
            sw.target = self
            sw.action = #selector(sourceSwitched(_:))
            sw.setAccessibilityLabel("Use \(title)")
            let remove = QuietButton(title: "Remove", kind: .destructive, target: self, action: #selector(removeSource(_:)))
            remove.setAccessibilityLabel("Remove \(title)")
            for v in [action, sw, remove] as [NSView] { sourceButtons[ObjectIdentifier(v)] = s.id }
            let (status, warn) = sourceStatus(s)
            return SourceRow(title: title, sub: sourceCount(s), status: status, warn: warn, toggle: sw, buttons: [action, remove])
        }
        if rows.isEmpty { rows.append(SettingsRow(title: "No sources yet", caption: "Add one above: GitHub and elsewhere, kept up to date when you choose.")) }
        sourcesList.setRows(rows)
    }

    private let sourcesLabel = NSTextField(labelWithString: "")
    private let sourcesHint = NSTextField(labelWithString: "Skill collections Corral keeps up to date")

    /// "SOURCES", what they are, and Add Source…, as the mock's group head.
    private func sourcesHead() -> NSView {
        sourcesHint.font = NSFont.systemFont(ofSize: 11.5)
        sourcesHint.lineBreakMode = .byTruncatingTail
        sourcesHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        colorSourcesHead()
        sourcesLabel.widthAnchor.constraint(equalToConstant: ceil(sourcesLabel.intrinsicContentSize.width)).isActive = true
        // The hint takes the room between the title and the button, its text from the left.
        sourcesHint.setContentHuggingPriority(.init(1), for: .horizontal)
        sourcesHint.alignment = .left
        let bar = NSStackView(views: [sourcesLabel, sourcesHint, addButton])
        bar.distribution = .fill
        bar.alignment = .centerY
        bar.spacing = 10
        bar.translatesAutoresizingMaskIntoConstraints = false
        return bar
    }

    private func colorSourcesHead() {
        let r = Theme.ramp(.card)
        sourcesLabel.attributedStringValue = Fonts.sectionString("Sources", color: r.tertiary)
        sourcesHint.textColor = r.secondary
    }

    /// Under a source's name: what it holds.
    func sourceCount(_ s: SkillSource) -> String {
        let names = Set((skills.library[s.id] ?? []).map(\.name))
        let inUse = Set(skills.devices.flatMap { skills.listing($0)?.skills ?? [] }.filter { $0.source == s.id.uuidString }.map(\.name))
        return "\(names.count) skill\(names.count == 1 ? "" : "s"), \(inUse.count) in use"
    }

    /// Its status column, and whether it asks for attention (an update).
    func sourceStatus(_ s: SkillSource) -> (String, Bool) {
        if skills.fetching.contains(s.id) { return ("Checking…", false) }
        if s.updateAvailable { return ("Update available", true) }
        let checked = s.checked.map { "Checked " + Self.relative.localizedString(for: $0, relativeTo: Date()) } ?? "Not checked yet"
        return (s.enabled ? checked : "Off", false)
    }

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f
    }()

    /// The row in words (tests): count, status, and "Off" for one turned off.
    func sourceCaption(_ s: SkillSource) -> String {
        var parts = [sourceCount(s)]
        let (status, _) = sourceStatus(s)
        if status != "Off" { parts.append(status) }
        if !s.enabled { parts.append("Off") }
        return parts.joined(separator: " · ")
    }

    @objc func sourceAction(_ sender: NSButton) {
        guard let id = sourceButtons[ObjectIdentifier(sender)], let s = skills.source(id) else { return }
        if s.updateAvailable {
            skills.updateSource(id) { [weak self] in self?.report($0) }
        } else {
            skills.checkSources(force: true)
        }
    }

    @objc func sourceSwitched(_ sender: NSSwitch) {
        guard let id = sourceButtons[ObjectIdentifier(sender)] else { return }
        skills.setSourceEnabled(id, sender.state == .on)
    }

    @objc func removeSource(_ sender: NSButton) {
        guard let id = sourceButtons[ObjectIdentifier(sender)], let s = skills.source(id) else { return }
        let title = SkillSourceFetch.parse(s.url).map(SkillSourceFetch.title) ?? s.url
        let alert = NSAlert("Remove \(title)?", "Skills installed from it stay where they are; they no longer update.",
                            buttons: ["Remove", "Cancel"])
        Presenter.alert(alert, page.window) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.skills.removeSource(id) }
        }
    }

    /// Asks for the URL, then reads the source.
    @objc func addSourceClicked() {
        let alert = NSAlert("Add a skill source", "A GitHub repository, a folder in one, or a link to a .zip, .tar.gz or SKILL.md. "
            + Self.addCaption, buttons: ["Add", "Cancel"])
        addField.stringValue = ""
        alert.accessoryView = addField
        alert.window.initialFirstResponder = addField
        Presenter.alert(alert, page.window) { [weak self] r in
            if r == .alertFirstButtonReturn { self?.addClicked() }
        }
    }

    func addClicked() {
        let url = addField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        addButton.isEnabled = false
        skills.addSource(url) { [weak self] result in
            guard let self else { return }
            self.addButton.isEnabled = true
            switch result {
            case .failure(let f): self.manager.env.alert("Couldn't add the source", f.message)
            case .success(let s):
                self.addField.stringValue = ""
                self.offer(s)
            }
        }
    }

    /// After adding: which of its skills to turn on for this Mac's agents (ones with scripts unticked).
    func offer(_ s: SkillSource) {
        let found = skills.library[s.id] ?? []
        let agents = skills.listing(.mac)?.present ?? []
        guard !found.isEmpty, !agents.isEmpty else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        var boxes: [(String, NSButton)] = []
        let have = Set((skills.listing(.mac)?.skills ?? []).map(\.name))
        for f in found.prefix(40) {
            let note = have.contains(f.name) ? "You have one by this name" : f.scripts ? "Has scripts" : f.description
            let box = NSButton(checkboxWithTitle: f.name, target: nil, action: nil)
            box.state = f.scripts || have.contains(f.name) ? .off : .on
            let line = NSTextField(labelWithString: note)
            line.font = NSFont.systemFont(ofSize: 11)
            line.textColor = have.contains(f.name) || f.scripts ? Theme.tokens.status.needsInput.text : .secondaryLabelColor
            line.lineBreakMode = .byTruncatingTail
            line.widthAnchor.constraint(lessThanOrEqualToConstant: 320).isActive = true
            let item = NSStackView(views: [box, line])
            item.orientation = .vertical
            item.alignment = .leading
            item.spacing = 0
            line.isHidden = note.isEmpty
            boxes.append((f.name, box))
            stack.addArrangedSubview(item)
        }
        stack.layoutSubtreeIfNeeded()
        stack.frame.size = stack.fittingSize
        let names = agents.map { Self.agentTitles[$0] ?? $0 }.joined(separator: ", ")
        let alert = NSAlert("Turn on skills from \(SkillSourceFetch.parse(s.url).map(SkillSourceFetch.title) ?? s.url)?",
                            "For \(names) on this Mac. Skills with scripts can run code: look at those first. The rest stay "
                            + "available in Settings › Skills.", buttons: ["Turn On", "Not Now"])
        alert.accessoryView = stack
        Presenter.alert(alert, page.window) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self else { return }
            for (name, box) in boxes where box.state == .on {
                self.skills.install(name, from: .source(s.id), on: .mac, agents: agents) { [weak self] in self?.report($0) }
            }
        }
    }

    func applyTheme() {
        shape = []
        sourcesShape = nil
        colorSourcesHead()
        refresh()
    }
}

/// One skill: name, a tag for where it's from and a line under it, a switch per agent; clicking opens its
/// details below. Built again when its details change shape; switches and the line update in place.
final class SkillRow: NSView {
    let name: String
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    let chevron = NSImageView()
    private let cells: [NSView]
    private let top = NSView()
    private let detail = NSStackView()
    let expanded: Bool
    var onToggle: () -> Void = {}
    private var hovered = false
    private var tracking: NSTrackingArea?
    static let chevronWidth: CGFloat = 22

    init(name: String, tag: String, tagColor: NSColor?, cells: [NSView], expanded: Bool) {
        self.name = name
        self.cells = cells
        self.expanded = expanded
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let r = Theme.ramp(.card)
        titleLabel.stringValue = name
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = r.primary
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = NSFont.systemFont(ofSize: 11.5)
        subtitleLabel.textColor = r.secondary
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = NSStackView(views: [Self.chip(tag, color: tagColor), subtitleLabel])
        line.spacing = 6
        let text = NSStackView(views: [titleLabel, line])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        chevron.image = NSImage(systemSymbolName: expanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        chevron.contentTintColor = r.tertiary
        let switches = SkillsPane.columns(cells + [SkillsPane.fixed(chevron, width: Self.chevronWidth)])
        for v in [text, switches] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            top.addSubview(v)
        }
        top.translatesAutoresizingMaskIntoConstraints = false
        addSubview(top)
        var cs = [
            top.topAnchor.constraint(equalTo: topAnchor),
            top.leadingAnchor.constraint(equalTo: leadingAnchor),
            top.trailingAnchor.constraint(equalTo: trailingAnchor),
            top.heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            text.leadingAnchor.constraint(equalTo: top.leadingAnchor, constant: SettingsRow.padding),
            text.centerYAnchor.constraint(equalTo: top.centerYAnchor),
            text.topAnchor.constraint(greaterThanOrEqualTo: top.topAnchor, constant: 8),
            text.trailingAnchor.constraint(lessThanOrEqualTo: switches.leadingAnchor, constant: -12),
            switches.trailingAnchor.constraint(equalTo: top.trailingAnchor, constant: -SettingsRow.padding),
            switches.centerYAnchor.constraint(equalTo: top.centerYAnchor),
        ]
        if expanded {
            detail.orientation = .vertical
            detail.alignment = .leading
            detail.spacing = 6
            detail.translatesAutoresizingMaskIntoConstraints = false
            addSubview(detail)
            cs += [detail.topAnchor.constraint(equalTo: top.bottomAnchor, constant: 2),
                   detail.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsRow.padding),
                   detail.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsRow.padding),
                   detail.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14)]
        } else {
            cs.append(top.bottomAnchor.constraint(equalTo: bottomAnchor))
        }
        NSLayoutConstraint.activate(cs)
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
    }

    required init?(coder: NSCoder) { fatalError() }

    func update(switchStates: [(on: Bool, enabled: Bool)?], subtitle: String, help: String) {
        if accessibilityHelp() != help { setAccessibilityHelp(help) }
        for (cell, state) in zip(cells, switchStates) {
            guard let state, let sw = cell.subviews.first as? NSSwitch else { continue }
            let next: NSControl.StateValue = state.on ? .on : .off
            if sw.state != next { sw.state = next }
            sw.isEnabled = state.enabled
        }
        if subtitleLabel.stringValue != subtitle { subtitleLabel.stringValue = subtitle }
    }

    func setDetail(_ lines: [NSView]) {
        for v in lines {
            detail.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: detail.widthAnchor).isActive = true
        }
    }

    /// Label column and value, as in the mock's detail rows.
    static func field(_ label: String, _ value: NSView) -> NSView {
        let l = NSTextField(labelWithString: label)
        l.font = NSFont.systemFont(ofSize: 11.5)
        l.textColor = Theme.ramp(.card).secondary
        l.translatesAutoresizingMaskIntoConstraints = false
        l.widthAnchor.constraint(equalToConstant: 84).isActive = true
        value.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [l, value])
        row.alignment = value is NSTextField ? .firstBaseline : .centerY
        row.spacing = 8
        return row
    }

    static func text(_ s: String, wraps: Bool = false, mono: Bool = false) -> NSTextField {
        let t = wraps ? NSTextField(wrappingLabelWithString: s) : NSTextField(labelWithString: s)
        t.font = mono ? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular) : NSFont.systemFont(ofSize: 12)
        t.textColor = Theme.ramp(.card).primary
        t.isSelectable = false
        t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return t
    }

    /// A small rounded label; tinted when `color` is given.
    static func chip(_ s: String, color: NSColor?) -> NSView {
        let r = Theme.ramp(.card)
        let l = NSTextField(labelWithString: s)
        l.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        l.textColor = color ?? r.primary
        l.translatesAutoresizingMaskIntoConstraints = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.cornerRadius = 4
        box.layer?.cornerCurve = .continuous
        box.layer?.backgroundColor = (color.map { $0.withAlphaComponent(0.16) }
            ?? ColorMath.mix(RGB(r.surface), RGB(r.primary), 0.1).color).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(l)
        NSLayoutConstraint.activate([
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            l.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            l.topAnchor.constraint(equalTo: box.topAnchor, constant: 1),
            l.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -1),
        ])
        box.setContentHuggingPriority(.required, for: .horizontal)
        box.setContentCompressionResistancePriority(.required, for: .horizontal)
        return box
    }

    override func accessibilityPerformPress() -> Bool {
        onToggle()
        return true
    }

    override func mouseDown(with event: NSEvent) {
        // The top part opens and closes; clicks in the details (text, buttons) are theirs.
        if top.frame.contains(convert(event.locationInWindow, from: nil)) { onToggle() } else { super.mouseDown(with: event) }
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let r = Theme.ramp(.card)
        layer?.backgroundColor = expanded || hovered ? ColorMath.mix(RGB(r.sunken), RGB(r.primary), expanded ? 0.05 : 0.03).color.cgColor
            : NSColor.clear.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
}

/// A source as in the mock: name and what it holds, its status (orange when it changed), the switch, then
/// Check/Update and Remove.
final class SourceRow: NSView {
    let statusLabel = NSTextField(labelWithString: "")

    init(title: String, sub: String, status: String, warn: Bool, toggle: NSSwitch, buttons: [NSView]) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let r = Theme.ramp(.card)
        let name = NSTextField(labelWithString: title)
        name.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        name.textColor = r.primary
        name.lineBreakMode = .byTruncatingMiddle
        let line = NSTextField(labelWithString: sub)
        line.font = NSFont.systemFont(ofSize: 11.5)
        line.textColor = r.secondary
        for l in [name, line] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let text = NSStackView(views: [name, line])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        statusLabel.stringValue = status
        statusLabel.font = NSFont.systemFont(ofSize: 11.5, weight: warn ? .medium : .regular)
        statusLabel.textColor = warn ? Theme.tokens.status.needsInput.text : r.secondary
        statusLabel.alignment = .right
        statusLabel.lineBreakMode = .byTruncatingTail
        let controls = NSStackView(views: [statusLabel, SkillsPane.fixed(toggle, width: 44)] + buttons)
        controls.spacing = 10
        controls.setHuggingPriority(.required, for: .horizontal)
        for v in [text, controls] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(greaterThanOrEqualToConstant: 50),
            statusLabel.widthAnchor.constraint(equalToConstant: 120),
            text.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsRow.padding),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            text.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 8),
            text.trailingAnchor.constraint(lessThanOrEqualTo: controls.leadingAnchor, constant: -12),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsRow.padding),
            controls.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }
}
