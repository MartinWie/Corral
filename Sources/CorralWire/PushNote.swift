import Foundation

/// A notification for an iPhone, as it is inside the seal.
public struct PushNote: Codable, Equatable, Sendable {
    public var title: String
    public var subtitle = ""
    public var body: String
    /// Where a tap leads: a session on `machine` (`PairingInfo.Machine.thisMac` or a host's id) …
    public var machine: String?
    public var session: UUID?
    /// … or a bot's chat, which the Mac has.
    public var room: UUID?
    public var thread: UUID?
    /// Who wrote it: the phone shows its picture.
    public var bot: UUID?
    public var date: Date
    /// A newer one with the same takes its place on the phone.
    public var collapse: String

    public init(title: String, subtitle: String = "", body: String, machine: String? = nil, session: UUID? = nil,
                room: UUID? = nil, thread: UUID? = nil, bot: UUID? = nil, date: Date = Date(), about: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.machine = machine
        self.session = session
        self.room = room
        self.thread = thread
        self.bot = bot
        self.date = date
        collapse = about ?? (thread ?? room ?? session ?? UUID()).uuidString
    }

    /// What is on the phone's screen when it needs no banner.
    public var topic: String { (thread ?? room ?? session)?.uuidString ?? collapse }

    /// A bot's notes in one chat: others there don't replace them.
    public static func about(bot: UUID, room: UUID, thread: UUID?) -> String { "\((thread ?? room).uuidString).\(bot.uuidString.prefix(8))" }

    /// Tells what it says from another note's.
    public var mark: String { String(SHA256Digest.hex(Array(body.utf8)).prefix(16)) }

    static let maxTitle = 120, maxBody = 600

    /// Cut to what fits, sealed for the phone with `key`.
    public func sealed(_ key: Data) -> String? {
        func cut(_ s: String, _ n: Int) -> String { s.count > n ? s.prefix(n - 1) + "…" : s }
        var note = self
        note.title = cut(title, Self.maxTitle)
        note.subtitle = cut(subtitle, Self.maxTitle)
        var most = Self.maxBody
        while most > 20 {
            note.body = cut(body, most)
            if let data = try? Self.encoder.encode(note), data.count <= PushSeal.maxText { return PushSeal.seal(data, key: key) }
            most /= 2
        }
        return nil
    }

    static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        return e
    }

    #if canImport(CryptoKit)
    public static func open(_ sealed: String, key: Data) -> PushNote? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return PushSeal.open(sealed, key: key).flatMap { try? d.decode(PushNote.self, from: $0) }
    }
    #endif
}

/// Where a phone's notes go: Apple's address for the app on it, and the key it made.
public struct PushTarget: Codable, Equatable, Sendable {
    public var token: String
    /// From a build signed for development.
    public var sandbox: Bool
    public var key: Data

    public init(token: String, sandbox: Bool, key: Data) {
        self.token = token
        self.sandbox = sandbox
        self.key = key
    }

    public var wire: [String: Any] { ["token": token, "sandbox": sandbox, "key": key.base64EncodedString()] }

    /// nil: not one, or a token the relay would refuse.
    public init?(wire w: [String: Any]) {
        guard let token = w["token"] as? String, (64...200).contains(token.count), token.count % 2 == 0,
              token.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
              let key = (w["key"] as? String).flatMap({ Data(base64Encoded: $0) }), key.count == PushSeal.keySize else { return nil }
        self.init(token: token, sandbox: w["sandbox"] as? Bool == true, key: key)
    }
}
