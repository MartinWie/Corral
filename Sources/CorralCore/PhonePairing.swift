import Foundation

/// An iPhone paired with this Mac (Settings › Mobile).
public struct PairedPhone: Codable, Equatable, Sendable {
    public enum Access: String, Codable, Sendable {
        /// List, watch and answer permission prompts (`corral-server stdio --approve-only`).
        case approve
        /// A client like any other: type, start and close sessions.
        case full
    }

    public var id: UUID
    public var name: String
    public var key: PhoneKey
    public var access: Access = .approve
    /// Days its key works after `renewed`; nil: no end.
    public var expiryDays: Int? = 90
    public var renewed: Date
    /// Also from private networks, not only the tailnet.
    public var lan = false
    /// Where its line is in authorized_keys: `PairingInfo.Machine.thisMac` or host ids.
    public var installed: [String] = []
    /// When it last connected anywhere (the servers' `phones-seen`).
    public var lastSeen: Date?

    public static let expiryChoices: [Int?] = [30, 90, 365, nil]

    public init(id: UUID = UUID(), name: String, key: PhoneKey, renewed: Date = Date()) {
        self.id = id
        self.name = name
        self.key = key
        self.renewed = renewed
    }

    public var expires: Date? { expiryDays.map { renewed.addingTimeInterval(TimeInterval($0) * 86400) } }

    enum CodingKeys: String, CodingKey { case id, name, key, access, expiryDays, renewed, lan, installed, lastSeen }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        key = try c.decode(PhoneKey.self, forKey: .key)
        access = (try? c.decodeIfPresent(Access.self, forKey: .access)) ?? .approve
        expiryDays = (try? c.decodeIfPresent(Int.self, forKey: .expiryDays)) ?? nil
        renewed = try c.decode(Date.self, forKey: .renewed)
        lan = (try? c.decodeIfPresent(Bool.self, forKey: .lan)) ?? false
        installed = (try? c.decodeIfPresent([String].self, forKey: .installed)) ?? []
        lastSeen = (try? c.decodeIfPresent(Date.self, forKey: .lastSeen)) ?? nil
    }

    public var grant: PhoneGrant { PhoneGrant(id: id, key: key, access: access, lan: lan, expires: expires) }

    /// Its grant for a server reached at `reach`: the phone gets in wherever this Mac does.
    public func grant(reaching reach: PhoneReach) -> PhoneGrant {
        var g = grant
        switch reach {
        case .tailnet: break
        case .lan: g.lan = true
        case .anywhere: g.anywhere = true
        }
        return g
    }
}

/// Where a phone must be to log in to a server: as near as this Mac's own way there (ssh's HostName).
public enum PhoneReach: Equatable, Sendable {
    case tailnet, lan, anywhere

    /// From the addresses the HostName resolves to; nil when there are none (unknown). Only a global
    /// address opens it to any network; loopback and unspecified ones can't be the phone's way there.
    public init?(addresses: [String]) {
        guard !addresses.isEmpty else { return nil }
        let kinds = addresses.map(Self.kind)
        if kinds.contains(.global) { self = .anywhere }
        else if kinds.contains(.local) { self = .lan }
        else { self = .tailnet }
    }

    enum Kind { case tailnet, local, global, unusable }

    static func kind(_ address: String) -> Kind {
        var ip = address.lowercased()
        if ip.hasPrefix("::ffff:"), ip.contains(".") { ip = String(ip.dropFirst(7)) }
        if NetworkAddresses.isTailnet(ip) { return .tailnet }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            let o = ip.split(separator: ".").compactMap { Int($0) }
            if o[0] == 0 || o[0] == 127 { return .unusable }
            return NetworkAddresses.isPrivate(ip) || (o[0] == 169 && o[1] == 254) ? .local : .global
        }
        guard inet_pton(AF_INET6, ip, &v6) == 1 else { return .unusable }
        if ip == "::" || ip == "::1" { return .unusable }
        return NetworkAddresses.isPrivate(ip) || ["fe8", "fe9", "fea", "feb"].contains(where: ip.hasPrefix) ? .local : .global
    }

    /// `host`'s IP addresses (a literal stays as it is); empty when it doesn't resolve.
    public static func addresses(of host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_socktype = Sys.stream
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return [] }
        defer { freeaddrinfo(list) }
        var out: [String] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            defer { p = a.pointee.ai_next }
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard let sa = a.pointee.ai_addr, getnameinfo(sa, a.pointee.ai_addrlen, &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let ip = String(cString: name).split(separator: "%").first.map(String.init) ?? ""
            if !ip.isEmpty, !out.contains(ip) { out.append(ip) }
        }
        return out
    }
}

