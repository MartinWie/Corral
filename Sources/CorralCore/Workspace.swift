import Foundation

/// Everything the sidebar shows and restores: session records, folders and their order.
/// Pure value type so every tree operation is unit-testable.
public struct Workspace: Codable, Equatable, Sendable {
    public var version = 1
    public var sessions: [UUID: SessionRecord] = [:]
    public var folders: [UUID: Folder] = [:]
    /// Open sessions and folders in sidebar order. Closed sessions are not in the tree.
    public var tree: [TreeItem] = []
    public var selected: UUID?
    /// The bot or channel whose chat is shown while no session is selected.
    public var chat: UUID?
    /// Per agent kind (rawValue): where new sessions of that kind start and which folder they join.
    public var agentDefaults: [String: AgentDefaults] = [:]
    /// App-wide preferences (Settings › General).
    public var settings = AppSettings()
    /// Sessions shown side by side, keyed by the session whose card holds them (session leaves only).
    public private(set) var splits: [UUID: PaneLayout] = [:]
    /// Closed session ids, most recently closed first. Derived (not persisted), kept in step by
    /// close/reopen/forget so the sidebar never sorts every record on a refresh.
    public private(set) var closedOrder: [UUID] = []
    /// Per device ("mac" or a host's id): conversations last active up to then were looked at for
    /// Closed (`addFound`), so one forgotten there comes back only when it's used again.
    public var foundUntil: [String: Date] = [:]
    /// Per device: index keys past `foundUntil` held back because an open session without an id may own
    /// them; looked at again on every look.
    public var foundHeld: [String: [String]] = [:]
    /// Per server: sessions closed here that it hasn't confirmed (it was out of reach).
    public var hostCloses: [String: [UUID]] = [:]
    /// Bots are listed above the sessions, which then sit below device headers even without servers. Not
    /// saved: `BotManager` sets it.
    public var hasBots = false

    public init() {}

    // Every field optional on decode so older state files keep loading after new fields appear.
    enum CodingKeys: String, CodingKey { case version, sessions, folders, tree, selected, chat, agentDefaults, settings, splits, foundUntil, foundHeld, hostCloses }

    public static func == (a: Workspace, b: Workspace) -> Bool {
        a.version == b.version && a.sessions == b.sessions && a.folders == b.folders && a.tree == b.tree
            && a.selected == b.selected && a.chat == b.chat && a.agentDefaults == b.agentDefaults && a.settings == b.settings
            && a.splits == b.splits && a.foundUntil == b.foundUntil
            && a.foundHeld == b.foundHeld && a.hostCloses == b.hostCloses
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        sessions = try c.decodeIfPresent([UUID: SessionRecord].self, forKey: .sessions) ?? [:]
        for (id, record) in sessions where record.requiresCodexMigration {
            sessions[id]?.agent = .codex
        }
        folders = try c.decodeIfPresent([UUID: Folder].self, forKey: .folders) ?? [:]
        tree = try c.decodeIfPresent([TreeItem].self, forKey: .tree) ?? []
        selected = try c.decodeIfPresent(UUID.self, forKey: .selected)
        chat = try? c.decodeIfPresent(UUID.self, forKey: .chat)
        agentDefaults = try c.decodeIfPresent([String: AgentDefaults].self, forKey: .agentDefaults) ?? [:]
        settings = try c.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
        splits = (try? c.decodeIfPresent([UUID: PaneLayout].self, forKey: .splits)) ?? [:]
        foundUntil = (try? c.decodeIfPresent([String: Date].self, forKey: .foundUntil)) ?? [:]
        foundHeld = (try? c.decodeIfPresent([String: [String]].self, forKey: .foundHeld)) ?? [:]
        hostCloses = (try? c.decodeIfPresent([String: [UUID]].self, forKey: .hostCloses)) ?? [:]
        rebuildClosedOrder()
    }

    /// Replaces the side-by-side layouts (single sessions dropped).
    public mutating func setSplits(_ all: [UUID: PaneLayout]) {
        splits = all.filter { $0.value.isSplit }
    }

    /// Side-by-side layouts reduced to open sessions, keyed by a session still in them (state from an
    /// older run: some may have been closed or forgotten since).
    public var openSplits: [UUID: PaneLayout] {
        var out: [UUID: PaneLayout] = [:]
        for (owner, layout) in splits {
            guard let kept = layout.filtered({ sessions[$0] != nil && sessions[$0]?.closedAt == nil }), kept.isSplit,
                  let key = kept.contains(owner) ? owner : kept.leaves.first else { continue }
            out[key] = kept
        }
        return out
    }

