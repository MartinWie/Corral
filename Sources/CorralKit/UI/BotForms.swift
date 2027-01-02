import AppKit
import CorralCore

/// Labeled rows as an alert's accessory view.
class BotForm: NSView {
    static let width: CGFloat = 440
    static let labelWidth: CGFloat = 76
    static var fieldWidth: CGFloat { width - labelWidth - 8 }
    let stack = BotForm.column()
    /// Rows go here: the form, or the page made last.
    private var target: NSStackView
    let tabs = NSSegmentedControl()
    private let pages = OneOf()

    init() {
        target = stack
        super.init(frame: .zero)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            widthAnchor.constraint(equalToConstant: Self.width),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private static func column() -> NSStackView {
        let s = NSStackView()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 8
        return s
    }

    /// The rows from here on are on a page of their own, chosen at the top.
    func page(_ title: String) {
        if pages.superview == nil {
            tabs.target = self
            tabs.action = #selector(tabChanged)
            stack.spacing = 14
            for v in [tabs, pages] as [NSView] {
                stack.addArrangedSubview(v)
                v.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
            }
            tabs.segmentDistribution = .fillEqually
        }
        target = Self.column()
        pages.add(target)
        tabs.segmentCount += 1
        tabs.setLabel(title, forSegment: tabs.segmentCount - 1)
        tabs.selectedSegment = 0
    }

    func show(page: Int) {
        tabs.selectedSegment = page
        pages.shown = page
    }

    @objc func tabChanged() { pages.shown = tabs.selectedSegment }

    /// Across the form, without a label.
    func wide(_ view: NSView) {
        view.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        target.addArrangedSubview(view)
    }

    static func textBox(height: CGFloat) -> (box: NSScrollView, text: NSTextView) {
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: height))
        text.isRichText = false
        text.font = .systemFont(ofSize: 12)
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.allowsUndo = true
        let box = NSScrollView(frame: text.frame)
        box.documentView = text
        box.hasVerticalScroller = true
        box.borderType = .bezelBorder
        box.heightAnchor.constraint(equalToConstant: height).isActive = true
        return (box, text)
    }

    func row(_ title: String, _ control: NSView) {
        let label = NSTextField(labelWithString: title)
        label.alignment = .right
        label.widthAnchor.constraint(equalToConstant: Self.labelWidth).isActive = true
        let row = NSStackView(views: [label, control])
        row.alignment = control is NSControl || (control as? NSStackView)?.orientation == .horizontal ? .firstBaseline : .top
        row.spacing = 8
        control.widthAnchor.constraint(equalToConstant: Self.fieldWidth).isActive = true
        if !title.isEmpty { control.setAccessibilityLabel(title) }
        target.addArrangedSubview(row)
    }

    func caption(_ field: NSTextField) {
        field.font = Fonts.caption
        field.textColor = .secondaryLabelColor
        field.isSelectable = false
        row("", field)
    }

    /// A caption across the form.
    func intro(_ text: String) {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = Fonts.caption
        field.textColor = .secondaryLabelColor
        field.isSelectable = false
        wide(field)
    }

    /// Sized for `NSAlert`, which places its accessory by frame.
    func fit() {
        layoutSubtreeIfNeeded()
        setFrameSize(fittingSize)
    }
}

/// A bot as a form was opened with it: `corral` or a bot may change it meanwhile, which isn't overwritten unseen.
struct BotBefore {
    private let id: UUID
    private var bot: Bot?, triggers: [BotTrigger]

    @MainActor init(_ id: UUID, _ bots: BotManager) {
        self.id = id
        (bot, triggers) = Self.now(id, bots)
    }

    /// Without what the form doesn't show.
    @MainActor private static func now(_ id: UUID, _ bots: BotManager) -> (Bot?, [BotTrigger]) {
        var bot = bots.bot(id)
        bot?.unsent = nil
        bot?.memoryEdited = nil
        bot?.madeBy = nil
        return (bot, bots.triggers(of: id).map { t in
            var t = t
            (t.last, t.seen) = (.distantPast, nil)
            return t
        })
    }

