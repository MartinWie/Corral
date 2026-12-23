import AppKit
import Carbon.HIToolbox

/// The Settings window's own window class: mouse use hides the keyboard highlight, and keys nothing else
/// takes (no first responder) go to the keyboard navigation.
final class SettingsWindow: NSWindow {
    weak var keyboard: SettingsKeyboard?

    /// Esc in a page's text field is caught here: the field editor would take it before `keyDown`.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, keyboard?.leaveField(event) == true { return }
        if event.type == .leftMouseDown || event.type == .rightMouseDown { keyboard?.mouseUsed(at: event.locationInWindow) }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        if keyboard?.key(event) != true { super.keyDown(with: event) }
    }
}

/// Keyboard navigation of Settings, without macOS's Keyboard navigation setting (which alone lets Tab
/// reach switches and popups). Two areas: the section list (↑↓ change section, Return / → / Tab go into
/// the page) and the page, where a highlight moves row to row (↑↓, Tab), Space and Return use the row's
/// control, ←→ step a popup's value or move between a row's controls, and Esc / ⇧Tab go back to the list.
/// The main menu's Session 1–9, Next/Previous Pane and Find in Scrollback change section and search
/// (`SettingsSearch`) while Settings is in front: their targets are open, so the front window's
/// controller gets them first, with the user's own keys on any keyboard layout.
/// The highlight shows only after a key was used, like `:focus-visible`; a click hides it.
@MainActor
final class SettingsKeyboard {
    enum Area { case nav, page }

    private(set) var area: Area = .nav
    /// A key moved the focus since the last click: the highlight shows.
    private(set) var visible = false
    /// The highlighted row (a list row, a shortcut row, or a page element with controls) and which of its
    /// controls ←→ and Space/Return act on.
    private(set) weak var stop: NSView?
    private(set) var controlIndex = 0
    /// Where `stop` was among the page's rows: a list that rebuilds its rows keeps the place.
    private var lastIndex = 0
    private let rowRing = SettingsFocusRing(radius: 7, inset: 3)
    private let controlRing = SettingsFocusRing(radius: 6, inset: -3)
    private weak var owner: SettingsWindowController?

    /// Opens a popup's menu; tests replace it, since a menu tracks modally on screen.
    static var openPopup: (NSPopUpButton) -> Void = { $0.performClick(nil) }

    init(_ owner: SettingsWindowController) {
        self.owner = owner
    }

    private var window: NSWindow? { owner?.window }
    private var nav: SettingsNavView? { owner?.nav }
    private var page: SettingsPage? { owner.flatMap { $0.pages[$0.pane] } }

    // MARK: Entry points

    /// Session `n` from the menu: section `n`, 9 the last (like Last Session).
    func section(number n: Int) {
        let panes = visiblePanes
        guard let last = panes.last, n >= 1 else { return }
        if n >= 9 { select(last) } else if n <= panes.count { select(panes[n - 1]) }
    }

    /// Next / Previous Pane from the menu: the section below or above, stopping at the ends.
    func section(step delta: Int) {
        guard let owner else { return }
        let panes = visiblePanes
        guard let i = panes.firstIndex(of: owner.pane), panes.indices.contains(i + delta) else { return }
        select(panes[i + delta])
    }

    /// Keys from the section list, the page (and what's inside it that leaves a key) and the window.
    func key(_ event: NSEvent) -> Bool {
        let code = Int(event.keyCode)
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        guard mods.isEmpty else { return false }
        let shift = event.modifierFlags.contains(.shift)
        switch area {
        case .nav: return navKey(code, shift: shift)
        case .page: return pageKey(code, shift: shift, event: event)
        }
    }

    /// A click: no highlight until the next key. A click in the page makes the row under it the one
    /// arrows start from; a click in the list goes back to it.
    func mouseUsed(at point: NSPoint) {
        visible = false
        if let nav, !nav.isHidden, nav.bounds.contains(nav.convert(point, from: nil)) {
            area = .nav
        } else if let page, page.bounds.contains(page.convert(point, from: nil)) {
            area = .page
            if let hit = page.hitTest(page.superview?.convert(point, from: nil) ?? point),
               let row = stops().first(where: { hit.isDescendant(of: $0) }) {
                stop = row
                controlIndex = max(0, controls(in: row).firstIndex { hit.isDescendant(of: $0) } ?? 0)
            }
        }
        render()
    }

