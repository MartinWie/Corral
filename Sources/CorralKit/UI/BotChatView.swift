import AppKit
import CorralCore
import Quartz

/// One message: avatar, name and time, the text, and the thread below it.
final class BotMessageRow: NSView {
    let message: BotMessage
    let replies: Int
    let picture: NSImage?
    let body = BotBody(wrappingLabelWithString: "")
    let name = NSTextField(labelWithString: "")
    private let time = NSTextField(labelWithString: "")
    /// "3 replies", or "Reply in thread" while the pointer is over the row; nil where threads don't open.
    private(set) var threadButton: NSButton?
    static let pictureSize: CGFloat = 30
    private var tracking: NSTrackingArea?
    var onThread: (() -> Void)?
    /// A click on the user's own picture; nil on others' messages.
    var onPicture: (() -> Void)? {
        didSet {
            avatar.toolTip = onPicture == nil ? nil : "Change your picture"
            if onPicture != nil, avatar.gestureRecognizers.isEmpty {
                avatar.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(pictureClicked)))
            }
        }
    }
    /// Set while the message still waits for its bots.
    var onDelete: (() -> Void)? {
        didSet {
            guard (onDelete == nil) != (oldValue == nil) else { return }
            setAccessibilityCustomActions(onDelete == nil ? nil : [NSAccessibilityCustomAction(name: "Delete", target: self, selector: #selector(deleteMessage))])
        }
    }
    private let avatar = NSImageView()
    let mark = NSImageView()
    private let bot: Bot?

    let tiles: [BotFileTile]
    /// What its files looked like when it was made: a new row shows one that arrived.
    var fileStates: [BotFileTile.State] { tiles.map(\.state) }
    private let text: String

    init(_ message: BotMessage, bot: Bot?, picture: NSImage?, replies: Int, threads: Bool, state: (AttachedFile) -> BotFileTile.State = { _ in .gone }) {
        let (files, text) = AttachedFile.split(message.text)
        self.text = text
        tiles = files.map { BotFileTile($0, state($0), alone: files.count == 1) }
        self.message = message
        self.replies = replies
        self.picture = picture
        self.bot = message.notice == true ? nil : bot
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let notice = message.notice == true
        avatar.image = picture
        avatar.setAccessibilityElement(false)
        name.stringValue = message.trigger?.name ?? message.from ?? message.author?.name ?? (message.bot == nil ? (notice ? "" : "You") : bot?.name ?? message.name ?? "Bot")
        name.font = Fonts.rowTitleStrong
        refreshTime()
        time.font = Fonts.rowTime
        body.isSelectable = true
        // Keeps the rendered attributes and makes links clickable.
        body.allowsEditingTextAttributes = true
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [avatar, name, mark, time, body] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        // Pictures two in a row, documents each on their own.
        let shelf = NSStackView()
        shelf.orientation = .vertical
        shelf.alignment = .leading
        shelf.spacing = 6
        shelf.translatesAutoresizingMaskIntoConstraints = false
        var line: NSStackView?
        for tile in tiles {
            if tile.file.kind == .document {
                line = nil
                shelf.addArrangedSubview(tile)
            } else if let l = line {
                l.addArrangedSubview(tile)
                line = nil
            } else {
                line = NSStackView(views: [tile])
                line!.spacing = 6
                shelf.addArrangedSubview(line!)
            }
        }
        addSubview(shelf)
        body.isHidden = text.isEmpty && !tiles.isEmpty
        NSLayoutConstraint.activate([
            shelf.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            shelf.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
            shelf.topAnchor.constraint(equalTo: body.isHidden ? name.bottomAnchor : body.bottomAnchor, constant: tiles.isEmpty ? 0 : 6),
        ])
        if tiles.isEmpty { shelf.heightAnchor.constraint(equalToConstant: 0).isActive = true }
        let below: NSLayoutYAxisAnchor
        if threads, !notice {
            let b = NSButton(title: "", target: self, action: #selector(openThread))
            b.isBordered = false
            b.font = Fonts.captionMedium
            b.translatesAutoresizingMaskIntoConstraints = false
            b.alphaValue = replies > 0 ? 1 : 0
            addSubview(b)
            threadButton = b
            NSLayoutConstraint.activate([
                b.leadingAnchor.constraint(equalTo: body.leadingAnchor),
                b.topAnchor.constraint(equalTo: shelf.bottomAnchor, constant: 2),
                b.heightAnchor.constraint(equalToConstant: 18),
            ])
            below = b.bottomAnchor
        } else {
            below = shelf.bottomAnchor
        }
        NSLayoutConstraint.activate([
            avatar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            avatar.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            avatar.widthAnchor.constraint(equalToConstant: BotMessageRow.pictureSize),
            avatar.heightAnchor.constraint(equalToConstant: BotMessageRow.pictureSize),
            // A one-line message still leaves its picture whole.
            bottomAnchor.constraint(greaterThanOrEqualTo: avatar.bottomAnchor, constant: notice ? -100 : 4),
            name.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 52),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            mark.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 5), mark.centerYAnchor.constraint(equalTo: name.centerYAnchor),
            mark.widthAnchor.constraint(equalToConstant: 12), mark.heightAnchor.constraint(equalToConstant: 12),
            time.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: name.stringValue.isEmpty ? 0 : self.bot == nil ? 6 : 23),
            time.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
            time.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            body.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            body.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 2),
            below.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    var markName: String? { bot?.kindName }

    /// "Today" is over at midnight.
    func refreshTime() {
        let now = Self.clock.string(from: message.date)
        if time.stringValue != now { time.stringValue = now }
    }

    func applyColors() {
        let r = Theme.ramp(.card)
        name.textColor = r.primary
        time.textColor = r.tertiary
        BotMark.show(bot, in: mark, size: 9, color: r.tertiary)
        body.attributedStringValue = message.notice == true
            ? NSAttributedString(string: message.text, attributes: [.font: Fonts.compact, .foregroundColor: r.secondary])
            : BotText.render(text, r)
        tiles.forEach { $0.applyColors() }
        if let data = message.trigger?.data, !data.isEmpty {
            let all = NSMutableAttributedString(attributedString: body.attributedStringValue)
            let lines = data.split(whereSeparator: \.isNewline).prefix(6).joined(separator: "\n")
            all.append(NSAttributedString(string: "\n" + (lines.count > 400 ? lines.prefix(400) + "…" : lines),
                                          attributes: [.font: Fonts.compact, .foregroundColor: r.secondary]))
            body.attributedStringValue = all
        }
        if message.trigger != nil || message.from != nil { avatar.contentTintColor = r.secondary }
        threadButton?.attributedTitle = NSAttributedString(
            string: replies == 0 ? "Reply in thread" : replies == 1 ? "1 reply" : "\(replies) replies",
            attributes: [.font: Fonts.captionMedium, .foregroundColor: replies == 0 ? r.secondary : Theme.tokens.accent])
    }

    @objc private func openThread() { onThread?() }

    /// The text and the files have menus of their own: while it can be deleted, a right click is the row's.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        guard onDelete != nil, hit != nil, let e = NSApp.currentEvent,
              e.type == .rightMouseDown || e.type == .leftMouseDown && e.modifierFlags.contains(.control) else { return hit }
        return self
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard onDelete != nil else { return super.menu(for: event) }
        let menu = tiles.first { $0.bounds.contains($0.convert(event.locationInWindow, from: nil)) }?.menu(for: event) ?? NSMenu()
        if menu.items.isEmpty, !text.isEmpty { menu.addItem(withTitle: "Copy", action: #selector(copyText), keyEquivalent: "").target = self }
        menu.addItem(withTitle: "Delete", action: #selector(deleteMessage), keyEquivalent: "").target = self
        return menu
    }

    @objc private func copyText() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func deleteMessage() -> Bool {
        onDelete?()
        return true
    }
    @objc func pictureClicked() { onPicture?() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        tracking = trackHover(tracking)
    }

    override func mouseEntered(with event: NSEvent) { threadButton?.alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { if replies == 0 { threadButton?.alphaValue = 0 } }
}

/// The message field: Return sends, Shift-Return (or Option-Return) starts a line.
final class BotComposer: NSTextView {
    var onSend: (() -> Void)?
    /// Files and pictures pasted or dropped; false: it was text.
    var onFiles: ((NSPasteboard) -> Bool)?
    var placeholder = "" { didSet { needsDisplay = true } }

    override func doCommand(by selector: Selector) {
        // Return while an input method composes confirms its text and never gets here.
        if selector == #selector(insertNewline(_:)) {
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { insertNewlineIgnoringFieldEditor(nil) } else { onSend?() }
            return
        }
        super.doCommand(by: selector)
    }

    /// Lets Paste and drops take more than text.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [.fileURL] + super.readablePasteboardTypes + [.pdf, .png, .tiff] }

    override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        onFiles?(board) == true || super.readSelection(from: board, type: type)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        (placeholder as NSString).draw(at: NSPoint(x: textContainerInset.width + 5, y: textContainerInset.height), withAttributes: [
            .font: BotText.font, .foregroundColor: Theme.ramp(.card).tertiary,
        ])
    }
}

/// The message field's outline.
private final class BotFieldBox: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let r = Theme.ramp(.card)
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = r.hairlineStrong.cgColor
        layer?.backgroundColor = r.sunken.cgColor
    }
}

/// Stacks from the top.
private final class TopStack: NSStackView { override var isFlipped: Bool { true } }

/// One place's conversation: messages, what the bots there are doing, the message field. The room and the
/// thread beside it are two of these; the thread has a bar with its title.
final class BotChatView: NSView, NSTextViewDelegate {
    let bots: BotManager
    private(set) var place: BotPlace?
    let title = NSTextField(labelWithString: "")
    let close = GhostButton(symbol: "xmark", size: 11)
    let scroll = NSScrollView()
    private let list = TopStack()
    /// What each bot at work is doing, with Stop, Allow and Deny.
    let activity = NSStackView()
    /// The channel's bots; a click puts the mention into the message.
    let mentions = NSStackView()
    let composer = BotComposer(frame: NSRect(x: 0, y: 0, width: 300, height: 34))
    private let field = NSScrollView()
    private let fieldBox = BotFieldBox()
    private let send = GhostButton(symbol: "paperplane.fill", size: 14, frame: NSRect(x: 0, y: 0, width: 28, height: 28))
    let attach = GhostButton(symbol: "paperclip", size: 14, frame: NSRect(x: 0, y: 0, width: 28, height: 28))
    /// What goes with the message.
    let outgoing: BotOutgoing
    /// Sent while a file was still being copied: goes once it is.
    private var sendsSoon = false
    private var fieldHeight: NSLayoutConstraint!
    private(set) var rows: [BotMessageRow] = []
    private var drafts: [BotPlace: (text: String, files: [BotOutgoing.Item])] = [:]
    private var activityKey: [String] = []
    /// Newest messages shown; the rest stay in the room's file.
    static let shown = 200
    /// Rows made at once: a full chat took most of a second to open. Older ones follow on the way up.
    static let step = 30
    /// Fewer at a time while scrolling, two screens ahead: 30 stopped it for 0.14 s.
    static let more = 8
    private var limit = BotChatView.step
    /// Older rows are due (`fill`), once for all scrolling until then.
    private var filling = false
    private static let triggerIcon = NSImage(systemSymbolName: "clock.badge", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
    var onThread: ((UUID) -> Void)?
    var onTerminal: ((UUID) -> Void)?
    var onMe: (() -> Void)?
    let look = BotFileLook()
    /// At the end by the user's last scrolling: kept there, whatever grows or shrinks around it.
    private(set) var follows = true
    /// The message field's own: the window's would bring back what was sent, or another chat's draft.
    private let undo = UndoManager()

    init(_ bots: BotManager, bar: String? = nil) {
        self.bots = bots
        outgoing = BotOutgoing(bots.unsent)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        fieldBox.wantsLayer = true
        title.font = Fonts.rowTitleStrong
        title.stringValue = bar ?? ""
        close.surface = .card
        close.toolTip = "Close thread"
        close.setAccessibilityLabel("Close thread")
        for v in [title, close] as [NSView] { v.isHidden = bar == nil }
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        list.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        list.translatesAutoresizingMaskIntoConstraints = false
        for s in [scroll, field] {
            s.drawsBackground = false
            s.hasVerticalScroller = true
            s.autohidesScrollers = true
            s.scrollerStyle = .overlay
            s.automaticallyAdjustsContentInsets = false
        }
        scroll.documentView = list
        activity.orientation = .vertical
        activity.alignment = .leading
        activity.spacing = 6
        mentions.spacing = 6
        mentions.setClippingResistancePriority(.defaultLow, for: .horizontal)
        composer.isRichText = false
        composer.font = BotText.font
        composer.drawsBackground = false
        composer.allowsUndo = true
        composer.isAutomaticQuoteSubstitutionEnabled = false
        composer.isAutomaticDashSubstitutionEnabled = false
        composer.textContainerInset = NSSize(width: 4, height: 8)
        composer.isVerticallyResizable = true
        composer.autoresizingMask = [.width]
        composer.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        composer.textContainer?.widthTracksTextView = true
        composer.delegate = self
        composer.setAccessibilityLabel("Message")
        composer.onSend = { [weak self] in self?.sendMessage() }
        field.documentView = composer
        send.surface = .card
        send.target = self
        send.action = #selector(sendMessage)
        send.toolTip = "Send"
        send.setAccessibilityLabel("Send")
        attach.surface = .card
        attach.target = self
        attach.action = #selector(attachClicked)
        attach.toolTip = "Attach files. You can also paste them or drop them on the field."
        attach.setAccessibilityLabel("Attach files")
        composer.onFiles = { [weak self] in self?.outgoing.add($0) ?? false }
        outgoing.onChange = { [weak self] in
            guard let self, self.sendsSoon, self.outgoing.isReady else { return }
            self.sendMessage()
        }
        outgoing.onProblem = { [weak self] in
            guard let self else { return }
            self.sendsSoon = false
            Presenter.tell("This file wasn't added", $0, on: self.window)
        }
        for v in [title, close, scroll, activity, mentions, outgoing, fieldBox, field, attach, send] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        fieldHeight = field.heightAnchor.constraint(equalToConstant: 34)
        NSLayoutConstraint.activate([
            title.centerYAnchor.constraint(equalTo: topAnchor, constant: 20),
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            close.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            close.centerYAnchor.constraint(equalTo: title.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: bar == nil ? 0 : 38),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -1),
            list.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            list.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            list.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            activity.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 4),
            activity.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            activity.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            mentions.topAnchor.constraint(equalTo: activity.bottomAnchor, constant: 6),
            mentions.leadingAnchor.constraint(equalTo: activity.leadingAnchor),
            mentions.trailingAnchor.constraint(lessThanOrEqualTo: activity.trailingAnchor),
            outgoing.topAnchor.constraint(equalTo: mentions.bottomAnchor, constant: 6),
            outgoing.leadingAnchor.constraint(equalTo: field.leadingAnchor), outgoing.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            attach.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            attach.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -3),
            field.topAnchor.constraint(equalTo: outgoing.bottomAnchor),
            field.leadingAnchor.constraint(equalTo: attach.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: send.leadingAnchor, constant: -6),
            field.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            fieldHeight,
            fieldBox.topAnchor.constraint(equalTo: field.topAnchor), fieldBox.bottomAnchor.constraint(equalTo: field.bottomAnchor),
            fieldBox.leadingAnchor.constraint(equalTo: field.leadingAnchor), fieldBox.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            send.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            send.bottomAnchor.constraint(equalTo: field.bottomAnchor, constant: -3),
        ])
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(userScrolled), name: NSScrollView.didLiveScrollNotification, object: scroll)
        for v in [list, scroll.contentView] as [NSView] {
            v.postsFrameChangedNotifications = true
            nc.addObserver(self, selector: #selector(sizeChanged), name: NSView.frameDidChangeNotification, object: v)
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        nc.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        registerForDraggedTypes([.fileURL])
        applyColors()
    }

    required init?(coder: NSCoder) { fatalError() }

    // Files may be dropped anywhere on the chat.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { place == nil ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { outgoing.add(sender.draggingPasteboard) }

    func applyColors() {
        let r = Theme.ramp(.card)
        title.textColor = r.primary
        composer.textColor = r.primary
        composer.insertionPointColor = r.primary
        fieldBox.needsDisplay = true
        outgoing.refresh()
        rows.forEach { $0.applyColors() }
        activityKey = []
    }

    func show(_ place: BotPlace?) {
        guard place != self.place else { return refresh() }
        if let old = self.place { drafts[old] = composer.string.isEmpty && outgoing.items.isEmpty ? nil : (composer.string, outgoing.items) }
        sendsSoon = false
        self.place = place
        rows.forEach { $0.removeFromSuperview() }
        rows = []
        // Its buttons act on the chat they were made for.
        activityKey = []
        follows = true
        limit = Self.step
        composer.string = place.flatMap { drafts[$0]?.text } ?? ""
        outgoing.show(place.flatMap { drafts[$0]?.files } ?? [])
        undo.removeAllActions()
        resize()
        refresh()
        scrollToEnd()
    }

    func refresh() {
        guard let place else { return }
        let threads = place.thread == nil && bots.channel(place.room) != nil
        var replies: [UUID: Int] = [:]
        let all = bots.shownMessages(place).suffix(Self.shown)
        // What is read further up doesn't leave for what comes in, up to `shown`.
        if !follows, let first = rows.first?.message.id, let i = all.firstIndex(where: { $0.id == first }) { limit = max(limit, all.endIndex - i) }
        let messages = Array(all.suffix(limit))
        if threads { for m in messages { replies[m.id] = 0 } }
        if threads { for m in bots.store.messages(place.room) { if let t = m.thread, replies[t] != nil { replies[t]! += 1 } } }
        // Rows are kept while their message and reply count stay the same.
        var known: [UUID: BotMessageRow] = [:]
        rows.forEach { known[$0.message.id] = $0 }
        let next = messages.map { m -> BotMessageRow in
            // Cached images: the same one until the bot's picture changes.
            let picture = m.notice == true ? nil : m.trigger != nil || m.from != nil ? Self.triggerIcon : m.author != nil ? BotPictures.image(nil, bots.store, size: BotMessageRow.pictureSize) : m.bot == nil ? BotPictures.me(bots.store, size: BotMessageRow.pictureSize)
                : BotPictures.image(bots.bot(m.bot), bots.store, size: BotMessageRow.pictureSize)
            if let row = known[m.id], row.replies == replies[m.id] ?? 0, row.picture === picture, row.markName == (m.notice == true ? nil : bots.bot(m.bot)?.kindName),
               m.bot == nil || m.trigger != nil || row.name.stringValue == bots.bot(m.bot)?.name ?? m.name ?? "Bot",
               row.tiles.isEmpty || row.fileStates == row.tiles.map({ self.state($0.file) }) {
                row.refreshTime()
                return row
            }
            let row = BotMessageRow(m, bot: bots.bot(m.bot), picture: picture, replies: replies[m.id] ?? 0, threads: threads, state: state)
            for tile in row.tiles {
                tile.onOpen = { [weak self, weak row] in
                    guard let self, let path = $0.path else { return }
                    self.window?.makeFirstResponder(self.composer)
                    self.look.open(row?.tiles.compactMap(\.path) ?? [path], at: path)
                }
            }
            row.onThread = { [weak self] in self?.onThread?(m.id) }
            if m.bot == nil, m.notice != true, m.trigger == nil, m.from == nil, m.author == nil { row.onPicture = { [weak self] in self?.onMe?() } }
            return row
        }
        if next.count != rows.count || !zip(next, rows).allSatisfy({ $0 === $1 }) {
            let read = follows ? nil : beingRead()
            let keep = Set(next.map(ObjectIdentifier.init))
            for row in rows where !keep.contains(ObjectIdentifier(row)) { row.removeFromSuperview() }
            for (i, row) in next.enumerated() where list.arrangedSubviews.count <= i || list.arrangedSubviews[i] !== row {
                list.insertArrangedSubview(row, at: i)
                row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
            rows = next
            if let read { hold(read) }
        }
        let waiting = bots.deletable(place)
        for row in rows {
            let id = row.message.id
            row.onDelete = waiting.contains(id) ? { [weak self] in self?.delete(id, in: place) } : nil
        }
        refreshActivity(place)
        refreshMentions(place)
        if follows { scrollToEnd() }
        // Rows that don't fill the view leave nothing to scroll.
        moved()
    }

    private func delete(_ id: UUID, in place: BotPlace) {
        if let why = bots.delete(id, in: place) { Presenter.tell("This message wasn’t deleted", why, on: window) }
    }

    private func state(_ file: AttachedFile) -> BotFileTile.State {
        bots.attachments.find(file).map { .here($0.path) } ?? (bots.inbox.isComing(file) ? .coming : .gone)
    }

    // Quick Look asks the responders of the front window whose files it shows.
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { !look.paths.isEmpty }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { look.take(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }

    private func refreshActivity(_ place: BotPlace) {
        let busy = bots.seats(place).compactMap { s in bots.work(s).map { (s, $0) } }
        let key = busy.map { "\($0.0.bot)\($0.1)" }
        guard key != activityKey || key.isEmpty != activity.arrangedSubviews.isEmpty else { return }
        activityKey = key
        activity.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for (seat, work) in busy {
            let name = bots.bot(seat.bot)?.name ?? "Bot"
            let label = NSTextField(labelWithString: "")
            label.font = Fonts.compact
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.textColor = Theme.ramp(.card).secondary
            let row = NSStackView(views: [label])
            row.spacing = 8
            func button(_ title: String, _ kind: QuietButton.Kind = .plain, _ run: @escaping () -> Void) {
                row.addArrangedSubview(BotActionButton(title, kind, run))
            }
            switch work {
            case .queued: label.stringValue = "\(name) is up next"
            case .offline(let server): label.stringValue = "\(name) waits for \(server), which isn’t connected"
            case .starting: label.stringValue = "\(name) is starting…"
            case .working: label.stringValue = "\(name) is working…"
            case .background: label.stringValue = "\(name) waits for a job that is still running"
            case .asking(let what):
                label.stringValue = "\(name) needs an answer" + (what.isEmpty ? "" : ": \(what)")
                spell(label, row)
                button("Open Terminal") { [weak self] in self?.openTerminal(seat) }
            case .waiting(let prompt) where prompt.answers != nil:
                let answers = prompt.answers ?? []
                label.stringValue = "\(name) asks: \(prompt.text)" + (answers.isEmpty ? "\nSkip it, then write your answer." : "")
                spell(label, row)
                for (i, title) in answers.enumerated() {
                    let line = NSStackView(views: [BotActionButton(title.count > 90 ? title.prefix(90) + "…" : title, .plain) { [weak self] in _ = self?.bots.answer(seat, prompt, .pick(i)) }])
                    activity.addArrangedSubview(line)
                }
                button("Skip") { [weak self] in _ = self?.bots.answer(seat, prompt, .deny) }
            case .waiting(let prompt):
                label.stringValue = "\(name) needs permission" + (prompt.text.isEmpty ? "" : ": \(prompt.text)")
                spell(label, row)
                let answer = { [weak self] (allow: Bool) in
                    guard let self else { return }
                    // Another prompt by now, or none Corral can answer: the terminal shows it.
                    if !self.bots.answer(seat, prompt, allow: allow) { self.openTerminal(seat) }
                }
                if prompt.canAllow { button("Allow", .prominent) { answer(true) } }
                button("Deny") { answer(false) }
                if seat.session != nil { button("Open Terminal", prompt.canAllow ? .plain : .prominent) { [weak self] in self?.openTerminal(seat) } }
                // No terminal to read the rest in.
                else if !prompt.canAllow { label.stringValue += "\nThis can’t be shown in full, so it can only be denied here." }
            }
            activity.addArrangedSubview(row)
        }
        // A job isn't stopped from here: its bot has answered.
        if busy.contains(where: { $0.1 != .background }), let last = activity.arrangedSubviews.last as? NSStackView {
            last.addArrangedSubview(BotActionButton("Stop", .destructive) { [weak self] in self?.bots.stop(place) })
        }
    }

    /// All of it on lines of its own: the user decides on what it says.
    private func spell(_ label: NSTextField, _ row: NSStackView) {
        label.maximumNumberOfLines = 0
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        label.isSelectable = true
        row.removeArrangedSubview(label)
        label.removeFromSuperview()
        // A long one scrolls: the messages, the buttons and the field keep their room.
        let box = NSScrollView()
        box.drawsBackground = false
        box.hasVerticalScroller = true
        box.autohidesScrollers = true
        box.scrollerStyle = .overlay
        label.translatesAutoresizingMaskIntoConstraints = false
        box.documentView = label
        activity.addArrangedSubview(box)
        let whole = box.heightAnchor.constraint(equalTo: label.heightAnchor)
        whole.priority = .defaultHigh
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalTo: activity.widthAnchor), whole,
            box.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, multiplier: 0.35),
            label.topAnchor.constraint(equalTo: box.contentView.topAnchor), label.leadingAnchor.constraint(equalTo: box.contentView.leadingAnchor),
            label.widthAnchor.constraint(equalTo: box.contentView.widthAnchor),
        ])
        label.textColor = Theme.tokens.isCardDark == Theme.tokens.isChromeDark ? Theme.tokens.status.needsInput.text : Theme.ramp(.card).primary
    }

    private func openTerminal(_ seat: BotSeat) { if let id = seat.session { onTerminal?(id) } }

    private func refreshMentions(_ place: BotPlace) {
        let names = bots.channel(place.room).map { bots.members($0).map(\.name) } ?? []
        guard names != mentions.arrangedSubviews.compactMap({ ($0 as? BotActionButton).map { String($0.title.dropFirst()) } }) else { return }
        mentions.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for name in names {
            mentions.addArrangedSubview(BotActionButton("@\(name)", .plain) { [weak self] in
                guard let self else { return }
                let before = self.composer.string
                self.composer.insertText((before.isEmpty || before.hasSuffix(" ") || before.hasSuffix("\n") ? "" : " ") + "@\(name) ",
                                         replacementRange: self.composer.selectedRange())
                self.window?.makeFirstResponder(self.composer)
            })
        }
    }

    // MARK: Message field

    @objc func sendMessage() {
        sendsSoon = false
        guard let place, !outgoing.items.isEmpty || !composer.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard outgoing.isReady else { return sendsSoon = true }
        let files = outgoing.items.compactMap { bots.attachments.take($0.file, from: bots.unsent) ?? bots.attachments.find($0.file) }
        guard files.count == outgoing.items.count else { return Presenter.tell("This message wasn't sent", "A file couldn't be read any more. Remove it and add it again.", on: window) }
        let text = AttachedFile.message(files.map { $0.mention(agent: nil) }, composer.string)
        composer.string = ""
        outgoing.clear()
        undo.removeAllActions()
        composer.didChangeText()
        bots.post(text, in: place)
        scrollToEnd()
    }

    @objc private func attachClicked() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        Presenter.openPanel(panel, window) { [weak self] in
            guard let self, let url = $0 else { return }
            self.outgoing.add(panel.urls.isEmpty ? [url] : panel.urls)
            self.window?.makeFirstResponder(self.composer)
        }
    }

    func undoManager(for view: NSTextView) -> UndoManager? { undo }

    func textDidChange(_ notification: Notification) {
        resize()
        if let place { bots.opened(place) }
    }

    private func resize() {
        guard let container = composer.textContainer, let layout = composer.layoutManager else { return }
        layout.ensureLayout(for: container)
        fieldHeight.constant = min(160, max(34, ceil(layout.usedRect(for: container).height) + 16))
    }

    // MARK: Scrolling

    private var isAtEnd: Bool {
        list.frame.height - scroll.contentView.bounds.maxY < 40
    }

    func scrollToEnd() {
        follows = true
        layoutSubtreeIfNeeded()
        toEnd()
    }

    private func toEnd() { scroll(to: list.frame.height - scroll.contentView.bounds.height) }

    private func scroll(to y: CGFloat) {
        let y = max(0, y)
        guard abs(scroll.contentView.bounds.minY - y) > 0.5 else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    @objc private func userScrolled() { follows = isAtEnd }
    @objc private func sizeChanged() {
        if follows { toEnd() }
        moved()
    }

    /// Less than a page is left above: the next older ones, before the top is reached.
    @objc private func moved() {
        guard needsOlder, !filling else { return }
        filling = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.filling = false
            self.fill()
        }
    }

    private var needsOlder: Bool {
        rows.count >= limit && limit < Self.shown && scroll.contentView.bounds.minY < 2 * scroll.contentView.bounds.height
    }

    func fill() {
        guard needsOlder else { return }
        // Scrolled without a hand on it (keys, VoiceOver): what is read stays then too.
        follows = follows && isAtEnd
        limit = min(limit + Self.more, Self.shown)
        refresh()
    }

    /// The messages in view, and where: the first one that stays holds the others.
    private func beingRead() -> [(id: UUID, y: CGFloat)] {
        let top = scroll.contentView.bounds.minY
        return rows.drop { $0.frame.maxY <= top }.prefix(30).map { ($0.message.id, $0.frame.minY - top) }
    }

    private func hold(_ read: [(id: UUID, y: CGFloat)]) {
        layoutSubtreeIfNeeded()
        for (id, y) in read { if let row = rows.first(where: { $0.message.id == id }) { return scroll(to: row.frame.minY - y) } }
    }
}

/// A `QuietButton` that runs a closure.
final class BotActionButton: NSView {
    let button: QuietButton
    var title: String { button.title }
    private let run: () -> Void

    init(_ title: String, _ kind: QuietButton.Kind, _ run: @escaping () -> Void) {
        button = QuietButton(title: title, kind: kind)
        self.run = run
        super.init(frame: .zero)
        button.target = self
        button.action = #selector(press)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            button.topAnchor.constraint(equalTo: topAnchor), button.bottomAnchor.constraint(equalTo: bottomAnchor),
            button.leadingAnchor.constraint(equalTo: leadingAnchor), button.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func press() { run() }
}
