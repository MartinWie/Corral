import AppKit
@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// Settings › Skills: switches per agent, Corral's own skill, sources (added, checked, updated, turned
/// off, removed) and copies to a server (a real corral-server with its own HOME).
@MainActor
@Suite(.serialized, .ownsGlobals)
struct SkillsPaneTests {
    static func tarball(_ root: URL, top: String) throws -> Data {
        let out = root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).tar.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-czf", out.path, "-C", root.path, top]
        try p.run()
        p.waitUntilExit()
        defer { try? FileManager.default.removeItem(at: out) }
        return try Data(contentsOf: out)
    }

    static func serve(_ pages: [String: Data]) -> SkillSourceFetch.Load {
        { request in
            let url = request.url?.absoluteString ?? ""
            return (pages[url] ?? Data(), HTTPURLResponse(url: request.url!, statusCode: pages[url] == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    func views<T: NSView>(_ type: T.Type, in root: NSView) -> [T] {
        root.subviews.flatMap { ($0 as? T).map { [$0] } ?? [] + views(type, in: $0) }
            + root.subviews.flatMap { $0 is T ? views(type, in: $0) : [] }
    }

    func control<T: NSControl>(_ type: T.Type, _ label: String, in pane: SkillsPane) -> T? {
        views(type, in: pane.page).first { $0.accessibilityLabel() == label }
    }

    /// A Mac with Claude's and PI's folders and a fake app for `corral` to link to.
    func setup() throws -> (Fixture, SkillsPane, URL) {
        let f = Fixture { $0.skillHome = $0.store.url.deletingLastPathComponent().appendingPathComponent("home") }
        let local = try #require(f.manager.skills.local)
        for agent in ["claude", "pi"] { try FileManager.default.createDirectory(atPath: try #require(local.config(agent)), withIntermediateDirectories: true) }
        let exe = f.dir.appendingPathComponent("Corral.app/Contents/MacOS/Corral")
        try FileManager.default.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: exe)
        f.manager.skills.executable = { exe.resolvingSymlinksInPath() }
        return (f, SkillsPane(manager: f.manager), exe)
    }

    func ready(_ pane: SkillsPane, _ d: SkillManager.Device = .mac) async {
        await waitUntil { pane.skills.listing(d) != nil }
        await settled()
    }

    /// Lets the pane's coalesced refresh run.
    func settled() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    @Test func corralsSkillPerAgent() async throws {
        let (f, pane, _) = try setup()
        defer { f.cleanup() }
        let local = try #require(f.manager.skills.local)
        pane.appeared()
        await ready(pane)
        #expect(pane.entries.map(\.name) == ["corral"] && pane.entries[0].origin == .corral && !pane.entries[0].installed)
        // OpenCode never ran here: no switch.
        #expect(control(NSSwitch.self, "corral for OpenCode", in: pane) == nil)
        let claude = try #require(control(NSSwitch.self, "corral for Claude Code", in: pane))
        claude.state = .on
        pane.switchFlipped(claude)
        await waitUntil { pane.entries.first?.byAgent["claude"]?.enabled == true }
        #expect(FileManager.default.fileExists(atPath: try #require(local.root("claude")) + "/corral/SKILL.md"))
        #expect(f.manager.workspace.settings.control)
        #expect(FileManager.default.fileExists(atPath: CommandLineLink.url(home: try #require(f.env.skillHome)).path))
        #expect(pane.caption(pane.entries[0]).hasPrefix("Corral · "))

        // Off moves it to Corral's folder; the menu offers what fits.
        let off = try #require(control(NSSwitch.self, "corral for Claude Code", in: pane))
        off.state = .off
        pane.switchFlipped(off)
        await waitUntil { pane.entries.first?.byAgent["claude"]?.enabled == false }
        #expect(FileManager.default.fileExists(atPath: local.off + "/claude/corral/SKILL.md"))
        #expect(pane.actions("corral") == [.showInFinder, .uninstall])
        Presenter.alert = { _, _, done in done(.alertFirstButtonReturn) }
        pane.uninstall("corral")
        await waitUntil { pane.entries.first?.installed == false }
        #expect(!FileManager.default.fileExists(atPath: local.off + "/claude/corral"))

        // Search and filters.
        pane.search.stringValue = "nothing like it"
        pane.refresh()
        #expect(pane.entries.isEmpty)
        pane.search.stringValue = ""
        pane.filter = .installed
        #expect(pane.entries.isEmpty)
        pane.filter = .all
    }

    /// Quick flips land as the last one, rows stay in name order, a click opens a row's details.
    @Test func flipsOrderAndDetails() async throws {
        let (f, pane, _) = try setup()
        defer { f.cleanup() }
        let local = try #require(f.manager.skills.local)
        for name in ["zeta", "alpha", "mid"] {
            try local.put(agent: "claude", name: name, files: [SkillFolders.File(path: "SKILL.md", data: Data("---\nname: \(name)\ndescription: About \(name)\n---\n".utf8))],
                          enabled: true)
        }
        pane.appeared()
        await ready(pane)
        #expect(pane.entries.map(\.name) == ["alpha", "corral", "mid", "zeta"])

        // Off, on, off, on: one change at a time; the switch shows the last wish meanwhile.
        let m = f.manager.skills
        for on in [false, true, false, true, false] { m.setEnabled(.mac, agent: "claude", name: "alpha", on) }
        #expect(m.wanted[SkillManager.Key(device: .mac, agent: "claude", name: "alpha")] == false)
        await settled()
        #expect(control(NSSwitch.self, "alpha for Claude Code", in: pane)?.state == .off)
        await waitUntil { m.wanted.isEmpty && pane.entries.first?.byAgent["claude"]?.enabled == false }
        #expect(pane.entries.map(\.name) == ["alpha", "corral", "mid", "zeta"], "turned off, still in its place")
        #expect(FileManager.default.fileExists(atPath: local.off + "/claude/alpha/SKILL.md"))
        // Installing, then off before it landed: it ends off.
        pane.switchFlipped(try #require(control(NSSwitch.self, "corral for PI", in: pane)).with(.on))
        m.setEnabled(.mac, agent: "pi", name: "corral", false)
        await waitUntil { m.wanted.isEmpty && pane.entries.first { $0.name == "corral" }?.byAgent["pi"] != nil }
        await settled()
        #expect(pane.entries.first { $0.name == "corral" }?.byAgent["pi"]?.enabled == false)

        // A put queued behind a flip still runs, and every caller hears back.
        var answered = 0
        m.install("corral", from: .corral, on: .mac, agents: ["claude"]) { _ in answered += 1 }
        m.setEnabled(.mac, agent: "claude", name: "corral", false) { _ in answered += 1 }
        m.install("corral", from: .corral, on: .mac, agents: ["claude"]) { _ in answered += 1 }
        await waitUntil { answered == 3 && m.wanted.isEmpty }
        #expect(pane.entries.first { $0.name == "corral" }?.byAgent["claude"]?.enabled == true)

        // Bigger than one copy to a server may be: said so, nothing sent.
        try local.put(agent: "claude", name: "fonts", files: [SkillFolders.File(path: "SKILL.md", data: Data("---\nname: fonts\n---\n".utf8)),
                                                             SkillFolders.File(path: "f.ttf", data: Data(count: SkillFolders.maxWireBytes + 1))], enabled: true)
        var tooBig: String?
        m.install("fonts", from: .local(agent: "claude"), on: .host(UUID()), agents: ["pi"]) { tooBig = $0 }
        #expect(tooBig?.contains("too large to copy to a server") == true)

        // Details: the whole description, files and actions; a second click closes.
        pane.toggle("mid")
        let texts = views(NSTextField.self, in: pane.page).map(\.stringValue)
        #expect(texts.contains("About mid") && texts.contains { $0.hasSuffix("/skills/mid") })
        #expect(control(NSButton.self, "Uninstall… mid", in: pane) != nil)
        pane.toggle("mid")
        #expect(control(NSButton.self, "Uninstall… mid", in: pane) == nil)
    }

    /// Opt-in (CORRAL_SNAPSHOTS=<dir>): the page offscreen, light and dark, one row open.
    @Test(.enabled(if: SnapshotTests.dir != nil)) func snapshot() async throws {
        let out = URL(fileURLWithPath: try #require(SnapshotTests.dir))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        for (name, appearance, bg, fg) in [("dark", NSAppearance.Name.darkAqua, UInt32(0x1E1E2E), UInt32(0xCDD6F4)),
                                           ("light", .aqua, 0xFDF6E3, 0x657B83)] {
            Theme.update(background: RGB(hex: bg).color, foreground: RGB(hex: fg).color, windowTheme: nil)
            let (f, _, _) = try setup()
            defer { f.cleanup() }
            f.manager.setHosts([RemoteHost(name: "Hetzner", target: "box")])
            let local = try #require(f.manager.skills.local)
            for (n, d, on) in [("release-checklist", "Steps before tagging a release", true), ("pdf", "Read, fill and create PDF files", false),
                               ("frontend-design", "Distinctive, production-grade web interfaces with a long description that goes on", true)] {
                try local.put(agent: "claude", name: n, files: [SkillFolders.File(path: "SKILL.md", data: Data("---\nname: \(n)\ndescription: \(d)\n---\n".utf8))], enabled: on)
            }
            var update = SkillSource(url: "https://github.com/acme/team-skills/tree/main/skills")
            update.version = "a"
            update.latest = "b"
            update.checked = Date()
            var off = SkillSource(url: "github.com/anthropics/skills")
            off.checked = Date().addingTimeInterval(-600)
            f.manager.setSkillSources([off, update])
            let pane = SkillsPane(manager: f.manager)
            pane.appeared()
            await ready(pane)
            pane.toggle("frontend-design")
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 900))
            box.appearance = NSAppearance(named: appearance)
            box.wantsLayer = true
            box.layer?.backgroundColor = Theme.tokens.card.cgColor
            pane.page.translatesAutoresizingMaskIntoConstraints = true
            pane.page.frame = box.bounds
            box.addSubview(pane.page)
            SnapshotTests.render(box, to: out.appendingPathComponent("skills-\(name).png"))
        }
    }

    @Test func sourcesAddCheckUpdate() async throws {
        let (f, pane, _) = try setup()
        defer { f.cleanup() }
        let m = f.manager.skills
        let local = try #require(m.local)
        let src = f.dir.appendingPathComponent("src/acme-skills-1")
        try Self.write("---\nname: pdf\ndescription: Read PDFs\n---\nv1\n", src.appendingPathComponent("pdf/SKILL.md"))
        try Self.write("---\nname: tool\n---\n", src.appendingPathComponent("tool/SKILL.md"))
        try Self.write("echo", src.appendingPathComponent("tool/run.sh"))
        var sha = String(repeating: "a", count: 40)
        var pages = ["https://api.github.com/repos/acme/skills/commits/HEAD": Data(sha.utf8),
                     "https://codeload.github.com/acme/skills/tar.gz/\(sha)": try Self.tarball(src.deletingLastPathComponent(), top: "acme-skills-1")]
        m.load = Self.serve(pages)
        pane.appeared()
        await ready(pane)

        // Added: the one with scripts left unticked.
        var offered: [String: NSControl.StateValue] = [:]
        Presenter.alert = { alert, _, done in
            for box in self.views(NSButton.self, in: alert.accessoryView ?? NSView()) { offered[box.title] = box.state }
            done(.alertFirstButtonReturn)
        }
        pane.addField.stringValue = "github.com/acme/skills"
        pane.addClicked()
        await waitUntil { pane.entries.first { $0.name == "pdf" }?.byAgent.count == 2 }
        #expect(offered == ["pdf": .on, "tool": .off])
        let s = try #require(m.sources.first)
        #expect(s.version == sha && m.library[s.id]?.map(\.name) == ["pdf", "tool"])
        let pdf = try #require(pane.entries.first { $0.name == "pdf" })
        #expect(pdf.origin == .source(s.id) && pdf.byAgent["claude"]?.version == sha)
        #expect(pane.caption(pdf).hasPrefix("github.com/acme/skills · Read PDFs"))
        #expect(pane.entries.first { $0.name == "tool" }.map { !$0.installed && $0.scripts } == true)
        pane.filter = .sources
        #expect(pane.entries.map(\.name) == ["tool"])
        pane.filter = .all
        #expect(pane.sourceCaption(s).hasPrefix("2 skills, 1 in use · Checked"))
        // The same again, and what isn't a source.
        m.addSource("https://github.com/acme/skills") { #expect((try? $0.get()) == nil) }
        var bad: String?
        m.addSource("https://example.com/page") { if case .failure(let e) = $0 { bad = e.message } }
        #expect(bad?.hasPrefix("Not a source Corral reads") == true)

        // A new commit there: shown, then updated where installed (here, both agents).
        try Self.write("---\nname: pdf\ndescription: Read PDFs better\n---\nv2\n", src.appendingPathComponent("pdf/SKILL.md"))
        sha = String(repeating: "b", count: 40)
        pages = ["https://api.github.com/repos/acme/skills/commits/HEAD": Data(sha.utf8),
                 "https://codeload.github.com/acme/skills/tar.gz/\(sha)": try Self.tarball(src.deletingLastPathComponent(), top: "acme-skills-1")]
        m.load = Self.serve(pages)
        m.checkSources()
        #expect(m.source(s.id)?.updateAvailable == false, "checked within the hour: not again")
        m.checkSources(force: true)
        await waitUntil { m.source(s.id)?.updateAvailable == true }
        #expect(pane.sourceCaption(try #require(m.source(s.id))).contains("Update available"))
        var updated = false
        m.updateSource(s.id) { _ in updated = true }
        await waitUntil { updated }
        await waitUntil { pane.entries.first { $0.name == "pdf" }?.byAgent["pi"]?.version == sha }
        #expect(try String(contentsOfFile: try #require(local.root("pi")) + "/pdf/SKILL.md", encoding: .utf8).contains("v2"))
        #expect(m.source(s.id)?.version == sha && m.source(s.id)?.latest == nil)

        // Off takes its skills out everywhere, on puts them back.
        m.setSourceEnabled(s.id, false)
        await waitUntil { pane.entries.first { $0.name == "pdf" }?.byAgent.values.allSatisfy { !$0.enabled } == true }
        #expect(pane.sourceCaption(try #require(m.source(s.id))).hasSuffix("Off"))
        m.setSourceEnabled(s.id, true)
        await waitUntil { pane.entries.first { $0.name == "pdf" }?.byAgent.values.allSatisfy(\.enabled) == true }

        // Removed: what's installed stays, as this Mac's own.
        Presenter.alert = { _, _, done in done(.alertFirstButtonReturn) }
        pane.removeSource(try #require(control(NSButton.self, "Remove github.com/acme/skills", in: pane)))
        #expect(m.sources.isEmpty && m.library.isEmpty && !FileManager.default.fileExists(atPath: m.cache(s.id).path))
        await settled()
        #expect(pane.entries.first { $0.name == "pdf" }?.origin == .local(agent: "claude"))
        #expect(pane.entries.first { $0.name == "tool" } == nil)
    }

    @Test func onAServer() async throws {
        let (f, pane, _) = try setup()
        defer { f.cleanup() }
        let m: SessionManager = f.manager
        let binary = try #require(HostRestartTests.server)
        let remote = f.dir.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("home/.claude"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: remote.appendingPathComponent("home/.pi/agent"), withIntermediateDirectories: true)
        let socket = NSTemporaryDirectory() + "csk-\(UInt32.random(in: 0...UInt32.max)).sock"
        // Its own HOME and support folder: this Mac's real skills are never listed or touched.
        let via = "exec env -i HOME=\(shellQuote(remote.appendingPathComponent("home").path)) "
            + "CORRAL_SUPPORT_DIR=\(shellQuote(remote.appendingPathComponent("support").path)) PATH=/usr/bin:/bin "
            + "\(shellQuote(binary.path)) stdio --socket \(shellQuote(socket))"
        let box = RemoteHost(name: "Box", target: "box", via: via)
        let down = RemoteHost(name: "down", target: "down.example", via: "exit 1")
        m.hosts.connects = true
        m.setHosts([box, down])
        defer { _ = ServerClient.request(["t": "quit"], path: socket) }
        await waitUntil(timeout: 30) { if case .connected = m.hosts.state(box.id) { return true } else { return false } }
        pane.appeared()
        await ready(pane, .host(box.id))
        #expect(pane.devicesTabs.items.map(\.title) == ["This Mac", "Box", "down"])
        #expect(pane.skills.listing(.host(box.id))?.present == ["claude", "pi"])
        if case .failed(let why)? = pane.skills.states[.host(down.id)] { #expect(why == "down isn't connected.") } else { Issue.record("down listed") }

        // Corral's skill on this Mac, then from its menu onto the server for both agents there.
        var done = false
        pane.skills.install("corral", from: .corral, on: .mac, agents: ["claude"]) { _ in done = true }
        await waitUntil { done }
        await waitUntil { pane.entries.first?.installed == true }
        #expect(pane.actions("corral").first == .installOnServers)
        Presenter.alert = { alert, _, answer in
            for b in self.views(NSButton.self, in: alert.accessoryView ?? NSView()) where b.isEnabled { b.state = .on }
            answer(.alertFirstButtonReturn)
        }
        pane.installOnServers("corral")
        let file = remote.appendingPathComponent("home/.pi/agent/skills/corral/SKILL.md")
        await waitUntil(timeout: 15) { FileManager.default.fileExists(atPath: file.path) }
        #expect(try String(contentsOf: file, encoding: .utf8) == AgentSkill.markdown)
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: remote.appendingPathComponent("home/.local/bin/corral").path)) == binary.path)
        await waitUntil { pane.skills.listing(.host(box.id))?.skills.count == 2 }
        pane.refresh()
        #expect(pane.serverNotes(try #require(pane.entries.first)) == ["Box: Claude Code, PI"])

        // On the server's own tab: switches change it there.
        pane.select(.host(box.id))
        await ready(pane, .host(box.id))
        let sw = try #require(control(NSSwitch.self, "corral for PI", in: pane))
        sw.state = .off
        pane.switchFlipped(sw)
        await waitUntil { pane.entries.first?.byAgent["pi"]?.enabled == false }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(FileManager.default.fileExists(atPath: remote.appendingPathComponent("support/skills-off/pi/corral/SKILL.md").path))
        #expect(pane.actions("corral") == [.installOnServers, .uninstall])
    }
}

private extension NSSwitch {
    func with(_ state: NSControl.StateValue) -> NSSwitch {
        self.state = state
        return self
    }
}
