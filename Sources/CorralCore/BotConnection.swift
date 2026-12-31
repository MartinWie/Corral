import Foundation

/// An agent that lives on its own, with its own soul, memory and tools: Corral only talks with it (`ACPClient`).
public struct BotConnection: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case hermes, openclaw
        public var displayName: String { self == .hermes ? "Hermes" : "OpenClaw" }
    }

    public var kind: Kind
    /// The Docker container it runs in; nil: right on the machine.
    public var container: String?
    /// Who owns its files there: as anyone else it would leave some it can't write.
    public var user: String?
    public var program: String
    /// Where it works.
    public var folder: String
    /// What the user chose of the settings it offers (`Option.id`), for each new connection.
    public var options: [String: String] = [:]

    public init(kind: Kind, container: String? = nil, user: String? = nil, program: String, folder: String) {
        (self.kind, self.container, self.user, self.program, self.folder) = (kind, container, user, program, folder)
    }

    /// The same agent, whatever is set for it.
    public func isSame(_ other: BotConnection) -> Bool { kind == other.kind && container == other.container && program == other.program }

    /// For `sh`, where it runs: speaks the Agent Client Protocol on its stdio.
    public var command: String {
        let agent = shellQuote(program) + " acp"
        guard let container else { return "exec " + agent }
        return "exec docker exec -i " + (user.map { "-u \(shellQuote($0)) " } ?? "") + shellQuote(container) + " " + agent
    }

    /// Prints a line for each agent on the machine and in its running containers. Reads only.
    public static let find: String = {
        let look = #"""
        for k in hermes openclaw; do
          case $k in
            hermes) d=${HERMES_HOME:-$HOME/.hermes}; more=/opt/hermes/.venv/bin/hermes;;
            *) d=${OPENCLAW_STATE_DIR:-$HOME/.openclaw}; more="/usr/local/bin/openclaw /opt/homebrew/bin/openclaw /app/openclaw.mjs";;
          esac
          [ -d "$d" ] || continue
          p=$(command -v $k 2>/dev/null)
          for m in "$HOME/.local/bin/$k" $more; do [ -n "$p" ] || { [ -x "$m" ] && p=$m; }; done
          [ -n "$p" ] || continue
          w=$d/workspace; [ -d "$w" ] || w=$d
          printf "%s\t%s\t%s\t%s\n" "$k" "$(stat -c %u "$d" 2>/dev/null || stat -f %u "$d")" "$p" "$w"
        done
        """#
        // Where it is comes from out here: a container could claim to be the machine.
        return #"""
        put() { head -n 20 | while IFS= read -r l; do printf 'corral-agent\t%s\t%s\n' "$1" "$l"; done; }

        """# + "sh -c \(shellQuote(look)) | put ''\n" + #"""
        command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -iE 'hermes|openclaw' | while read -r c i; do
        """# + "\n  docker exec \"$c\" sh -c \(shellQuote(look)) </dev/null 2>/dev/null | put \"$c\"\ndone\nexit 0"
    }()

    public static func found(_ output: String) -> [BotConnection] {
        output.utf8.split(separator: 10).map { String(decoding: $0, as: UTF8.self) }.compactMap { line in
            // Paths as they are, with nothing hidden in them.
            guard !line.unicodeScalars.contains(where: { $0 != "\t" && [.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory) }) else { return nil }
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 6, f[0] == "corral-agent", let kind = Kind(rawValue: f[2]), f[4].hasPrefix("/"), f[5].hasPrefix("/") else { return nil }
            return BotConnection(kind: kind, container: f[1].isEmpty ? nil : f[1], user: f[1].isEmpty || f[3].isEmpty ? nil : f[3], program: f[4], folder: f[5])
        }
    }

    #if canImport(Darwin)
    /// What `argv` prints; nil unless it ended well.
    public static func output(_ argv: [String], environment: [String: String], askpass: UUID?, timeout: TimeInterval) async -> (status: Int32, data: Data?) {
        let r = await Subprocess.run(argv, environment: environment, timeout: timeout, askpass: askpass, limit: BotFiles.maxFromContainer + 1)
        return (r.status, r.status == 0 && !r.timedOut && !r.out.isEmpty && r.out.count <= BotFiles.maxFromContainer ? r.out : nil)
    }

    /// Runs `find`; nil: the machine couldn't be asked. Answers on the main queue.
    public static func search(_ argv: [String], environment: [String: String], askpass: UUID?, _ done: @escaping ([BotConnection]?) -> Void) {
        Task { @MainActor in
            let r = await Subprocess.run(argv, environment: environment, timeout: 30, askpass: askpass)
            done(r.status == 0 && !r.timedOut ? found(String(decoding: r.out, as: UTF8.self)) : nil)
        }
    }
    #endif

    /// A setting the agent offers, as it describes it.
    public struct Option: Equatable, Sendable {
        public struct Choice: Equatable, Sendable {
            public var value: String, name: String
        }
        public var id: String, name: String, current: String
        public var choices: [Choice]

        /// `configOptions` of the protocol: the selects, their groups flattened.
        public static func list(_ raw: Any?) -> [Option] {
            (raw as? [[String: Any]] ?? []).compactMap { o in
                guard o["type"] as? String == "select", let id = o["id"] as? String, let current = o["currentValue"] as? String else { return nil }
                let choices = (o["options"] as? [[String: Any]] ?? []).flatMap { $0["options"] as? [[String: Any]] ?? [$0] }.compactMap { c in
                    (c["value"] as? String).map { Choice(value: $0, name: c["name"] as? String ?? $0) }
                }
                return choices.isEmpty ? nil : Option(id: id, name: o["name"] as? String ?? id, current: current, choices: choices)
            }
        }
    }
}
