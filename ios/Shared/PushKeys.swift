import CorralWire
import Foundation
import Security
import UserNotifications

/// The keys notifications are sealed with, one per pairing, shared with the extension that opens them. They never leave
/// this iPhone except to the Mac, over its own connection.
nonisolated enum PushKeys {
    private static let service = "dev.corral.push"
    /// Info.plist: `$(AppIdentifierPrefix)dev.corral.push`.
    private static let group = Bundle.main.object(forInfoDictionaryKey: "CorralPushGroup") as? String

    private static func query(_ pairing: UUID? = nil) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        #if !targetEnvironment(simulator)
        q[kSecAttrAccessGroup as String] = group
        #endif
        if let pairing { q[kSecAttrAccount as String] = pairing.uuidString }
        return q
    }

    static func all() -> [UUID: Data] {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [:] }
        return Dictionary(items.compactMap { i in
            guard let id = (i[kSecAttrAccount as String] as? String).flatMap(UUID.init(uuidString:)), let key = i[kSecValueData as String] as? Data else { return nil }
            return (id, key)
        }) { $1 }
    }

    /// The pairing's key, made on first use; nil: the keychain refused.
    static func key(for pairing: UUID) -> Data? {
        if let known = all()[pairing] { return known }
        let key = PushSeal.newKey()
        var q = query(pairing)
        q[kSecValueData as String] = key
        // Notes come while the iPhone is locked too.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess ? key : nil
    }

    /// Someone else may know the old one.
    static func renew(_ pairing: UUID) -> Data? {
        forget(pairing)
        return key(for: pairing)
    }

    static func forget(_ pairing: UUID) { SecItemDelete(query(pairing) as CFDictionary) }
}

nonisolated enum PushContent {
    /// Opens the sealed note into what is shown; one that no key opens keeps the relay's plain words.
    static func fill(_ content: UNMutableNotificationContent, keys: [UUID: Data]) {
        guard let sealed = content.userInfo["sealed"] as? String,
              let (pairing, note) = keys.lazy.compactMap({ id, key in PushNote.open(sealed, key: key).map { (id, $0) } }).first,
              // Apple keeps none longer: an older one was sent again by someone who can't read it.
              -note.date.timeIntervalSinceNow < 25 * 3600 else { return }
        content.title = note.title
        content.subtitle = note.subtitle
        content.body = note.body
        content.threadIdentifier = note.topic
        var info = ["pairing": pairing.uuidString]
        info["machine"] = note.machine
        info["session"] = note.session?.uuidString
        info["room"] = note.room?.uuidString
        info["thread"] = note.thread?.uuidString
        content.userInfo = info
    }
}