    /// The window opened or the section changed without a key: the list has the focus.
    func reset() {
        owner?.search.dismiss()
        area = .nav
        stop = nil
        visible = false
        focusNav()
        render()
    }

    // MARK: Section list

    var visiblePanes: [SettingsPane] {
        guard let owner else { return [] }
        return owner.nav.items.filter { !$0.isHidden && owner.pages[$0.pane] != nil }.map(\.pane)
    }

    private func select(_ pane: SettingsPane) {
        guard let owner else { return }
        owner.search.dismiss()
        area = .nav
        stop = nil
        visible = true
        if pane != owner.pane { owner.show(pane, animated: true) }
        focusNav()
        render()
    }

    private func navKey(_ code: Int, shift: Bool) -> Bool {
        guard let owner else { return false }
        let panes = visiblePanes
        guard let i = panes.firstIndex(of: owner.pane) else { return false }
        switch code {
        case kVK_UpArrow:
            // Stops at the ends, like Finder's sidebar.
            if i > 0 { select(panes[i - 1]) } else { reveal() }
        case kVK_DownArrow:
            if i + 1 < panes.count { select(panes[i + 1]) } else { reveal() }
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_RightArrow:
            enterPage()
        case kVK_Tab:
            if shift { reveal() } else { enterPage() }
        default:
            return false
        }
        return true
    }

    /// Keeps the focus where it is and shows it.
    private func reveal() {
        visible = true
        render()
    }

    private func enterPage() {
        let all = stops()
        guard !all.isEmpty else { return reveal() }
        area = .page
        visible = true
        if stop.map({ s in !all.contains { $0 === s } }) ?? true { stop = all[0]; controlIndex = 0 }
        focusPage()
        render()
    }

    private func focusNav() {
        guard let window, let nav, window.firstResponder !== nav else { return }
        window.makeFirstResponder(nav)
    }

    private func focusPage() {
        guard let window, let page else { return }
        // The highlighted control keeps the keyboard if it has it (a shortcut field: its keys bubble up);
        // anywhere else (a field left behind) it goes back to the page.
        if let r = window.firstResponder as? NSView, let c = stop.flatMap(control(of:)), r === c || r.isDescendant(of: c) { return }
        if window.firstResponder !== page { window.makeFirstResponder(page) }
    }

    // MARK: Page

    private func pageKey(_ code: Int, shift: Bool, event: NSEvent) -> Bool {
        let all = stops()
        guard !all.isEmpty else {
            area = .nav
            focusNav()
            render()
            return code == kVK_Escape
        }
        var current = stop.flatMap { s in all.firstIndex { $0 === s } }
        let onPage = stop.flatMap { s in page.map { s.isDescendant(of: $0) } } ?? false
        if current == nil, visible, !onPage {
            // The rows were rebuilt under the ring: the row now at its place.
            let i = min(lastIndex, all.count - 1)
            current = i
            stop = all[i]
        }
        func move(_ delta: Int) {
            let i: Int
            if let current {
                i = min(max(current + delta, 0), all.count - 1)
            } else if delta != 0, onPage, let stop, let page {
                // A row the arrows skip (a search match whose controls are off): go on from where it is.
                i = neighbour(of: stop, in: all, page: page, delta: delta)
            } else {
                i = 0
            }
            if stop !== all[i] { controlIndex = 0 }
            stop = all[i]
            visible = true
            focusPage()
            render()
        }
        switch code {
        case kVK_DownArrow: move(visible ? 1 : 0)
        case kVK_UpArrow: move(visible ? -1 : 0)
        case kVK_Tab:
            if shift { backToNav() } else { move(visible ? 1 : 0) }
        case kVK_Escape:
            backToNav()
        // After a click the ring is hidden: the first of these keys only shows it, never uses a control.
        case kVK_LeftArrow, kVK_RightArrow:
            guard visible else { move(0); return true }
            guard let stop, current != nil else { return false }
            step(stop, by: code == kVK_RightArrow ? 1 : -1)
        case kVK_Space, kVK_Return, kVK_ANSI_KeypadEnter:
            guard visible, let stop else { move(0); return true }
            if current != nil { activate(stop, event: event) }
        default:
            return false
        }
        return true
    }

    /// A search match: its page, with the ring on its row (scrolled into view).
    func jump(to pane: SettingsPane, row: NSView?) {
        guard let owner else { return }
        if pane != owner.pane { owner.show(pane, animated: true) }
        owner.pages[pane]?.layoutSubtreeIfNeeded()
        area = .page
        visible = true
        stop = row
        controlIndex = 0
        lastIndex = 0
        focusPage()
        render()
    }

