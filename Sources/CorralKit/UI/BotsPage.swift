import AppKit
import CorralCore

/// Who the card belongs to while it shows a bot: picture, name, what it is, and at the right the way to its
/// settings and the switch between chat and terminal. The same bar sits above both.
final class BotHeader: NSView {
    static let height: CGFloat = 58, pictureSize: CGFloat = 38
    let picture = NSImageView()
    let title = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    let edit = GhostButton(symbol: "slider.horizontal.3", size: 14, frame: NSRect(x: 0, y: 0, width: 30, height: 28))
    let toggle = GhostButton(symbol: BotHeader.terminalSymbol, size: 15, frame: NSRect(x: 0, y: 0, width: 34, height: 28))
    static let terminalSymbol = "apple.terminal", chatSymbol = "text.bubble"
    private let line = NSView()
    private var titleLeading: NSLayoutConstraint!
    /// Full screen: the card has no round corners.
    var flat = false { didSet { needsDisplay = true } }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        subtitle.font = Fonts.caption
        for l in [title, subtitle] {
            l.lineBreakMode = .byTruncatingTail
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        for b in [edit, toggle] { b.surface = .card }
        edit.toolTip = "Settings"
        edit.setAccessibilityLabel("Settings")
        line.wantsLayer = true
        for v in [picture, title, subtitle, edit, toggle, line] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        titleLeading = title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            picture.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            picture.centerYAnchor.constraint(equalTo: centerYAnchor),
            picture.widthAnchor.constraint(equalToConstant: Self.pictureSize), picture.heightAnchor.constraint(equalToConstant: Self.pictureSize),
            titleLeading,
            title.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 2),
            title.trailingAnchor.constraint(lessThanOrEqualTo: edit.leadingAnchor, constant: -8),
            subtitle.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 1),
            subtitle.leadingAnchor.constraint(equalTo: title.leadingAnchor),
            subtitle.trailingAnchor.constraint(lessThanOrEqualTo: edit.leadingAnchor, constant: -8),
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            toggle.centerYAnchor.constraint(equalTo: centerYAnchor),
            edit.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -4),
            edit.centerYAnchor.constraint(equalTo: centerYAnchor),
            line.leadingAnchor.constraint(equalTo: leadingAnchor), line.trailingAnchor.constraint(equalTo: trailingAnchor),
            line.bottomAnchor.constraint(equalTo: bottomAnchor), line.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The card doesn't clip: the band has its round top corners.
    override func draw(_ dirtyRect: NSRect) {
        Theme.ramp(.card).sunken.setFill()
        guard !flat else { return bounds.fill() }
        let radius = CardView.radius - 1
        // The lower corners lie below the edge.
        NSBezierPath(rect: bounds).addClip()
        NSBezierPath(roundedRect: NSRect(x: 0, y: -radius, width: bounds.width, height: bounds.height + radius), xRadius: radius, yRadius: radius).fill()
    }

    func applyColors() {
        let r = Theme.ramp(.card)
        line.layer?.backgroundColor = r.hairlineStrong.cgColor
        title.textColor = r.primary
        subtitle.textColor = r.secondary
        needsDisplay = true
    }

    func fill(_ name: String, _ detail: String, picture image: NSImage?, terminal: Bool) {
        title.stringValue = name
        subtitle.stringValue = detail
        picture.image = image
        picture.isHidden = image == nil
        titleLeading.constant = image == nil ? 16 : 12 + Self.pictureSize + 12
        toggle.symbol = terminal ? Self.chatSymbol : Self.terminalSymbol
        toggle.toolTip = terminal ? "Show chat" : "Show terminal"
        toggle.setAccessibilityLabel(toggle.toolTip)
    }
}

/// The bots on the main card: a room's chat, and a thread beside it. `header` sits above, placed by the card's
/// owner, who also puts the room's terminal below it.
final class BotsPage: NSView {
    let bots: BotManager
    let header = BotHeader()
    let chat: BotChatView
    let thread: BotChatView
    let empty = NSStackView()
    private let line = NSView()
    private(set) var room: UUID?
    /// The chat ends at the thread, or at the card's edge.
    private var besideThread: NSLayoutConstraint!, alone: NSLayoutConstraint!
    /// Shows a session's terminal below the header.
    var onTerminal: (UUID) -> Void = { _ in }
    /// Another room or thread is shown.
    var onPlace: () -> Void = {}
    static let threadPaneWidth: CGFloat = 340

    /// What is on screen: the open thread, else the room.
    var place: BotPlace? { thread.place ?? chat.place }

