import Foundation
import Observation

/// Messages typed and not sent, by session, in Application Support: they outlive the session's screen and the
/// app (iOS ends it in the background).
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
        /// The last one's own id, when it may have arrived: sent again unchanged, it isn't said twice.
        var unsure: Unsure?
        struct Unsure: Codable, Equatable { let text: String, id: UUID }
        /// Files picked and still being copied: the message waits for them.
        var adding = 0
        fileprivate var changed = Date.distantPast
        /// `adding` ends with the app.
        private enum CodingKeys: String, CodingKey { case text, notice, attached, changed, unsure }
        fileprivate var isEmpty: Bool { text.isEmpty && notice == nil && files.isEmpty && adding == 0 }
    }

    /// Sessions that ended leave theirs behind: the oldest go.
    static let most = 100
    private var all: [String: Draft] = [:]
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private let url: URL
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
        outbox = Outbox(root: directory.appending(path: "outbox"))
        load()
    }

    /// As `Machines.isLocked`.
    @ObservationIgnored private(set) var isLocked = false

    func load() {
        let data = try? Data(contentsOf: url)
        isLocked = data == nil && FileManager.default.fileExists(atPath: url.path)
        if let data, let saved = try? JSONDecoder().decode([String: Draft].self, from: data) {
            all = saved
            // Not after a failed read: it would take every copy.
            outbox.keep(Set(all.values.flatMap { $0.files.map(\.id) }))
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
            outbox.drop(gone)
            if all.count > Self.most, let oldest = all.min(by: { $0.value.changed < $1.value.changed })?.key { outbox.drop(all.removeValue(forKey: oldest)?.files ?? []) }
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
        save()
    }

    /// Those of forgotten machines go.
    func keep(machines: Set<String>) {
        let kept = all.filter { machines.contains(String($0.key.split(separator: "|", maxSplits: 1)[0])) }
        guard kept.count != all.count else { return }
        for (key, draft) in all where kept[key] == nil { outbox.drop(draft.files) }
        all = kept
        save()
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
}
