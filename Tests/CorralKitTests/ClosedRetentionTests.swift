import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Settings › General › Closed sessions to keep: all by default; otherwise the newest N or those of
/// the last N days, forgotten like "Remove from List" (record and last screen, never transcripts).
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
        let popup = w.keepClosedPopup
        #expect(popup.titleOfSelectedItem == "All")
        #expect(popup.itemTitles == ["All", "The last 100", "The last 250", "The last 1000", "From the last 7 days",
                                     "From the last 30 days", "From the last 90 days", "From the last 365 days"])

        // Nothing to forget: no question.
        var asked: [String] = []
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        Presenter.alert = { alert, _, done in asked.append(alert.messageText); done(answer) }
        popup.selectItem(withTitle: "The last 100")
        w.keepClosedChanged(popup)
        #expect(asked.isEmpty && f.manager.workspace.settings.keepClosed == .last(100))

        // Some would go: asked; Cancel keeps them and the popup goes back.
        f.manager.setKeepClosed(.all)
        f.manager.workspace.settings.keepClosed = .last(1)
        f.manager.emit(.settings)
        #expect(popup.titleOfSelectedItem == "The last 1" && popup.numberOfItems == 9)
        popup.selectItem(withTitle: "From the last 7 days")
        f.manager.workspace.sessions[closed[3]]?.closedAt = Date().addingTimeInterval(-8 * 86_400)
        w.keepClosedChanged(popup)
        #expect(asked == ["Forget 1 closed session?"] && f.manager.workspace.settings.keepClosed == .last(1))
        #expect(f.manager.workspace.sessions[closed[3]] != nil && popup.titleOfSelectedItem == "The last 1")
        answer = .alertFirstButtonReturn
        popup.selectItem(withTitle: "From the last 7 days")
        w.keepClosedChanged(popup)
        #expect(f.manager.workspace.settings.keepClosed == .days(7) && f.manager.workspace.sessions[closed[3]] == nil)
        #expect(popup.titleOfSelectedItem == "From the last 7 days" && popup.numberOfItems == 8)
    }
}
