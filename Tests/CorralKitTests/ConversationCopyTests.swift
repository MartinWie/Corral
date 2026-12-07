import AppKit
@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// A server's agent conversations are copied to this Mac in the background, searchable and in Closed;
/// once the server is removed they go on here. Conversations found on this Mac join Closed too. The host
/// is a real corral-server through `via`, its home a temp folder.
@MainActor
@Suite(.serialized)
struct ConversationCopyTests {
    struct Host {
        let home: URL
        let socket: String
        let remote: RemoteHost
        var claude: URL { home.appendingPathComponent(".claude/projects/-srv-app/c1.jsonl") }
        var pi: URL { home.appendingPathComponent(".pi/agent/sessions/--srv-app--/p1.jsonl") }
    }

    static func line(_ obj: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: obj), as: UTF8.self) + "\n"
    }

    static func claudeLine(_ text: String, at: String = "2026-11-01T10:00:00.000Z") -> String {
        line(["type": "user", "cwd": "/srv/app", "timestamp": at, "message": ["role": "user", "content": text]])
    }

    static func piLine(_ text: String, at: String = "2026-11-02T10:00:01.000Z") -> String {
        line(["type": "message", "timestamp": at, "message": ["role": "user", "content": [["type": "text", "text": text]]]])
    }

    func host() throws -> Host {
        let binary = try #require(HostRestartTests.server)
        let home = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ccc-\(UUID().uuidString)")
        let socket = NSTemporaryDirectory() + "ccc-\(UInt32.random(in: 0...UInt32.max)).sock"
        let remote = RemoteHost(name: "box", target: "box",
                                via: "exec env -i HOME=\(shellQuote(home.path)) PATH=/usr/bin:/bin \(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))")
        let h = Host(home: home, socket: socket, remote: remote)
        for (url, text) in [(h.claude, Self.claudeLine("deploy the walrus service")),
                            (h.pi, Self.line(["type": "session", "id": "p1", "cwd": "/srv/app", "timestamp": "2026-11-02T10:00:00.000Z"])
                                + Self.piLine("tune the walrus cache"))] {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return h
    }

    func connect(_ h: Host) async -> Fixture {
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        f.manager.foundQuiet = 0
        f.manager.mirrors.delay = 0.05
        f.manager.mirrors.enabled = true
        f.manager.hosts.connects = true
        f.manager.setHosts([h.remote])
        // Never this Mac's own conversations: the delete test removes what the server lists.
        await waitUntil(timeout: 30) { if case .connected = f.manager.hosts.state(h.remote.id) { true } else { false } }
        let listed = await withCheckedContinuation { done in f.manager.hosts.request(h.remote.id, ["t": "transcripts"]) { done.resume(returning: $0) } }
        precondition((listed?["claude"] as? String)?.hasPrefix(h.home.path + "/") == true
                     && (listed?["pi"] as? String)?.hasPrefix(h.home.path + "/") == true, "test server outside its home")
        return f
    }

    func stop(_ f: Fixture, _ h: Host) async {
        if case .connected = f.manager.hosts.state(h.remote.id) {
            _ = await withCheckedContinuation { done in f.manager.hosts.request(h.remote.id, ["t": "quit"]) { done.resume(returning: $0) } }
        }
        f.manager.hosts.stopAll()
        f.cleanup()
        try? FileManager.default.removeItem(at: h.home)
    }

    func search(_ f: Fixture, _ q: String) async -> [SearchHit] {
        f.manager.index.queue.sync {}
        return await withCheckedContinuation { done in f.manager.index.search(q) { done.resume(returning: $0) } }
    }

    func found(_ f: Fixture, on host: UUID?) -> [SessionRecord] {
        f.manager.workspace.closedSessions.filter { $0.host == host && $0.agent != .shell }
    }

    @Test func deviceCollisionsSurviveMigrationAndOpenOnTheirOrigin() async throws {
        let f = Fixture { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        defer { f.cleanup() }
        let m = f.manager!, roots = f.env.roots
        var sharedRoot = roots.piSessions.path
        let hosts = [RemoteHost(name: "one", target: "one"), RemoteHost(name: "two", target: "two")]
        m.setHosts(hosts)
        try m.index.open()
        let devices: [UUID?] = [nil] + hosts.map(\.id)
        for (i, host) in devices.enumerated() {
            let dir = host.map { f.dir.appendingPathComponent("hosts/\($0.uuidString)") }
            let pi = dir?.appendingPathComponent("pi") ?? roots.piSessions
            let claude = dir?.appendingPathComponent("claude") ?? roots.claudeProjects
            for (file, text) in [(pi.appendingPathComponent("project/same.jsonl"), Self.line(["type": "session", "id": "same", "cwd": "/srv", "timestamp": "2026-11-02T10:00:00.000Z"]) + Self.piLine("device\(i) pi") + Self.line(["type": "session_info", "name": "Pi \(i)"])),
                                 (claude.appendingPathComponent("project/same.jsonl"), Self.claudeLine("device\(i) claude") + Self.line(["type": "custom-title", "customTitle": "Claude \(i)", "sessionId": "same"]))] {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file)
            }
            await withCheckedContinuation { done in
                if let host { m.index.refreshMirror(claude: claude, pi: pi, piRemote: sharedRoot, host: host) { done.resume() } }
                else { m.index.refresh([.pi, .claude], roots: roots) { done.resume() } }
            }
            if host == nil {
                // Directory enumeration on macOS may return /private/var rather than /var.
                let local = try #require(await search(f, "device0").first { $0.agent == .pi })
                sharedRoot = String(local.sessionId.dropLast("/project/same.jsonl".count))
            }
        }
        for (i, host) in devices.enumerated() {
            let hits = await search(f, "device\(i)")
            #expect(hits.count == 2 && hits.allSatisfy { $0.origin == host }, "\(hits)")
        }
        // Recreate the legacy DB: three offsets and mixed docs behind the last writer's row.
        try m.index.queue.sync {
            let db = try #require(m.index.db)
            for key in ["claude:same", "pi:\(sharedRoot)/project/same.jsonl"] {
                for host in hosts {
                    let scoped = SessionRecord.scopedKey(key, host: host.id)
                    try db.prepare("UPDATE sources SET session_key = ? WHERE session_key = ?").bind(key, scoped).run()
                    try db.prepare("UPDATE doc_map SET session_key = ? WHERE session_key = ?").bind(key, scoped).run()
                    try db.prepare("DELETE FROM sessions WHERE key = ?").bind(scoped).run()
                }
                try db.prepare("UPDATE sessions SET host = ? WHERE key = ?").bind(hosts[1].id.uuidString, key).run()
                var paths: [String] = []
                try db.prepare("SELECT path FROM sources WHERE session_key = ?").bind(key).rows { paths.append($0.string(0)!) }
                #expect(paths.count == 3, "\(key): \(paths)")
            }
        }
        try m.index.open()
        devices.forEach { m.addFoundConversations(on: $0) }
        await waitUntil { m.workspace.closedSessions.count == 6 }
        await withCheckedContinuation { done in m.syncAgentNames { done.resume() } }
        let panel = SearchPanelController(manager: m)
        for (i, host) in devices.enumerated() {
            let hits = await search(f, "device\(i)")
            #expect(Set(hits.map(\.title)) == ["Pi \(i)", "Claude \(i)"])
            panel.hits = hits
            panel.applyFilter()
            #expect(panel.shownPlaces == [.closed, .closed])
            for hit in hits {
                let found = try #require(m.workspace.closedSessions.first { $0.searchKey == hit.key })
                #expect(found.agentName == hit.title && hit.origin == host)
                let context = try m.index.readQueue.sync { try m.index.handoverSync(for: hit, roots: roots) }
                #expect(context.recent.map(\.text) == ["device\(i) \(hit.agent.rawValue)"])
                m.open(hit: hit)
                let record = try #require(f.selected.flatMap { m.workspace.sessions[$0] })
                #expect(record.id == found.id && record.host == host && record.searchKey == hit.key)
            }
        }
        m.index.removeHost(hosts[0].id)
        #expect(await search(f, "device1").isEmpty)
        #expect(await search(f, "device0").count == 2)
        #expect(await search(f, "device2").count == 2)
    }

    @Test func aServersConversationsAreCopiedSearchableAndClosed() async throws {
        let h = try host()
        let f = await connect(h)
        var passes: [Int64] = []
        f.manager.mirrors.onPass = { _, bytes, _ in passes.append(bytes) }
        await waitUntil(timeout: 60) { found(f, on: h.remote.id).count == 2 }
        let records = found(f, on: h.remote.id)
        #expect(Set(records.map(\.agent)) == [.claude, .pi])
        let pi = try #require(records.first { $0.agent == .pi })
        #expect(pi.agentSessionId == h.pi.path && pi.cwd == "/srv/app" && !pi.agentRunning && pi.closedAt != nil)
        let hits = await search(f, "walrus")
        #expect(hits.count == 2 && hits.allSatisfy { $0.origin == h.remote.id })

        // What was added there since: only that part is copied.
        await waitUntil(timeout: 30) { !f.manager.mirrors.busy }
        let more = Self.piLine("resize the walrus pool", at: "2026-11-03T10:00:00.000Z")
        let handle = try FileHandle(forWritingTo: h.pi)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(more.utf8))
        try handle.close()
        passes = []
        f.manager.mirrors.sync(h.remote.id)
        await waitUntil(timeout: 10) { !passes.isEmpty }
        #expect(passes == [Int64(more.utf8.count)])
        #expect(await search(f, "pool").first?.key == pi.searchKey)
        // Nothing new: nothing copied, no record added twice.
        await waitUntil(timeout: 30) { !f.manager.mirrors.busy }
        passes = []
        f.manager.mirrors.sync(h.remote.id)
        await waitUntil(timeout: 10) { !passes.isEmpty }
        #expect(passes == [0] && found(f, on: h.remote.id).count == 2)

        // Reopened while the server is there: resumed there.
        f.manager.reopen(pi.id)
        let command = try #require(f.terminal(pi.id)?.launch.command)
        #expect(command.contains("pi --session") && f.manager.workspace.sessions[pi.id]?.host == h.remote.id, "\(command)")
        await stop(f, h)
    }

    /// Removed with both boxes ticked: the conversations go there and here. Kept ones go on here.
    @Test(.ownsGlobals) func aRemovedServersSessionsGoOnHere() async throws {
        let h = try host()
        let f = await connect(h)
        await waitUntil(timeout: 60) { found(f, on: h.remote.id).count == 2 }
        let claude = try #require(found(f, on: h.remote.id).first { $0.agent == .claude })

        // Removed, keeping what's here.
        let pane = ServersPane(manager: f.manager)
        pane.refresh()
        var accessory: NSView?
        Presenter.alert = { a, _, done in accessory = a.accessoryView; done(.alertFirstButtonReturn) }
        pane.removeClicked(try #require(pane.rows[h.remote.id]?.remove))
        let boxes = (accessory as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton } ?? []
        #expect(boxes.map(\.title) == ["Remove its sessions from this Mac (Closed, search, copies)",
                                       "Delete its Claude and PI conversations on box"])
        #expect(f.manager.workspace.settings.hosts.isEmpty && found(f, on: h.remote.id).count == 2)
        let hit = try #require(await search(f, "deploy").first)
        #expect(hit.origin == h.remote.id)

        // Reopening one: a session on this Mac, told what it was about.
        f.manager.reopen(claude.id)
        await waitUntil(timeout: 5) { f.manager.workspace.openSessionsInOrder.count == 1 }
        let here = try #require(f.manager.workspace.openSessionsInOrder.first)
        #expect(f.manager.workspace.sessions[here]?.host == nil && f.manager.workspace.sessions[here]?.agent == .claude)
        #expect(f.terminal(here)?.launch.command?.contains("deploy the walrus service") == true)
        #expect(f.manager.workspace.sessions[claude.id]?.closedAt != nil)
        // The same from search, for one that has no record here.
        f.manager.forget(claude.id)
        f.manager.open(hit: hit)
        await waitUntil(timeout: 5) { f.manager.workspace.openSessionsInOrder.count == 2 }
        await stop(f, h)
    }

    @Test(.ownsGlobals) func removingCanDeleteThemHereAndThere() async throws {
        let h = try host()
        let f = await connect(h)
        await waitUntil(timeout: 60) { found(f, on: h.remote.id).count == 2 }
        let mirror = f.manager.mirrors.dir(h.remote.id)
        #expect(FileManager.default.fileExists(atPath: HostMirror(dir: mirror).piRoot.appendingPathComponent("--srv-app--/p1.jsonl").path))

        let pane = ServersPane(manager: f.manager)
        pane.refresh()
        Presenter.alert = { a, _, done in
            for box in (a.accessoryView as? NSStackView)?.arrangedSubviews.compactMap({ $0 as? NSButton }) ?? [] { box.state = .on }
            done(.alertFirstButtonReturn)
        }
        pane.removeClicked(try #require(pane.rows[h.remote.id]?.remove))
        await waitUntil(timeout: 10) { f.manager.workspace.settings.hosts.isEmpty }
        #expect(!FileManager.default.fileExists(atPath: h.pi.path) && !FileManager.default.fileExists(atPath: h.claude.path))
        await waitUntil(timeout: 5) { !FileManager.default.fileExists(atPath: mirror.path) }
        #expect(!FileManager.default.fileExists(atPath: mirror.path))
        #expect(found(f, on: h.remote.id).isEmpty && f.manager.workspace.sessions.values.allSatisfy { $0.host == nil })
        #expect(await search(f, "walrus").isEmpty)
        // Only the agents' conversations went: the rest of the home stays.
        #expect(FileManager.default.fileExists(atPath: h.home.appendingPathComponent(".pi/agent/sessions").path))
        await stop(f, h)
    }

    /// Conversations on this Mac that Corral never opened join Closed; one forgotten stays away until used again.
    @Test func thisMacsOwnJoinClosed() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let project = f.env.roots.claudeProjects.appendingPathComponent("-repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let file = project.appendingPathComponent("aa11.jsonl")
        try Data(Self.claudeLine("index the otter photos").utf8).write(to: file)
        f.manager.foundQuiet = 0
        f.manager.start()
        await waitUntil(timeout: 10) { found(f, on: nil).count == 1 }
        let r = try #require(found(f, on: nil).first)
        #expect(r.agentSessionId == "aa11" && r.agent == .claude && r.cwd == "/srv/app")
        #expect(r.closedAt == ISO8601DateFormatter.withFraction.date(from: "2026-11-01T10:00:00.000Z"))

        f.manager.forget(r.id)
        f.manager.refreshIndex([.claude])
        try await Task.sleep(for: .milliseconds(300))
        #expect(found(f, on: nil).isEmpty)
        // Used again since: back.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(Self.claudeLine("and the seals", at: ISO8601DateFormatter.withFraction.string(from: Date())).utf8))
        try handle.close()
        f.manager.refreshIndex([.claude])
        await waitUntil(timeout: 10) { found(f, on: nil).count == 1 }
        #expect(found(f, on: nil).count == 1)
    }
}

