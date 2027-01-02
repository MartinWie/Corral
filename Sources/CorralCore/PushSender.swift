import Foundation

/// The relay that hands notes to Apple (relay/): notes go there sealed.
public enum PushRelay {
    /// Corral's own; nil while there is none.
    public static let standard: URL? = nil

    /// A relay the user typed: https, or this machine itself.
    public static func url(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var c = URLComponents(string: text.contains("://") ? text : "https://" + text), let host = c.host, !host.isEmpty else { return nil }
        c.scheme = c.scheme?.lowercased()
        guard c.scheme == "https" || c.scheme == "http" && ["localhost", "127.0.0.1"].contains(host.lowercased()), c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil else { return nil }
        return c.url
    }
}

/// Settings › Notifications › iPhone. Off until the user turns it on.
public struct PushSettings: Codable, Equatable, Sendable {
    public var on = false
    /// The user's own relay; empty: `PushRelay.standard`.
    public var relay = ""
    /// Permission requests and questions.
    public var needs = true
    /// Finished turns, errors and long commands.
    public var finished = false
    /// What bots write.
    public var bots = true
    /// The command, question or message; off: only whose it is.
    public var details = true
    /// Also while the user is at the Mac.
    public var always = false

    public init() {}

    public var url: URL? { relay.isEmpty ? PushRelay.standard : PushRelay.url(relay) }

    enum CodingKeys: String, CodingKey { case on, relay, needs, finished, bots, details, always }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func flag(_ key: CodingKeys, _ standard: Bool) -> Bool { (try? c.decodeIfPresent(Bool.self, forKey: key)) ?? standard }
        on = flag(.on, false)
        relay = (try? c.decodeIfPresent(String.self, forKey: .relay)) ?? ""
        needs = flag(.needs, true)
        finished = flag(.finished, false)
        bots = flag(.bots, true)
        details = flag(.details, true)
        always = flag(.always, false)
    }

    public func wants(_ kind: NotificationKind) -> Bool {
        switch kind {
        case .permission, .question: needs
        case .finished, .failed, .command: finished
        }
    }
}

/// Sends notes through the relay, on this Mac and on servers. `curl` does it: Linux servers have no other TLS here.
public struct PushSender: Sendable {
    public enum Outcome: Equatable, Sendable {
        case sent
        /// The app is gone from the phone, or has another token by now.
        case gone
        case failed(String)
    }

    /// The HTTP status, or why there is none.
    public var post: @Sendable (URL, Data) async -> Result<Int, Failure>
    /// Before each further try.
    public var pauses: [TimeInterval] = [5, 30]

    public struct Failure: Error, Equatable, Sendable {
        public var text: String
        public init(_ text: String) { self.text = text }
    }

    public init(post: @escaping @Sendable (URL, Data) async -> Result<Int, Failure> = PushSender.curl) { self.post = post }

    public func send(_ note: PushNote, to target: PushTarget, relay: URL, sound: Bool) async -> Outcome {
        guard let sealed = note.sealed(target.key),
              let body = try? JSONSerialization.data(withJSONObject: ["token": target.token, "sandbox": target.sandbox, "sealed": sealed,
                                                                      "collapse": PushSeal.mark(note.collapse, key: target.key), "sound": sound] as [String: Any]) else { return .failed("The note couldn’t be sealed.") }
        let url = relay.appendingPathComponent("v1/push")
        var why = ""
        for pause in [0] + pauses {
            if pause > 0 {
                try? await Task.sleep(nanoseconds: UInt64(pause * 1e9))
                if Task.isCancelled { break }
            }
            switch await post(url, body) {
            case .success(200): return .sent
            case .success(410): return .gone
            case .success(429): why = "The relay takes no more notes for now."
            case .success(let s) where s >= 500: why = "The relay couldn’t pass it on (\(s))."
            // Asking again changes nothing.
            case .success(let s): return .failed("The relay refused it (\(s)).")
            case .failure(let f): why = f.text
            }
        }
        return .failed(why)
    }

    static let curlPaths = ["/usr/bin/curl", "/bin/curl", "/usr/local/bin/curl"]
    /// Without it a server can't send.
    public static var canSend: Bool { curlPaths.contains(where: FileManager.default.isExecutableFile) }

