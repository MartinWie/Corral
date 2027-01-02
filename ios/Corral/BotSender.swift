import CorralWire
import Foundation

/// Sends what was written to bots (`Drafts.unsent`) once whoever answers for its chat can be reached: the chats side by
/// side, in each one message after the other, in the order written.
@Observable
final class BotSender {
    /// The Mac, or a bot's server.
    struct Door {
        let id: String
        let ask: ([String: Any]) async throws -> Void
        /// Puts a file there; how the message names it.
        let upload: (OutgoingFile, URL) async throws -> String
    }

    /// On their way right now.
    private(set) var sending: Set<UUID> = []
    @ObservationIgnored private let drafts: Drafts
    /// Who answers for a message's chat now; nil: nobody.
    @ObservationIgnored var door: (_ machine: String, Unsent) -> Door? = { _, _ in nil }
    /// Asks anew who answers.
    @ObservationIgnored var look: () async -> Void = {}
    /// Something is connected. Without that, connecting starts it again.
    @ObservationIgnored var isConnected: () -> Bool = { false }
    /// The chat has a new message.
    @ObservationIgnored var onArrival: () -> Void = {}
    /// By chat.
    @ObservationIgnored private var running: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var wait = firstWait
    static let firstWait: Duration = .seconds(5), longestWait: Duration = .seconds(60)

    init(_ drafts: Drafts) { self.drafts = drafts }

    var isBusy: Bool { !running.isEmpty }

    /// Until nothing is on its way.
    func rest() async { while let task = running.values.first { await task.value } }

    func deliver() {
        for (machine, all) in drafts.unsent {
            for room in Set(all.map(\.room)) where running[room] == nil {
                guard let first = drafts.next(machine, room), door(machine, first) != nil else { continue }
                running[room] = Task {
                    await send(machine, room)
                    running[room] = nil
                    tryLater()
                }
            }
        }
    }

    private func send(_ machine: String, _ room: UUID) async {
        while let m = drafts.next(machine, room), let door = door(machine, m) {
            do {
                try await m.isDeleted ? takeBack(m, door) : post(m, door)
                wait = Self.firstWait
            } catch is WireClient.Closed { return } catch is WireClient.TimedOut { return } catch is CancellationError { return } catch {
                if error is WireClient.ServerError {
                    await look()
                    // No longer the one who answers (Corral was closed there): that was no answer to the message.
                    guard self.door(machine, m)?.id == door.id else { continue }
                }
                if m.isDeleted { drafts.remove(m.id) } else { drafts.refuse(m.id, error.localizedDescription) }
            }
        }
    }

    private func post(_ m: Unsent, _ door: Door) async throws {
        sending.insert(m.id)
        defer { sending.remove(m.id) }
        var mentions: [String] = []
        // Each asks what is there: a file sent along while the message was written isn't sent twice.
        for f in m.files { mentions.append(try await door.upload(f, drafts.outbox.url(f))) }
        guard drafts.tried(m.id) else { return }
        try await door.ask(Self.place(m, "bot-post").merging(["text": AttachedFile.message(mentions, m.text)]) { $1 })
        drafts.arrived(m.id)
        onArrival()
    }

    private func takeBack(_ m: Unsent, _ door: Door) async throws {
        try await door.ask(Self.place(m, "bot-delete"))
        drafts.remove(m.id)
        onArrival()
    }

    private static func place(_ m: Unsent, _ cmd: String) -> [String: Any] {
        var p = ["cmd": cmd, "room": m.room.uuidString, "id": m.id.uuidString]
        p["thread"] = m.thread?.uuidString
        return p
    }

    /// Connected, and still something to send: Corral may be closed there, or was too slow.
    private func tryLater() {
        guard retry == nil, running.isEmpty, isConnected(),
              drafts.unsent.contains(where: { machine, all in all.contains { drafts.next(machine, $0.room) != nil } }) else { return }
        retry = Task { [weak self, wait] in
            try? await Task.sleep(for: wait)
            guard let self else { return }
            self.wait = min(wait * 2, Self.longestWait)
            await self.look()
            self.retry = nil
            self.deliver()
            self.tryLater()
        }
    }

    /// A machine is connected (again).
    func connected() {
        guard !drafts.unsent.isEmpty else { return }
        wait = Self.firstWait
        Task {
            await look()
            deliver()
            tryLater()
        }
    }
}

extension AppModel {
    /// Lets the sender find its way through this model's connections.
    func prepareSender() {
        sender.door = { [weak self] machine, m in
            guard let self, let pairing = self.remote(machine)?.machine.pairing,
                  let remote = self.bots.answering(BotLink(pairing: pairing, room: m.room, thread: m.thread), self) else { return nil }
            return BotSender.Door(id: remote.id, ask: { _ = try await remote.app($0) }, upload: { try await remote.upload($0, from: $1, for: nil) { _ in } })
        }
        sender.look = { [weak self] in if let self { await self.bots.refresh(self) } }
        sender.isConnected = { [weak self] in self?.remotes.contains { $0.state == .ready && $0.reach != .watching } == true }
        sender.onArrival = { [weak self] in self?.bots.changes += 1 }
    }

    /// Their chats, and those only a message that waits knows: nobody could be asked yet, or the chat is gone.
    func rooms(_ pairing: UUID) -> [BotRoom] {
        let known = bots.rooms(pairing), waiting = mac(pairing).flatMap { drafts.unsent[$0.id] } ?? []
        var had = Set(known.map(\.id))
        return known + waiting.filter { !$0.isDeleted && had.insert($0.room).inserted }.compactMap { BotRoom($0, pairing: pairing) }
    }

    /// What was written last in a chat and isn't there yet.
    func unsent(in room: BotRoom) -> Unsent? { mac(room.pairing).flatMap { drafts.unsent[$0.id] }?.last { $0.room == room.id && !$0.isDeleted } }
}

extension BotRoom {
    init?(_ m: Unsent, pairing: UUID) {
        self.init(["id": m.room.uuidString, "kind": m.isChannel ? "channel" : "bot", "name": m.name], pairing: pairing)
    }
}
