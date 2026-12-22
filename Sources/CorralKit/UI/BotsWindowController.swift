import AppKit
import CorralCore

/// A bot or channel in the list: picture or #, name, unread count.
final class BotRailRow: NSView {
    let room: UUID
    let label = NSTextField(labelWithString: "")
    private let glyph: NSView
    private let badge = NSTextField(labelWithString: "")
    private var hovered = false { didSet { needsDisplay = true } }
    private var tracking: NSTrackingArea?
    var selected = false { didSet { needsDisplay = true; setAccessibilitySelected(selected) } }
    var onClick: (() -> Void)?

    init(room: UUID, picture: NSImage?, name: String, unread: Int, busy: Bool) {
        self.room = room
        let hash = NSTextField(labelWithString: "#")
        glyph = picture.map { NSImageView(image: $0) } ?? hash
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 6
        let r = Theme.ramp(.chrome)
        label.stringValue = name
        label.font = unread > 0 ? Fonts.rowTitleStrong : Fonts.rowTitle
        label.textColor = r.primary
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hash.textColor = r.secondary
        hash.alignment = .center
        badge.stringValue = unread > 0 ? "\(unread)" : busy ? "…" : ""
        badge.font = Fonts.badge
        badge.textColor = unread > 0 ? Theme.tokens.status.done.text : r.secondary
        for v in [glyph, label, badge] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
            v.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            glyph.widthAnchor.constraint(equalToConstant: 22),
            label.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -6),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(name + (unread > 0 ? ", \(unread) unread" : busy ? ", working" : ""))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let r = Theme.ramp(.chrome)
        layer?.backgroundColor = (selected ? r.selected : hovered ? r.hover : .clear).cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// Bots (⇧⌘B): bots and channels on the left, the chat on a card, a thread beside it.
final class BotsWindowController: NSWindowController, NSWindowDelegate {
    let bots: BotManager
    let root = SettingsRootView()
    let rail = NSStackView()
    let chat: BotChatView
    let thread: BotChatView
    let empty = NSStackView()
    private(set) var room: UUID?
    private var threadWidth: NSLayoutConstraint!
    private var positioned = false
    var frameName = "CorralBotsWindow"
    /// Shows a session's terminal in the main window.
    var onTerminal: (UUID) -> Void = { _ in }
    static let threadPaneWidth: CGFloat = 340

    init(_ bots: BotManager) {
        self.bots = bots
        chat = BotChatView(bots)
        thread = BotChatView(bots)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 680),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: true)
        window.title = "Bots"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        window.contentMinSize = NSSize(width: 820, height: 460)
        window.contentView = root
        super.init(window: window)
        window.delegate = self
        build()
        bots.isShown = { [weak self] place in
            guard let self, self.window?.isKeyWindow == true, self.bots.manager.env.appIsActive() else { return false }
            return self.chat.place == place || self.thread.place == place
        }
        bots.observe { [weak self] in if self?.window?.isVisible == true { self?.refresh() } }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    deinit { NotificationCenter.default.removeObserver(self) }

