@testable import CorralCore
import Foundation
import Testing

/// Sources: which URLs count, their version, and the skills an archive holds (links left out).
struct SkillSourceFetchTests {
    func temp() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("ssf-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// `root`'s contents as a .tar.gz.
    static func tarball(_ root: URL, top: String? = nil) throws -> Data {
        let out = root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).tar.gz")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
        p.arguments = ["-czf", out.path, "-C", root.path, top ?? "."]
        try p.run()
        p.waitUntilExit()
        defer { try? FileManager.default.removeItem(at: out) }
        return try Data(contentsOf: out)
    }

    static func serve(_ pages: [String: Data]) -> SkillSourceFetch.Load {
        { request in
            let url = request.url?.absoluteString ?? ""
            let status = pages[url] == nil ? 404 : 200
            return (pages[url] ?? Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    static func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test func whatCounts() {
        #expect(SkillSourceFetch.parse("github.com/acme/skills") == .github(owner: "acme", repo: "skills", ref: nil, path: nil))
        #expect(SkillSourceFetch.parse("https://github.com/acme/skills.git") == .github(owner: "acme", repo: "skills", ref: nil, path: nil))
        #expect(SkillSourceFetch.parse("https://github.com/acme/skills/tree/main/skills/pdf")
            == .github(owner: "acme", repo: "skills", ref: "main", path: "skills/pdf"))
        #expect(SkillSourceFetch.parse("https://github.com/acme/skills/blob/main/pdf/SKILL.md")
            == .github(owner: "acme", repo: "skills", ref: "main", path: "pdf"))
        #expect(SkillSourceFetch.parse("https://example.com/s.zip") == .archive(URL(string: "https://example.com/s.zip")!))
        #expect(SkillSourceFetch.parse("https://example.com/x/SKILL.md") == .file(URL(string: "https://example.com/x/SKILL.md")!))
        for bad in ["http://github.com/a/b", "ftp://x/y.zip", "https://example.com/page", "https://github.com/acme", "nonsense",
                    "https://github.com/a/b/issues"] {
            #expect(SkillSourceFetch.parse(bad) == nil, "\(bad)")
        }
        #expect(SkillSourceFetch.title(.github(owner: "a", repo: "b", ref: "main", path: "c")) == "github.com/a/b/c")
    }

    @Test func aGitHubFolder() async throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("src/acme-skills-abc1234")
        try Self.write("---\nname: pdf\ndescription: Read PDFs\n---\n", repo.appendingPathComponent("skills/pdf/SKILL.md"))
        try Self.write("echo hi", repo.appendingPathComponent("skills/pdf/run.sh"))
        try Self.write("---\nname: notes\n---\n", repo.appendingPathComponent("skills/notes/SKILL.md"))
        try Self.write("---\nname: elsewhere\n---\n", repo.appendingPathComponent("other/elsewhere/SKILL.md"))
        // A link out of the archive is never followed.
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("skills/notes/secret"), withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        let sha = "abc1234def5678abc1234def5678abc1234def56"
        let load = Self.serve([
            "https://api.github.com/repos/acme/skills/commits/main": Data(sha.utf8),
            "https://codeload.github.com/acme/skills/tar.gz/\(sha)": try Self.tarball(dir.appendingPathComponent("src"), top: "acme-skills-abc1234"),
        ])
        let kind = SkillSourceFetch.Kind.github(owner: "acme", repo: "skills", ref: "main", path: "skills")
        #expect(try await SkillSourceFetch.latest(kind, load: load) == sha)
        let dest = dir.appendingPathComponent("cache/one")
        let r = try await SkillSourceFetch.fetch(kind, into: dest, load: load)
        #expect(r.version == sha && r.skills.map(\.name) == ["notes", "pdf"])
        #expect(r.skills.first { $0.name == "pdf" }?.scripts == true && r.skills.first { $0.name == "pdf" }?.description == "Read PDFs")
        #expect(try FileManager.default.contentsOfDirectory(atPath: dest.path).sorted() == ["notes", "pdf"])
        #expect(!FileManager.default.fileExists(atPath: dest.appendingPathComponent("notes/secret").path))
        #expect(SkillSourceFetch.skills(in: dest, depth: 1).map(\.name) == ["notes", "pdf"])
        #expect(SkillSourceFetch.skills(in: dest, depth: 1).first { $0.name == "notes" }?.scripts == false)
        // Granting tools or running hooks counts as scripts; only in the frontmatter.
        #expect(SkillFolders.grants("---\nname: a\nallowed-tools: Bash\n---\n"))
        #expect(SkillFolders.grants("---\nhooks:\n  PreToolUse: []\n---\n"))
        #expect(!SkillFolders.grants("---\nname: a\n---\nhooks: in the body\n"))
        #expect(!SkillFolders.grants("allowed-tools: Bash\n"))
        #expect(SkillFolders.grants("\u{FEFF}---\r\nname: a\r\n\"allowed-tools\": Bash\r\n---\r\n"))
        // Leaves nothing beside the cache.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dest.deletingLastPathComponent().path) == ["one"])

        let missing = Self.serve([:])
        await #expect(throws: SkillSourceFetch.Failure.self) { try await SkillSourceFetch.latest(kind, load: missing) }
        let empty = Self.serve(["https://api.github.com/repos/acme/skills/commits/main": Data(sha.utf8),
                                "https://codeload.github.com/acme/skills/tar.gz/\(sha)": try Self.tarball(dir.appendingPathComponent("src"), top: "acme-skills-abc1234")])
        await #expect(throws: SkillSourceFetch.Failure.self) {
            try await SkillSourceFetch.fetch(.github(owner: "acme", repo: "skills", ref: "main", path: "nothing"), into: dest, load: empty)
        }
        #expect(FileManager.default.fileExists(atPath: dest.appendingPathComponent("pdf/SKILL.md").path), "a failed fetch keeps the cache")
    }

    /// What an archive would unpack to is counted first; a folder reached through a link is refused.
    @Test func boundsAndLinks() async throws {
        let out = "-rw-r--r--  0 a  staff  1200 Jan  1  2026 x/SKILL.md\ndrwxr-xr-x  0 a  staff     0 Jan  1  2026 x/\n"
        #expect(SkillSourceFetch.listing(out) == (2, 1200))
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = dir.appendingPathComponent("src/r-1")
        try Self.write("---\nname: ok\n---\n", repo.appendingPathComponent("real/ok/SKILL.md"))
        let outside = dir.appendingPathComponent("outside/stolen")
        try Self.write("---\nname: stolen\n---\n", outside.appendingPathComponent("SKILL.md"))
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent("skills"), withDestinationURL: outside.deletingLastPathComponent())
        let sha = String(repeating: "c", count: 40)
        let load = Self.serve(["https://api.github.com/repos/a/r/commits/main": Data(sha.utf8),
                               "https://codeload.github.com/a/r/tar.gz/\(sha)": try Self.tarball(dir.appendingPathComponent("src"), top: "r-1")])
        await #expect(throws: SkillSourceFetch.Failure.self) {
            try await SkillSourceFetch.fetch(.github(owner: "a", repo: "r", ref: "main", path: "skills"), into: dir.appendingPathComponent("c"), load: load)
        }
        let r = try await SkillSourceFetch.fetch(.github(owner: "a", repo: "r", ref: "main", path: "real"), into: dir.appendingPathComponent("c"), load: load)
        #expect(r.skills.map(\.name) == ["ok"])
    }

    @Test func anArchiveAndOneFile() async throws {
        let dir = try temp()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Self.write("---\nname: sql\ndescription: SQL\n---\n", dir.appendingPathComponent("pack/sql/SKILL.md"))
        // Too many files for a skill: left out, the rest of the source still comes.
        try Self.write("---\nname: huge\n---\n", dir.appendingPathComponent("pack/huge/SKILL.md"))
        for i in 0..<SkillFolders.maxFiles { try Self.write("x", dir.appendingPathComponent("pack/huge/f/\(i)")) }
        let archive = try Self.tarball(dir.appendingPathComponent("pack"))
        let skill = Data("---\nname: single\ndescription: One\n---\n".utf8)
        let load = Self.serve(["https://example.com/pack.tar.gz": archive, "https://example.com/x/SKILL.md": skill])
        let a = try await SkillSourceFetch.fetch(.archive(URL(string: "https://example.com/pack.tar.gz")!), into: dir.appendingPathComponent("a"), load: load)
        #expect(a.skills.map(\.name) == ["sql"] && a.version == SkillSourceFetch.hash(archive))
        let f = try await SkillSourceFetch.fetch(.file(URL(string: "https://example.com/x/SKILL.md")!), into: dir.appendingPathComponent("f"), load: load)
        #expect(f.skills.map(\.name) == ["single"] && f.skills[0].description == "One")
        #expect(try await SkillSourceFetch.latest(.file(URL(string: "https://example.com/x/SKILL.md")!), load: load) == f.version)
        let garbage = Self.serve(["https://example.com/bad.zip": Data("not an archive".utf8)])
        await #expect(throws: SkillSourceFetch.Failure.self) {
            try await SkillSourceFetch.fetch(.archive(URL(string: "https://example.com/bad.zip")!), into: dir.appendingPathComponent("b"), load: garbage)
        }
    }
}
