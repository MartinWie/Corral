import AppKit
import Carbon.HIToolbox
@testable import CorralCore
import Testing
@testable import CorralKit

/// Settings without the mouse: the section list, the row highlight, and the window's ⌘ keys.
@MainActor
@Suite(.serialized)
struct SettingsKeyboardTests {
    final class Setup {
        let f = Fixture()
        let suite: String
        let w: SettingsWindowController
        let menu: NSMenu
        var window: SettingsWindow { w.window as! SettingsWindow }
        var keys: SettingsKeyboard { w.keyboard }

        init(shortcuts: Bool = true) {
            suite = scratchSuite("corral-settings-keys")
            let defaults = UserDefaults(suiteName: suite)!
            var store: ShortcutStore?
            _ = NSApplication.shared
            let app = AppDelegate(makeTerminals: { FakeFactory() }, shortcutDefaults: defaults)
            menu = app.buildMenu()
            if shortcuts {
                let s = ShortcutStore(defaults: defaults)
                s.register(menu)
                store = s
            }
            w = SettingsWindowController(manager: f.manager, shortcuts: store)
            w.window?.contentView?.layoutSubtreeIfNeeded()
        }

        deinit {
            f.cleanup()
            removeSuite(suite)
        }

        func press(_ code: Int, _ chars: String = "", _ mods: NSEvent.ModifierFlags = []) {
            window.keyDown(with: keyEvent(UInt16(code), chars: chars, modifiers: mods))
        }

        /// The main menu's ⌘`chars` item, sent the way the menu sends it while Settings is in front (its
        /// target is open, so the front window's controller gets it); false when Settings doesn't take it.
        @discardableResult
        func command(_ chars: String) -> Bool {
            func find(_ m: NSMenu) -> NSMenuItem? {
                for item in m.items {
                    if item.keyEquivalent == chars, item.keyEquivalentModifierMask == .command { return item }
                    if let sub = item.submenu, let hit = find(sub) { return hit }
                }
                return nil
            }
            guard let item = find(menu), item.target == nil, let action = item.action, w.responds(to: action) else { return false }
            return NSApp.sendAction(action, to: w, from: item)
        }

        /// Opens `pane` with the menu's section commands (⌘1…⌘8, ⌘9 the last, ⌘[ back from there).
        @MainActor func open(_ pane: SettingsPane) {
            guard let i = keys.visiblePanes.firstIndex(of: pane) else { return }
            command(i < 8 ? String(i + 1) : "9")
            while w.pane != pane, command("["), w.pane != keys.visiblePanes.first {}
        }
    }

    @Test func arrowsMoveTheSectionAndStopAtTheEnds() {
        let s = Setup()
        #expect(s.keys.area == .nav && s.w.pane == .general)
        s.press(kVK_UpArrow)
        #expect(s.w.pane == .general)
        #expect(s.w.nav.keyboardFocus)
        s.press(kVK_DownArrow)
        #expect(s.w.pane == .agents && s.w.nav.items[1].selected)
        #expect(s.w.pages[.agents]?.isHidden == false)
        for _ in 0..<20 { s.press(kVK_DownArrow) }
        #expect(s.w.pane == .terminal)
        s.press(kVK_UpArrow)
        #expect(s.w.pane == .skills)
        // Esc in the list leaves the window alone (no close, no cancel).
        s.press(kVK_Escape)
        #expect(s.keys.area == .nav && s.w.pane == .skills)
    }

    @Test func commandNumbersAndBracketsChangeTheSection() {
        let s = Setup()
        #expect(s.command("3"))
        #expect(s.w.pane == .applications)
        #expect(s.command("9"))
        #expect(s.w.pane == .terminal && s.keys.visiblePanes.last == .terminal)
        #expect(s.command("["))
        #expect(s.w.pane == .skills)
        #expect(s.command("]") && s.command("]"))
        #expect(s.w.pane == .terminal)
        #expect(s.command("1"))
        #expect(s.command("["))
        #expect(s.w.pane == .general)
        // Other menu commands aren't Settings'.
        #expect(!s.command("k"))
        // Without a Shortcuts page there is one section less: ⌘9 is still the last, like Last Session.
        let plain = Setup(shortcuts: false)
        let panes = plain.keys.visiblePanes
        #expect(panes.count == s.keys.visiblePanes.count - 1 && !panes.contains(.shortcuts))
        #expect(plain.command("7"))
        #expect(plain.w.pane == panes[6])
        #expect(plain.command("9"))
        #expect(plain.w.pane == panes.last)
    }