    init(_ bots: BotManager) {
        self.bots = bots
        chat = BotChatView(bots)
        thread = BotChatView(bots, bar: "Thread")
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        build()
        bots.observe { [weak self] in self?.botsChanged() }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func build() {
        let hint = NSTextField(wrappingLabelWithString: "A bot keeps its job and what it learns between chats. Put several in a channel and mention them with @.")
        hint.alignment = .center
        hint.widthAnchor.constraint(equalToConstant: 300).isActive = true
        empty.orientation = .vertical
        empty.spacing = 14
        empty.setViews([hint, ProminentButton(title: "New Bot", target: self, action: #selector(newBot(_:)))], in: .center)
        line.wantsLayer = true
        for v in [chat, line, thread, empty] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        let threadWidth = thread.widthAnchor.constraint(equalToConstant: Self.threadPaneWidth)
        // Gives way in a narrow window: the chat keeps some room.
        threadWidth.priority = .defaultHigh
        besideThread = line.leadingAnchor.constraint(equalTo: chat.trailingAnchor)
        alone = chat.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            chat.topAnchor.constraint(equalTo: topAnchor), chat.bottomAnchor.constraint(equalTo: bottomAnchor),
            chat.leadingAnchor.constraint(equalTo: leadingAnchor),
            chat.widthAnchor.constraint(greaterThanOrEqualToConstant: 200),
            alone, line.widthAnchor.constraint(equalToConstant: 1),
            line.topAnchor.constraint(equalTo: topAnchor), line.bottomAnchor.constraint(equalTo: bottomAnchor),
            thread.leadingAnchor.constraint(equalTo: line.trailingAnchor), thread.trailingAnchor.constraint(equalTo: trailingAnchor),
            thread.topAnchor.constraint(equalTo: topAnchor), thread.bottomAnchor.constraint(equalTo: bottomAnchor),
            threadWidth,
            empty.centerXAnchor.constraint(equalTo: centerXAnchor), empty.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        thread.isHidden = true
        line.isHidden = true
        header.edit.target = self
        header.edit.action = #selector(editRoom(_:))
        thread.close.target = self
        thread.close.action = #selector(closeThread(_:))
        chat.onThread = { [weak self] in self?.openThread($0) }
        for c in [chat, thread] {
            c.onTerminal = { [weak self] in self?.onTerminal($0) }
            c.onMe = { [weak self] in self.map { MyPicture.choose($0.bots, on: $0.window) } }
        }
    }

    private func applyColors() {
        let r = Theme.ramp(.card)
        line.layer?.backgroundColor = r.hairline.cgColor
        (empty.views.first as? NSTextField)?.textColor = r.secondary
        header.applyColors()
        header.appearance = Theme.tokens.cardAppearance
        appearance = Theme.tokens.cardAppearance
        chat.applyColors()
        thread.applyColors()
    }

    @objc private func themeChanged() {
        MainActor.assumeIsolated {
            applyColors()
            if !isHidden { refresh() }
        }
    }

    // MARK: Showing

    private func botsChanged() {
        if !isHidden { return refresh() }
        if case .terminal(let place)? = bots.shown { fillHeader(place, session: bots.manager.workspace.selected) }
    }

    func refresh() {
        let known = bots.bots.map(\.id) + bots.channels.map(\.id)
        let gone = room.map(known.contains) != true
        if gone {
            room = known.first
            setThread(nil)
        }
        // Once the chat shows the other room.
        defer { if gone { onPlace() } }
        chat.isHidden = room == nil
        empty.isHidden = room != nil
        header.isHidden = room == nil
        guard let room else { return chat.show(nil) }
        chat.composer.placeholder = "Message " + name(room)
        chat.show(BotPlace(room: room))
        if thread.place != nil { thread.refresh() }
        fillHeader(chat.place!, session: nil)
        if let place { bots.seeShown(place) }
    }

    /// As it is written: "Octo", "#releases".
    func name(_ room: UUID) -> String { bots.bot(room)?.name ?? bots.channel(room).map { "#\($0.name)" } ?? "" }

    /// `session`: whose terminal is below; nil: the chat is.
    func fillHeader(_ place: BotPlace, session: UUID?) {
        let speaker = session.flatMap(bots.seat(session:)).flatMap { bots.bot($0.bot) }
        if let bot = bots.bot(place.room) {
            header.fill(bot.name, bots.describe(bot), picture: BotPictures.image(bot, bots.store, size: BotHeader.pictureSize), terminal: session != nil)
        } else if let channel = bots.channel(place.room) {
            let members = bots.members(channel).map { $0.id == channel.lead ? "\($0.name) (lead)" : $0.name }.joined(separator: ", ")
            header.fill("# \(channel.name)", speaker.map { "\($0.name)’s terminal" + (place.thread == nil ? "" : ", thread") } ?? members,
                        picture: speaker.map { BotPictures.image($0, bots.store, size: BotHeader.pictureSize) }, terminal: session != nil)
        }
        header.toggle.isEnabled = session != nil || !sessions(place).isEmpty
        if !header.toggle.isEnabled { header.toggle.toolTip = "Its terminal starts with the first message" }
    }

    /// nil: the room shown last.
    func open(_ next: BotPlace?, focus: Bool) {
        if let next, next.room != room {
            room = next.room
            setThread(nil)
        }
        refresh()
        if let next, next.thread != thread.place?.thread { setThread(next.thread) }
        onPlace()
        if let place { bots.seeShown(place) }
        if focus { takeFocus() }
    }

    func takeFocus() {
        guard room != nil else { return }
        window?.makeFirstResponder(thread.place == nil ? chat.composer : thread.composer)
    }

    func openThread(_ message: UUID?) {
        setThread(message)
        onPlace()
        takeFocus()
    }

    private func setThread(_ message: UUID?) {
        let place = message.flatMap { m in room.map { BotPlace(room: $0, thread: m) } }
        thread.isHidden = place == nil
        line.isHidden = place == nil
        (place == nil ? besideThread : alone).isActive = false
        (place == nil ? alone : besideThread).isActive = true
        thread.composer.placeholder = "Reply"
        thread.show(place)
    }

    @objc func closeThread(_ sender: Any?) { openThread(nil) }

    /// The sessions talking there, the one to show first at the front: at work, else the last that spoke.
    func sessions(_ place: BotPlace) -> [(bot: Bot, session: UUID)] {
        let speaker = bots.messages(place).last { $0.bot != nil }?.bot
        let seats = bots.seats(place).filter { $0.session.map { bots.manager.workspace.sessions[$0] != nil } == true }
        let first = seats.first { $0.running != nil } ?? seats.first { $0.bot == speaker } ?? seats.first
        return ([first].compactMap { $0 } + seats.filter { $0 != first }).compactMap { s in bots.bot(s.bot).map { ($0, s.session!) } }
    }

    /// The header's switch, from the chat: its terminal, or which one when several bots talk there.
    func showTerminal() {
        guard let place else { return }
        let all = sessions(place)
        guard all.count > 1 else { return all.first.map { onTerminal($0.session) } ?? () }
        let menu = terminalMenu(all)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: header.toggle.bounds.maxY + 4), in: header.toggle)
    }

    func terminalMenu(_ all: [(bot: Bot, session: UUID)]) -> NSMenu {
        let menu = NSMenu()
        for (bot, session) in all {
            let item = NSMenuItem(title: "\(bot.name)’s Terminal", action: #selector(pickTerminal(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = session
            item.image = BotPictures.image(bot, bots.store, size: 18)
            menu.addItem(item)
        }
        return menu
    }

    @objc func pickTerminal(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onTerminal(id) } }

    // MARK: Editing

    @objc func newBot(_ sender: Any?) {
        guard !bots.places.isEmpty else {
            return Presenter.tell("No agent installed", "Bots run on Claude Code, Codex, OpenCode or PI. Install one first.", on: window)
        }
        edit(BotEditor(bots, bot: nil), title: "New bot", exists: false)
    }

    @objc func newChannel(_ sender: Any?) {
        guard !bots.bots.isEmpty else { return newBot(sender) }
        edit(BotChannelEditor(bots, channel: nil), title: "New channel", exists: false)
    }

    @objc func editRoom(_ sender: Any?) { if let room = bots.shown?.place.room { edit(room: room) } }

    func edit(room: UUID) {
        if let bot = bots.bot(room) {
            edit(BotEditor(bots, bot: bot), title: "Edit \(bot.name)", exists: true)
        } else if let channel = bots.channel(room) {
            edit(BotChannelEditor(bots, channel: channel), title: "Edit #\(channel.name)", exists: true)
        }
    }

    private func edit(_ form: BotForm, title: String, note: String = "", exists: Bool) {
        let alert = NSAlert(title, note, buttons: [exists ? "Save" : "Create", "Cancel"] + (exists ? ["Delete…"] : []))
        alert.accessoryView = form
        alert.window.initialFirstResponder = (form as? BotEditor)?.name ?? (form as? BotChannelEditor)?.name
        Presenter.alert(alert, window) { [weak self] answer in
            guard let self, let id = (form as? BotEditor)?.bot.id ?? (form as? BotChannelEditor)?.channel.id else { return }
            switch answer {
            case .alertFirstButtonReturn:
                let problem = (form as? BotEditor)?.save() ?? (form as? BotChannelEditor)?.save()
                if let problem {
                    // Again with what was typed, once this sheet is gone.
                    form.removeFromSuperview()
                    return DispatchQueue.main.async { self.edit(form, title: title, note: problem, exists: exists) }
                }
                if !exists { self.bots.manager.ui?.showBots(BotPlace(room: id), focus: true) }
            case .alertThirdButtonReturn:
                DispatchQueue.main.async { self.confirmDelete(id) }
            default: break
            }
        }
    }

    func confirmDelete(_ room: UUID) {
        let kept = "Its files and messages move to bots/removed in Corral's folder."
        if let bot = bots.bot(room) {
            Presenter.confirm("Delete \(bot.name)?", "Its sessions end. \(kept)", button: "Delete", destructive: true, on: window) { [bots] in
                bots.delete(bot: bot.id)
            }
        } else if let channel = bots.channel(room) {
            Presenter.confirm("Delete #\(channel.name)?", "The bots stay. \(kept)", button: "Delete", destructive: true, on: window) { [bots] in
                bots.delete(channel: channel.id)
            }
        }
    }
}
