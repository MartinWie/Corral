import AppKit
import CorralCore

/// Settings › Bots: what bots may do, the user's picture, and every bot and channel with its form.
@MainActor
final class BotsPane: NSObject {
    let manager: SessionManager
    private var bots: BotManager { manager.bots }
    let page = SettingsPage(title: SettingsPane.bots.title, subtitle: SettingsPane.bots.subtitle)
    let accessPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let hostPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var hostRow: SettingsRow!
    let pictureView = BotsPane.icon(nil)
    let list = SettingsList([])
    private let emptyRow = SettingsRow(title: "No bots yet")
    let nameField = NSTextField(string: "")
    let newBotButton = QuietButton(title: "New Bot", kind: .prominent)
    let newChannelButton = QuietButton(title: "New Channel")
    private(set) lazy var editing = BotEditing(bots) { [weak self] in self?.page.sheetWindow }
    /// What the list shows, to rebuild it only when that changed.
    private struct Item: Equatable {
        var id: UUID
        var title: String, caption: String
        /// Nil: a channel.
        var picture: String?
        /// Where it runs, and where it could; empty: only one place there is.
        var host: UUID?
        var places: [Place] = []
    }
    private struct Place: Equatable {
        var host: UUID?
        var name: String
        /// Its agent is there.
        var fits: Bool
    }
    private var shown: [Item]?
    static let accessCaption = "What bots may do unless one has its own setting. Full access runs commands and edits "
        + "files without asking; Ask first shows each permission prompt in the chat."
    static let hostCaption = "Each bot can run somewhere else, below. It moves with its soul, its memory and, with Claude Code or PI, its conversations."
    private static let iconSize: CGFloat = 24

    let writeSwitch = NSSwitch()
    static let writeCaption = "A bot can send you a message while it still works. Needs the corral command (Settings › Agents)."

    @objc func writeChanged(_ sender: NSSwitch) { manager.setBotsWrite(sender.state == .on) }