    @Test func tabGoesIntoThePageAndBack() throws {
        let s = Setup()
        s.press(kVK_Tab)
        #expect(s.keys.area == .page && s.keys.visible && s.keys.ringShown)
        #expect(!s.w.nav.keyboardFocus)
        #expect(s.window.firstResponder === s.w.pages[.general])
        let stops = s.keys.stops()
        #expect(s.keys.stop === stops.first && s.keys.stop === s.w.keepAwakeRow)
        s.press(kVK_Tab, "", .shift)
        #expect(s.keys.area == .nav && !s.keys.ringShown && s.w.nav.keyboardFocus)
        #expect(s.window.firstResponder === s.w.nav)
        // Return and → go in too, back to the row left.
        s.press(kVK_Return)
        #expect(s.keys.area == .page && s.keys.stop === s.w.keepAwakeRow)
        s.press(kVK_DownArrow)
        let second = try #require(s.keys.stop)
        s.press(kVK_Escape)
        #expect(s.keys.area == .nav)
        s.press(kVK_RightArrow)
        #expect(s.keys.area == .page && s.keys.stop === second)
        // A click hides the ring.
        s.keys.mouseUsed(at: NSPoint(x: -100, y: -100))
        #expect(!s.keys.visible && !s.keys.ringShown)
    }

    @Test func highlightSkipsDisabledRowsAndStopsAtTheEnds() throws {
        let s = Setup()
        s.f.manager.setKeepAwake(false)
        s.w.refreshKeepAwake()
        let stops = s.keys.stops()
        #expect(stops.first === s.w.keepAwakeRow)
        #expect(!stops.contains { $0 === s.w.keepDisplayRow })
        s.press(kVK_Tab)
        s.press(kVK_DownArrow)
        #expect(s.keys.stop === stops[1] && s.keys.stop !== s.w.keepDisplayRow)
        for _ in 0..<40 { s.press(kVK_DownArrow) }
        #expect(s.keys.stop === stops.last)
        for _ in 0..<40 { s.press(kVK_UpArrow) }
        #expect(s.keys.stop === stops.first)
        // Turned on, the row it depends on can be reached.
        s.f.manager.setKeepAwake(true)
        s.w.refreshKeepAwake()
        #expect(s.keys.stops()[1] === s.w.keepDisplayRow)
    }

    @Test func spaceFlipsTheRowsSwitch() {
        let s = Setup()
        s.f.manager.setKeepAwake(false)
        s.w.refreshKeepAwake()
        s.press(kVK_Tab)
        #expect(s.keys.highlightedControl === s.w.keepAwakeSwitch)
        s.press(kVK_Space, " ")
        #expect(s.f.manager.workspace.settings.keepAwake)
        #expect(s.w.keepAwakeSwitch.state == .on)
        s.press(kVK_Space, " ")
        #expect(!s.f.manager.workspace.settings.keepAwake)
    }

    @Test(.ownsGlobals) func returnOpensAPopupAndArrowsStepItsValue() throws {
        var opened: [NSPopUpButton] = []
        let saved = SettingsKeyboard.openPopup
        SettingsKeyboard.openPopup = { opened.append($0) }
        defer { SettingsKeyboard.openPopup = saved }
        let s = Setup()
        s.open(.sessions)
        #expect(s.w.pane == .sessions)
        s.press(kVK_Tab)
        let stops = s.keys.stops()
        let row = try #require(stops.first { s.keys.controls(in: $0).first === s.w.copyLimitPopup })
        while s.keys.stop !== row { s.press(kVK_DownArrow) }
        s.press(kVK_Return)
        #expect(opened == [s.w.copyLimitPopup])
        // → picks the next value without opening the menu; it never lands on Custom…, which asks.
        #expect(s.f.manager.workspace.settings.mirrorLimitGB == nil)
        s.press(kVK_RightArrow)
        #expect(s.f.manager.workspace.settings.mirrorLimitGB == 1)
        for _ in 0..<10 { s.press(kVK_RightArrow) }
        #expect(s.f.manager.workspace.settings.mirrorLimitGB == 100)
        #expect(s.w.copyLimitPopup.titleOfSelectedItem?.hasSuffix("…") == false)
        s.press(kVK_LeftArrow)
        #expect(s.f.manager.workspace.settings.mirrorLimitGB == 25)
        #expect(opened.count == 1)
    }

