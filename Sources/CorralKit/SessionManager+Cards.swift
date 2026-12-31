import AppKit
import CorralCore

/// Split panes and sessions shown side by side on one card.
extension SessionManager {
    /// The session whose card shows `id` (a session or a pane) split with others; nil when alone.
    func layoutOwner(of id: UUID) -> UUID? { layoutOwnerOf[id] }

    /// The sessions on `id`'s card in reading order (itself included), just `[id]` when alone.
    func sideBySide(_ id: UUID) -> [UUID] {
        guard let owner = layoutOwnerOf[id], let layout = paneLayouts[owner] else { return [id] }
        return layout.leaves.filter { panes[$0] == nil }
    }

    /// The only place card layouts change: keeps the leaf index and the saved side-by-side state in step.
    func setLayout(_ layout: PaneLayout?, for owner: UUID) {
        for leaf in paneLayouts[owner]?.leaves ?? [] where layoutOwnerOf[leaf] == owner { layoutOwnerOf[leaf] = nil }
        let kept = layout?.isSplit == true ? layout : nil
        paneLayouts[owner] = kept
        if kept == nil { cameFrom[owner] = nil }
        for leaf in kept?.leaves ?? [] { layoutOwnerOf[leaf] = owner }
        saveSplits()
    }

    /// Persists which sessions share a card (shells in panes are throwaway and not kept).
    func saveSplits() {
        let splits = paneLayouts.compactMapValues { $0.filtered { panes[$0] == nil } }
        guard splits.filter({ $0.value.isSplit }) != workspace.splits else { return }
        workspace.setSplits(splits)
        scheduleSave()
    }

    /// Whose focus memory a terminal on `owner`'s card writes: the selected session's when it is on
    /// that card, else the holder's.
    func focusKey(onCardOf owner: UUID) -> UUID {
        if let sel = workspace.selected, (layoutOwnerOf[sel] ?? sel) == owner { return sel }
        return owner
    }

    /// The leaf of `session`'s card that has (or last had) focus for it: a pane, else its own terminal.
    private func focusedLeaf(_ session: UUID) -> UUID {
        if let id = focusedTerminalId[session], panes[id] != nil, layoutOwnerOf[id] == layoutOwnerOf[session] { return id }
        return session
    }

    /// The terminal of `session` that has (or last had) keyboard focus: the session's own or a pane.
    func focusedTerminal(_ session: UUID) -> TerminalSurface? {
        panes[focusedLeaf(session)]?.terminal ?? live[session]?.terminal
    }

    /// ⌘F is off while an agent runs in the terminal: agents keep their history themselves, so a search
    /// would only see the page on screen.
    func canFind(in terminal: TerminalSurface) -> Bool {
        guard let r = workspace.sessions[terminal.sessionId] else { return true }
        return r.agent == .shell || !r.agentRunning || live[r.id]?.resumeFailed == true
    }

    /// Pane whose terminal view contains `view` (keyboard focus), if any.
    func pane(containing view: NSView) -> Pane? {
        panes.values.first { view === $0.terminal.view || view.isDescendant(of: $0.terminal.view) }
    }

    /// Splits the focused terminal on `session`'s card (or `from`) with a new shell in its directory.
    func split(_ session: UUID, from target: UUID? = nil, direction: SplitDirection) {
        guard live[session] != nil else { return }
        let owner = layoutOwnerOf[session] ?? session
        let target = target ?? focusedLeaf(session)
        let layout = paneLayouts[owner] ?? .leaf(owner)
        guard layout.contains(target) else { return }
        let id = UUID()
        // A host session's directory is on the host: its split is a local shell at home.
        let local = workspace.sessions[target]?.host == nil
        let cwd = (local ? panes[target]?.cwd ?? live[target]?.status.cwd ?? workspace.sessions[target]?.cwd : nil) ?? NSHomeDirectory()
        // An agent started here is a caller of its own (the pane keeps its id as a session).
        var vars = ["CORRAL_SOCKET": env.socketPath, CorralCLI.sessionVariable: id.uuidString]
        if let hook = env.hookBinary { vars["CORRAL_HOOK"] = hook }
        let terminal = terminals.makeTerminal(sessionId: id, launch: LaunchSpec(cwd: cwd, env: vars))
        terminal.onFocus = { [weak self] in self?.paneFocused(id) }
        panes[id] = Pane(id: id, owner: owner, terminal: terminal, cwd: cwd)
        setLayout(layout.splitting(target, with: id, direction: direction), for: owner)
        focusedTerminalId[focusKey(onCardOf: owner)] = id
        emit(.panes(owner))
    }