    init(manager: SessionManager) {
        self.manager = manager
        super.init()
        let small = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        accessPopup.addItems(withTitles: BotAccess.allCases.map { BotEditor.accessNames[$0]! })
        accessPopup.target = self
        accessPopup.action = #selector(accessChanged(_:))
        accessPopup.controlSize = .small
        accessPopup.font = small
        accessPopup.setAccessibilityLabel("Bot access")
        accessPopup.setContentCompressionResistancePriority(.required, for: .horizontal)
        writeSwitch.controlSize = .small
        writeSwitch.target = self
        writeSwitch.action = #selector(writeChanged(_:))
        writeSwitch.setAccessibilityLabel("Bots may write first")
        let choose = QuietButton(title: "Choose…", target: self, action: #selector(choosePicture(_:)))
        choose.setAccessibilityLabel("Choose your picture")
        nameField.placeholderString = "The user"
        nameField.target = self
        nameField.action = #selector(nameChanged(_:))
        nameField.cell?.sendsActionOnEndEditing = true
        nameField.setAccessibilityLabel("Your name")
        nameField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        hostPopup.target = self
        hostPopup.action = #selector(hostChanged(_:))
        hostPopup.controlSize = .small
        hostPopup.font = small
        hostPopup.setAccessibilityLabel("New bots run on")
        hostRow = SettingsRow(title: "New bots run on", caption: Self.hostCaption, accessory: hostPopup)
        page.addSection(nil, SettingsList([
            SettingsRow(title: "Bot access", caption: Self.accessCaption, accessory: accessPopup),
            hostRow,
            SettingsRow(title: "Bots may write first", caption: Self.writeCaption, accessory: writeSwitch),
            SettingsRow(title: "Your name", caption: "What bots call you. Other people’s names are set for their iPhone, in Settings › Mobile.", accessory: nameField),
            SettingsRow(title: "Your picture", caption: "Shown next to your messages in the chats.", leading: pictureView, accessory: choose),
        ]))
        page.addSection("Bots and channels", list)
        for (b, action) in [(newBotButton, #selector(newBot(_:))), (newChannelButton, #selector(newChannel(_:)))] {
            b.target = self
            b.action = action
            b.setContentHuggingPriority(.required, for: .horizontal)
        }
        let buttons = NSStackView(views: [newChannelButton, newBotButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        page.addSection(nil, SettingsList([SettingsRow(title: "Another one to chat with", accessory: buttons)]))
        bots.observe { [weak self] in self?.refresh() }
        refresh()
    }

    func refresh() {
        let access = BotAccess.allCases.firstIndex(of: manager.workspace.settings.botAccess) ?? 0
        if accessPopup.indexOfSelectedItem != access { accessPopup.selectItem(at: access) }
        writeSwitch.state = manager.workspace.settings.botsTell ? .on : .off
        if nameField.currentEditor() == nil { nameField.stringValue = bots.store.state.myName ?? "" }
        pictureView.image = BotPictures.me(bots.store, size: Self.iconSize)
        newChannelButton.isHidden = bots.bots.isEmpty
        let places = bots.places
        hostRow.isHidden = places.count < 2
        hostPopup.removeAllItems()
        for p in places { hostPopup.menu?.addItem(Self.item(p.name, p.host)) }
        hostPopup.selectItem(at: places.firstIndex { $0.host == manager.workspace.settings.botHost } ?? 0)
        let items = bots.bots.map { b in
            // An agent of its own stays where it is.
            var at = b.connection != nil ? [] : places.map { Place(host: $0.host, name: $0.name, fits: bots.agents(on: $0.host).contains(b.agent)) }
            // One it can't run on now stays named until another is chosen.
            if b.connection == nil, !at.contains(where: { $0.host == b.host }) { at.append(Place(host: b.host, name: b.host.map(manager.serverName) ?? "This Mac", fits: true)) }
            return Item(id: b.id, title: b.name, caption: bots.describe(b), picture: BotPictures.picture(b), host: b.host, places: at.count > 1 ? at : [])
        }
            + bots.channels.map { c in
                let names = bots.bots.filter { c.members.contains($0.id) }.map(\.name)
                return Item(id: c.id, title: "#\(c.name)", caption: names.isEmpty ? "No bots" : names.joined(separator: ", "))
            }
        guard items != shown else { return }
        shown = items
        list.setRows(items.isEmpty ? [emptyRow] : items.map(row))
    }

    private func row(_ item: Item) -> SettingsRow {
        let edit = QuietButton(title: "Edit", target: self, action: #selector(editClicked(_:)))
        edit.identifier = NSUserInterfaceItemIdentifier(item.id.uuidString)
        edit.setAccessibilityLabel("Edit \(item.title)")
        let image = item.picture.map { _ in BotPictures.image(bots.bot(item.id), bots.store, size: Self.iconSize) }
            ?? NSImage(systemSymbolName: "number", accessibilityDescription: nil)
        guard !item.places.isEmpty else { return SettingsRow(title: item.title, caption: item.caption, leading: Self.icon(image), accessory: edit) }
        let place = NSPopUpButton(frame: .zero, pullsDown: false)
        place.autoenablesItems = false
        for p in item.places {
            let i = Self.item(p.name, p.host)
            i.isEnabled = p.fits || p.host == item.host
            place.menu?.addItem(i)
        }
        place.selectItem(at: item.places.firstIndex { $0.host == item.host } ?? 0)
        place.identifier = edit.identifier
        place.target = self
        place.action = #selector(placeChanged(_:))
        place.controlSize = .small
        place.font = NSFont.systemFont(ofSize: NSFont.systemFontSize(for: .small))
        place.setAccessibilityLabel("\(item.title) runs on")
        let both = NSStackView(views: [place, edit])
        both.spacing = 8
        for v in [place, edit] { v.setContentHuggingPriority(.required, for: .horizontal) }
        both.setHuggingPriority(.required, for: .horizontal)
        return SettingsRow(title: item.title, caption: item.caption, leading: Self.icon(image), accessory: both)
    }

    private static func item(_ title: String, _ host: UUID?) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.representedObject = host
        return i
    }

    private static func icon(_ image: NSImage?) -> NSImageView {
        let v = NSImageView()
        v.image = image
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([v.widthAnchor.constraint(equalToConstant: iconSize), v.heightAnchor.constraint(equalToConstant: iconSize)])
        return v
    }

    // MARK: Actions

    @objc func accessChanged(_ sender: NSPopUpButton) { manager.setBotAccess(BotAccess.allCases[max(0, sender.indexOfSelectedItem)]) }
    @objc func hostChanged(_ sender: NSPopUpButton) { manager.setBotHost(sender.selectedItem?.representedObject as? UUID) }

    @objc func placeChanged(_ sender: NSPopUpButton) {
        guard let id = (sender.identifier?.rawValue).flatMap(UUID.init), let bot = bots.bot(id) else { return }
        let host = sender.selectedItem?.representedObject as? UUID
        guard host != bot.host else { return }
        // A folder of the user's is a different one there: chosen in the form.
        if bot.directory != nil {
            shown = nil
            refresh()
            return editing.edit(room: id, place: .some(host))
        }
        do { try bots.move(id, to: host) } catch {
            shown = nil
            refresh()
            Presenter.tell("Couldn’t move \(bot.name)", error.localizedDescription, on: page.sheetWindow)
        }
    }

    @objc func nameChanged(_ sender: Any?) { bots.setMyName(nameField.stringValue) }
    @objc func choosePicture(_ sender: Any?) { MyPicture.choose(bots, on: page.sheetWindow) }
    @objc func newBot(_ sender: Any?) { editing.newBot() }
    @objc func newChannel(_ sender: Any?) { editing.newChannel() }
    @objc func editClicked(_ sender: NSButton) { (sender.identifier?.rawValue).flatMap(UUID.init).map { editing.edit(room: $0) } }
}
