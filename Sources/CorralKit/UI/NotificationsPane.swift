import AppKit
import CorralCore

/// Settings › Notifications: a switch and a sound per event, whether they also come while Corral is in
/// front, and a notice while macOS doesn't let Corral notify. Clicking a notification opens its session.
final class NotificationsPane: NSObject, NSTextFieldDelegate {
    let manager: SessionManager
    private(set) var page: SettingsPage!
    let testButton = QuietButton(title: "Send Test", target: nil, action: nil)
    private(set) var switches: [NotificationKind: NSSwitch] = [:]
    private(set) var sounds: [NotificationKind: GhostButton] = [:]
    private(set) var rows: [NotificationKind: SettingsRow] = [:]
    let whileActiveSwitch = NSSwitch()
    private(set) var whileActiveRow: SettingsRow!
    let detailsSwitch = NSSwitch()
    private(set) var detailsRow: SettingsRow!
    /// Why macOS keeps notifications from showing, and the way to fix it. Hidden once they're allowed.
    private(set) var notice: SettingsList!
    private(set) var noticeRow: SettingsRow!
    let noticeIcon = NSImageView()
    let noticeButton = QuietButton(title: "", target: nil, action: nil)
    /// Last permission read from macOS; nil until the first read (or without a bundle).
    private(set) var permission: Notifier.Permission?

    static let entries: [(kind: NotificationKind, title: String, caption: String)] = [
        (.permission, "Permission requests", "An agent asks to run a command, edit a file or use a tool. "
            + "You can answer Claude Code in the notification."),
        (.question, "Questions", "An agent asks you something, wants you to check a plan or waits for your choice."),
        (.finished, "Finished work", "An agent is done and waits for your next message."),
        (.failed, "Errors", "An agent stopped because of an error."),
        (.command, "Long commands", "A terminal command that ran for 10 seconds or longer has finished."),
    ]
    /// What goes to iPhones, besides whether anything does (`pushSwitch`).
    static let pushEntries: [(key: WritableKeyPath<PushSettings, Bool>, title: String, caption: String)] = [
        (\.needs, "Permission requests and questions", "An agent waits for your answer."),
        (\.finished, "Finished work and errors", "This includes long terminal commands."),
        (\.bots, "Messages from bots", "You get their answers, and messages they send on their own."),
        (\.details, "Show details", "Notifications show the command, question or message. The lock screen can show it too."),
        (\.always, "While you use this Mac", "When off, your iPhone is notified only while this Mac is locked, asleep or unused for 2 minutes."),
    ]
    let pushSwitch = NSSwitch()
    private(set) var pushRow: SettingsRow!
    private(set) var pushSwitches: [NSSwitch] = []
    let relayField = BoxField()
    private(set) var relayRow: SettingsRow!
    let pushTestButton = QuietButton(title: "Send Test", target: nil, action: nil)

    static let soundOn = "speaker.wave.2.fill"
    static let soundOff = "speaker.slash.fill"

    init(manager: SessionManager) {
        self.manager = manager
        super.init()
        build()
        refresh()
    }