extension ConversationCopyTests {
    /// One still active waits until quiet, then joins without another index run; one in the folder of
    /// a session of its agent that hasn't told its id stays out (it may be that session's).
    @Test func activeOnesWaitUnnamedOnesStayOut() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let now = ISO8601DateFormatter.withFraction.string(from: Date())
        let pi = f.env.roots.piSessions.appendingPathComponent("--work--")
        try FileManager.default.createDirectory(at: pi, withIntermediateDirectories: true)
        for (name, cwd) in [("a.jsonl", "/work"), ("b.jsonl", "/busy")] {
            try Data((Self.line(["type": "session", "id": name, "cwd": cwd, "timestamp": now]) + Self.piLine("hello there", at: now)).utf8)
                .write(to: pi.appendingPathComponent(name))
        }
        f.manager.foundQuiet = 0.5
        f.manager.start()
        f.manager.newSession(agent: .pi, cwd: "/busy")
        #expect(f.manager.workspace.sessions[try #require(f.selected)]?.agentSessionId == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(found(f, on: nil).isEmpty)
        await waitUntil(timeout: 10) { !found(f, on: nil).isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        #expect(found(f, on: nil).map(\.cwd) == ["/work"])
        // That session gone, the next look takes it: it wasn't marked seen.
        f.manager.close(try #require(f.selected))
        f.manager.addFoundConversations(on: nil)
        let busy = { found(f, on: nil).filter { $0.cwd == "/busy" && $0.agentSessionId != nil } }
        await waitUntil(timeout: 10) { !busy().isEmpty }
        #expect(busy().count == 1)
    }
}

/// A removed server keeps its name for what stays listed of it, and can be taken off this Mac from its group.
@MainActor
struct RemovedServerTests {
    @Test(.ownsGlobals) func keepsItsNameAndCanBeForgotten() throws {
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        defer { f.cleanup() }
        let host = RemoteHost(name: "Hetzner", target: "box")
        f.manager.setHosts([host])
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        f.manager.close(id)
        f.manager.setHosts([])
        #expect(f.manager.serverName(host.id) == "Hetzner (removed)")
        #expect(f.manager.serverName(UUID()) == HostManager.removedName)
        let s = SidebarViewController(manager: f.manager)
        _ = s.view
        #expect(s.deviceName(host.id) == "Hetzner (removed)")
        let menu = NSMenu()
        s.populate(menu, for: s.node(.closedDevice(host.id)))
        let remove = try #require(menu.items.first { $0.title == "Remove from This Mac…" })
        // Not for a saved one, nor this Mac.
        let other = NSMenu()
        s.populate(other, for: s.node(.closedDevice(nil)))
        #expect(other.items.isEmpty)

        var asked: [String] = []
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        Presenter.alert = { a, _, done in asked.append(a.messageText); done(answer) }
        s.forgetServerClicked(remove)
        #expect(asked == ["Remove Hetzner (removed)'s sessions from this Mac?"] && f.manager.workspace.sessions[id] != nil)
        answer = .alertFirstButtonReturn
        s.forgetServerClicked(remove)
        #expect(f.manager.workspace.sessions[id] == nil && f.manager.workspace.settings.formerHosts.isEmpty)
    }

