import CorralCore
import Foundation

/// What one sandbox has left of what is counted here (`Sandbox`).
struct SandboxUse {
    var notes = Sandbox.notes, pushes = Sandbox.notes, words = Sandbox.words
}

/// The app's side of the rules in `Sandbox`.
extension SessionManager {
    func isSandbox(_ host: UUID?) -> Bool { workspace.settings.isSandbox(host) }

    /// Before the title of a notification about something on `host`: a sandbox's name. nil: it told enough for now.
    func notePrefix(_ host: UUID?, phone: Bool = false) -> String? {
        guard let host, isSandbox(host) else { return "" }
        let told = phone ? sandboxUse[host, default: SandboxUse()].pushes.take() : sandboxUse[host, default: SandboxUse()].notes.take()
        guard told else { return nil }
        return "\(serverName(host)): "
    }

    /// What a bot on `host` wrote, as it goes into the chat: a sandbox's in size, and its files by name only.
    func cut(_ text: String, of host: UUID?) -> String {
        isSandbox(host) ? BotFiles.plain(Sandbox.clip(text, Sandbox.maxText)) : text
    }

    /// What a server says its bots did, as far as it may say so.
    func admitted(_ news: BotWire.News, from host: UUID) -> BotWire.News {
        guard isSandbox(host) else { return news }
        func isTheirs(_ bot: UUID) -> Bool { bots.bot(bot)?.host == host }
        var news = news
        news.runs.removeAll { run in
            // In the name of a message that no trigger left.
            let room = bots.channel(run.room)?.id ?? run.bot
            return !isTheirs(run.bot) || bots.store.messages(room).contains { $0.id == run.id && $0.trigger == nil }
        }
        news.places.removeAll { p in
            !isTheirs(p.bot) || p.session.flatMap { workspace.sessions[$0] }.map { $0.host != host || $0.bot != p.bot } ?? false
        }
        return Sandbox.take(news) { self.sandboxUse[host, default: SandboxUse()].words.take($0) }
    }

    /// The same for an answer that a hook brought.
    func admitted(_ text: String, from host: UUID?) -> String {
        guard let host, isSandbox(host) else { return text }
        return Sandbox.take(text) { self.sandboxUse[host, default: SandboxUse()].words.take($0) }
    }

    /// Before an agent outside a sandbox is told what was said in it. Without anyone to ask: no.
    func warnOfSandbox(_ host: UUID, _ go: @escaping () -> Void) {
        ui?.confirm(title: "Continue outside of \(serverName(host))?",
                    message: "The new session can do more than the sandbox could, and it reads what was written there. Text from a sandbox can trick an agent. Only go on if you trust this conversation.",
                    button: "Continue") { if $0 { go() } }
    }

    /// The question before a bot moves out of a sandbox; nil: nothing to ask. (A connected one brings nothing along.)
    func leavingSandbox(_ bot: Bot?, to host: UUID?) -> (title: String, text: String)? {
        guard let bot, bot.connection == nil, let from = bot.host, from != host, isSandbox(from) else { return nil }
        return ("Move \(bot.name) out of \(serverName(from))?",
                "Its soul, memory and conversations move too, and outside it can do more than the sandbox could. Text from a sandbox can trick an agent. Only go on if you trust what was written there.")
    }
}
