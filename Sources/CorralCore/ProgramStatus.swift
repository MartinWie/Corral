import Foundation

/// OSC 7501 (Program Status Protocol 0.4): programs without Corral hooks report working, blocked, done
/// or error. The session server reads the reports from a session's output, keeps its records and
/// forwards the most urgent one as a hook line (`event`).
public enum ProgramStatus {
    public static let event = "ProgramStatus"
    public static let states: Set<String> = ["idle", "working", "done", "blocked", "error", "clear"]
    public static let kinds: Set<String> = ["permission", "question", "auth"]
    /// The reply to `OSC 7501 ; ?`: supported, with the default states and kinds.
    public static let reply = Data("\u{1b}]7501;?\u{1b}\\".utf8)
    public static let maxSequence = 4096

    public struct Report: Equatable, Sendable {
        public var state: String
        public var id: [String] = []
        public var kind: String?
        public var msg: String?
    }

    public enum Parsed: Equatable, Sendable { case query, report(Report) }

    /// `body` is what follows `7501;` up to the terminator. Nil: ignored or discarded.
    public static func parse(_ body: Data) -> Parsed? {
        guard body.count + 7 <= maxSequence, let text = String(data: body, encoding: .utf8) else { return nil }
        if text == "?" { return .query }
        var pairs: [String: String] = [:]
        for part in text.split(separator: ":", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces)
            let value = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.utf8.allSatisfy({ (0x61...0x7A).contains($0) }) else { continue }
            guard key.utf8.count <= 16 else { return nil }
            guard value.unicodeScalars.allSatisfy(isValueChar) else { continue }
            pairs[key] = value
        }
        guard let state = pairs["state"], states.contains(state) else { return nil }
        var report = Report(state: state)
        if let id = pairs["id"] {
            let segments = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard id.utf8.count <= 128, segments.count <= 8,
                  segments.allSatisfy({ (1...32).contains($0.utf8.count) && $0.unicodeScalars.allSatisfy(isNameChar) }) else { return nil }
            report.id = segments
        }
        if let msg = pairs["msg"] {
            guard msg.utf8.count <= 2732, let decoded = decode(msg, max: 2048) else { return nil }
            report.msg = decoded.isEmpty ? nil : decoded
        }
        // Not shown, but a bad title discards the report.
        if let title = pairs["title"] {
            guard title.utf8.count <= 256, decode(title, max: 192) != nil else { return nil }
        }
        if state == "blocked", let kind = pairs["kind"], kinds.contains(kind) { report.kind = kind }
        return .report(report)
    }

    private static func isValueChar(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "A"..."Z", "a"..."z", "0"..."9", "_", ".", ",", "+", "/", "=", "-": return true
        default: return false
        }
    }

    private static func isNameChar(_ c: Unicode.Scalar) -> Bool {
        switch c {
        case "A"..."Z", "a"..."z", "0"..."9", "_", ".", "+", "-": return true
        default: return false
        }
    }

    /// Base64 (padding optional) of one line of UTF-8; nil with a control character in it. Invisible
    /// formatting (bidi overrides, zero-width) is dropped: the text shows outside the grid.
    static func decode(_ b64: String, max: Int) -> String? {
        var padded = b64
        if padded.count % 4 != 0 { padded += String(repeating: "=", count: 4 - padded.count % 4) }
        guard let data = Data(base64Encoded: padded), data.count <= max, let s = String(data: data, encoding: .utf8) else { return nil }
        guard !s.unicodeScalars.contains(where: { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) }) else { return nil }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.properties.generalCategory != .format }))
    }

    /// A session's records (one per id); `current` is the one a session shows.
    public struct Records: Sendable {
        private var records: [[String]: (report: Report, at: Int)] = [:]
        private var clock = 0
        public static let cap = 256

        public init() {}

        public var isEmpty: Bool { records.isEmpty }
        public var count: Int { records.count }

        public mutating func apply(_ r: Report) {
            if r.state == "clear" {
                records = records.filter { !$0.key.starts(with: r.id) }
                return
            }
            clock += 1
            if records[r.id] == nil, records.count >= Self.cap,
               let oldest = records.min(by: { $0.value.at < $1.value.at })?.key {
                records[oldest] = nil
            }
            records[r.id] = (r, clock)
        }

        /// A new shell prompt (OSC 133 A) or the process gone: nothing works or waits any more.
        public mutating func promptShown() {
            records = records.filter { !["working", "blocked"].contains($0.value.report.state) }
        }

        /// Blocked before error before working before done before idle; the latest among equals.
        public var current: Report? {
            let rank = ["blocked": 4, "error": 3, "working": 2, "done": 1, "idle": 0]
            return records.values.max { a, b in
                let (ra, rb) = (rank[a.report.state] ?? 0, rank[b.report.state] ?? 0)
                return ra != rb ? ra < rb : a.at < b.at
            }?.report
        }
    }

    /// The hook line the server forwards for a session (agent "shell": it says nothing about which).
    public static func hookLine(session: UUID, _ r: Report?) -> Data? {
        var payload: [String: Any] = ["status": r?.state ?? "idle"]
        if let kind = r?.kind { payload["notification_type"] = kind }
        if let msg = r?.msg { payload["message"] = msg }
        return HookWire.encode(surface: session.uuidString, agent: AgentKind.shell.rawValue, event: event, payload: payload)
    }
}