    final class Target: NSObject {
        var hits = 0
        @objc func hit(_ sender: Any?) { hits += 1 }
    }

    @Test func returnPressesARowsButton() throws {
        let s = Setup()
        s.command("9")
        #expect(s.w.pane == .terminal)
        let target = Target()
        s.w.reloadButton.target = target
        s.w.reloadButton.action = #selector(Target.hit(_:))
        s.press(kVK_Tab)
        let page = try #require(s.w.pages[.terminal])
        #expect(s.keys.stops().allSatisfy { $0.isDescendant(of: page) })
        while s.keys.highlightedControl !== s.w.reloadButton, s.keys.stop !== s.keys.stops().last { s.press(kVK_DownArrow) }
        #expect(s.keys.highlightedControl === s.w.reloadButton)
        s.press(kVK_Return)
        #expect(target.hits == 1)
        // One control: ←→ stay on it, no second ring.
        s.press(kVK_RightArrow)
        #expect(s.keys.highlightedControl === s.w.reloadButton)
    }

    @Test func shortcutRecorderStillTakesItsKeys() throws {
        let s = Setup()
        s.open(.shortcuts)
        #expect(s.w.pane == .shortcuts)
        let view = try #require(s.w.shortcutsView)
        s.press(kVK_Tab)
        let recorderRow = try #require(s.keys.stops().first { s.keys.controls(in: $0).first is ShortcutRecorderView })
        while s.keys.stop !== recorderRow { s.press(kVK_DownArrow) }
        let recorder = try #require(s.keys.highlightedControl as? ShortcutRecorderView)
        #expect(view.rows.contains { $0.recorder === recorder })
        s.press(kVK_Return)
        #expect(recorder.isRecording && s.window.firstResponder === recorder)
        // While it records, ⌘ keys and Esc are the field's: the window's views get ⌘1 before the menu.
        #expect(s.window.performKeyEquivalent(with: keyEvent(UInt16(kVK_ANSI_1), chars: "1", modifiers: .command)))
        #expect(s.w.pane == .shortcuts)
        recorder.beginRecording()
        recorder.keyDown(with: keyEvent(UInt16(kVK_Escape), chars: "\u{1b}"))
        #expect(!recorder.isRecording && s.keys.area == .page)
        // Not recording, keys the field doesn't take reach the highlight.
        let before = try #require(s.keys.stops().firstIndex { $0 === recorderRow })
        recorder.keyDown(with: keyEvent(UInt16(kVK_DownArrow), chars: ""))
        #expect(s.keys.stops().firstIndex { $0 === s.keys.stop } == min(before + 1, s.keys.stops().count - 1))
        recorder.keyDown(with: keyEvent(UInt16(kVK_Escape), chars: "\u{1b}"))
        #expect(s.keys.area == .nav)
    }

    @Test func switchingSectionsResetsTheHighlight() {
        let s = Setup()
        s.press(kVK_Tab)
        #expect(s.keys.area == .page)
        s.command("2")
        #expect(s.keys.area == .nav && s.keys.stop == nil && !s.keys.ringShown)
        s.keys.reset()
        #expect(!s.keys.visible && !s.w.nav.keyboardFocus)
    }

    @Test func keysReachTheHighlightThroughTheResponderChain() throws {
        let s = Setup()
        s.keys.reset()
        #expect(s.window.firstResponder === s.w.nav)
        s.window.sendEvent(keyEvent(UInt16(kVK_Tab), chars: "\t"))
        #expect(s.keys.area == .page && s.window.firstResponder === s.w.pages[.general])
        let first = try #require(s.keys.stop)
        s.window.sendEvent(keyEvent(UInt16(kVK_DownArrow), chars: ""))
        #expect(s.keys.stop !== first && s.keys.stop === s.keys.stops()[1])
    }