    /// The stop just below `row` (delta 1) or just above it (-1), by position on the page.
    private func neighbour(of row: NSView, in all: [NSView], page: NSView, delta: Int) -> Int {
        func y(_ v: NSView) -> CGFloat {
            let r = v.convert(v.bounds, to: page)
            return page.isFlipped ? r.minY : -r.maxY
        }
        let at = y(row)
        if delta > 0 { return all.firstIndex { y($0) > at } ?? all.count - 1 }
        return all.lastIndex { y($0) < at } ?? 0
    }

    private func backToNav() {
        // While a search shows, its field has the keys, not the hidden section list.
        if let search = owner?.search, search.active {
            area = .nav
            visible = false
            window?.makeFirstResponder(search.field)
            render()
            return
        }
        area = .nav
        visible = true
        focusNav()
        render()
    }

    /// ←→: a popup steps through its items (not ones that ask more, "Custom…": the menu has those); a row
    /// with several controls moves between them.
    private func step(_ row: NSView, by delta: Int) {
        let cs = controls(in: row)
        guard !cs.isEmpty else { return }
        let i = min(controlIndex, cs.count - 1)
        visible = true
        if let popup = cs[i] as? NSPopUpButton {
            let items = popup.itemArray.enumerated().filter {
                let item = $0.element
                return !item.isSeparatorItem && item.isEnabled && !item.isHidden && !item.title.hasSuffix("…")
            }
            if let at = items.firstIndex(where: { $0.offset == popup.indexOfSelectedItem }) {
                let next = at + delta
                if items.indices.contains(next) {
                    popup.selectItem(at: items[next].offset)
                    if let action = popup.action { NSApp.sendAction(action, to: popup.target, from: popup) }
                    render()
                    return
                }
            }
        }
        controlIndex = min(max(i + delta, 0), cs.count - 1)
        focusPage()
        render()
    }

    /// Space / Return on the row's control: a switch flips, a button clicks, a popup opens, a text field
    /// starts editing (Return), a view that takes keys itself (a shortcut field) gets the key, and a row that
    /// opens (a skill's details) opens or closes.
    private func activate(_ row: NSView, event: NSEvent) {
        guard let control = control(of: row) else { return }
        visible = true
        focusPage()
        switch control {
        case let s as NSSwitch:
            s.state = s.state == .on ? .off : .on
            if let action = s.action { NSApp.sendAction(action, to: s.target, from: s) }
        case let p as NSPopUpButton:
            Self.openPopup(p)
        case let b as NSButton:
            b.performClick(nil)
        case let f as NSTextField:
            window?.makeFirstResponder(f)
        default:
            if control.acceptsFirstResponder {
                window?.makeFirstResponder(control)
                control.keyDown(with: event)
            } else {
                _ = control.accessibilityPerformPress()
            }
        }
        // Opening a skill rebuilds the list: the ring stays at the row's place.
        let all = stops()
        if !all.isEmpty, stop.map({ s in !all.contains { $0 === s } }) ?? true {
            stop = all[min(lastIndex, all.count - 1)]
        }
        render()
    }

    /// Esc in a text field on the page: the text is kept, and the ring is back on the field's row.
    func leaveField(_ event: NSEvent) -> Bool {
        guard Int(event.keyCode) == kVK_Escape,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let window, let page, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor,
              let field = editor.delegate as? NSTextField, field.isDescendant(of: page),
              // Esc is the field's own while text is being composed, to clear a search field, or to close a
              // combo box's list.
              !editor.hasMarkedText(), !(field is NSSearchField && !field.stringValue.isEmpty),
              !((field as? ModelField)?.isOpen ?? (field is NSComboBox))
        else { return false }
        area = .page
        visible = true
        if let row = stops().first(where: { field.isDescendant(of: $0) }) {
            stop = row
            controlIndex = max(0, controls(in: row).firstIndex { $0 === field } ?? 0)
        }
        window.makeFirstResponder(page)
        render()
        return true
    }

    // MARK: Rows and controls

