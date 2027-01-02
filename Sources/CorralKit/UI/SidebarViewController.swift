import AppKit
import CorralCore

final class SidebarNode: NSObject {
    enum Kind: Hashable {
        case folder(UUID)
        case session(UUID)
        case backgroundHeader
        case background(String)
        case closedHeader
        case closed(UUID)
        /// Open sessions of one device (nil: this Mac), shown once a server is saved.
        case device(UUID?)
        /// Closed sessions of one device, inside Closed.
        case closedDevice(UUID?)
        case botsHeader
        /// A bot's chat or a channel.
        case room(UUID)
        /// The narrowed list's sections (`StateList`), always open.
        case states(StateList.Section)
    }

    let kind: Kind
    var children: [SidebarNode] = []

    init(_ kind: Kind) { self.kind = kind }

    var isHeader: Bool {
        switch kind {
        case .backgroundHeader, .closedHeader, .device, .closedDevice, .botsHeader, .states: return true
        default: return false
        }
    }
}

extension SidebarNode.Kind {
    var isPreview: Bool {
        switch self {
        case .closed, .background: return true
        default: return false
        }
    }

    var isFolder: Bool {
        if case .folder = self { return true }
        return false
    }

    /// Folders and section headers: nodes with a child list.
    var isContainer: Bool {
        switch self {
        case .folder, .backgroundHeader, .closedHeader, .device, .closedDevice, .botsHeader, .states: return true
        default: return false
        }
    }
}

protocol SidebarDelegate: AnyObject {
    func sidebarShowClosed(_ id: UUID)
    func sidebarShowBackground(_ agent: BackgroundAgent)
    func sidebarFocusTerminal()
    func sidebarNewSession(_ agent: AgentKind, folder: UUID)
    func showBots(_ place: BotPlace?, focus: Bool)
    func sidebarEditRoom(_ room: UUID)
    func sidebarDeleteRoom(_ room: UUID)
}

