import CorralWire
import Dispatch
import Foundation

/// Whose triggers a `TriggerRunner` sets off. Asked on the runner's queue.
public protocol TriggerOwner: AnyObject {
    /// Those it is to set off, also ones that are off.
    var triggers: [BotTrigger] { get }
    func edit(trigger id: UUID, _ body: (inout BotTrigger) -> Void)
    /// It went off; nothing happens while its bot is still at the last time.
    func setOff(_ t: BotTrigger, data: String?)
    func isPending(_ t: BotTrigger) -> Bool
    /// In a turn, in which it may write files.
    func isAtWork(_ bot: UUID) -> Bool
    /// Its command failed (said once).
    func failed(_ t: BotTrigger, _ why: String)
    func calendar(_ t: BotTrigger) -> Calendar
    /// `~` in a watched path.
    var home: String { get }
    var commandEnvironment: [String: String] { get }
}

/// Sets off triggers: one timer for the next one due, a file watch for each that has a file. What came due while
/// it didn't run, or the machine slept, happens once. Runs in the app (bots on the Mac) and in the session server.
public final class TriggerRunner: @unchecked Sendable {
    private unowned let owner: TriggerOwner
    private let queue: DispatchQueue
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
    /// Changes this close together are one.
    public static var quiet: TimeInterval = 3
    /// A file that keeps changing sets it off this often.
    public static var gap: TimeInterval = 60
    /// A file that changes this soon after the bot's own turn was its own doing.
    public static var ownChange: TimeInterval = 5

    public init(_ owner: TriggerOwner, queue: DispatchQueue) {
        self.owner = owner
        self.queue = queue
    }

    public func start() {
        started = true
        refresh()
    }

    public func stop() {
        started = false
        timer?.cancel()
        timer = nil
        watches.values.forEach { $0.pending?.cancel() }
        watches = [:]
    }

    /// After every change of a trigger: what is due next, and the files to watch.
    public func refresh() {
        guard started else { return }
        timer?.cancel()
        timer = nil
        // The clock was set back: it counts from now, not from a time to come.
        for t in owner.triggers where t.last > Date() { owner.edit(trigger: t.id) { $0.last = Date() } }
        let all = owner.triggers, on = all.filter(\.on)
        if let next = on.compactMap({ $0.due(owner.calendar($0)) }).min() {
            let t = DispatchSource.makeTimerSource(queue: queue)
            // The wall clock: it goes on while the machine sleeps.
            t.schedule(wallDeadline: .now() + max(0.05, next.timeIntervalSinceNow), leeway: .milliseconds(500))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume()
            timer = t
        }
        var files: [UUID: String] = [:]
        for t in on { if case .file(let path) = t.when { files[t.id] = PiPaths.canonical(expanded(path)) } }
        for (id, w) in watches where files[id] != w.path {
            w.pending?.cancel()
            watches[id] = nil
        }
        for (id, path) in files where watches[id] == nil {
            let (root, watcher) = watch(id, path)
            watches[id] = Watch(path: path, root: root, watcher: watcher)
        }
        failing.formIntersection(all.map(\.id))
        let bots = Set(all.map(\.bot))
        ended = ended.filter { bots.contains($0.key) }
    }

    private func expanded(_ path: String) -> String {
        path == "~" ? owner.home : path.hasPrefix("~/") ? owner.home + path.dropFirst() : path
    }

    public func tick(now: Date = Date()) {
        for t in owner.triggers {
            guard let due = t.due(owner.calendar(t)), due <= now else { continue }
            owner.edit(trigger: t.id) { $0.last = now }
            if case .output(let command, _) = t.when { look(t, command) } else { owner.setOff(t, data: nil) }
        }
        refresh()
    }

    public func turnEnded(_ bot: UUID) { ended[bot] = Date() }

    private func trigger(_ id: UUID) -> BotTrigger? { owner.triggers.first { $0.id == id } }

