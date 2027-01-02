import CorralWire
import Foundation
import NIOSSH

/// A JSON message from the server; [String: Any] isn't Sendable, these never leave the main actor.
struct Message: @unchecked Sendable {
    let fields: [String: Any]
    subscript(key: String) -> Any? { fields[key] }
    var type: String { fields["t"] as? String ?? "" }
}

/// `ServerWire` over an `SSHLink`: requests with replies, pushes and session output. A request not
/// answered within its timeout closes the connection (a dead network shows nothing else), unless it
/// says otherwise (media: a hung folder isn't a dead link).
final class WireClient {
    /// The server's own `error` reply: trying again won't help.
    struct ServerError: LocalizedError {
        let message: String
        /// The machine is there, but Corral isn't open on it: no answer to what was asked.
        var isClosed = false
        var errorDescription: String? { message }
        static let unreadable = ServerError(message: "The server sent something unreadable.")
    }

    /// The link closed or a request timed out: worth another try.
    struct Closed: LocalizedError {
        var errorDescription: String? { "The connection closed." }
    }

    /// A request that may run late (`closesLink: false`) ran out of time; the connection stays.
    struct TimedOut: LocalizedError {
        var errorDescription: String? { "This took too long. Try again." }
    }

    static let timeout: Duration = .seconds(15)

    var onPush: (Message) -> Void = { _ in }
    var onOutput: (UUID, Data) -> Void = { _, _ in }
    var onClose: () -> Void = {}
    /// Awaited before reading on (the terminals catching up).
    var pace: () async -> Void = {}

    private var link: SSHLink?
    private var reader: Task<Void, Never>?
    private var decoder = ServerWire.Decoder()
    /// Bytes before `ServerWire.stdioMarker` (login banners, motd) are dropped.
    private var beforeMarker: Data? = Data()
    private var nextId = 1
    private struct Waiter {
        let continuation: CheckedContinuation<Message, Error>
        /// Runs as the reply is read, before any frame after it (a snapshot's output, newer pushes).
        let inline: ((Message) -> Void)?
        let timer: Task<Void, Never>
    }
    private var waiting: [Int: Waiter] = [:]

    /// What this app can't work without. Add one when the wire changes in a way older servers get wrong.
    static let requiredFeatures: Set = ["observe", "pi-confirm", AttachedFile.feature, AttachedFile.chatFeature, "bot-chats", "bot-guests"]

    /// Returns the server's hello. An older server keeps running across app updates: it is asked to be updated, not half used.
    @discardableResult
    func connect(to machine: PairingInfo.Machine, own: [String] = [], key: NIOSSHPrivateKeyBox,
                 report: @escaping @MainActor (String, AddressTry) -> Bool = { _, _ in true }) async throws -> Message {
        let link = try await SSHLink.open(to: machine, own: own, key: key.key, report: report)
        self.link = link
        // The reader holds only the stream, so dropping this client drops the link (its deinit closes it).
        let bytes = link.bytes
        reader = Task { [weak self, weak link] in
            for await data in bytes {
                guard let self else { return }
                self.received(data)
                await self.pace()
                link?.readMore()
            }
            self?.closed()
        }
        // The marker and hello must come in time too.
        let hello = try await request("hello")
        guard Self.requiredFeatures.isSubset(of: hello["features"] as? [String] ?? []) else {
            throw ServerError(message: machine.isMac ? OutdatedServer.mac : OutdatedServer.server(machine.name))
        }
        return hello
    }

    func request(_ type: String, _ fields: [String: Any] = [:], timeout: Duration = WireClient.timeout, closesLink: Bool = true,
                 inline: ((Message) -> Void)? = nil) async throws -> Message {
        guard let link else { throw Closed() }
        let id = nextId
        nextId += 1
        var m = fields
        m["t"] = type
        m["id"] = id
        link.write(ServerWire.json(m))
        let reply = try await withCheckedThrowingContinuation { c in
            let timer = Task { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, let self, self.waiting[id] != nil else { return }
                if closesLink { return self.close() }
                // A late reply then arrives as a push nobody handles.
                self.waiting.removeValue(forKey: id)?.continuation.resume(throwing: TimedOut())
            }
            waiting[id] = Waiter(continuation: c, inline: inline, timer: timer)
        }
        if reply.type == "error" { throw ServerError(message: reply["error"] as? String ?? "The server refused.", isClosed: reply["closed"] as? Bool == true) }
        return reply
    }

    /// A request whose reply nobody waits for.
    func send(_ type: String, _ fields: [String: Any] = [:]) {
        var m = fields
        m["t"] = type
        link?.write(ServerWire.json(m))
    }

    /// Keyboard bytes for a session (dropped by the server on an approve-only connection).
    /// Frames stay far below `ServerWire.maxFrame` (the server drops a link that sends a bigger one); a
    /// paste cut into several still reaches the program as one.
    static let inputChunk = 64 << 10

    @discardableResult
    func input(_ session: UUID, _ bytes: Data) -> Bool {
        guard let link else { return false }
        var at = bytes.startIndex
        while at < bytes.endIndex {
            let end = bytes.index(at, offsetBy: Self.inputChunk, limitedBy: bytes.endIndex) ?? bytes.endIndex
            link.write(ServerWire.input(session: session, bytes: Data(bytes[at..<end])))
            at = end
        }
        return true
    }

    func close() {
        link?.close()
        closed()
    }

    deinit { link?.close() }

    private func received(_ data: Data) {
        var data = data
        if var pending = beforeMarker {
            pending.append(data)
            guard let r = pending.range(of: ServerWire.stdioMarker) else {
                // Keep only enough to find a marker split across reads.
                beforeMarker = pending.suffix(ServerWire.stdioMarker.count)
                return
            }
            beforeMarker = nil
            data = Data(pending[r.upperBound...])
        }
        guard let frames = try? decoder.feed(data) else { return close() }
        for frame in frames {
            guard link != nil else { return }
            switch frame.kind {
            case .json:
                guard let m = ServerWire.parseJSON(frame.payload) else { continue }
                let message = Message(fields: m)
                if let id = m["id"] as? Int, let waiter = waiting.removeValue(forKey: id) {
                    waiter.timer.cancel()
                    if message.type != "error" { waiter.inline?(message) }
                    waiter.continuation.resume(returning: message)
                } else {
                    onPush(message)
                }
            case .output:
                if let o = ServerWire.parseOutput(frame.payload) { onOutput(o.session, o.bytes) }
            case .input:
                break
            }
        }
    }

    private func closed() {
        guard link != nil || !waiting.isEmpty else { return }
        link?.close()
        link = nil
        reader?.cancel()
        reader = nil
        let pending = waiting
        waiting = [:]
        for w in pending.values {
            w.timer.cancel()
            w.continuation.resume(throwing: Closed())
        }
        onClose()
    }
}

/// The unlocked key, handed from the main actor to the SSH event loop.
struct NIOSSHPrivateKeyBox: @unchecked Sendable {
    let key: NIOSSHPrivateKey
}
