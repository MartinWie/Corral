import AppKit
import CorralCore
import CryptoKit

/// Sets off the bots' triggers while Corral runs: one timer for the next one due, a file watch for each that
/// has a file. What came due while Corral was closed or the Mac slept happens once.
final class BotTriggers {
    unowned let bots: BotManager
    private var store: BotStore { bots.store }
    private var timer: DispatchSourceTimer?
    private struct Watch {
        var path: String
        /// What is watched: the file, or the nearest folder above it while it isn't there.
        var root: String
        var watcher: FSWatcher
        /// The first change not told yet.
        var since: Date?
        /// Files changed since it last went off, to be told of together.
        var changed: [String] = []
        var pending: DispatchWorkItem?
    }
    private var watches: [UUID: Watch] = [:]
    /// Commands running now.
    private var looking: Set<UUID> = []
    /// Commands that failed at the last look: said once.
    private var failing: Set<UUID> = []
    /// When each bot's last turn ended: a watched file it wrote itself reports a moment later.
    private var ended: [UUID: Date] = [:]
    private var started = false
    private var clocks: [NSObjectProtocol] = []
    /// Changes this close together are one.
    static var quiet: TimeInterval = 3
    /// A file that keeps changing sets it off this often.
    static var gap: TimeInterval = 60
    static let ownChange: TimeInterval = 5

    init(_ bots: BotManager) { self.bots = bots }

    deinit { clocks.forEach(NotificationCenter.default.removeObserver) }

    func start() {
        started = true
        clocks = [.NSSystemTimeZoneDidChange, .NSSystemClockDidChange].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
        refresh()
    }

    /// After every change of a trigger: what is due next, and the files to watch.
    func refresh() {
        guard started else { return }
        timer?.cancel()
        timer = nil
        // The clock was set back: it counts from now, not from a time to come.
        for t in store.state.triggers where t.last > Date() { edit(t.id) { $0.last = Date() } }
        let on = store.state.triggers.filter(\.on)
        if let next = on.compactMap({ $0.due() }).min() {
            let t = DispatchSource.makeTimerSource(queue: .main)
            // The wall clock: it goes on while the Mac sleeps.
            t.schedule(wallDeadline: .now() + max(0.05, next.timeIntervalSinceNow), leeway: .milliseconds(500))
            t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
            t.resume()
            timer = t
        }
        var files: [UUID: String] = [:]
        for case let t in on { if case .file(let path) = t.when { files[t.id] = PiPaths.canonical((path as NSString).expandingTildeInPath) } }
        for (id, w) in watches where files[id] != w.path {
            w.pending?.cancel()
            watches[id] = nil
        }
        for (id, path) in files where watches[id] == nil {
            let (root, watcher) = watch(id, path)
            watches[id] = Watch(path: path, root: root, watcher: watcher)
        }
        let known = Set(store.state.triggers.map(\.id))
        failing.formIntersection(known)
        ended = ended.filter { bots.bot($0.key) != nil }
    }

    func tick(now: Date = Date()) {
        for t in store.state.triggers {
            guard let due = t.due(), due <= now else { continue }
            edit(t.id) { $0.last = now }
            if case .output(let command, _) = t.when { look(t, command) } else { bots.setOff(t) }
        }
        refresh()
    }

    private func edit(_ id: UUID, _ body: (inout BotTrigger) -> Void) {
        store.change { s in if let i = s.triggers.firstIndex(where: { $0.id == id }) { body(&s.triggers[i]) } }
    }

    func turnEnded(_ bot: UUID) { ended[bot] = Date() }

    // MARK: Files

    /// The path itself keeps reporting when its file is replaced.
    private func watch(_ id: UUID, _ path: String) -> (String, FSWatcher) {
        var root = path
        while root != "/", !FileManager.default.fileExists(atPath: root) { root = (root as NSString).deletingLastPathComponent }
        return (root, FSWatcher(paths: [root], latency: 0.5) { [weak self] paths in
            MainActor.assumeIsolated { self?.changed(id, paths) }
        })
    }

    private func changed(_ id: UUID, _ paths: [String]) {
        guard let w = watches[id], let t = store.state.triggers.first(where: { $0.id == id }) else { return }
        // There now, or nearer: no need to hear of all that happens above it.
        if w.root != w.path, FileManager.default.fileExists(atPath: w.path) { (watches[id]!.root, watches[id]!.watcher) = watch(id, w.path) }
        let ours = paths.filter { ($0 == w.path || $0.hasPrefix(w.path + "/")) && !$0.hasSuffix("/.DS_Store") }
        // Written by the bot itself, answering: it would wake itself for ever.
        guard !ours.isEmpty, !bots.isAtWork(t.bot), Date().timeIntervalSince(ended[t.bot] ?? .distantPast) > Self.ownChange else { return }
        for p in ours where !watches[id]!.changed.contains(p) && watches[id]!.changed.count < 50 { watches[id]!.changed.append(p) }
        w.pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.report(id) }
        let now = Date(), since = w.since ?? now, open = t.last.addingTimeInterval(Self.gap)
        watches[id]!.since = since
        watches[id]!.pending = work
        // Once it is quiet, or after `gap` when it never is.
        let at = max(open, min(now.addingTimeInterval(Self.quiet), since.addingTimeInterval(Self.gap)))
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, at.timeIntervalSince(now)), execute: work)
    }

    private func report(_ id: UUID) {
        guard let w = watches[id], let t = store.state.triggers.first(where: { $0.id == id }), t.on else { return }
        watches[id]!.changed = []
        watches[id]!.since = nil
        watches[id]!.pending = nil
        edit(id) { $0.last = Date() }
        bots.setOff(t, data: w.changed.map { FileManager.default.fileExists(atPath: $0) ? $0 : "\($0) (gone)" }.joined(separator: "\n"))
    }

    // MARK: Commands

    static func digest(_ s: String) -> String { SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func look(_ t: BotTrigger, _ command: String) {
        // Still at the last one: that change is told first, the next look finds this one.
        guard !bots.isPending(t), looking.insert(t.id).inserted else { return }
        let env = ProcessInfo.processInfo.environment.merging(["PATH": ShellEnvironment.value("PATH") ?? ""]) { $1.isEmpty ? $0 : $1 }
        Task { @MainActor [weak self] in
            let look = await WatchedCommand.run(command, environment: env)
            guard let self else { return }
            self.looking.remove(t.id)
            // Changed or switched off meanwhile.
            guard let now = self.store.state.triggers.first(where: { $0.id == t.id }), now.on, now.when == t.when else { return }
            switch look {
            case .failed(let why):
                if self.failing.insert(t.id).inserted { self.bots.say("The command of “\(t.name)” failed: \(why).", for: now) }
            case .printed(let text):
                self.failing.remove(t.id)
                let digest = Self.digest(text)
                guard digest != now.seen else { return }
                self.edit(t.id) { $0.seen = digest }
                // The first look only says what there is.
                if now.seen != nil { self.bots.setOff(now, data: text) }
            }
        }
    }
}