    /// What to tell the user before it is saved: a change once, that it is gone each time.
    @MainActor mutating func problem(_ bots: BotManager) -> String? {
        let now = Self.now(id, bots)
        guard let was = bot else { return nil }
        guard now.0 != nil else { return "\(was.name) was deleted while you were editing." }
        guard now.0 != bot || now.1 != triggers else { return nil }
        (bot, triggers) = now
        return "\(was.name) was changed while you were editing. Save again to replace that change with yours."
    }
}

/// A folder to work in: its path, Choose…, and clearing it. On a server the path is typed.
final class BotFolderField: NSView {
    var path: String? { didSet { refresh() } }
    var onServer = false { didSet { refresh() } }
    let typed = BoxField()
    private let choose = NSButton(title: "Choose…", target: nil, action: nil)
    private let empty: String
    /// Files too.
    private let files: Bool
    private let label = NSTextField(labelWithString: "")
    private let clear = NSButton(title: "Clear", target: nil, action: nil)

    init(_ path: String?, empty: String, files: Bool = false) {
        self.path = path
        self.empty = empty
        self.files = files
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
        Presenter.chooseDirectory(start: path ?? NSHomeDirectory(), prompt: "Choose", files: files, window: nil) { [weak self] url in
            if let url { self?.path = url.path }
        }
    }
}

final class BotEditor: BotForm, NSTextFieldDelegate {
    let bots: BotManager
    private(set) var bot: Bot
    let name = BoxField()
    let model = ModelField()
    let soul: NSTextView, memory: NSTextView
    let soulRule = Dropdown(), versions = Dropdown()
    let triggers: BotTriggersForm
    /// The files as last read here: the bot may write them meanwhile.
    private var opened: [String: String] = [:]
    /// Newest first: the current one leads.
    private var souls: [BotStore.Soul] = []
    let agent = Dropdown(), access = Dropdown(), place = Dropdown()
    let accessNote = NSTextField(wrappingLabelWithString: "")
    let folder: BotFolderField
    let picture: BotPicturePicker
    private var agents: [AgentKind] = []
    /// The one the model field is about.
    private var modelAgent: AgentKind
    private var before: BotBefore
    private let places: [(host: UUID?, name: String)]
    static let accessNames: [BotAccess: String] = [.full: "Full access", .ask: "Ask first"]
    static let fullNote = "The bot runs commands and edits files without asking you."
    static let askNote = "The bot asks you in the chat before it runs commands or edits files."
    static let rules: [(SoulRule, String)] = [(.asked, "Only when you ask"), (.own, "Whenever it finds a better way"), (.never, "Never")]
    static let soulIntro = "Describe who the bot is and what it does. The bot reads this in every conversation."
    static let soulNote = "The chat tells you when the bot changes its soul. With “Never”, Corral undoes such changes."
    static let memoryIntro = "The bot writes down here what it learns about you and its work. It reads these notes at every start."
    static let moveNote = "If you move the bot, its soul and memory move too. With Claude Code or PI, its conversations also move."
    static let piNote = "PI never asks for permission. It always runs commands and edits files without asking you."

