import AppKit
import CorralCore

/// Where a search hit lives relative to Corral: decides the tag, the scope and what Enter does.
enum SearchPlace: Equatable {
    case open, closed, outside

    /// Footer label for Enter on this hit.
    var action: String {
        switch self {
        case .open: return "Focus session"
        case .closed: return "Reopen session"
        case .outside: return "Resume in new session"
        }
    }
}

extension NSAttributedString.Key {
    /// Marks matched terms in search snippets; `SnippetView` draws the accent wash behind them.
    static let searchMatch = NSAttributedString.Key("CorralSearchMatch")
}

/// ⌘K: full-text search over every Claude/OpenCode/PI transcript and closed shell scrollback.
/// Enter focuses an open session, reopens a closed one, or resumes the transcript in a new session.
/// Only present/dismiss (M25/M26) and the scope glide (M27) animate; typing, results and ↑↓ never do (M28).
final class SearchPanelController: NSWindowController, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSWindowDelegate {
    static let size = NSSize(width: 680, height: 460)
    static let headerHeight: CGFloat = 52
    static let scopeHeight: CGFloat = 36
    static let footerHeight: CGFloat = 30
    /// "Searching…" shows only when a query takes longer than this, so fast keystrokes never flicker.
    static var searchingDelay = 0.12

    let manager: SessionManager
    let surface = PanelSurfaceView()
    let field = NSTextField()
    let filter = ScopeChips(labels: ["All", "Open", "Closed", "Not in Corral"])
    let table = SearchResultsTable()
    let status = NSTextField(labelWithString: "")
    let clearButton = ClearButton()
    let escKey = KeyCap(KeyHint.format("\u{1b}", []), surface: .elevated)
    let footerKey = KeyCap(KeyHint.format("\r", []), surface: .elevated)
    let footerAction = NSTextField(labelWithString: "")
    let emptyView = NSStackView()
    let emptyTitle = NSTextField(labelWithString: "")
    let emptyHint = NSTextField(labelWithString: "")
    private let searchGlyph = GlyphView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
    private let emptyGlyph = GlyphView(frame: NSRect(x: 0, y: 0, width: 40, height: 36))
    let scroll = NSScrollView()
    /// → on a result: its details and matching messages, in place of the list (← / esc back).
    let preview = SearchPreviewView()
    private(set) var previewShown = false
    private var previewGeneration = 0
    private let headerRule = HairlineView()
    private let footerRule = HairlineView()
    private(set) var footerKeys: [KeyCap] = []
    private(set) var footerLabels: [NSTextField] = []

    var hits: [SearchHit] = []
    private(set) var shown: [SearchHit] = []
    private(set) var shownPlaces: [SearchPlace] = []
    private var generation = 0
    private var pending: DispatchWorkItem?
    private var searching: DispatchWorkItem?
    /// Bumped by every present, dismiss and open, so a stale fade-out never orders out a re-presented panel.
    private(set) var presentation = 0
    private(set) var staggerPending = false
    private var presentedAt: CFTimeInterval = 0
    /// True once a result set has been applied (the empty state never shows before the first answer).
    private(set) var searched = false