    /// The page's rows in order: each list row and each shortcut row with a control that can be used, and
    /// any other page element with one (a toolbar above a list).
    func stops() -> [NSView] {
        guard let page else { return [] }
        var out: [NSView] = []
        func walk(_ v: NSView) {
            guard !v.isHidden else { return }
            if let list = v as? SettingsList {
                out += list.rows.filter { !$0.isHidden && !controls(in: $0).isEmpty }
            } else if v is SettingsGroupView {
                out += v.subviews.filter { !$0.isHidden && !controls(in: $0).isEmpty }
            } else if contains(v, where: { $0 is SettingsList || $0 is SettingsGroupView }) {
                for child in (v as? NSStackView)?.arrangedSubviews ?? v.subviews { walk(child) }
            } else if !controls(in: v).isEmpty {
                out.append(v)
            }
        }
        for v in page.stack.arrangedSubviews { walk(v) }
        return out
    }

    /// Controls in `row` that can be used now: enabled, shown and not faded out, in view order.
    func controls(in row: NSView) -> [NSView] {
        // A row that opens (a skill: its details) is its own first control.
        var out: [NSView] = row.isAccessibilityElement() && row.accessibilityRole() == .disclosureTriangle ? [row] : []
        func usable(_ v: NSView) -> Bool {
            var a: NSView? = v
            while let x = a, x !== row.superview {
                if x.isHidden || x.alphaValue < 0.5 { return false }
                a = x.superview
            }
            return true
        }
        func walk(_ v: NSView) {
            guard !v.isHidden, v !== rowRing, v !== controlRing else { return }
            switch v {
            case let f as NSTextField:
                if f.isEditable, f.isEnabled, usable(f) { out.append(f) }
                return
            case let c as NSControl:
                if c.isEnabled, usable(c), c is NSButton || c is NSSwitch { out.append(c) }
                return
            default:
                if v !== row, v.acceptsFirstResponder, usable(v) { out.append(v); return }
            }
            for child in v.subviews { walk(child) }
        }
        walk(row)
        return out
    }

    private func contains(_ v: NSView, where test: (NSView) -> Bool) -> Bool {
        v.subviews.contains { test($0) || contains($0, where: test) }
    }

    // MARK: Drawing

    /// Places the rings (and recolors them: theme changes call it without scrolling).
    func render(scroll: Bool = true) {
        nav?.keyboardFocus = visible && area == .nav
        guard visible, area == .page, let stop else {
            rowRing.detach()
            controlRing.detach()
            return
        }
        if let i = stops().firstIndex(where: { $0 === stop }) { lastIndex = i }
        rowRing.attach(to: stop)
        // A second ring picks the control when the row has several.
        if controls(in: stop).count > 1, let control = control(of: stop) {
            controlRing.attach(to: control)
        } else {
            controlRing.detach()
        }
        if scroll { stop.scrollToVisible(stop.bounds) }
    }

    /// The control of `row` that ←→ chose.
    private func control(of row: NSView) -> NSView? {
        let cs = controls(in: row)
        return cs.isEmpty ? nil : cs[min(controlIndex, cs.count - 1)]
    }

    /// The control Space and Return act on (tests).
    var highlightedControl: NSView? { area == .page ? stop.flatMap(control(of:)) : nil }

    var ringShown: Bool { rowRing.superview != nil }
}

/// The keyboard highlight: an accent ring over a row or control that never takes the mouse.
final class SettingsFocusRing: NSView {
    private let radius: CGFloat
    private let inset: CGFloat

    init(radius: CGFloat, inset: CGFloat) {
        self.radius = radius
        self.inset = inset
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 2
        layer?.actions = ["borderColor": NSNull(), "backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateLayer() {
        layer?.borderColor = Theme.tokens.accent.cgColor
        layer?.backgroundColor = Theme.tokens.accent.withAlphaComponent(0.08).cgColor
    }

    /// Over `target`: inside a row (inset), around a control (negative inset, in its superview).
    func attach(to target: NSView) {
        let host = inset < 0 ? (target.superview ?? target) : target
        if superview === host, constraintsTarget === target { needsDisplay = true; return }
        detach()
        host.addSubview(self, positioned: .above, relativeTo: nil)
        constraintsTarget = target
        NSLayoutConstraint.activate([
            leadingAnchor.constraint(equalTo: target.leadingAnchor, constant: inset),
            trailingAnchor.constraint(equalTo: target.trailingAnchor, constant: -inset),
            topAnchor.constraint(equalTo: target.topAnchor, constant: inset),
            bottomAnchor.constraint(equalTo: target.bottomAnchor, constant: -inset),
        ])
        needsDisplay = true
    }

    func detach() {
        removeFromSuperview()
        constraintsTarget = nil
    }

    private weak var constraintsTarget: NSView?
}