    private func paneFocused(_ id: UUID) {
        guard let owner = panes[id]?.owner else { return }
        focusedTerminalId[focusKey(onCardOf: owner)] = id
    }

    /// Closes a pane, asking first when something runs in it.
    func requestClosePane(_ id: UUID) {
        guard let pane = panes[id] else { return }
        guard pane.terminal.needsConfirmQuit else { closePane(id); return }
        ui?.confirm(title: "Close this pane?", message: "A process is still running in it.", button: "Close") { [weak self] ok in
            if ok { self?.closePane(id) }
        }
    }

    func closePane(_ id: UUID) {
        guard let pane = detachPane(id) else { return }
        pane.destroy()
        emit(.panes(pane.owner))
    }

    /// Moves focus `offset` terminals along `session`'s card (⌘] / ⌘[). Landing on another session
    /// selects it.
    func focusPane(in session: UUID, offset: Int) {
        guard let owner = layoutOwnerOf[session], let layout = paneLayouts[owner],
              let next = layout.neighbor(of: focusedLeaf(session), offset: offset) else { return }
        focus(leaf: next, from: session)
    }

    /// ⌘] / ⌘[ along the card, ⌥⌘ arrows to the terminal on that side of the focused one (`from`, else
    /// the session's focused leaf). Off the card's top or bottom edge, or with no card, ↑ / ↓ go on to
    /// the previous / next session in the sidebar; ← / → stop at the edge.
    /// `focusTerminal` false (the sidebar has the keyboard): only the selection moves, across sessions
    /// (panes are skipped), and the keyboard stays where it is.
    func moveFocus(_ target: SplitFocus, in session: UUID, from leaf: UUID? = nil, focusTerminal: Bool = true) {
        switch target {
        case .previous: focusPane(in: session, offset: -1)
        case .next: focusPane(in: session, offset: 1)
        case .toward(let direction):
            if let next = cardNeighbor(of: session, from: leaf, toward: direction, sessionsOnly: !focusTerminal) {
                if focusTerminal { focus(leaf: next, from: session) } else { select(next, focus: false) }
            } else if direction == .up || direction == .down {
                selectAdjacentSession(to: session, forward: direction == .down, focus: focusTerminal)
            }
        }
    }

    private func cardNeighbor(of session: UUID, from leaf: UUID?, toward direction: SplitDirection, sessionsOnly: Bool) -> UUID? {
        guard let owner = layoutOwnerOf[session], var layout = paneLayouts[owner] else { return nil }
        let start = sessionsOnly ? session : leaf ?? focusedLeaf(session)
        if sessionsOnly, let sessions = layout.filtered({ panes[$0] == nil }) { layout = sessions }
        let next = layout.neighbor(of: start, toward: direction, boxes: ui?.cardBoxes(owner), prefer: cameFrom[owner])
        if next != nil { cameFrom[owner] = start }
        return next
    }

    /// The previous / next session in the sidebar among the rows on screen (collapsed folders skipped),
    /// passing over the sessions on `session`'s own card. No wrap-around: an arrow stops at the end.
    func selectAdjacentSession(to session: UUID, forward: Bool, focus: Bool = true) {
        let order = workspace.openSessionsInOrder
        guard let i = order.firstIndex(of: session) else { return }
        let shown = Set(workspace.visibleSessionsInOrder)
        let card = Set(sideBySide(session))
        let rest = forward ? Array(order[(i + 1)...]) : Array(order[..<i].reversed())
        guard let target = rest.first(where: { shown.contains($0) && !card.contains($0) }) else { return }
        select(target, focus: focus)
    }

    /// Puts keyboard focus on `leaf` of `session`'s card: a pane, the session itself, or another session
    /// on the card (which becomes the selected one).
    private func focus(leaf next: UUID, from session: UUID) {
        if let pane = panes[next] {
            focusedTerminalId[session] = next
            ui?.focus(terminal: pane.terminal)
        } else if next == session {
            focusedTerminalId[session] = session
            ui?.focus(terminal: live[session]?.terminal)
        } else {
            focusedTerminalId[next] = next
            select(next)
        }
    }