    init(manager: SessionManager) {
        self.manager = manager
        let panel = SearchPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.title = "Search Sessions"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = true
        panel.isMovableByWindowBackground = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        super.init(window: panel)
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.cancel() }
        panel.queryField = field
        buildUI()
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .corralThemeDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scroll.contentView)
    }

    required init?(coder: NSCoder) { fatalError() }

    deinit { NotificationCenter.default.removeObserver(self) }

    // MARK: Building

    private func buildUI() {
        guard let panel = window else { return }
        panel.contentView = surface
        panel.initialFirstResponder = field

        searchGlyph.symbol = "magnifyingglass"
        searchGlyph.size = 15
        searchGlyph.weight = .regular
        searchGlyph.layerContentsPlacement = .center

        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.isEditable = true
        field.isSelectable = true
        field.font = Fonts.query
        field.cell?.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Search sessions")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        clearButton.target = self
        clearButton.action = #selector(clearQuery)
        clearButton.isHidden = true

        filter.target = self
        filter.action = #selector(filterChanged)
        filter.setAccessibilityLabel("Scope")
        status.font = Fonts.statusline
        status.alignment = .right
        status.setContentCompressionResistancePriority(.required, for: .horizontal)

        let column = NSTableColumn(identifier: .init("hit"))
        column.resizingMask = .autoresizingMask
        column.width = Self.size.width - 16
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.gridStyleMask = []
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.usesAutomaticRowHeights = false
        table.rowSizeStyle = .custom
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.selectionHighlightStyle = .none   // SearchRowView draws the pill; AppKit's own highlight stays off
        table.focusRingType = .none
        table.refusesFirstResponder = true
        table.allowsEmptySelection = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected)
        table.setAccessibilityLabel("Results")
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 8, right: 0)
        scroll.contentView.postsBoundsChangedNotifications = true

        emptyGlyph.symbol = "text.magnifyingglass"
        emptyGlyph.size = 28
        emptyGlyph.weight = .regular
        emptyGlyph.layerContentsPlacement = .center
        emptyTitle.font = Fonts.pageBody
        emptyTitle.lineBreakMode = .byTruncatingMiddle
        emptyTitle.alignment = .center
        emptyHint.font = Fonts.caption
        emptyHint.alignment = .center
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 4
        for v in [emptyGlyph, emptyTitle, emptyHint] { emptyView.addArrangedSubview(v) }
        emptyView.setCustomSpacing(10, after: emptyGlyph)
        emptyView.isHidden = true

        footerAction.font = Fonts.captionMedium
        footerKey.isHidden = true
        let hints = NSStackView()
        hints.orientation = .horizontal
        hints.spacing = 5
        // "tab" is spelled out like "esc": the ⇥ glyph is ~5 pt wide in mono 10.5 and barely legible.
        for (key, text) in [("→", "Details"), ("↑↓", "Navigate"), ("tab", "Scope"), (KeyHint.format("\u{1b}", []), "Close")] {
            let cap = KeyCap(key, surface: .elevated)
            let label = NSTextField(labelWithString: text)
            label.font = Fonts.caption
            footerKeys.append(cap)
            footerLabels.append(label)
            hints.addArrangedSubview(cap)
            hints.addArrangedSubview(label)
            if text != "Close" { hints.setCustomSpacing(14, after: label) }
        }

        preview.isHidden = true
        // Layers for the → slide.
        preview.wantsLayer = true
        scroll.wantsLayer = true
        for v: NSView in [searchGlyph, field, clearButton, escKey, headerRule, filter, status, scroll, preview, emptyView,
                          footerRule, footerKey, footerAction, hints] {
            v.translatesAutoresizingMaskIntoConstraints = false
            surface.addSubview(v)
        }
        let header = Self.headerHeight / 2
        let scopeMid = Self.headerHeight + 1 + Self.scopeHeight / 2
        let footerMid = Self.footerHeight / 2
        NSLayoutConstraint.activate([
            searchGlyph.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 16),
            searchGlyph.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: header),
            searchGlyph.widthAnchor.constraint(equalToConstant: 20),
            searchGlyph.heightAnchor.constraint(equalToConstant: 20),
            // 6 + the glyph frame's 2.5 pt padding + the field's text inset ≈ the 10 pt gap of §3.15.
            field.leadingAnchor.constraint(equalTo: searchGlyph.trailingAnchor, constant: 6),
            field.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: header),
            field.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -8),
            clearButton.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: header),
            clearButton.trailingAnchor.constraint(equalTo: escKey.leadingAnchor, constant: -10),
            escKey.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: header),
            escKey.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -16),

            headerRule.topAnchor.constraint(equalTo: surface.topAnchor, constant: Self.headerHeight),
            headerRule.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1),

            filter.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 14),
            filter.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: scopeMid),
            status.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -16),
            status.centerYAnchor.constraint(equalTo: surface.topAnchor, constant: scopeMid),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: filter.trailingAnchor, constant: 12),

            scroll.topAnchor.constraint(equalTo: surface.topAnchor, constant: Self.headerHeight + 1 + Self.scopeHeight),
            scroll.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 8),
            scroll.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -8),
            scroll.bottomAnchor.constraint(equalTo: footerRule.topAnchor),
            preview.topAnchor.constraint(equalTo: scroll.topAnchor),
            preview.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: scroll.bottomAnchor),

            emptyView.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyView.centerYAnchor.constraint(equalTo: scroll.centerYAnchor, constant: -8),
            emptyView.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            emptyTitle.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
            emptyGlyph.widthAnchor.constraint(equalToConstant: 40),
            emptyGlyph.heightAnchor.constraint(equalToConstant: 36),

            footerRule.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -Self.footerHeight),
            footerRule.leadingAnchor.constraint(equalTo: surface.leadingAnchor),
            footerRule.trailingAnchor.constraint(equalTo: surface.trailingAnchor),
            footerRule.heightAnchor.constraint(equalToConstant: 1),
            footerKey.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 16),
            footerKey.centerYAnchor.constraint(equalTo: surface.bottomAnchor, constant: -footerMid),
            footerAction.leadingAnchor.constraint(equalTo: footerKey.trailingAnchor, constant: 6),
            footerAction.centerYAnchor.constraint(equalTo: surface.bottomAnchor, constant: -footerMid),
            hints.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -16),
            hints.centerYAnchor.constraint(equalTo: surface.bottomAnchor, constant: -footerMid),
            hints.leadingAnchor.constraint(greaterThanOrEqualTo: footerAction.trailingAnchor, constant: 16),
        ])
    }

    // MARK: Theme

    @objc private func themeChanged() { MainActor.assumeIsolated { applyTheme() } }

    func applyTheme() {
        let t = Theme.tokens
        let r = t.ramp(.elevated)
        window?.appearance = t.chromeAppearance
        surface.needsDisplay = true
        headerRule.needsDisplay = true
        footerRule.needsDisplay = true
        searchGlyph.color = r.secondary
        emptyGlyph.color = r.tertiary
        field.textColor = r.primary
        field.placeholderAttributedString = NSAttributedString(
            string: "Search sessions, prompts, commands…", attributes: [.font: Fonts.query, .foregroundColor: r.tertiary])
        status.textColor = r.tertiary
        emptyTitle.textColor = r.secondary
        emptyHint.textColor = r.tertiary
        footerAction.textColor = r.secondary
        for label in footerLabels { label.textColor = r.tertiary }
        filter.refreshColors()
        clearButton.refresh()
        styleFieldEditor()
        if searched {
            let selected = table.selectedRow
            table.reloadData()
            if selected >= 0, selected < shown.count { table.selectRowIndexes([selected], byExtendingSelection: false) }
            table.enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
        }
        refreshShadow()
    }

    /// Caret and selection in the hue-guarded accent: the raw system accent may be amber (principle 2).
    func styleFieldEditor() {
        guard let editor = window?.fieldEditor(false, for: field) as? NSTextView else { return }
        let t = Theme.tokens
        editor.insertionPointColor = t.accent
        editor.selectedTextAttributes = [.backgroundColor: t.accent.withAlphaComponent(t.isChromeDark ? 0.30 : 0.22),
                                         .foregroundColor: t.ramp(.elevated).primary]
    }

    /// The window server derives the shadow from what the surface drew: lay out, draw and commit the
    /// layers first (a window-level displayIfNeeded leaves layer-backed views to the next commit), then recompute.
    func refreshShadow() {
        guard let panel = window, panel.isVisible else { return }
        surface.layoutSubtreeIfNeeded()
        surface.displayIfNeeded()
        CATransaction.flush()
        panel.invalidateShadow()
    }

    // MARK: Present / dismiss

    func present(over parent: NSWindow?) {
        guard let panel = window else { return }
        let fresh = !panel.isVisible
        invalidatePendingDismiss()
        panel.appearance = Theme.tokens.chromeAppearance
        if fresh {
            manager.ensureWatchers()
            if previewShown { hidePreview() }
            panel.setFrameOrigin(Self.origin(size: panel.frame.size, parent: parent?.frame,
                                             screen: (parent?.screen ?? NSScreen.main)?.visibleFrame))
            if Motion.enabled { panel.alphaValue = 0 }
            prepareFreshPresent()
        }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
        styleFieldEditor()
        field.selectText(nil)
        updateClearButton()
        if fresh { refreshShadow() }
        animateIn(fresh: fresh)
        runQuery()
    }

    /// Before the first frame of a fresh present: live place tags and relative times (sessions may have
    /// opened or closed while the panel was down), selection back on the first row.
    func prepareFreshPresent() {
        guard searched else { return }
        applyFilter()
        guard !shown.isEmpty else { return }
        table.selectRowIndexes([0], byExtendingSelection: false)
        table.scrollRowToVisible(0)
    }

    /// M25: window alpha (0.14 out) plus a presentation-only scale/drop of the surface; the first rows
    /// stagger in when the first results land. Reduce Motion: alpha only, 0.10.
    func animateIn(fresh: Bool) {
        guard let panel = window else { return }
        guard Motion.enabled else {
            panel.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = Motion.full ? 0.14 : 0.10
            ctx.timingFunction = Motion.out
            panel.animator().alphaValue = 1
        }
        guard fresh, Motion.full, let layer = surface.layer else { return }
        // The shadow was computed for the settled shape; recompute once the spring has landed.
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated { self?.refreshShadow() }
        }
        layer.add(Self.presentTransform(for: layer), forKey: "present.transform")
        CATransaction.commit()
        staggerPending = true
        presentedAt = CACurrentMediaTime()
    }

    /// Scale 0.98 → 1 about the visual center and y +6 → 0 (it settles downward), snappy spring.
    static func presentTransform(for layer: CALayer) -> CAAnimation {
        let b = layer.bounds
        let cx = b.midX - layer.anchorPoint.x * b.width
        let cy = b.midY - layer.anchorPoint.y * b.height
        var m = CATransform3DMakeTranslation(cx, cy + 6, 0)
        m = CATransform3DScale(m, 0.98, 0.98, 1)
        m = CATransform3DTranslate(m, -cx, -cy, 0)
        return Motion.spring("transform", from: NSValue(caTransform3D: m), to: NSValue(caTransform3D: CATransform3DIdentity))
    }

    /// First ≤ 6 rows: opacity + y −4 → 0 (drop-in), 18 ms apart. Presentation only.
    func staggerRows() {
        let visible = table.rows(in: table.visibleRect)
        for i in 0..<min(6, shown.count) where NSLocationInRange(i, visible) {
            guard let layer = table.rowView(atRow: i, makeIfNecessary: true)?.layer else { continue }
            let delay = Double(i) * 0.018
            layer.add(Motion.basic("opacity", from: 0, to: 1, duration: 0.2, timing: Motion.out, delay: delay), forKey: "present.fade")
            layer.add(Motion.basic("transform.translation.y", from: -4, to: 0, duration: 0.22, timing: Motion.out, delay: delay),
                      forKey: "present.rise")
        }
    }

    func runStaggerIfPending() {
        guard staggerPending else { return }
        staggerPending = false
        guard Motion.full, CACurrentMediaTime() - presentedAt < 0.35 else { return }
        staggerRows()
    }

    /// M26: alpha → 0 (0.10 exit), then orderOut, unless the panel was presented again meanwhile.
    func dismiss(animated: Bool) {
        guard let panel = window else { return }
        // Already hidden by app deactivation (hidesOnDeactivate): order out so reactivation keeps it down.
        guard panel.isVisible else { return panel.orderOut(nil) }
        invalidatePendingDismiss()
        let gen = presentation
        pending?.cancel()
        staggerPending = false
        guard animated, Motion.enabled else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.10
            ctx.timingFunction = Motion.exit
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.finishDismiss(gen) }
        })
        // Core Animation stalls while the display sleeps, and the completion never comes: finish anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { self?.finishDismiss(gen) }
        }
    }

    /// Ends a fade-out unless the panel was presented again since (or it already ended).
    private func finishDismiss(_ gen: Int) {
        guard let panel = window, gen == presentation, panel.isVisible else { return }
        panel.orderOut(nil)
        panel.alphaValue = 1
    }

    /// Cancels a fade-out in flight: its completion sees a newer presentation and leaves the panel up.
    func invalidatePendingDismiss() { presentation += 1 }

    /// Centered on the parent, top edge 112 pt below the parent's top, kept on screen.
    static func origin(size: NSSize, parent: NSRect?, screen: NSRect?) -> NSPoint {
        var x: CGFloat, y: CGFloat
        if let parent {
            x = parent.midX - size.width / 2
            y = parent.maxY - 112 - size.height
        } else {
            let s = screen ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            x = s.midX - size.width / 2
            y = s.maxY - s.height * 0.18 - size.height
        }
        if let s = screen {
            x = min(max(x, s.minX + 8), s.maxX - size.width - 8)
            y = min(max(y, s.minY + 8), s.maxY - size.height - 8)
        }
        return NSPoint(x: x.rounded(), y: y.rounded())
    }

    func windowDidResignKey(_ notification: Notification) { dismiss(animated: true) }

    // MARK: Query

    func controlTextDidChange(_ obj: Notification) {
        updateClearButton()
        queryChanged()
    }

    @objc func queryChanged() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.runQuery() }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    @objc func clearQuery() {
        field.stringValue = ""
        updateClearButton()
        window?.makeFirstResponder(field)
        pending?.cancel()
        runQuery()
    }

    @objc func filterChanged() { applyFilter() }

    func runQuery() {
        generation += 1
        let gen = generation
        let q = field.stringValue
        searching?.cancel()
        let slow = DispatchWorkItem { [weak self] in
            guard let self, gen == self.generation else { return }
            self.status.stringValue = "Searching…"
        }
        searching = slow
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchingDelay, execute: slow)
        manager.index.search(q, limit: 80, context: manager.searchContext()) { [weak self] hits in
            guard let self, gen == self.generation else { return }
            self.searching?.cancel()
            self.hits = hits
            self.applyFilter()
            self.runStaggerIfPending()
        }
    }

    /// Agent transcript → its place in Corral (open wins over closed), one pass over the sessions per filter.
    private func agentPlaces() -> [String: SessionRecord] {
        var out: [String: SessionRecord] = [:]
        for r in manager.workspace.sessions.values {
            guard let key = r.searchKey else { continue }
            if let old = out[key], (old.closedAt == nil ? 1 : 0, old.lastActiveAt) >= (r.closedAt == nil ? 1 : 0, r.lastActiveAt) { continue }
            out[key] = r
        }
        return out
    }

    func applyFilter() {
        let scope = filter.selectedSegment
        let sessions = manager.workspace.sessions
        var byAgent: [String: SessionRecord]?
        var keep: [SearchHit] = []
        var places: [SearchPlace] = []
        let servers = manager.workspace.settings.hosts
        for var hit in hits {
            let p: SearchPlace
            if let id = hit.corralSessionId, let r = sessions[id] {
                p = r.closedAt == nil ? .open : .closed
                hit.appIcon = manager.appIcon(for: r)
                if let h = r.host {
                    // hostId only while the server is still saved (its actions need it).
                    let saved = servers.first { $0.id == h }
                    hit.hostId = saved?.id
                    hit.server = self.manager.serverName(h)
                }
            } else {
                if byAgent == nil { byAgent = agentPlaces() }
                if let r = byAgent?[hit.matchingTranscriptKey] {
                    p = r.closedAt == nil ? .open : .closed
                    hit.appIcon = manager.appIcon(for: r)
                } else {
                    p = .outside
                    hit.appIcon = manager.agentIcon(hit.agent)
                }
                if let h = hit.origin {
                    let saved = servers.first { $0.id == h }
                    hit.hostId = saved?.id
                    hit.server = self.manager.serverName(h)
                }
            }
            let ok: Bool
            switch scope {
            case 1: ok = p == .open
            case 2: ok = p == .closed
            case 3: ok = p == .outside
            default: ok = true
            }
            if ok {
                keep.append(hit)
                places.append(p)
            }
        }
        if searched, keep == shown, places == shownPlaces {
            // Same rows: keep rows, selection and any entrance in flight; refresh relative times in place.
            let now = Date()
            table.enumerateAvailableRowViews { rowView, row in
                guard row < shown.count else { return }
                (rowView.view(atColumn: 0) as? SearchHitCell)?.configure(shown[row], place: shownPlaces[row], now: now)
            }
            updateChrome()
            return
        }
        // Details open: they follow their session if the new results still have it (→ right after
        // typing), else the list comes back. Decided before the reload so no stale load is queued.
        let keepRow = previewShown ? keep.firstIndex { $0.key == preview.hitKey } : nil
        let dropPreview = previewShown && keepRow == nil
        if dropPreview {
            previewShown = false
            previewGeneration += 1
        }
        shown = keep
        shownPlaces = places
        searched = true
        table.reloadData()
        if !shown.isEmpty {
            let row = keepRow ?? 0
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        }
        // Back to the list after the reload, so it never lays out stale rows.
        if dropPreview { slide(in: scroll, out: preview, forward: false) }
        updateChrome()
    }

    private var trimmedQuery: String { field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Status, empty state, clear button and footer for the current results.
    private func updateChrome() {
        updateClearButton()
        let q = trimmedQuery
        let n = shown.count
        status.stringValue = q.isEmpty ? "Recent sessions" : (n == 1 ? "1 session" : "\(n) sessions")
        emptyView.isHidden = !searched || n > 0
        if n == 0 {
            if q.isEmpty, filter.selectedSegment != 0, !hits.isEmpty {
                // Recents exist, just not in this scope.
                switch filter.selectedSegment {
                case 1: emptyTitle.stringValue = "No recent open sessions"
                case 2: emptyTitle.stringValue = "No recent closed sessions"
                default: emptyTitle.stringValue = "No recent sessions outside Corral"
                }
                emptyHint.stringValue = "Try All · \(hits.count) \(hits.count == 1 ? "session" : "sessions")"
            } else if q.isEmpty {
                emptyTitle.stringValue = "No recent sessions"
                emptyHint.stringValue = "Sessions you run show up here"
            } else {
                emptyTitle.stringValue = "No matches for “\(q)”"
                let elsewhere = hits.count
                emptyHint.stringValue = filter.selectedSegment != 0 && elsewhere > 0
                    ? "Try All · \(elsewhere) \(elsewhere == 1 ? "match" : "matches")"
                    : "Try fewer or different words"
            }
        }
        updateFooter()
    }

    private func updateFooter() {
        let row = table.selectedRow
        let has = row >= 0 && row < shownPlaces.count
        // ↩ in the details runs the chosen action.
        let chosen = previewShown && preview.items.indices.contains(preview.selection) ? preview.items[preview.selection].title : nil
        footerAction.stringValue = chosen ?? (has ? shownPlaces[row].action : "")
        footerKey.isHidden = !has && chosen == nil
        if let cap = footerKeys.first, let label = footerLabels.first {
            cap.stringValue = previewShown ? "←" : "→"
            label.stringValue = previewShown ? "Back" : "Details"
            cap.isHidden = !has && !previewShown
            label.isHidden = cap.isHidden
        }
    }

    // MARK: Details (→)

    /// Shows the selected result's details; the index fills in its numbers right after.
    func showPreview() {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else { return }
        previewShown = true
        emptyView.isHidden = true
        loadPreview(row)
        slide(in: preview, out: scroll, forward: true)
        updateFooter()
    }

    func hidePreview() {
        previewShown = false
        previewGeneration += 1
        slide(in: scroll, out: preview, forward: false)
        updateChrome()
    }

    private var slideGeneration = 0

    /// As in Desko's → menu: the list slides out to the left while the details come in from the
    /// right, and back. Instant without motion (or off screen).
    private func slide(in incoming: NSView, out outgoing: NSView, forward: Bool) {
        slideGeneration += 1
        let gen = slideGeneration
        for v in [incoming, outgoing] { v.layer?.removeAnimation(forKey: "slide"); v.layer?.removeAnimation(forKey: "fade") }
        incoming.isHidden = false
        guard Motion.full, Motion.shouldAnimate(incoming), let inLayer = incoming.layer, let outLayer = outgoing.layer else {
            outgoing.isHidden = true
            return
        }
        let dx = (forward ? 1 : -1) * min(48, incoming.bounds.width * 0.12)
        inLayer.add(Motion.basic("transform.translation.x", from: dx, to: 0, duration: 0.24, timing: Motion.out), forKey: "slide")
        inLayer.add(Motion.basic("opacity", from: 0, to: 1, duration: 0.18, timing: Motion.out), forKey: "fade")
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak outgoing] in
            guard let outgoing, gen == self.slideGeneration else { return }
            outgoing.isHidden = true
            outgoing.layer?.removeAnimation(forKey: "slide")
            outgoing.layer?.removeAnimation(forKey: "fade")
        }
        for a in [Motion.basic("transform.translation.x", from: 0, to: -dx, duration: 0.16, timing: Motion.exit),
                  Motion.basic("opacity", from: 1, to: 0, duration: 0.14, timing: Motion.exit)] {
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            outLayer.add(a, forKey: a.keyPath == "opacity" ? "fade" : "slide")
        }
        CATransaction.commit()
    }

    /// Pause before asking the index, so holding ↓ doesn't queue a detail query per row.
    static var previewDelay = 0.08

    private func loadPreview(_ row: Int) {
        let hit = shown[row]
        let place = row < shownPlaces.count ? shownPlaces[row] : .outside
        let searched = !trimmedQuery.isEmpty
        let query = trimmedQuery
        previewGeneration += 1
        let gen = previewGeneration
        let others = manager.continuationAgents(for: hit)
        preview.onAction = { [weak self] action in self?.perform(action, on: hit) }
        preview.onBack = { [weak self] in self?.hidePreview() }
        preview.onSelect = { [weak self] in self?.updateFooter() }
        preview.show(hit, place: place, detail: nil, searched: searched, continueIn: others)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewDelay) { [weak self] in
            guard let self, gen == self.previewGeneration, self.previewShown else { return }
            // Counts only: the details show no messages.
            self.manager.index.detail(key: hit.key, query: query, limit: 0) { [weak self] detail in
                guard let self, gen == self.previewGeneration, self.previewShown else { return }
                self.preview.show(hit, place: place, detail: detail, searched: searched, continueIn: others)
            }
        }
    }

    private func updateClearButton() { clearButton.isHidden = field.stringValue.isEmpty }

    /// Where "Copy session ID" writes (tests swap in their own).
    static var pasteboard = NSPasteboard.general

    /// A details action. Those that open something close the panel first.
    func perform(_ action: SearchPreviewView.Action, on hit: SearchHit) {
        switch action {
        case .open:
            closeForAction()
            manager.open(hit: hit)
        case .continueIn(let c):
            closeForAction()
            manager.continueElsewhere(hit, in: c.agent, on: c.host)
        case .newTerminal:
            closeForAction()
            manager.newSession(agent: .shell, cwd: hit.cwd, host: hit.hostId)
        case .reveal:
            closeForAction()
            manager.env.reveal(URL(fileURLWithPath: hit.cwd, isDirectory: true))
        case .copyId:
            Self.pasteboard.clearContents()
            Self.pasteboard.setString(hit.sessionId, forType: .string)
            preview.confirm(.copyId, "Copied")
        }
    }

    private func closeForAction() {
        invalidatePendingDismiss()
        staggerPending = false
        window?.orderOut(nil)
        window?.alphaValue = 1
    }

    @objc func openSelected() {
        let row = table.selectedRow
        guard row >= 0, row < shown.count else { return }
        let hit = shown[row]
        closeForAction()
        manager.open(hit: hit)
    }

    /// Esc: closes the details first, then clears a non-empty query, then closes the panel.
    func cancel() {
        if previewShown {
            hidePreview()
        } else if field.stringValue.isEmpty {
            dismiss(animated: true)
        } else {
            field.stringValue = ""
            updateClearButton()
            pending?.cancel()
            runQuery()
        }
    }

    // MARK: Keyboard in the search field

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        // In the details ↑↓ choose an action and ↩ runs it.
        case #selector(NSResponder.moveDown(_:)):
            if previewShown { preview.moveSelection(1) } else { moveSelection(1) }
            return true
        case #selector(NSResponder.moveUp(_:)):
            if previewShown { preview.moveSelection(-1) } else { moveSelection(-1) }
            return true
        case #selector(NSResponder.moveRight(_:)):
            // → at the end of the query opens the details; elsewhere it moves the caret.
            let caret = textView.selectedRange()
            guard !previewShown, !textView.hasMarkedText(), caret.length == 0,
                  caret.location >= (textView.string as NSString).length, table.selectedRow >= 0 else { return false }
            showPreview()
            return true
        case #selector(NSResponder.moveLeft(_:)):
            guard previewShown else { return false }
            hidePreview()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            if previewShown { preview.runSelected() } else { openSelected() }
            return true
        case #selector(NSResponder.insertTab(_:)): filter.cycle(1); return true
        case #selector(NSResponder.insertBacktab(_:)): filter.cycle(-1); return true
        case #selector(NSResponder.cancelOperation(_:)): cancel(); return true
        default: return false
        }
    }

    private func moveSelection(_ d: Int) {
        guard !shown.isEmpty else { return }
        let next = max(0, min(shown.count - 1, table.selectedRow + d))
        table.selectRowIndexes([next], byExtendingSelection: false)
        table.scrollRowToVisible(next)
    }

    @objc private func scrolled() { MainActor.assumeIsolated { table.refreshHover() } }

    // MARK: Table

    /// Title, the info line (when, where, how many matches), then the snippet lines.
    static func rowHeight(snippetLines n: Int) -> CGFloat { 50 + 16 * CGFloat(min(SearchHitCell.maxLines, n)) }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        row < shown.count ? Self.rowHeight(snippetLines: shown[row].snippets.count) : 44
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let v = tableView.makeView(withIdentifier: SearchRowView.reuse, owner: self) as? SearchRowView ?? SearchRowView()
        v.identifier = SearchRowView.reuse
        v.hovered = row == table.hoveredRow
        return v
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < shown.count else { return nil }
        let hit = shown[row]
        let cell = tableView.makeView(withIdentifier: SearchHitCell.reuse, owner: self) as? SearchHitCell ?? SearchHitCell()
        cell.identifier = SearchHitCell.reuse
        cell.configure(hit, place: row < shownPlaces.count ? shownPlaces[row] : .outside)
        cell.selected = tableView.selectedRowIndexes.contains(row)
        return cell
    }

    func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? SearchHitCell)?.selected = rowView.isSelected
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        table.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? SearchHitCell)?.selected = rowView.isSelected
        }
        // The details follow the selected result (new results keeping it, a click in the list).
        if previewShown, table.selectedRow >= 0, table.selectedRow < shown.count { loadPreview(table.selectedRow) }
        updateFooter()
    }
}
