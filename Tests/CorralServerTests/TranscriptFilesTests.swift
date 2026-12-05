import CorralCore
@testable import CorralServer
import Foundation
import Testing

/// A host's conversation files as its server hands them out: only transcripts under the agents'
/// folders, in parts, and deleted only there.
@Suite(.serialized)
struct TranscriptFilesTests {
    func home() throws -> (URL, TranscriptFiles) {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("ctf-\(UInt32.random(in: 0...UInt32.max))")
        let files = TranscriptFiles.standard(["HOME": dir.path])
        for (root, rel, text) in [(files.claude, "-srv-app/a1.jsonl", "{\"a\":1}\n"), (files.pi, "--root--/s.jsonl", "pi line\n"),
                                  (files.claude, "-srv-app/notes.txt", "x"), (files.claude, "-srv-app/sub/deep.jsonl", "x")] {
            let url = URL(fileURLWithPath: root + "/" + rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        return (dir, files)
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
        #expect(files.resolve(agent: "claude", rel: "-srv-app/link.jsonl") == nil)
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
        #expect(read["data"] as? String == Data("pi line\n".utf8).base64EncodedString() && read["size"] as? Int == 8)
        let refused = try #require(c.waitReply(c.request(["t": "read", "agent": "pi", "path": "../../etc/passwd", "offset": 0])))
        #expect(refused["t"] as? String == "error")

        let forgot = try #require(c.waitReply(c.request(["t": "forget", "files": [["agent": "pi", "path": "--root--/s.jsonl"]]])))
        #expect(forgot["count"] as? Int == 1)
    }
}
