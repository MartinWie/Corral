import CorralWire
import Foundation

/// Sends one message from the share sheet: to the chat's Mac, or while that is away to the bot's server.
@Observable
final class ShareSender {
    enum Phase: Equatable {
        case writing
        /// The part of the files that is there; nil: connecting.
        case sending(Double?)
        case sent
        case failed(String)
    }

    /// A connection to one machine.
    struct Link {
        let features: Set<String>
        let request: (String, [String: Any], Duration) async throws -> Message
        let close: () -> Void
    }

    private(set) var phase = Phase.writing
    /// On its way out: too late to cancel.
    private(set) var isPosting = false
    /// The Mac gets this long before a server that is there takes it.
    @ObservationIgnored private let patience: Duration

    @ObservationIgnored private let unlock: () async throws -> Void
    @ObservationIgnored private let open: (Machine) async throws -> Link
    /// The message's own id: sent again after a lost answer, it isn't said twice.
    @ObservationIgnored private var last: (what: [String], id: UUID)?

    init(patience: Duration = .seconds(4), unlock: @escaping () async throws -> Void, open: @escaping (Machine) async throws -> Link) {
        self.patience = patience
        self.unlock = unlock
        self.open = open
    }

    func send(_ text: String, _ files: [OutgoingFile], from box: Outbox, to chat: ShareBoard.Chat, on board: ShareBoard) async {
        if case .sending = phase { return }
        guard phase != .sent else { return }
        phase = .sending(nil)
        let what = [chat.id, text] + files.map(\.id), id = last.flatMap { $0.what == what ? $0.id : nil } ?? UUID()
        last = (what, id)
        do {
            try await unlock()
            try await deliver(text, files, box, chat, board.machines.filter { $0.pairing == chat.pairing }, id)
            phase = .sent
        } catch { phase = .failed((error as? LocalizedError)?.errorDescription ?? SSHLink.describe(error)) }
    }

    private func deliver(_ text: String, _ files: [OutgoingFile], _ box: Outbox, _ chat: ShareBoard.Chat, _ machines: [Machine], _ id: UUID) async throws {
        // All at once: a Mac that sleeps doesn't answer at any of its addresses. Channels need the Mac.
        let tries = machines.filter { $0.info.isMac || !chat.channel }.map { m in (machine: m, link: Task { [open] in try await open(m) }) }
        defer {
            for t in tries {
                t.link.cancel()
                Task { (try? await t.link.value)?.close() }
            }
        }
        let mac = tries.first { $0.machine.info.isMac }
        let servers = tries.filter { !$0.machine.info.isMac }
        let post: [String: Any] = ["cmd": "bot-post", "room": chat.room.uuidString, "id": id.uuidString]
        func say(_ link: Link, _ message: String) async throws {
            try Task.checkCancellation()
            isPosting = true
            defer { isPosting = false }
            _ = try await link.request("app", ["request": post.merging(["text": message]) { $1 }], WireClient.timeout)
        }
        var why: Error?
        if let mac, let answer = await Self.within(servers.isEmpty ? nil : patience, mac.link) {
            do { return try await say(answer.get(), message(text, files, box, answer.get())) } catch let error as WireClient.ServerError {
                // Corral isn't running there, for one: the server may have the chat.
                why = error
            } catch where (try? answer.get()) == nil { why = error }
        }
        for s in servers {
            guard let link = try? await s.link.value, link.features.contains("bot-chats"), files.isEmpty || link.features.contains(AttachedFile.chatFeature),
                  let r = try? await link.request("app", ["request": ["cmd": "bots"]], WireClient.timeout),
                  (r["rooms"] as? [[String: Any]])?.contains(where: { ($0["id"] as? String).flatMap(UUID.init(uuidString:)) == chat.room }) == true else { continue }
            return try await say(link, message(text, files, box, link))
        }
        if let why { throw why }
        guard let mac else { throw WireClient.ServerError(message: !chat.channel ? "Its server didn’t answer." : "This needs your Mac. Pair with it again.") }
        let link = try await mac.link.value
        try await say(link, message(text, files, box, link))
    }

    /// The files go first; the message names them.
    private func message(_ text: String, _ files: [OutgoingFile], _ box: Outbox, _ link: Link) async throws -> String {
        guard !files.isEmpty else { return text }
        guard link.features.contains(AttachedFile.feature) else { throw WireClient.ServerError(message: "Update Corral on your Mac to send files.") }
        let total = Double(max(1, files.reduce(0) { $0 + $1.size }))
        var done = 0.0, mentions: [String] = []
        for f in files {
            phase = .sending(done / total)
            mentions.append(try await Outbox.upload(f, from: box.url(f), for: nil, ask: { try await link.request(AttachedFile.feature, $0, .seconds(60)) }) {
                phase = .sending((done + $0 * Double(f.size)) / total)
            })
            done += Double(f.size)
        }
        return AttachedFile.message(mentions, text)
    }

    /// nil: not within `limit`; it goes on.
    private static func within(_ limit: Duration?, _ link: Task<Link, any Error>) async -> Result<Link, any Error>? {
        guard let limit else { return await link.result }
        return await withCheckedContinuation { c in
            var isOver = false
            func end(_ r: Result<Link, any Error>?) {
                guard !isOver else { return }
                isOver = true
                c.resume(returning: r)
            }
            Task { end(await link.result) }
            Task {
                try? await Task.sleep(for: limit)
                end(nil)
            }
        }
    }
}