    init(_ bots: BotManager, bot: Bot?) {
        self.bots = bots
        let offered = bots.places, standard = bots.manager.workspace.settings.botHost
        self.bot = bot ?? Bot(name: "", host: offered.contains { $0.host == standard } ? standard : offered.first?.host)
        let host = self.bot.host
        // One that can't run it now (a removed server) stays named until another is chosen.
        places = offered.contains { $0.host == host } ? offered : offered + [(host, host.map(bots.manager.serverName) ?? "This Mac")]
        folder = BotFolderField(self.bot.directory, empty: "Its own folder")
        picture = BotPicturePicker(bots.store, picture: bot == nil ? BotPictures.free(bots.bots) ?? BotPictures.picture(self.bot)
                                       : BotPictures.picture(self.bot))
        let id = self.bot.id, soulBox: NSScrollView, memoryBox: NSScrollView
        modelAgent = self.bot.agent
        before = BotBefore(id, bots)
        (soulBox, soul) = Self.textBox(height: 280)
        (memoryBox, memory) = Self.textBox(height: 320)
        triggers = BotTriggersForm(bot: id, bots.triggers(of: id), channels: bots.channels.filter { $0.members.contains(id) },
                                   botName: self.bot.name, control: bots.manager.workspace.settings.control)
        super.init()
        name.stringValue = self.bot.name
        name.placeholderString = "Scout"
        name.delegate = self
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
        if let bot {
            for file in BotHomes.files { opened[file] = bots.store.read(file, of: bot) }
        }
        soul.string = opened["SOUL.md"] ?? ""
        memory.string = opened["MEMORY.md"] ?? ""
        soulRule.addItems(withTitles: Self.rules.map(\.1))
        soulRule.selectItem(at: Self.rules.firstIndex { $0.0 == self.bot.soulRule ?? .asked } ?? 0)
        versions.target = self
        versions.action = #selector(versionPicked)
        page("Profile")
        row("Name", name)
        row("Picture", picture)
        if places.count > 1 {
            row("Runs on", place)
            if bot != nil { caption(NSTextField(wrappingLabelWithString: Self.moveNote)) }
        }
        row("Agent", agent)
        row("Model", model)
        row("Access", access)
        caption(accessNote)
        row("Works in", folder)
        page("Soul")
        intro(Self.soulIntro)
        soulBox.setAccessibilityLabel("Soul")
        wide(soulBox)
        if bot != nil {
            wide(Self.line("Version", versions))
            fillVersions()
        }
        wide(Self.line("The bot may change it", soulRule))
        intro(Self.soulNote)
        page("Memory")
        intro(Self.memoryIntro)
        memoryBox.setAccessibilityLabel("Memory")
        wide(memoryBox)
        page("Triggers")
        wide(triggers)
        fillAgents(self.bot.agent)
        folder.onServer = host != nil
        triggers.onServer = host != nil
        fillAccess(self.bot.access)
        fillModels()
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let date: DateFormatter = {
        let f = DateFormatter()
        (f.dateStyle, f.timeStyle) = (.medium, .medium)
        return f
    }()

    private static func line(_ title: String, _ menu: Dropdown) -> NSStackView {
        menu.setAccessibilityLabel(title)
        return NSStackView(views: [NSTextField(labelWithString: title), menu])
    }

    private func fillVersions() {
        souls = bots.store.soulVersions(bot)
        versions.removeAllItems()
        // Items, not titles: two may be from the same second.
        for (i, v) in souls.enumerated() {
            let date = Self.date.string(from: v.date)
            versions.menu?.addItem(NSMenuItem(title: i == 0 ? "Current (\(date))" : date, action: nil, keyEquivalent: ""))
        }
        versions.selectItem(at: 0)
    }

    /// That soul goes into the editor, to be saved or undone.
    @objc func versionPicked() {
        let i = versions.indexOfSelectedItem
        guard souls.indices.contains(i) else { return }
        let all = NSRange(location: 0, length: (soul.string as NSString).length)
        guard soul.shouldChangeText(in: all, replacementString: souls[i].text) else { return }
        soul.replaceCharacters(in: all, with: souls[i].text)
        soul.didChangeText()
    }

    func choose(place host: UUID?) {
        guard let i = places.firstIndex(where: { $0.host == host }) else { return }
        place.selectItem(at: i)
        placeChanged()
    }

    /// A trigger's command names the bot.
    func controlTextDidChange(_ note: Notification) { triggers.botName = Bot.cleanName(name.stringValue) }

    private var chosenHost: UUID? { places.indices.contains(place.indexOfSelectedItem) ? places[place.indexOfSelectedItem].host : bot.host }

    /// The question to ask before this is saved.
    var leavingSandbox: (title: String, text: String)? { bots.manager.leavingSandbox(bots.bot(bot.id), to: chosenHost) }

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
        triggers.onServer = chosenHost != nil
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
        if chosenAgent != modelAgent { model.model = chosenAgent == bot.agent ? bot.model : "" }
        modelAgent = chosenAgent
        fillModels()
        refreshAccess()
    }

