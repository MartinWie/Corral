import Foundation

enum CodexPaths {
    static func isConfigured(_ home: URL) -> Bool {
        ["config.toml", "version.json", "auth.json"].contains {
            (try? home.appendingPathComponent($0).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }
    }

    static func home(_ home: URL, value: (String) -> String?) -> URL {
        guard let path = value("CODEX_HOME"), path.hasPrefix("/") else { return home.appendingPathComponent(".codex") }
        return URL(fileURLWithPath: path)
    }
}

extension Integrations {
    static let codexEvents = ["SessionStart", "UserPromptSubmit", "PermissionRequest", "PostToolUse", "Stop", "Interrupt", "SessionEnd"]
    static func codexCommand(_ event: String) -> String {
        #"[ -z "$CORRAL_HOOK" ] || "$CORRAL_HOOK" codex "# + event
    }

    static func codexInstalled(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any] else { return false }
        return codexEvents.allSatisfy { event in
            (hooks[event] as? [[String: Any]])?.contains { group in
                (group["hooks"] as? [[String: Any]])?.contains { $0["command"] as? String == codexCommand(event) } == true
            } == true
        }
    }

    public static func updateCodex(hooksURL: URL, remove: Bool = false) throws {
        _ = try rewriteSettings(hooksURL) { root in
            if remove { return try removeHooks(from: root) }
            var updated = try removeHooks(from: root) ?? root
            var hooks = updated["hooks"] as? [String: Any] ?? [:]
            for event in codexEvents {
                guard var groups = (hooks[event] ?? []) as? [[String: Any]] else {
                    throw InstallError(message: "Expected a list for hooks.\(event) in \(hooksURL.path)")
                }
                groups.append(["hooks": [["type": "command", "command": codexCommand(event), "timeout": 3]]])
                hooks[event] = groups
            }
            updated["hooks"] = hooks
            return (updated as NSDictionary).isEqual(to: root) ? nil : updated
        }
    }
}
