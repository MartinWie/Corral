import Foundation
import Observation

/// A message to a bot on its way: sent, as far as the user is concerned.
struct Unsent: Codable, Equatable, Identifiable {
    /// The message's own: one that is sent again after a lost answer isn't said twice.
    let id: UUID
    let room: UUID
    let thread: UUID?
    /// The chat's, for when nobody can be asked.
    let name: String
    let isChannel: Bool
    let text: String
    let files: [OutgoingFile]
    var date = Date()
    /// Why it wasn't taken. It waits for the user then.
    var refused: String?
    /// Handed over at least once: it may be there.
    var isTried = false
    /// Deleted after that: it is taken back there too, if it still can be.
    var isDeleted = false
}

/// Messages typed and not sent, by session, in Application Support: they outlive the session's screen and the
/// app (iOS ends it in the background). And those to bots that wait to be sent (`BotSender`).
@Observable
final class Drafts {
    struct Draft: Codable, Equatable {
        var text = ""
        /// Why the last message, or its Return, may not have gone out.
        var notice: String?
        /// Files to go along (nil: none; drafts saved by an older version have no such field).
        private var attached: [OutgoingFile]?
        var files: [OutgoingFile] {
            get { attached ?? [] }
            set { attached = newValue.isEmpty ? nil : newValue }
        }
        /// Files picked and still being copied: the message waits for them.
        var adding = 0
        fileprivate var changed = Date.distantPast
        /// `adding` ends with the app.
        private enum CodingKeys: String, CodingKey { case text, notice, attached, changed }

        init(text: String = "", files: [OutgoingFile] = []) {
            self.text = text
            self.files = files
        }

        fileprivate var isEmpty: Bool { text.isEmpty && notice == nil && files.isEmpty && adding == 0 }
    }

    /// Sessions that ended leave theirs behind: the oldest go.
    static let most = 100
    private var all: [String: Draft] = [:]
    /// By the Mac's machine id, in the order written.
    private(set) var unsent: [String: [Unsent]] = [:]
    /// Just taken, and not in the chat on screen yet.
    private(set) var arrived: [Unsent] = []
    static let mostUnsent = 100
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private let url: URL
    @ObservationIgnored private let unsentURL: URL
    /// Copies of the files, until they are sent.
    let outbox: Outbox

    /// The demo keeps its own.
    nonisolated static let standard: URL = {
        #if targetEnvironment(simulator)
        if Demo.pairings != nil { return Demo.directory }
        #endif
        return URL.applicationSupportDirectory
    }()

    init(directory: URL = Drafts.standard) {
        url = directory.appending(path: "drafts.json")
        unsentURL = directory.appending(path: "unsent.json")
        outbox = Outbox(root: directory.appending(path: "outbox"))
        load()
    }

    /// As `Machines.isLocked`.
    @ObservationIgnored private(set) var isLocked = false

    func load() { load(damaged: 0) }

    private func load(damaged: Int) {
        do {
            let drafts = try Self.read([String: Draft].self, url), waiting = try Self.read([String: [Unsent]].self, unsentURL)
            isLocked = false
            guard drafts != nil || waiting != nil else { return }
            all = drafts ?? [:]
            unsent = waiting ?? [:]
            // Not after a damaged one: it isn't known which copies were its.
            if damaged == 0 { outbox.keep(Set((all.values.flatMap(\.files) + unsent.values.joined().flatMap(\.files)).map(\.id))) }
        } catch is DecodingError where damaged < 2 {
            // It is aside now; the other one counts.
            load(damaged: damaged + 1)
        } catch { isLocked = true }
    }

    /// nil: there is none. A damaged file is put aside, never written over.
    private static func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        do { return try JSONDecoder().decode(type, from: data) } catch {
            let aside = url.deletingPathExtension().appendingPathExtension("damaged.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: url, to: aside)
            throw error
        }
    }

    /// `machine`: its id (`Machine.id`).
    subscript(machine: String, session: UUID) -> Draft {
        get { all[Self.key(machine, session)] ?? Draft() }
        set {
            let key = Self.key(machine, session)
            guard newValue != all[key] ?? Draft() else { return }
            var draft = newValue
            draft.changed = Date()
            let gone = (all[key]?.files ?? []).filter { f in !draft.files.contains { $0.id == f.id } }
            all[key] = draft.isEmpty ? nil : draft
            drop(gone)
            if all.count > Self.most, let oldest = all.min(by: { $0.value.changed < $1.value.changed })?.key { drop(all.removeValue(forKey: oldest)?.files ?? []) }
            saveSoon()
        }
    }

    /// Paired again, a Mac's machines have new ids.
    func rename(_ ids: [String: String]) {
        for (key, draft) in all {
            let parts = key.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let new = ids[String(parts[0])] else { continue }
            all[key] = nil
            all[new + "|" + parts[1]] = draft
        }
        for (old, new) in ids { if let moved = unsent.removeValue(forKey: old) { unsent[new, default: []] += moved } }
        save()
        saveUnsent()
    }