    /// An agent started in a pane: the pane becomes a session of its own (listed right after the
    /// card's holder, its status in the sidebar like any agent's) and stays where it is on the card.
    func promotePane(_ id: UUID, agent: AgentKind) {
        guard agent != .shell, let pane = panes.removeValue(forKey: id) else { return }
        let owner = pane.owner
        let cwd = pane.cwd
        let record = SessionRecord(id: id, cwd: cwd, agent: agent)
        let parent = workspace.parent(of: owner) ?? nil
        let index = workspace.children(of: parent).firstIndex { $0.id == owner }.map { $0 + 1 }
        workspace.addSession(record, in: parent, at: index)
        let ls = LiveSession(id: id, terminal: pane.terminal)
        ls.status.cwd = cwd
        wire(ls)
        live[id] = ls
        apply(.foregroundProcess(agent), to: id)
        for (key, leaf) in focusedTerminalId where leaf == id { focusedTerminalId[key] = key }
        focusedTerminalId[id] = id
        saveSplits()
        // The user is on this card when the agent started where they typed: follow it.
        let here = workspace.selected.map { (layoutOwnerOf[$0] ?? $0) == owner } ?? false
        emit(.panes(owner))
        emit(.structure)
        if here { select(id) }
        scheduleSave()
    }

    /// Shows open session `id` on `target`'s card, on its `direction` side (a half of the whole card),
    /// and selects it. A session alone with its shells brings them along; one sharing a card with
    /// other sessions leaves that card to them.
    func showBeside(_ id: UUID, of target: UUID, direction: SplitDirection = .right) {
        guard id != target, live[id] != nil, live[target] != nil else { return }
        let owner = layoutOwnerOf[target] ?? target
        guard layoutOwnerOf[id] != owner else { return }
        var moving = PaneLayout.leaf(id)
        if let own = paneLayouts[id], !own.leaves.contains(where: { $0 != id && panes[$0] == nil }) {
            moving = own
            setLayout(nil, for: id)
            for (pid, p) in panes where p.owner == id { panes[pid]?.owner = owner }
        } else {
            leaveCard(id)
        }
        let base = paneLayouts[owner] ?? .leaf(owner)
        setLayout(base.adding(moving, direction: direction), for: owner)
        focusedTerminalId[id] = moving == .leaf(id) ? id : focusedTerminalId[id]
        emit(.panes(owner))
        emit(.panes(id))
        select(id)
    }

    /// Takes session `id` off a card it shares with other sessions: it shows alone again (with no
    /// panes), the card goes on without it.
    func showSeparately(_ id: UUID) {
        guard sideBySide(id).count > 1 else { return }
        leaveCard(id)
        focusedTerminalId[id] = id
        if workspace.selected == id { emit(.selection) }
    }

    /// Takes `id` out of its card. A holder hands the card (and its shells) to the next session on it;
    /// with none left, false: the card is the holder's own (only its shells).
    @discardableResult
    private func leaveCard(_ id: UUID) -> Bool {
        guard let owner = layoutOwnerOf[id], let layout = paneLayouts[owner] else { return false }
        let rest = layout.removing(id)
        if owner != id {
            setLayout(rest, for: owner)
            emit(.panes(owner))
            return true
        }
        guard let next = rest?.leaves.first(where: { panes[$0] == nil }) else { return false }
        setLayout(nil, for: id)
        setLayout(rest, for: next)
        for (pid, p) in panes where p.owner == id { panes[pid]?.owner = next }
        if let f = focusedTerminalId[id], panes[f] != nil { focusedTerminalId[next] = f }
        emit(.panes(next))
        emit(.panes(id))
        return true
    }

    /// Takes a pane out of its card and the registry (the terminal stays alive).
    private func detachPane(_ id: UUID) -> Pane? {
        guard let pane = panes.removeValue(forKey: id) else { return nil }
        let rest = paneLayouts[pane.owner]?.removing(id)
        setLayout(rest, for: pane.owner)
        for (key, leaf) in focusedTerminalId where leaf == id {
            focusedTerminalId[key] = rest?.leaves.last { panes[$0] != nil } ?? key
        }
        return pane
    }

    /// A session closes: it leaves a card it shares; alone (or with only its shells), its panes close.
    func closePanes(of session: UUID) {
        if leaveCard(session) {
            focusedTerminalId[session] = nil
            return
        }
        for pane in panes.values where pane.owner == session {
            panes[pane.id] = nil
            pane.destroy()
        }
        focusedTerminalId[session] = nil
        // The window drops the session's split host (else a reopen would find the stale one).
        if paneLayouts[session] != nil {
            setLayout(nil, for: session)
            emit(.panes(session))
        }
    }
}
