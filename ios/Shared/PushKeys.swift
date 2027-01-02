import CorralWire
import Foundation
import Intents
import Security
import UserNotifications

/// The keys notifications are sealed with, one per pairing, shared with the extension that opens them. They never leave
/// this iPhone except to the Mac, over its own connection.
nonisolated enum PushKeys {
    private static let service = "dev.corral.push"
    /// Info.plist: `$(AppIdentifierPrefix)dev.corral.push`.
    private static let group = Bundle.main.object(forInfoDictionaryKey: "CorralPushGroup") as? String

    /// An item the extension sees too.
    static func item(_ service: String) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
        #if !targetEnvironment(simulator)
        q[kSecAttrAccessGroup as String] = group
        #endif
        return q
    }

    private static func query(_ pairing: UUID? = nil) -> [String: Any] {
        var q = item(service)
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

/// Bots' pictures for their notes, in the keychain group the extension shares.
nonisolated enum PushFaces {
    private static let service = "dev.corral.push.face"

    private static func query(_ pairing: UUID? = nil, _ bot: UUID? = nil) -> [String: Any] {
        var q = PushKeys.item(service)
        if let pairing, let bot { q[kSecAttrAccount as String] = key(pairing, bot) }
        return q
    }

    static func png(_ pairing: UUID, _ bot: UUID) -> Data? {
        var q = query(pairing, bot)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? out as? Data : nil
    }

    /// The picture each has, by pairing and bot.
    static func names() -> [String: String] {
        var q = query()
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitAll
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [[String: Any]] else { return [:] }
        return Dictionary(items.compactMap { i in (i[kSecAttrAccount as String] as? String).map { ($0, i[kSecAttrLabel as String] as? String ?? "") } }) { $1 }
    }

    static func key(_ pairing: UUID, _ bot: UUID) -> String { "\(pairing.uuidString)|\(bot.uuidString)" }

    static func set(_ png: Data, name: String, _ pairing: UUID, _ bot: UUID) {
        SecItemDelete(query(pairing, bot) as CFDictionary)
        var q = query(pairing, bot)
        q[kSecValueData as String] = png
        q[kSecAttrLabel as String] = name
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func keep(pairings: Set<UUID>) {
        for key in names().keys where !pairings.contains(where: { key.hasPrefix($0.uuidString) }) { forget(key) }
    }

    static func forget(_ key: String) {
        var q = query()
        q[kSecAttrAccount as String] = key
        SecItemDelete(q as CFDictionary)
    }
}

/// The notes this iPhone has shown, so that each counts once. In the extension's own settings: only it opens notes.
nonisolated final class SeenNotes: @unchecked Sendable {
    enum Time { case first, again }

    static let shared = SeenNotes()
    /// Apple keeps none longer: an older one isn't shown, and needn't be remembered.
    static let life: TimeInterval = 25 * 3600
    /// A sender that gets no answer tries again for this long (`PushSender.pauses` and its timeouts).
    static let retries: TimeInterval = 180
    static let most = 2000

    private let defaults: UserDefaults
    private let key = "seenNotes"
    /// Notes come side by side.
    private let lock = NSLock()

    init(_ defaults: UserDefaults = .standard) { self.defaults = defaults }

    /// nil: too old, or shown before.
    func take(_ sealed: String, of date: Date, now: Date) -> Time? {
        guard now.timeIntervalSince(date) < Self.life, let data = Data(base64Encoded: sealed) else { return nil }
        // Its tag: no other note has the same.
        let id = data.suffix(16).base64EncodedString()
        return lock.withLock {
            // When each was first shown, and until when it would be taken.
            var all = defaults.dictionary(forKey: key) as? [String: [Double]] ?? [:]
            if let first = all[id]?.first { return abs(now.timeIntervalSince1970 - first) < Self.retries ? .again : nil }
            all = all.filter { ($0.value.last ?? 0) > now.timeIntervalSince1970 }
            if all.count >= Self.most, let oldest = all.min(by: { ($0.value.last ?? 0) < ($1.value.last ?? 0) }) { all[oldest.key] = nil }
            all[id] = [now.timeIntervalSince1970, date.timeIntervalSince1970 + Self.life]
            defaults.set(all, forKey: key)
            return .first
        }
    }
}

nonisolated enum PushContent {
    /// As a message from the bot, its picture in place of the app's icon; nil: no picture here, or not a bot's.
    static func message(_ content: UNNotificationContent, face: (UUID, UUID) -> Data? = PushFaces.png) -> UNNotificationContent? {
        func id(_ key: String) -> UUID? { (content.userInfo[key] as? String).flatMap(UUID.init(uuidString:)) }
        guard let pairing = id("pairing"), let bot = id("bot"), let png = face(pairing, bot),
              let message = content.mutableCopy() as? UNMutableNotificationContent else { return nil }
        // A message has no subtitle: what it needs, or the channel, goes behind the name.
        if !content.subtitle.isEmpty { (message.title, message.subtitle) = ("\(content.title) · \(content.subtitle)", "") }
        let sender = INPerson(personHandle: INPersonHandle(value: bot.uuidString, type: .unknown), nameComponents: nil, displayName: message.title,
                              image: INImage(imageData: png), contactIdentifier: nil, customIdentifier: bot.uuidString)
        let intent = INSendMessageIntent(recipients: nil, outgoingMessageType: .outgoingMessageText, content: content.body, speakableGroupName: nil,
                                         conversationIdentifier: content.threadIdentifier, serviceName: nil, sender: sender, attachments: nil)
        // Not donated: Siri needs none of it.
        return try? message.updating(from: intent)
    }

    /// Opens the sealed note into what is shown; one that no key opens keeps the relay's plain words.
    static func fill(_ content: UNMutableNotificationContent, keys: [UUID: Data], seen: SeenNotes = .shared, now: Date = .now) {
        guard let sealed = content.userInfo["sealed"] as? String else { return }
        guard let (pairing, note) = keys.compactMap({ id, key in PushNote.open(sealed, key: key).map { (id, $0) } }).first else {
            // From a server removed from the Mac while it was offline, say. Dropping a note takes a permission from Apple, so it
            // only makes no sound. Without any key it may be wanted: none can be read before the iPhone was first unlocked.
            if !keys.isEmpty { (content.sound, content.interruptionLevel) = (nil, .passive) }
            return
        }
        guard let time = seen.take(sealed, of: note.date, now: now) else { return }
        // The sender didn't hear it arrived: in the place of the first, without a second sound.
        if time == .again { (content.sound, content.interruptionLevel) = (nil, .passive) }
        content.title = note.title
        content.subtitle = note.subtitle
        content.body = note.body
        content.threadIdentifier = note.topic
        var info = ["pairing": pairing.uuidString]
        info["machine"] = note.machine
        info["session"] = note.session?.uuidString
        info["room"] = note.room?.uuidString
        info["thread"] = note.thread?.uuidString
        info["bot"] = note.bot?.uuidString
        content.userInfo = info
    }
}
