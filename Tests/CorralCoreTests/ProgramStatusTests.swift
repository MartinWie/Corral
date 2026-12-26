@testable import CorralCore
import Foundation
import Testing

/// OSC 7501 reports: parsing by the protocol's rules, records, and what a session shows.
struct ProgramStatusTests {
    func parse(_ s: String) -> ProgramStatus.Parsed? { ProgramStatus.parse(Data(s.utf8)) }
    func b64(_ s: String) -> String { Data(s.utf8).base64EncodedString() }

    @Test func parsesReportsAndQueries() {
        #expect(parse("?") == .query)
        #expect(parse("state=working") == .report(.init(state: "working")))
        // Padding optional, whitespace trimmed, bad pairs skipped, unknown keys ignored, last value wins.
        let msg = b64("Run tests").replacingOccurrences(of: "=", with: "")
        #expect(parse(" state = idle :bad:x=1:junk=a;b:state=blocked:kind=auth:msg=\(msg):id=build/test") ==
            .report(.init(state: "blocked", id: ["build", "test"], kind: "auth", msg: "Run tests")))
        // kind only with blocked; an unknown kind is absent.
        #expect(parse("state=working:kind=auth") == .report(.init(state: "working")))
        #expect(parse("state=blocked:kind=other") == .report(.init(state: "blocked")))
        // Ignored whole: no or unknown state, bad id, control characters, bad base64, limits.
        for bad in ["kind=auth", "state=sleeping", "state=done:id=a//b", "state=done:id=" + String(repeating: "a", count: 33),
                    "state=done:msg=\(b64("two\nlines"))", "state=done:msg=A", "state=done:title=\(b64(String(repeating: "t", count: 200)))",
                    "state=done:" + String(repeating: "k", count: 17) + "=1", "state=done:msg=\(b64("\u{85}"))"] {
            #expect(parse(bad) == nil, "\(bad)")
        }
        // Bidi overrides and zero-width characters don't reach the UI.
        #expect(parse("state=done:msg=\(b64("ok\u{202E}gnp.exe\u{200B}"))") == .report(.init(state: "done", msg: "okgnp.exe")))
    }

    @Test func recordsPickTheMostUrgent() {
        var r = ProgramStatus.Records()
        #expect(r.current == nil)
        r.apply(.init(state: "working"))
        r.apply(.init(state: "done", id: ["lint"]))
        #expect(r.current?.state == "working")
        r.apply(.init(state: "blocked", id: ["build", "test"], kind: "question"))
        #expect(r.current?.id == ["build", "test"])
        // Clear takes the record and all beneath it.
        r.apply(.init(state: "clear", id: ["build"]))
        #expect(r.current?.state == "working" && r.count == 2)
        r.promptShown()
        #expect(r.current?.state == "done")
        r.apply(.init(state: "clear"))
        #expect(r.isEmpty)
        for i in 0..<(ProgramStatus.Records.cap + 5) { r.apply(.init(state: "idle", id: ["r\(i)"])) }
        #expect(r.count == ProgramStatus.Records.cap)
    }

    @Test func statusFollowsTheProgram() throws {
        let id = UUID()
        func event(_ r: ProgramStatus.Report?) throws -> HookEvent {
            let line = try #require(ProgramStatus.hookLine(session: id, r))
            return try #require(HookWire.decode(line: line)).event
        }
        var s = LiveStatus()
        StatusReducer.reduce(&s, .hook(try event(.init(state: "working", msg: "Compiling"))), focused: true)
        #expect(s.activity == .working && s.detail == "Compiling" && !s.hooksSeen)
        StatusReducer.reduce(&s, .hook(try event(.init(state: "blocked", kind: "permission"))), focused: false)
        #expect(s.activity == .needsInput && s.need == .permission && s.detail == "Asks permission" && s.prompt?.id == nil && s.unread)
        StatusReducer.reduce(&s, .hook(try event(.init(state: "error", msg: "Failed"))), focused: true)
        #expect(s.activity == .error && s.detail == "Failed")
        StatusReducer.reduce(&s, .hook(try event(nil)), focused: true)
        #expect(s.activity == .idle && s.agent == .shell)
        StatusReducer.reduce(&s, .hook(try event(.init(state: "done"))), focused: false)
        #expect(s.activity == .done && s.unread)
        // A session running an agent goes by the agent.
        var agent = LiveStatus()
        agent.agent = .claude
        StatusReducer.reduce(&agent, .hook(try event(.init(state: "blocked"))), focused: true)
        #expect(agent.activity == .idle)
    }
}
