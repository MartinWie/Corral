import Foundation

/// Hosts to offer when adding a server: the user's ssh config and their tailnet.
public enum HostDiscovery {
    public struct Suggestion: Equatable, Sendable {
        public var name: String
        /// As given to ssh.
        public var target: String
        public var source: Source
        /// Tailscale peers: reachable now.
        public var online: Bool

        public init(name: String, target: String, source: Source, online: Bool = true) {
            self.name = name
            self.target = target
            self.source = source
            self.online = online
        }
    }

    public enum Source: Sendable { case sshConfig, tailscale }

    /// Both sources, ssh config first, each target once.
    public static func suggestions(home: String = NSHomeDirectory(), environment: [String: String]) async -> [Suggestion] {
        let ssh = sshConfigHosts(at: home + "/.ssh/config", home: home).map { Suggestion(name: $0, target: $0, source: .sshConfig) }
        let tailnet = await tailscaleStatus(environment: environment).map(tailscalePeers) ?? []
        var seen = Set<String>()
        return (ssh + tailnet).filter { seen.insert($0.target.lowercased()).inserted }
    }

    /// `Host` aliases (patterns and negations left out), through `Include`s.
    public static func sshConfigHosts(at path: String, home: String) -> [String] {
        var hosts: [String] = []
        var visited = Set<String>()
        func read(_ path: String, depth: Int) {
            guard depth < 16, visited.insert(path).inserted, let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
            for raw in text.split(whereSeparator: \.isNewline) {
                let words = words(raw)
                guard let keyword = words.first?.lowercased() else { continue }
                let args = words.dropFirst()
                if keyword == "host" {
                    hosts += args.filter { !$0.isEmpty && !$0.contains(where: { "*?!".contains($0) }) }
                } else if keyword == "include" {
                    for pattern in args {
                        let expanded = pattern.hasPrefix("~/") ? home + pattern.dropFirst() : pattern
                        let full = expanded.hasPrefix("/") ? expanded : home + "/.ssh/" + expanded
                        for file in glob(full) { read(file, depth: depth + 1) }
                    }
                }
            }
        }
        read(path, depth: 0)
        var seen = Set<String>()
        return hosts.filter { seen.insert($0).inserted }
    }

    /// A config line's words: `Key value`, `Key=value`, quoted values, comments dropped.
    static func words(_ line: Substring) -> [String] {
        var out: [String] = []
        var word = ""
        var quoted = false
        var started = false
        for c in line {
            if c == "\"" { quoted.toggle(); started = true; continue }
            if !quoted, c == "#", word.isEmpty, !started { break }
            if !quoted, c == " " || c == "\t" || (c == "=" && out.isEmpty) {
                if started, word != "=" { out.append(word) }
                word = ""
                started = false
                continue
            }
            word.append(c)
            started = true
        }
        if started { out.append(word) }
        // `Key =value`
        if out.count > 1, out[1].hasPrefix("=") { out[1].removeFirst() }
        return out
    }

    /// Private keys in `dir` (PEM or OpenSSH header), for the key menu.
    public static func privateKeys(in dir: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }
        return names.sorted().compactMap { name in
            let path = dir + "/" + name
            // Regular files only: opening a FIFO would block.
            guard !name.hasPrefix("."), !name.hasSuffix(".pub"),
                  (try? fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType) == .typeRegular,
                  let h = FileHandle(forReadingAtPath: path) else { return nil }
            defer { try? h.close() }
            let head = String(decoding: (try? h.read(upToCount: 64)) ?? Data(), as: UTF8.self)
            return head.hasPrefix("-----BEGIN") && head.contains("PRIVATE KEY") ? path : nil
        }
    }

    private static func glob(_ pattern: String) -> [String] {
        #if !canImport(Darwin)
        return []
        #else
        var g = glob_t()
        defer { globfree(&g) }
        guard Darwin.glob(pattern, 0, nil, &g) == 0 else { return [] }
        return (0..<Int(g.gl_pathc)).compactMap { g.gl_pathv[$0].map { String(cString: $0) } }
        #endif
    }

    /// Peers that can run a server (not phones), online first: MagicDNS name when there is one.
    public static func tailscalePeers(_ json: Data) -> [Suggestion] {
        guard let root = try? JSONSerialization.jsonObject(with: json) as? [String: Any],
              let peers = root["Peer"] as? [String: [String: Any]] else { return [] }
        let found: [Suggestion] = peers.values.compactMap { p in
            let os = (p["OS"] as? String ?? "").lowercased()
            guard !["ios", "android", "tvos"].contains(os), let host = p["HostName"] as? String, !host.isEmpty else { return nil }
            let dns = (p["DNSName"] as? String).map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 } ?? ""
            return Suggestion(name: host, target: dns.isEmpty ? host : dns, source: .tailscale, online: p["Online"] as? Bool ?? false)
        }
        return found.sorted { ($0.online ? 0 : 1, $0.name.lowercased()) < ($1.online ? 0 : 1, $1.name.lowercased()) }
    }

    /// `tailscale status --json`, from the app's CLI or one on PATH; nil without Tailscale.
    static func tailscaleStatus(environment: [String: String]) async -> Data? {
        let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        let path = (environment["PATH"] ?? "").split(separator: ":").map { String($0) + "/tailscale" }
        guard let cli = ([app] + path).first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        let r = await Subprocess.run([cli, "status", "--json"], environment: environment, timeout: 5, limit: 64 << 20)
        return r.status == 0 && !r.timedOut ? r.out : nil
    }
}
