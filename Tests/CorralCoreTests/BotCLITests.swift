import Foundation
import Testing
@testable import CorralCore

struct BotCLITests {
    func call(_ args: String..., stdin: String = "from a pipe\n", files: [String: String] = [:]) throws -> CorralCLI.Invocation {
        guard case .request(let r) = try CorralCLI.parse(args, env: ["CORRAL_SESSION": "me"], cwd: "/work", stdin: { stdin }, readFile: { files[$0] }) else {
            throw CorralCLI.UsageError("not a request")
        }
        return r
    }

    func when(_ args: String...) throws -> BotTrigger.When? {
        guard case .request(let r) = try CorralCLI.parse(["bot", "trigger", "add", "Scout", "T", "Do it."] + args, env: [:], cwd: "/work") else { return nil }
        return BotWire.value(BotTrigger.When.self, r.request["when"])
    }

    func refused(_ args: String...) -> String? {
        do { _ = try CorralCLI.parse(args, env: [:], cwd: "/work", stdin: { "" }, readFile: { _ in nil }) } catch { return (error as? CorralCLI.UsageError)?.message }
        return nil
    }

    @Test func aBotIsDescribedByOptions() throws {
        let r = try call("bot", "create", "Release Scout", "--soul-file", "soul.md", "--agent", "pi", "--access", "ask", "--cwd", "app", "--host", "box", files: ["/work/soul.md": "You are it."])
        #expect(r.request["cmd"] as? String == "bot" && r.request["action"] as? String == "create" && r.request["name"] as? String == "Release Scout")
        #expect(r.request["soul"] as? String == "You are it." && r.request["cwd"] as? String == "/work/app" && r.request["host"] as? String == "box" && r.request["caller"] as? String == "me")
        // The user may be asked first.
        #expect(r.timeout == CorralCLI.asked)
        #expect(try call("bot", "list").timeout == 10)
        let e = try call("bot", "edit", "Scout", "--name", "Max", "--cwd", "none", "--memory-file", "-").request
        #expect(e["newName"] as? String == "Max" && e["cwd"] as? String == "none" && e["memory"] as? String == "from a pipe\n" && e["name"] as? String == "Scout")
        #expect(try call("bot", "edit", "Scout", "--cwd", "~/app").request["cwd"] as? String == "~/app")
        #expect(refused("bot", "edit", "Scout")?.contains("Nothing to change") == true && refused("bot", "create") != nil && refused("bot") != nil && refused("bot", "fly") != nil)
        #expect(refused("bot", "create", "A", "--soul", "x", "--soul-file", "y")?.contains("not both") == true)
        #expect(refused("bot", "create", "A", "--soul-file", "gone")?.contains("Can't read") == true)
        #expect(refused("bot", "create", "Release", "Scout")?.contains("quotes") == true && refused("bot", "delete", "A", "--every", "2h")?.contains("Unknown option") == true)
    }

    @Test func itIsToldAndRead() throws {
        let s = try call("bot", "say", "Scout", "what", "is", "new?", "--wait", "--timeout", "60")
        #expect(s.request["text"] as? String == "what is new?" && s.request["wait"] as? Bool == true && s.request["timeout"] as? Double == 60 && s.timeout == nil && s.statusFromState)
        #expect(try call("channel", "say", "releases", "-").request["text"] as? String == "from a pipe")
        #expect(try call("bot", "read", "Scout", "--last", "5").request["last"] as? Int == 5)
        #expect(refused("bot", "say", "Scout") != nil && refused("bot", "say", "Scout", "x", "--timeout", "5") != nil && refused("bot", "read", "Scout", "--last", "no") != nil)
        let c = try call("channel", "create", "releases", "--bots", "Scout, Max", "--lead", "Max").request
        #expect(c["cmd"] as? String == "channel" && c["bots"] as? [String] == ["Scout", "Max"] && c["lead"] as? String == "Max")
    }

