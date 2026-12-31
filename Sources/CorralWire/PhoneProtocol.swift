import Foundation

/// An iPhone's public key: P-256 from its Secure Enclave, as OpenSSH writes it. Only this ever moves
/// between the devices; the private key can't leave the phone.
public struct PhoneKey: Codable, Equatable, Hashable, Sendable {
    public static let type = "ecdsa-sha2-nistp256"
    /// The SSH wire form: string type, string "nistp256", string point (65 bytes, uncompressed).
    public let blob: Data

    /// From the uncompressed point (0x04 | x | y). Only the shape is checked here; the Mac checks the
    /// curve with CryptoKit before pairing.
    public init?(point: Data) {
        guard point.count == 65, point.first == 0x04 else { return nil }
        blob = Self.string(Data(Self.type.utf8)) + Self.string(Data("nistp256".utf8)) + Self.string(point)
    }

    /// "ecdsa-sha2-nistp256 AAAA…" (a comment after it is ignored); nil for anything else.
    public init?(openSSH: String) {
        let parts = openSSH.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, parts[0] == Self.type, let data = Data(base64Encoded: String(parts[1])),
              let point = Self.point(in: data) else { return nil }
        self.init(point: point)
        guard blob == data else { return nil }
    }

    public var point: Data { Self.point(in: blob) ?? Data() }
    public var openSSH: String { Self.type + " " + blob.base64EncodedString() }

    /// Six words from the key's SHA-256 (~77 bits): both screens show them to confirm the same key.
    public var words: [String] {
        var n = Array(SHA256Digest.hash(Array(blob)).prefix(10))
        var out: [String] = []
        for _ in 0..<6 {
            // n /= 7776, keeping the remainder.
            var rest = 0
            for i in n.indices {
                let v = rest << 8 | Int(n[i])
                n[i] = UInt8(v / 7776)
                rest = v % 7776
            }
            out.append(String(PhoneWords.all[rest]))
        }
        return out
    }

    public init(from decoder: Decoder) throws {
        let s = try decoder.singleValueContainer().decode(String.self)
        guard let k = PhoneKey(openSSH: s) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a P-256 key"))
        }
        self = k
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(openSSH)
    }

    static func string(_ d: Data) -> Data {
        var length = UInt32(d.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + d
    }

    /// The point, when `blob` is exactly type, curve and a 65-byte point.
    static func point(in blob: Data) -> Data? {
        var at = blob.startIndex
        func next() -> Data? {
            guard blob.endIndex - at >= 4 else { return nil }
            let n = blob[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
            guard n <= blob.endIndex - at - 4 else { return nil }
            defer { at += 4 + n }
            return Data(blob[(at + 4)..<(at + 4 + n)])
        }
        guard next() == Data(type.utf8), next() == Data("nistp256".utf8), let p = next(), at == blob.endIndex,
              p.count == 65, p.first == 0x04 else { return nil }
        return p
    }
}

public enum Base64URL {
    public static func encode(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decode<S: StringProtocol>(_ s: S) -> Data? {
        var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        return Data(base64Encoded: b64)
    }
}

/// What the iPhone shows as a QR for the Mac to read: `corral-phone:1:<point, base64url>:<name, percent-encoded>`.
public enum PhoneQR {
    public static let prefix = "corral-phone:1:"
    static let maxName = 32

    /// `person`: what its user calls themselves, for the Mac's user to confirm.
    public static func encode(point: Data, name: String, person: String = "") -> String {
        func part(_ s: String) -> String { String(s.prefix(maxName)).addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        return prefix + Base64URL.encode(point) + ":" + part(name) + (person.isEmpty ? "" : ":" + part(person))
    }

    public static func decode(_ text: String) -> (key: PhoneKey, name: String, person: String)? {
        guard text.hasPrefix(prefix) else { return nil }
        let parts = text.dropFirst(prefix.count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return nil }
        guard let point = Base64URL.decode(parts[0]), let key = PhoneKey(point: point) else { return nil }
        func clean(_ s: Substring) -> String { cleanName(String(s).removingPercentEncoding ?? "") }
        return (key, clean(parts[1]), parts.count > 2 ? clean(parts[2]) : "")
    }

    /// The phone picks its name and the Mac shows it in the word check: no control or format characters
    /// (bidi overrides), short.
    static func cleanName(_ raw: String) -> String {
        let kept = raw.unicodeScalars.filter { u in
            let c = u.properties.generalCategory
            return c != .control && c != .format && c != .lineSeparator && c != .paragraphSeparator
        }
        return String(String(String.UnicodeScalarView(kept)).prefix(maxName)).trimmingCharacters(in: .whitespaces)
    }
}

/// What an iPhone shows when the server it reached can't serve it yet (it keeps running across updates).
public enum OutdatedServer {
    public static let mac = "Corral’s background server on this Mac is from an earlier version. On the Mac, restart it in Settings › Sessions › Background sessions."
    public static func server(_ name: String?) -> String {
        "Corral’s server on \(name ?? "this server") is from an earlier version. On your Mac, update or restart it in Settings › Servers."
    }
}

/// What the Mac shows as a QR for the iPhone after pairing: the machines it may reach, all public.
/// `corral-pair:1:<base64url JSON>`; the phone refuses any host key not listed for a machine.
public struct PairingInfo: Codable, Equatable, Sendable {
    public struct Machine: Codable, Equatable, Sendable {
        /// The Mac that made the code (every Mac calls itself this).
        public static let thisMac = "mac"
        /// `thisMac` or the host's id.
        public var id: String
        public var isMac: Bool { id == Self.thisMac }
        public var name: String
        public var user: String
        public var port: Int
        /// Addresses to try, in order (tailnet first).
        public var addresses: [String]
        /// "SHA256:…" of each host key.
        public var hostKeys: [String]

        public init(id: String, name: String, user: String, port: Int, addresses: [String], hostKeys: [String]) {
            self.id = id
            self.name = name
            self.user = user
            self.port = port
            self.addresses = addresses
            self.hostKeys = hostKeys
        }
    }

    public var phone: UUID
    public var machines: [Machine]

    public init(phone: UUID, machines: [Machine]) {
        self.phone = phone
        self.machines = machines
    }

    public static let prefix = "corral-pair:1:"

    public var qr: String {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return Self.prefix + Base64URL.encode((try? e.encode(self)) ?? Data())
    }

    public init?(qr: String) {
        guard qr.hasPrefix(Self.prefix) else { return nil }
        guard let data = Base64URL.decode(qr.dropFirst(Self.prefix.count)),
              let info = try? JSONDecoder().decode(PairingInfo.self, from: data) else { return nil }
        self = info
    }
}

public enum SSHFingerprint {
    /// OpenSSH's "SHA256:…" for "type base64 [comment]"; nil when the blob doesn't name that type.
    public static func of(_ key: String) -> String? {
        let parts = key.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, parts[0].count < 64, let blob = Data(base64Encoded: String(parts[1])), blob.count >= 4 else { return nil }
        let n = blob.prefix(4).reduce(0) { $0 << 8 | Int($1) }
        guard n == parts[0].utf8.count, blob.count >= 4 + n, blob.dropFirst(4).prefix(n) == Data(parts[0].utf8) else { return nil }
        let digest = Data(SHA256Digest.hash(Array(blob))).base64EncodedString().replacingOccurrences(of: "=", with: "")
        return "SHA256:" + digest
    }
}
