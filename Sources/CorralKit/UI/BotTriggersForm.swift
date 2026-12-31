import AppKit
import CorralCore

/// One of several views at a time, always as tall as the tallest: what holds it never changes size.
final class OneOf: NSView {
    private(set) var views: [NSView] = []
    var shown = 0 { didSet { refresh() } }

    init(_ views: [NSView] = []) {
        super.init(frame: .zero)
        let low = heightAnchor.constraint(equalToConstant: 0)
        low.priority = .defaultLow
        low.isActive = true
        views.forEach(add)
    }

    required init?(coder: NSCoder) { fatalError() }

    func add(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        views.append(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor), view.leadingAnchor.constraint(equalTo: leadingAnchor),
            view.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor), view.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor),
        ])
        refresh()
    }

    private func refresh() { for (i, v) in views.enumerated() { v.isHidden = i != shown } }
}

/// "2 hours": a number and its unit.
final class SpanField: NSStackView {
    let number = BoxField()
    let unit = Dropdown()
    private static let units = [(1, "minutes"), (60, "hours"), (1440, "days")]

    init() {
        super.init(frame: .zero)
        number.alignment = .right
        number.widthAnchor.constraint(equalToConstant: 52).isActive = true
        number.setAccessibilityLabel("How many")
        unit.addItems(withTitles: Self.units.map(\.1))
        unit.setAccessibilityLabel("Unit")
        spacing = 6
        for v in [number, unit] { addArrangedSubview(v) }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// 0: nothing usable was typed.
    var minutes: Int {
        get {
            let n = Int(number.stringValue.trimmingCharacters(in: .whitespaces)) ?? 0
            return (1...10_000).contains(n) ? n * Self.units[max(0, unit.indexOfSelectedItem)].0 : 0
        }
        set {
            let i = Self.units.lastIndex { newValue >= $0.0 && newValue % $0.0 == 0 } ?? 0
            unit.selectItem(at: i)
            number.stringValue = newValue > 0 ? "\(newValue / Self.units[i].0)" : ""
        }
    }
}

/// A bot's triggers: one is chosen at the top, its settings are below.
final class BotTriggersForm: BotForm, NSTextFieldDelegate {
    private let bot: UUID
    private(set) var triggers: [BotTrigger]
    private var index: Int?
    private let channels: [BotChannel]
    private let calendar = Calendar.current
    let picker = Dropdown()
    let add = NSButton(title: "Add", target: nil, action: nil), remove = NSButton(title: "Remove", target: nil, action: nil)
    let on = NSButton(checkboxWithTitle: "On", target: nil, action: nil)
    let quiet = NSButton(checkboxWithTitle: "Only post when there is something to say", target: nil, action: nil)
    let name = BoxField(), command = BoxField()
    let path = BotFolderField(nil, empty: "Nothing chosen", files: true)
    let kind = Dropdown(), channel = Dropdown()
    let every = SpanField(), lookEvery = SpanField()
    let time = NSDatePicker(), days = NSSegmentedControl()
    let call = NSTextField(labelWithString: ""), copy = NSButton(title: "Copy", target: nil, action: nil)
    /// As typed in the form: the command names the bot.
    var botName: String { didSet { refreshCall() } }
    let prompt: NSTextView
    private let detail = BotForm(), when = OneOf(), all = OneOf()
    static let kinds = ["At an interval", "At a time of day", "When a file changes", "When a command's output changes", "When a command calls it"]
    static let intro = "A trigger starts the bot without you: at a set time, when a file or a command's output changes, or when a script calls it."
    static let callNote = "You can add text for the bot at the end, for example a file name. Use - to read the text from a pipe."
    static let controlNote = "This needs the corral command. Turn on “Let agents and scripts control Corral” in Settings › Agents."
    /// Per kind, for a bot on this Mac and one on a server.
    static let notes = [timed, timed, "This watches a file or folder on this Mac while Corral is open.",
                        "The command runs on this Mac while Corral is open. If Corral was closed at the time, it runs once when you open Corral again.", ""]
    private static let timed = "This works while Corral is open on this Mac. If Corral was closed at the time, the trigger runs once when you open Corral again."
    static let serverNotes = [serverTimed, serverTimed, "This watches a file or folder on the bot's server, even while this Mac is off.",
                              "The command runs on the bot's server, even while this Mac is off.",
                              "You can call it on the bot's server at any time, or on this Mac while Corral is open."]
    private static let serverTimed = "This runs on the bot's server, even while this Mac is off."
    /// The bot runs on a server, and so do its triggers.
    var onServer = false {
        didSet {
            guard onServer != oldValue else { return }
            // As it is typed or chosen so far.
            let shown = path.chosen
            path.onServer = onServer
            path.path = shown
            showNote()
        }
    }
    let note = NSTextField(wrappingLabelWithString: "")