    /// Takes a session out of any side-by-side layout (it closes or is forgotten).
    mutating func leaveSplits(_ id: UUID) {
        for (owner, layout) in splits where layout.contains(id) {
            splits[owner] = nil
            let rest = layout.removing(id)
            if let rest, rest.isSplit, let key = owner == id ? rest.leaves.first : owner { splits[key] = rest }
        }
    }

    mutating func rebuildClosedOrder() {
        closedOrder = sessions.values.filter { $0.closedAt != nil }
            .sorted { ($0.closedAt ?? .distantPast) > ($1.closedAt ?? .distantPast) }
            .map(\.id)
    }

    public func defaults(for agent: AgentKind) -> AgentDefaults {
        agentDefaults[agent.rawValue] ?? AgentDefaults()
    }

    public mutating func setDefaults(_ d: AgentDefaults, for agent: AgentKind) {
        agentDefaults[agent.rawValue] = d.isEmpty ? nil : d
    }

    /// Where a new session goes and where it starts.
    /// Folder: explicit choice > the agent's default folder > next to the selected session.
    /// Directory: explicit > folder's directory > the agent's default directory > current session's > home.
    public func placement(for agent: AgentKind, folder explicit: UUID??, cwd: String?,
                          currentDirectory: String?, home: String) -> (folder: UUID?, index: Int?, directory: String) {
        var folder: UUID?
        var index: Int?
        if let explicit {
            folder = explicit
        } else if let f = defaults(for: agent).folder, folders[f] != nil, contains(f) {
            folder = f
        } else if let sel = selected, let parent = parent(of: sel) {
            folder = parent
            index = children(of: parent).firstIndex { $0.id == sel }.map { $0 + 1 }
        }
        let dir = cwd ?? directory(forFolder: folder) ?? defaults(for: agent).directory ?? currentDirectory ?? home
        return (folder, index, dir)
    }

    // MARK: Queries

    /// Open sessions in sidebar order (depth first), used for Cmd+1..9 and next/previous.
    public var openSessionsInOrder: [UUID] {
        var out: [UUID] = []
        func walk(_ items: [TreeItem]) {
            for item in items {
                switch item {
                case .session(let id): out.append(id)
                case .folder(_, let children): walk(children)
                }
            }
        }
        walk(displayTree)
        return out
    }

    /// The sidebar's sessions: a bot's shows as its chat, so neither it nor a folder of only such is listed.
    public func listed(_ items: [TreeItem]) -> [TreeItem] {
        items.compactMap { item in
            switch item {
            case .session(let id): return isListed(id) ? item : nil
            case .folder(let id, let children):
                let kept = listed(children)
                return kept.isEmpty && !children.isEmpty ? nil : .folder(id, kept)
            }
        }
    }

    public var listedSessionsInOrder: [UUID] { openSessionsInOrder.filter(isListed) }

    /// Not a bot's. Read in place: `sessions[id]?.bot` copies the whole record, for every session on each status change.
    private func isListed(_ id: UUID) -> Bool { sessions.index(forKey: id).map { sessions.values[$0].bot == nil } ?? true }

    /// Open sessions as the sidebar shows them: sessions inside collapsed folders are skipped.
    /// Cmd+1…9 count these, so the number always matches a visible row.
    public var visibleSessionsInOrder: [UUID] {
        var out: [UUID] = []
        func walk(_ items: [TreeItem]) {
            for item in items {
                switch item {
                case .session(let id): if isListed(id) { out.append(id) }
                case .folder(let id, let children): if folders[id]?.expanded ?? true { walk(children) }
                }
            }
        }
        if let devices {
            let byDevice = Dictionary(grouping: tree) { device($0) }
            for d in devices where !settings.collapsedDevices.contains(Self.deviceKey(d)) { walk(byDevice[d] ?? []) }
        } else {
            walk(tree)
        }
        return out
    }

    public var closedSessions: [SessionRecord] { closedOrder.compactMap { sessions[$0] } }

    /// Closed sessions `keep` lets go: past the newest `count`, or closed more than `days` days before `now`.
    public func pastKeeping(_ keep: KeepClosed, now: Date = Date()) -> [UUID] {
        let cutoff = keep.days.map { now.addingTimeInterval(-Double(max(0, $0)) * 86_400) }
        // A bot's sessions stay with its chat and don't count.
        return closedOrder.filter { sessions[$0]?.bot == nil }.enumerated().compactMap { i, id in
            let old = cutoff.map { (sessions[id]?.closedAt ?? now) < $0 } ?? false
            let over = keep.count.map { i >= max(0, $0) } ?? false
            return old || over ? id : nil
        }
    }