    /// Those of forgotten machines go.
    func keep(machines: Set<String>) {
        let kept = all.filter { machines.contains(String($0.key.split(separator: "|", maxSplits: 1)[0])) }
        let waiting = unsent.filter { machines.contains($0.key) }
        if kept.count != all.count {
            let gone = all.filter { kept[$0.key] == nil }.flatMap(\.value.files)
            all = kept
            drop(gone)
            save()
        }
        if waiting.count != unsent.count {
            let gone = unsent.filter { waiting[$0.key] == nil }.flatMap(\.value).flatMap(\.files)
            unsent = waiting
            drop(gone)
            saveUnsent()
        }
    }

    /// Files no draft and no waiting message has any more.
    private func drop(_ files: [OutgoingFile]) {
        guard !files.isEmpty else { return }
        let used = Set((all.values.flatMap(\.files) + unsent.values.joined().flatMap(\.files)).map(\.id))
        outbox.drop(files.filter { !used.contains($0.id) })
    }

    /// Not at every key.
    private func saveSoon() {
        guard saving == nil else { return }
        saving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            self?.save()
        }
    }

    func save() {
        saving?.cancel()
        saving = nil
        guard !isLocked else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: [.atomic, .completeFileProtection])
    }

    private static func key(_ machine: String, _ session: UUID) -> String { machine + "|" + session.uuidString }

    // MARK: Messages to bots

    /// The chat's draft becomes a message that waits to be sent. False, and it stays in the field: it can't be kept.
    /// `isReachable`: it goes out at once, so it needs no place on the disk.
    func queue(_ machine: String, _ link: BotLink, name: String, isChannel: Bool, isReachable: Bool) -> Bool {
        let key = link.thread ?? link.room, draft = self[machine, key]
        func refuse(_ why: String) -> Bool {
            self[machine, key].notice = why
            return false
        }
        guard unsent.values.joined().count < Self.mostUnsent else { return refuse("\(Self.mostUnsent) messages wait to be sent already.") }
        let before = unsent[machine]
        unsent[machine, default: []].append(Unsent(id: UUID(), room: link.room, thread: link.thread, name: name, isChannel: isChannel, text: draft.text, files: draft.files))
        guard saveUnsent() || isReachable else {
            unsent[machine] = before
            return refuse("This message can’t be kept until it’s sent. Your iPhone may have no storage left.")
        }
        self[machine, key] = Draft()
        save()
        return true
    }

    /// The next one to send in a chat; nil: none, or one that was refused is before it.
    func next(_ machine: String, _ room: UUID) -> Unsent? { unsent[machine]?.first { $0.room == room }.flatMap { $0.refused == nil ? $0 : nil } }

    private func edit(_ id: UUID, _ body: (inout Unsent) -> Void) {
        for (machine, all) in unsent {
            guard let i = all.firstIndex(where: { $0.id == id }) else { continue }
            body(&unsent[machine]![i])
            saveUnsent()
        }
    }

    /// It is handed over next. False: it was deleted meanwhile.
    func tried(_ id: UUID) -> Bool {
        guard let m = unsent.values.joined().first(where: { $0.id == id }), !m.isDeleted else { return false }
        if !m.isTried { edit(id) { $0.isTried = true } }
        return true
    }

    func refuse(_ id: UUID, _ why: String) { edit(id) { $0.refused = why } }
    func sendAgain(_ id: UUID) { edit(id) { $0.refused = nil } }

    /// It is there. Deleted meanwhile, it stays to be taken back.
    func arrived(_ id: UUID) {
        guard let m = unsent.values.joined().first(where: { $0.id == id }), !m.isDeleted else { return }
        arrived.append(m)
        remove(id)
        // The chat on screen has it sooner (`settle`).
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            self?.settle([id])
        }
    }

    func settle(_ ids: Set<UUID>) { if arrived.contains(where: { ids.contains($0.id) }) { arrived.removeAll { ids.contains($0.id) } } }

    /// One that may be there already is taken back there first.
    func delete(_ id: UUID) {
        guard let m = unsent.values.joined().first(where: { $0.id == id }) else { return }
        if m.isTried, m.refused == nil { edit(id) { $0.isDeleted = true } } else { remove(id) }
    }

    func remove(_ id: UUID) {
        for (machine, all) in unsent {
            guard let m = all.first(where: { $0.id == id }) else { continue }
            let left = all.filter { $0.id != id }
            unsent[machine] = left.isEmpty ? nil : left
            drop(m.files)
            saveUnsent()
        }
    }

    /// Back into the field, after what is there by now.
    func takeBack(_ id: UUID, _ machine: String) {
        guard let m = unsent[machine]?.first(where: { $0.id == id }) else { return }
        self[machine, m.thread ?? m.room].bring(back: Draft(text: m.text, files: m.files))
        save()
        delete(id)
    }

    @discardableResult
    private func saveUnsent() -> Bool {
        guard !isLocked else { return false }
        do {
            try FileManager.default.createDirectory(at: unsentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(unsent).write(to: unsentURL, options: [.atomic, .completeFileProtection])
            return true
        } catch { return false }
    }
}
