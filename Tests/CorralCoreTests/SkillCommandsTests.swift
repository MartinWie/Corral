import Foundation
import Testing
@testable import CorralCore

/// The skill and `corral help` name only what the command line takes, and help names all of it.
struct SkillCommandsTests {
    static let grouped: Set<String> = ["folder", "hosts", "bot", "channel"]
    /// Every command with its actions, as its options are looked up.
    static let all: [[String]] = CorralCLI.commands.map { [$0] }
        + ["say", "read", "create", "edit"].flatMap { [["bot", $0], ["channel", $0]] } + [["bot", "trigger", "add"], ["bot", "trigger", "edit"]]

    static func options(_ call: [String]) -> Set<String> {
        let (values, switches) = CorralCLI.options(call[0], Array(call.dropFirst()))
        return values.union(switches).union(["json"]).union(call[0] == "spawn" ? ["env"] : [])
    }

    static func named(_ text: String) -> Set<String> { Set(text.matches(of: #/--([a-z][a-z-]+)/#).map { String($0.1) }) }

    /// "$c status ID | output ID [--lines N]   # comment" → each call, without brackets, and what was in them.
    static func calls(_ markdown: String) -> [(words: [String], options: Set<String>)] {
        var out: [(words: [String], options: Set<String>)] = []
        for raw in markdown.components(separatedBy: "\n") where raw.hasPrefix("$c ") {
            let line = raw.dropFirst(3).replacing(#/\s#.*$/#, with: "")
            var parts = [""], depth = 0, quoted = false
            for c in line {
                if c == "\"" { quoted.toggle() }
                if !quoted { depth += c == "[" ? 1 : c == "]" ? -1 : 0 }
                if c == "|", depth == 0, !quoted, parts.last?.last == " " { parts.append("") } else { parts[parts.count - 1].append(c) }
            }
            var group: String?
            for part in parts {
                let required = part.replacing(#/\[[^\]]*\]/#, with: "")
                var words = required.matches(of: #/"([^"]*)"|(\S+)/#).map { String($0.1 ?? $0.2 ?? "") }
                if let group, let first = words.first, !["bot", "channel"].contains(first) { words.insert(group, at: 0) }
                if let first = words.first, grouped.contains(first) { group = first }
                out.append((words, named(part)))
            }
        }
        return out
    }

    @Test(arguments: [AgentSkill.markdown, AgentSkill.bots]) func theSkillsCommandsExist(_ text: String) throws {
        let calls = Self.calls(text)
        #expect(calls.count > 15)
        for (words, options) in calls {
            let line = words.joined(separator: " ")
            #expect(CorralCLI.commands.contains(words.first ?? ""), "\(line)")
            let known = Self.options(words)
            #expect(options.isSubset(of: known), "\(line): \(options.subtracting(known))")
            guard !words.contains("…") else { continue }
            do {
                switch words[0] {
                case "cp": _ = try CorralCLI.RemoteCopy(Array(words.dropFirst()))
                case "forward": _ = try CorralCLI.ForwardRule(Array(words.dropFirst()))
                default: _ = try CorralCLI.parse(words, env: [CorralCLI.sessionVariable: "me"], cwd: "/", stdin: { "x" }, readFile: { _ in "x" })
                }
            } catch let error as CorralCLI.UsageError {
                // An edit's changes are all optional.
                #expect(error.message.hasPrefix("Nothing to change"), "\(line): \(error.message)")
            }
        }
    }

    @Test func noOptionIsMadeUpOrLeftOutOfHelp() {
        let known = Self.all.reduce(into: Set<String>()) { $0.formUnion(Self.options($1)) }
        // Arguments of agents, after `--`.
        let agents: Set<String> = ["permission-mode", "append-system-prompt", "effort", "search", "image", "sandbox"]
        for text in [AgentSkill.markdown, AgentSkill.bots] { #expect(Self.named(text).subtracting(known).subtracting(agents) == []) }
        #expect(Self.named(CorralCLI.usage) == known)
        for command in CorralCLI.commands where command != "help" { #expect(CorralCLI.usage.contains("corral \(command) "), "\(command)") }
    }
}
