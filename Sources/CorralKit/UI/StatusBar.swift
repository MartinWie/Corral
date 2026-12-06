import AppKit
import CorralCore

/// The coral in the menu bar: shows Corral runs (also with its window closed), breathes while an agent
/// works, and carries an orange mark and count when sessions need the user. Its menu lists those sessions
/// with Allow/Deny, the working and recently done ones, and both ways to quit.
final class StatusBar: NSObject, NSMenuDelegate {
    enum Look: Equatable { case idle, working, needs(Int) }

    private let manager: SessionManager
    private var item: NSStatusItem?
    private var look: Look = .idle
    private var timer: Timer?
    private var phase = 0
    /// Frames per breath while working (one every `frameStep`).
    static let frames = 8
    static let frameStep: TimeInterval = 0.15
    static let doneShown = 5

    /// False in tests: the look and menu are worked out, nothing goes into the real menu bar.
    private let places: Bool

    init(manager: SessionManager, places: Bool = true) {
        self.manager = manager
        self.places = places
        super.init()
        manager.observe { [weak self] change in
            switch change {
            case .status, .structure, .settings: self?.update()
            default: break
            }
        }
        update()
    }

    var isShown: Bool { item != nil }
    var currentLook: Look { look }

    private(set) var enabled = false

    func update() {
        enabled = manager.workspace.settings.menuBarIcon && !manager.terminating
        guard enabled else { return remove() }
        if item == nil, places {
            let it = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            it.button?.setAccessibilityLabel("Corral")
            let menu = NSMenu()
            menu.delegate = self
            it.menu = menu
            item = it
        }
        let needs = manager.live.values.filter { $0.status.activity == .needsInput }.count
        let working = manager.live.values.contains { $0.status.activity == .working }
        let next: Look = needs > 0 ? .needs(needs) : working ? .working : .idle
        if next != look || (places && item?.button?.image == nil) {
            look = next
            draw()
        }
        animate(places && working && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private func remove() {
        animate(false)
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    private func animate(_ on: Bool) {
        if !on {
            timer?.invalidate()
            timer = nil
            if phase != 0 { phase = 0; draw() }
            return
        }
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.frameStep, repeats: true) { [weak self] _ in
            guard let self, !Motion.displaysAsleep else { return }
            self.phase = (self.phase + 1) % Self.frames
            self.draw()
        }
    }

    private func draw() {
        guard let button = item?.button else { return }
        // Tips at full strength down to 35% and back over one breath.
        let t = Double(phase) / Double(Self.frames)
        let tips = timer == nil ? 1 : 0.675 + 0.325 * cos(t * 2 * .pi)
        let needs: Int
        if case .needs(let n) = look { needs = n } else { needs = 0 }
        button.image = Self.coral(tips: tips, badge: needs > 0)
        if needs > 0 {
            button.attributedTitle = NSAttributedString(string: "\(needs)", attributes: [
                .foregroundColor: NSColor.systemOrange, .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)])
            button.imagePosition = .imageLeading
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
        button.toolTip = Self.toolTip(look)
    }

    static func toolTip(_ look: Look) -> String {
        switch look {
        case .idle: return "Corral"
        case .working: return "Corral: agents working"
        case .needs(let n): return "Corral: \(n) session\(n == 1 ? " needs" : "s need") you"
        }
    }

    /// The coral (18 pt, drawn in the menu bar's text color); `tips` is the branch tips' opacity.
    static func coral(tips: Double, badge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.labelColor.setStroke()
            let p = NSBezierPath()
            p.lineWidth = 1.5
            p.lineCapStyle = .round
            p.lineJoinStyle = .round
            for side in [1.0, -1.0] {
                let x = { (v: Double) in 9 + side * (v - 9) }
                p.move(to: NSPoint(x: 9, y: 12.6))
                p.curve(to: NSPoint(x: x(5), y: 8.4), controlPoint1: NSPoint(x: x(7), y: 11.6), controlPoint2: NSPoint(x: x(5.4), y: 10.4))
                p.curve(to: NSPoint(x: x(4.1), y: 4.4), controlPoint1: NSPoint(x: x(4.7), y: 7), controlPoint2: NSPoint(x: x(4.5), y: 5.8))
                p.move(to: NSPoint(x: x(5.1), y: 8.8))
                p.curve(to: NSPoint(x: x(2.3), y: 6.2), controlPoint1: NSPoint(x: x(3.8), y: 8.4), controlPoint2: NSPoint(x: x(2.9), y: 7.6))
                p.move(to: NSPoint(x: x(5), y: 8.4))
                p.curve(to: NSPoint(x: x(6.6), y: 4.9), controlPoint1: NSPoint(x: x(5.8), y: 7.3), controlPoint2: NSPoint(x: x(6.5), y: 6.3))
            }
            p.move(to: NSPoint(x: 9, y: 16.6))
            p.line(to: NSPoint(x: 9, y: 2.9))
            p.stroke()
            NSColor.labelColor.withAlphaComponent(tips).setFill()
            for (x, y) in [(4.1, 4.0), (9.0, 2.6), (13.9, 4.0)] {
                NSBezierPath(ovalIn: NSRect(x: x - 1, y: y - 1, width: 2, height: 2)).fill()
            }
            if badge {
                NSGraphicsContext.current?.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: 15 - 4.1, y: 14.4 - 4.1, width: 8.2, height: 8.2)).fill()
                NSGraphicsContext.current?.compositingOperation = .sourceOver
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: NSRect(x: 15 - 3.2, y: 14.4 - 3.2, width: 6.4, height: 6.4)).fill()
            }
            return true
        }
        image.accessibilityDescription = "Corral"
        return image
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.minimumWidth = Self.menuWidth
        menu.removeAllItems()
        for item in items() { menu.addItem(item) }
    }

    static let menuWidth: CGFloat = 300

    /// The menu's items, built when it opens.
    func items() -> [NSMenuItem] {
        let m = manager
        var out: [NSMenuItem] = []
        let open = m.live.count
        let server = m.usesServer
        let head = NSMenuItem(title: "Corral", action: nil, keyEquivalent: "")
        let detail = server ? "Background server running · \(open) session\(open == 1 ? "" : "s")"
            : "\(open) session\(open == 1 ? "" : "s") · they end when Corral quits"
        head.view = StatusMenuHeaderView(detail: detail, running: server)
        head.isEnabled = false
        out.append(head)

        let sessions = m.workspace.openSessionsInOrder.compactMap { id in m.live[id].map { (id, $0.status) } }
        let needs = sessions.filter { $0.1.activity == .needsInput }
        let working = sessions.filter { $0.1.activity == .working }
        let done = sessions.filter { $0.1.activity == .done && $0.1.unread }.prefix(Self.doneShown)
        func section(_ title: String, _ rows: [(UUID, LiveStatus)], prompt: Bool) {
            guard !rows.isEmpty else { return }
            out.append(.separator())
            out.append(.sectionHeader(title: title.uppercased()))
            for (id, status) in rows {
                let title = m.workspace.sessions[id].map { m.title(of: $0, status) } ?? "Session"
                let row = NSMenuItem(title: title, action: #selector(openSession(_:)), keyEquivalent: "")
                row.target = self
                row.representedObject = id
                row.image = Self.dot(status.activity)
                if prompt, let token = SessionManager.promptToken(status) {
                    row.view = StatusMenuPromptView(title: title, dot: Self.dot(status.activity)) { [weak self] allow in
                        self?.answer(allow, session: id, prompt: token)
                    }
                } else {
                    row.attributedTitle = Self.rowTitle(title, detail: subtitle(id, status, done: status.activity == .done))
                }
                out.append(row)
            }
        }
        section("Needs You", needs, prompt: true)
        section("Working", working, prompt: false)
        section("Done", Array(done), prompt: false)

        out.append(.separator())
        out.append(action("Open Corral", #selector(openCorral(_:)), ""))
        let new = action("New Session…", #selector(newSession(_:)), "")
        // The main menu's shortcut for it, as set in Settings › Shortcuts.
        if let main = NSApp.mainMenu?.items.lazy.compactMap({ $0.submenu?.items.first { $0.action == #selector(MainWindowController.newSessionPicker(_:)) } }).first {
            new.keyEquivalent = main.keyEquivalent
            new.keyEquivalentModifierMask = main.keyEquivalentModifierMask
        }
        out.append(new)
        out.append(action("Settings…", #selector(openSettings(_:)), ","))
        out.append(.separator())
        if server, !m.serverSessionsLive.isEmpty {
            out.append(action("Quit Corral, Keep Sessions Running", #selector(quit(_:)), "q"))
            out.append(action("Quit and End Background Sessions…", #selector(quitEnding(_:)), "q", [.command, .option]))
        } else {
            out.append(action("Quit Corral", #selector(quit(_:)), "q"))
        }
        return out
    }

    private func action(_ title: String, _ selector: Selector, _ key: String, _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.keyEquivalentModifierMask = mods
        item.target = self
        return item
    }

    /// One line: the title, and where and how long right-aligned in the secondary color.
    static func rowTitle(_ title: String, detail: String) -> NSAttributedString {
        let font = NSFont.menuFont(ofSize: 0)
        let short = title.count > 30 ? title.prefix(29) + "…" : title
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: menuWidth - 52)]
        let s = NSMutableAttributedString(string: short + "\t", attributes: [.font: font, .paragraphStyle: style])
        s.append(NSAttributedString(string: detail, attributes: [
            .font: NSFont.menuFont(ofSize: NSFont.systemFontSize - 1.5), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style,
        ]))
        return s
    }

    private func subtitle(_ id: UUID, _ status: LiveStatus, done: Bool) -> String {
        let place = manager.workspace.sessions[id]?.host.map { manager.serverName($0) } ?? "this Mac"
        let minutes = Int(Date().timeIntervalSince(status.since) / 60)
        if done { return minutes < 1 ? "just now" : "\(minutes) min ago" }
        return minutes < 1 ? place : "\(place) · \(minutes) min"
    }

    static func dot(_ activity: Activity) -> NSImage {
        let color: NSColor = activity == .needsInput ? .systemOrange : activity == .working ? .controlAccentColor : .systemGreen
        let image = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { r in
            color.setFill()
            NSBezierPath(ovalIn: r).fill()
            return true
        }
        return image
    }

    /// Set by the app: what the menu's own entries do.
    var onOpen: () -> Void = {}
    var onReveal: (UUID) -> Void = { _ in }
    var onNewSession: () -> Void = {}
    var onSettings: () -> Void = {}
    var onQuit: (_ ending: Bool) -> Void = { _ in }

    @objc func openSession(_ sender: NSMenuItem) { if let id = sender.representedObject as? UUID { onReveal(id) } }
    @objc func openCorral(_ sender: Any?) { onOpen() }
    @objc func newSession(_ sender: Any?) { onNewSession() }
    @objc func openSettings(_ sender: Any?) { onSettings() }
    @objc func quit(_ sender: Any?) { onQuit(false) }
    @objc func quitEnding(_ sender: Any?) { onQuit(true) }

    func answer(_ allow: Bool, session id: UUID, prompt: String) {
        // A prompt that is gone by now: bring its session forward instead.
        if !manager.answerPrompt(allow ? .allow : .deny, session: id, prompt: prompt) { onReveal(id) }
    }
}

/// The menu's first line: whether the background server runs, and how many sessions there are.
final class StatusMenuHeaderView: NSView {
    let detail: NSTextField

    init(detail text: String, running: Bool) {
        detail = NSTextField(labelWithString: text)
        super.init(frame: NSRect(x: 0, y: 0, width: StatusBar.menuWidth, height: 28))
        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3.5
        dot.layer?.backgroundColor = (running ? NSColor.systemGreen : NSColor.tertiaryLabelColor).cgColor
        if running {
            dot.layer?.borderWidth = 0
            dot.layer?.shadowColor = NSColor.systemGreen.cgColor
            dot.layer?.shadowOpacity = 0.5
            dot.layer?.shadowRadius = 2.5
            dot.layer?.shadowOffset = .zero
        }
        let name = NSTextField(labelWithString: "Corral")
        name.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        detail.font = .systemFont(ofSize: NSFont.systemFontSize - 1)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [dot, name, detail] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            dot.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            dot.centerYAnchor.constraint(equalTo: centerYAnchor),
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            name.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 8),
            name.centerYAnchor.constraint(equalTo: centerYAnchor),
            detail.leadingAnchor.constraint(equalTo: name.trailingAnchor, constant: 8),
            detail.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -14),
            detail.firstBaselineAnchor.constraint(equalTo: name.firstBaselineAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// A session waiting for permission: its title, Deny and Allow on one line; the rest opens it.
final class StatusMenuPromptView: NSView {
    let deny = NSButton(title: "Deny", target: nil, action: nil)
    let allow = NSButton(title: "Allow", target: nil, action: nil)
    private let onAnswer: (Bool) -> Void

    init(title: String, dot: NSImage, onAnswer: @escaping (Bool) -> Void) {
        self.onAnswer = onAnswer
        super.init(frame: NSRect(x: 0, y: 0, width: StatusBar.menuWidth, height: 26))
        let icon = NSImageView(image: dot)
        let label = NSTextField(labelWithString: title)
        label.font = NSFont.menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (b, sel) in [(deny, #selector(denyClicked)), (allow, #selector(allowClicked))] {
            b.target = self
            b.action = sel
            b.controlSize = .small
            b.bezelStyle = .push
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }
        allow.bezelColor = .controlAccentColor
        allow.setAccessibilityLabel("Allow \(title)")
        deny.setAccessibilityLabel("Deny \(title)")
        for v in [icon, label, deny, allow] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            deny.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            deny.centerYAnchor.constraint(equalTo: centerYAnchor),
            allow.leadingAnchor.constraint(equalTo: deny.trailingAnchor, constant: 4),
            allow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            allow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc func denyClicked() { answer(false) }
    @objc func allowClicked() { answer(true) }

    private func answer(_ yes: Bool) {
        enclosingMenuItem?.menu?.cancelTracking()
        onAnswer(yes)
    }

    /// Clicking the title opens the session, as a plain row does.
    override func mouseUp(with event: NSEvent) {
        guard let item = enclosingMenuItem, let action = item.action else { return }
        item.menu?.cancelTracking()
        NSApp.sendAction(action, to: item.target, from: item)
    }
}
