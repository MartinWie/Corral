import Foundation

/// systemd-logind on a Linux host: whether logging out ends a user's processes (`KillUserProcesses`),
/// and whether the user's own systemd manager outlives their sessions (linger). A server started from
/// an ssh session sits in that session's scope: with KillUserProcesses on it survives logout only when
/// it runs under the user's manager (`systemd-run --user`) and that manager lingers.
public enum Logind {
    public struct Config: Equatable {
        public var killUserProcesses = false
        public var excludeUsers: [String] = ["root"]
        public var onlyUsers: [String] = []

        public init() {}
    }

    /// The main file, then drop-ins in name order (later wins), as logind reads them.
    public static func config(root: String = "/") -> Config {
        let fm = FileManager.default
        var files = [root + "etc/systemd/logind.conf"]
        var dropIns: [String: String] = [:]
        for dir in ["usr/lib/systemd/logind.conf.d", "run/systemd/logind.conf.d", "etc/systemd/logind.conf.d"] {
            for name in (try? fm.contentsOfDirectory(atPath: root + dir)) ?? [] where name.hasSuffix(".conf") {
                dropIns[name] = root + dir + "/" + name
            }
        }
        files += dropIns.keys.sorted().compactMap { dropIns[$0] }
        var c = Config()
        for f in files {
            guard let text = try? String(contentsOfFile: f, encoding: .utf8) else { continue }
            apply(text, to: &c)
        }
        return c
    }

    static func apply(_ text: String, to c: inout Config) {
        var inLogin = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inLogin = line == "[Login]"; continue }
            guard inLogin, !line.hasPrefix("#"), !line.hasPrefix(";"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            switch key {
            case "KillUserProcesses": c.killUserProcesses = ["yes", "true", "1", "on"].contains(value.lowercased())
            case "KillExcludeUsers": c.excludeUsers = value.split(separator: " ").map(String.init)
            case "KillOnlyUsers": c.onlyUsers = value.split(separator: " ").map(String.init)
            default: break
            }
        }
    }

    /// Logout ends `user`'s session processes.
    public static func killsAtLogout(_ c: Config, user: String) -> Bool {
        guard c.killUserProcesses, !c.excludeUsers.contains(user) else { return false }
        return c.onlyUsers.isEmpty || c.onlyUsers.contains(user)
    }

    public static func lingers(_ user: String, root: String = "/") -> Bool {
        FileManager.default.fileExists(atPath: root + "var/lib/systemd/linger/" + user)
    }

    /// This process runs under the user's systemd manager, not in a login session's scope.
    public static func underUserManager(pid: Int32 = getpid(), root: String = "/") -> Bool {
        guard let cgroup = try? String(contentsOfFile: root + "proc/\(pid)/cgroup", encoding: .utf8) else { return false }
        return cgroup.contains("user@") && !cgroup.contains("/session-")
    }

    /// For hello: whether this server's sessions end when its user logs out (nil: they don't, or not Linux).
    public static func logoutEndsServer(user: String) -> Bool? {
        #if os(Linux)
        return killsAtLogout(config(), user: user) && !(underUserManager() && lingers(user)) ? true : nil
        #else
        return nil
        #endif
    }
}