    // MARK: Files

    private static func nearest(_ path: String) -> String {
        var root = path
        while root != "/", !FileManager.default.fileExists(atPath: root) { root = (root as NSString).deletingLastPathComponent }
        return root
    }

    /// The path itself keeps reporting when its file is replaced.
    private func watch(_ id: UUID, _ path: String) -> (String, FSWatcher) {
        let root = Self.nearest(path)
        return (root, FSWatcher(paths: [root], latency: 0.5, queue: queue, deep: root == path) { [weak self] paths in self?.changed(id, paths) })
    }

    private func changed(_ id: UUID, _ paths: [String]) {
        guard let w = watches[id], let t = trigger(id) else { return }
        var ours = paths.filter { ($0 == w.path || $0.hasPrefix(w.path + "/")) && !$0.hasSuffix("/.DS_Store") }
        // There now, or nearer (no need to hear of all that happens above it), or gone: awaited from above.
        if Self.nearest(w.path) != w.root {
            (watches[id]!.root, watches[id]!.watcher) = watch(id, w.path)
            if ours.isEmpty, watches[id]!.root == w.path { ours = [w.path] }
        }
        // Written by the bot itself, answering: it would wake itself for ever.
        guard !ours.isEmpty, !owner.isAtWork(t.bot), Date().timeIntervalSince(ended[t.bot] ?? .distantPast) > Self.ownChange else { return }
        for p in ours where !watches[id]!.changed.contains(p) && watches[id]!.changed.count < 50 { watches[id]!.changed.append(p) }
        w.pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.report(id) }
        let now = Date(), since = w.since ?? now, open = t.last.addingTimeInterval(Self.gap)
        watches[id]!.since = since
        watches[id]!.pending = work
        // Once it is quiet, or after `gap` when it never is.
        let at = max(open, min(now.addingTimeInterval(Self.quiet), since.addingTimeInterval(Self.gap)))
        queue.asyncAfter(deadline: .now() + max(0, at.timeIntervalSince(now)), execute: work)
    }

    private func report(_ id: UUID) {
        guard let w = watches[id], let t = trigger(id), t.on else { return }
        watches[id]!.changed = []
        watches[id]!.since = nil
        watches[id]!.pending = nil
        owner.edit(trigger: id) { $0.last = Date() }
        owner.setOff(t, data: w.changed.map { FileManager.default.fileExists(atPath: $0) ? $0 : "\($0) (gone)" }.joined(separator: "\n"))
    }

    // MARK: Commands

    public static func digest(_ s: String) -> String { SHA256Digest.hex(Array(s.utf8)) }

    private func look(_ t: BotTrigger, _ command: String) {
        // Still at the last one, or something else: the next look finds this change.
        guard !owner.isPending(t), !owner.isAtWork(t.bot), looking.insert(t.id).inserted else { return }
        let env = owner.commandEnvironment, queue = queue
        Task.detached { [weak self] in
            let look = await WatchedCommand.run(command, environment: env)
            // Up to 4 MB: not on the queue that draws or pumps terminals.
            let digest: String? = if case .printed(let text) = look { Self.digest(text) } else { nil }
            queue.async { self?.looked(t, look, digest) }
        }
    }

    private func looked(_ t: BotTrigger, _ look: WatchedCommand.Look, _ digest: String?) {
        looking.remove(t.id)
        // Stopped, changed or switched off meanwhile.
        guard started, let now = trigger(t.id), now.on, now.when == t.when else { return }
        switch look {
        case .failed(let why):
            if failing.insert(t.id).inserted { owner.failed(now, "The command of “\(t.name)” failed: \(why).") }
        case .printed(let text):
            failing.remove(t.id)
            guard digest != now.seen else { return }
            owner.edit(trigger: t.id) { $0.seen = digest }
            // The first look only says what there is.
            if now.seen != nil { owner.setOff(now, data: text) }
        }
    }
}