/// What a machine needs to write a phone's line (`phones` request).
public struct PhoneGrant: Equatable, Sendable {
    public var id: UUID
    public var key: PhoneKey
    public var access: PairedPhone.Access
    public var lan: Bool
    /// From any address: a server this Mac reaches over the internet.
    public var anywhere = false
    public var expires: Date?

    public var wire: [String: Any] {
        var w: [String: Any] = ["id": id.uuidString, "key": key.openSSH, "access": access.rawValue, "lan": lan]
        if anywhere { w["anywhere"] = true }
        if let expires { w["expires"] = expires.timeIntervalSince1970 }
        return w
    }

    public init(id: UUID, key: PhoneKey, access: PairedPhone.Access, lan: Bool, anywhere: Bool = false, expires: Date?) {
        self.id = id
        self.key = key
        self.access = access
        self.lan = lan
        self.anywhere = anywhere
        self.expires = expires
    }

    public init?(wire w: [String: Any]) {
        guard let id = (w["id"] as? String).flatMap(UUID.init(uuidString:)), let key = (w["key"] as? String).flatMap(PhoneKey.init(openSSH:))
        else { return nil }
        self.init(id: id, key: key, access: (w["access"] as? String).flatMap(PairedPhone.Access.init(rawValue:)) ?? .approve,
                  lan: w["lan"] as? Bool == true, anywhere: w["anywhere"] as? Bool == true,
                  expires: (w["expires"] as? Double).map(Date.init(timeIntervalSince1970:)))
    }
}

