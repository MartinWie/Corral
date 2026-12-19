import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Settings search (⌘F): matching, ranking, the results list, and jumping to a row.
@MainActor
@Suite(.serialized)
struct SettingsSearchTests {
    typealias Entry = SettingsSearch.Entry

    func entry(_ pane: SettingsPane, _ title: String, _ caption: String = "", section: String = "Section") -> Entry {
        Entry(pane: pane, section: section, title: title, caption: caption, row: nil)
    }

    func command(_ s: SettingsSearch, _ selector: Selector) {
        _ = s.control(s.field, textView: NSTextView(), doCommandBy: selector)
    }

    func type(_ s: SettingsSearch, _ text: String) {
        s.field.stringValue = text
        s.update()
    }

    @Test func matchingIgnoresCaseAndAccentsAndNeedsEveryWord() {
        let entries = [entry(.general, "Résumé des sessions"), entry(.terminal, "Login shell", "Your SHELL from the passwd entry"),
                       entry(.sessions, "Keep closed sessions for", section: "Closed sessions")]
        #expect(SettingsSearch.rank(entries, "resume").map(\.title) == ["Résumé des sessions"])
        #expect(SettingsSearch.rank(entries, "RÉSUMÉ").count == 1)
        #expect(SettingsSearch.rank(entries, "shell passwd").map(\.title) == ["Login shell"])
        #expect(SettingsSearch.rank(entries, "shell zebra").isEmpty)
        #expect(SettingsSearch.rank(entries, "   ").isEmpty)
        // The section and the page's title count too.
        #expect(SettingsSearch.rank(entries, "closed").map(\.title) == ["Keep closed sessions for"])
        #expect(SettingsSearch.rank(entries, "terminal").map(\.title) == ["Login shell"])
    }

    @Test func rankingPutsTitleMatchesFirst() {
        let entries = [entry(.general, "Something", "mentions sound in its caption"),
                       entry(.general, "Play a background sound"),
                       entry(.general, "Resounding title"),
                       entry(.notifications, "Sound for errors"),
                       entry(.agents, "Other", section: "Sounds")]
        #expect(SettingsSearch.rank(entries, "sound").map(\.title)
            == ["Sound for errors", "Play a background sound", "Resounding title", "Something", "Other"])
        // Equal tiers keep page and row order.
        #expect(SettingsSearch.rank([entry(.terminal, "B sound"), entry(.general, "A sound")], "sound").map(\.title) == ["B sound", "A sound"])
    }

    @Test func typingShowsResultsAcrossPagesAndSaysWhenNothingMatches() throws {
        let s = SettingsKeyboardTests.Setup()
        let search = s.w.search!
        #expect(!search.active && search.results.isHidden && !s.w.nav.isHidden)
        #expect(s.command("f"))
        #expect(search.active && s.window.firstResponder === search.field.currentEditor())
        // Every page is indexed, the Shortcuts page's commands too.
        let all = search.entries()
        #expect(Set(all.map(\.pane)) == Set(SettingsPane.allCases))
        #expect(all.contains { $0.pane == .shortcuts && $0.title == "Next Pane" })
        type(search, "keep awake")
        #expect(s.w.nav.isHidden && !search.results.isHidden)
        let first = try #require(search.matches.first)
        #expect(first.pane == .general && first.row === s.w.keepAwakeRow)
        #expect(search.results.items.count == search.matches.count && search.results.items[0].selected)
        #expect(search.results.emptyLabel.isHidden)
        // ↓ ↑ move the choice and stop at the ends.
        command(search, #selector(NSResponder.moveUp(_:)))
        #expect(search.selected == 0)
        command(search, #selector(NSResponder.moveDown(_:)))
        #expect(search.selected == min(1, search.matches.count - 1))
        #expect(search.results.items[search.selected].selected && !search.results.items[0].selected || search.matches.count == 1)
        type(search, "zzqx nothing")
        #expect(search.matches.isEmpty && search.results.items.isEmpty)
        #expect(!search.results.emptyLabel.isHidden && search.results.emptyLabel.stringValue == "No settings match “zzqx nothing”.")
        command(search, #selector(NSResponder.insertNewline(_:)))
        #expect(search.active && s.w.pane == .general)
    }

    @Test func returnJumpsToTheRowAndHighlightsIt() throws {
        let s = SettingsKeyboardTests.Setup()
        let search = s.w.search!
        s.command("f")
        type(search, "copies of server")
        let match = try #require(search.matches.first)
        #expect(match.pane == .sessions)
        command(search, #selector(NSResponder.insertNewline(_:)))
        #expect(s.w.pane == .sessions && !search.active && !s.w.nav.isHidden && search.results.isHidden)
        #expect(s.keys.area == .page && s.keys.visible && s.keys.ringShown)
        #expect(s.keys.stop === match.row && s.keys.highlightedControl === s.w.copyLimitPopup)
        #expect(s.window.firstResponder === s.w.pages[.sessions])
        // The arrows go on from there.
        let stops = s.keys.stops()
        let at = try #require(stops.firstIndex { $0 === match.row })
        s.press(126)  // ↑
        #expect(s.keys.stop === stops[max(at - 1, 0)])
        // A click on a result does the same.
        s.command("f")
        type(search, "login shell")
        let item = try #require(search.results.items.first)
        item.mouseDown(with: NSEvent())
        #expect(s.w.pane == .terminal && s.keys.ringShown && !search.active)
    }

    @Test func escClearsTheSearchAndGivesTheListTheKeys() {
        let s = SettingsKeyboardTests.Setup()
        let search = s.w.search!
        s.command("f")
        type(search, "shell")
        #expect(!search.matches.isEmpty)
        command(search, #selector(NSResponder.cancelOperation(_:)))
        #expect(!search.active && search.query.isEmpty && search.matches.isEmpty)
        #expect(!s.w.nav.isHidden && search.results.isHidden && s.keys.area == .nav)
        // ⌘F again starts empty; a section key ends a search too.
        s.command("f")
        #expect(search.active && search.query.isEmpty)
        type(search, "shell")
        s.command("3")
        #expect(s.w.pane == .applications && !search.active && !s.w.nav.isHidden)
        // Closing the window ends it.
        s.command("f")
        type(search, "shell")
        s.w.windowWillClose(Notification(name: NSWindow.willCloseNotification))
        #expect(!search.active)
        // The field's clear button.
        s.command("f")
        type(search, "shell")
        search.field.stringValue = ""
        _ = search.field.target?.perform(search.field.action, with: search.field)
        #expect(search.results.isHidden && !s.w.nav.isHidden)
        search.results.applyTheme()
        // Only spaces is no search; reopening Settings ends one.
        s.command("f")
        type(search, "   ")
        #expect(!s.w.nav.isHidden && search.results.isHidden)
        type(search, "shell")
        s.keys.reset()
        #expect(!search.active && !s.w.nav.isHidden)
    }
}
