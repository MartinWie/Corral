import CorralWire
import Foundation
import Testing
@testable import CorralCore

struct BotFilesTests {
    @Test func filesAreLinesOfTheirOwn() {
        let r = BotFiles.split("Done.\n\n![the chart](/tmp/a chart.png)\nMEDIA:/opt/data/clip.mp4\n![](<out/plan.pdf>)\n![](/tmp/a chart.png)\nSee above.")
        #expect(r.paths == ["/tmp/a chart.png", "/opt/data/clip.mp4", "out/plan.pdf"] && r.text == "Done.\n\nSee above.")
        #expect(BotFiles.split("MEDIA: `/a/b.png`").paths == ["/a/b.png"] && BotFiles.split("![x](file:///a/b%20c.png)").paths == ["/a/b c.png"])
        for text in ["see ![x](/a/b.png) here", "[plan](/a/plan.pdf)", "![x](https://example.com/a.png)", "```\n![x](/a/b.png)\n```", "MEDIA:https://example.com/a.png",
                     "![x](/a/\u{202e}b.png)", "![x](/a/)", "![x]()", "MEDIA:", "![x](data:image/png;base64,AA)"] {
            #expect(BotFiles.split(text) == ([], text), "\(text)")
        }
        let many = (0..<12).map { "![](/a/\($0).png)" }.joined(separator: "\n")
        #expect(BotFiles.split(many).paths.count == 10 && BotFiles.split(many).text == "![](/a/10.png)\n![](/a/11.png)")
        #expect(BotFiles.plain("Here:\n![](/a/b c.png)") == "[b-c.png] Here:" && BotFiles.plain("no file") == "no file")
    }

    /// What it may read is what the path leads to, not what it says.
    @Test func oneThatAsksStaysInItsFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bot-files-\(UUID().uuidString)"), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let own = root.appendingPathComponent("own"), other = root.appendingPathComponent("own-other")
        for d in [own, other] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("hi".utf8).write(to: own.appendingPathComponent("a.txt"))
        try Data("secret".utf8).write(to: other.appendingPathComponent("key"))
        try fm.createSymbolicLink(at: own.appendingPathComponent("link"), withDestinationURL: other.appendingPathComponent("key"))
        mkfifo(own.appendingPathComponent("pipe").path, 0o600)
        func resolve(_ path: String, _ reach: BotFiles.Reach) -> String? {
            (try? BotFiles.resolve(path, folder: own.path, home: root.path, reach: reach)).map { ($0 as NSString).lastPathComponent }
        }
        let only = BotFiles.Reach.folders([own.path])
        #expect(resolve("a.txt", only) == "a.txt" && resolve("~/own/a.txt", only) == "a.txt")
        for path in ["link", other.path + "/key", "../own-other/key", "~/own-other/key"] { #expect(resolve(path, only) == nil && resolve(path, .anywhere) == "key", "\(path)") }
        #expect(resolve("a.txt", .folders([])) == nil && resolve("a.txt", .folders(["/"])) == nil)
        #expect(resolve("pipe", .anywhere) == nil && resolve("none", .anywhere) == nil && resolve(own.path, .anywhere) == nil)
        let r = BotFiles.reply(["path": "link", "folder": own.path, "within": [own.path], "offset": 0], home: root.path)
        #expect(r["t"] as? String == "error" && r["data"] == nil && (r["error"] as? String)?.contains("asks first") == true)
        #expect(BotFiles.reply(["path": "a.txt", "folder": own.path, "offset": 0], home: root.path)["data"] as? String == Data("hi".utf8).base64EncodedString())
    }

    @Test func aCopyIsKept() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bot-files-\(UUID().uuidString)"), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let from = root.appendingPathComponent("a.txt"), store = AttachmentStore(root: root.appendingPathComponent("attachments"))
        try Data("one".utf8).write(to: from)
        let file = try #require(AttachedFile(root: store.root, id: AttachedFile.newId(), name: "a.txt"))
        try store.adopt(from.path, as: file)
        try Data("two".utf8).write(to: from)
        try store.adopt(from.path, as: file)
        #expect(fm.contents(atPath: file.path) == Data("one".utf8) && store.find(file) == file)
        try Data().write(to: from)
        #expect(throws: BotFiles.Refusal.self) { try store.adopt(from.path, as: AttachedFile(root: store.root, id: AttachedFile.newId(), name: "a.txt")!) }
    }

    /// The script a container runs, with a `docker` that only runs it.
    @Test func containersHandFilesOver() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bot-files-\(UUID().uuidString)"), fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true)
        let docker = root.appendingPathComponent("docker"), data = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
        try Data("#!/bin/sh\n[ \"$1 $2 $3 $4\" = 'exec -u 1000 box' ] || exit 9\nshift 4\nexec \"$@\"\n".utf8).write(to: docker)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: docker.path)
        try data.write(to: root.appendingPathComponent("work/it's a.png"))
        try Data().write(to: root.appendingPathComponent("work/empty"))
        let c = BotConnection(kind: .hermes, container: "box", user: "1000", program: "/h", folder: root.path + "/work")
        func read(_ path: String) async -> (status: Int32, data: Data?) {
            await BotConnection.output(["/bin/sh", "-c", c.reading(path)!], environment: ["PATH": root.path + ":/usr/bin:/bin", "HOME": root.path], askpass: nil, timeout: 10)
        }
        for path in ["it's a.png", root.path + "/work/it's a.png", "~/work/it's a.png"] { #expect(await read(path).data == data, "\(path)") }
        for (path, status) in [("none", 3), ("$(id)", 3), ("empty", 5), (root.path, 3)] as [(String, Int32)] { #expect(await read(path).status == status, "\(path)") }
        #expect(BotConnection(kind: .hermes, program: "/h", folder: "/w").reading("/a") == nil)
    }
}
