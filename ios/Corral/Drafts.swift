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
        fileprivate var changed = Date.distantPast
        fileprivate var isEmpty: Bool { text.isEmpty && notice == nil }
    }

    /// Sessions that ended leave theirs behind: the oldest go.
    static let most = 100
    private var all: [String: Draft] = [:]
    @ObservationIgnored private var saving: Task<Void, Never>?
    @ObservationIgnored private let url: URL

    init(directory: URL = URL.applicationSupportDirectory) {
        url = directory.appending(path: "drafts.json")
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([String: Draft].self, from: data) { all = saved }
    }

    /// `machine`: its id (`Machine.id`).
    subscript(machine: String, session: UUID) -> Draft {
        get { all[Self.key(machine, session)] ?? Draft() }
        set {
            let key = Self.key(machine, session)
            guard newValue != all[key] ?? Draft() else { return }
            var draft = newValue
            draft.changed = Date()
            all[key] = draft.isEmpty ? nil : draft
            if all.count > Self.most, let oldest = all.min(by: { $0.value.changed < $1.value.changed })?.key { all[oldest] = nil }
            saveSoon()
        }
    }

    /// Those of forgotten machines go.
    func keep(machines: Set<String>) {
        let kept = all.filter { machines.contains(String($0.key.split(separator: "|", maxSplits: 1)[0])) }
        guard kept.count != all.count else { return }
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
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: [.atomic, .completeFileProtection])
    }

    private static func key(_ machine: String, _ session: UUID) -> String { machine + "|" + session.uuidString }
}