    /// Whether a session closed at `closedAt` would stay under `keep` (found conversations that wouldn't
    /// are never added: forgotten at once, they'd come back on every look).
    public func wouldKeep(closedAt: Date, _ keep: KeepClosed, now: Date = Date()) -> Bool {
        if let n = keep.days, closedAt < now.addingTimeInterval(-Double(max(0, n)) * 86_400) { return false }
        guard let n = keep.count else { return true }
        guard n > 0 else { return false }
        guard closedOrder.count >= n, let nth = sessions[closedOrder[n - 1]]?.closedAt else { return true }
        return closedAt > nth
    }

    public var closedCount: Int { closedOrder.count }

    /// The `limit` most recently closed sessions of each device, newest first, and how many each has.
    public func recentlyClosed(perDevice limit: Int) -> (records: [SessionRecord], counts: [UUID?: Int]) {
        var counts: [UUID?: Int] = [:], out: [SessionRecord] = []
        for id in closedOrder {
            // A bot's sessions come back with its chat, not from here.
            guard let r = sessions[id], r.bot == nil else { continue }
            counts[r.host, default: 0] += 1
            if counts[r.host]! <= limit { out.append(r) }
        }
        return (out, counts)
    }

    public func children(of folder: UUID?) -> [TreeItem] {
        guard let folder else { return tree }
        return Self.find(folder, in: tree).flatMap { item -> [TreeItem]? in
            if case .folder(_, let c) = item { return c }
            return nil
        } ?? []
    }

    /// Folder that directly contains `id`, nil for the root. Returns `.none` when `id` is not in the tree.
    public func parent(of id: UUID) -> UUID?? {
        func walk(_ items: [TreeItem], parent: UUID?) -> UUID?? {
            for item in items {
                if item.id == id { return .some(parent) }
                if case .folder(let fid, let c) = item, let hit = walk(c, parent: fid) { return hit }
            }
            return nil
        }
        return walk(tree, parent: nil)
    }

    public func contains(_ id: UUID) -> Bool { parent(of: id) != nil }

    /// Default directory for a new session created in `folder` (walks up to the nearest folder that has one).
    public func directory(forFolder folder: UUID?) -> String? {
        var current = folder
        while let fid = current {
            if let dir = folders[fid]?.directory { return dir }
            current = parent(of: fid) ?? nil
        }
        return nil
    }

    // MARK: Mutations

    public mutating func addSession(_ record: SessionRecord, in folder: UUID? = nil, at index: Int? = nil) {
        sessions[record.id] = record
        // A folder of another device: the top level of its own.
        if let folder, let f = folders[folder], f.host != record.host, devices != nil {
            return insert(.session(record.id), into: nil, at: nil)
        }
        insert(.session(record.id), into: folder, at: index)
    }

    public mutating func addFolder(_ folder: Folder, in parent: UUID? = nil, at index: Int? = nil) {
        folders[folder.id] = folder
        insert(.folder(folder.id, []), into: parent, at: index)
    }

    /// Moves an item to `parent` at `index` (index counted in the destination before the move,
    /// as NSOutlineView reports it). Returns false for invalid moves such as a folder into itself.
    @discardableResult
    public mutating func move(_ id: UUID, to parent: UUID?, at index: Int?) -> Bool {
        guard let item = Self.find(id, in: tree) else { return false }
        if let parent {
            if parent == id { return false }
            if item.isFolder, Self.find(parent, in: [item]) != nil { return false }
            guard let f = folders[parent] else { return false }
            if f.host != device(item), devices != nil { return false }
        }
        var adjusted = index
        if let index, let current = self.parent(of: id), current == parent,
           let from = children(of: parent).firstIndex(where: { $0.id == id }), from < index {
            adjusted = index - 1
        }
        tree = Self.remove(id, from: tree).items
        insert(item, into: parent, at: adjusted)
        return true
    }

    /// Takes a session out of the tree and remembers its folder; the record stays for search and reopen.
    public mutating func close(_ id: UUID, at date: Date = Date()) {
        guard var record = sessions[id], record.closedAt == nil else { return }
        record.lastFolder = parent(of: id) ?? nil
        record.closedAt = date
        sessions[id] = record
        closedOrder.removeAll { $0 == id }
        closedOrder.insert(id, at: 0)
        tree = Self.remove(id, from: tree).items
        if selected == id { selected = nil }
        leaveSplits(id)
    }

    /// Conversations found outside Corral, listed in Closed by when each was last active.
    public mutating func addFound(_ records: [SessionRecord]) {
        let new = records.filter { sessions[$0.id] == nil && $0.closedAt != nil }
        guard !new.isEmpty else { return }
        for r in new { sessions[r.id] = r }
        rebuildClosedOrder()
    }

