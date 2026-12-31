import AppKit
import CorralCore

/// Settings › Applications: what the sidebar's Applications button and the Session menu start. Each has a
/// name, a command and an icon (Corral's, an SF Symbol, an emoji or a picked image).
final class ApplicationsPane: NSObject {
    let manager: SessionManager
    private(set) var page: SettingsPage!
    private(set) var list: SettingsList!
    private(set) var emptyRow: SettingsRow!
    let addButton = QuietButton(title: "Add Application", kind: .prominent)
    let restoreButton = QuietButton(title: "Restore Defaults")
    let iconsSwitch = NSSwitch()
    /// The Add or Edit form while it shows.
    private(set) var form: AppForm?
    private var shown: ([TerminalApp], [String])?

    init(manager: SessionManager) {
        self.manager = manager
        super.init()
        page = SettingsPage(title: SettingsPane.applications.title, subtitle: SettingsPane.applications.subtitle)
        emptyRow = SettingsRow(title: "No applications")
        list = SettingsList([emptyRow])
        iconsSwitch.controlSize = .small
        iconsSwitch.target = self
        iconsSwitch.action = #selector(iconsChanged(_:))
        iconsSwitch.setAccessibilityLabel("Show icons in the sidebar")
        page.addSection(nil, SettingsList([SettingsRow(title: "Show icons in the sidebar", accessory: iconsSwitch)]))
        page.addSection("Applications", list)
        for (b, action) in [(addButton, #selector(addClicked(_:))), (restoreButton, #selector(restoreClicked(_:)))] {
            b.target = self
            b.action = action
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        let buttons = NSStackView(views: [restoreButton, addButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.setHuggingPriority(.required, for: .horizontal)
        page.addSection(nil, SettingsList([SettingsRow(title: "Add a terminal program", accessory: buttons)]))
        refresh()
    }

    @objc func iconsChanged(_ sender: NSSwitch) { manager.setAppIcons(sender.state == .on) }

    func refresh() {
        let icons: NSControl.StateValue = manager.workspace.settings.appIcons ? .on : .off
        if iconsSwitch.state != icons { iconsSwitch.state = icons }
        restoreButton.isHidden = TerminalApp.defaults.allSatisfy { d in manager.applications.contains { $0.id == d.id } }
        let apps = manager.shownApplications, others = otherResumes
        if let shown, shown.0 == apps, shown.1 == others { return }
        shown = (apps, others)
        let rows = apps.map(row) + others.enumerated().map { resumeRow($1, index: $0) }
        list.setRows(rows.isEmpty ? [emptyRow] : rows)
    }

    /// Programs that start again after a restart without an application of their own (typed in before
    /// applications had the checkbox).
    var otherResumes: [String] {
        let programs = Set(manager.shownApplications.compactMap(\.program))
        return manager.workspace.settings.resumePrograms.filter { !programs.contains($0) }
    }

    private func resumeRow(_ program: String, index: Int) -> SettingsRow {
        let remove = GhostButton(symbol: "minus.circle", size: 12, frame: NSRect(x: 0, y: 0, width: 20, height: 20),
                                 target: self, action: #selector(removeResumeClicked(_:)))
        remove.surface = .card
        remove.tag = index
        remove.toolTip = "Remove"
        remove.setAccessibilityLabel("Stop starting \(program) again")
        let icon = NSImageView(image: AppIcons.image("symbol:arrow.clockwise", size: 20) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20)])
        return SettingsRow(title: program, caption: "Corral starts this again after a restart", leading: icon, accessory: remove)
    }

    @objc func removeResumeClicked(_ sender: NSButton) {
        let others = otherResumes
        guard others.indices.contains(sender.tag) else { return }
        manager.setResumes(others[sender.tag], false)
        refresh()
    }

    private func row(_ app: TerminalApp) -> SettingsRow {
        let icon = NSImageView(image: AppIcons.image(app.icon, size: 20) ?? NSImage())
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 20), icon.heightAnchor.constraint(equalToConstant: 20)])
        let edit = QuietButton(title: "Edit", target: self, action: #selector(editClicked(_:)))
        edit.tag = app.tag
        edit.setAccessibilityLabel("Edit \(app.name)")
        let remove = GhostButton(symbol: "minus.circle", size: 12, frame: NSRect(x: 0, y: 0, width: 20, height: 20),
                                 target: self, action: #selector(removeClicked(_:)))
        remove.surface = .card
        remove.tag = app.tag
        remove.toolTip = "Remove"
        remove.setAccessibilityLabel("Remove \(app.name)")
        let accessory = NSStackView(views: [edit, remove])
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.setHuggingPriority(.required, for: .horizontal)
        let caption = app.agent.map { "Starts \($0.displayName) and shows its status" } ?? app.command
        return SettingsRow(title: app.name, caption: caption, leading: icon, accessory: accessory)
    }

    private func app(tag: Int) -> TerminalApp? { manager.applications.first { $0.tag == tag } }

    // MARK: Actions

    @objc func addClicked(_ sender: Any?) {
        edit(TerminalApp(name: "", command: "", icon: "symbol:terminal", tag: manager.applications.nextTag), new: true)
    }

    @objc func editClicked(_ sender: NSButton) {
        if let app = app(tag: sender.tag) { edit(app, new: false) }
    }

    @objc func removeClicked(_ sender: NSButton) {
        guard let app = app(tag: sender.tag) else { return }
        Presenter.confirm("Remove \(app.name)?", "This also removes its menu item and shortcut. Its open sessions stay.",
                          button: "Remove", on: page.window) { [weak self] in
            self?.manager.removeApplication(app.id)
            self?.refresh()
        }
    }

    @objc func restoreClicked(_ sender: Any?) {
        manager.restoreDefaultApplications()
        refresh()
    }

    private func edit(_ app: TerminalApp, new: Bool) {
        let f = AppForm(app: app, manager: manager)
        form = f
        let a = NSAlert(new ? "Add Application" : "Edit \(app.name)", "", buttons: [new ? "Add" : "Save", "Cancel"])
        a.accessoryView = f.view
        a.window.initialFirstResponder = f.name
        Presenter.alert(a, page.window) { [weak self] r in
            guard let self else { return }
            self.form = nil
            let result = f.result
            if r == .alertFirstButtonReturn, let result {
                self.manager.saveApplication(result)
                if let old = app.program, old != result.program, !self.manager.applications.contains(where: { $0.program == old }) {
                    self.manager.setResumes(old, false)
                }
                if let program = result.program { self.manager.setResumes(program, f.restarts.state == .on) }
            }
            // A picked image the app didn't keep.
            for icon in f.imported where icon != result?.icon || r != .alertFirstButtonReturn { self.manager.removeIconFile(icon) }
            self.refresh()
        }
    }
}

/// The Add/Edit form: name, command and directory (not for agents: they start as their shortcut does) and icon.
final class AppForm: NSObject, NSTextFieldDelegate {
    let name = BoxField()
    let command = BoxField()
    let directory = BoxField()
    let iconMenu = Dropdown()
    /// An emoji, a letter or two, or an SF Symbol's name.
    let iconText = BoxField()
    let preview = NSImageView()
    /// Its program comes back in a restored session (`AppSettings.resumePrograms`); not for agents.
    let restarts = NSButton(checkboxWithTitle: "Start again after a restart", target: nil, action: nil)
    private(set) var view: NSView!
    private(set) var icon: String
    /// Images copied in while the form showed.
    private(set) var imported: [String] = []
    private let app: TerminalApp
    private let manager: SessionManager
    static let chooseImage = "Choose Image…"
    static let typed = "Emoji or SF Symbol"

    init(app: TerminalApp, manager: SessionManager) {
        self.app = app
        self.manager = manager
        icon = app.icon
        super.init()
        name.stringValue = app.name
        name.placeholderString = "Name"
        command.stringValue = app.command
        command.placeholderString = "For example htop or lazygit"
        command.isEnabled = app.agent == nil
        directory.stringValue = app.directory ?? ""
        directory.placeholderString = "Optional, for example ~/Projects"
        for b in AppIcons.builtins {
            iconMenu.addItem(withTitle: TerminalApp.defaults.first { $0.icon == "builtin:\(b)" }?.name ?? b)
            iconMenu.lastItem?.image = AppIcons.image("builtin:\(b)", size: 16)
            iconMenu.lastItem?.representedObject = "builtin:\(b)"
        }
        iconMenu.menu?.addItem(.separator())
        iconMenu.addItem(withTitle: Self.typed)
        iconMenu.addItem(withTitle: Self.chooseImage)
        iconMenu.target = self
        iconMenu.action = #selector(iconChosen(_:))
        iconText.placeholderString = "🦊 or terminal"
        iconText.delegate = self
        if icon.hasPrefix("text:") || icon.hasPrefix("symbol:") {
            iconText.stringValue = String(icon[icon.index(after: icon.firstIndex(of: ":")!)...])
        }
        preview.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([preview.widthAnchor.constraint(equalToConstant: 24), preview.heightAnchor.constraint(equalToConstant: 24)])
        for (field, label) in [(name, "Name"), (command, "Command"), (directory, "Start folder"),
                               (iconText, "Emoji or SF Symbol")] { field.setAccessibilityLabel(label) }
        iconMenu.setAccessibilityLabel("Icon")
        restarts.state = app.program.map(manager.workspace.settings.resumePrograms.contains) == true ? .on : .off
        restarts.toolTip = "If the program isn't running after a restart, Corral starts it again in the same folder."
        let iconRow = NSStackView(views: [iconMenu, preview])
        iconRow.spacing = 8
        let plain = app.agent == nil
        let grid = NSGridView(views: [
            [NSTextField(labelWithString: "Name"), name],
            [NSTextField(labelWithString: "Command"), command],
        ] + (plain ? [[NSTextField(labelWithString: "Start folder"), directory]] : []) + [
            [NSTextField(labelWithString: "Icon"), iconRow],
            [NSTextField(labelWithString: ""), iconText],
        ] + (plain ? [[NSTextField(labelWithString: ""), restarts]] : []))
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for f in [name, command, directory, iconText] { f.widthAnchor.constraint(equalToConstant: 260).isActive = true }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: grid.fittingSize.height + 12))
        grid.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(grid)
        NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: box.topAnchor), grid.leadingAnchor.constraint(equalTo: box.leadingAnchor)])
        view = box
        showIcon()
    }

    /// What Save stores; nil while the name (or a plain app's command) is empty.
    var result: TerminalApp? {
        var a = app
        a.name = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if a.agent == nil { a.command = command.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        a.icon = icon
        let path = directory.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        a.directory = path.isEmpty || a.agent != nil ? nil : path
        guard !a.name.isEmpty, !a.command.isEmpty, !a.command.contains("\n") else { return nil }
        return a
    }

    private func showIcon() {
        if let i = iconMenu.itemArray.firstIndex(where: { $0.representedObject as? String == icon }) {
            iconMenu.selectItem(at: i)
        } else {
            iconMenu.selectItem(withTitle: Self.typed)
        }
        iconText.isHidden = iconMenu.titleOfSelectedItem != Self.typed
        preview.image = AppIcons.image(icon, size: 24)
    }

    @objc func iconChosen(_ sender: NSPopUpButton) {
        if let builtin = sender.selectedItem?.representedObject as? String {
            icon = builtin
        } else if sender.titleOfSelectedItem == Self.chooseImage {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.image]
            panel.prompt = "Use Image"
            Presenter.openPanel(panel, nil) { [weak self] url in
                guard let self else { return }
                if let url, let made = self.manager.importIcon(url) {
                    self.imported.append(made)
                    self.icon = made
                }
                self.showIcon()
            }
            return
        } else {
            typed()
        }
        showIcon()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === iconText else { return }
        typed()
        preview.image = AppIcons.image(icon, size: 24)
    }

    /// The text field's icon: an SF Symbol when one has that name, else the text itself.
    private func typed() {
        let t = iconText.stringValue.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty else { return }
        icon = NSImage(systemSymbolName: t, accessibilityDescription: nil) != nil ? "symbol:" + t : "text:" + String(t.prefix(2))
    }
}
