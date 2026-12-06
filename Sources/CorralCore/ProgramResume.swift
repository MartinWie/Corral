import Foundation

/// OSC 7577 (Program Resume Protocol 0.6): a program in a session tells how to start it again after a
/// restart. Reports are signed with the session's token (`OSC7577_TOKEN`, set for its first process;
/// agent launches drop it); the session server checks them and forwards accepted ones (`event`).
public enum ProgramResume {
    public static let event = "ProgramResume"
    public static let tokenVariable = "OSC7577_TOKEN"
    /// How far a report's `time` may be from the clock.
    public static let window: TimeInterval = 60
    public static let maxArgs = 256

    public struct Command: Codable, Equatable, Sendable {
        public var argv: [String]
        public var cwd: String?
        public init(argv: [String], cwd: String? = nil) {
            self.argv = argv
            self.cwd = cwd
        }

        /// The program's name ("nvim" for /opt/homebrew/bin/nvim), what trust rules name.
        public var program: String { (argv.first.map { ($0 as NSString).lastPathComponent }) ?? "" }
    }

    public enum Outcome: Equatable, Sendable {
        /// No effect: a bad mac or time, or not a whole report.
        case ignored
        /// Signed and on time, but refused: the owner's records go (nil: no usable pid).
        case rejected(pid: Int32?)
        case set(pid: Int32, time: Int, Command)
        case clear(pid: Int32, time: Int)
    }

    /// A fresh token: 32 characters of `[A-Za-z0-9_-]` from the system's CSPRNG.
    public static func makeToken() -> String {
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var rng = SystemRandomNumberGenerator()
        return String((0..<32).map { _ in chars[Int(rng.next() % UInt64(chars.count))] })
    }

    /// `body` is what follows `7577;`. `last`: the time of the owner's last accepted report.
    public static func parse(_ body: [UInt8], token: String, now: Date = Date(), last: (Int32) -> Int? = { _ in nil }) -> Outcome {
        let marker = Array(":mac=".utf8)
        guard body.count > marker.count + 64 else { return .ignored }
        let macStart = body.count - 64
        guard Array(body[(macStart - marker.count)..<macStart]) == marker else { return .ignored }
        let mac = body[macStart...]
        guard mac.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) }) else { return .ignored }
        let signed = Array(body[..<(macStart - marker.count)])
        var input = signed
        input.append(0x3A)
        input.append(contentsOf: Array(token.utf8))
        let expected = Array(SHA256Digest.hex(input).utf8)
        // Same time for every mismatch.
        var diff: UInt8 = 0
        for (a, b) in zip(expected, mac) { diff |= a ^ b }
        guard diff == 0 else { return .ignored }
        guard let text = String(bytes: signed, encoding: .utf8) else { return .ignored }

        var pairs: [String: String] = [:]
        var malformed = false, repeated = false
        for part in text.split(separator: ":", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { malformed = true; continue }
            let key = String(part[..<eq]), value = String(part[part.index(after: eq)...])
            guard !key.isEmpty, key.utf8.allSatisfy({ (0x61...0x7A).contains($0) }),
                  value.unicodeScalars.allSatisfy(isValueChar) else { malformed = true; continue }
            if pairs[key] != nil { repeated = true }
            pairs[key] = value
        }
        // Time first: a stale or replayed report is ignored, never rejected.
        guard let rawTime = pairs["time"], let time = number(rawTime), abs(Double(time) - now.timeIntervalSince1970) <= window else {
            return .ignored
        }
        let pid = pairs["pid"].flatMap(number).flatMap { Int32(exactly: $0) }
        if let pid, let previous = last(pid), time < previous { return .ignored }
        guard let pid, !malformed, !repeated else { return .rejected(pid: pid) }
        let known: Set = ["pid", "time", "argv", "cwd", "clear", "need"]
        if let need = pairs["need"], !need.split(separator: ",", omittingEmptySubsequences: false).allSatisfy({ known.contains(String($0)) }) {
            return .rejected(pid: pid)
        }
        switch (pairs["argv"], pairs["clear"]) {
        case (nil, "1"?): return .clear(pid: pid, time: time)
        case (let argv?, nil):
            let parts = argv.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            guard parts.count <= maxArgs else { return .rejected(pid: pid) }
            var args: [String] = []
            for p in parts {
                guard let s = decode(p) else { return .rejected(pid: pid) }
                args.append(s)
            }
            guard let first = args.first, isProgram(first) else { return .rejected(pid: pid) }
            var cwd: String?
            if let raw = pairs["cwd"] {
                guard let dir = decode(raw), dir.hasPrefix("/") else { return .rejected(pid: pid) }
                cwd = dir
            }
            return .set(pid: pid, time: time, Command(argv: args, cwd: cwd))
        default:
            return .rejected(pid: pid)
        }
    }

    /// A bare command name (looked up on PATH) or an absolute path. Without `=`: `env` would take it
    /// for a variable.
    static func isProgram(_ s: String) -> Bool {
        guard !s.isEmpty, !s.contains("=") else { return false }
        return s.hasPrefix("/") || (!s.hasPrefix("-") && !s.contains("/"))
    }

    private static func number(_ s: String) -> Int? {
        guard let f = s.utf8.first, (0x31...0x39).contains(f), s.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return Int(s)
    }

    private static func isValueChar(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "A"..."Z", "a"..."z", "0"..."9", "_", ".", ",", "+", "/", "=", "-": return true
        default: return false
        }
    }

    /// Base64 with optional (but correct) padding, UTF-8 without control characters.
    static func decode(_ b64: String) -> String? {
        let bare = b64.replacingOccurrences(of: "=", with: "")
        let pad = b64.count - bare.count
        guard !b64.dropLast(pad).contains("="), pad == 0 || (b64.count % 4 == 0 && pad <= 2) else { return nil }
        let padded = bare + String(repeating: "=", count: (4 - bare.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), let s = String(data: data, encoding: .utf8) else { return nil }
        guard !s.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else { return nil }
        return s
    }

    /// The hook line the server forwards (agent "shell": a program, not an agent integration).
    public static func hookLine(session: UUID, _ command: Command?) -> Data? {
        var payload: [String: Any] = [:]
        if let command {
            payload["argv"] = command.argv
            if let cwd = command.cwd { payload["cwd"] = cwd }
        } else {
            payload["clear"] = true
        }
        return HookWire.encode(surface: session.uuidString, agent: AgentKind.shell.rawValue, event: event, payload: payload)
    }

    /// What a POSIX shell types to run `command` again: every argument quoted as data, run through
    /// env so no alias, function or builtin of the same name stands in for the program.
    public static func line(_ command: Command) -> String {
        (["/usr/bin/env", "--"] + command.argv.map(shellQuote)).joined(separator: " ")
    }
}