    @Test func triggersSayWhen() throws {
        #expect(try when("--every", "2h") == .every(minutes: 120) && when("--every", "45") == .every(minutes: 45) && when("--every", "1d") == .every(minutes: 1440))
        #expect(try when("--at", "09:05") == .daily(minute: 545, days: Set(1...7)))
        #expect(try when("--at", "18:00", "--days", "weekdays") == .daily(minute: 1080, days: [2, 3, 4, 5, 6]))
        #expect(try when("--at", "0:00", "--days", "fri-mon,wed") == .daily(minute: 0, days: [6, 7, 1, 2, 4]))
        #expect(try when("--file", "notes.md") == .file("/work/notes.md") && when("--file", "~/notes") == .file("~/notes") && when("--call") == .call)
        #expect(try when("--command", "gh pr list") == .output(command: "gh pr list", minutes: 15))
        #expect(try when("--command", "gh pr list", "--every", "5m") == .output(command: "gh pr list", minutes: 5))
        for bad in [["--every", "0m"], ["--every", "soon"], ["--every", "9999999999d"], ["--at", "25:00"], ["--at", "9"], ["--at", "9:00", "--days", "mo"], ["--at", "9:00", "--days", ""],
                    ["--at", "9:00", "--every", "2h"], ["--call", "--file", "x"], ["--every", "2h", "--days", "mon"], []] {
            #expect(throws: CorralCLI.UsageError.self) { try CorralCLI.parse(["bot", "trigger", "add", "S", "T", "Do it."] + bad, env: [:], cwd: "/") }
        }
        let e = try call("bot", "trigger", "edit", "Scout", "Report", "--off", "--loud").request
        #expect(e["action"] as? String == "trigger-edit" && e["trigger"] as? String == "Report" && e["on"] as? Bool == false && e["quiet"] as? Bool == false && e["prompt"] == nil)
        #expect(refused("bot", "trigger", "edit", "S", "T") != nil && refused("bot", "trigger", "edit", "S", "T", "--on", "--off") != nil && refused("bot", "trigger", "S") != nil)
        #expect(refused("bot", "trigger", "add", "S", "T", "--call")?.contains("what the bot should do") == true)
        #expect(try call("bot", "trigger", "remove", "Scout", "Report").request["trigger"] as? String == "Report")
    }

    @Test func answersArePrinted() {
        let bot: [String: Any] = ["name": "Scout", "state": "idle", "agent": "claude", "access": "ask", "host": "box", "soul": "You are Scout.",
                                  "triggers": [["name": "Report", "summary": "Daily at 09:00", "prompt": "Report.", "on": false, "quiet": true, "channel": "releases"]]]
        let text = CorralCLI.render(["ok": true, "bot": bot])
        #expect(text.contains("Scout  idle  claude  asks first  1 trigger  @box") && text.contains("soul:\nYou are Scout."))
        #expect(text.contains("Report (off)  Daily at 09:00  in #releases  quiet\n    Report."))
        #expect(CorralCLI.render(["bots": []]) == "No bots." && CorralCLI.render(["channels": [["name": "x", "bots": ["A", "B"], "lead": "A"]]]) == "#x  A, B  lead: A")
        #expect(CorralCLI.render(["messages": [["from": "Scout", "date": "now", "text": "hi"]]]) == "[now] Scout:\nhi")
        var io = CorralCLI.IO()
        (io.out, io.env) = ({ _ in }, [:])
        for (answer, status) in [(["ok": true, "state": "done", "failed": false], 0), (["ok": true, "state": "done", "failed": true], 3), (["ok": true, "timeout": true], 124)] as [([String: Any], Int32)] {
            io.request = { _, _ in .success(answer) }
            #expect(CorralCLI.run(["bot", "say", "Scout", "x", "--wait"], io: io) == status)
        }
    }

    /// The skill names every command the CLI has for bots, and nothing of this Mac.
    @Test func theSkillKnowsThem() {
        #expect(AgentSkill.files.map(\.path) == ["SKILL.md", "bots.md"] && AgentSkill.markdown.contains("bots.md"))
        #expect(!AgentSkill.bots.contains(NSHomeDirectory()) && !AgentSkill.bots.contains(NSUserName()))
        for option in ["--every", "--at", "--days", "--file", "--command", "--call", "--quiet", "--soul-file", "--memory-file", "--access"] {
            #expect(AgentSkill.bots.contains(option) && CorralCLI.usage.contains(option), "\(option)")
        }
        #expect(CorralCLI.usage.contains("\n  corral bot list"))
    }
}
