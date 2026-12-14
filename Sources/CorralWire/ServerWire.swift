import Foundation

/// The session server's wire format, the same over every byte stream (the local socket now, SSH stdio
/// and the iOS app later): frames of `u32 length (big endian) | u8 kind | payload`. Control messages
/// are JSON; terminal bytes travel in binary frames and never pass through JSON.
public enum ServerWire {
    /// Raised by both sides on `hello`; a client talks to a server of the same major.
    public static let version = 1
    /// Reads a socket's handler does before it yields (its source fires again).
    public static let readsPerWakeup = 4
    /// A host pane's `--env` values as JSON, for `attach --terminal` to put in its spawn (kept out of argv).
    public static let spawnEnvVariable = "CORRAL_SPAWN_ENV"

    /// The server's hook socket next to its socket (`server.sock` → `server-hooks.sock`): what its
    /// sessions get as CORRAL_SOCKET, so their hooks reach it also while no app runs.
    public static func hookPath(forSocket socket: String) -> String {
        let s = socket as NSString
        return (s.deletingLastPathComponent as NSString)
            .appendingPathComponent((s.lastPathComponent as NSString).deletingPathExtension + "-hooks.sock")
    }

    /// Where `corral` on a host asks (relayed to the app subscribed to that server).
    public static func controlPath(forSocket socket: String) -> String {
        let s = socket as NSString
        return (s.deletingLastPathComponent as NSString)
            .appendingPathComponent((s.lastPathComponent as NSString).deletingPathExtension + "-control.sock")
    }
    /// No frame is larger (a snapshot comes in several).
    public static let maxFrame = 4 << 20
    /// What `corral-server stdio` writes before its first frame: over SSH, rc files may print before it
    /// runs, and the client skips everything up to here.
    public static let stdioMarker = Data("\u{0}CORRAL-STDIO-1\u{0}".utf8)

    public enum Kind: UInt8, Sendable {
        /// A JSON object: `{"t": type, ...}`, replies carry the request's `id`.
        case json = 1
        /// Server → client: session id (16 bytes) | sequence number (u64) | terminal output.
        case output = 2
        /// Client → server: session id (16 bytes) | keyboard bytes.
        case input = 3
    }

    public struct Frame: Equatable, Sendable {
        public var kind: Kind
        public var payload: Data

        public init(kind: Kind, payload: Data) {
            self.kind = kind
            self.payload = payload
        }
    }

    public struct WireError: Error, Equatable {
        public var message: String
    }

    public static func frame(_ kind: Kind, _ payload: Data) -> Data {
        var out = Data(capacity: 5 + payload.count)
        var length = UInt32(payload.count + 1).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(kind.rawValue)
        out.append(payload)
        return out
    }

    public static func json(_ object: [String: Any]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return frame(.json, body)
    }

    /// Written into one buffer: this runs for every read of every session's terminal.
    public static func output(session: UUID, seq: UInt64, bytes: Data) -> Data {
        var out = Data(capacity: 5 + 24 + bytes.count)
        var length = UInt32(1 + 24 + bytes.count).bigEndian
        withUnsafeBytes(of: &length) { out.append(contentsOf: $0) }
        out.append(Kind.output.rawValue)
        out.append(uuidBytes(session))
        var s = seq.bigEndian
        withUnsafeBytes(of: &s) { out.append(contentsOf: $0) }
        out.append(bytes)
        return out
    }

    public static func input(session: UUID, bytes: Data) -> Data {
        frame(.input, uuidBytes(session) + bytes)
    }

    public static func parseJSON(_ payload: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
    }

    public static func parseOutput(_ payload: Data) -> (session: UUID, seq: UInt64, bytes: Data)? {
        guard payload.count >= 24, let id = uuid(payload.prefix(16)) else { return nil }
        let seq = payload.dropFirst(16).prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (id, seq, Data(payload.dropFirst(24)))
    }

    public static func parseInput(_ payload: Data) -> (session: UUID, bytes: Data)? {
        guard payload.count >= 16, let id = uuid(payload.prefix(16)) else { return nil }
        return (id, Data(payload.dropFirst(16)))
    }

    public static func uuidBytes(_ id: UUID) -> Data {
        var u = id.uuid
        return withUnsafeBytes(of: &u) { Data($0) }
    }

    public static func uuid(_ bytes: Data) -> UUID? {
        guard bytes.count == 16 else { return nil }
        let b = Array(bytes)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Splits a byte stream into frames as it arrives, in any chunking.
    public struct Decoder {
        private var buffer = Data()

        public init() {}

        /// The frames now complete; throws on a malformed stream (the connection is then dropped).
        public mutating func feed(_ data: Data) throws -> [Frame] {
            buffer.append(data)
            var frames: [Frame] = []
            // Read through with an offset, drop what was read once: removing frame by frame moved the rest each time.
            var at = buffer.startIndex
            defer { if at > buffer.startIndex { buffer = at == buffer.endIndex ? Data() : Data(buffer[at...]) } }
            while buffer.endIndex - at >= 4 {
                let length = buffer[at..<(at + 4)].reduce(0) { $0 << 8 | Int($1) }
                guard length >= 1, length <= ServerWire.maxFrame + 1 else { throw WireError(message: "bad frame length \(length)") }
                guard buffer.endIndex - at >= 4 + length else { break }
                guard let kind = Kind(rawValue: buffer[at + 4]) else { throw WireError(message: "unknown frame kind") }
                frames.append(Frame(kind: kind, payload: Data(buffer[(at + 5)..<(at + 4 + length)])))
                at += 4 + length
            }
            return frames
        }
    }
}
