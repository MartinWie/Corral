import AppKit
import CorralCore

/// Labeled rows as an alert's accessory view.
class BotForm: NSView {
    static let width: CGFloat = 400
    static let labelWidth: CGFloat = 76
    let stack = NSStackView()

    init() {
        super.init(frame: .zero)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func row(_ title: String, _ control: NSView) {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: Self.labelWidth).isActive = true
        let row = NSStackView(views: [label, control])
        row.alignment = control is NSControl ? .firstBaseline : .top
        row.spacing = 8
        control.widthAnchor.constraint(equalToConstant: Self.width - Self.labelWidth - 8).isActive = true
        control.setAccessibilityLabel(title)
        stack.addArrangedSubview(row)
    }

    func caption(_ field: NSTextField) {
        field.font = Fonts.caption
        field.textColor = .secondaryLabelColor
        field.isSelectable = false
        row("", field)
    }

    /// Sized for `NSAlert`, which places its accessory by frame.
    func fit() {
        layoutSubtreeIfNeeded()
        setFrameSize(fittingSize)
    }
}

/// A folder to work in: its path, Choose…, and clearing it. On a server the path is typed.
final class BotFolderField: NSView {
    var path: String? { didSet { refresh() } }
    var onServer = false { didSet { refresh() } }
    let typed = NSTextField(string: "")
    private let choose = NSButton(title: "Choose…", target: nil, action: nil)
    private let empty: String
    private let label = NSTextField(labelWithString: "")
    private let clear = NSButton(title: "Clear", target: nil, action: nil)

    init(_ path: String?, empty: String) {
        self.path = path
        self.empty = empty
        super.init(frame: .zero)
        choose.target = self
        choose.action = #selector(pick)
        typed.placeholderString = empty
        typed.setContentHuggingPriority(.defaultLow, for: .horizontal)
        clear.target = self
        clear.action = #selector(reset)
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, typed, clear, choose])
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        for b in [choose, clear] { b.controlSize = .small }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor), row.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func refresh() {
        label.stringValue = path.map(RelativeTime.abbreviatePath) ?? empty
        label.textColor = path == nil ? .secondaryLabelColor : .labelColor
        clear.isHidden = path == nil || onServer
        label.isHidden = onServer
        choose.isHidden = onServer
        typed.isHidden = !onServer
        if onServer { typed.stringValue = path ?? "" }
    }

    /// What is set, also when it was typed.
    var chosen: String? {
        guard onServer else { return path }
        let p = typed.stringValue.trimmingCharacters(in: .whitespaces)
        return p.isEmpty ? nil : p
    }

    @objc private func reset() { path = nil }
    @objc private func pick() {
        // On top of the form's sheet: no window to attach to.
        Presenter.chooseDirectory(start: path ?? NSHomeDirectory(), prompt: "Choose", window: nil) { [weak self] url in
            if let url { self?.path = url.path }
        }
    }
}

final class BotEditor: BotForm, NSTextFieldDelegate {
    let bots: BotManager
    private(set) var bot: Bot
    let name = NSTextField(string: ""), emoji = NSTextField(string: "")
    let model = ModelField()
    let soul = NSTextView(frame: NSRect(x: 0, y: 0, width: 316, height: 110))
    let agent = NSPopUpButton(), access = NSPopUpButton(), place = NSPopUpButton()
    let accessNote = NSTextField(wrappingLabelWithString: "")
    let folder: BotFolderField
    let picture: BotPicturePicker
    private var agents: [AgentKind] = []
    private let places: [(host: UUID?, name: String)]
    static let accessNames: [BotAccess: String] = [.full: "Full access", .ask: "Ask first"]
    static let fullNote = "Runs commands and edits files without asking, and skips the agent's own warning about that."
    static let askNote = "The agent's permission prompts show in the chat."
    static let piNote = "PI has no permission prompts: it always runs without asking."