    @Sendable public static func curl(_ url: URL, _ body: Data) async -> Result<Int, Failure> {
        guard let curl = curlPaths.first(where: FileManager.default.isExecutableFile) else { return .failure(Failure("curl isn’t installed there.")) }
        // The token goes in on stdin: arguments are for all to see. -q: no ~/.curlrc.
        let r = await Subprocess.run([curl, "-q", "-sS", "--proto", "=http,https", "--max-time", "20", "-H", "content-type: application/json",
                                      "--data-binary", "@-", "-o", "/dev/null", "-w", "%{http_code}", url.absoluteString],
                                     environment: proxies, timeout: 25, stdin: body)
        if r.status == 0, let status = Int(String(decoding: r.out, as: UTF8.self)), status > 0 { return .success(status) }
        return .failure(Failure(HostState.lastLine(String(decoding: r.err, as: UTF8.self)) ?? "The relay can’t be reached."))
    }

    private static var proxies: [String: String] {
        ProcessInfo.processInfo.environment.filter { ["https_proxy", "HTTPS_PROXY", "no_proxy", "NO_PROXY"].contains($0.key) }
    }
}

/// Notes on their way. A newer one about the same thing ends an older one still being tried.
public final class PushQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private let sender: PushSender

    public init(_ sender: PushSender) { self.sender = sender }

    /// Before the machine sleeps: what is on its way gets this long.
    public func finish(within limit: TimeInterval) {
        let end = Date().addingTimeInterval(limit)
        while pending > 0, Date() < end { usleep(20_000) }
    }

    /// `done` on `queue`, once per phone.
    public func send(_ note: PushNote, to targets: [UUID: PushTarget], relay: URL, sound: Bool, on queue: DispatchQueue,
                     done: @escaping (UUID, PushTarget, PushSender.Outcome) -> Void) {
        for (phone, target) in targets {
            let key = phone.uuidString + note.collapse, id = UUID()
            lock.withLock {
                tasks[key]?.task.cancel()
                tasks[key] = (id, Task { [sender, weak self] in
                    let outcome = await sender.send(note, to: target, relay: relay, sound: sound)
                    self?.over(key, id)
                    if !Task.isCancelled { queue.async { done(phone, target, outcome) } }
                })
            }
        }
    }

    private func over(_ key: String, _ id: UUID) { lock.withLock { if tasks[key]?.id == id { tasks[key] = nil } } }

    var pending: Int { lock.withLock { tasks.count } }
}

/// What a machine needs to notify the phones itself while the Mac is away.
public struct PushOrder: Codable, Equatable, Sendable {
    public static let feature = "push"

    public struct Phone: Codable, Equatable, Sendable {
        public var id: UUID
        public var target: PushTarget
        /// One that only watches hears nothing of bots.
        public var full: Bool
        /// Its access ends then, and its notes too.
        public var expires: Date?
        /// Only what bots say in these chats.
        public var rooms: Set<UUID>?

        public init(id: UUID, target: PushTarget, full: Bool, expires: Date? = nil, rooms: Set<UUID>? = nil) {
            self.rooms = rooms
            self.expires = expires
            self.id = id
            self.target = target
            self.full = full
        }
    }

    public var relay: URL
    public var settings: PushSettings
    /// The machine as the phones know it.
    public var machine: String
    public var phones: [Phone]
    /// People with shared chats. On their own: a server that doesn't know them would tell them of sessions.
    public var guests: [Phone]?

    public init(relay: URL, settings: PushSettings, machine: String, phones: [Phone], guests: [Phone]? = nil) {
        self.guests = guests
        self.relay = relay
        self.settings = settings
        self.machine = machine
        self.phones = phones
    }

    /// The people a chat is shared with, for what a bot said there. Not in threads: only the Mac knows whether they see one.
    public func guests(of note: PushNote) -> [UUID: PushTarget] {
        guard note.thread == nil, let room = note.room else { return [:] }
        return Dictionary((guests ?? []).filter { $0.rooms?.contains(room) == true && $0.expires.map { $0 > Date() } ?? true }.map { ($0.id, $0.target) }) { $1 }
    }

    public func targets(bots: Bool) -> [UUID: PushTarget] {
        Dictionary(phones.filter { ($0.full || !bots) && $0.expires.map { $0 > Date() } ?? true }.map { ($0.id, $0.target) }) { $1 }
    }
}