/// The phone's lines in ~/.ssh/authorized_keys: a forced command, nothing else (`restrict`), from the
/// tailnet only unless the phone may use private networks too (or any address, on a server this Mac
/// reaches over the internet), until it expires. A machine only drops
/// lines it is told to (several Macs may share a server).
public enum AuthorizedKeys {
    /// Tailscale's address ranges.
    public static let tailnet = ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]
    public static let privateNetworks = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7", "fe80::/10"]
    static let marker = "corral-iphone-"

    public static func comment(_ id: UUID) -> String { marker + id.uuidString.lowercased() }

    /// Characters a server path may have: sshd runs the command through the login shell.
    static let pathCharacters = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/._+-")

    public static func usable(server: String) -> Bool { server.hasPrefix("/") && server.allSatisfy(pathCharacters.contains) }

    /// The line for `phone` running `server` (this machine's corral-server); nil when the path has
    /// characters the shell would read. The expiry is in `timeZone` without a zone mark: sshd reads it in
    /// the system's zone, and the UTC "Z" needs OpenSSH 9.1 (older ones skip the whole line).
    public static func line(for phone: PhoneGrant, server: String, timeZone: TimeZone = .current) -> String? {
        guard usable(server: server) else { return nil }
        var command = server + " stdio --phone " + phone.id.uuidString.lowercased()
        if phone.access == .approve { command += " --approve-only" }
        var options = ["restrict", "command=\"\(command)\""]
        if !phone.anywhere { options.append("from=\"\((tailnet + (phone.lan ? privateNetworks : [])).joined(separator: ","))\"") }
        if let expires = phone.expires {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = timeZone
            f.dateFormat = "yyyyMMddHHmm"
            options.append("expiry-time=\"\(f.string(from: expires))\"")
        }
        return options.joined(separator: ",") + " " + phone.key.openSSH + " " + comment(phone.id)
    }

    /// `text` with the lines of `set` (by phone) in place of their old ones, `remove`d phones' lines gone,
    /// and every other line as it was.
    public static func updated(_ text: String, set: [UUID: String], remove: Set<UUID>) -> String {
        let gone = Set((Array(set.keys) + Array(remove)).map(comment))
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last == "" { lines.removeLast() }
        lines.removeAll { line in
            guard let last = line.split(separator: " ").last else { return false }
            return gone.contains(String(last))
        }
        lines += set.sorted { $0.key.uuidString < $1.key.uuidString }.map(\.value)
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    /// The phones that have a line in `text`.
    public static func phones(in text: String) -> Set<UUID> {
        Set(text.split(separator: "\n").compactMap { line in
            line.split(separator: " ").last.flatMap { $0.hasPrefix(marker) ? UUID(uuidString: String($0.dropFirst(marker.count))) : nil }
        })
    }

    /// Rewrites `home`'s authorized_keys (sshd's StrictModes: ~/.ssh 0700, the file 0600), through a
    /// symlink to where it points, replaced at once so sshd never reads half of it.
    public static func apply(home: String, set: [UUID: String], remove: Set<UUID>) throws {
        let fm = FileManager.default
        let dir = home + "/.ssh"
        if !fm.fileExists(atPath: dir) {
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let path = URL(fileURLWithPath: dir + "/authorized_keys").resolvingSymlinksInPath()
        // Changed by someone else while this wrote (ssh-copy-id, another machine on a shared home): again.
        for _ in 0..<3 {
            let old = try read(path)
            let new = updated(old.text, set: set, remove: remove)
            guard new != old.text else { return }
            let temp = path.deletingLastPathComponent().appendingPathComponent(".authorized_keys.corral-\(UUID().uuidString)")
            guard fm.createFile(atPath: temp.path, contents: Data(new.utf8), attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard (try? read(path).data) == old.data else {
                try? fm.removeItem(at: temp)
                continue
            }
            if rename(temp.path, path.path) != 0 {
                let e = errno
                try? fm.removeItem(at: temp)
                throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
            }
            return
        }
        throw POSIXError(.EAGAIN)
    }

    /// The file as it is; missing reads as empty. One that isn't UTF-8 or can't be read throws: writing
    /// it again from nothing would drop the user's own keys.
    static func read(_ path: URL) throws -> (data: Data?, text: String) {
        guard FileManager.default.fileExists(atPath: path.path) else { return (nil, "") }
        let data = try Data(contentsOf: path)
        guard let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return (data, text)
    }
}

/// How this Mac's sshd lets people log in, as it tells a client that hasn't tried anything yet: no admin
/// rights, no login attempted, no ssh config, keys or agent of the user's used. Loopback's answer: a
/// `Match Address` block could differ for the network.
public enum SSHLoginMethods {
    /// nil: unknown (no answer, or an sshd that lets in with no authentication at all).
    public static func local(port: Int = 22) -> Set<String>? {
        let args = ["-F", "/dev/null", "-o", "BatchMode=yes", "-o", "PreferredAuthentications=none", "-o", "PubkeyAuthentication=no",
                    "-o", "IdentityAgent=none",
                    "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "GlobalKnownHostsFile=/dev/null",
                    "-o", "ConnectTimeout=3", "-o", "LogLevel=ERROR", "-p", String(port), "-l", NSUserName(), "127.0.0.1", "true"]
        guard let r = try? ChildProcess.run("/usr/bin/ssh", args, errors: .separate, timeout: 5) else { return nil }
        return parse(String(decoding: r.err, as: UTF8.self))
    }

    /// "user@host: Permission denied (publickey,password,keyboard-interactive)."
    static func parse(_ text: String) -> Set<String>? {
        guard let r = text.range(of: "Permission denied (", options: .backwards),
              let end = text[r.upperBound...].firstIndex(of: ")") else { return nil }
        return Set(text[r.upperBound..<end].split(separator: ",").map(String.init))
    }

    /// The account password works (macOS asks for it through keyboard-interactive too).
    public static func takesPasswords(_ methods: Set<String>) -> Bool {
        methods.contains("password") || methods.contains("keyboard-interactive")
    }

    /// Keys only, read before macOS's own `100-macos.conf` (sshd keeps the first value it finds). launchd starts
    /// sshd per connection, so the next one reads it.
    public static let keysOnlyFile = "/etc/ssh/sshd_config.d/050-keys-only.conf"
    public static let keysOnlyCommand = "printf 'PasswordAuthentication no\\nKbdInteractiveAuthentication no\\n' | sudo tee "
        + keysOnlyFile + " >/dev/null"
}

/// sshd's host keys: what an iPhone pins for each machine (no trust on first use).
public enum SSHHostKeys {
    /// "type base64" of each key sshd here offers (`/etc/ssh/ssh_host_*_key.pub`, readable by everyone).
    public static func local(dir: String = "/etc/ssh") -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.filter { $0.hasPrefix("ssh_host_") && $0.hasSuffix("_key.pub") }.sorted().compactMap { name in
            guard let text = try? String(contentsOfFile: dir + "/" + name, encoding: .utf8) else { return nil }
            let parts = text.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { return nil }
            let key = parts[0] + " " + parts[1]
            return fingerprint(String(key)) == nil ? nil : String(key)
        }
    }

    /// OpenSSH's "SHA256:…" for "type base64 [comment]" (`SSHFingerprint`).
    public static func fingerprint(_ key: String) -> String? { SSHFingerprint.of(key) }
}

extension RemoteHost {
    /// The HostName ssh really goes to (`ssh -G`), without the known_hosts lookups of `resolved`; nil for a
    /// host reached through a jump or proxy (the Mac's way there isn't that address).
    public func hostName(environment: [String: String]) -> String? {
        guard via == nil || via?.isEmpty == true,
              let out = try? ChildProcess.run("/usr/bin/ssh", ["-G"] + sshOptions + ["--", target], environment: environment, timeout: 5),
              out.status == 0 else { return nil }
        return Self.directHostName(String(decoding: out.out, as: UTF8.self))
    }

    /// `ssh -G` output's HostName, unless a ProxyJump or ProxyCommand stands in between.
    static func directHostName(_ config: String) -> String? {
        var name: String?
        for line in config.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "proxyjump", "proxycommand": if parts[1] != "none" { return nil }
            case "hostname": name = name ?? parts[1]
            default: break
            }
        }
        return name?.isEmpty == false ? name : nil
    }

    /// Where ssh really goes for this host (its config's HostName, User and Port), for a phone that has no
    /// ssh config, and the fingerprints this Mac's known_hosts has for it; nil when ssh can't say.
    public func resolved(environment: [String: String]) -> (address: String, user: String?, port: Int, known: Set<String>)? {
        guard via == nil || via?.isEmpty == true,
              let out = try? ChildProcess.run("/usr/bin/ssh", ["-G"] + sshOptions + ["--", target], environment: environment, timeout: 5),
              out.status == 0 else { return nil }
        var fields: [String: String] = [:]
        for line in String(decoding: out.out, as: UTF8.self).split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            if parts.count == 2, fields[String(parts[0])] == nil { fields[String(parts[0])] = String(parts[1]) }
        }
        guard let address = fields["hostname"], !address.isEmpty else { return nil }
        let port = Int(fields["port"] ?? "") ?? 22
        let name = fields["hostkeyalias"].flatMap { $0 == "none" ? nil : $0 } ?? address
        let lookup = port == 22 ? name : "[\(name)]:\(port)"
        let home = environment["HOME"] ?? NSHomeDirectory()
        // Keys ssh doesn't check (StrictHostKeyChecking no) prove nothing: none are known then.
        guard fields["stricthostkeychecking"] != "false", fields["stricthostkeychecking"] != "no" else {
            return (address, fields["user"], port, [])
        }
        let listed = [fields["userknownhostsfile"] ?? "~/.ssh/known_hosts", fields["globalknownhostsfile"] ?? "/etc/ssh/ssh_known_hosts"]
        let files = listed.flatMap { $0.split(separator: " ") }.map {
            $0.hasPrefix("~/") ? home + $0.dropFirst(1) : String($0)
        }.filter { $0 != "/dev/null" }
        var known = Set<String>()
        for file in files where FileManager.default.fileExists(atPath: file) {
            guard let out = try? ChildProcess.run("/usr/bin/ssh-keygen", ["-F", lookup, "-f", file], timeout: 5) else { continue }
            for line in String(decoding: out.out, as: UTF8.self).split(separator: "\n") where !line.hasPrefix("#") {
                let parts = line.split(separator: " ")
                if parts.count >= 3, let f = SSHHostKeys.fingerprint(parts[1] + " " + parts[2]) { known.insert(f) }
            }
        }
        return (address, fields["user"], port, known)
    }
}