    private func fillModels() {
        let agent = chosenAgent
        model.offerModels([])
        // The other agents' lists are what this Mac has; Claude's names are the same everywhere.
        guard chosenHost == nil || agent == .claude else { return }
        bots.manager.loadModels(agent) { [weak self] list in
            if let self, self.chosenAgent == agent, self.chosenHost == nil || agent == .claude { self.model.offerModels(list) }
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
        // Written by the bot while the form was open: its version, unless this one was edited too.
        for (file, text, page) in [("SOUL.md", soul, 1), ("MEMORY.md", memory, 2)] where opened[file] != nil {
            let now = bots.store.read(file, of: bot)
            guard now != opened[file] else { continue }
            let edited = text.string != opened[file]
            opened[file] = now
            if page == 1 { fillVersions() }
            if edited {
                show(page: page)
                return "\(clean) changed its \(page == 1 ? "soul" : "memory") while this was open. Save again to replace that with yours."
            }
            text.string = now
        }
        if let why = triggers.problem() {
            show(page: 3)
            return why
        }
        if let why = before.problem(bots) { return why }
        let (agent, host) = (chosenAgent, chosenHost)
        // With what else became of it meanwhile.
        if let now = bots.bot(bot.id) { bot = now }
        bot.name = clean
        bot.agent = agent
        bot.model = model.model
        // The user's yes, not the one its session got when it made it.
        let free = bots.access(bot) == .full
        bot.access = chosenAccess
        if !free, bots.access(bot) == .full { bot.madeBy = nil }
        bot.directory = folder.chosen
        bot.host = host
        let rule = Self.rules[max(0, soulRule.indexOfSelectedItem)].0
        bot.soulRule = rule == .asked ? nil : rule
        let text = soul.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let written = text.isEmpty ? Bot.plainSoul(clean) : soul.string == opened["SOUL.md"] ? nil : text
        do {
            bot.picture = try picture.save()
            try bots.save(bot, soul: written, memory: memory.string == opened["MEMORY.md"] ? nil : memory.string)
            bots.save(triggers: triggers.triggers, of: bot.id)
        } catch {
            return "Couldn't save: \(error.localizedDescription)"
        }
        before = BotBefore(bot.id, bots)
        return nil
    }
}

final class BotChannelEditor: BotForm {
    let bots: BotManager
    private(set) var channel: BotChannel
    let name = BoxField()
    private(set) var checks: [NSButton] = []
    let lead = Dropdown()
    let folder: BotFolderField
    /// As the boxes list them.
    private let listed: [Bot]
    private var before: BotChannel?

    init(_ bots: BotManager, channel: BotChannel?) {
        self.bots = bots
        self.channel = channel ?? BotChannel(name: "", members: bots.bots.map(\.id), lead: bots.bots.first?.id)
        folder = BotFolderField(self.channel.directory, empty: "Each bot's own folder")
        listed = bots.bots
        before = channel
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
        caption(NSTextField(wrappingLabelWithString: "The lead answers messages that mention no bot. In a thread, the bot that wrote last answers."))
        row("Works in", folder)
        if bots.bots.contains(where: { $0.host != nil }) {
            caption(NSTextField(wrappingLabelWithString: "This is a folder on this Mac. Bots on servers use their own folder."))
        }
        fillLead(self.channel.lead)
        fit()
    }

    required init?(coder: NSCoder) { fatalError() }

    private var members: [Bot] { zip(listed, checks).filter { $0.1.state == .on && bots.bot($0.0.id) != nil }.map(\.0) }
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
        let clean = BotChannel.cleanName(name.stringValue)
        guard !clean.isEmpty else { return "Give the channel a name." }
        guard !members.isEmpty else { return "A channel needs at least one bot." }
        if let was = before {
            guard let now = bots.channel(channel.id) else { return "#\(was.name) was deleted while you were editing." }
            guard now == was else {
                before = now
                return "#\(was.name) was changed while you were editing. Save again to replace that change with yours."
            }
        }
        channel.name = clean
        channel.members = members.map(\.id)
        channel.lead = chosenLead
        channel.directory = folder.path
        bots.save(channel)
        before = channel
        return nil
    }
}
