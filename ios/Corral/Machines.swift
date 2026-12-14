import CorralWire
import Foundation
import Observation

/// A Mac or server this phone may reach, from a pairing code. Every Mac calls itself `thisMac`, so entries
/// are keyed by the pairing (the id that Mac gave this phone) too.
struct Machine: Codable, Equatable, Identifiable, Sendable {
    var pairing: UUID
    var info: PairingInfo.Machine
    var id: String { pairing.uuidString + "/" + info.id }
}

/// The machines from the pairing codes this phone scanned, in Application Support. Nothing here is
/// secret (addresses, users, host-key fingerprints).
@Observable
final class Machines {
    private(set) var all: [Machine] = []
    private let url: URL

    init(directory: URL = URL.applicationSupportDirectory) {
        url = directory.appending(path: "machines.json")
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([Machine].self, from: data) {
            all = saved
        }
    }

    /// A new code from the same Mac replaces what its last one listed, and the same machines from an
    /// older pairing (paired again: one entry each, not two connections).
    func add(_ code: PairingInfo) {
        all.removeAll { old in
            old.pairing == code.phone || code.machines.contains {
                // Same keys, or same name (reinstalled: the user saw the key change and added it).
                $0.id == old.info.id && $0.user == old.info.user
                    && (!Set($0.hostKeys).isDisjoint(with: old.info.hostKeys) || $0.name == old.info.name)
            }
        }
        all.append(contentsOf: code.machines.map { Machine(pairing: code.phone, info: $0) })
        save()
    }

    /// The Mac's current code for `info.phone`: machines it no longer knows go, new ones join, changed
    /// ones update. Host keys only move on while one of the pinned ones stays (a rotation); a wholly new
    /// set needs a code scanned in person (`rekey`). Returns the names added.
    func sync(_ info: PairingInfo, known: Set<String>, rekey: Bool = false) -> [String] {
        var next = all.filter { $0.pairing != info.phone || known.contains($0.info.id) }
        var added: [String] = []
        for m in info.machines where known.contains(m.id) {
            if let i = next.firstIndex(where: { $0.pairing == info.phone && $0.info.id == m.id }) {
                if rekey || !Set(m.hostKeys).isDisjoint(with: next[i].info.hostKeys) { next[i].info = m }
            } else {
                next.append(Machine(pairing: info.phone, info: m))
                added.append(m.name)
            }
        }
        guard next != all else { return [] }
        all = next
        save()
        return added
    }

    func remove(_ id: String) {
        all.removeAll { $0.id == id }
        save()
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: [.atomic, .completeFileProtection])
    }
}