/// Session list: folders and sessions (drag and drop), background agents, recently closed.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
    typealias Kind = SidebarNode.Kind
    /// Children per parent (nil = root), as last handed to the outline.
    typealias Snapshot = [Kind?: [Kind]]

    let manager: SessionManager
    weak var delegate: SidebarDelegate?

    let outline = SidebarOutlineView()
    let scroll = NSScrollView()
    let banner = IntegrationsCard()
    let filterBar = SidebarFilterBar()
    let bottomBar = SidebarBottomBar()
    let topChip = AttentionEdgeChip(direction: .up)
    let bottomChip = AttentionEdgeChip(direction: .down)
    let topFade = EdgeFadeView(top: true)
    let bottomFade = EdgeFadeView(top: false)

    private(set) var nodes: [Kind: SidebarNode] = [:]
    private(set) var roots: [SidebarNode] = []
    private var shown: Snapshot = [:]
    private var parentOf: [Kind: SidebarNode] = [:]
    private var loaded = false
    private var syncingSelection = false
    /// Programmatic expansion (restore after reload): never animated.
    private var restoring = false
    /// A reveal scrolls itself; selection sync must not jump there first.
    private var revealing = false
    static let dragType = NSPasteboard.PasteboardType("dev.corral.sidebar-node")
    /// Closed sessions listed per device (newest first); search reaches the rest.
    static let closedLimit = 200
    /// Closed sessions per device, also those past the cap (their headers' counts).
    private var closedCounts: [UUID?: Int] = [:]
    private var clockTimer: Timer?

    /// Structural diff planner; tests substitute fake plans.
    var planner: (Snapshot, Snapshot) -> SidebarDiff.Plan<Kind> = { SidebarDiff.plan(old: $0, new: $1) }
    /// Rows that need input (sessions and background agents), for the edge chips.
    private(set) var waiting: Set<Kind> = []
    private(set) var loopsPaused = false
    /// ⌘N hints while Command is held, keyed by session.
    private(set) var commandHints: [UUID: String] = [:]
    /// Hold time before hints appear, so quick ⌘C / ⌘V never flash them.
    static var commandHintDelay: TimeInterval = 0.2
    private var hintWork: DispatchWorkItem?
    private var flagsMonitor: Any?
    private var bannerShown: NSLayoutConstraint!
    private var bannerHidden: NSLayoutConstraint!
    private var filterBarHeight: NSLayoutConstraint!
    private var bannerWanted: Bool?
    private var bannerGeneration = 0
    private(set) var chipTargets: (above: Int?, below: Int?) = (nil, nil)
    private(set) var backgroundIds: [String: UUID] = [:]
    /// From the main menu, refreshed when shortcuts change (not per configure).
    private lazy var closeTip = Self.closeTooltip()

    static func closeTooltip() -> String {
        KeyHint.string(for: #selector(MainWindowController.closeSession(_:))).map { "Close Session (\($0))" } ?? "Close Session"
    }

    init(manager: SessionManager) {
        self.manager = manager
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit {
        clockTimer?.invalidate()
        settleCheck?.cancel()
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.applyStyle()
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.doubleAction = #selector(doubleClicked)
        outline.onTyping = { [weak self] in self?.typeIntoSession($0) ?? false }
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.onKeyChange = { [weak self] key in if !key { self?.setCommandHeld(false) } }
        outline.onOcclusionChange = { [weak self] visible in self?.occlusionChanged(visible: visible) }
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu

        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentView.postsBoundsChangedNotifications = true

        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        filterBar.translatesAutoresizingMaskIntoConstraints = false
        filterBar.onChange = { [weak self] in self?.manager.setShownStates($0) }
        topChip.onClick = { [weak self] in self?.revealWaiting(above: true) }
        bottomChip.onClick = { [weak self] in self?.revealWaiting(above: false) }
        // The chips float over the list: wheel events over them still scroll it.
        topChip.scrollTarget = scroll
        bottomChip.scrollTarget = scroll
        banner.isHidden = true

        for v in [filterBar, scroll, topFade, bottomFade, topChip, bottomChip, banner, bottomBar] as [NSView] { root.addSubview(v) }
        bannerShown = scroll.bottomAnchor.constraint(equalTo: banner.topAnchor, constant: -6)
        bannerHidden = scroll.bottomAnchor.constraint(equalTo: bottomBar.topAnchor)
        filterBarHeight = filterBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            filterBar.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            filterBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            filterBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            filterBarHeight,
            scroll.topAnchor.constraint(equalTo: filterBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bannerHidden,
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 8),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            banner.bottomAnchor.constraint(equalTo: bottomBar.topAnchor, constant: -6),
            bottomBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomBar.heightAnchor.constraint(equalToConstant: 32),
            topFade.topAnchor.constraint(equalTo: scroll.topAnchor),
            topFade.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            topFade.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            topFade.heightAnchor.constraint(equalToConstant: 14),
            bottomFade.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),
            bottomFade.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            bottomFade.heightAnchor.constraint(equalToConstant: 14),
            topChip.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 8),
            topChip.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            bottomChip.bottomAnchor.constraint(equalTo: scroll.bottomAnchor, constant: -8),
            bottomChip.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
        ])
        topFade.isHidden = true
        bottomFade.isHidden = true
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        manager.observe { [weak self] change in
            guard let self else { return }
            switch change {
            case .structure, .background: self.reload()
            case .status(let id): self.reloadStatus(id)
            case .selection: self.selectionChanged()
            case .integrations: self.updateBanner(animated: true)
            case .reveal(let id): self.reveal(id)
            case .panes: self.refreshCompanions()
            case .hosts:
                // Rows say whether their host is reachable; closed ones name it.
                self.rebuildWaiting()
                self.reconfigureVisibleRows(animated: false)
                self.refreshChrome(self.manager.listedRows, animated: true)
            case .settings:
                // An application's icon (or the agent it stands for) may have changed.
                self.refreshAppIcons()
            case .appearance, .focus: break
            }
        }
        manager.bots.observe { [weak self] in self?.botsChanged() }
        refreshAppIcons()  // first: no rows yet, so reload draws them once
        reload()
        updateBanner(animated: false)
        // Re-renders relative times only; no data polling.
        clockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.clockTick() }
        }
        clockTimer?.tolerance = 5
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
        nc.addObserver(self, selector: #selector(motionChanged), name: .corralMotionChanged, object: nil)
        nc.addObserver(self, selector: #selector(clipBoundsChanged), name: NSView.boundsDidChangeNotification,
                       object: scroll.contentView)
        nc.addObserver(self, selector: #selector(healIfNeeded), name: NSApplication.didBecomeActiveNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(healIfNeeded),
                                                          name: NSWorkspace.screensDidWakeNotification, object: nil)
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handleFlagsChanged(event) }
            return event
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        updateFades()
        refreshEdgeChips(animated: false)
    }

    // MARK: Integrations banner

    private func updateBanner(animated: Bool) {
        // Only agents set up on this Mac: no nagging about tools the user doesn't have.
        let missing = manager.missingIntegrations.map { $0 == .claude ? "Claude" : $0.displayName }
        if !missing.isEmpty { banner.update(missing: missing) }
        setBannerVisible(!missing.isEmpty, animated: animated && SidebarFX.canAnimate(view))
    }

    /// Fade, then one layout jump (no constraint animation).
    private func setBannerVisible(_ show: Bool, animated: Bool) {
        guard show != bannerWanted else { return }
        bannerWanted = show
        bannerGeneration += 1
        let generation = bannerGeneration
        if show {
            banner.layer?.removeAnimation(forKey: "sidebar.banner")
            banner.isHidden = false
            bannerHidden.isActive = false
            bannerShown.isActive = true
            if animated {
                banner.layer?.add(Motion.basic("opacity", from: 0, to: 1, duration: 0.20, timing: Motion.out), forKey: "sidebar.banner")
            }
        } else if animated, let layer = banner.layer {
            let fade = Motion.basic("opacity", from: layer.presentation()?.opacity ?? 1, to: 0, duration: 0.16, timing: Motion.exit)
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.bannerGeneration == generation else { return }
                    self.hideBannerNow()
                }
            }
            layer.add(fade, forKey: "sidebar.banner")
            CATransaction.commit()
        } else {
            hideBannerNow()
        }
    }

    private func hideBannerNow() {
        banner.isHidden = true
        bannerShown.isActive = false
        bannerHidden.isActive = true
        banner.layer?.removeAnimation(forKey: "sidebar.banner")
    }

    // MARK: Model

    func node(_ kind: Kind) -> SidebarNode {
        if let n = nodes[kind] { return n }
        let n = SidebarNode(kind)
        nodes[kind] = n
        return n
    }

    private func build(_ item: TreeItem) -> SidebarNode {
        switch item {
        case .session(let id): return node(.session(id))
        case .folder(let id, let children):
            let n = node(.folder(id))
            n.children = children.map(build)
            return n
        }
    }

    /// Structure path: rebuild nodes, then animate a planned diff or fall back to `reloadData`
    /// (always with `forceFull`). `rows`: the manager's `listedRows`, when they are at hand.
    func reload(forceFull: Bool = false, rows: [SessionManager.ListedRow]? = nil) {
        regroup?.cancel()
        let rows = rows ?? manager.listedRows
        let list = manager.currentStateList(rows)
        manager.stateList = list
        roots = list.map(sections) ?? tree()
        let old = shown
        shown = snapshot()
        rebuildWaiting()

        let previous = outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? SidebarNode : nil
        syncingSelection = true
        var applied = false
        if loaded, !forceFull, old == shown, rowsMatchModel() {
            // Same tree (background refreshes, renames, folder directories): cells update in place, so
            // loops keep their phase and hover and in-flight animations survive. Not when a folder was
            // opened or closed from outside (`corral folder collapse`): that takes a reload.
            reconfigureVisibleRows(animated: true)
            applied = true
        } else if loaded, !forceFull, SidebarFX.canAnimate(outline), case .ops(let ops) = planner(old, shown) {
            // Planned ops only when they animate: AppKit slides rows on every incremental change, and
            // without a display (asleep, window hidden) the slide never ends. A reload doesn't slide.
            applied = apply(ops, old: old, new: shown)
        }
        if !applied { fullReload() }
        if old != shown { pruneCaches() }
        syncingSelection = false
        loaded = true
        if old != shown { scheduleSettleCheck() }

        // A closed or background page's row and a selected folder stay selected across list refreshes;
        // explicit selection changes arrive as .selection and resync.
        if let previous, previous.kind.isPreview || previous.kind.isFolder, case let row = outline.row(forItem: previous), row >= 0 {
            if outline.selectedRow != row {
                syncingSelection = true
                outline.selectRowIndexes([row], byExtendingSelection: false)
                syncingSelection = false
            }
        } else {
            syncSelection()
        }
        if !commandHints.isEmpty { setCommandHeld(true) }
        refreshChrome(rows, animated: true)
    }

    private func sections(_ list: StateList) -> [SidebarNode] {
        list.groups.map { g in
            let h = node(.states(g.section))
            h.children = g.rows.map(node)
            return h
        }
    }

    private var regroup: DispatchWorkItem?

    /// A row's state changed: in the narrowed list it may belong elsewhere. False when all stays where it is.
    private func regroupNow(_ rows: [SessionManager.ListedRow]) -> Bool {
        guard manager.stateList != nil, manager.currentStateList(rows) != manager.stateList else { return false }
        reload(rows: rows)
        return true
    }

    /// The narrowed list lets go of what was on screen only after a double click had its time: rows moving up in between
    /// would put another one under the pointer.
    private func selectionChanged() {
        syncSelection()
        guard manager.stateList != nil else { return }
        regroup?.cancel()
        if let row = manager.shownRow, nodes[row] == nil { return reload() }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { _ = self.map { $0.regroupNow($0.manager.listedRows) } } }
        regroup = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.regroupDelay, execute: work)
    }

    /// Tests shorten it.
    static var regroupDelay = NSEvent.doubleClickInterval

    /// Bots, folders or devices, background jobs and Closed.
    private func tree() -> [SidebarNode] {
        // First: it says whether bots are listed.
        let bots = manager.bots
        let ws = manager.workspace, tree = ws.listed(ws.tree)
        let devices = ws.devices
        var top: [SidebarNode]
        if let devices {
            top = devices.map { d in
                let g = node(.device(d))
                g.children = tree.filter { ws.device($0) == d }.map(build)
                return g
            }
        } else {
            top = tree.map(build)
        }
        if !bots.bots.isEmpty {
            let h = node(.botsHeader)
            h.children = (bots.bots.map(\.id) + bots.channels.map(\.id)).map { node(.room($0)) }
            top.insert(h, at: 0)
        }
        let bg = manager.unattachedBackground
        if !bg.isEmpty {
            let h = node(.backgroundHeader)
            h.children = bg.map { node(.background($0.id)) }
            top.append(h)
        }
        // Capped per device: one device's many closed sessions mustn't push another's out.
        let (closed, counts) = ws.recentlyClosed(perDevice: Self.closedLimit)
        closedCounts = counts
        if !closed.isEmpty {
            let h = node(.closedHeader)
            // Split by device while any of them is a server's, also one removed since.
            if let devices = devices ?? (closed.contains { $0.host != nil } ? [nil] : nil) {
                // Removed servers' closed sessions too, after the rest.
                var gone: [UUID?] = []
                for r in closed where !devices.contains(r.host) && !gone.contains(r.host) { gone.append(r.host) }
                h.children = (devices + gone).compactMap { d in
                    let list = closed.filter { $0.host == d }
                    guard !list.isEmpty else { return nil }
                    let g = node(.closedDevice(d))
                    g.children = list.map { node(.closed($0.id)) }
                    return g
                }
            } else {
                h.children = closed.map { node(.closed($0.id)) }
            }
            top.append(h)
        }
        return top
    }

    /// Bots came or went, or what they are doing changed.
    private func botsChanged() {
        let listed = manager.listedRows
        if regroupNow(listed) { return }
        let rooms = manager.bots.bots.map(\.id) + manager.bots.channels.map(\.id)
        guard manager.stateList != nil || node(.botsHeader).children.map(\.kind) == rooms.map(Kind.room) else { return reload() }
        rebuildWaiting()
        outline.enumerateAvailableRowViews { [self] rv, row in
            guard let n = outline.item(atRow: row) as? SidebarNode, case .room = n.kind else { return }
            (rv as? SidebarRowView)?.tone = tone(n)
            configure((rv as? SidebarRowView)?.cellView, for: n, animated: true)
        }
        refreshChrome(listed, animated: true)
    }

    /// Nodes and job icon ids of rows gone for good (closed out of the list, forgotten, jobs ended).
    private func pruneCaches() {
        var kept = Set(shown.values.joined())
        kept.formUnion(shown.keys.compactMap { $0 })
        if nodes.count > kept.count { nodes = nodes.filter { kept.contains($0.key) } }
        let jobs = Set(manager.background.map(\.id))
        if backgroundIds.count > jobs.count { backgroundIds = backgroundIds.filter { jobs.contains($0.key) } }
    }

    /// The cells on screen before a reload, for the rows after it: AppKit drops the views it could reuse, and new ones
    /// cost most of a reload. Never more than were on screen at once: new rows take from here first.
    private var spare: [NSUserInterfaceItemIdentifier: [NSView]] = [:]

    private func fullReload() {
        let offset = scroll.contentView.bounds.origin
        outline.enumerateAvailableRowViews { [self] rv, _ in
            if let cell = (rv as? SidebarRowView)?.cellView, let id = cell.identifier { spare[id, default: []].append(cell) }
        }
        outline.reloadData()
        outline.resetHover()
        restoring = true
        // Reloading again keeps the expansion and puts row views back on their rows.
        if restoreExpansion(roots) { outline.reloadData() }
        restoring = false
        // Cells were made before the expansion came back: chevrons follow it now.
        reconfigureVisibleRows(animated: false)
        scroll.contentView.scroll(to: offset)
        scroll.reflectScrolledClipView(scroll.contentView)
        outline.refreshHoverFromMouse()
    }

    private func snapshot() -> Snapshot {
        var out: Snapshot = [nil: roots.map(\.kind)]
        var parents: [Kind: SidebarNode] = [:]
        func walk(_ list: [SidebarNode]) {
            for n in list where n.kind.isContainer {
                out[n.kind] = n.children.map(\.kind)
                for c in n.children { parents[c.kind] = n }
                walk(n.children)
            }
        }
        walk(roots)
        parentOf = parents
        return out
    }

    /// Applies planned ops in sequential-index semantics: removes (old indexes, descending), inserts
    /// (new indexes, ascending), one move. Returns false when the outline disagrees with the model.
    private func apply(_ ops: [SidebarDiff.Op<Kind>], old: Snapshot, new: Snapshot) -> Bool {
        func item(_ k: Kind?) -> SidebarNode? { k.flatMap { nodes[$0] } }
        // Children of a parent that was itself inserted or removed travel with it.
        func persists(_ k: Kind?) -> Bool { k == nil || (old[k] != nil && new[k] != nil) }
        // Collapsed or hidden parents are not tracked row by row: reload them instead.
        func live(_ k: Kind?) -> Bool {
            guard let k else { return true }
            guard let n = nodes[k] else { return false }
            return outline.row(forItem: n) >= 0 && outline.isItemExpanded(n)
        }
        var removes: [(SidebarNode?, Int)] = []
        var inserts: [(SidebarNode?, Int)] = []
        var moves: [(SidebarNode?, Int, SidebarNode?, Int)] = []
        var deferred: [SidebarNode] = []
        var arrived: [SidebarNode] = []
        func later(_ k: Kind?) { if let n = item(k), !deferred.contains(n) { deferred.append(n) } }
        func arriving(_ k: Kind?, _ i: Int) {
            if let list = new[k], i < list.count, let n = nodes[list[i]] { arrived.append(n) }
        }
        // Out-of-range indexes would raise inside AppKit: reload instead.
        func valid(_ snap: Snapshot, _ k: Kind?, _ i: Int) -> Bool { i >= 0 && i < (snap[k]?.count ?? 0) }
        for op in ops {
            switch op {
            case .remove(let p, let i): if persists(p), !valid(old, p, i) { return false }
            case .insert(let p, let i): if persists(p), !valid(new, p, i) { return false }
            case .move(let fp, let f, let tp, let t): if !valid(old, fp, f) || !valid(new, tp, t) { return false }
            }
        }
        let animate = SidebarFX.canAnimate(outline)
        let full = animate && Motion.full
        for op in ops {
            switch op {
            case .remove(let p, let i):
                guard persists(p) else { continue }
                if live(p) { removes.append((item(p), i)) } else { later(p) }
            case .insert(let p, let i):
                guard persists(p) else { continue }
                if live(p) { inserts.append((item(p), i)); arriving(p, i) } else { later(p) }
            case .move(let fp, let f, let tp, let t):
                guard persists(fp), persists(tp) else { return false }
                switch (live(fp), live(tp)) {
                case (true, true):
                    // moveItem only for a single row: moving an open folder left its children's rows
                    // with the heights of the rows they replaced (a session cut to a folder's 28 pt).
                    // Without full motion it is remove + insert too (moveItem always animates).
                    let moved = new[tp].flatMap { $0.indices.contains(t) ? nodes[$0[t]] : nil }
                    let subtree = moved.map { outline.isItemExpanded($0) && !$0.children.isEmpty } ?? true
                    if full, !subtree {
                        moves.append((item(fp), f, item(tp), t))
                    } else {
                        removes.append((item(fp), f))
                        inserts.append((item(tp), t))
                        arriving(tp, t)
                    }
                case (true, false): removes.append((item(fp), f)); later(tp)
                case (false, true): inserts.append((item(tp), t)); arriving(tp, t); later(fp)
                case (false, false): later(fp); later(tp)
                }
            }
        }

        let insertAnimation: NSTableView.AnimationOptions = full ? [.effectFade, .slideDown] : (animate ? .effectFade : [])
        let removeAnimation: NSTableView.AnimationOptions = full ? [.effectFade, .slideUp] : (animate ? .effectFade : [])
        NSAnimationContext.beginGrouping()
        let ctx = NSAnimationContext.current
        ctx.duration = !animate ? 0 : (!moves.isEmpty ? (full ? 0.20 : 0) : (inserts.isEmpty ? 0.16 : Motion.base))
        ctx.timingFunction = Motion.std
        // Inserts and removes shift row indexes: drop the hover now, re-derive it from the pointer after.
        outline.resetHover()
        outline.beginUpdates()
        for (p, i) in removes.sorted(by: { $0.1 > $1.1 }) {
            outline.removeItems(at: [i], inParent: p, withAnimation: removeAnimation)
        }
        for (p, i) in inserts.sorted(by: { $0.1 < $1.1 }) {
            outline.insertItems(at: [i], inParent: p, withAnimation: insertAnimation)
        }
        for (fp, f, tp, t) in moves { outline.moveItem(at: f, inParent: fp, to: t, inParent: tp) }
        outline.endUpdates()
        NSAnimationContext.endGrouping()
        withoutAnimation { for n in deferred { outline.reloadItem(n, reloadChildren: true) } }
        restoring = true
        // New folders arrive expanded; a visible parent the model has open (e.g. an empty folder that
        // just got its first child) is reopened after its reload.
        _ = restoreExpansion(arrived + deferred.filter { outline.row(forItem: $0) >= 0 })
        restoring = false

        guard rowsMatchModel() else { return false }
        reconfigureVisibleRows(animated: true)
        if animate {
            for n in arrived {
                guard case .session = n.kind, case let row = outline.row(forItem: n), row >= 0 else { continue }
                (outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView)?.flashArrival()
            }
        }
        outline.refreshHoverFromMouse()
        return true
    }

    private var settleCheck: DispatchWorkItem?
    /// Tests shorten it.
    static var settleDelay = 0.6
    /// Reloads `healIfNeeded` had to do (tests).
    private(set) var heals = 0

    /// A row animation cut short by the next update (or stalled while the displays sleep) leaves row
    /// views between rows, and AppKit keeps them there: seen as closed rows covering the Closed header.
    /// Once structure updates have been quiet for `settleDelay`, check once and reload if off.
    func scheduleSettleCheck() {
        settleCheck?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.healIfNeeded() } }
        settleCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
    }

    /// Swapped in tests: the real mouse would make them depend on whoever uses the Mac meanwhile.
    var mouseIsDown: () -> Bool = { NSEvent.pressedMouseButtons != 0 }

    /// Reloads when rows or row views are out of step with the model. Also run when Corral comes back
    /// to the front and when the displays wake.
    @objc func healIfNeeded() {
        let rows = rowsMatchModel(), views = rowViewsInPlace()
        guard loaded, !(rows && views) else { return }
        // Never under the user's hands: a drag shifts and hides rows on purpose.
        if mouseIsDown() { return scheduleSettleCheck() }
        if manager.diagnostics {
            Diag.log(String(format: "Corral sidebar: out of step with the model (rows match: %@, row views and heights: %@), reloading",
                  rows ? "yes" : "no", views ? "yes" : "no"))
        }
        heals += 1
        reload(forceFull: true)
    }

    /// The outline lists exactly the model's nodes in order, folders and devices open or closed as the
    /// model has them (sections follow the outline's own state).
    func rowsMatchModel() -> Bool {
        var row = 0
        func walk(_ list: [SidebarNode]) -> Bool {
            for n in list {
                guard outline.item(atRow: row) as? SidebarNode === n else { return false }
                row += 1
                let open = outline.isItemExpanded(n)
                // Empty folders can't open.
                if case .folder(let id) = n.kind, !n.children.isEmpty,
                   open != (manager.workspace.folders[id]?.expanded ?? true) { return false }
                if case .device(let d) = n.kind, !n.children.isEmpty,
                   open == manager.workspace.settings.collapsedDevices.contains(Workspace.deviceKey(d)) { return false }
                if open, !walk(n.children) { return false }
            }
            return true
        }
        return walk(roots) && row == outline.numberOfRows
    }

    /// The row views sit on their rows, and those rows have their item's height: AppKit caches heights
    /// per row, and a stale one (a session row at a folder's 28 pt) cut off the row's second line.
    /// Mid-animation views are on their way, so only checked at rest. Holds for group rows only
    /// because they don't float (`floatsGroupRows = false`).
    func rowViewsInPlace() -> Bool {
        var placed = true
        outline.enumerateAvailableRowViews { rv, r in
            let rect = outline.rect(ofRow: r)
            if rv.isHidden || abs(rv.frame.minY - rect.minY) > 1 || abs(rv.frame.height - rect.height) > 1 { placed = false }
            if let item = outline.item(atRow: r), abs(rect.height - outlineView(outline, heightOfRowByItem: item)) > 0.5 {
                placed = false
            }
        }
        return placed
    }

    /// Outline changes that must not animate.
    func withoutAnimation(_ body: () -> Void) {
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            ctx.allowsImplicitAnimation = false
            body()
        }
    }

    /// True when an item opened or closed: AppKit slid the rows for it, and without a display the slide stays.
    private func restoreExpansion(_ list: [SidebarNode]) -> Bool {
        var changed = false
        withoutAnimation { expand(list, changed: &changed) }
        return changed
    }

    private func expand(_ list: [SidebarNode], changed: inout Bool) {
        // Only what really opened or closed counts: an empty folder never opens.
        func set(_ n: SidebarNode, _ open: Bool) {
            guard outline.isItemExpanded(n) != open else { return }
            if open { outline.expandItem(n) } else { outline.collapseItem(n) }
            if outline.isItemExpanded(n) == open { changed = true }
        }
        for n in list {
            switch n.kind {
            case .folder(let id):
                // A reload keeps an item's expansion: one the model has closed is closed here.
                set(n, manager.workspace.folders[id]?.expanded ?? true)
                expand(n.children, changed: &changed)
            case .botsHeader:
                if !manager.env.sidebarDefaults.bool(forKey: "sidebar.bots.collapsed") { set(n, true) }
            case .backgroundHeader:
                if !manager.env.sidebarDefaults.bool(forKey: "sidebar.background.collapsed") { set(n, true) }
            case .closedHeader:
                if manager.env.sidebarDefaults.bool(forKey: "sidebar.closed.expanded") { set(n, true) }
                expand(n.children, changed: &changed)
            case .device(let d):
                set(n, !manager.workspace.settings.collapsedDevices.contains(Workspace.deviceKey(d)))
                expand(n.children, changed: &changed)
            case .closedDevice(let d):
                set(n, !closedCollapsed.contains(Workspace.deviceKey(d)))
            case .states: set(n, true)
            default: break
            }
        }
    }

    private func rebuildWaiting() {
        var w: Set<Kind> = []
        for (id, ls) in manager.live where ls.status.activity == .needsInput && nodes[.session(id)] != nil { w.insert(.session(id)) }
        for id in manager.bots.bots.map(\.id) + manager.bots.channels.map(\.id)
            where nodes[.room(id)] != nil && manager.bots.activity(id) == .needsInput { w.insert(.room(id)) }
        for a in manager.unattachedBackground where a.activity == .needsInput { w.insert(.background(a.id)) }
        waiting = w
    }

    /// Status path: reconfigure the visible cell, its row view and folder ancestors in place.
    private func reloadStatus(_ id: UUID) {
        let rows = manager.listedRows
        if regroupNow(rows) { return }
        guard let n = nodes[.session(id)] else { return refreshChrome(rows, animated: true) }
        if manager.status(id)?.activity == .needsInput { waiting.insert(.session(id)) } else { waiting.remove(.session(id)) }
        let row = outline.row(forItem: n)
        if row >= 0 {
            if let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionRowView,
               let m = sessionModel(id) {
                cell.configure(m, session: id, animated: true)
            }
            (outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView)?.tone = tone(n)
        }
        // Model ancestors: a collapsed folder's badge must follow hidden children too.
        var parent = parentOf[n.kind]
        while let f = parent {
            let r = outline.row(forItem: f)
            if r >= 0, let cell = outline.view(atColumn: 0, row: r, makeIfNecessary: false) as? FolderRowView {
                cell.configure(folderModel(f), animated: true)
            }
            parent = parentOf[f.kind]
        }
        refreshChrome(rows, animated: true)
    }

    /// Opens the folders (or section) around session `id`, selects its row and scrolls it into the middle.
    func reveal(_ id: UUID) {
        guard isViewLoaded, let n = nodes[.session(id)] else { return }
        var closed: [SidebarNode] = []
        var parent = parentOf[n.kind]
        while let p = parent {
            if !outline.isItemExpanded(p) { closed.append(p) }
            parent = parentOf[p.kind]
        }
        for p in closed.reversed() { outline.expandItem(p) }
        revealing = true
        syncSelection()
        revealing = false
        let row = outline.row(forItem: n)
        if row >= 0 { scrollToCenter(row) }
    }

    /// Rows of sessions on screen next to the selected one get the companion fill.
    private func isCompanion(_ n: SidebarNode) -> Bool {
        guard case .session(let id) = n.kind, let sel = manager.workspace.selected, id != sel else { return false }
        return manager.sideBySide(sel).contains(id)
    }

    func refreshCompanions() {
        guard isViewLoaded else { return }
        outline.enumerateAvailableRowViews { [self] rv, row in
            guard let srv = rv as? SidebarRowView, let n = outline.item(atRow: row) as? SidebarNode else { return }
            srv.companion = isCompanion(n)
        }
    }

    func syncSelection() {
        refreshCompanions()
        guard let n = manager.shownRow.flatMap({ nodes[$0] }) else {
            // A chat that was left: its row opens it again.
            if let selected = outline.item(atRow: outline.selectedRow) as? SidebarNode, case .room = selected.kind { outline.deselectAll(nil) }
            return
        }
        let row = outline.row(forItem: n)
        guard row >= 0, outline.selectedRow != row else { return }
        syncingSelection = true
        outline.selectRowIndexes([row], byExtendingSelection: false)
        if !revealing { outline.scrollRowToVisible(row) }
        syncingSelection = false
    }

    // MARK: Row models

    static let childMark = "↳ "
    private var shownAppIcons: (Bool, [TerminalApp])?

    private func refreshAppIcons() {
        let enabled = manager.workspace.settings.appIcons
        let apps = enabled ? manager.applications : []
        if let shownAppIcons, shownAppIcons.0 == enabled, shownAppIcons.1 == apps { return }
        shownAppIcons = (enabled, apps)
        reconfigureVisibleRows(animated: false)
    }

    /// A server's name on a Closed row, short enough to leave the title room.
    static func shortServer(_ name: String) -> String { name.count > 14 ? name.prefix(13) + "…" : name }

    func sessionModel(_ id: UUID) -> SessionRowModel? {
        guard let record = manager.workspace.sessions[id] else { return nil }
        let s = manager.status(id) ?? LiveStatus()
        let agent = s.agent == .shell && record.agentRunning ? record.agent : s.agent
        // Started by another open session (`corral spawn`): marked as its offshoot.
        let child = record.parent.map { manager.workspace.sessions[$0]?.closedAt == nil && manager.workspace.sessions[$0] != nil } ?? false
        return .make(title: (child ? Self.childMark : "") + displayTitle(record, s), status: s, agent: agent,
                     icon: manager.appIcon(for: record, agent: agent), cwd: s.cwd ?? record.cwd,
                     launching: manager.launchKind(id) ?? (manager.isPendingRestore(id) && manager.sandboxes.waits(id) == nil ? .resuming : nil),
                     host: record.host.flatMap { h in manager.workspace.settings.hosts.first { $0.id == h } }.map { h in
                         (h.name, manager.hosts.state(h.id).isConnected)
                     })
    }

    private func folderModel(_ n: SidebarNode) -> FolderRowModel {
        guard case .folder(let id) = n.kind else { return FolderRowModel(name: "", hasDirectory: false) }
        let f = manager.workspace.folders[id]
        var m = FolderRowModel(name: f?.name ?? "Folder", hasDirectory: f?.directory != nil)
        m.expanded = outline.isItemExpanded(n)
        func walk(_ list: [SidebarNode]) {
            for c in list {
                switch c.kind {
                case .session(let sid):
                    m.sessions += 1
                    guard let s = manager.status(sid) else { continue }
                    switch s.activity {
                    case .needsInput: m.needsInput += 1
                    case .working: m.working += 1
                    case .done where s.unread: m.doneUnread += 1
                    case .error: m.errors += 1
                    default: break
                    }
                case .folder: walk(c.children)
                default: break
                }
            }
        }
        walk(n.children)
        return m
    }

    private func tone(_ n: SidebarNode) -> SidebarRowView.Tone {
        switch n.kind {
        case .session(let id): return manager.status(id)?.activity == .needsInput ? .attention : .plain
        case .background(let job):
            return manager.background.first { $0.id == job }?.activity == .needsInput ? .attention : .plain
        case .room(let id): return manager.bots.activity(id) == .needsInput ? .attention : .plain
        default: return .plain
        }
    }

    private func rowKind(_ n: SidebarNode) -> SidebarRowView.Kind {
        switch n.kind {
        case .session: return .session
        case .folder: return .folder
        case .backgroundHeader, .closedHeader, .device, .closedDevice, .botsHeader, .states: return .header
        case .background, .closed, .room: return .compact
        }
    }

    /// Background jobs have string ids; icons key their animations by UUID.
    private func backgroundId(_ job: String) -> UUID {
        if let id = backgroundIds[job] { return id }
        let id = UUID()
        backgroundIds[job] = id
        return id
    }

    func displayTitle(_ r: SessionRecord, _ s: LiveStatus) -> String { manager.title(of: r, s) }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarNode)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarNode)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? SidebarNode)?.kind.isContainer ?? false
    }

    /// Top-level sections only: a device inside Closed is indented like its rows.
    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        guard let n = item as? SidebarNode else { return false }
        if case .closedDevice = n.kind { return false }
        return n.isHeader
    }

    /// Tests: a height for some rows other than their kind's (to leave a stale one in AppKit's cache).
    var rowHeightOverride: ((SidebarNode) -> CGFloat?)?

    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let n = item as? SidebarNode else { return 26 }
        if let h = rowHeightOverride?(n) { return h }
        switch n.kind {
        case .session: return 38
        case .folder: return 28
        case .backgroundHeader, .closedHeader, .device, .botsHeader, .states: return 30
        case .room: return 30
        case .closedDevice: return 26
        case .background, .closed: return 26
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        !((item as? SidebarNode)?.isHeader ?? true)
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rv = outlineView.makeView(withIdentifier: SidebarRowView.reuseID, owner: self) as? SidebarRowView ?? {
            let v = SidebarRowView(frame: .zero)
            v.identifier = SidebarRowView.reuseID
            return v
        }()
        if let n = item as? SidebarNode {
            rv.node = n
            rv.kind = rowKind(n)
            rv.tone = tone(n)
            rv.companion = isCompanion(n)
        }
        return rv
    }

    func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
        guard let rv = rowView as? SidebarRowView else { return }
        let hovered = row == outline.hoveredRow
        rv.hovered = hovered
        rv.dropTarget = outline.dropMark == .into(row: row)
        (rv.cellView as? SidebarCell)?.setHovered(hovered, animated: false)
        rv.syncCell()
    }

    func outlineView(_ outlineView: NSOutlineView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView as? SidebarRowView)?.hovered = false
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? SidebarNode else { return nil }
        let cell: NSTableCellView
        switch n.kind {
        case .session: cell = reuse(SessionRowView.self, outlineView)
        case .folder: cell = reuse(FolderRowView.self, outlineView)
        case .backgroundHeader, .closedHeader, .device, .closedDevice, .botsHeader, .states: cell = reuse(SectionHeaderView.self, outlineView)
        case .room: cell = reuse(RoomRowView.self, outlineView)
        case .background, .closed: cell = reuse(CompactRowView.self, outlineView)
        }
        // Rows scrolling in configure without animation.
        configure(cell, for: n, animated: false)
        return cell
    }

    private func configure(_ view: NSView?, for n: SidebarNode, animated: Bool) {
        let ws = manager.workspace
        switch n.kind {
        case .session(let id):
            guard let cell = view as? SessionRowView, let m = sessionModel(id) else { return }
            cell.configure(m, session: id, animated: animated)
            cell.setHint(commandHints[id], animated: false)
            if cell.closeButton.action != #selector(closeRowClicked(_:)) {
                cell.closeButton.target = self
                cell.closeButton.action = #selector(closeRowClicked(_:))
            }
            if cell.closeButton.toolTip != closeTip { cell.closeButton.toolTip = closeTip }
        case .folder:
            guard let cell = view as? FolderRowView else { return }
            cell.configure(folderModel(n), animated: animated)
            if cell.disclosure.action != #selector(disclosureClicked(_:)) {
                cell.disclosure.target = self
                cell.disclosure.action = #selector(disclosureClicked(_:))
            }
        case .botsHeader:
            guard let cell = view as? SectionHeaderView else { return }
            cell.configure(title: "Bots", count: n.children.count, noun: "chat", expanded: outline.isItemExpanded(n), animated: animated)
            cell.offerAdd("New bot or channel", target: self, action: #selector(addBotClicked(_:)))
        case .room(let id):
            guard let cell = view as? RoomRowView else { return }
            let bots = manager.bots, bot = bots.bot(id)
            cell.configure(RoomRowModel(title: bot?.name ?? bots.channel(id)?.name ?? "", picture: bot.map { BotPictures.image($0, bots.store, size: RoomRowView.picture) }, bot: bot,
                                        server: bot?.host.map { Self.shortServer(manager.serverName($0)) }, activity: bots.activity(id), unread: bots.unread(id)))
        case .backgroundHeader:
            (view as? SectionHeaderView)?.configure(title: "Background", count: n.children.count, noun: "agent",
                                                    expanded: outline.isItemExpanded(n), animated: animated)
        case .states(let section):
            let title = if case .state(let s) = section { s.title } else { "On Screen" }
            (view as? SectionHeaderView)?.configure(title: title, count: n.children.count, noun: "session", expanded: nil, animated: animated)
        case .closedHeader:
            (view as? SectionHeaderView)?.configure(title: "Closed", count: ws.closedCount, noun: "session",
                                                    expanded: outline.isItemExpanded(n), animated: animated)
        case .device(let d):
            (view as? SectionHeaderView)?.configure(title: deviceName(d), count: sessionCount(n.children), noun: "session",
                                                    expanded: outline.isItemExpanded(n), animated: animated)
        case .closedDevice(let d):
            (view as? SectionHeaderView)?.configure(title: deviceName(d), count: closedCounts[d] ?? n.children.count, noun: "session",
                                                    expanded: outline.isItemExpanded(n), animated: animated)
        case .background(let job):
            guard let cell = view as? CompactRowView, let a = manager.background.first(where: { $0.id == job }) else { return }
            cell.configure(CompactRowModel(title: a.name, trailing: a.state, activity: a.activity,
                                           unread: a.activity == .needsInput, agent: .claude, style: .background),
                           session: backgroundId(job), animated: animated)
            let tip = [a.needs, a.detail].compactMap { $0 }.joined(separator: "\n")
            cell.toolTip = tip.isEmpty ? nil : tip
        case .closed(let id):
            guard let cell = view as? CompactRowView, let r = ws.sessions[id] else { return }
            // A host's: its server named before the time, as open rows name it in their path.
            let server = r.host.map { h in
                Self.shortServer(ws.settings.hosts.first { $0.id == h }?.name ?? ws.settings.formerHosts[h.uuidString] ?? HostManager.removedName)
            }
            cell.configure(CompactRowModel(title: r.displayTitle, trailing: r.closedAt.map { RelativeTime.short(since: $0) } ?? "",
                                           activity: .idle, unread: false, agent: r.agent, style: .closed, closedAt: r.closedAt, server: server,
                                           icon: manager.appIcon(for: r)),
                           session: id, animated: false)
            cell.toolTip = server.map { "\($0) · " + (r.cwd.isEmpty ? "~" : r.cwd) } ?? RelativeTime.abbreviatePath(r.cwd)
            if cell.reopenButton.action != #selector(reopenRowClicked(_:)) {
                cell.reopenButton.target = self
                cell.reopenButton.action = #selector(reopenRowClicked(_:))
            }
        }
        // Both ways: a reused cell may still carry the pause from before it went to the pool.
        if let c = view as? SidebarCell { c.setLoopsPaused(loopsPaused) }
    }

    func deviceName(_ d: UUID?) -> String {
        guard let d else { return "This Mac" }
        return manager.serverName(d)
    }

    private func sessionCount(_ list: [SidebarNode]) -> Int {
        list.reduce(0) { n, c in
            if case .session = c.kind { return n + 1 }
            return n + sessionCount(c.children)
        }
    }

    /// Devices folded inside Closed (this Mac's state, like Closed's own).
    var closedCollapsed: [String] {
        get { manager.env.sidebarDefaults.stringArray(forKey: "sidebar.closed.collapsedDevices") ?? [] }
        set { manager.env.sidebarDefaults.set(newValue, forKey: "sidebar.closed.collapsedDevices") }
    }

    private func reuse<T: NSTableCellView>(_ type: T.Type, _ ov: NSOutlineView) -> T {
        let ident = NSUserInterfaceItemIdentifier(String(describing: type))
        if let v = ov.makeView(withIdentifier: ident, owner: self) as? T {
            // Never one cell for two rows, should AppKit have kept it too.
            spare[ident]?.removeAll { $0 === v }
            return v
        }
        if let v = spare[ident]?.popLast() as? T {
            v.prepareForReuse()
            return v
        }
        let v = T(frame: .zero)
        v.identifier = ident
        return v
    }

    /// Visible rows only, in place (renames, counts, badges, theme).
    private func reconfigureVisibleRows(animated: Bool) {
        outline.enumerateAvailableRowViews { [self] rv, row in
            guard let n = outline.item(atRow: row) as? SidebarNode else { return }
            if let srv = rv as? SidebarRowView {
                srv.node = n
                srv.kind = rowKind(n)
                srv.tone = tone(n)
                srv.companion = isCompanion(n)
            }
            configure((rv as? SidebarRowView)?.cellView, for: n, animated: animated)
        }
    }

    // MARK: Chrome: statusline, edge chips, fades

    private func refreshChrome(_ rows: [SessionManager.ListedRow], animated: Bool) {
        let counts = Dictionary(rows.map { ($0.state, 1) }, uniquingKeysWith: +), chosen = manager.shownStates
        filterBar.update(counts, chosen: chosen, animated: animated)
        // One session needs no choice.
        let height = counts.values.reduce(0, +) > 1 || !chosen.isEmpty ? SidebarFilterBar.height : 0
        if filterBarHeight.constant != height {
            filterBarHeight.constant = height
            filterBar.isHidden = height == 0
        }
        refreshEdgeChips(animated: animated)
        updateFades()
    }

    /// The row of `n`, or of its nearest shown ancestor (a collapsed folder or section header).
    private func shownRow(_ n: SidebarNode) -> Int? {
        var current: SidebarNode? = n
        while let c = current {
            let r = outline.row(forItem: c)
            if r >= 0 { return r }
            current = parentOf[c.kind]
        }
        return nil
    }

    /// O(waiting · depth): waiting rows more than half outside the visible rect count as above / below.
    /// Rows hidden in a collapsed folder or section count once, through that row.
    func refreshEdgeChips(animated: Bool) {
        guard isViewLoaded else { return }
        let visible = outline.visibleRect
        var above = 0, below = 0
        var nearestAbove: Int?, nearestBelow: Int?
        if !visible.isEmpty {
            var seen = Set<Int>()
            for k in waiting {
                guard let n = nodes[k], let r = shownRow(n), seen.insert(r).inserted else { continue }
                let mid = outline.rect(ofRow: r).midY
                if mid < visible.minY {
                    above += 1
                    nearestAbove = max(nearestAbove ?? r, r)
                } else if mid > visible.maxY {
                    below += 1
                    nearestBelow = min(nearestBelow ?? r, r)
                }
            }
        }
        chipTargets = (nearestAbove, nearestBelow)
        topChip.update(count: above, animated: animated)
        bottomChip.update(count: below, animated: animated)
    }

    private func updateFades() {
        guard isViewLoaded else { return }
        let clip = scroll.contentView
        let insets = scroll.contentInsets
        let contentHeight = outline.numberOfRows > 0 ? outline.rect(ofRow: outline.numberOfRows - 1).maxY : 0
        let showTop = clip.bounds.height > 0 && clip.bounds.minY > -insets.top + 0.5
        let showBottom = clip.bounds.height > 0 && clip.bounds.maxY < contentHeight + insets.bottom - 0.5
        if topFade.isHidden == showTop { topFade.isHidden = !showTop }
        if bottomFade.isHidden == showBottom { bottomFade.isHidden = !showBottom }
    }

    @objc private func clipBoundsChanged() {
        updateFades()
        refreshEdgeChips(animated: true)
        outline.refreshHoverFromMouse()
    }

    /// Edge chip click: scroll the nearest waiting row into the middle, then select it like the keyboard
    /// would (focus stays where it is). A collapsed folder is selected; a collapsed section opens first.
    func revealWaiting(above: Bool) {
        refreshEdgeChips(animated: false)
        guard var row = above ? chipTargets.above : chipTargets.below,
              var n = outline.item(atRow: row) as? SidebarNode else { return }
        // Folded sections and devices open, down to the waiting row or the folded folder holding it.
        while n.kind.isContainer, !waiting.contains(n.kind) {
            if !outline.isItemExpanded(n) {
                if case .folder = n.kind { break }
                toggle(n, animated: false)
            }
            guard let child = n.children.first(where: { contains(waiting: $0) }),
                  case let r = outline.row(forItem: child), r >= 0 else { return }
            (row, n) = (r, child)
        }
        scrollToCenter(row)
        revealing = true
        defer { revealing = false }
        switch n.kind {
        case .session(let id): manager.select(id, focus: false)
        case .room(let id): delegate?.showBots(BotPlace(room: id), focus: false)
        case .background, .folder: outline.selectRowIndexes([row], byExtendingSelection: false)
        default: break
        }
        refreshEdgeChips(animated: true)
    }

    private func contains(waiting n: SidebarNode) -> Bool {
        waiting.contains(n.kind) || (n.kind.isContainer && n.children.contains { contains(waiting: $0) })
    }

    private func scrollToCenter(_ row: Int) {
        let clip = scroll.contentView
        let rect = outline.rect(ofRow: row)
        let insets = scroll.contentInsets
        let minY = -insets.top
        let maxY = max(minY, outline.frame.height + insets.bottom - clip.bounds.height)
        let target = NSPoint(x: clip.bounds.minX, y: min(max(rect.midY - clip.bounds.height / 2, minY), maxY))
        if Motion.full, SidebarFX.canAnimate(clip) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                ctx.timingFunction = Motion.std
                clip.animator().setBoundsOrigin(target)
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scroll.reflectScrolledClipView(self.scroll.contentView)
                }
            })
        } else {
            clip.setBoundsOrigin(target)
        }
        scroll.reflectScrolledClipView(clip)
    }

    // MARK: Clock, theme, motion, loops

    private func clockTick() {
        guard let w = view.window, w.isVisible, w.occlusionState.contains(.visible) else { return }
        refreshClock(now: Date())
    }

    /// Ticks are skipped while occluded: catch up as soon as the window shows again. Row animations
    /// stall while hidden too, so check the rows once they had time to finish.
    func occlusionChanged(visible: Bool) {
        guard visible else { return }
        refreshClock(now: Date())
        scheduleSettleCheck()
    }

    /// Re-renders relative times in place (no reload).
    func refreshClock(now: Date) {
        outline.enumerateAvailableRowViews { rv, _ in ((rv as? SidebarRowView)?.cellView as? SidebarCell)?.refreshTime(now: now) }
    }

    @objc private func themeChanged() {
        topFade.refresh()
        bottomFade.refresh()
        reconfigureVisibleRows(animated: false)
        outline.refreshRowStates()
        filterBar.applyTheme()
        bottomBar.applyTheme()
    }

    /// Reduce Motion toggled: folder badges switch between the L2 ping and the static halo.
    @objc private func motionChanged() { reconfigureVisibleRows(animated: false) }

    /// Window occluded / app hidden: remove loop animations on visible rows (icons and folder badges);
    /// resume re-adds them (phase sync keeps them aligned).
    func setLoopsPaused(_ paused: Bool) {
        let resumed = loopsPaused && !paused
        loopsPaused = paused
        outline.enumerateAvailableRowViews { rv, _ in ((rv as? SidebarRowView)?.cellView as? SidebarCell)?.setLoopsPaused(paused) }
        if resumed { refreshClock(now: Date()) }
    }

    // MARK: Command-key hints

    /// Local flagsChanged monitor: Session by Number's modifiers (⌘ unless customized), held in the key
    /// window, show its shortcuts on the rows after a short hold.
    func handleFlagsChanged(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let held = mods == Self.numberModifiers && (view.window?.isKeyWindow ?? false)
        hintWork?.cancel()
        hintWork = nil
        guard held, commandHints.isEmpty, Self.commandHintDelay > 0 else {
            setCommandHeld(held)
            return
        }
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.setCommandHeld(true) } }
        hintWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.commandHintDelay, execute: work)
    }

    /// What to hold for the number hints: Session by Number's modifiers (⌘ without a menu); nil when it
    /// has no shortcut.
    static var numberModifiers: NSEvent.ModifierFlags? {
        guard let item = KeyHint.item(for: ShortcutStore.numbered, tag: 1) else { return .command }
        return item.keyEquivalent.isEmpty ? nil : item.keyEquivalentModifierMask.intersection(KeyCombo.modifierMask)
    }

    /// Session by Number's shortcut for `n`, from the menu (it can be customized, or removed: nil).
    /// Without a menu (early start, tests) the built-in ⌘n.
    static func numberHint(_ n: Int) -> String? {
        guard let item = KeyHint.item(for: ShortcutStore.numbered, tag: n) else { return "⌘\(n)" }
        return item.keyEquivalent.isEmpty ? nil : KeyHint.format(item.keyEquivalent, item.keyEquivalentModifierMask)
    }

    /// Shortcuts were customized: tooltips and ⌘-hold hints read the menu again.
    func shortcutsChanged() {
        closeTip = Self.closeTooltip()
        outline.enumerateAvailableRowViews { [self] _, row in
            guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionRowView else { return }
            cell.closeButton.toolTip = closeTip
        }
        bottomBar.refreshTooltips()
    }

    /// Hints match `selectIndex`: the first 8 visible sessions get ⌘1…⌘8, the last one ⌘9.
    func setCommandHeld(_ held: Bool) {
        if !held {
            hintWork?.cancel()
            hintWork = nil
        }
        var map: [UUID: String] = [:]
        if held {
            let order = manager.sessionsInView
            for (i, id) in order.prefix(8).enumerated() { map[id] = Self.numberHint(i + 1) }
            if order.count > 8, let last = order.last { map[last] = Self.numberHint(9) }
        }
        guard map != commandHints else { return }
        commandHints = map
        outline.enumerateAvailableRowViews { [self] _, row in
            guard let n = outline.item(atRow: row) as? SidebarNode, case .session(let id) = n.kind,
                  let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SessionRowView else { return }
            cell.setHint(commandHints[id], animated: true)
        }
    }

    // MARK: Selection & clicks

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !syncingSelection, outline.selectedRow >= 0,
              let n = outline.item(atRow: outline.selectedRow) as? SidebarNode else { return }
        let byMouse = [.leftMouseDown, .leftMouseUp].contains(NSApp.currentEvent?.type)
        switch n.kind {
        case .session(let id):
            // Keyboard navigation keeps focus in the list; a click moves it to the terminal.
            manager.select(id, focus: byMouse && !revealing)
        case .room(let id):
            delegate?.showBots(BotPlace(room: id), focus: byMouse && !revealing)
        case .closed(let id):
            delegate?.sidebarShowClosed(id)
        case .background(let job):
            if let a = manager.background.first(where: { $0.id == job }) { delegate?.sidebarShowBackground(a) }
        default:
            break
        }
    }

    /// A selected session wants what is typed, also while the list has the keyboard: its terminal
    /// takes focus and the key.
    func typeIntoSession(_ event: NSEvent) -> Bool {
        guard outline.selectedRow >= 0, let kind = (outline.item(atRow: outline.selectedRow) as? SidebarNode)?.kind else { return false }
        guard kind == manager.shownRow, manager.workspace.selected.map({ manager.live[$0] != nil }) ?? true else { return false }
        delegate?.sidebarFocusTerminal()
        guard let terminal = view.window?.firstResponder as? NSView, terminal !== outline else { return false }
        terminal.keyDown(with: event)
        return true
    }

    /// Headers fold; a click on the shown session hands keyboard focus back to its terminal.
    @objc func rowClicked() { handleClick(row: outline.clickedRow) }

    func handleClick(row: Int) {
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode else { return }
        switch n.kind {
        case .backgroundHeader, .closedHeader, .device, .closedDevice, .botsHeader: toggle(n, animated: true)
        case .room(let id) where manager.shownRow == .room(id):
            DispatchQueue.main.async { [weak self] in
                guard let self, self.outline.window?.firstResponder === self.outline else { return }
                self.delegate?.sidebarFocusTerminal()
            }
        case .session(let id) where id == manager.workspace.selected:
            // After AppKit finishes tracking the click: else the outline takes focus back after the
            // selection callback, leaving Return and the arrow keys in the sidebar.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.revealing, self.manager.workspace.selected == id,
                      let terminal = self.manager.focusedTerminal(id)?.view, let window = self.outline.window,
                      terminal.window === window, !terminal.isHiddenOrHasHiddenAncestor,
                      window.firstResponder === self.outline else { return }
                self.delegate?.sidebarFocusTerminal()
            }
        default: break
        }
    }

    /// User toggle: animated expand/collapse; `restoreExpansion` never animates.
    func toggle(_ n: SidebarNode, animated: Bool) {
        let expand = !outline.isItemExpanded(n)
        if animated, Motion.full, SidebarFX.canAnimate(outline) {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Motion.base
                ctx.timingFunction = Motion.std
                if expand { outline.animator().expandItem(n) } else { outline.animator().collapseItem(n) }
            }
            scheduleSettleCheck()
        } else {
            // In place it slides the rows below, and without a display that slide never ends: rebuild
            // in the new state right away instead.
            withoutAnimation { if expand { outline.expandItem(n) } else { outline.collapseItem(n) } }
            reload(forceFull: true)
        }
    }

    @objc func disclosureClicked(_ sender: NSView) {
        let row = outline.row(for: sender)
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode else { return }
        toggle(n, animated: true)
    }

    @objc func closeRowClicked(_ sender: NSView) {
        let row = outline.row(for: sender)
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode, case .session(let id) = n.kind else { return }
        manager.requestClose(id)
    }

    @objc func reopenRowClicked(_ sender: NSView) {
        let row = outline.row(for: sender)
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode, case .closed(let id) = n.kind else { return }
        manager.reopen(id)
    }

    @objc func doubleClicked() {
        guard outline.clickedRow >= 0, let n = outline.item(atRow: outline.clickedRow) as? SidebarNode else { return }
        switch n.kind {
        case .closed(let id): manager.reopen(id)
        case .background(let job):
            if let a = manager.background.first(where: { $0.id == job }) { manager.attach(a) }
        case .folder: toggle(n, animated: true)
        case .session(let id): promptRename(id)
        default: break
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        if case .states? = (item as? SidebarNode)?.kind { return false }
        return true
    }

    func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, expanded: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, expanded: false) }

    private func expansionChanged(_ notification: Notification, expanded: Bool) {
        guard let n = notification.userInfo?["NSObject"] as? SidebarNode else { return }
        switch n.kind {
        case .folder(let id): manager.setExpanded(id, expanded)
        case .closedHeader: manager.env.sidebarDefaults.set(expanded, forKey: "sidebar.closed.expanded")
        case .botsHeader: manager.env.sidebarDefaults.set(!expanded, forKey: "sidebar.bots.collapsed")
        case .backgroundHeader: manager.env.sidebarDefaults.set(!expanded, forKey: "sidebar.background.collapsed")
        case .device(let d): manager.setDeviceCollapsed(d, !expanded)
        case .closedDevice(let d):
            let key = Workspace.deviceKey(d)
            var list = closedCollapsed.filter { $0 != key }
            if !expanded { list.append(key) }
            // Only devices still listed (a removed server's while it has closed sessions): keys don't pile up.
            let listed = node(.closedHeader).children.compactMap { (n: SidebarNode) -> String? in
                if case .closedDevice(let d) = n.kind { return Workspace.deviceKey(d) }
                return nil
            }
            let known = Set((manager.workspace.devices ?? []).map(Workspace.deviceKey) + listed)
            closedCollapsed = list.filter(known.contains)
        default: break
        }
        let row = outline.row(forItem: n)
        if row >= 0 { configure(outline.view(atColumn: 0, row: row, makeIfNecessary: false), for: n, animated: !restoring) }
        guard !restoring else { return }
        if !commandHints.isEmpty { setCommandHeld(true) }
        refreshEdgeChips(animated: true)
        updateFades()
    }

    // MARK: Drag and drop

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let n = item as? SidebarNode else { return nil }
        let token: String
        switch n.kind {
        case .session(let id): token = "s:\(id.uuidString)"
        case .folder(let id): token = "f:\(id.uuidString)"
        case .closed(let id): token = "c:\(id.uuidString)"
        case .room(let id): token = "b:\(id.uuidString)"
        default: return nil
        }
        let pb = NSPasteboardItem()
        pb.setString(token, forType: Self.dragType)
        return pb
    }

    private func dragged(_ info: NSDraggingInfo) -> (kind: Character, id: UUID)? {
        guard let s = info.draggingPasteboard.pasteboardItems?.first?.string(forType: Self.dragType),
              let kind = s.first, let id = UUID(uuidString: String(s.dropFirst(2))) else { return nil }
        return (kind, id)
    }

    /// Where among the bots and channels a dragged one goes; nil: not over them.
    private func roomIndex(_ info: NSDraggingInfo, _ room: UUID, item: Any?, index: Int) -> Int? {
        let header = node(.botsHeader)
        guard let n = item as? SidebarNode else { return nil }
        var at = index
        if case .room = n.kind, let i = header.children.firstIndex(where: { $0 === n }) {
            let rect = outline.rect(ofRow: outline.row(forItem: n)), y = outline.convert(info.draggingLocation, from: nil).y
            at = y > rect.midY ? i + 1 : i
        } else if n !== header || index == NSOutlineViewDropOnItemIndex { return nil }
        let bots = manager.bots.bots.count
        return manager.bots.bot(room) != nil ? min(at, bots) : max(at, bots)
    }

    /// Resolves a proposed drop to (folder, index in the model's tree); nil when it's not a valid place.
    private func destination(item: Any?, index: Int) -> (folder: UUID?, index: Int?)? {
        let treeCount = manager.workspace.tree.count
        guard let n = item as? SidebarNode else {
            // Between device groups: no place of its own.
            guard manager.workspace.devices == nil else { return nil }
            return (nil, index == NSOutlineViewDropOnItemIndex ? treeCount : min(index, treeCount))
        }
        switch n.kind {
        case .folder(let id):
            return (id, index == NSOutlineViewDropOnItemIndex ? nil : index)
        case .device(let d):
            return (nil, treeIndex(device: d, index == NSOutlineViewDropOnItemIndex ? Int.max : index))
        case .session(let id):
            guard let parent = manager.workspace.parent(of: id) else { return nil }
            let siblings = manager.workspace.children(of: parent)
            let i = siblings.firstIndex { $0.id == id }.map { $0 + 1 }
            return (parent, i)
        default:
            return nil
        }
    }

    /// The tree index of child `index` of device group `d` (past its last: right after that one).
    func treeIndex(device d: UUID?, _ index: Int) -> Int {
        let ws = manager.workspace
        let mine = ws.tree.indices.filter { ws.device(ws.tree[$0]) == d && !ws.listed([ws.tree[$0]]).isEmpty }
        if index < mine.count { return mine[max(index, 0)] }
        return mine.last.map { $0 + 1 } ?? ws.tree.count
    }

    /// Tree index `i` as a child index of device group `d`.
    func groupIndex(device d: UUID?, _ i: Int) -> Int {
        let ws = manager.workspace
        return ws.tree.indices.filter { $0 < i && ws.device(ws.tree[$0]) == d && !ws.listed([ws.tree[$0]]).isEmpty }.count
    }

    /// The device a dragged item runs on.
    private func device(of drag: (kind: Character, id: UUID)) -> UUID? {
        drag.kind == "f" ? manager.workspace.folders[drag.id]?.host : manager.workspace.sessions[drag.id]?.host
    }

    /// The device a drop lands on: its folder's, else the group or row it was proposed on.
    private func device(at dest: (folder: UUID?, index: Int?), proposed item: Any?) -> UUID? {
        if let f = dest.folder { return manager.workspace.folders[f]?.host }
        switch (item as? SidebarNode)?.kind {
        case .device(let d)?: return d
        case .session(let id)?: return manager.workspace.sessions[id]?.host
        case .folder(let id)?: return manager.workspace.folders[id]?.host
        default: return nil
        }
    }

    /// A folder dragged over the top or bottom third of another folder's row lands before or after it,
    /// only the middle drops it in (AppKit nests below an open folder's row and on most of the row).
    func besideFolder(_ info: NSDraggingInfo, dragged: UUID) -> (item: Any?, index: Int)? {
        let point = outline.convert(info.draggingLocation, from: nil)
        let row = outline.row(at: point)
        guard row >= 0, let n = outline.item(atRow: row) as? SidebarNode, case .folder(let id) = n.kind,
              id != dragged else { return nil }
        let rect = outline.rect(ofRow: row)
        var fraction = (point.y - rect.minY) / max(rect.height, 1)
        if !outline.isFlipped { fraction = 1 - fraction }
        guard fraction < 1 / 3 || fraction > 2 / 3, let parent = manager.workspace.parent(of: id),
              let i = manager.workspace.children(of: parent).firstIndex(where: { $0.id == id }) else { return nil }
        let at = fraction > 2 / 3 ? i + 1 : i
        if parent == nil, manager.workspace.devices != nil {
            let d = manager.workspace.folders[id]?.host
            return (nodes[.device(d)], groupIndex(device: d, at))
        }
        return (parent.flatMap { nodes[.folder($0)] }, at)
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        // The narrowed list has no places to drop on; a session still goes to a card.
        guard manager.stateList == nil, let drag = dragged(info) else { outline.showDrop(.none); return [] }
        if drag.kind == "b" {
            guard let i = roomIndex(info, drag.id, item: item, index: index) else { outline.showDrop(.none); return [] }
            outlineView.setDropItem(node(.botsHeader), dropChildIndex: i)
            outline.showDrop(dropMark(folder: node(.botsHeader), index: i))
            return .move
        }
        var item = item, index = index
        if drag.kind == "f", let beside = besideFolder(info, dragged: drag.id) { (item, index) = beside }
        guard let dest = destination(item: item, index: index) else { outline.showDrop(.none); return [] }
        let grouped = manager.workspace.devices != nil
        // Sessions stay on the device they run on.
        if grouped, device(at: dest, proposed: item) != device(of: drag) { outline.showDrop(.none); return [] }
        if drag.kind == "f", let target = dest.folder {
            // No folder into itself or its descendants.
            var current: UUID? = target
            while let c = current {
                if c == drag.id { outline.showDrop(.none); return [] }
                current = manager.workspace.parent(of: c) ?? nil
            }
        }
        // Retarget so the drop lands where the mark shows.
        var targetNode: SidebarNode? = dest.folder.flatMap { nodes[.folder($0)] }
        var shownIndex = dest.index
        if grouped, dest.folder == nil {
            let d = device(of: drag)
            targetNode = nodes[.device(d)]
            shownIndex = dest.index.map { groupIndex(device: d, $0) }
        }
        outlineView.setDropItem(targetNode, dropChildIndex: shownIndex ?? NSOutlineViewDropOnItemIndex)
        outline.showDrop(dropMark(folder: targetNode, index: shownIndex))
        return .move
    }

    /// The line where child `index` of `folder` (nil = top level) would go; nil index = into the folder.
    func dropMark(folder: SidebarNode?, index: Int?) -> SidebarOutlineView.DropMark {
        let folderRow = folder.map { outline.row(forItem: $0) } ?? -1
        // Top level: the tree's nodes come first in `roots`, before the section headers.
        let children = folder?.children ?? Array(roots.prefix(manager.workspace.tree.count))
        let into: SidebarOutlineView.DropMark = folderRow >= 0 ? .into(row: folderRow) : .none
        guard let index, folder == nil || outline.isItemExpanded(folder) else { return into }
        let x = SidebarOutlineView.cellX(level: folder == nil ? 0 : outline.effectiveLevel(folderRow) + 1)
        if index < children.count {
            let row = outline.row(forItem: children[index])
            return row >= 0 ? .line(y: outline.rect(ofRow: row).minY, x: x) : into
        }
        // After the last child: below everything it shows.
        var last = children.last ?? folder
        while let n = last, outline.isItemExpanded(n), let child = n.children.last { last = child }
        guard let end = last.map({ outline.row(forItem: $0) }), end >= 0 else { return into }
        return .line(y: outline.rect(ofRow: end).maxY, x: x)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let drag = dragged(info) else { return false }
        if drag.kind == "b" {
            guard let i = roomIndex(info, drag.id, item: item, index: index) else { return false }
            manager.bots.move(drag.id, to: i)
            return true
        }
        let dest: (folder: UUID?, index: Int?)
        if let n = item as? SidebarNode, case .folder(let id) = n.kind {
            dest = (id, index == NSOutlineViewDropOnItemIndex ? nil : index)
        } else if let n = item as? SidebarNode, case .device(let d) = n.kind {
            guard d == device(of: drag) else { return false }
            dest = (nil, treeIndex(device: d, index == NSOutlineViewDropOnItemIndex ? Int.max : index))
        } else if item == nil, manager.workspace.devices == nil {
            dest = (nil, index == NSOutlineViewDropOnItemIndex ? nil : index)
        } else {
            return false
        }
        if drag.kind == "c" {
            manager.reopen(drag.id, folder: .some(dest.folder), at: dest.index)
            return true
        }
        return manager.move(drag.id, to: dest.folder, at: dest.index)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        let row = outline.clickedRow
        populate(menu, for: row >= 0 ? outline.item(atRow: row) as? SidebarNode : nil)
    }

    /// Context menu for a row (nil = empty area).
    func populate(_ menu: NSMenu, for node: SidebarNode?) {
        menu.removeAllItems()
        guard let n = node else {
            menu.addItem(chainItem("New Shell", #selector(MainWindowController.newShell(_:))))
            menu.addItem(item("New Folder", #selector(newFolderAtRoot), represented: nil))
            return
        }
        switch n.kind {
        case .session(let id):
            menu.addItem(item("Rename…", #selector(renameClicked(_:)), represented: id))
            menu.addItem(moveToFolderItem(id))
            if manager.workspace.sessions[id]?.host == nil {
                menu.addItem(item("Reveal Directory in Finder", #selector(revealClicked(_:)), represented: id))
            }
            if let cmd = manager.workspace.sessions[id]?.reopenInput {
                menu.addItem(item("Copy Resume Command", #selector(copyCommand(_:)), represented: cmd))
            }
            if let sel = manager.workspace.selected, sel != id, manager.live[sel] != nil, manager.live[id] != nil,
               !manager.sideBySide(sel).contains(id) {
                menu.addItem(item("Show Side by Side", #selector(sideBySideClicked(_:)), represented: id))
            }
            if manager.sideBySide(id).count > 1 {
                menu.addItem(item("Show Separately", #selector(separatelyClicked(_:)), represented: id))
            }
            menu.addItem(.separator())
            menu.addItem(item("Close Session", #selector(closeClicked(_:)), represented: id))
            if let job = manager.workspace.sessions[id]?.bgJobId {
                menu.addItem(item("Close and End Background Job…", #selector(endJobClicked(_:)), represented: job))
            }
        case .folder(let id):
            menu.addItem(item("New Shell Here", #selector(newShellInFolder(_:)), represented: id))
            if manager.agents(on: manager.workspace.folders[id]?.host).contains(.claude) {
                menu.addItem(item("New Claude Session Here", #selector(newClaudeInFolder(_:)), represented: id))
            }
            menu.addItem(item("New Subfolder", #selector(newSubfolder(_:)), represented: id))
            menu.addItem(.separator())
            menu.addItem(item("Rename…", #selector(renameClicked(_:)), represented: id))
            // A folder's sessions stay on their device: only an empty one changes where it starts them.
            if !manager.workspace.settings.hosts.isEmpty, manager.workspace.children(of: id).isEmpty { menu.addItem(runOnItem(id)) }
            // A directory picked here means nothing on a host.
            if manager.workspace.folders[id]?.host == nil {
                menu.addItem(item("Set Default Directory…", #selector(setFolderDirectory(_:)), represented: id))
            }
            menu.addItem(defaultFolderItem(id))
            if manager.workspace.folders[id]?.directory != nil, manager.workspace.folders[id]?.host == nil {
                menu.addItem(item("Clear Default Directory", #selector(clearFolderDirectory(_:)), represented: id))
            }
            menu.addItem(.separator())
            menu.addItem(item("Delete Folder (keep sessions)", #selector(deleteFolderClicked(_:)), represented: id))
        case .closed(let id):
            menu.addItem(item("Reopen", #selector(reopenClicked(_:)), represented: id))
            if let cmd = manager.workspace.sessions[id]?.reopenInput {
                menu.addItem(item("Copy Resume Command", #selector(copyCommand(_:)), represented: cmd))
            }
            menu.addItem(item("Remove from List", #selector(forgetClicked(_:)), represented: id))
        case .closedHeader:
            menu.addItem(item("Remove All Closed from List…", #selector(forgetAllClosed), represented: nil))
        case .background(let job):
            menu.addItem(item("Attach in New Session", #selector(attachClicked(_:)), represented: job))
            menu.addItem(.separator())
            menu.addItem(item("End Job…", #selector(endJobClicked(_:)), represented: job))
        case .botsHeader:
            menu.addItem(chainItem("New Bot…", #selector(MainWindowController.newBot(_:))))
            menu.addItem(chainItem("New Channel…", #selector(MainWindowController.newChannel(_:))))
        case .room(let id):
            menu.addItem(item("Edit…", #selector(editRoomClicked(_:)), represented: id))
            menu.addItem(.separator())
            menu.addItem(item("Delete…", #selector(deleteRoomClicked(_:)), represented: id))
        case .backgroundHeader:
            menu.addItem(item("Refresh", #selector(refreshBackground), represented: nil))
        case .device(let d):
            // Only a saved server (or this Mac) can start something.
            if d == nil || manager.workspace.settings.hosts.contains(where: { $0.id == d }) {
                menu.addItem(item("New Shell Here", #selector(newShellOnDevice(_:)), represented: d as Any))
                menu.addItem(item("New Folder", #selector(newFolderOnDevice(_:)), represented: d as Any))
            } else if let d {
                menu.addItem(item("Remove from This Mac…", #selector(forgetServerClicked(_:)), represented: d))
            }
        case .states: break
        case .closedDevice(let d):
            if let d, !manager.workspace.settings.hosts.contains(where: { $0.id == d }) {
                menu.addItem(item("Remove from This Mac…", #selector(forgetServerClicked(_:)), represented: d))
            }
        }
    }

    @objc func addBotClicked(_ sender: NSView) {
        let menu = NSMenu()
        populate(menu, for: node(.botsHeader))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
    }

    @objc func editRoomClicked(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { delegate?.sidebarEditRoom($0) } }
    @objc func deleteRoomClicked(_ sender: NSMenuItem) { (sender.representedObject as? UUID).map { delegate?.sidebarDeleteRoom($0) } }

    /// A removed server's sessions, search entries and copied conversations leave this Mac, after asking.
    @objc func forgetServerClicked(_ sender: NSMenuItem) {
        guard let host = sender.representedObject as? UUID else { return }
        let count = manager.workspace.sessions.values.filter { $0.host == host && manager.live[$0.id] == nil }.count
        Presenter.confirm("Remove \(manager.serverName(host))'s sessions from this Mac?",
                          "\(count) \(count == 1 ? "session" : "sessions"), their search entries and the copied conversations are deleted here. "
                              + "Nothing changes on the server.", button: "Remove", on: view.window) { [weak self] in
            self?.manager.forgetHost(host)
        }
    }

    private func item(_ title: String, _ action: Selector, represented: Any? = nil) -> NSMenuItem {
        let mi = NSMenuItem(title: title, action: action, keyEquivalent: "")
        mi.target = self
        mi.representedObject = represented
        return mi
    }

    /// Menu item dispatched through the responder chain (window controller actions).
    private func chainItem(_ title: String, _ action: Selector) -> NSMenuItem {
        NSMenuItem(title: title, action: action, keyEquivalent: "")
    }

    /// "New Claude sessions go here" toggles per agent kind.
    private func defaultFolderItem(_ id: UUID) -> NSMenuItem {
        let mi = NSMenuItem(title: "Default Folder for New", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for agent in AgentKind.allCases
        where manager.agents(on: manager.workspace.folders[id]?.host).contains(agent) || manager.workspace.defaults(for: agent).folder == id {
            let entry = item(agent == .shell ? "Shells" : "\(agent.displayName) Sessions", #selector(toggleDefaultFolder(_:)),
                             represented: [id, agent.rawValue] as [Any])
            entry.state = manager.workspace.defaults(for: agent).folder == id ? .on : .off
            sub.addItem(entry)
        }
        mi.submenu = sub
        return mi
    }

    /// Where the folder's new sessions start: this Mac or a saved server.
    private func runOnItem(_ id: UUID) -> NSMenuItem {
        let mi = NSMenuItem(title: "New Sessions Run On", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let current = manager.workspace.folders[id]?.host
        let mac = item("This Mac", #selector(runOnClicked(_:)), represented: [id, Optional<UUID>.none] as [Any?])
        mac.state = current == nil ? .on : .off
        sub.addItem(mac)
        sub.addItem(.separator())
        for h in manager.workspace.settings.hosts {
            let e = item(h.name, #selector(runOnClicked(_:)), represented: [id, h.id] as [Any?])
            e.state = current == h.id ? .on : .off
            sub.addItem(e)
        }
        mi.submenu = sub
        return mi
    }

    @objc func runOnClicked(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any?], let id = pair[0] as? UUID else { return }
        manager.setFolderHost(id, pair[1] as? UUID)
    }

    @objc func toggleDefaultFolder(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any], let id = pair[0] as? UUID,
              let raw = pair[1] as? String, let agent = AgentKind(rawValue: raw) else { return }
        var d = manager.workspace.defaults(for: agent)
        d.folder = d.folder == id ? nil : id
        manager.setAgentDefaults(d, for: agent)
    }

    private func moveToFolderItem(_ id: UUID) -> NSMenuItem {
        let mi = NSMenuItem(title: "Move to Folder", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let top = item("Top Level", #selector(moveToFolder(_:)), represented: [id, Optional<UUID>.none] as [Any?])
        sub.addItem(top)
        sub.addItem(.separator())
        let host = manager.workspace.sessions[id]?.host, grouped = manager.workspace.devices != nil
        for f in manager.workspace.folders.values.filter({ f in
            // Not one that holds only bots' sessions.
            let children = manager.workspace.children(of: f.id)
            return (!grouped || f.host == host) && (children.isEmpty || !manager.workspace.listed(children).isEmpty)
        }).sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
            sub.addItem(item(f.name, #selector(moveToFolder(_:)), represented: [id, f.id] as [Any?]))
        }
        sub.addItem(.separator())
        sub.addItem(item("New Folder…", #selector(moveToNewFolder(_:)), represented: id))
        mi.submenu = sub
        return mi
    }

    @objc func renameClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        promptRename(id)
    }

    func promptRename(_ id: UUID) {
        let ws = manager.workspace
        let current = ws.folders[id]?.name ?? ws.sessions[id].map { r in displayTitle(r, manager.status(id) ?? LiveStatus()) } ?? ""
        prompt(title: ws.folders[id] != nil ? "Rename Folder" : "Rename Session", value: current) { [weak self] name in
            self?.manager.rename(id, to: name)
        }
    }

    /// Made only once confirmed: Cancel or Esc leaves nothing behind.
    func promptNewFolder(in parent: UUID?) {
        prompt(title: "New Folder", value: "New Folder") { [weak self] name in
            _ = self?.manager.newFolder(name: name, in: parent)
            // Only the whole list has folders.
            self?.manager.setShownStates([])
        }
    }

    private func prompt(title: String, value: String, completion: @escaping (String) -> Void) {
        let alert = NSAlert(title)
        let field = NSTextField(string: value)
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        Presenter.alert(alert, view.window) { response in
            if response == .alertFirstButtonReturn { completion(field.stringValue) }
        }
    }

    @objc func moveToFolder(_ sender: NSMenuItem) {
        guard let pair = sender.representedObject as? [Any?], let id = pair[0] as? UUID else { return }
        manager.move(id, to: pair[1] as? UUID, at: nil)
    }

    @objc func moveToNewFolder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        prompt(title: "New Folder", value: "New Folder") { [weak self] name in
            guard let self else { return }
            let folder = self.manager.newFolder(name: name, host: self.manager.workspace.sessions[id]?.host)
            self.manager.move(id, to: folder, at: nil)
        }
    }

    @objc func revealClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        let dir = manager.status(id)?.cwd ?? manager.workspace.sessions[id]?.cwd ?? NSHomeDirectory()
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: dir)])
    }

    @objc func copyCommand(_ sender: NSMenuItem) {
        guard let cmd = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
    }

    /// Next to the selected session, on the right of what has focus there.
    @objc func sideBySideClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let sel = manager.workspace.selected else { return }
        manager.showBeside(id, of: sel)
    }

    @objc func separatelyClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.showSeparately(id)
    }

    @objc func closeClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.requestClose(id)
    }

    @objc func reopenClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.reopen(id)
    }

    @objc func forgetClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.forget(id)
    }

    /// ⌘W on a closed session's preview: it leaves the Closed list and the next closed one shows, so
    /// repeated ⌘W clears the list (after the last, the selected session shows again). False when no
    /// closed session is selected.
    func forgetSelectedClosed() -> Bool {
        guard outline.selectedRow >= 0, let n = outline.item(atRow: outline.selectedRow) as? SidebarNode,
              case .closed(let id) = n.kind else { return false }
        let list = node(.closedHeader).children.flatMap { $0.children.isEmpty ? [$0] : $0.children }
        let i = list.firstIndex { $0 === n } ?? 0
        let next = list.indices.contains(i + 1) ? list[i + 1] : (i > 0 ? list[i - 1] : nil)
        manager.forget(id)
        if let next, case let row = outline.row(forItem: next), row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
        }
        return true
    }

    @objc func forgetAllClosed() {
        Presenter.confirm("Remove all closed sessions from the list?", "Agent transcripts stay on disk and in search.",
                          button: "Remove", on: view.window) { [weak self] in self?.manager.forgetAllClosed() }
    }

    @objc func attachClicked(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? String,
              let a = manager.background.first(where: { $0.id == job }) else { return }
        manager.attach(a)
    }

    /// Closing an attached session or the app leaves a job running in Claude's background service; this ends it.
    @objc func endJobClicked(_ sender: NSMenuItem) {
        guard let job = sender.representedObject as? String else { return }
        let name = manager.background.first { $0.id == job }?.name ?? job
        Presenter.confirm("End the background job “\(name)”?", "Claude stops it and removes it from the list. The conversation "
            + "is kept: claude --resume lists it. A worktree with unsaved changes or unpushed commits stays.",
            button: "End Job", on: view.window) { [weak self] in self?.manager.endBackgroundJob(job) }
    }

    @objc func refreshBackground() { manager.reloadBackground() }

    @objc func newFolderAtRoot() {
        promptNewFolder(in: nil)
    }

    @objc func newSubfolder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        promptNewFolder(in: id)
    }

    @objc func newShellOnDevice(_ sender: NSMenuItem) {
        manager.newSession(agent: .shell, folder: .some(nil), host: .some(sender.representedObject as? UUID))
    }

    @objc func newFolderOnDevice(_ sender: NSMenuItem) {
        let host = sender.representedObject as? UUID
        prompt(title: "New Folder", value: "New Folder") { [weak self] name in
            guard let self else { return }
            self.manager.newFolder(name: name, at: self.treeIndex(device: host, Int.max), host: host)
        }
    }

    @objc func newShellInFolder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.newSession(agent: .shell, folder: .some(id))
    }

    @objc func newClaudeInFolder(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        if let delegate { delegate.sidebarNewSession(.claude, folder: id) } else { manager.newSession(agent: .claude, folder: .some(id)) }
    }

    @objc func setFolderDirectory(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        Presenter.chooseDirectory(start: manager.workspace.folders[id]?.directory, prompt: "Use for Folder",
                                  window: view.window) { [weak self] url in
            if let url { self?.manager.setFolderDirectory(id, url.path) }
        }
    }

    @objc func clearFolderDirectory(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.setFolderDirectory(id, nil)
    }

    @objc func deleteFolderClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        manager.deleteFolder(id)
    }

    /// Folder of the current selection, used by "New Folder" and new sessions.
    var selectedFolder: UUID? {
        guard outline.selectedRow >= 0, let n = outline.item(atRow: outline.selectedRow) as? SidebarNode else { return nil }
        if case .folder(let id) = n.kind { return id }
        return nil
    }

    func focus() { view.window?.makeFirstResponder(outline) }
}