    public mutating func reopen(_ id: UUID, in folder: UUID?? = nil, at index: Int? = nil) {
        guard var record = sessions[id], record.closedAt != nil else { return }
        record.closedAt = nil
        record.lastActiveAt = Date()
        sessions[id] = record
        closedOrder.removeAll { $0 == id }
        var target: UUID? = record.lastFolder
        if let folder { target = folder }
        if let t = target, folders[t] == nil || !contains(t) { target = nil }
        var index = index
        if let t = target, folders[t]?.host != record.host, devices != nil { (target, index) = (nil, nil) }
        insert(.session(id), into: target, at: index)
    }

    /// Takes the name the agent has for a session's conversation ("" for none). The first one only
    /// records it (a name the user gave stays); a new name after that is a rename inside the agent
    /// and replaces the user's own: the latest rename wins, unless `keepsCustomName` (not a rename).
    /// Returns whether the record changed.
    @discardableResult
    public mutating func setAgentName(_ name: String, for id: UUID, keepsCustomName: Bool = false) -> Bool {
        guard var r = sessions[id], r.agentName != name else { return false }
        if r.agentName != nil, !name.isEmpty, !keepsCustomName { r.customName = nil }
        r.agentName = name
        sessions[id] = r
        return true
    }

    /// Forgets a closed session entirely (transcripts on disk are untouched).
    public mutating func forget(_ id: UUID) {
        tree = Self.remove(id, from: tree).items
        leaveSplits(id)
        sessions[id] = nil
        closedOrder.removeAll { $0 == id }
        if selected == id { selected = nil }
    }

    /// Deletes a folder; its children move up to the folder's position.
    public mutating func deleteFolder(_ id: UUID) {
        guard let item = Self.find(id, in: tree), case .folder(_, let children) = item,
              let parentId = parent(of: id) else { return }
        let index = self.children(of: parentId).firstIndex(where: { $0.id == id }) ?? 0
        tree = Self.remove(id, from: tree).items
        for (offset, child) in children.enumerated() {
            insert(child, into: parentId, at: index + offset)
        }
        folders[id] = nil
        for (key, d) in agentDefaults where d.folder == id {
            agentDefaults[key]?.folder = nil
            if agentDefaults[key]?.isEmpty == true { agentDefaults[key] = nil }
        }
        for key in sessions.keys where sessions[key]?.lastFolder == id {
            sessions[key]?.lastFolder = parentId
        }
    }

    /// Drops records whose sessions are neither open nor closed-and-remembered (defensive cleanup).
    public mutating func repair() {
        let open = Set(openSessionsInOrder)
        for (id, record) in sessions {
            if record.closedAt == nil && !open.contains(id) {
                sessions[id]?.closedAt = record.lastActiveAt
            } else if record.closedAt != nil && open.contains(id) {
                // In the tree wins: it would be spawned at launch and again on reopen otherwise.
                sessions[id]?.closedAt = nil
            }
        }
        func prune(_ items: [TreeItem]) -> [TreeItem] {
            items.compactMap { item in
                switch item {
                case .session(let id): return sessions[id] == nil ? nil : item
                case .folder(let id, let c): return folders[id] == nil ? nil : .folder(id, prune(c))
                }
            }
        }
        tree = prune(tree)
        if let s = selected, !open.contains(s) { selected = nil }
        rebuildClosedOrder()
    }

    // MARK: Tree helpers

    private mutating func insert(_ item: TreeItem, into parent: UUID?, at index: Int?) {
        if let parent, Self.find(parent, in: tree) != nil {
            tree = Self.insert(item, into: parent, at: index, in: tree)
        } else {
            let i = min(max(index ?? tree.count, 0), tree.count)
            tree.insert(item, at: i)
        }
    }

    static func find(_ id: UUID, in items: [TreeItem]) -> TreeItem? {
        for item in items {
            if item.id == id { return item }
            if case .folder(_, let c) = item, let hit = find(id, in: c) { return hit }
        }
        return nil
    }

    static func remove(_ id: UUID, from items: [TreeItem]) -> (items: [TreeItem], removed: TreeItem?) {
        var removed: TreeItem?
        var out: [TreeItem] = []
        for item in items {
            if item.id == id { removed = item; continue }
            if case .folder(let fid, let c) = item {
                let r = remove(id, from: c)
                removed = removed ?? r.removed
                out.append(.folder(fid, r.items))
            } else {
                out.append(item)
            }
        }
        return (out, removed)
    }

