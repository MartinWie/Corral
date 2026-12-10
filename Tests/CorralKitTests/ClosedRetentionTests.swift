import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Settings › Sessions › Closed sessions: all by default; otherwise at most N and/or the last N days,
/// forgotten like "Remove from List" (record and last screen, never transcripts).
@MainActor
struct ClosedRetentionTests {
    /// Four closed OpenCode sessions (kept at launch, their last screen searchable), the newest first;
    /// one stays open.
    func closedSessions(_ f: Fixture) -> (closed: [UUID], open: UUID) {
        var closed: [UUID] = []
        for i in 0..<4 {
            let id = f.manager.newSession(agent: .opencode, cwd: f.dir.path)
            f.terminal(id)?.text = "final screen \(i)"
            f.manager.close(id)
            closed.insert(id, at: 0)
        }
        return (closed, f.manager.newSession(agent: .opencode, cwd: f.dir.path))
    }

    func searchIds(_ f: Fixture, _ text: String) async -> Set<UUID> {
        f.manager.index.queue.sync {}
        let hits = await withCheckedContinuation { done in f.manager.index.search(text) { done.resume(returning: $0) } }
        return Set(hits.compactMap(\.corralSessionId))
    }

    @Test func keepsAllByDefaultAndPrunesWhatTheSettingLetsGo() async throws {
        let f = Fixture(start: true)
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        let (closed, open) = closedSessions(f)
        #expect(m.workspace.settings.keepClosed == .all && m.workspace.closedSessions.map(\.id) == closed)
        #expect(await searchIds(f, "final screen").count == 4)

        m.setKeepClosed(.last(2))
        #expect(m.workspace.closedSessions.map(\.id) == Array(closed.prefix(2)))
        #expect(m.workspace.sessions[closed[3]] == nil && m.workspace.sessions[open] != nil)
        // Their last screen leaves search with them.
        #expect(await searchIds(f, "final screen") == Set(closed.prefix(2)))

        // Each close keeps it at two.
        let another = m.newSession(agent: .opencode, cwd: f.dir.path)
        m.close(another)
        #expect(m.workspace.closedSessions.map(\.id) == [another, closed[0]])
        #expect(m.live[open] != nil)
    }

    @Test func daysCountFromWhenEachClosedAndApplyAtLaunch() throws {
        let f = Fixture(start: true)
        defer { f.cleanup() }
        let (closed, _) = closedSessions(f)
        // Closed 0, 10, 20 and 40 days ago.
        for (i, id) in closed.enumerated() {
            f.manager.workspace.sessions[id]?.closedAt = Date().addingTimeInterval(-Double([0, 10, 20, 40][i]) * 86_400)
        }
        f.manager.workspace.settings.keepClosed = .days(30)
        f.manager.saveNow(wait: true)
        f.manager.prepareForTermination()
        // Next launch: what is older than 30 days goes.
        f.makeManager()
        f.manager.start()
        #expect(Set(f.manager.workspace.closedSessions.map(\.id)) == Set(closed.prefix(3)))
        f.manager.pruneClosed(now: Date().addingTimeInterval(15 * 86_400))
        #expect(f.manager.workspace.closedSessions.map(\.id) == [closed[0], closed[1]])
    }

    @Test(.ownsGlobals) func settingsAsksBeforeForgetting() throws {
        let f = Fixture(start: true)
        defer { f.cleanup() }
        let (closed, _) = closedSessions(f)
        let w = SettingsWindowController(manager: f.manager)
        w.refresh()
        let days = w.keepForPopup, count = w.keepAtMostPopup
        #expect(days.titleOfSelectedItem == "Forever" && count.titleOfSelectedItem == "No limit")
        #expect(days.itemTitles == ["Forever", "7 days", "30 days", "90 days", "1 year", "", "Custom…"])
        #expect(count.itemTitles == ["No limit", "100", "250", "1000", "", "Custom…"])

        // Nothing to forget: no question.
        var asked: [String] = []
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        Presenter.alert = { alert, _, done in asked.append(alert.messageText); done(answer) }
        count.selectItem(withTitle: "100")
        w.keepClosedChanged(count)
        #expect(asked.isEmpty && f.manager.workspace.settings.keepClosed == .last(100))

        // A value set some other way is listed.
        f.manager.workspace.settings.keepClosed = .last(1)
        f.manager.emit(.settings)
        #expect(count.titleOfSelectedItem == "1" && count.numberOfItems == 7)
        f.manager.setKeepClosed(.all)
        #expect(count.titleOfSelectedItem == "No limit" && count.numberOfItems == 6)

        // Some would go: asked; Cancel keeps them and the popup goes back.
        f.manager.workspace.sessions[closed[3]]?.closedAt = Date().addingTimeInterval(-8 * 86_400)
        days.selectItem(withTitle: "7 days")
        w.keepClosedChanged(days)
        #expect(asked == ["Forget 1 closed session?"] && f.manager.workspace.settings.keepClosed == .all)
        #expect(f.manager.workspace.sessions[closed[3]] != nil && days.titleOfSelectedItem == "Forever")
        answer = .alertFirstButtonReturn
        days.selectItem(withTitle: "7 days")
        w.keepClosedChanged(days)
        #expect(f.manager.workspace.settings.keepClosed == .days(7) && f.manager.workspace.sessions[closed[3]] == nil)
        #expect(days.titleOfSelectedItem == "7 days")

        // Both at once: whichever forgets first.
        count.selectItem(withTitle: "100")
        w.keepClosedChanged(count)
        #expect(f.manager.workspace.settings.keepClosed == KeepClosed(count: 100, days: 7))

        // Custom…: a typed number; Cancel or nonsense changes nothing.
        func custom(_ popup: NSPopUpButton, _ text: String, _ response: NSApplication.ModalResponse = .alertFirstButtonReturn,
                    _ changed: (NSPopUpButton) -> Void) {
            Presenter.alert = { alert, _, done in
                (alert.accessoryView as? NSTextField)?.stringValue = text
                done(response)
            }
            popup.selectItem(withTitle: "Custom…")
            changed(popup)
        }
        custom(days, "45") { w.keepClosedChanged($0) }
        #expect(f.manager.workspace.settings.keepClosed == KeepClosed(count: 100, days: 45) && days.titleOfSelectedItem == "45 days")
        custom(count, "abc") { w.keepClosedChanged($0) }
        custom(count, "500", .alertSecondButtonReturn) { w.keepClosedChanged($0) }
        #expect(f.manager.workspace.settings.keepClosed.count == 100 && count.titleOfSelectedItem == "100")
        custom(w.copyLimitPopup, "7") { w.copyLimitChanged($0) }
        #expect(f.manager.workspace.settings.mirrorLimitGB == 7 && w.copyLimitPopup.titleOfSelectedItem == "7 GB")
        w.copyLimitPopup.selectItem(withTitle: "No limit")
        w.copyLimitChanged(w.copyLimitPopup)

        // Copies of server conversations: no limit by default.
        #expect(w.copyLimitPopup.titleOfSelectedItem == "No limit")
        w.copyLimitPopup.selectItem(withTitle: "10 GB")
        w.copyLimitChanged(w.copyLimitPopup)
        #expect(f.manager.workspace.settings.mirrorLimitGB == 10)
    }
}