    private func build() {
        testButton.target = self
        testButton.action = #selector(sendTest(_:))
        testButton.controlSize = .small
        testButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        testButton.toolTip = "Show a test notification"
        page = SettingsPage(title: SettingsPane.notifications.title, subtitle: SettingsPane.notifications.subtitle)

        noticeIcon.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        noticeIcon.image = NSImage(systemSymbolName: "bell.slash.fill", accessibilityDescription: nil)
        noticeIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([noticeIcon.widthAnchor.constraint(equalToConstant: 22),
                                     noticeIcon.heightAnchor.constraint(equalToConstant: 22)])
        noticeButton.target = self
        noticeButton.action = #selector(noticeClicked(_:))
        noticeButton.controlSize = .small
        noticeButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        noticeButton.setContentHuggingPriority(.required, for: .horizontal)
        noticeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        noticeRow = SettingsRow(title: "", caption: " ", leading: noticeIcon, accessory: noticeButton)
        noticeRow.titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        notice = SettingsList([noticeRow], separatorInset: 0)
        notice.isHidden = true
        page.addSection(nil, notice)

        var agentRows: [SettingsRow] = []
        var terminalRows: [SettingsRow] = []
        for (i, entry) in Self.entries.enumerated() {
            let toggle = NSSwitch()
            toggle.controlSize = .small
            toggle.tag = i
            toggle.target = self
            toggle.action = #selector(switchChanged(_:))
            toggle.setAccessibilityLabel("Notify for \(entry.title.lowercased())")
            let sound = GhostButton(symbol: Self.soundOn, size: 12, frame: NSRect(x: 0, y: 0, width: 24, height: 22),
                                    target: self, action: #selector(soundClicked(_:)))
            sound.surface = .card
            sound.tag = i
            let accessory = NSStackView(views: [sound, toggle])
            accessory.orientation = .horizontal
            accessory.spacing = 10
            // Hug the pair: a stretched stack would leave it wherever the caption ends.
            accessory.setHuggingPriority(.required, for: .horizontal)
            let row = SettingsRow(title: entry.title, caption: entry.caption, accessory: accessory)
            switches[entry.kind] = toggle
            sounds[entry.kind] = sound
            rows[entry.kind] = row
            if entry.kind == .command { terminalRows.append(row) } else { agentRows.append(row) }
        }
        page.addSection("Agents", SettingsList(agentRows))
        page.addSection("Terminal", SettingsList(terminalRows))

        whileActiveSwitch.controlSize = .small
        whileActiveSwitch.target = self
        whileActiveSwitch.action = #selector(whileActiveChanged(_:))
        whileActiveSwitch.setAccessibilityLabel("Notify while Corral is in front")
        whileActiveRow = SettingsRow(title: "While you use Corral",
                                     caption: "Corral notifies you about sessions you aren't looking at. When off, it does so only while you use another app.",
                                     accessory: whileActiveSwitch)
        detailsSwitch.controlSize = .small
        detailsSwitch.target = self
        detailsSwitch.action = #selector(detailsChanged(_:))
        detailsSwitch.setAccessibilityLabel("Show details in notifications")
        detailsRow = SettingsRow(title: "Show details",
                                 caption: "Notifications show the command, file or question. The lock screen can show it too. "
                                     + "When off, you see only the session and what it needs.",
                                 accessory: detailsSwitch)
        page.addSection("Delivery", SettingsList([
            whileActiveRow, detailsRow,
            SettingsRow(title: "Test notification", caption: "Show a notification on this Mac now.", accessory: testButton),
        ]))
        buildPhones()
        applyTheme()
    }

    private func buildPhones() {
        pushSwitch.target = self
        pushSwitch.action = #selector(pushChanged(_:))
        pushSwitch.setAccessibilityLabel("Notify on iPhones")
        pushTestButton.target = self
        pushTestButton.action = #selector(sendPushTest(_:))
        for c in [pushSwitch, pushTestButton] as [NSControl] { c.controlSize = .small }
        pushTestButton.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        pushRow = SettingsRow(title: "Notify on iPhones", caption: " ", accessory: pushSwitch)
        relayField.placeholderString = PushRelay.standard == nil ? "https://push.example.com" : "Corral's relay"
        relayField.delegate = self
        relayField.setAccessibilityLabel("Relay")
        relayField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        relayRow = SettingsRow(title: "Relay", caption: " ", accessory: relayField)
        var rows: [SettingsRow] = [pushRow, relayRow]
        for (i, entry) in Self.pushEntries.enumerated() {
            let toggle = NSSwitch()
            toggle.controlSize = .small
            toggle.tag = i
            toggle.target = self
            toggle.action = #selector(pushEntryChanged(_:))
            toggle.setAccessibilityLabel("iPhones: \(entry.title)")
            pushSwitches.append(toggle)
            rows.append(SettingsRow(title: entry.title, caption: entry.caption, accessory: toggle))
        }
        rows.append(SettingsRow(title: "Test notification", caption: "Send a notification now to every iPhone that has them turned on.", accessory: pushTestButton))
        page.addSection("iPhone", SettingsList(rows))
    }

    // MARK: State

    private func refreshPhones() {
        let push = manager.workspace.settings.notifications.push, phones = manager.workspace.settings.phones
        pushSwitch.state = push.on ? .on : .off
        for (i, entry) in Self.pushEntries.enumerated() {
            pushSwitches[i].state = push[keyPath: entry.key] ? .on : .off
            pushSwitches[i].isEnabled = push.on
        }
        if relayField.currentEditor() == nil { relayField.stringValue = push.relay }
        relayField.isEnabled = push.on
        pushTestButton.isEnabled = manager.push.isOn
        pushRow.caption = Self.phonesCaption(push, phones, manager.push.last, unable: manager.workspace.settings.hosts.map(\.id).filter(manager.push.unable.contains).map(manager.serverName))
        relayRow.caption = push.url == nil && !push.relay.isEmpty ? "Enter an address that starts with https://."
            : "The relay sends notifications to your iPhone through Apple. They are encrypted, so neither the relay nor Apple can read them."
                + (PushRelay.standard == nil ? "" : " Leave this empty to use Corral's relay, or enter your own.")
    }

    static func phonesCaption(_ push: PushSettings, _ phones: [PairedPhone], _ last: [UUID: PushDelivery.Last], unable: [String]) -> String {
        guard push.on else { return "Your iPhone notifies you when you are away from this Mac. Your servers can do this while the Mac sleeps." }
        guard push.url != nil else { return "Enter the address of a relay below." }
        guard !phones.isEmpty else { return "Pair an iPhone in Settings › Mobile first." }
        guard phones.contains(where: { $0.push != nil }) else { return "Open Corral on the iPhone while it is connected to this Mac. Then turn on Notifications in its settings." }
        var parts = phones.filter { $0.push != nil }.map { p in
            if case .failed(let why)? = last[p.id] { "\(p.name): the last notification failed. \(why)" } else { "\(p.name): on." }
        }
        if !unable.isEmpty { parts.append("Install curl on \(unable.joined(separator: ", ")) to get notifications from there.") }
        return parts.joined(separator: " ")
    }

    /// Controls from `workspace.settings.notifications`.
    func refresh() {
        refreshPhones()
        let prefs = manager.workspace.settings.notifications
        for entry in Self.entries {
            let rule = prefs[entry.kind]
            if let toggle = switches[entry.kind] {
                let state: NSControl.StateValue = rule.on ? .on : .off
                if toggle.state != state { toggle.state = state }
            }
            if let sound = sounds[entry.kind] {
                let symbol = rule.sound ? Self.soundOn : Self.soundOff
                if sound.symbol != symbol { sound.symbol = symbol }
                if sound.isEnabled != rule.on { sound.isEnabled = rule.on }
                sound.toolTip = rule.sound ? "Plays a sound (click to mute)" : "Silent (click to play a sound)"
                sound.setAccessibilityLabel("Sound for \(entry.title.lowercased())")
                sound.setAccessibilityValue(rule.sound ? "On" : "Off")
            }
        }
        let state: NSControl.StateValue = prefs.whileActive ? .on : .off
        if whileActiveSwitch.state != state { whileActiveSwitch.state = state }
        let details: NSControl.StateValue = prefs.showDetails ? .on : .off
        if detailsSwitch.state != details { detailsSwitch.state = details }
    }

    /// Asks macOS whether Corral may notify (it may have changed in System Settings meanwhile).
    func refreshPermission() {
        guard manager.env.notifications else {
            show(permission: nil)
            return
        }
        manager.env.notifier.permission { [weak self] in self?.show(permission: $0) }
    }

    /// The notice: hidden when allowed; otherwise what's wrong and the button that fixes it.
    func show(permission p: Notifier.Permission?) {
        permission = p
        let hidden = p == .allowed
        switch p {
        case .allowed:
            break
        case .denied:
            noticeRow.titleLabel.stringValue = "Notifications are off for Corral"
            noticeRow.caption = "macOS blocks them. To get them, turn on Allow Notifications for Corral in System Settings."
            noticeButton.title = "Open System Settings"
        case .undecided:
            noticeRow.titleLabel.stringValue = "Allow notifications"
            noticeRow.caption = "macOS asks you only once. Click Allow to answer now."
            noticeButton.title = "Allow…"
        case nil:
            noticeRow.titleLabel.stringValue = "Notifications need the Corral app"
            noticeRow.caption = "This copy of Corral doesn't run as an app, so macOS can't show its notifications."
        }
        noticeButton.isHidden = p == nil
        testButton.isEnabled = p != nil && p != .denied
        guard notice.isHidden != hidden else { return }
        notice.isHidden = hidden
        if !hidden, Motion.shouldAnimate(notice), let layer = notice.layer {
            layer.add(Motion.basic("opacity", from: 0, to: 1, duration: Motion.base), forKey: "in")
        }
    }

    func applyTheme() {
        noticeIcon.contentTintColor = Theme.tokens.status.needsInput.fill
        for sound in sounds.values { sound.surface = .card }
    }

    // MARK: Actions

    private func kind(_ sender: NSControl) -> NotificationKind { Self.entries[sender.tag].kind }

    private func update(_ change: (inout NotificationSettings) -> Void) {
        var prefs = manager.workspace.settings.notifications
        change(&prefs)
        manager.setNotifications(prefs)
        refresh()
    }

    @objc func switchChanged(_ sender: NSSwitch) {
        let kind = kind(sender)
        let on = sender.state == .on
        update { $0[kind].on = on }
        // The moment the user wants notifications is the moment to ask macOS for them.
        if on, permission == .undecided { askPermission() }
    }

    @objc func soundClicked(_ sender: GhostButton) {
        let kind = kind(sender)
        update { $0[kind].sound.toggle() }
        if Motion.shouldAnimate(sender), let layer = sender.layer {
            layer.add(Motion.basic("opacity", from: 0.25, to: 1, duration: Motion.base), forKey: "toggle")
        }
    }

    @objc func whileActiveChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        update { $0.whileActive = on }
    }

    @objc func detailsChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        update { $0.showDetails = on }
    }

    @objc func pushChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        update { $0.push.on = on }
    }

    @objc func pushEntryChanged(_ sender: NSSwitch) {
        let on = sender.state == .on
        update { $0.push[keyPath: Self.pushEntries[sender.tag].key] = on }
    }

    func controlTextDidEndEditing(_ note: Notification) {
        let text = relayField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != manager.workspace.settings.notifications.push.relay else { return }
        update { $0.push.relay = text }
    }

    @objc func sendPushTest(_ sender: Any?) { manager.push.test() }

    @objc func sendTest(_ sender: Any?) {
        guard permission == .undecided else {
            manager.sendTestNotification()
            return
        }
        askPermission { [weak self] in if $0 == .allowed { self?.manager.sendTestNotification() } }
    }

    @objc func noticeClicked(_ sender: Any?) {
        switch permission {
        case .undecided: askPermission()
        case .denied: manager.env.openURL(Notifier.settingsURL)
        default: break
        }
    }

    private func askPermission(then: ((Notifier.Permission) -> Void)? = nil) {
        manager.env.notifier.requestPermission { [weak self] p in
            self?.show(permission: p)
            then?(p)
        }
    }
}