    static func insert(_ new: TreeItem, into parent: UUID, at index: Int?, in items: [TreeItem]) -> [TreeItem] {
        items.map { item in
            guard case .folder(let fid, var c) = item else { return item }
            if fid == parent {
                let i = min(max(index ?? c.count, 0), c.count)
                c.insert(new, at: i)
                return .folder(fid, c)
            }
            return .folder(fid, insert(new, into: parent, at: index, in: c))
        }
    }
}

/// Atomic JSON persistence for the workspace.
public struct WorkspaceStore: Sendable {
    public let url: URL

    public init(url: URL = CorralPaths.support.appendingPathComponent("state.json")) {
        self.url = url
    }

    /// Why saved state didn't load. Without a file at all (a new install) there is no problem.
    public enum Problem: Equatable, Sendable {
        /// The file is there but can't be read; it stays as it is.
        case unreadable
        /// Not state this version understands; moved to `backup`.
        case damaged(backup: URL)
    }

    public func load() -> Workspace { read().0 }

    public func read() -> (Workspace, Problem?) {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            let missing = (error as? CocoaError)?.code == .fileReadNoSuchFile
            return (Workspace(), missing ? nil : .unreadable)
        }
        do {
            var ws = try Self.decoder.decode(Workspace.self, from: data)
            ws.repair()
            return (ws, nil)
        } catch {
            Diag.log("Corral: saved state is damaged: \(error)")
            let backup = url.deletingPathExtension().appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
            do { try FileManager.default.moveItem(at: url, to: backup) } catch { return (Workspace(), .unreadable) }
            return (Workspace(), .damaged(backup: backup))
        }
    }

    public func save(_ ws: Workspace) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try Self.encoder.encode(ws)
        try data.write(to: url, options: .atomic)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        // Compact (a quarter smaller, faster to write); sorted keys keep it diffable (`jq .` to read).
        e.outputFormatting = [.sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// A list's element, nil when it can't be decoded: one bad entry doesn't take the rest along.
private struct Kept<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) { value = try? T(from: decoder) }
}

/// Which closed sessions stay listed: at most `count`, closed within `days` (nil: no limit). Both apply.
public struct KeepClosed: Codable, Equatable, Hashable, Sendable {
    public var count: Int?
    public var days: Int?

    public init(count: Int? = nil, days: Int? = nil) {
        self.count = count
        self.days = days
    }

    public static let all = KeepClosed()
    public static func last(_ n: Int) -> KeepClosed { KeepClosed(count: n) }
    public static func days(_ n: Int) -> KeepClosed { KeepClosed(days: n) }
}

