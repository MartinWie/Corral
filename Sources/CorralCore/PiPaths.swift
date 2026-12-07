import Foundation

/// Machine-wide PI paths. Relative session overrides depend on the terminal's cwd,
/// so they do not identify a machine-wide transcript root.
enum PiPaths {
    static func agent(home: URL, value: (String) -> String?) -> URL {
        guard let path = value("PI_CODING_AGENT_DIR"), !path.isEmpty else {
            return home.appendingPathComponent(".pi/agent")
        }
        return URL(fileURLWithPath: TerminalEnvironment.resolve(path, home: home.path))
    }

    static func sessions(home: URL, value: (String) -> String?) -> (root: URL, flat: Bool) {
        let dir = agent(home: home, value: value)
        func setting() -> String? {
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("settings.json")),
                  let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return settings["sessionDir"] as? String
        }
        let env = value("PI_CODING_AGENT_SESSION_DIR")
        if let path = env.flatMap({ $0.isEmpty ? nil : $0 }) ?? setting(),
           path == "~" || path.hasPrefix("/") || path.hasPrefix("~/") {
            return (URL(fileURLWithPath: TerminalEnvironment.resolve(path, home: home.path)), true)
        }
        return (dir.appendingPathComponent("sessions"), false)
    }
}
