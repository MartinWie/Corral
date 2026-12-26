import AppKit
import CorralCore

/// The triggers of the bots on this Mac and of connected agents, while Corral runs. A server sets off those of its bots (`BotServers`).
final class BotTriggers: TriggerOwner {
    unowned let bots: BotManager
    private var store: BotStore { bots.store }
    private lazy var runner = TriggerRunner(self, queue: .main)
    private var clocks: [NSObjectProtocol] = []

    init(_ bots: BotManager) { self.bots = bots }

    deinit { clocks.forEach(NotificationCenter.default.removeObserver) }

    func start() {
        clocks = [.NSSystemTimeZoneDidChange, .NSSystemClockDidChange].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                self?.refresh()
                // Their times are this Mac's.
                self?.bots.servers.changed()
            }
        }
        runner.start()
    }

    func refresh() { runner.refresh() }
    func tick(now: Date = Date()) { runner.tick(now: now) }
    func turnEnded(_ bot: UUID) { runner.turnEnded(bot) }

    var triggers: [BotTrigger] {
        let here = Set(bots.bots.filter { $0.host == nil || $0.connection != nil }.map(\.id))
        return store.state.triggers.filter { here.contains($0.bot) }
    }

    func edit(trigger id: UUID, _ body: (inout BotTrigger) -> Void) {
        store.change { s in if let i = s.triggers.firstIndex(where: { $0.id == id }) { body(&s.triggers[i]) } }
    }

    func setOff(_ t: BotTrigger, data: String?) { bots.setOff(t, data: data) }
    func isPending(_ t: BotTrigger) -> Bool { bots.isPending(t) }
    func isAtWork(_ bot: UUID) -> Bool { bots.isAtWork(bot) }
    func failed(_ t: BotTrigger, _ why: String) { bots.say(why, for: t) }
    func calendar(_ t: BotTrigger) -> Calendar { .current }
    var home: String { NSHomeDirectory() }
    var commandEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.merging(["PATH": ShellEnvironment.value("PATH") ?? ""]) { $1.isEmpty ? $0 : $1 }
    }
}