    private func build() {
        rail.orientation = .vertical
        rail.alignment = .leading
        rail.spacing = 2
        rail.translatesAutoresizingMaskIntoConstraints = false
        let railScroll = NSScrollView()
        railScroll.drawsBackground = false
        railScroll.hasVerticalScroller = true
        railScroll.autohidesScrollers = true
        railScroll.scrollerStyle = .overlay
        railScroll.automaticallyAdjustsContentInsets = false
        let flipped = FlippedClip()
        flipped.drawsBackground = false
        railScroll.contentView = flipped
        railScroll.documentView = rail
        let hint = NSTextField(wrappingLabelWithString: "A bot keeps its job and what it learns between chats. Put several in a channel and mention them with @.")
        hint.alignment = .center
        hint.widthAnchor.constraint(equalToConstant: 300).isActive = true
        empty.orientation = .vertical
        empty.spacing = 14
        empty.setViews([hint, ProminentButton(title: "New Bot", target: self, action: #selector(newBot(_:)))], in: .center)
        for v in [railScroll, chat, thread, empty] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        threadWidth = thread.widthAnchor.constraint(equalToConstant: 0)
        let safe = root.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            railScroll.topAnchor.constraint(equalTo: safe.topAnchor, constant: 8),
            railScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 10),
            railScroll.widthAnchor.constraint(equalToConstant: 200),
            railScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            rail.topAnchor.constraint(equalTo: railScroll.contentView.topAnchor),
            rail.leadingAnchor.constraint(equalTo: railScroll.contentView.leadingAnchor),
            rail.widthAnchor.constraint(equalTo: railScroll.contentView.widthAnchor),
            chat.topAnchor.constraint(equalTo: safe.topAnchor, constant: 2),
            chat.leadingAnchor.constraint(equalTo: railScroll.trailingAnchor, constant: 10),
            chat.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),
            thread.leadingAnchor.constraint(equalTo: chat.trailingAnchor, constant: 10),
            thread.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -10),
            thread.topAnchor.constraint(equalTo: chat.topAnchor),
            thread.bottomAnchor.constraint(equalTo: chat.bottomAnchor),
            threadWidth,
            empty.centerXAnchor.constraint(equalTo: chat.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: chat.centerYAnchor),
        ])
        thread.isHidden = true
        func ghost(_ symbol: String, _ tip: String, _ action: Selector) -> GhostButton {
            let b = GhostButton(symbol: symbol, target: self, action: action)
            b.surface = .card
            b.toolTip = tip
            b.setAccessibilityLabel(tip)
            return b
        }
        chat.buttons.setViews([ghost("terminal", "Open terminal", #selector(openTerminal(_:))),
                               ghost("slider.horizontal.3", "Edit", #selector(editRoom(_:)))], in: .trailing)
        thread.buttons.setViews([ghost("terminal", "Open terminal", #selector(openThreadTerminal(_:))),
                                 ghost("xmark", "Close thread", #selector(closeThread(_:)))], in: .trailing)
        thread.title.stringValue = "Thread"
        chat.onThread = { [weak self] in self?.openThread($0) }
        for c in [chat, thread] { c.onTerminal = { [weak self] in self?.onTerminal($0) } }
    }

    private final class FlippedClip: NSClipView { override var isFlipped: Bool { true } }

    @objc private func themeChanged() {
        MainActor.assumeIsolated {
            root.needsDisplay = true
            chat.applyColors()
            thread.applyColors()
            refresh()
        }
    }

    func present() {
        if !positioned {
            positioned = true
            if window?.setFrameUsingName(frameName) != true { window?.center() }
            window?.setFrameAutosaveName(frameName)
        }
        refresh()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        refresh()
        if let room { bots.markSeen(BotPlace(room: room)) }
    }

    // MARK: Showing

    func refresh() {
        window?.appearance = Theme.tokens.chromeAppearance
        chat.appearance = Theme.tokens.cardAppearance
        thread.appearance = Theme.tokens.cardAppearance
        let known = bots.bots.map(\.id) + bots.channels.map(\.id)
        if room.map(known.contains) != true {
            room = known.first
            openThread(nil)
        }
        rail.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func header(_ title: String, _ tip: String, _ action: Selector) {
            let label = NSTextField(labelWithAttributedString: Fonts.sectionString(title, color: Theme.ramp(.chrome).secondary))
            let add = GhostButton(symbol: "plus", size: 11, frame: NSRect(x: 0, y: 0, width: 22, height: 22), target: self, action: action)
            add.toolTip = tip
            add.setAccessibilityLabel(tip)
            let gap = NSView()
            let row = NSStackView(views: [label, gap, add])
            row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 2)
            rail.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rail.widthAnchor).isActive = true
        }
        func item(_ id: UUID, _ picture: NSImage?, _ name: String) {
            let busy = bots.store.state.seats.contains { $0.place.room == id && $0.running != nil }
            let row = BotRailRow(room: id, picture: picture, name: name, unread: bots.unread(id), busy: busy)
            row.selected = id == room
            row.onClick = { [weak self] in self?.open(BotPlace(room: id)) }
            rail.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rail.widthAnchor).isActive = true
        }
        header("Bots", "New bot", #selector(newBot(_:)))
        for b in bots.bots { item(b.id, BotPictures.image(b, bots.store, size: 22), b.name) }
        if let last = rail.arrangedSubviews.last { rail.setCustomSpacing(14, after: last) }
        header("Channels", "New channel", #selector(newChannel(_:)))
        for c in bots.channels { item(c.id, nil, c.name) }

        chat.isHidden = room == nil
        empty.isHidden = room != nil
        (empty.views.first as? NSTextField)?.textColor = Theme.ramp(.chrome).secondary
        guard let room else { return }
        if let bot = bots.bot(room) {
            chat.title.stringValue = bot.name
            chat.setPicture(BotPictures.image(bot, bots.store, size: BotChatView.pictureSize))
            chat.subtitle.stringValue = "\(bot.agent.displayName) · \(BotEditor.accessNames[bots.access(bot)]!)"
            chat.composer.placeholder = "Message \(bot.name)"
        } else if let channel = bots.channel(room) {
            chat.title.stringValue = "# \(channel.name)"
            chat.setPicture(nil)
            chat.subtitle.stringValue = bots.members(channel).map { $0.id == channel.lead ? "\($0.name) (lead)" : $0.name }.joined(separator: ", ")
            chat.composer.placeholder = "Message #\(channel.name)"
        }
        chat.show(BotPlace(room: room))
        if thread.place != nil { thread.refresh() }
        if window?.isKeyWindow == true, bots.unread(room) > 0 { bots.markSeen(BotPlace(room: room)) }
    }

    func open(_ place: BotPlace) {
        if place.room != room { openThread(nil) }
        room = place.room
        refresh()
        openThread(place.thread)
        if window?.isKeyWindow == true { bots.markSeen(place) }
        window?.makeFirstResponder(place.thread == nil ? chat.composer : thread.composer)
    }

    private func openThread(_ message: UUID?) {
        let place = message.flatMap { m in room.map { BotPlace(room: $0, thread: m) } }
        thread.isHidden = place == nil
        threadWidth.constant = place == nil ? 0 : Self.threadPaneWidth
        thread.subtitle.stringValue = room.flatMap(bots.channel).map { "# \($0.name)" } ?? ""
        thread.composer.placeholder = "Reply"
        thread.show(place)
        if place != nil { window?.makeFirstResponder(thread.composer) }
    }

    @objc func closeThread(_ sender: Any?) {
        openThread(nil)
        window?.makeFirstResponder(chat.composer)
    }

    @objc func openTerminal(_ sender: Any?) { terminal(of: chat.place) }
    @objc func openThreadTerminal(_ sender: Any?) { terminal(of: thread.place) }

    /// The session at work there, else the last one that talked.
    private func terminal(of place: BotPlace?) {
        guard let place else { return }
        let seats = bots.seats(place).filter { $0.session.map { bots.manager.workspace.sessions[$0] != nil } == true }
        let speaker = bots.messages(place).last { $0.bot != nil }?.bot
        guard let id = (seats.first { $0.running != nil } ?? seats.first { $0.bot == speaker } ?? seats.first)?.session else {
            return Presenter.tell("No terminal yet", "It starts with the first message.", on: window)
        }
        onTerminal(id)
    }

    // MARK: Editing

    @objc func newBot(_ sender: Any?) {
        guard !bots.agents.isEmpty else {
            return Presenter.tell("No agent installed", "Bots run on Claude Code, Codex, OpenCode or PI. Install one first.", on: window)
        }
        edit(BotEditor(bots, bot: nil), title: "New bot", exists: false)
    }

    @objc func newChannel(_ sender: Any?) {
        guard !bots.bots.isEmpty else { return newBot(sender) }
        edit(BotChannelEditor(bots, channel: nil), title: "New channel", exists: false)
    }

    @objc func editRoom(_ sender: Any?) {
        guard let room else { return }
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
            guard let self else { return }
            switch answer {
            case .alertFirstButtonReturn:
                let problem = (form as? BotEditor)?.save() ?? (form as? BotChannelEditor)?.save()
                if let problem {
                    // Again with what was typed, once this sheet is gone.
                    form.removeFromSuperview()
                    return DispatchQueue.main.async { self.edit(form, title: title, note: problem, exists: exists) }
                }
                if let id = (form as? BotEditor)?.bot.id ?? (form as? BotChannelEditor)?.channel.id { self.open(BotPlace(room: id)) }
            case .alertThirdButtonReturn:
                DispatchQueue.main.async { self.confirmDelete() }
            default: break
            }
        }
    }

    private func confirmDelete() {
        guard let room else { return }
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