    @Test func aSearchMatchOnARowWithoutControlsGoesOnFromThere() throws {
        let s = Setup()
        s.f.manager.setKeepAwake(false)
        s.w.refreshKeepAwake()
        let stops = s.keys.stops()
        let row = try #require(s.w.keepDisplayRow)
        #expect(!stops.contains { $0 === row })
        s.keys.jump(to: .general, row: row)
        #expect(s.keys.stop === row && s.keys.ringShown)
        // Space has nothing to use and leaves the ring where it is.
        s.press(kVK_Space, " ")
        #expect(s.keys.stop === row)
        s.press(kVK_DownArrow)
        #expect(s.keys.stop === stops[1])
        s.keys.jump(to: .general, row: row)
        s.press(kVK_UpArrow)
        #expect(s.keys.stop === s.w.keepAwakeRow)
    }

    @Test func aShortcutFieldLeftBehindDoesNotTakeTheNextKey() throws {
        let s = Setup()
        s.open(.shortcuts)
        s.press(kVK_Tab)
        let rows = s.keys.stops().filter { s.keys.controls(in: $0).first is ShortcutRecorderView }
        try #require(rows.count >= 2)
        while s.keys.stop !== rows[0] { s.press(kVK_DownArrow) }
        let a = try #require(s.keys.highlightedControl as? ShortcutRecorderView)
        s.window.sendEvent(keyEvent(UInt16(kVK_Return), chars: "\r"))
        #expect(a.isRecording)
        s.window.sendEvent(keyEvent(UInt16(kVK_Escape), chars: "\u{1b}"))
        #expect(!a.isRecording && s.window.firstResponder === a)
        // The ring moves on: the next Return is for the row it is on, not the field left behind.
        s.window.sendEvent(keyEvent(UInt16(kVK_DownArrow), chars: ""))
        #expect(s.window.firstResponder === s.w.pages[.shortcuts])
        let b = try #require(s.keys.highlightedControl as? ShortcutRecorderView)
        s.window.sendEvent(keyEvent(UInt16(kVK_Return), chars: "\r"))
        #expect(!a.isRecording && b.isRecording)
        b.cancelRecording()
    }

    @Test func escInATextFieldGoesBackToItsRow() throws {
        let s = Setup()
        var found: (NSView, NSTextField)?
        for pane in s.keys.visiblePanes where found == nil {
            s.keys.jump(to: pane, row: nil)
            for row in s.keys.stops() {
                if let f = s.keys.controls(in: row).first(where: { $0 is NSTextField }) as? NSTextField {
                    found = (row, f)
                    break
                }
            }
        }
        let (row, field) = try #require(found)
        #expect(s.window.makeFirstResponder(field))
        #expect((s.window.firstResponder as? NSTextView)?.isFieldEditor == true)
        s.window.sendEvent(keyEvent(UInt16(kVK_Escape), chars: "\u{1b}"))
        #expect(s.keys.area == .page && s.keys.stop === row && s.keys.ringShown)
        #expect(s.window.firstResponder === s.w.pages[s.w.pane])
    }

    @Test func aRowThatOpensIsItsOwnFirstControl() {
        let s = Setup()
        let toggle = NSSwitch()
        let row = SkillRow(name: "demo", tag: "", tagColor: nil, cells: [toggle], expanded: false)
        let holder = NSView()
        holder.addSubview(row)
        let controls = s.keys.controls(in: row)
        #expect(controls.first === row && controls.contains { $0 === toggle })
    }

