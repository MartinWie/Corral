import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A host's conversation files as its server hands them out: only transcripts under the agents'
/// folders, in parts, and deleted only there.
@Suite(.serialized)
struct TranscriptFilesTests {
    let header = #"{"type":"session","id":"fixture","cwd":"/srv","timestamp":"2026-01-01T00:00:00Z"}"# + "\n"

    func home() throws -> (URL, TranscriptFiles) {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ctf-\(UInt32.random(in: 0...UInt32.max))")
        let files = TranscriptFiles.standard(["HOME": dir.path])
        for (root, rel, text) in [(files.claude, "-srv-app/a1.jsonl", "{\"a\":1}\n"), (files.pi, "--root--/s.jsonl", header),
                                  (files.claude, "-srv-app/notes.txt", "x"), (files.claude, "-srv-app/sub/deep.jsonl", "x")] {
            let url = URL(fileURLWithPath: root + "/" + rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return (dir, files)
    }

    /// A PI file whose header was seen is listed without opening it again: here it no longer could be.
    @Test func knownPiFilesArentOpenedAgain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = dir.appendingPathComponent("pi/--r--")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("2026_p.jsonl")
        try Data((#"{"type":"session","id":"p","cwd":"/r","timestamp":"2026-01-01T00:00:00Z"}"# + "\n").utf8).write(to: file)
        let files = TranscriptFiles(claude: dir.appendingPathComponent("claude").path, pi: dir.appendingPathComponent("pi").path)
        #expect(files.list().entries.count == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(files.list().entries.count == 1)
        // Its inode under another name is another file, as Linux reuses them.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("{}\n".utf8))
        try handle.close()
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent("2026_q.jsonl"))
        #expect(files.list().entries.isEmpty)
    }

    @Test func customPiRoots() throws {
        let (dir, defaults) = try home()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(defaults.pi == dir.path + "/.pi/agent/sessions" && !defaults.piFlat)
        var env = ["HOME": dir.path, "PI_CODING_AGENT_DIR": "~/profile"]
        #expect(TranscriptFiles.standard(env).pi == dir.path + "/profile/sessions")
        let profile = dir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data(#"{"sessionDir":"~/from-settings"}"#.utf8).write(to: profile.appendingPathComponent("settings.json"))
        #expect(TranscriptFiles.standard(env).pi == dir.path + "/from-settings")
        env["PI_CODING_AGENT_SESSION_DIR"] = dir.path
        let files = TranscriptFiles.standard(env)
        #expect(files.piFlat && files.pi == dir.path)
        try Data(header.utf8).write(to: dir.appendingPathComponent("a.jsonl"))
        let unrelated = ["{\"type\":\"session\"}\n", "{}\n" + header, String(repeating: " ", count: 65536) + header, String(header.dropLast())]
        for (i, text) in unrelated.enumerated() {
            let name = "log-\(i).jsonl", url = dir.appendingPathComponent(name)
            try Data(text.utf8).write(to: url)
            #expect(files.read(agent: "pi", rel: name, offset: 2, length: 1) == nil)
            #expect(files.remove([("pi", name)]) == 0)
            #expect(try Data(contentsOf: url) == Data(text.utf8))
        }
        try FileManager.default.createSymbolicLink(atPath: files.pi + "/link.jsonl", withDestinationPath: files.pi + "/a.jsonl")
        #expect(files.remove([("pi", "link.jsonl")]) == 0)
        #expect(files.list().entries.filter { $0.agent == "pi" }.map(\.path) == ["a.jsonl"])
        #expect(files.read(agent: "pi", rel: "a.jsonl", offset: 0, length: 2)?.data == Data(header.utf8.prefix(2)))
        // A forget request can arrive long after listing, after a different file took the name.
        let url = dir.appendingPathComponent("a.jsonl"), replacement = Data("{}\n".utf8)
        try replacement.write(to: url, options: .atomic)
        #expect(files.remove([("pi", "a.jsonl")]) == 0)
        #expect(try Data(contentsOf: url) == replacement)
        try Data(header.utf8).write(to: url)
        #expect(files.remove([("pi", "../a.jsonl"), ("pi", "a.jsonl")]) == 1)
    }

    @Test func pathsAreTwoPlainParts() {
        #expect(TranscriptFiles.isTranscript("dir/a.jsonl"))
        for bad in ["a.jsonl", "../a.jsonl", "dir/../a.jsonl", "/etc/a.jsonl", "dir/.a.jsonl", ".dir/a.jsonl", "dir//a.jsonl",
                    "dir/a.txt", "a/b/c.jsonl", "dir/a\0.jsonl", "", String(repeating: "x", count: 1100) + "/a.jsonl"] {
            #expect(!TranscriptFiles.isTranscript(bad), "\(bad)")
        }
    }

    @Test func listsReadsAndForgetsOnlyTranscripts() throws {
        let (dir, files) = try home()
        defer { try? FileManager.default.removeItem(at: dir) }
        let listed = files.list()
        #expect(Set(listed.entries.map { "\($0.agent):\($0.path)" }) == ["claude:-srv-app/a1.jsonl", "pi:--root--/s.jsonl"])
        #expect(!listed.truncated && listed.entries.allSatisfy { $0.size > 0 && $0.inode > 0 })
        #expect(TranscriptFiles.Entry(wire: listed.entries[0].wire) == listed.entries[0])

        let part = try #require(files.read(agent: "claude", rel: "-srv-app/a1.jsonl", offset: 2, length: 3))
        #expect(String(decoding: part.data, as: UTF8.self) == "a\":" && part.size == 8)
        #expect(files.read(agent: "claude", rel: "-srv-app/a1.jsonl", offset: 99, length: 3)?.data.isEmpty == true)
        #expect(files.read(agent: "claude", rel: "-srv-app/a1.jsonl", offset: -1, length: 3) == nil)
        #expect(files.read(agent: "shell", rel: "-srv-app/a1.jsonl", offset: 0, length: 3) == nil)

        // A link out of the agent's folder isn't followed.
        let secret = dir.appendingPathComponent("secret.jsonl")
        try Data("key".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(atPath: files.claude + "/-srv-app/link.jsonl", withDestinationPath: secret.path)
        #expect(files.read(agent: "claude", rel: "-srv-app/link.jsonl", offset: 0, length: 3) == nil)

        #expect(files.remove([("claude", "-srv-app/link.jsonl"), ("pi", "../secret.jsonl"), ("pi", "--root--/s.jsonl")]) == 1)
        #expect(FileManager.default.fileExists(atPath: secret.path))
        #expect(!FileManager.default.fileExists(atPath: files.pi + "/--root--/s.jsonl"))
    }

    @Test func theServerHandsThemOut() throws {
        let (dir, files) = try home()
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = NSTemporaryDirectory() + "ctf-\(UInt32.random(in: 0...UInt32.max)).sock"
        let s = SessionServer(path: path)
        s.transcripts = files
        try s.start()
        defer { s.stop() }
        let c = try TestClient(path: path)
        let list = try #require(c.waitReply(c.request(["t": "transcripts"])))
        #expect(list["claude"] as? String == files.claude && list["pi"] as? String == files.pi)
        #expect((list["files"] as? [[String: Any]])?.count == 2)

        let read = try #require(c.waitReply(c.request(["t": "read", "agent": "pi", "path": "--root--/s.jsonl", "offset": 0, "length": 1 << 30])))
        #expect(read["data"] as? String == Data(header.utf8).base64EncodedString() && read["size"] as? Int == header.utf8.count)
        let refused = try #require(c.waitReply(c.request(["t": "read", "agent": "pi", "path": "../../etc/passwd", "offset": 0])))
        #expect(refused["t"] as? String == "error")

        let forgot = try #require(c.waitReply(c.request(["t": "forget", "files": [["agent": "pi", "path": "--root--/s.jsonl"]]])))
        #expect(forgot["count"] as? Int == 1)
    }
}