    init(bot: UUID, _ triggers: [BotTrigger], channels: [BotChannel], botName: String, control: Bool) {
        self.bot = bot
        self.botName = botName
        self.triggers = triggers
        self.channels = channels
        let (box, text) = Self.textBox(height: 74)
        prompt = text
        super.init()
        let list = NSStackView(views: [picker, add, remove])
        list.spacing = 6
        picker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        picker.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for (c, action) in [(picker, #selector(picked)), (add, #selector(addOne)), (remove, #selector(removeOne)), (kind, #selector(kindChanged)), (copy, #selector(copyCall))] as [(NSControl, Selector)] {
            c.target = self
            c.action = action
        }
        row("Trigger", list)
        name.placeholderString = "Morning report"
        name.delegate = self
        detail.row("Name", name)
        detail.row("", on)
        kind.addItems(withTitles: Self.kinds)
        detail.row("Goes off", kind)
        time.datePickerElements = .hourMinute
        time.datePickerStyle = .textFieldAndStepper
        time.setAccessibilityLabel("Time")
        days.segmentCount = 7
        days.trackingMode = .selectAny
        days.setAccessibilityLabel("Days")
        for i in 0..<7 {
            days.setLabel(calendar.veryShortWeekdaySymbols[weekday(i) - 1], forSegment: i)
            days.setToolTip(calendar.weekdaySymbols[weekday(i) - 1], forSegment: i)
            days.setWidth(26, forSegment: i)
        }
        let at = NSStackView(views: [time, days])
        command.placeholderString = "gh pr list --state open"
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        command.setAccessibilityLabel("Command")
        command.widthAnchor.constraint(equalToConstant: Self.fieldWidth).isActive = true
        path.widthAnchor.constraint(equalToConstant: Self.fieldWidth).isActive = true
        path.typed.placeholderString = "~/notes"
        path.typed.setAccessibilityLabel("File or folder")
        let look = NSStackView(views: [NSTextField(labelWithString: "every"), lookEvery])
        let watch = NSStackView(views: [command, look])
        watch.orientation = .vertical
        watch.alignment = .leading
        watch.spacing = 6
        call.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        call.isSelectable = true
        call.lineBreakMode = .byCharWrapping
        call.maximumNumberOfLines = 3
        call.preferredMaxLayoutWidth = Self.fieldWidth - 60
        call.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        call.setAccessibilityLabel("Command to call it with")
        copy.controlSize = .small
        let line = NSStackView(views: [call, copy])
        let callNote = NSTextField(wrappingLabelWithString: control ? Self.callNote : Self.controlNote)
        callNote.font = Fonts.caption
        callNote.textColor = .secondaryLabelColor
        callNote.isSelectable = false
        let called = NSStackView(views: [line, callNote])
        called.orientation = .vertical
        called.alignment = .leading
        called.spacing = 6
        for v in [line, callNote] { v.widthAnchor.constraint(lessThanOrEqualToConstant: Self.fieldWidth).isActive = true }
        [every, at, path, watch, called].forEach(when.add)
        detail.row("", when)
        channel.addItem(withTitle: "Its chat")
        for c in channels { channel.menu?.addItem(NSMenuItem(title: "#\(c.name)", action: nil, keyEquivalent: "")) }
        if !channels.isEmpty { detail.row("Says it in", channel) }
        detail.row("Prompt", box)
        detail.row("", quiet)
        detail.caption(note)
        let intro = NSTextField(wrappingLabelWithString: Self.intro)
        intro.font = Fonts.caption
        intro.textColor = .secondaryLabelColor
        intro.isSelectable = false
        intro.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        [intro, detail].forEach(all.add)
        stack.addArrangedSubview(all)
        all.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        show(triggers.isEmpty ? nil : 0)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// `Calendar`'s weekday of segment `i`: the week starts as the user's does.
    private func weekday(_ i: Int) -> Int { (calendar.firstWeekday - 1 + i) % 7 + 1 }

    private func title(_ t: BotTrigger) -> String { (t.name.isEmpty ? "New trigger" : t.name) + (t.on ? "" : " (off)") }

    private func show(_ i: Int?) {
        index = i
        picker.removeAllItems()
        // Items, not titles: a popup drops doubled titles.
        for t in triggers { picker.menu?.addItem(NSMenuItem(title: title(t), action: nil, keyEquivalent: "")) }
        if triggers.isEmpty { picker.addItem(withTitle: "None") }
        picker.selectItem(at: i ?? 0)
        picker.isEnabled = i != nil
        remove.isEnabled = i != nil
        all.shown = i == nil ? 0 : 1
        guard let i else { return }
        let t = triggers[i]
        name.stringValue = t.name
        on.state = t.on ? .on : .off
        quiet.state = t.quiet ? .on : .off
        prompt.string = t.prompt
        channel.selectItem(at: (channels.firstIndex { $0.id == t.channel } ?? -1) + 1)
        // What the other kinds start from.
        (every.minutes, lookEvery.minutes, command.stringValue, path.path) = (60, 15, "", nil)
        var (minute, on) = (9 * 60, Set(2...6))
        switch t.when {
        case .every(let m): every.minutes = m
        case .daily(let m, let d): (minute, on) = (m, d)
        case .file(let p): path.path = p.isEmpty ? nil : p
        case .call: break
        case .output(let c, let m): (command.stringValue, lookEvery.minutes) = (c, m)
        }
        time.dateValue = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        for s in 0..<7 { days.setSelected(on.contains(weekday(s)), forSegment: s) }
        let chosen = switch t.when { case .every: 0; case .daily: 1; case .file: 2; case .output: 3; case .call: 4 }
        kind.selectItem(at: chosen)
        kindChanged()
        refreshCall()
    }

    private func refreshCall() { call.stringValue = BotTrigger.command(bot: botName, name: Bot.cleanName(name.stringValue)) }

    @objc func copyCall() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(call.stringValue, forType: .string)
    }

    /// What the fields say goes into the one shown.
    private func keep() {
        guard let i = index else { return }
        triggers[i].name = Bot.cleanName(name.stringValue)
        triggers[i].on = on.state == .on
        triggers[i].quiet = quiet.state == .on
        triggers[i].prompt = prompt.string.trimmingCharacters(in: .whitespacesAndNewlines)
        triggers[i].channel = channel.indexOfSelectedItem > 0 ? channels[channel.indexOfSelectedItem - 1].id : nil
        let at = calendar.dateComponents([.hour, .minute], from: time.dateValue)
        triggers[i].when = switch kind.indexOfSelectedItem {
        case 1: .daily(minute: (at.hour ?? 0) * 60 + (at.minute ?? 0), days: Set((0..<7).filter { days.isSelected(forSegment: $0) }.map(weekday)))
        case 2: .file(path.chosen ?? "")
        case 3: .output(command: command.stringValue.trimmingCharacters(in: .whitespacesAndNewlines), minutes: lookEvery.minutes)
        case 4: .call
        default: .every(minutes: every.minutes)
        }
    }

    /// The list names it as it is typed.
    func controlTextDidChange(_ note: Notification) {
        guard let i = index else { return }
        triggers[i].name = Bot.cleanName(name.stringValue)
        picker.selectedItem?.title = title(triggers[i])
        refreshCall()
    }

    @objc func kindChanged() {
        when.shown = kind.indexOfSelectedItem
        showNote()
    }

    private func showNote() {
        note.stringValue = (onServer ? Self.serverNotes : Self.notes)[when.shown]
        note.isHidden = note.stringValue.isEmpty
    }

    @objc func picked() {
        let i = picker.indexOfSelectedItem
        keep()
        show(triggers.indices.contains(i) ? i : nil)
    }

    @objc func addOne() {
        keep()
        triggers.append(BotTrigger(bot: bot))
        show(triggers.count - 1)
        window?.makeFirstResponder(name)
    }

    @objc func removeOne() {
        guard let i = index else { return }
        triggers.remove(at: i)
        show(triggers.isEmpty ? nil : min(i, triggers.count - 1))
    }

    /// What is wrong, with the trigger it is about shown; nil: `triggers` are as set.
    func problem() -> String? {
        keep()
        for (i, t) in triggers.enumerated() {
            if let why = t.problem {
                show(i)
                return t.name.isEmpty ? why : "\(t.name): \(why)"
            }
            if t.when == .call, triggers[..<i].contains(where: { $0.when == .call && $0.name.caseInsensitiveCompare(t.name) == .orderedSame }) {
                show(i)
                return "Two triggers for a command are named “\(t.name)”."
            }
            if t.name.isEmpty { triggers[i].name = t.summary() }
        }
        show(index)
        return nil
    }
}
