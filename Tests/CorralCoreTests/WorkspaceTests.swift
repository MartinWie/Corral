import Foundation
import Testing
@testable import CorralCore

struct WorkspaceTests {
    func session(_ ws: inout Workspace, in folder: UUID? = nil, at index: Int? = nil) -> UUID {
        let r = SessionRecord(cwd: "/tmp")
        ws.addSession(r, in: folder, at: index)
        return r.id
    }

    @Test func sidebarSideIsSavedAndOlderStateKeepsItLeft() throws {
        var settings = AppSettings()
        #expect(!settings.sidebarOnRight)
        settings.sidebarOnRight = true
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).sidebarOnRight)
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).sidebarOnRight)
        #expect(try !JSONDecoder().decode(AppSettings.self, from: Data(#"{"sidebarOnRight":"yes"}"#.utf8)).sidebarOnRight)
    }

    @Test func addAndOrder() {
        var ws = Workspace()
        let a = session(&ws)
        let f = Folder(name: "F")
        ws.addFolder(f)
        let b = session(&ws, in: f.id)
        let c = session(&ws, at: 0)
        #expect(ws.openSessionsInOrder == [c, a, b])
        #expect(ws.parent(of: b) == .some(f.id))
        #expect(ws.parent(of: a) == .some(nil))
        #expect(ws.parent(of: UUID()) == nil)
    }

    @Test func moveWithinParentAdjustsIndex() {
        var ws = Workspace()
        let a = session(&ws), b = session(&ws), c = session(&ws)
        // NSOutlineView reports the index before removal: dropping a after c means index 3.
        do { let ok = ws.move(a, to: nil, at: 3); #expect(ok) }
        #expect(ws.openSessionsInOrder == [b, c, a])
        do { let ok = ws.move(a, to: nil, at: 0); #expect(ok) }
        #expect(ws.openSessionsInOrder == [a, b, c])
    }

    @Test func moveIntoFolderAndOut() {
        var ws = Workspace()
        let a = session(&ws)
        let f = Folder(name: "F")
        ws.addFolder(f)
        do { let ok = ws.move(a, to: f.id, at: nil); #expect(ok) }
        #expect(ws.children(of: f.id).map(\.id) == [a])
        do { let ok = ws.move(a, to: nil, at: 0); #expect(ok) }
        #expect(ws.children(of: f.id).isEmpty)
        #expect(ws.tree.first?.id == a)
    }

    @Test func folderCannotMoveIntoItself() {
        var ws = Workspace()
        let outer = Folder(name: "outer"), inner = Folder(name: "inner")
        ws.addFolder(outer)
        ws.addFolder(inner, in: outer.id)
        do { let ok = ws.move(outer.id, to: inner.id, at: nil); #expect(!ok) }
        do { let ok = ws.move(outer.id, to: outer.id, at: nil); #expect(!ok) }
        do { let ok = ws.move(inner.id, to: nil, at: nil); #expect(ok) }
    }

    @Test func closeAndReopenReturnsToFolder() {
        var ws = Workspace()
        let f = Folder(name: "F")
        ws.addFolder(f)
        let a = session(&ws, in: f.id)
        ws.selected = a
        ws.close(a)
        #expect(ws.openSessionsInOrder.isEmpty)
        #expect(ws.closedSessions.map(\.id) == [a])
        #expect(ws.sessions[a]?.lastFolder == f.id)
        #expect(ws.selected == nil)
        ws.reopen(a)
        #expect(ws.children(of: f.id).map(\.id) == [a])
        #expect(ws.sessions[a]?.closedAt == nil)
    }

    @Test func keepingClosedSessions() throws {
        var ws = Workspace()
        let now = Date(timeIntervalSince1970: 10_000_000)
        let ids = (0..<5).map { _ in session(&ws) }
        // Closed 3, 2, 1 and 0 days ago, in that order (newest first: ids[0]); ids[4] stays open.
        for i in (0..<4).reversed() { ws.close(ids[i], at: now.addingTimeInterval(-Double(i) * 86_400 - 60)) }
        #expect(ws.pastKeeping(.all, now: now).isEmpty)
        #expect(ws.pastKeeping(.last(2), now: now) == [ids[2], ids[3]])
        #expect(ws.pastKeeping(.last(10), now: now).isEmpty)
        #expect(ws.pastKeeping(.last(0), now: now) == Array(ids.prefix(4)))
        #expect(ws.pastKeeping(.days(2), now: now) == [ids[2], ids[3]])
        #expect(ws.pastKeeping(.days(30), now: now).isEmpty)
        #expect(!ws.pastKeeping(.last(0), now: now).contains(ids[4]))
        // A found one is added only where it would stay.
        let older = now.addingTimeInterval(-5 * 86_400), newer = now.addingTimeInterval(-30)
        #expect(ws.wouldKeep(closedAt: older, .all, now: now) && !ws.wouldKeep(closedAt: older, .days(2), now: now))
        #expect(ws.wouldKeep(closedAt: newer, .days(2), now: now) && ws.wouldKeep(closedAt: newer, .last(2), now: now))
        #expect(!ws.wouldKeep(closedAt: older, .last(2), now: now) && ws.wouldKeep(closedAt: older, .last(10), now: now))
        #expect(!ws.wouldKeep(closedAt: newer, .last(0), now: now))

        // Saved with the settings; anything unreadable, and older state, keeps all.
        var settings = AppSettings()
        #expect(settings.keepClosed == .all)
        for keep in [KeepClosed.last(250), .days(30), .all] {
            settings.keepClosed = keep
            #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).keepClosed == keep)
        }
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data(#"{"keepClosed":"weekly"}"#.utf8)).keepClosed == .all)
        settings.keepClosed = KeepClosed(count: 100, days: 7)
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).keepClosed == settings.keepClosed)
        #expect(ws.pastKeeping(KeepClosed(count: 10, days: 2), now: now) == [ids[2], ids[3]])
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).keepClosed == .all)
    }

    @Test func closedOrderIsNewestFirstAndSurvivesRoundTrip() throws {
        var ws = Workspace()
        let a = session(&ws), b = session(&ws), c = session(&ws)
        let t = Date(timeIntervalSince1970: 1_000_000)
        ws.close(a, at: t)
        ws.close(b, at: t.addingTimeInterval(10))
        ws.close(c, at: t.addingTimeInterval(20))
        ws.close(c, at: t.addingTimeInterval(30))
        #expect(ws.closedSessions.map(\.id) == [c, b, a])
        #expect(ws.closedCount == 3)
        #expect(ws.recentlyClosed(perDevice: 2).records.map(\.id) == [c, b])
        let decoded = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(ws))
        #expect(decoded.closedSessions.map(\.id) == [c, b, a])
        ws.reopen(b)
        ws.forget(a)
        #expect(ws.closedSessions.map(\.id) == [c])
        #expect(ws.closedCount == 1)
        // A record that is neither in the tree nor closed (e.g. a crash mid-move) is closed by repair.
        let orphan = SessionRecord(cwd: "/tmp")
        ws.sessions[orphan.id] = orphan
        ws.repair()
        #expect(Set(ws.closedSessions.map(\.id)) == [c, orphan.id])
    }

    @Test func reopenFallsBackToRootWhenFolderGone() {
        var ws = Workspace()
        let f = Folder(name: "F")
        ws.addFolder(f)
        let a = session(&ws, in: f.id)
        ws.close(a)
        ws.deleteFolder(f.id)
        ws.reopen(a)
        #expect(ws.tree.map(\.id) == [a])
    }

    @Test func deleteFolderKeepsChildrenInPlace() {
        var ws = Workspace()
        let x = session(&ws)
        let f = Folder(name: "F")
        ws.addFolder(f)
        let a = session(&ws, in: f.id), b = session(&ws, in: f.id)
        let y = session(&ws)
        ws.deleteFolder(f.id)
        #expect(ws.tree.map(\.id) == [x, a, b, y])
        #expect(ws.folders[f.id] == nil)
    }

    @Test func folderDirectoryInherits() {
        var ws = Workspace()
        let outer = Folder(name: "o", directory: "/repo")
        let inner = Folder(name: "i")
        ws.addFolder(outer)
        ws.addFolder(inner, in: outer.id)
        #expect(ws.directory(forFolder: inner.id) == "/repo")
        #expect(ws.directory(forFolder: nil) == nil)
    }

    @Test func repairClosesOrphans() {
        var ws = Workspace()
        let orphan = SessionRecord(cwd: "/tmp")
        ws.sessions[orphan.id] = orphan
        ws.tree.append(.session(UUID()))
        ws.repair()
        #expect(ws.sessions[orphan.id]?.closedAt != nil)
        #expect(ws.tree.isEmpty)
    }

    @Test func persistenceRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = WorkspaceStore(url: dir.appendingPathComponent("state.json"))
        var ws = Workspace()
        let f = Folder(name: "F", directory: "/x")
        ws.addFolder(f)
        var r = SessionRecord(cwd: "/tmp", agent: .claude, title: "t", agentSessionId: "abc")
        r.customName = "mine"
        ws.addSession(r, in: f.id)
        ws.selected = r.id
        try store.save(ws)
        let loaded = store.load()
        #expect(loaded.tree == ws.tree)
        #expect(loaded.sessions[r.id]?.customName == "mine")
        #expect(loaded.sessions[r.id]?.restoreInput == "claude --resume abc")
        #expect(loaded.folders[f.id]?.directory == "/x")
        #expect(loaded.selected == r.id)
    }

    /// Claude's /rename: the first sync only records the conversation's name (the user's stays); a
    /// rename after that beats the user's own.
    @Test func agentNameFollowsTheLatestRename() {
        var ws = Workspace()
        var named = SessionRecord(cwd: "/repo", agent: .claude, title: "Thumbs", agentSessionId: "s1")
        named.customName = "Mine"
        var older = SessionRecord(cwd: "/repo", agent: .claude, title: "Thumbs", agentSessionId: "s2")
        older.customName = "Also mine"
        ws.addSession(named)
        ws.addSession(older)
        let baseline = ws.setAgentName("", for: named.id), firstSeen = ws.setAgentName("Old name", for: older.id)
        #expect(baseline && firstSeen)
        #expect(ws.sessions[named.id]?.displayTitle == "Mine" && ws.sessions[older.id]?.displayTitle == "Also mine")
        let renamed = ws.setAgentName("Thumb sizes", for: named.id)
        #expect(renamed && ws.sessions[named.id]?.customName == nil && ws.sessions[named.id]?.displayTitle == "Thumb sizes")
        // Claude writes the name again every turn: no change.
        ws.sessions[named.id]?.customName = "Mine again"
        let again = ws.setAgentName("Thumb sizes", for: named.id), unknown = ws.setAgentName("Other", for: UUID())
        #expect(!again && !unknown && ws.sessions[named.id]?.displayTitle == "Mine again")
    }

    @Test func corruptStateIsKeptAside() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("state.json")
        try Data("{nope".utf8).write(to: url)
        let (ws, problem) = WorkspaceStore(url: url).read()
        #expect(ws.tree.isEmpty)
        guard case .damaged(let backup)? = problem else { Issue.record("not reported"); return }
        #expect(try Data(contentsOf: backup) == Data("{nope".utf8))
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.contains { $0.hasPrefix("state.corrupt-") })
    }

    /// Only a missing file is a new install; one that can't be read stays where it is.
    @Test func unreadableStateIsNoNewInstall() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("state.json")
        #expect(WorkspaceStore(url: url).read().1 == nil)
        // A folder in its place fails to read for root too.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        #expect(WorkspaceStore(url: url).read().1 == .unreadable)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test func oneBadServerKeepsTheOthers() throws {
        var settings = AppSettings()
        settings.hosts = [RemoteHost(name: "a", target: "a"), RemoteHost(name: "b", target: "b")]
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        var hosts = try #require(json["hosts"] as? [[String: Any]])
        hosts[0]["id"] = "not an id"
        json["hosts"] = hosts
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(back.hosts.map(\.name) == ["b"])
    }

    @Test func resumeCommands() {
        #expect(AgentKind.claude.resumeCommand(sessionId: "abc-1") == "claude --resume abc-1")
        #expect(AgentKind.opencode.resumeCommand(sessionId: "ses_X") == "opencode -s ses_X")
        #expect(AgentKind.pi.resumeCommand(sessionId: "/a b/c.jsonl") == "pi --session '/a b/c.jsonl'")
        #expect(shellQuote("it's") == "'it'\\''s'")
        var r = SessionRecord(cwd: "/", agent: .claude, agentSessionId: "s")
        r.bgJobId = "job1"
        #expect(r.restoreInput == "claude attach job1 || ! claude --bg --resume s || claude attach job1")
        r.agentRunning = false
        #expect(r.restoreInput == nil)
        #expect(r.reopenInput == "claude attach job1 || ! claude --bg --resume s || claude attach job1")
        r.agentSessionId = nil
        #expect(r.reopenInput == "claude attach job1")
    }

    /// Once a server is saved, items group by device and never share a folder across devices.
    @Test func devicesStayApart() {
        var ws = Workspace()
        let local = session(&ws)
        #expect(ws.devices == nil && ws.displayTree.map(\.id) == [local])
        let box = UUID()
        ws.settings.hosts = [RemoteHost(id: box, name: "Box", target: "box")]
        var remote = SessionRecord(cwd: "/srv")
        remote.host = box
        let mac = Folder(name: "Mac")
        ws.addFolder(mac)
        // A folder of this Mac doesn't take a server's session: the top level instead.
        ws.addSession(remote, in: mac.id, at: 0)
        #expect(ws.parent(of: remote.id) == .some(nil))
        #expect(ws.devices == [nil, box])
        #expect(ws.displayTree.map(\.id) == [local, mac.id, remote.id])
        let crossed = ws.move(remote.id, to: mac.id, at: nil)
        #expect(!crossed)

        var server = Folder(name: "Srv")
        server.host = box
        ws.addFolder(server)
        let inServer = ws.move(remote.id, to: server.id, at: nil), localIn = ws.move(local, to: server.id, at: nil)
        #expect(inServer && !localIn)
        #expect(ws.openSessionsInOrder == [local, remote.id])
        ws.settings.collapsedDevices = [Workspace.deviceKey(box)]
        #expect(ws.visibleSessionsInOrder == [local])

        // State from before groups: a server's session in this Mac's folder moves out, after it.
        ws.tree = [.folder(mac.id, [.session(local), .session(remote.id)]), .folder(server.id, [])]
        let moved = ws.keepDevicesApart()
        #expect(moved)
        #expect(ws.tree == [.folder(mac.id, [.session(local)]), .session(remote.id), .folder(server.id, [])])
        let again = ws.keepDevicesApart()
        #expect(!again)
        var old = Folder(name: "Old")
        old.host = box
        ws.addFolder(old)
        ws.tree = [.session(local), .folder(old.id, [.session(remote.id)])]

        // A closed one reopens in its folder only while that folder is on its device.
        ws.close(remote.id)
        ws.folders[old.id]?.host = nil
        ws.reopen(remote.id)
        #expect(ws.parent(of: remote.id) == .some(nil))
    }
}