    init(_ bots: BotManager, bot: Bot?) {
        self.bots = bots
        let offered = bots.places
        self.bot = bot ?? Bot(name: "", host: offered.first?.host)
        let host = self.bot.host
        // One that can't run it now (a removed server) stays named until another is chosen.
        places = offered.contains { $0.host == host } ? offered : offered + [(host, host.map(bots.manager.serverName) ?? "This Mac")]
        folder = BotFolderField(self.bot.directory, empty: "Its own folder")
        // A new bot starts with a creature no other has.
        let taken = Set(bots.bots.compactMap(\.picture))
        picture = BotPicturePicker(bots.store, picture: bot == nil ? BotPictures.shipped.first { !taken.contains($0) } : self.bot.picture,
                                   plain: .emoji(self.bot.emoji))
        super.init()
        name.stringValue = self.bot.name
        name.placeholderString = "Scout"
        emoji.stringValue = self.bot.emoji
        emoji.delegate = self
        picture.onPlain = { [weak self] in self.map { _ = $0.window?.makeFirstResponder($0.emoji) } }
        model.model = self.bot.model
        // Items, not titles: a popup drops doubled titles.
        for p in places { place.menu?.addItem(NSMenuItem(title: p.name, action: nil, keyEquivalent: "")) }
        place.selectItem(at: places.firstIndex { $0.host == host } ?? 0)
        place.target = self
        place.action = #selector(placeChanged)
        agent.target = self
        agent.action = #selector(agentChanged)
        access.target = self
        access.action = #selector(refreshNote)
        soul.isRichText = false
        soul.font = .systemFont(ofSize: 12)
        soul.string = bot.map { bots.store.read("SOUL.md", of: $0) } ?? ""
        soul.isVerticallyResizable = true
        soul.autoresizingMask = [.width]
        soul.allowsUndo = true
        let box = NSScrollView()
        box.documentView = soul
        box.hasVerticalScroller = true
        box.borderType = .bezelBorder
        box.heightAnchor.constraint(equalToConstant: 110).isActive = true
        row("Name", name)
        row("Picture", picture)
        row("Emoji", emoji)
        row("Job", box)
        if places.count > 1 { row("Runs on", place) }
        row("Agent", agent)
        row("Model", model)
        row("Access", access)
        caption(accessNote)
        row("Works in", folder)
        fillAgents(self.bot.agent)
        folder.onServer = host != nil
        fillAccess(self.bot.access)
        fillModels()
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var chosenEmoji: String { emoji.stringValue.trimmingCharacters(in: .whitespaces).first.map(String.init) ?? "🤖" }

    /// Typing an emoji picks it.
    func controlTextDidChange(_ note: Notification) {
        guard note.object as? NSTextField === emoji else { return }
        picture.choose(nil)
        picture.plain = .emoji(chosenEmoji)
    }

    private var chosenHost: UUID? { places.indices.contains(place.indexOfSelectedItem) ? places[place.indexOfSelectedItem].host : bot.host }

    private func fillAgents(_ selected: AgentKind) {
        let offered = bots.agents(on: chosenHost)
        // The bot's own stays while its place is the same: it may come back there.
        agents = offered.contains(selected) || chosenHost != bot.host ? offered : offered + [selected]
        agent.removeAllItems()
        agent.addItems(withTitles: agents.map(\.displayName))
        agent.selectItem(at: agents.firstIndex(of: selected) ?? 0)
    }

    /// Another machine: its agents, and a folder there.
    @objc func placeChanged() {
        fillAgents(chosenAgent)
        folder.onServer = chosenHost != nil
        folder.path = chosenHost == bot.host ? bot.directory : nil
        agentChanged()
    }

    private var chosenAgent: AgentKind { agents.indices.contains(agent.indexOfSelectedItem) ? agents[agent.indexOfSelectedItem] : bot.agent }
    private var chosenAccess: BotAccess? { [nil, .full, .ask][max(0, access.indexOfSelectedItem)] }

    private func fillAccess(_ selected: BotAccess?) {
        let standard = bots.manager.workspace.settings.botAccess
        access.removeAllItems()
        access.addItems(withTitles: ["Default (\(Self.accessNames[standard]!))", Self.accessNames[.full]!, Self.accessNames[.ask]!])
        access.selectItem(at: selected == nil ? 0 : selected == .full ? 1 : 2)
        refreshAccess()
    }

    /// Another agent has other models: its default, or the bot's own again when it comes back.
    @objc func agentChanged() {
        model.model = chosenAgent == bot.agent ? bot.model : ""
        fillModels()
        refreshAccess()
    }

    private func fillModels() {
        let agent = chosenAgent
        model.offer([])
        // The other agents' lists are what this Mac has; Claude's names are the same everywhere.
        guard chosenHost == nil || agent == .claude else { return }
        bots.manager.loadModels(agent) { [weak self] list in
            if let self, self.chosenAgent == agent, self.chosenHost == nil || agent == .claude { self.model.offer(list) }
        }
    }

    @objc func refreshAccess() {
        access.isEnabled = Bot.asks(chosenAgent)
        refreshNote()
    }

    @objc func refreshNote() {
        let now = chosenAccess ?? bots.manager.workspace.settings.botAccess
        accessNote.stringValue = !Bot.asks(chosenAgent) ? Self.piNote : now == .full ? Self.fullNote : Self.askNote
    }

    /// What is wrong with the form, or nil once it is saved.
    func save() -> String? {
        let clean = Bot.cleanName(name.stringValue)
        guard !clean.isEmpty else { return "Give the bot a name." }
        guard !bots.nameTaken(clean, except: bot.id) else { return "“\(clean)” is taken. Mentions need different names." }
        bot.name = clean
        bot.emoji = chosenEmoji
        bot.agent = chosenAgent
        bot.model = model.model
        bot.access = chosenAccess
        bot.directory = folder.chosen
        bot.host = chosenHost
        let text = soul.string.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            bot.picture = try picture.save()
            try bots.save(bot, soul: text.isEmpty ? "You are \(clean). Help with whatever you are asked." : text)
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
        return nil
    }
}

final class BotChannelEditor: BotForm {
    let bots: BotManager
    private(set) var channel: BotChannel
    let name = NSTextField(string: "")
    private(set) var checks: [NSButton] = []
    let lead = NSPopUpButton()
    let folder: BotFolderField

