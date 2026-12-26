import Foundation

/// The models an agent can run here, as its `--model` takes them. OpenCode and PI list those of the
/// providers the user is signed in to; Codex keeps the last list it fetched; Claude Code has no list,
/// only short names for the latest of each kind.
public enum AgentModelList {
    static let claude = ["fable", "opus", "sonnet", "haiku"]
    static let commands: [AgentKind: [String]] = [.opencode: ["opencode", "models"], .pi: ["pi", "--list-models"]]

    /// Empty when the agent can't say.
    public static func load(_ agent: AgentKind, environment: [String: String], home: String, codex: URL) async -> [String] {
        if agent == .claude { return claude }
        if agent == .codex { return (try? Data(contentsOf: codex.appendingPathComponent("models_cache.json"))).map(parseCodex) ?? [] }
        guard let command = commands[agent] else { return [] }
        let dirs = (environment["PATH"] ?? "").split(separator: ":").map(String.init) + AgentCommands.fallbackDirs(home: home)
        guard let exe = dirs.map({ "\($0)/\(command[0])" }).first(where: FileManager.default.isExecutableFile(atPath:)) else { return [] }
        let r = await Subprocess.run([exe] + command.dropFirst(), environment: environment, timeout: 15)
        guard r.status == 0, !r.timedOut else { return [] }
        return parse(String(decoding: r.out, as: UTF8.self), agent)
    }

    /// OpenCode: "provider/model" lines. PI: a table whose first columns are provider and model.
    static func parse(_ out: String, _ agent: AgentKind) -> [String] {
        var seen: Set<String> = []
        return out.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            switch agent {
            case .opencode: return words.count == 1 && words[0].contains("/") ? words[0] : nil
            case .pi: return words.count > 2 && words[0] != "provider" ? "\(words[0])/\(words[1])" : nil
            default: return nil
            }
        }.filter { $0.allSatisfy { $0.isASCII && $0 != "\u{1B}" } && seen.insert($0).inserted }
    }

    static func parseCodex(_ data: Data) -> [String] {
        let models = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["models"] as? [[String: Any]] ?? []
        return models.filter { ($0["visibility"] as? String ?? "list") == "list" }.compactMap { $0["slug"] as? String }
    }
}
