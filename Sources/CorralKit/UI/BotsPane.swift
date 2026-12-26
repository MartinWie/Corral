import AppKit
import CorralCore

/// Settings › Bots: what bots may do, the user's picture, and every bot and channel with its form.
@MainActor
final class BotsPane: NSObject {
    let manager: SessionManager
    private var bots: BotManager { manager.bots }
    let page = SettingsPage(title: SettingsPane.bots.title, subtitle: SettingsPane.bots.subtitle)
    let accessPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let pictureView = BotsPane.icon(nil)
    let list = SettingsList([])
    private let emptyRow = SettingsRow(title: "No bots yet")
    let newBotButton = QuietButton(title: "New Bot", kind: .prominent)
    let newChannelButton = QuietButton(title: "New Channel")
    private(set) lazy var editing = BotEditing(bots) { [weak self] in self?.page.sheetWindow }
    /// What the list shows, to rebuild it only when that changed.
    private struct Item: Equatable {
        var id: UUID
        var title: String, caption: String
        /// Nil: a channel.
        var picture: String?, emoji: String?
    }
    private var shown: [Item]?
    static let accessCaption = "What bots may do unless one has its own setting. Full access runs commands and edits "
        + "files without asking; Ask first shows each permission prompt in the chat."
    private static let iconSize: CGFloat = 24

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
        let choose = QuietButton(title: "Choose…", target: self, action: #selector(choosePicture(_:)))
        choose.setAccessibilityLabel("Choose your picture")
        page.addSection(nil, SettingsList([
            SettingsRow(title: "Bot access", caption: Self.accessCaption, accessory: accessPopup),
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
        pictureView.image = BotPictures.me(bots.store, size: Self.iconSize)
        newChannelButton.isHidden = bots.bots.isEmpty
        let items = bots.bots.map { Item(id: $0.id, title: $0.name, caption: bots.describe($0), picture: $0.picture, emoji: $0.emoji) }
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
        let image = item.emoji.map { BotPictures.image(item.picture, .emoji($0), bots.store, size: Self.iconSize) }
            ?? NSImage(systemSymbolName: "number", accessibilityDescription: nil)
        return SettingsRow(title: item.title, caption: item.caption, leading: Self.icon(image), accessory: edit)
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
    @objc func choosePicture(_ sender: Any?) { MyPicture.choose(bots, on: page.sheetWindow) }
    @objc func newBot(_ sender: Any?) { editing.newBot() }
    @objc func newChannel(_ sender: Any?) { editing.newChannel() }
    @objc func editClicked(_ sender: NSButton) { (sender.identifier?.rawValue).flatMap(UUID.init).map { editing.edit(room: $0) } }
}
