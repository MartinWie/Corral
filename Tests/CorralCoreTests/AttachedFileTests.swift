@testable import CorralCore
@testable import CorralWire
import Foundation
import Testing

struct AttachedFileTests {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("att \(UUID().uuidString.prefix(8))/attachments")
    var store: AttachmentStore { AttachmentStore(root: root) }

    /// A phone sends any number: it must not end the server.
    @Test func oddNumbersAreRefused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("odd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AttachmentStore(root: root), id = AttachedFile.newId()
        for offset in [Int64.max, .min, -1, 1] {
            let r = store.reply(["file": id, "name": "a.txt", "size": 4, "offset": offset, "data": Data("abcd".utf8).base64EncodedString()])
            #expect(r["path"] == nil && (r["have"] as? NSNumber)?.int64Value == 0, "\(offset) \(r)")
        }
        #expect(store.reply(["file": id, "name": "a.txt", "size": 4, "offset": 0, "data": Data("abcde".utf8).base64EncodedString()])["path"] == nil)
        #expect(store.reply(["file": id, "name": "a.txt", "size": 4, "offset": 0, "data": Data("abcd".utf8).base64EncodedString()])["path"] != nil)
    }

    @Test func messagesNameTheirFiles() throws {
        let a = try #require(AttachedFile(root: root, id: "0123456789ab", name: "IMG-1.jpg")), b = try #require(AttachedFile(root: root, id: "ba9876543210", name: "plan.pdf"))
        let text = AttachedFile.message([a.mention(agent: "claude"), b.mention(agent: "codex")], "what is this?\n\"a\"")
        #expect(text.hasPrefix("@\"/") && text.contains(" \"/"))
        #expect(AttachedFile.split(text).files == [a, b] && AttachedFile.split(text).text == "what is this?\n\"a\"")
        #expect(AttachedFile.plain(text) == "[IMG-1.jpg] [plan.pdf] what is this?\n\"a\"")
        #expect(AttachedFile.split(AttachedFile.message([a.mention(agent: nil)], "")).text.isEmpty)
        #expect(a.kind == .image && b.kind == .document && AttachedFile.kind("x.MOV") == .video)
        // Anything else is what the user wrote.
        for other in ["@\"/etc/passwd\" x", "\"/a/attachments/0123456789ab/../x\"", "\"/a/attachments/0123456789AB/x\" y", "\"attachments/0123456789ab/x\"",
                      "look: \(a.mention(agent: nil))", "\"/a/attachments/0123456789ab/a b\"", "\"open", "", "@Ada hi"] {
            #expect(AttachedFile.split(other).files.isEmpty && AttachedFile.split(other).text == other && AttachedFile.plain(other) == other, "\(other)")
        }
    }

    @Test func namesAreSafe() {
        let names = ["../../etc/passwd": "etc-passwd", "a b\"c`$(x).png": "a-b-c-x-.png", ".zshrc": "zshrc", "": "file", "...": "file", "Übung 1.pdf": "Übung-1.pdf", "@Ada\n.txt": "Ada-.txt"]
        for (raw, clean) in names { #expect(AttachedFile.clean(raw) == clean && AttachedFile.clean(clean) == clean, "\(raw): \(AttachedFile.clean(raw))") }
        let long = AttachedFile.clean(String(repeating: "ä", count: 400) + ".heic")
        #expect(long.hasSuffix(".heic") && long.utf8.count <= 120)
    }

    @Test func partsBecomeTheFile() throws {
        defer { try? FileManager.default.removeItem(at: root.deletingLastPathComponent()) }
        let id = AttachedFile.newId(), data = Data((0..<1000).map { UInt8($0 % 251) })
        func ask(_ offset: Int?, _ part: Data? = nil, size: Int = 1000, name: String = "a b.bin", file: String? = nil) -> [String: Any] {
            var m: [String: Any] = ["file": file ?? id, "name": name, "size": size]
            m["offset"] = offset
            m["data"] = part?.base64EncodedString()
            return store.reply(m)
        }
        func have(_ r: [String: Any]) -> Int64? { r["have"] as? Int64 }
        #expect(have(ask(nil)) == 0)
        #expect(have(ask(0, data[0..<400])) == 400)
        // Sent twice, or from too far on: it says where to go on.
        #expect(have(ask(0, data[0..<400])) == 400 && have(ask(500, data[500..<600])) == 400 && have(ask(nil)) == 400)
        let done = ask(400, data[400...])
        let path = try #require(done["path"] as? String)
        #expect(have(done) == 1000 && path.hasSuffix("/\(id)/a-b.bin") && FileManager.default.contents(atPath: path) == data)
        #expect(have(ask(nil)) == 1000 && ask(nil)["path"] as? String == path)
        #expect(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int == 0o600)
        // All there but not in its place (the server ended just then): it still gets done.
        let cut = AttachedFile.newId(), cutFolder = root.appendingPathComponent(cut)
        try FileManager.default.createDirectory(at: cutFolder, withIntermediateDirectories: true)
        try data.write(to: cutFolder.appendingPathComponent(".part"))
        #expect(have(ask(nil, file: cut)) == 999 && FileManager.default.contents(atPath: ask(999, data[999...], file: cut)["path"] as? String ?? "") == data)
        // Not over it, no link, nothing outside, not too much.
        #expect(ask(0, data[0..<5], size: 5)["t"] as? String == "error" && FileManager.default.contents(atPath: path) == data)
        for bad in [ask(nil, file: "../../../etc"), ask(nil, size: 0), ask(nil, size: 1 << 40), ask(0, data, size: 10, file: AttachedFile.newId())] { #expect(bad["t"] as? String == "error") }
        let linked = AttachedFile.newId(), folder = root.appendingPathComponent(linked), target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent(".part"), withDestinationURL: target)
        #expect(ask(0, data, file: linked)["t"] as? String == "error" && !FileManager.default.fileExists(atPath: target.path))
        // One nobody went on with goes, a whole one stays.
        let old = AttachedFile.newId()
        _ = ask(0, data[0..<5], file: old)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -8 * 86_400)], ofItemAtPath: root.path + "/\(old)/.part")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -80 * 86_400)], ofItemAtPath: path)
        _ = ask(0, data[0..<5], file: AttachedFile.newId())
        #expect(!FileManager.default.fileExists(atPath: root.path + "/\(old)") && FileManager.default.fileExists(atPath: path))
    }
}
