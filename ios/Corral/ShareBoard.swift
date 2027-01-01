import CorralWire
import Foundation
import Security

/// What the share sheet needs from the app: the chats, and the machines that answer for them. In the shared keychain
/// group, beside the bots' pictures (`PushFaces`).
struct ShareBoard: Codable, Equatable {
    struct Chat: Codable, Equatable, Identifiable {
        let pairing: UUID
        let room: UUID
        let name: String
        let channel: Bool
        var id: String { "\(pairing.uuidString)|\(room.uuidString)" }
    }

    var machines: [Machine] = []
    var chats: [Chat] = []

    /// The one after `had`. `known`: the chats heard of since the app started, by pairing. Only a Mac in `answered` tells all
    /// of them: until it does, those it had stay. Phones that only watch (`watching`) have none.
    static func next(after had: ShareBoard?, machines: [Machine], known: [UUID: [Chat]], answered: Set<UUID>, watching: Set<UUID>) -> ShareBoard {
        var board = ShareBoard(), done = watching
        for pairing in machines.map(\.pairing) where done.insert(pairing).inserted {
            var chats = known[pairing] ?? []
            if !answered.contains(pairing) { chats += (had?.chats ?? []).filter { h in h.pairing == pairing && !chats.contains { $0.room == h.room } } }
            guard !chats.isEmpty else { continue }
            board.chats += chats
            board.machines += machines.filter { $0.pairing == pairing }
        }
        return board
    }

    private static var query: [String: Any] {
        PushKeys.item("dev.corral.share").merging([kSecAttrAccount as String: "board"]) { $1 }
    }

    /// nil: none. Throws when it can't be told (the iPhone is locked).
    static func read() throws -> ShareBoard? {
        var q = query
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return try? JSONDecoder().decode(ShareBoard.self, from: data)
    }

    /// False: the keychain refused.
    @discardableResult
    func write() -> Bool {
        guard !chats.isEmpty, let data = try? JSONEncoder().encode(self) else {
            return [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(Self.query as CFDictionary))
        }
        let updated = SecItemUpdate(Self.query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard updated == errSecItemNotFound else { return updated == errSecSuccess }
        var q = Self.query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}
