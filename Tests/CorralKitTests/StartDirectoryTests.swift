import AppKit
@testable import CorralCore
import Testing
@testable import CorralKit

/// Where new shells and split panes start under Ghostty's `working-directory`,
/// `tab-inherit-working-directory` and `split-inherit-working-directory`.
@MainActor
struct StartDirectoryTests {
    func folder(_ f: Fixture, _ name: String) -> String {
        let url = f.dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    @Test func configuredDirectoryResolves() {
        func configured(_ value: String?, exists: Bool = true) -> String? {
            WorkingDirectoryConfig(directory: value).configured(home: "/h", exists: { _ in exists })
        }
        #expect(configured(nil) == "/h")
        #expect(configured("home") == "/h")
        #expect(configured("inherit") == nil)
        #expect(configured("/there") == "/there")
        #expect(configured("~/code") == "/h/code")
        #expect(configured("/gone", exists: false) == "/h")
        #expect(configured("relative") == "/h")
    }

    @Test func unsetOptionsChangeNothing() {
        let c = WorkingDirectoryConfig(directory: "/there")
        #expect(c.newShell(current: "/c", home: "/h", exists: { _ in true }) == nil)
        #expect(c.newSplit(home: "/h", exists: { _ in true }) == nil)
        let inherit = WorkingDirectoryConfig(directory: "/there", tabInherit: true, splitInherit: true)
        #expect(inherit.newShell(current: "/c", home: "/h", exists: { _ in true }) == "/c")
        #expect(inherit.newShell(current: nil, home: "/h", exists: { _ in true }) == nil)
        #expect(inherit.newSplit(home: "/h", exists: { _ in true }) == nil)
    }

    @Test func newShellKeepsTheUsualOrderWhenUnset() {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        let start = folder(f, "start"), work = folder(f, "work")
        f.factory.workingDirectory = WorkingDirectoryConfig(directory: folder(f, "configured"))

        m.newSession(agent: .claude, cwd: work)
        #expect(m.workspace.sessions[m.newShell()]?.cwd == work)

        // The Shell default directory comes before the selected session's.
        m.setAgentDefaults(AgentDefaults(directory: start), for: .shell)
        m.newSession(agent: .claude, cwd: work)
        #expect(m.workspace.sessions[m.newShell()]?.cwd == start)
    }

    @Test func tabInheritFalseStartsInTheWorkingDirectory() {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        let start = folder(f, "start"), work = folder(f, "work"), configured = folder(f, "configured")
        m.setAgentDefaults(AgentDefaults(directory: start), for: .shell)
        m.newSession(agent: .claude, cwd: work)

        f.factory.workingDirectory = WorkingDirectoryConfig(directory: configured, tabInherit: false)
        #expect(m.workspace.sessions[m.newShell()]?.cwd == configured)
        f.factory.workingDirectory.directory = "home"
        #expect(m.workspace.sessions[m.newShell()]?.cwd == NSHomeDirectory())
        f.factory.workingDirectory.directory = nil
        #expect(m.workspace.sessions[m.newShell()]?.cwd == NSHomeDirectory())
        f.factory.workingDirectory.directory = f.dir.appendingPathComponent("gone").path
        #expect(m.workspace.sessions[m.newShell()]?.cwd == NSHomeDirectory())
        f.factory.workingDirectory.directory = "inherit"
        #expect(m.workspace.sessions[m.newShell()]?.cwd == start, "inherit keeps the usual order")

        // An explicit directory still wins, and agents ignore the options.
        f.factory.workingDirectory.directory = configured
        #expect(m.workspace.sessions[m.newSession(agent: .shell, cwd: work)]?.cwd == work)
        #expect(m.workspace.sessions[m.newSession(agent: .claude)]?.cwd != configured)
    }

    @Test func tabInheritTruePutsTheSelectionFirst() {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        let start = folder(f, "start"), work = folder(f, "work")
        m.setAgentDefaults(AgentDefaults(directory: start), for: .shell)
        f.factory.workingDirectory = WorkingDirectoryConfig(tabInherit: true)

        // Nothing selected: the usual order, here the Shell default directory.
        #expect(m.workspace.sessions[m.newShell()]?.cwd == start)

        m.newSession(agent: .claude, cwd: work)
        #expect(m.workspace.sessions[m.newShell()]?.cwd == work)
    }

    @Test func newShellInAFolderUsesItsDirectory() {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        f.factory.workingDirectory = WorkingDirectoryConfig(directory: "home", tabInherit: false)
        let project = Folder(name: "Project", directory: folder(f, "project"))
        m.workspace.addFolder(project)
        let id = m.newSession(agent: .shell, folder: .some(project.id))
        #expect(m.workspace.sessions[id]?.cwd == project.directory)
    }

    @Test func splitInheritFalseStartsInTheWorkingDirectory() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!
        let work = folder(f, "work"), configured = folder(f, "configured")
        let id = m.newSession(agent: .claude, cwd: work)
        m.launchReady(id)
        func splitCwd() throws -> String {
            let before = Set(m.panes.keys)
            m.split(id, from: id, direction: .right)
            let pane = try #require(m.panes.values.first { !before.contains($0.id) })
            return try #require(pane.terminal as? FakeTerminal).launch.cwd
        }
        f.factory.workingDirectory = WorkingDirectoryConfig(directory: configured)
        #expect(try splitCwd() == work, "unset: the pane's directory")
        f.factory.workingDirectory.splitInherit = true
        #expect(try splitCwd() == work)
        f.factory.workingDirectory.splitInherit = false
        #expect(try splitCwd() == configured)
        f.factory.workingDirectory.directory = "home"
        #expect(try splitCwd() == NSHomeDirectory())
        f.factory.workingDirectory.directory = f.dir.appendingPathComponent("gone").path
        #expect(try splitCwd() == NSHomeDirectory())
    }
}

private extension SessionManager {
    /// ⌘T without a folder picked in the sidebar.
    @discardableResult func newShell() -> UUID { newSession(agent: .shell) }
}
