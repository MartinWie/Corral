import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// Skills per agent on one machine: listed, turned off into Corral's folder and back, written whole,
/// removed; nothing outside a skill's folder. And the same over a server's `skills` requests.
@Suite(.serialized)
struct SkillFoldersTests {
    func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("sk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func skill(_ name: String, _ description: String) -> [SkillFolders.File] {
        [SkillFolders.File(path: "SKILL.md", data: Data("---\nname: \(name)\ndescription: \"\(description)\"\n---\nBody\n".utf8))]
    }

    @Test func onOffAndWhole() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home").path
        let s = SkillFolders(home: home, off: dir.appendingPathComponent("off").path)
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.claude", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: home + "/.pi/agent", withIntermediateDirectories: true)
        #expect(SkillFolders.agents.filter(s.present) == ["claude", "pi"])
        #expect(s.list().isEmpty)

        try s.put(agent: "claude", name: "pdf", files: skill("pdf", "Read PDFs") + [
            SkillFolders.File(path: "scripts/run.sh", data: Data("echo".utf8), executable: true)], enabled: true)
        try s.put(agent: "pi", name: "notes", files: skill("notes", "Notes") + [SkillFolders.File(path: SkillFolders.markerFile, data: Data("{}".utf8))], enabled: false)
        var listed = s.list()
        #expect(listed.map(\.name) == ["pdf", "notes"])
        #expect(listed[0] == SkillFolders.Skill(agent: "claude", name: "pdf", description: "Read PDFs", enabled: true, scripts: true))
        #expect(listed[1].enabled == false && listed[1].agent == "pi" && !listed[1].scripts)
        #expect(fm.isExecutableFile(atPath: home + "/.claude/skills/pdf/scripts/run.sh"))

        // Off: out of the agent's folder, kept in Corral's; on: back.
        try s.set(agent: "claude", name: "pdf", enabled: false)
        #expect(!fm.fileExists(atPath: home + "/.claude/skills/pdf") && fm.fileExists(atPath: s.off + "/claude/pdf/SKILL.md"))
        try s.set(agent: "claude", name: "pdf", enabled: false)
        try s.set(agent: "claude", name: "pdf", enabled: true)
        #expect(fm.fileExists(atPath: home + "/.claude/skills/pdf/SKILL.md"))
        #expect(throws: SkillFolders.Failure.self) { try s.set(agent: "claude", name: "nope", enabled: true) }

        // Written whole: an off copy goes, the new one is on.
        try s.put(agent: "pi", name: "notes", files: skill("notes", "Newer") + [SkillFolders.File(path: SkillFolders.markerFile, data: Data("{}".utf8))], enabled: true)
        listed = s.list()
        #expect(listed.first { $0.name == "notes" }?.description == "Newer" && listed.first { $0.name == "notes" }?.enabled == true)
        #expect(!fm.fileExists(atPath: s.off + "/pi/notes"))
        #expect(try s.files(agent: "claude", name: "pdf").map(\.path) == ["SKILL.md", "scripts/run.sh"])

