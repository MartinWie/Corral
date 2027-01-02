@testable import CorralCore
import Foundation
import Testing

@Suite struct SandboxRulesTests {
    /// What nobody thought of is refused, both ways.
    @Test func onlyWhatIsNamed() {
        for t in ["phone", "push-offer", "push-sent", "hello", "exited", "made-up-later", ""] { #expect(Sandbox.take(["t": t]) == nil) }
        #expect(Sandbox.take(["stop": "x"]) == nil)
        for t in ["hook", "control", "control-gone", "gone"] { #expect(Sandbox.take(["t": t, "x": 1])?.count == 2) }
        #expect(Sandbox.take(["t": "bots", "stop": UUID().uuidString])?.keys.sorted() == ["t"])
        for t in ["phones", "phones-seen", "phoneReply", "push", "push-taken", "meta", "machines-set", "startup", "bot-file", "made-up-later"] {
            #expect(!Sandbox.mayGet(["t": t]), "\(t)")
        }
        #expect(!Sandbox.mayGet(["t": "bots", "op": "chats"]) && !Sandbox.mayGet(["t": "bots"]) && !Sandbox.mayGet([:]))
        #expect(Sandbox.mayGet(["t": "bots", "op": "set"]) && Sandbox.mayGet(["t": "list"]) && Sandbox.mayGet(["t": "remote-io"]))
        #expect(Sandbox.commands == ["report"])
        #expect(["https://a.b", "HTTP://a.b", "mailto:a@b.c"].allSatisfy { Sandbox.opens(URL(string: $0)!) })
        #expect(!["file:///etc/hosts", "/etc/hosts", "vscode://file/x", "smb://a/b", "data:text/html,x"].contains { Sandbox.opens(URL(string: $0)!) })
    }

    @Test func anAllowanceRunsOutAndComesBack() {
        var a = Allowance(3, perSecond: 0.5)
        #expect([a.take(now: 10), a.take(now: 10), a.take(now: 10), a.take(now: 10)] == [true, true, true, false])
        #expect(!a.take(now: 11) && a.take(now: 12) && !a.take(now: 12))
        // Never more than at the start, and a clock that goes back gives nothing.
        #expect(a.take(3, now: 1000) && !a.take(now: 1000) && !a.take(now: 0))
        // One frame as large as the wire lets through is refused by itself.
        var messages = Sandbox.messages
        #expect(!messages.take(Sandbox.cost(ServerWire.maxFrame)) && messages.take(Sandbox.cost(300_000)))
    }

    @Test func itsNamesAndTextsAreCut() {
        let long = String(repeating: "é", count: 200_000)
        var e = HookEvent(agent: .claude, event: "Stop", sessionId: long, cwd: "/" + long, title: long)
        e.lastMessage = "done"
        (e.runningAgents, e.resume) = ([long], .init(argv: ["vim", long], cwd: "/"))
        let m = Sandbox.take(HookWire.Message(surface: UUID(), event: e))
        #expect([m.event.sessionId, m.event.cwd, m.event.title].allSatisfy { ($0?.utf8.count ?? .max) < 1010 } && m.event.lastMessage == "done")
        #expect(m.event.runningAgents?[0].utf8.count ?? .max < 1010 && m.event.resume == nil)
        let run = BotRun(bot: UUID(), room: UUID(), trigger: .init(id: UUID(), name: "t", quiet: false, data: long), prompt: long, phase: .answered(.init(text: long)))
        var left = 130_000.0
        let news = Sandbox.take(.init(runs: Array(repeating: run, count: 300), places: [], count: 1, seen: [.init(bot: run.bot, date: Date())])) { n in
            guard left >= n else { return false }
            left -= n
            return true
        }
        #expect(!news.runs.isEmpty && news.runs.count <= 100 && news.seen == nil)
        let bytes = news.runs.reduce(0) { n, r in if case .answered(let a) = r.phase { n + a.text.utf8.count + r.prompt.utf8.count + (r.trigger.data?.utf8.count ?? 0) } else { n } }
        #expect(bytes < 150_000, "\(bytes)")
    }

    /// Every text of a run counts, and so does each run, however short.
    @Test func nothingOfARunIsLeftOut() {
        let long = String(repeating: "x", count: 200_000)
        func run(_ name: String, _ phase: BotRun.Phase) -> BotRun { BotRun(bot: UUID(), room: UUID(), trigger: .init(id: UUID(), name: name, quiet: false), prompt: "", phase: phase) }
        func take(_ runs: [BotRun], _ places: [BotWire.Moved] = [], room: Double = 1_000_000) -> BotWire.News {
            var left = room
            return Sandbox.take(.init(runs: runs, places: places, count: 1)) { n in
                guard left >= n else { return false }
                left -= n
                return true
            }
        }
        let ask = BotPrompt(text: long, token: long, canAllow: true, answers: Array(repeating: long, count: 50))
        let news = take([run(long, .talking(began: true, ask: ask))], [.init(bot: UUID(), room: UUID(), session: nil, conversation: long, setup: long, alive: true, cwd: long)])
        #expect(news.runs[0].trigger.name.utf8.count < 1010)
        guard case .talking(_, let asked?) = news.runs[0].phase else { Issue.record("its question is gone"); return }
        #expect(asked.text.utf8.count < 64_010 && asked.token?.utf8.count ?? .max < 1010 && asked.answers?.count == 20 && asked.answers?[0].utf8.count ?? .max < 1010)
        #expect([news.places[0].conversation, news.places[0].setup, news.places[0].cwd].allSatisfy { ($0?.utf8.count ?? .max) < 1010 })
        #expect(take(Array(repeating: run("t", .waiting), count: 300)).runs.count == 100)
        #expect(take(Array(repeating: run("", .waiting), count: 100), room: 5_000).runs.count == 10)
    }

    /// The mark is stored, a mark this version can't read counts, and a removed sandbox stays one.
    @Test func theMarkIsStored() throws {
        func read(_ json: String) throws -> RemoteHost { try JSONDecoder().decode(RemoteHost.self, from: Data(json.utf8)) }
        let id = UUID(), base = #""id":"\#(id)","name":"a","target":"a""#
        #expect(try !read("{\(base)}").isSandbox && !read("{\(base),\"sandbox\":false}").isSandbox)
        #expect(try read("{\(base),\"sandbox\":true}").isSandbox && read("{\(base),\"sandbox\":{\"kind\":1}}").isSandbox && read("{\(base),\"sandbox\":null}").isSandbox)
        let plain = RemoteHost(id: id, name: "a", target: "a"), box = RemoteHost(id: id, name: "a", target: "a", sandbox: true)
        #expect(!String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("sandbox"))
        // Marked later: the connection starts over, with the rules.
        #expect(!plain.reaches(like: box))
        var s = AppSettings()
        s.hosts = [box, RemoteHost(name: "b", target: "b")]
        #expect(s.isSandbox(id) && !s.isSandbox(s.hosts[1].id) && !s.isSandbox(nil) && s.phoneHosts.map(\.name) == ["b"])
        #expect(s.mirrorLimit(id) == Sandbox.mirrorLimit && s.mirrorLimit(s.hosts[1].id) == nil)
        s.mirrorLimitGB = 5
        #expect(s.mirrorLimit(id) == Sandbox.mirrorLimit && s.mirrorLimit(s.hosts[1].id) == 5 << 30)
        s.hosts = []
        s.formerSandboxes = [id]
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s)).isSandbox(id))
    }
}
