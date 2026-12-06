@testable import CorralCore
import Foundation
import Testing

/// OSC 7577: signed resume reports, checked by the protocol's rules.
struct ProgramResumeTests {
    static let token = "dummy-token-replace-me"
    static let now = Date(timeIntervalSince1970: 1_795_543_200)

    func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

    func signed(_ body: String, token: String = token) -> [UInt8] {
        Array((body + ":mac=" + SHA256Digest.hex(Array((body + ":" + token).utf8))).utf8)
    }

    func parse(_ bytes: [UInt8], last: Int? = nil) -> ProgramResume.Outcome {
        ProgramResume.parse(bytes, token: Self.token, now: Self.now, last: { _ in last })
    }

    @Test func sha256() {
        #expect(SHA256Digest.hex([]) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(SHA256Digest.hex(Array("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let long = Array(String(repeating: "a", count: 1000).utf8)
        #expect(SHA256Digest.hex(long) == "41edece42d63e8d9bf515a9ba6932e1c20cbc9f5a5d134645adb5db1b9737ea3")
    }

    @Test func theSpecsVector() {
        let body = Array("pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93".utf8)
        #expect(parse(body) == .clear(pid: 74877, time: 1_795_543_200))
    }

    @Test func acceptsIgnoresAndRejects() {
        let argv = [b64("nvim"), b64("-S"), b64("/tmp/s.vim"), ""].joined(separator: ",")
        let good = "pid=42:time=1795543200:argv=\(argv):cwd=\(b64("/tmp"))"
        #expect(parse(signed(good)) == .set(pid: 42, time: 1_795_543_200, .init(argv: ["nvim", "-S", "/tmp/s.vim", ""], cwd: "/tmp")))
        // Ignored: wrong token, cut, no mac, out of time, older than the last.
        #expect(parse(signed(good, token: "another-token-of-22chars")) == .ignored)
        #expect(parse(Array(signed(good).dropLast())) == .ignored)
        #expect(parse(Array(good.utf8)) == .ignored)
        #expect(parse(signed("pid=42:time=1795543300:argv=\(b64("nvim"))")) == .ignored)
        #expect(parse(signed("pid=42:argv=\(b64("nvim"))")) == .ignored)
        #expect(parse(signed(good), last: 1_795_543_201) == .ignored)
        // Rejected: relative program, both argv and clear, relative cwd, unknown need, repeated key, bad pair.
        for bad in ["pid=42:time=1795543200:argv=\(b64("./run.sh"))",
                    "pid=42:time=1795543200:argv=\(b64("-x"))",
                    "pid=42:time=1795543200:argv=\(b64("A=b"))",
                    "pid=42:time=1795543200:argv=\(b64("nvim")):clear=1",
                    "pid=42:time=1795543200:argv=\(b64("nvim")):cwd=\(b64("project"))",
                    "pid=42:time=1795543200:argv=\(b64("nvim")):need=env",
                    "pid=42:time=1795543200:argv=\(b64("nvim")):argv=\(b64("vim"))",
                    "pid=42:time=1795543200:argv=\(b64("nvim")):junk",
                    "pid=42:time=1795543200:argv=\(b64("two\nlines"))",
                    "pid=42:time=1795543200:argv=", "pid=42:time=1795543200"] {
            #expect(parse(signed(bad)) == .rejected(pid: 42), "\(bad)")
        }
        #expect(parse(signed("pid=0:time=1795543200:argv=\(b64("nvim"))")) == .rejected(pid: nil))
        #expect(ProgramResume.makeToken().count == 32 && ProgramResume.makeToken() != ProgramResume.makeToken())
    }

    @Test func runsAsData() throws {
        let c = ProgramResume.Command(argv: ["nvim", "it's here", "$(rm -rf ~)"], cwd: nil)
        #expect(ProgramResume.line(c) == #"/usr/bin/env -- nvim 'it'\''s here' '$(rm -rf ~)'"#)
        #expect(ProgramResume.Command(argv: ["/opt/bin/nvim"]).program == "nvim")
        let line = try #require(ProgramResume.hookLine(session: UUID(), c))
        let hook = try #require(HookWire.decode(line: line))
        #expect(hook.event.event == ProgramResume.event && hook.event.resume == c)
        let clearLine = try #require(ProgramResume.hookLine(session: UUID(), nil))
        let cleared = try #require(HookWire.decode(line: clearLine))
        #expect(cleared.event.resume == nil)
    }
}