    @Test func rebuiltRowsKeepTheRingsPlace() throws {
        let s = Setup()
        s.command("3")
        let page = try #require(s.w.pages[.applications])
        func lists(_ v: NSView) -> [SettingsList] { (v as? SettingsList).map { [$0] } ?? v.subviews.flatMap(lists) }
        let list = try #require(lists(page).first { $0.rows.count >= 3 })
        s.press(kVK_Tab)
        let old = list.rows[1]
        while s.keys.stop !== old, s.keys.stop !== s.keys.stops().last { s.press(kVK_DownArrow) }
        try #require(s.keys.stop === old)
        // New views for the same rows, as after an edit; the old one is still around (held here).
        let toggles = list.rows.map { _ in NSSwitch() }
        let fresh = toggles.map { SettingsRow(title: "Row", caption: nil, accessory: $0) as NSView }
        list.setRows(fresh)
        // Space is for the row now at the ring's place.
        s.press(kVK_Space, " ")
        #expect(toggles[1].state == .on && s.keys.stop === fresh[1])
        s.press(kVK_DownArrow)
        #expect(s.keys.stop === fresh[2])
        s.press(kVK_UpArrow)
        #expect(s.keys.stop === fresh[1])
    }

    @Test func theFirstKeyAfterAClickOnlyShowsTheRing() throws {
        let s = Setup()
        s.f.manager.setKeepAwake(false)
        s.w.refreshKeepAwake()
        let toggle = s.w.keepAwakeSwitch
        s.keys.mouseUsed(at: toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil))
        #expect(s.keys.area == .page && s.keys.stop === s.w.keepAwakeRow && !s.keys.ringShown)
        for code in [kVK_Space, kVK_Return, kVK_RightArrow, kVK_LeftArrow] {
            s.keys.mouseUsed(at: toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil))
            s.press(code, code == kVK_Space ? " " : "")
            #expect(!s.f.manager.workspace.settings.keepAwake && s.keys.ringShown && s.keys.stop === s.w.keepAwakeRow)
        }
        s.press(kVK_Space, " ")
        #expect(s.f.manager.workspace.settings.keepAwake)
    }

    @Test func escStaysWithAFieldThatNeedsIt() throws {
        let s = Setup()
        var fields: [(NSTextField, SettingsPane)] = []
        for pane in s.keys.visiblePanes {
            s.keys.jump(to: pane, row: nil)
            for row in s.keys.stops() {
                fields += s.keys.controls(in: row).compactMap { $0 as? NSTextField }.map { ($0, pane) }
            }
        }
        let (search, searchPane) = try #require(fields.first { $0.0 is NSSearchField })
        s.keys.jump(to: searchPane, row: nil)
        #expect(s.window.makeFirstResponder(search))
        let editor = try #require(s.window.firstResponder as? NSTextView)
        // A search field with text clears it first.
        search.stringValue = "x"
        let esc = keyEvent(UInt16(kVK_Escape), chars: "\u{1b}")
        #expect(!s.keys.leaveField(esc))
        // Text being composed (an input method) is the field's to cancel.
        search.stringValue = ""
        editor.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText() && !s.keys.leaveField(esc))
        editor.unmarkText()
        // An empty search field: Esc leaves it.
        editor.string = ""
        #expect(s.keys.leaveField(esc) && s.window.firstResponder === s.w.pages[searchPane])
        // A field with an open list (Servers' field to add) keeps Esc for the list.
        let shown = Presenter.list
        defer { Presenter.list = shown }
        Presenter.list = { _, _ in }
        let choice = ChoiceField()
        choice.offer(["box"])
        s.w.pages[searchPane]!.addSubview(choice)
        #expect(s.window.makeFirstResponder(choice))
        choice.openList()
        #expect(choice.isOpen && !s.keys.leaveField(esc))
        choice.removeFromSuperview()
        #expect(!choice.isOpen)
    }

    @Test func escFromThePageDuringASearchGoesBackToItsField() {
        let s = Setup()
        let search = s.w.search!
        s.command("f")
        search.field.stringValue = "shell"
        search.update()
        // The page, as after a click there.
        let page = s.w.pages[s.w.pane]!
        s.keys.mouseUsed(at: page.convert(NSPoint(x: page.bounds.midX, y: page.bounds.midY), to: nil))
        #expect(s.keys.area == .page)
        s.press(kVK_Escape)
        #expect(search.active && s.window.firstResponder === search.field.currentEditor())
        #expect(s.w.nav.isHidden && s.w.pane == .general)
    }
}

