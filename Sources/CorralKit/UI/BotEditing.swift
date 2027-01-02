import AppKit
import CorralCore

/// The sheets that make, change and delete bots and channels, for the main window and Settings.
@MainActor
final class BotEditing {
    let bots: BotManager
    private let window: () -> NSWindow?
    /// A new bot or channel was made.
    var onCreated: ((UUID) -> Void)?

    init(_ bots: BotManager, window: @escaping () -> NSWindow?) {
        self.bots = bots
        self.window = window
    }

    func newBot() {
        let form = BotKindForm(), alert = NSAlert("New bot", "", buttons: ["Continue", "Cancel"])
        alert.accessoryView = form
        Presenter.alert(alert, window()) { [weak self] answer in
            guard answer == .alertFirstButtonReturn else { return }
            // Once this sheet is gone.
            DispatchQueue.main.async { self?.newBot(form.chosen) }
        }
    }

    func newBot(_ kind: BotConnection.Kind?) {
        if let kind { return edit(ConnectedBotEditor(bots, bot: nil, kind: kind), title: "New \(kind.displayName) bot", exists: false) }
        guard !bots.places.isEmpty else {
            return Presenter.tell("No agent installed", "Bots run on Claude Code, Codex, OpenCode or PI. Install one first.", on: window())
        }
        edit(BotEditor(bots, bot: nil), title: "New bot", exists: false)
    }

    func newChannel() {
        guard !bots.bots.isEmpty else { return newBot() }
        edit(BotChannelEditor(bots, channel: nil), title: "New channel", exists: false)
    }

    /// `place`: where the bot is to run, chosen already.
    func edit(room: UUID, place: UUID?? = nil) {
        if let bot = bots.bot(room), let kind = bot.connection?.kind {
            edit(ConnectedBotEditor(bots, bot: bot, kind: kind), title: "Edit \(bot.name)", exists: true)
        } else if let bot = bots.bot(room) {
            let form = BotEditor(bots, bot: bot)
            if let place { form.choose(place: place) }
            edit(form, title: "Edit \(bot.name)", exists: true)
        } else if let channel = bots.channel(room) {
            edit(BotChannelEditor(bots, channel: channel), title: "Edit #\(channel.name)", exists: true)
        }
    }

    private func edit(_ form: BotForm, title: String, note: String = "", exists: Bool) {
        let alert = NSAlert(title, note, buttons: [exists ? "Save" : "Create", "Cancel"] + (exists ? ["Delete…"] : []))
        alert.accessoryView = form
        let connected = form as? ConnectedBotEditor
        alert.window.initialFirstResponder = (form as? BotEditor)?.name ?? connected?.name ?? (form as? BotChannelEditor)?.name
        Presenter.alert(alert, window()) { [weak self] answer in
            // Not before it is saved: what is chosen for its settings goes with the look.
            var stays = false
            defer { if !stays { connected?.close() } }
            guard let self, let id = (form as? BotEditor)?.bot.id ?? connected?.bot.id ?? (form as? BotChannelEditor)?.channel.id else { return }
            switch answer {
            case .alertFirstButtonReturn:
                if let editor = form as? BotEditor, let ask = editor.leavingSandbox {
                    stays = true
                    form.removeFromSuperview()
                    return DispatchQueue.main.async { self.ask(ask, editor, title: title) }
                }
                let problem = (form as? BotEditor)?.save() ?? connected?.save() ?? (form as? BotChannelEditor)?.save()
                if let problem {
                    // Again with what was typed, once this sheet is gone.
                    stays = true
                    form.removeFromSuperview()
                    return DispatchQueue.main.async { self.edit(form, title: title, note: problem, exists: exists) }
                }
                if !exists { self.onCreated?(id) }
            case .alertThirdButtonReturn:
                DispatchQueue.main.async { self.confirmDelete(id) }
            default: break
            }
        }
    }

    /// Cancel goes back to the form, with what was typed.
    private func ask(_ ask: (title: String, text: String), _ form: BotEditor, title: String) {
        Presenter.alert(NSAlert(ask.title, ask.text, buttons: ["Move", "Cancel"]), window()) { [weak self] r in
            let problem = r == .alertFirstButtonReturn ? form.save() : ""
            guard let problem else { return }
            DispatchQueue.main.async { self?.edit(form, title: title, note: problem, exists: true) }
        }
    }

    func confirmDelete(_ room: UUID) {
        let kept = "Its files and messages move to bots/removed in Corral's folder."
        if let bot = bots.bot(room) {
            let what = bot.connection.map { "The \($0.kind.displayName) itself stays as it is. Its messages here move to bots/removed in Corral's folder." } ?? "Its sessions end. \(kept)"
            Presenter.confirm("Delete \(bot.name)?", what, button: "Delete", destructive: true, on: window()) { [bots] in
                bots.delete(bot: bot.id)
            }
        } else if let channel = bots.channel(room) {
            Presenter.confirm("Delete #\(channel.name)?", "The bots stay. \(kept)", button: "Delete", destructive: true, on: window()) { [bots] in
                bots.delete(channel: channel.id)
            }
        }
    }
}
