import CorralWire
import Foundation
import Network
import Observation

/// A Mac or server this phone may reach, from a pairing code. Every Mac calls itself `thisMac`, so entries
/// are keyed by the pairing (the id that Mac gave this phone) too.
struct Machine: Codable, Equatable, Identifiable, Sendable {
    var pairing: UUID
    var info: PairingInfo.Machine
    /// Added on this phone, tried before the Mac's. Its list never changes them.
    var own: [String] = []
    var id: String { pairing.uuidString + "/" + info.id }

    static let maxOwn = 8

    /// The Mac's addresses that aren't among the user's own.
    var given: [String] { info.addresses(besides: own) }

    /// What was typed as an address; nil: it isn't one.
    static func address(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if IPv6Address(t) != nil, !t.contains("%") { return t }
        let parts = t.split(separator: ".", omittingEmptySubsequences: false)
        guard !t.isEmpty, t.count <= 253, parts.allSatisfy({ p in
            (1...63).contains(p.count) && !p.hasPrefix("-") && !p.hasSuffix("-")
                && p.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
        }) else { return nil }
        // Digits only: an IP address, whole.
        if parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) { return parts.count == 4 && IPv4Address(t) != nil ? t : nil }
        return t
    }
}

nonisolated extension PairingInfo.Machine {
    func addresses(besides own: [String]) -> [String] {
        let had = Set(own.map { $0.lowercased() })
        return addresses.filter { !had.contains($0.lowercased()) }
    }
}

extension Machine {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pairing = try c.decode(UUID.self, forKey: .pairing)
        info = try c.decode(PairingInfo.Machine.self, forKey: .info)
        own = try c.decodeIfPresent([String].self, forKey: .own) ?? []
    }
}

/// How an address did in the latest connect.
enum AddressTry: Equatable, Sendable {
    case trying, connected
    case failed(String)
}

/// The machines from the pairing codes this phone scanned, in Application Support. Nothing here is
/// secret (addresses, users, host-key fingerprints).
@Observable
final class Machines {
    private(set) var all: [Machine] = []
    private let url: URL

    init(directory: URL = URL.applicationSupportDirectory) {
        url = directory.appending(path: "machines.json")
        load()
    }

    /// There, but not to be read: iOS may start the app while the iPhone is locked. Nothing is saved over it.
    private(set) var isLocked = false

    func load() {
        let data = try? Data(contentsOf: url)
        isLocked = data == nil && FileManager.default.fileExists(atPath: url.path)
        if let data, let saved = try? JSONDecoder().decode([Machine].self, from: data) { all = saved }
    }

    /// A new code from the same Mac replaces what its last one listed, and the same machines from an
    /// older pairing (paired again: one entry each, not two connections).
    /// Returns the ids of those it replaced, with their new ones.
    @discardableResult
    func add(_ code: PairingInfo) -> [String: String] {
        // Same keys, or same name (reinstalled: the user saw the key change and added it).
        func same(_ m: PairingInfo.Machine, _ old: Machine) -> Bool {
            m.id == old.info.id && m.user == old.info.user && (!Set(m.hostKeys).isDisjoint(with: old.info.hostKeys) || m.name == old.info.name)
        }
        let before = all
        all.removeAll { old in old.pairing == code.phone || code.machines.contains { same($0, old) } }
        all.append(contentsOf: code.machines.map { m in Machine(pairing: code.phone, info: m, own: before.first { same(m, $0) }?.own ?? []) })
        save()
        return Dictionary(code.machines.flatMap { m in before.filter { same(m, $0) }.map { ($0.id, code.phone.uuidString + "/" + m.id) } }) { a, _ in a }.filter { $0.key != $0.value }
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

    func setOwn(_ addresses: [String], of id: String) {
        guard let i = all.firstIndex(where: { $0.id == id }), all[i].own != addresses else { return }
        all[i].own = addresses
        save()
    }

    func remove(_ id: String) {
        all.removeAll { $0.id == id }
        save()
    }

    private func save() {
        guard !isLocked else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