    /// A conversation goes on in its own agent; one this Mac lacks asks which of the others, never picks one itself.
    @Test func continuesInItsOwnAgentOrAsks() async throws {
        let f = Fixture(start: true) { $0.agentInstalled = { agent, _ in agent != .pi } }
        defer { f.cleanup() }
        var hit = SearchHit(key: "pi:/srv/.pi/a.jsonl", agent: .pi, sessionId: "/srv/.pi/a.jsonl", cwd: "/srv", title: "Tune cache",
                            updated: nil, snippets: [])
        f.ui.chooseAnswer = nil
        f.manager.continueHere(hit)
        #expect(f.ui.choices == ["Continue in another agent?"])
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.manager.workspace.openSessionsInOrder.isEmpty)

        f.ui.chooseAnswer = 1
        f.manager.continueHere(hit)
        await waitUntil(timeout: 5) { !f.manager.workspace.openSessionsInOrder.isEmpty }
        let picked = try #require(f.manager.workspace.openSessionsInOrder.first)
        #expect(f.manager.workspace.sessions[picked]?.agent == .opencode)

        hit.agent = .claude
        f.manager.continueHere(hit)
        await waitUntil(timeout: 5) { f.manager.workspace.openSessionsInOrder.count == 2 }
        let own = try #require(f.selected)
        #expect(f.ui.choices.count == 2 && f.manager.workspace.sessions[own]?.agent == .claude)
    }

    /// The name goes once nothing of it is listed.
    @Test func itsNameGoesWithItsLastSession() throws {
        let f = Fixture(start: true) { $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server" }
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box")
        f.manager.setHosts([host])
        f.manager.newSession(agent: .claude, host: host.id)
        let id = try #require(f.selected)
        f.manager.close(id)
        f.manager.setHosts([])
        #expect(f.manager.workspace.settings.formerHosts == [host.id.uuidString: "box"])
        f.manager.forget(id)
        #expect(f.manager.workspace.settings.formerHosts.isEmpty)
    }
}

extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