        // Nothing outside its folder, no names that aren't one, no skill without SKILL.md, nothing too big.
        for bad in ["../x", "a/../../x", "/etc/x", ""] {
            #expect(throws: SkillFolders.Failure.self) {
                try s.put(agent: "claude", name: "evil", files: skill("evil", "") + [SkillFolders.File(path: bad, data: Data())], enabled: true)
            }
        }
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "claude", name: "../evil", files: skill("e", ""), enabled: true) }
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "claude", name: "x", files: [], enabled: true) }
        #expect(throws: SkillFolders.Failure.self) {
            try s.put(agent: "claude", name: "big", files: skill("big", "") + [SkillFolders.File(path: "b", data: Data(count: SkillFolders.maxBytes))], enabled: true)
        }
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "cursor", name: "x", files: skill("x", ""), enabled: true) }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("x").path) && !fm.fileExists(atPath: "/etc/x"))
        #expect(try fm.contentsOfDirectory(atPath: home + "/.claude/skills") == ["pdf"])

        // A linked skill: removing takes the link, not what it points to.
        let theirs = dir.appendingPathComponent("theirs")
        try fm.createDirectory(at: theirs, withIntermediateDirectories: true)
        try Data("---\nname: linked\n---\n".utf8).write(to: theirs.appendingPathComponent("SKILL.md"))
        try fm.createSymbolicLink(atPath: home + "/.claude/skills/linked", withDestinationPath: theirs.path)
        #expect(s.list().contains { $0.name == "linked" && $0.enabled })
        try s.set(agent: "claude", name: "linked", enabled: false)
        try s.set(agent: "claude", name: "linked", enabled: true)
        try s.remove(agent: "claude", name: "linked")
        #expect(fm.fileExists(atPath: theirs.appendingPathComponent("SKILL.md").path) && !s.list().contains { $0.name == "linked" })
        try s.remove(agent: "claude", name: "pdf")
        #expect(s.list().map(\.name) == ["notes"])
    }

    /// The user's own skill of a name is never replaced; Corral's copies are, whole; leftovers go.
    @Test func neverOverTheUsersOwn() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home").path
        let s = SkillFolders(home: home, off: dir.appendingPathComponent("off").path)
        let fm = FileManager.default
        try fm.createDirectory(atPath: home + "/.claude/skills/pdf", withIntermediateDirectories: true)
        try Data("---\nname: pdf\n---\nmine\n".utf8).write(to: URL(fileURLWithPath: home + "/.claude/skills/pdf/SKILL.md"))
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "claude", name: "pdf", files: skill("pdf", "theirs"), enabled: true) }
        try s.set(agent: "claude", name: "pdf", enabled: false)
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "claude", name: "pdf", files: skill("pdf", "theirs"), enabled: true) }
        #expect(try String(contentsOfFile: s.off + "/claude/pdf/SKILL.md", encoding: .utf8).contains("mine"))

        let marked = skill("tool", "v1") + [SkillFolders.File(path: SkillFolders.markerFile, data: Data("{}".utf8))]
        try s.put(agent: "claude", name: "tool", files: marked, enabled: true)
        try s.put(agent: "claude", name: "tool", files: skill("tool", "v2") + [marked[1]], enabled: false)
        #expect(s.list().first { $0.name == "tool" }.map { $0.description == "v2" && !$0.enabled } == true)
        // Agents that never ran here get nothing.
        #expect(throws: SkillFolders.Failure.self) { try s.put(agent: "pi", name: "tool", files: marked, enabled: true) }
        #expect(!fm.fileExists(atPath: home + "/.pi"))

        // A relative link turned off still leads to its skill.
        let theirs = dir.appendingPathComponent("home/dev/linked")
        try fm.createDirectory(at: theirs, withIntermediateDirectories: true)
        try Data("---\nname: linked\n---\n".utf8).write(to: theirs.appendingPathComponent("SKILL.md"))
        try fm.createSymbolicLink(atPath: home + "/.claude/skills/linked", withDestinationPath: "../../dev/linked")
        try s.set(agent: "claude", name: "linked", enabled: false)
        #expect(s.list().contains { $0.name == "linked" && !$0.enabled })

        try fm.createDirectory(atPath: home + "/.claude/skills/.corral-old-x", withIntermediateDirectories: true)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: home + "/.claude/skills/.corral-old-x")
        s.sweep()
        #expect(!fm.fileExists(atPath: home + "/.claude/skills/.corral-old-x"))
    }

    @Test func frontmatterAndNames() {
        #expect(SkillFolders.frontmatter("---\nname: a\ndescription: 'Quoted: yes'\nother: x\n---\nname: b") == ["name": "a", "description": "Quoted: yes"])
        #expect(SkillFolders.frontmatter("no front\nname: a").isEmpty)
        #expect(SkillFolders.frontmatter("---\ndescription: >\n  folded\n---").isEmpty)
        #expect(SkillFolders.isName("pdf") && !SkillFolders.isName(".hidden") && !SkillFolders.isName("a/b") && !SkillFolders.isName(""))
        #expect(SkillFolders.isInside("a/b.md") && !SkillFolders.isInside("a//b") && !SkillFolders.isInside("./a"))
        let s = SkillFolders.Skill(agent: "pi", name: "x", description: "d", enabled: false, source: "s", version: "v", corral: true, scripts: true)
        #expect(SkillFolders.Skill(wire: s.wire) == s && SkillFolders.Skill(wire: [:]) == nil)
        let f = SkillFolders.File(path: "a", data: Data([0, 1]), executable: true)
        #expect(SkillFolders.File(wire: f.wire) == f && SkillFolders.File(wire: ["path": "a", "data": "%%"]) == nil)
    }

    @Test func firstSkillRequestUsesLoginShellPiProfile() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let profile = dir.appendingPathComponent("custom-pi")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        // A stand-in login shell exports the profile only when probed, not in the server environment.
        let shell = dir.appendingPathComponent("sh")
        let script = """
        #!/bin/sh
        export PI_CODING_AGENT_DIR="$HOME/custom-pi"
        exec /bin/sh -c "$4"
        """
        try Data(script.utf8).write(to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let path = dir.appendingPathComponent("s.sock").path
        let server = SessionServer(path: path)
        server.environment = ["HOME": dir.path, "PATH": "/bin:/usr/bin"]
        server.skills = SkillFolders.standard(server.environment, support: dir)
        server.loginShell = shell.path
        server.learnShellPath(cache: dir.appendingPathComponent("shell.json"))
        try server.start()
        defer { server.stop() }
        let c = try TestClient(path: path)
        let files = skill("example", "Test")
        let put = c.request(["t": "skill-put", "agent": "pi", "name": "example", "files": files.map(\.wire), "enabled": true])
        #expect(c.waitReply(put)?["ok"] as? Bool == true)
        #expect(FileManager.default.fileExists(atPath: profile.appendingPathComponent("skills/example/SKILL.md").path))
        #expect(c.waitReply(c.request(["t": "skills"]))?["present"] as? [String] == ["pi"])
    }

    /// Over the wire, in a server whose skills live in a temp home; Corral's own also links `corral`.
    @Test func throughTheServer() throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let home = dir.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".config/opencode"), withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("s.sock").path
        let server = SessionServer(path: path)
        server.skills = SkillFolders(home: home.path, off: dir.appendingPathComponent("off").path)
        let binary = dir.appendingPathComponent("corral/bin/corral-server")
        try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("bin".utf8).write(to: binary)
        server.executable = binary
        try server.start()
        defer { server.stop() }
        let c = try TestClient(path: path)
        func ask(_ m: [String: Any]) -> [String: Any]? { c.waitReply(c.request(m)) }

        #expect(ask(["t": "skills"])?["present"] as? [String] == ["opencode"])
        let corral = [SkillFolders.File(path: "SKILL.md", data: Data(AgentSkill.markdown.utf8)).wire]
        #expect(ask(["t": "skill-put", "agent": "opencode", "name": "corral", "files": corral, "enabled": true])?["ok"] as? Bool == true)
        let link = try FileManager.default.destinationOfSymbolicLink(atPath: home.appendingPathComponent(".local/bin/corral").path)
        #expect(link == binary.path)
        let listed = (ask(["t": "skills"])?["skills"] as? [[String: Any]] ?? []).compactMap(SkillFolders.Skill.init(wire:))
        #expect(listed.map(\.name) == ["corral"] && listed[0].corral && listed[0].enabled)
        #expect(ask(["t": "skill-set", "agent": "opencode", "name": "corral", "enabled": false])?["ok"] as? Bool == true)
        #expect((ask(["t": "skills"])?["skills"] as? [[String: Any]])?.first?["enabled"] as? Bool == false)
        #expect(ask(["t": "skill-remove", "agent": "opencode", "name": "corral"])?["ok"] as? Bool == true)
        #expect((ask(["t": "skills"])?["skills"] as? [[String: Any]])?.isEmpty == true)
        #expect(ask(["t": "skill-put", "agent": "opencode", "name": "../x", "files": corral])?["t"] as? String == "error")
    }
}
