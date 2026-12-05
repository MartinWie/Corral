import Foundation

/// Where agents' commands are found, on this Mac and on a server.
public enum AgentCommands {
    /// Where agent installers put their command when the login shell's PATH doesn't have it (native
    /// installers, Homebrew, npm/volta/bun global bins).
    public static func fallbackDirs(home: String) -> [String] {
        ["\(home)/.local/bin", "\(home)/.claude/local", "\(home)/.opencode/bin", "/opt/homebrew/bin", "/usr/local/bin",
         "\(home)/.npm-global/bin", "\(home)/.volta/bin", "\(home)/.bun/bin"]
    }

    /// The agents whose command is on `path` or in the fallback folders. Config folders don't count:
    /// Corral's own hooks create them on a server.
    public static func present(home: String, path: String?) -> [String] {
        // A server started over ssh may not have the login shell's PATH: Node managers' folders too.
        let nvm = "\(home)/.nvm/versions/node"
        let node = ((try? FileManager.default.contentsOfDirectory(atPath: nvm)) ?? []).map { "\(nvm)/\($0)/bin" }
            + ["\(home)/.local/share/pnpm", "\(home)/.yarn/bin", "\(home)/.local/share/fnm/aliases/default/bin"]
        let dirs = (path ?? "").split(separator: ":").map(String.init) + fallbackDirs(home: home) + node
        return AgentKind.allCases.compactMap(\.launchCommand).filter { c in
            dirs.contains { FileManager.default.isExecutableFile(atPath: $0 + "/" + c) }
        }
    }
}