    init(_ bots: BotManager, channel: BotChannel?) {
        self.bots = bots
        self.channel = channel ?? BotChannel(name: "", members: bots.bots.map(\.id), lead: bots.bots.first?.id)
        folder = BotFolderField(self.channel.directory, empty: "Each bot's own folder")
        super.init()
        name.stringValue = self.channel.name
        name.placeholderString = "releases"
        row("Name", name)
        checks = bots.bots.map { b in
            let c = NSButton(checkboxWithTitle: b.name, target: self, action: #selector(refreshLead))
            c.state = self.channel.members.contains(b.id) ? .on : .off
            return c
        }
        let members = NSStackView(views: zip(bots.bots, checks).map { b, check in
            NSStackView(views: [check, NSImageView(image: BotPictures.image(b, bots.store, size: 18))])
        })
        members.orientation = .vertical
        members.alignment = .leading
        members.spacing = 4
        row("Bots", members)
        row("Lead", lead)
        caption(NSTextField(wrappingLabelWithString: "Answers what mentions nobody. In a thread, the bot that spoke last does."))
        row("Works in", folder)
        if bots.bots.contains(where: { $0.host != nil }) {
            caption(NSTextField(wrappingLabelWithString: "A folder on this Mac. Bots on servers work in their own."))
        }
        fillLead(self.channel.lead)
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var members: [Bot] { zip(bots.bots, checks).filter { $0.1.state == .on }.map(\.0) }
    private var leads: [Bot] = []

    private func fillLead(_ selected: UUID?) {
        leads = members
        lead.removeAllItems()
        lead.addItem(withTitle: "Nobody")
        // Items, not titles: a popup drops doubled titles.
        for b in leads { lead.menu?.addItem(NSMenuItem(title: b.name, action: nil, keyEquivalent: "")) }
        lead.selectItem(at: (leads.firstIndex { $0.id == selected } ?? -1) + 1)
    }

    private var chosenLead: UUID? { leads.indices.contains(lead.indexOfSelectedItem - 1) ? leads[lead.indexOfSelectedItem - 1].id : nil }

    @objc func refreshLead() { fillLead(chosenLead) }

    func save() -> String? {
        let clean = Bot.cleanName(name.stringValue.replacingOccurrences(of: "#", with: ""))
        guard !clean.isEmpty else { return "Give the channel a name." }
        guard !members.isEmpty else { return "A channel needs at least one bot." }
        channel.name = clean
        channel.members = members.map(\.id)
        channel.lead = chosenLead
        channel.directory = folder.path
        bots.save(channel)
        return nil
    }
}