/// This machine's IP addresses, tailnet ones first (`AuthorizedKeys.tailnet`), loopback and link-local left out.
public enum NetworkAddresses {
    public static func local() -> (tailnet: [String], lan: [String]) {
        var tailnet: [String] = [], lan: [String] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return ([], []) }
        defer { freeifaddrs(list) }
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let a = p {
            defer { p = a.pointee.ifa_next }
            // Loopback and link-local fall through both checks below.
            guard let sa = a.pointee.ifa_addr else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let family = Int32(sa.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            let len = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            if isTailnet(ip) { tailnet.append(ip) } else if isPrivate(ip) { lan.append(ip) }
        }
        return (tailnet, lan)
    }

    public static func isTailnet(_ ip: String) -> Bool {
        if ip.lowercased().hasPrefix("fd7a:115c:a1e0:") { return true }
        let o = ip.split(separator: ".").compactMap { Int($0) }
        return o.count == 4 && o[0] == 100 && (64...127).contains(o[1])
    }

    public static func isPrivate(_ ip: String) -> Bool {
        let o = ip.split(separator: ".").compactMap { Int($0) }
        if o.count == 4 { return o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168) }
        let l = ip.lowercased()
        return l.hasPrefix("fc") || l.hasPrefix("fd")
    }
}
