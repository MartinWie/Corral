import AppKit
import CorralCore

/// What a new bot is: one of Corral's, or an agent that is there already.
final class BotKindForm: BotForm {
    /// nil: Corral's own.
    static let kinds: [BotConnection.Kind?] = [nil] + BotConnection.Kind.allCases
    private(set) var buttons: [NSButton] = []
    static func title(_ kind: BotConnection.Kind?) -> String { kind?.displayName ?? "Corral" }
    static func about(_ kind: BotConnection.Kind?) -> String {
        guard let kind else { return "Runs on Claude Code, Codex, OpenCode or PI. Corral keeps its soul, memory and triggers." }
        return "Connects \(kind == .openclaw ? "an" : "a") \(kind.displayName) that already runs on this Mac or a server. It keeps its own soul, memory and tools."
    }

    override init() {
        super.init()
        for (i, kind) in Self.kinds.enumerated() {
            let b = NSButton(radioButtonWithTitle: Self.title(kind), target: self, action: #selector(picked(_:)))
            b.tag = i
            b.image = nil
            b.state = i == 0 ? .on : .off
            buttons.append(b)
            wide(b)
            intro(Self.about(kind))
        }
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func picked(_ sender: NSButton) { for b in buttons { b.state = b === sender ? .on : .off } }
    var chosen: BotConnection.Kind? { buttons.first { $0.state == .on }.flatMap { Self.kinds[$0.tag] } }
}

/// A bot that is an agent of its own: which one, and the settings it offers itself.
final class ConnectedBotEditor: BotForm {
    let bots: BotManager
    private(set) var bot: Bot
    let kind: BotConnection.Kind
    let name = BoxField()
    let picture: BotPicturePicker
    let place = Dropdown(), agent = Dropdown()
    let status = NSTextField(wrappingLabelWithString: "")
    let triggers: BotTriggersForm
    private let places: [(host: UUID?, name: String)]
    private(set) var found: [BotConnection] = []
    /// The search or look under way: an earlier one's answer comes too late.
    private var search = UUID()
    private var settings: Settings
    /// Asked once per form: each look starts a conversation there.
    private var offered: [(host: UUID?, agent: BotConnection, settings: [BotConnection.Option])] = []
    private enum Settings {
        case unseen
        case looking(() -> Void)
        case shown([BotConnection.Option])
        case failed(String)
    }
    let settingsNote = NSTextField(wrappingLabelWithString: "")
    private let settingRows = NSStackView()
    private(set) var popups: [String: NSPopUpButton] = [:]
    static let settingsPage = 1
    private var before: BotBefore

    init(_ bots: BotManager, bot: Bot?, kind: BotConnection.Kind) {
        self.bots = bots
        self.kind = kind
        self.bot = bot ?? Bot(name: "")
        let hosts = bots.manager.workspace.settings.hosts.filter { $0.box == nil }
        let host = bot?.host
        let all: [(host: UUID?, name: String)] = [(nil, "This Mac")] + hosts.map { ($0.id, $0.name) }
        places = all.contains { $0.host == host } ? all : all + [(host, host.map(bots.manager.serverName) ?? "")]
        picture = BotPicturePicker(bots.store, picture: bot == nil ? BotPictures.free(bots.bots) ?? BotPictures.picture(self.bot) : BotPictures.picture(self.bot))
        let id = self.bot.id
        triggers = BotTriggersForm(bot: id, bots.triggers(of: id), channels: bots.channels.filter { $0.members.contains(id) }, botName: self.bot.name,
                                   control: bots.manager.workspace.settings.control)
        settings = .unseen
        before = BotBefore(id, bots)
        super.init()
        name.stringValue = self.bot.name
        name.placeholderString = kind.displayName
        for p in places { place.menu?.addItem(NSMenuItem(title: p.name, action: nil, keyEquivalent: "")) }
        // One it is known to be on, else the first server: such agents mostly live there.
        place.selectItem(at: places.firstIndex { $0.host == (bot == nil ? hosts.first?.id : host) } ?? 0)
        place.target = self
        place.action = #selector(placeChanged)
        agent.target = self
        agent.action = #selector(agentChanged)
        page("Profile")
        row("Name", name)
        row("Picture", picture)
        row("Runs on", place)
        row(kind.displayName, agent)
        caption(status)
        page(kind.displayName)
        intro("Its soul, memory and tools are its own: change them in \(kind.displayName). These are the settings it offers for its chats in Corral.")
        settingRows.orientation = .vertical
        settingRows.alignment = .leading
        settingRows.spacing = 8
        wide(settingRows)
        settingsNote.font = Fonts.caption
        settingsNote.textColor = .secondaryLabelColor
        settingsNote.isSelectable = false
        wide(settingsNote)
        page("Triggers")
        wide(triggers)
        if let c = self.bot.connection { found = [c] }
        fillAgents()
        find()
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var chosenHost: UUID? { places.indices.contains(place.indexOfSelectedItem) ? places[place.indexOfSelectedItem].host : bot.host }
    private var chosen: BotConnection? { found.indices.contains(agent.indexOfSelectedItem) ? found[agent.indexOfSelectedItem] : nil }
    private var placeName: String { place.titleOfSelectedItem ?? "this Mac" }

    @objc func placeChanged() {
        found = chosenHost == bot.host ? [bot.connection].compactMap { $0 } : []
        fillAgents()
        find()
    }

    @objc func agentChanged() {
        forgetSettings()
        if tabs.selectedSegment == Self.settingsPage { look() }
    }

    private func find() {
        let id = UUID()
        search = id
        status.stringValue = "Looking for \(kind.displayName) on \(placeName)…"
        bots.links.find(kind, on: chosenHost) { [weak self] all in
            guard let self, self.search == id else { return }
            guard let all else { return self.status.stringValue = "\(self.placeName) can't be reached now." }
            let was = self.chosen, own = self.chosenHost == self.bot.host ? self.bot.connection : nil
            // Its own stays, with what is set for it, also while it isn't running.
            self.found = [own].compactMap { $0 } + all.filter { a in own.map { !a.isSame($0) } ?? true }
            self.fillAgents(keeping: was)
            let here = own.map { o in all.contains { $0.isSame(o) } } ?? !all.isEmpty
            self.status.stringValue = here ? "" : own != nil ? "It isn't running on \(self.placeName) now."
                : "No \(self.kind.displayName) found on \(self.placeName). It has to be installed there, or run in a Docker container."
        }
    }

    /// `was`: chosen before; while it is still there, so is what is shown and picked for it.
    private func fillAgents(keeping was: BotConnection? = nil) {
        agent.removeAllItems()
        for c in found { agent.menu?.addItem(NSMenuItem(title: c.container ?? RelativeTime.abbreviatePath(c.program), action: nil, keyEquivalent: "")) }
        agent.isEnabled = !found.isEmpty
        if let was, let i = found.firstIndex(where: { $0.isSame(was) }) { return agent.selectItem(at: i) }
        agentChanged()
    }

    // MARK: Its settings

    override func tabChanged() {
        super.tabChanged()
        if tabs.selectedSegment == Self.settingsPage, case .unseen = settings { look() }
    }

    private func forgetSettings() {
        if case .looking(let end) = settings { end() }
        settings = .unseen
        showSettings()
    }

    private func look() {
        guard let chosen else { return showSettings() }
        if case .looking(let end) = settings { end() }
        let host = chosenHost
        if let known = offered.first(where: { $0.host == host && $0.agent.isSame(chosen) }) {
            settings = .shown(known.settings)
            return showSettings()
        }
        // Before the call: it may answer at once.
        settings = .looking({})
        var answered = false
        let end = bots.links.look(chosen, on: host) { [weak self] r in
            answered = true
            guard let self else { return }
            switch r {
            case .success(let all):
                self.offered.append((host, chosen, all))
                self.settings = .shown(all)
            case .failure(let p): self.settings = .failed(p.text)
            }
            self.showSettings()
        }
        if !answered { settings = .looking(end) }
        showSettings()
    }

    private func showSettings() {
        settingRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        popups = [:]
        switch settings {
        case .unseen: settingsNote.stringValue = chosen == nil ? "Choose which \(kind.displayName) it is first." : ""
        case .looking: settingsNote.stringValue = "Asking it…"
        case .failed(let why): settingsNote.stringValue = why
        case .shown(let all):
            settingsNote.stringValue = all.isEmpty ? "It offers none." : ""
            for o in all { settingRows.addArrangedSubview(row(o)) }
        }
    }

    private func row(_ o: BotConnection.Option) -> NSView {
        let label = NSTextField(labelWithString: o.name), popup = Dropdown()
        label.alignment = .right
        label.lineBreakMode = .byTruncatingTail
        label.widthAnchor.constraint(equalToConstant: Self.labelWidth).isActive = true
        popup.widthAnchor.constraint(equalToConstant: Self.fieldWidth).isActive = true
        popup.setAccessibilityLabel(o.name)
        let now = o.choices.first { $0.value == o.current }?.name ?? o.current
        popup.menu?.addItem(NSMenuItem(title: "As in \(kind.displayName) (\(now))", action: nil, keyEquivalent: ""))
        for c in o.choices {
            let item = NSMenuItem(title: c.name, action: nil, keyEquivalent: "")
            item.representedObject = c.value
            popup.menu?.addItem(item)
        }
        let set = chosen?.options[o.id]
        popup.selectItem(at: set.flatMap { v in o.choices.firstIndex { $0.value == v } }.map { $0 + 1 } ?? 0)
        popups[o.id] = popup
        let row = NSStackView(views: [label, popup])
        row.alignment = .firstBaseline
        row.spacing = 8
        return row
    }

    /// The sheet is gone.
    func close() {
        search = UUID()
        if case .looking(let end) = settings { end() }
        settings = .unseen
    }

    /// What is wrong with the form, or nil once it is saved.
    func save() -> String? {
        let clean = Bot.cleanName(name.stringValue.isEmpty ? kind.displayName : name.stringValue)
        guard !clean.isEmpty else { return "Give the bot a name." }
        guard !bots.nameTaken(clean, except: bot.id) else { return "“\(clean)” is taken. Mentions need different names." }
        guard var connection = chosen else { return "No \(kind.displayName) is chosen. Pick where it runs." }
        if let why = triggers.problem() {
            show(page: 2)
            return why
        }
        // All of them: one it no longer offers would keep it from answering.
        if case .shown = settings { connection.options = popups.compactMapValues { $0.selectedItem?.representedObject as? String } }
        if let why = before.problem(bots) { return why }
        let host = chosenHost
        if let now = bots.bot(bot.id) { bot = now }
        (bot.name, bot.host, bot.connection) = (clean, host, connection)
        do {
            bot.picture = try picture.save()
            try bots.save(bot)
            bots.save(triggers: triggers.triggers, of: bot.id)
        } catch { return "Couldn't save: \(error.localizedDescription)" }
        before = BotBefore(bot.id, bots)
        return nil
    }
}

/// The small icon behind a bot's name: which agent it is, with that agent's own logo. iPhones show none.
enum BotMark {
    static func symbol(_ bot: Bot) -> String {
        switch bot.connection?.kind {
        case .hermes: "builtin:hermes"
        case .openclaw: "builtin:openclaw"
        case nil:
            switch bot.agent {
            case .claude: "builtin:claude"
            case .opencode: "builtin:opencode"
            case .pi: "builtin:pi"
            case .codex, .shell: GlyphCache.agentSymbol(bot.agent)
            }
        }
    }

    static func show(_ bot: Bot?, in view: NSImageView, size: CGFloat, color: NSColor) {
        view.isHidden = bot == nil
        guard let bot else { return }
        // A symbol is drawn larger than its point size; a logo fills its own.
        view.image = AppIcons.image(symbol(bot), size: (size * 1.6).rounded(), tint: color)
            ?? GlyphCache.image(symbol(bot), size: size, weight: .medium, colors: [color])
        view.toolTip = bot.kindName
        view.setAccessibilityLabel(bot.kindName)
    }
}