public enum CorralPaths {
    public static var support: URL {
        if let override = ProcessInfo.processInfo.environment["CORRAL_SUPPORT_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #if os(Linux)
        // A Linux host's server: XDG's state folder.
        if let state = ProcessInfo.processInfo.environment["XDG_STATE_HOME"], state.hasPrefix("/") {
            return URL(fileURLWithPath: state, isDirectory: true).appendingPathComponent("corral", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/corral", isDirectory: true)
        #else
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Corral", isDirectory: true)
        #endif
    }

    public static var socket: URL { support.appendingPathComponent("corral.sock") }
    /// Requests from the `corral` command (`ControlServer`).
    public static var control: URL { support.appendingPathComponent("control.sock") }
    /// The session server (`corral-server`), when sessions run outside the app.
    public static var server: URL { support.appendingPathComponent("server.sock") }
    public static var index: URL { support.appendingPathComponent("index.sqlite") }
}

/// What `corral spawn` does with what could get around an agent's permission prompts.
public enum SpawnGate: String, Codable, CaseIterable, Sendable {
    case off, ask, allow
}

/// App-wide preferences, stored with the workspace. Every field decodes optionally.
public struct AppSettings: Codable, Equatable, Sendable {
    /// Hold off idle sleep while an agent is working (not while it waits for the user).
    public var keepAwake = false
    /// With `keepAwake`: the display stays on too (no display sleep, screen saver or lock).
    public var keepDisplayOn = false
    public var notifications = NotificationSettings()
    /// Agents whose status hooks the user removed in Settings: the sidebar stops offering them.
    public var hooksRemoved: Set<AgentKind> = []
    /// The `corral` command may start sessions, read them and answer their prompts.
    public var control = false
    /// A session may approve, type into and close any session, not only the ones it started.
    public var controlAll = false
    /// `corral spawn --command` and agent arguments that skip permission prompts.
    public var unrestrictedSpawn = SpawnGate.off
    public var allowRemoteIO = false
    /// What bots may do without asking, unless a bot has its own setting.
    public var botAccess = BotAccess.full
    /// Bots may write to the user first (`corral bot tell`); nil: while iPhones get notifications.
    public var botsWrite: Bool?
    public var botsTell: Bool { botsWrite ?? notifications.push.on }
    /// The server new bots run on; nil: this Mac.
    public var botHost: UUID?
    /// Models per agent (`AgentKind.rawValue`); agents without an entry use `AgentModels.defaults`.
    public var models: [String: AgentModels] = [:]
    /// Text added to the prompt of every session `corral spawn` starts, while `spawnNoteOn`.
    public var spawnNote = AppSettings.defaultSpawnNote
    public var spawnNoteOn = false
    /// `corral stats`: token use and inefficiencies read from transcripts.
    public var measure = false
    /// Minutes after which a finished session started through `corral` is closed; 0 = never.
    public var tidyMinutes = 0
    /// For sessions started through `corral`: notify only when one fails or has waited on the user for `quietWait`.
    public var quietSpawned = false
    /// Repairs of terminals and the sidebar go to Console, and `corral debug` answers.
    public var diagnostics = false
    /// New sessions run in the session server and keep running when Corral quits (off: quitting ends them).
    public var keepSessionsRunning = true
    /// Minutes a closed session stays in the background server for Undo Close; 0 closes it at once.
    public var undoCloseMinutes = 5
    /// The coral in the menu bar while Corral runs.
    public var menuBarIcon = true
    /// Sessions show their application's icon in the sidebar.
    public var appIcons = true
    /// The sidebar sits right of the terminal instead of left (Settings › General).
    public var sidebarOnRight = false
    /// The Dock's icon while Corral is open: nil is its own (`DockIcon`).
    public var appIcon: String?
    /// Quitting with background sessions asks Keep Running / End Sessions; off after "Don't ask again".
    public var askOnQuit = true
    /// Other machines whose session servers Corral connects to (Settings › Servers).
    public var hosts: [RemoteHost] = []
    /// Per host (id): the bundled server build the user chose to skip; opening sessions there stops
    /// asking about it (Settings › Servers still offers the update).
    public var skippedServerBuilds: [String: Int] = [:]
    /// Names of removed servers whose sessions are still listed (host id → name).
    public var formerHosts: [String: String] = [:]
    /// Removed sandboxes: what is left of them here stays untrusted (`isSandbox`).
    public var formerSandboxes: Set<UUID> = []
    /// Settings › Skills › Sources.
    public var skillSources: [SkillSource] = []
    /// Settings › Applications.
    public var applications: [TerminalApp] = TerminalApp.defaults
    private var applicationDefaultsVersion = 2
    /// Programs that come back in their session after a restart when they reported how (OSC 7577).
    public var resumePrograms: [String] = AppSettings.defaultResumePrograms
    /// Gigabytes of each server's conversations copied here (Settings › Sessions); nil: no limit.
    public var mirrorLimitGB: Int?
    public static let defaultResumePrograms = ["nvim", "vim"]
    /// Sidebar device groups folded away (`Workspace.deviceKey`).
    public var collapsedDevices: [String] = []
    /// States the sidebar is narrowed to (`ListState`); empty shows all.
    public var shownStates: [String] = []
    /// Which closed sessions stay listed (and searchable by their last screen); the rest are forgotten.
    public var keepClosed: KeepClosed = .all
    /// Settings › Mobile.
    public var phones: [PairedPhone] = []
    /// iPhones removed while a server was out of reach (host id → phone ids): taken off there when it connects.
    public var phoneRemovals: [String: [UUID]] = [:]
    /// Saved once servers have their own iPhone setting (`RemoteHost.phones`).
    public var phonesPerServer = true

    public static let defaultSpawnNote = "When you are finished, run `~/.local/bin/corral report \"<result in one line>\"` "
        + "(add --fail if you could not do it), then end with a short summary of what you did."

    public init(keepAwake: Bool = false, notifications: NotificationSettings = NotificationSettings()) {
        self.keepAwake = keepAwake
        self.notifications = notifications
    }

    enum CodingKeys: String, CodingKey { case appIcon, keepAwake, keepDisplayOn, notifications, hooksRemoved, control, controlAll, unrestrictedSpawn, allowRemoteIO, botAccess, botsWrite, botHost, models, spawnNote, spawnNoteOn, measure, tidyMinutes, quietSpawned, diagnostics, keepSessionsRunning = "backgroundSessions", undoCloseMinutes, menuBarIcon, appIcons, sidebarOnRight, askOnQuit, hosts, skippedServerBuilds, collapsedDevices, shownStates, keepClosed, formerHosts, formerSandboxes, skillSources, applications, applicationDefaultsVersion, resumePrograms, mirrorLimitGB, phones, phoneRemovals, phonesPerServer }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? false
        keepDisplayOn = try c.decodeIfPresent(Bool.self, forKey: .keepDisplayOn) ?? false
        notifications = (try? c.decodeIfPresent(NotificationSettings.self, forKey: .notifications)) ?? NotificationSettings()
        hooksRemoved = (try? c.decodeIfPresent(Set<AgentKind>.self, forKey: .hooksRemoved)) ?? []
        control = (try? c.decodeIfPresent(Bool.self, forKey: .control)) ?? false
        allowRemoteIO = (try? c.decode(Bool.self, forKey: .allowRemoteIO)) ?? false
        botAccess = (try? c.decodeIfPresent(BotAccess.self, forKey: .botAccess)) ?? .full
        botsWrite = (try? c.decodeIfPresent(Bool.self, forKey: .botsWrite)) ?? nil
        botHost = (try? c.decodeIfPresent(UUID.self, forKey: .botHost)) ?? nil
        controlAll = (try? c.decodeIfPresent(Bool.self, forKey: .controlAll)) ?? false
        unrestrictedSpawn = (try? c.decodeIfPresent(SpawnGate.self, forKey: .unrestrictedSpawn)) ?? .off
        models = (try? c.decodeIfPresent([String: AgentModels].self, forKey: .models)) ?? [:]
        spawnNote = (try? c.decodeIfPresent(String.self, forKey: .spawnNote)) ?? AppSettings.defaultSpawnNote
        spawnNoteOn = (try? c.decodeIfPresent(Bool.self, forKey: .spawnNoteOn)) ?? false
        measure = (try? c.decodeIfPresent(Bool.self, forKey: .measure)) ?? false
        tidyMinutes = (try? c.decodeIfPresent(Int.self, forKey: .tidyMinutes)) ?? 0
        quietSpawned = (try? c.decodeIfPresent(Bool.self, forKey: .quietSpawned)) ?? false
        diagnostics = (try? c.decodeIfPresent(Bool.self, forKey: .diagnostics)) ?? false
        keepSessionsRunning = (try? c.decodeIfPresent(Bool.self, forKey: .keepSessionsRunning)) ?? true
        undoCloseMinutes = max(0, (try? c.decodeIfPresent(Int.self, forKey: .undoCloseMinutes)) ?? 5)
        menuBarIcon = (try? c.decodeIfPresent(Bool.self, forKey: .menuBarIcon)) ?? true
        appIcons = (try? c.decodeIfPresent(Bool.self, forKey: .appIcons)) ?? true
        sidebarOnRight = (try? c.decodeIfPresent(Bool.self, forKey: .sidebarOnRight)) ?? false
        appIcon = (try? c.decodeIfPresent(String.self, forKey: .appIcon)) ?? nil
        askOnQuit = (try? c.decodeIfPresent(Bool.self, forKey: .askOnQuit)) ?? true
        hosts = (try? c.decodeIfPresent([Kept<RemoteHost>].self, forKey: .hosts))?.compactMap(\.value) ?? []
        skippedServerBuilds = (try? c.decodeIfPresent([String: Int].self, forKey: .skippedServerBuilds)) ?? [:]
        formerHosts = (try? c.decodeIfPresent([String: String].self, forKey: .formerHosts)) ?? [:]
        formerSandboxes = (try? c.decodeIfPresent(Set<UUID>.self, forKey: .formerSandboxes)) ?? []
        skillSources = (try? c.decodeIfPresent([Kept<SkillSource>].self, forKey: .skillSources))?.compactMap(\.value) ?? []
        applications = (try? c.decodeIfPresent([Kept<TerminalApp>].self, forKey: .applications))?.compactMap(\.value) ?? TerminalApp.defaults
        applicationDefaultsVersion = (try? c.decode(Int.self, forKey: .applicationDefaultsVersion)) ?? 1
        if applicationDefaultsVersion < 2 {
            applications = TerminalApp.migratingCodex(in: applications)
            applicationDefaultsVersion = 2
        }
        resumePrograms = (try? c.decodeIfPresent([String].self, forKey: .resumePrograms)) ?? AppSettings.defaultResumePrograms
        mirrorLimitGB = (try? c.decodeIfPresent(Int.self, forKey: .mirrorLimitGB)) ?? nil
        collapsedDevices = (try? c.decodeIfPresent([String].self, forKey: .collapsedDevices)) ?? []
        shownStates = (try? c.decodeIfPresent([String].self, forKey: .shownStates)) ?? []
        keepClosed = (try? c.decodeIfPresent(KeepClosed.self, forKey: .keepClosed)) ?? .all
        phones = (try? c.decodeIfPresent([Kept<PairedPhone>].self, forKey: .phones))?.compactMap(\.value) ?? []
        phoneRemovals = (try? c.decodeIfPresent([String: [UUID]].self, forKey: .phoneRemovals)) ?? [:]
        // Before servers had their own setting, a phone allowed on the local network got it on servers too:
        // they keep that, nothing more.
        if (try? c.decodeIfPresent(Bool.self, forKey: .phonesPerServer)) != true {
            for i in hosts.indices where hosts[i].phones == nil
                && phones.contains(where: { $0.lan && $0.installed.contains(hosts[i].id.uuidString) }) {
                hosts[i].phones = .lan
            }
        }
    }

    /// Also one that was removed.
    public func isSandbox(_ host: UUID?) -> Bool {
        guard let host else { return false }
        return formerSandboxes.contains(host) || hosts.contains { $0.id == host && $0.isSandbox }
    }

    /// The servers that hear of iPhones, and iPhones of them.
    public var phoneHosts: [RemoteHost] { hosts.filter { !$0.isSandbox } }

    /// Bytes of a server's conversations copied here; nil: no limit.
    public func mirrorLimit(_ host: UUID) -> Int64? {
        let limit = mirrorLimitGB.map { Int64($0) << 30 }
        return isSandbox(host) ? min(limit ?? .max, Sandbox.mirrorLimit) : limit
    }

    public func models(for agent: AgentKind) -> AgentModels {
        models[agent.rawValue] ?? .defaults(for: agent)
    }

    /// The model for `name`: a tier's (nil when that slot is empty), any other name as given, and
    /// without a name the agent's standard tier.
    public func model(for agent: AgentKind, named name: String?) -> String? {
        let set = models(for: agent)
        guard let name, !name.isEmpty else { return set.standard.flatMap { set[$0].isEmpty ? nil : set[$0] } }
        guard let tier = ModelTier(rawValue: name.lowercased()) else { return name }
        return set[tier].isEmpty ? nil : set[tier]
    }
}

// MARK: Devices

extension Workspace {
    /// Key of a device in `AppSettings.collapsedDevices`.
    public static func deviceKey(_ device: UUID?) -> String { device?.uuidString ?? "local" }

    /// The sidebar's device groups: this Mac, each saved server, then removed servers still holding open
    /// sessions or folders. Nil while none is saved or used (no groups).
    public var devices: [UUID?]? {
        let saved = settings.hosts.map(\.id)
        // The tree, not every record: Closed keeps growing and this runs per sidebar reload and drag.
        var gone = Set<UUID>()
        func walk(_ items: [TreeItem]) {
            for item in items {
                if let h = device(item), !listed([item]).isEmpty { gone.insert(h) }
                if case .folder(_, let c) = item { walk(c) }
            }
        }
        walk(tree)
        gone.subtract(saved)
        guard !saved.isEmpty || !gone.isEmpty || hasBots else { return nil }
        return [nil] + saved.map(Optional.some) + gone.sorted { $0.uuidString < $1.uuidString }.map(Optional.some)
    }

    /// Where an item runs: a session's host, a folder's (nil: this Mac).
    public func device(_ item: TreeItem) -> UUID? {
        switch item {
        case .session(let id): return sessions[id]?.host
        case .folder(let id, _): return folders[id]?.host
        }
    }

    /// The top level in sidebar order: grouped by device while there are groups.
    public var displayTree: [TreeItem] {
        guard let devices else { return tree }
        let byDevice = Dictionary(grouping: tree) { device($0) }
        return devices.flatMap { byDevice[$0] ?? [] }
    }

    /// Folders hold one device's items: anything in a folder of another device moves to the top level,
    /// after it.
    @discardableResult
    public mutating func keepDevicesApart() -> Bool {
        guard devices != nil else { return false }
        let before = (tree, folders)
        let sessions = sessions, folders = folders
        func device(_ item: TreeItem) -> UUID? {
            switch item {
            case .session(let id): return sessions[id]?.host
            case .folder(let id, _): return folders[id]?.host
            }
        }
        func clean(_ items: [TreeItem], _ d: UUID?, _ out: inout [TreeItem]) -> [TreeItem] {
            items.compactMap { item in
                if device(item) != d { out.append(item); return nil }
                if case .folder(let id, let c) = item { return .folder(id, clean(c, d, &out)) }
                return item
            }
        }
        // A moved-out folder may hold another device's items in turn: again until nothing moves.
        for _ in 0..<8 {
            var next: [TreeItem] = []
            for item in tree {
                guard case .folder(let id, let c) = item else { next.append(item); continue }
                var out: [TreeItem] = []
                next.append(.folder(id, clean(c, folders[id]?.host, &out)))
                next += out
            }
            if next == tree { break }
            tree = next
        }
        return before.0 != tree || before.1 != self.folders
    }
}
