import CorralWire
import CryptoKit
import CryptoTokenKit
import Foundation
import LocalAuthentication
import NIOSSH
import Security
import UIKit

/// This phone's SSH key: P-256 in the Secure Enclave, usable only while the phone is unlocked. The keychain keeps the
/// Enclave's wrapped handle (useless on any other device). The simulator has no Enclave: it gets a software key there,
/// never on a device. Face ID or the passcode first is the user's choice (Settings); keys made before it was one always ask.
enum PhoneIdentity {
    /// How long one check covers new connections: the unlocked key is kept that long.
    static let reuseWindow: TimeInterval = 300

    private static let account = "phone-key"
    /// Made to pair again with, in use from then on.
    private static let nextAccount = "phone-key-next"
    /// In the keychain too: elsewhere an unreadable setting reads as off.
    private static let setting = "require-check"
    private static let service = "dev.corral.identity"

    /// `try?` alone makes a failed read and a missing item the same.
    private struct Read<T> {
        let value: T?
        init(_ value: T?) { self.value = value }
    }
    private static var known: (key: Bool, setting: Bool)?
    /// Whether the key itself asks (only a new one doesn't), and the setting. Not to be read (the phone is locked): it asks.
    private static var asking: (key: Bool, setting: Bool) {
        if let known { return known }
        guard let key = try? Read(stored()), let on = try? Read(item(setting)) else { return (true, true) }
        let now = (key.value?.asks ?? false, on.value != nil)
        known = now
        return now
    }
    static var keyAsks: Bool { asking.key }

    /// Face ID or the passcode comes before a connection.
    static var asks: Bool {
        #if targetEnvironment(simulator) && !SHARE
        if Demo.refusesFace { return true }
        #endif
        return asking.key || asking.setting
    }

    /// Both ways after a check: on, it has to work; off, it has to be the user.
    static func setAsks(_ on: Bool) async throws {
        Prompt.shared.begin()
        defer { Prompt.shared.end() }
        try await check(LAContext(), on ? "Require it before Corral connects" : "Let Corral connect without it")
        try reset(setting)
        if on { try add(Data([1]), setting) }
        lock()
    }

    private static func check(_ context: LAContext, _ reason: String) async throws {
        #if !targetEnvironment(simulator)
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        #endif
    }

    /// The public point (x9.63, 65 bytes), created on first use. `next`: of the key that takes over with `adopt`.
    static func publicPoint(next: Bool = false) throws -> Data {
        #if targetEnvironment(simulator)
        if let demo { return demo.publicKey.x963Representation }
        #endif
        let account = next ? nextAccount : account
        switch try stored(account) ?? create(account) {
        case .enclave(let data, _):
            return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).publicKey.x963Representation
        case .software(let data, _):
            return try P256.Signing.PrivateKey(rawRepresentation: data).publicKey.x963Representation
        }
    }

    /// Only touched on the main actor; the Task hands it back once.
    private struct Unlocked: @unchecked Sendable {
        let key: NIOSSHPrivateKeyBox
        let context: LAContext
    }

    private static var unlocked: (key: NIOSSHPrivateKeyBox, context: LAContext, until: Date)?
    /// No Face ID needed to connect now.
    static var isUnlocked: Bool { unlocked.map { $0.until > Date() } ?? false || !asks }

    /// Bumped by `lock()`: an unlock finishing after it isn't kept.
    private static var lockGeneration = 0
    private static var unlocking: (task: Task<Unlocked, Error>, generation: Int)?

    /// Face ID or the passcode is on screen (the app is inactive meanwhile, but not leaving). Stays set
    /// after the check until the app is active again: iOS keeps it inactive while Face ID's sheet goes.
    @Observable final class Prompt {
        static let shared = Prompt()
        private(set) var showing = false
        fileprivate var checking = false

        fileprivate func begin() {
            checking = true
            showing = true
        }

        fileprivate func end() {
            checking = false
            #if !SHARE
            if UIApplication.shared.applicationState == .active { showing = false }
            #endif
        }

        /// The app became active or left: the sheet is gone.
        func settled() {
            if !checking { showing = false }
        }
    }

    /// The key for SSH, after one Face ID (or passcode) check per `reuseWindow`; callers at the same
    /// time share that check.
    static func unlock(reason: String) async throws -> NIOSSHPrivateKeyBox {
        if let u = unlocked {
            if u.until > Date() { return u.key }
            lock()
        }
        // One from before `lock` may have gone without the check.
        if let unlocking, unlocking.generation == lockGeneration { return try await unlocking.task.value.key }
        let asks = asks, started = lockGeneration
        let task = Task { () throws -> Unlocked in
            let context = LAContext()
            #if targetEnvironment(simulator)
            // The simulator has no Face ID to ask; its key is a software one anyway.
            #if !SHARE
            if Demo.refusesFace { throw LAError(.userCancel) }
            #endif
            if let demo { return Unlocked(key: NIOSSHPrivateKeyBox(key: NIOSSHPrivateKey(p256Key: demo)), context: context) }
            #endif
            if asks { try await check(context, reason) }
            let key: NIOSSHPrivateKey
            switch try stored() ?? made() {
            case .enclave(let data, _):
                do {
                    let enclave = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data, authenticationContext: context)
                    _ = try enclave.signature(for: Data("corral".utf8))
                    key = NIOSSHPrivateKey(secureEnclaveP256Key: enclave)
                } catch where Self.gone(error) {
                    // Gone from the Enclave: replace it, the Mac needs the new one.
                    #if !SHARE
                    try reset()
                    _ = try create()
                    #endif
                    throw IdentityError.voided
                }
            case .software(let data, _):
                key = NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: data))
            }
            return Unlocked(key: NIOSSHPrivateKeyBox(key: key), context: context)
        }
        unlocking = (task, started)
        if asks { Prompt.shared.begin() }
        defer {
            if unlocking?.generation == started { unlocking = nil }
            if asks { Prompt.shared.end() }
        }
        let done = try await task.value
        if started == lockGeneration {
            unlocked = (done.key, done.context, Date().addingTimeInterval(reuseWindow))
        } else {
            done.context.invalidate()
        }
        return done.key
    }

    /// Drops the unlocked key and ends its check (the app went to the background, or the window
    /// passed): open connections keep working, new ones ask again.
    static func lock() {
        lockGeneration += 1
        // The other process may have changed the setting.
        known = nil
        unlocked?.context.invalidate()
        unlocked = nil
    }

    /// Only on evidence the key itself is gone; a cancel, a failed check or anything unknown keeps it
    /// (forgetting every machine makes a new one, see `forget`).
    private static func gone(_ error: Error) -> Bool {
        let ns = error as NSError
        if ns.domain == TKErrorDomain { return [TKError.Code.objectNotFound, .corruptedData].map(\.rawValue).contains(ns.code) }
        return ns.domain == NSOSStatusErrorDomain && [Int(errSecItemNotFound), Int(errSecDecode)].contains(ns.code)
    }

    /// A fresh start: the next pairing makes a new key (the user forgot every machine).
    static func forget() throws {
        lock()
        try reset()
        try reset(nextAccount)
    }

    /// The Mac has the next key: it takes the old one's place, which nothing can use any more.
    static func adopt() throws {
        guard let next = try stored(nextAccount) else { return }
        lock()
        known = nil
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data(next)] as CFDictionary)
        if status == errSecItemNotFound { try save(next, account) } else if status != errSecSuccess { throw IdentityError.keychain(status) }
        try reset(nextAccount)
    }

    private static func reset(_ account: String = account) throws {
        known = nil
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychain(status) }
    }

    private enum Stored {
        case enclave(Data, asks: Bool), software(Data, asks: Bool)
        var asks: Bool { switch self { case .enclave(_, let asks), .software(_, let asks): asks } }
    }

    /// Only the app makes a key: the share sheet uses the one that is paired.
    private static func made() throws -> Stored {
        #if SHARE
        throw IdentityError.unpaired
        #else
        try create()
        #endif
    }

    #if targetEnvironment(simulator)
    #if SHARE
    private static let demo: P256.Signing.PrivateKey? = nil
    #else
    private static var demo: P256.Signing.PrivateKey? { Demo.key }
    /// For the share sheet, which isn't started with the demo's settings.
    static func keepDemo() throws {
        guard let demo else { return }
        try forget()
        try save(.software(demo.rawRepresentation, asks: false), account)
    }
    #endif

    /// As phones paired before the setting have it (tests).
    static func makeOld() throws {
        try forget()
        try save(.software(P256.Signing.PrivateKey().rawRepresentation, asks: true), account)
    }
    #endif

    private static func create(_ account: String = account) throws -> Stored {
        let stored: Stored
        if SecureEnclave.isAvailable {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               .privateKeyUsage, &error) else {
                throw error!.takeRetainedValue() as Error
            }
            stored = .enclave(try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation, asks: false)
        } else {
            #if targetEnvironment(simulator)
            stored = .software(P256.Signing.PrivateKey().rawRepresentation, asks: false)
            #else
            throw IdentityError.noEnclave
            #endif
        }
        try save(stored, account)
        return stored
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func item(_ account: String) throws -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data else { throw IdentityError.keychain(status) }
        return data
    }

    private static func stored(_ account: String = account) throws -> Stored? {
        guard let data = try item(account) else { return nil }
        guard let kind = data.first else { throw IdentityError.keychain(errSecDecode) }
        switch kind {
        case 1: return .enclave(data.dropFirst(), asks: true)
        case 3: return .enclave(data.dropFirst(), asks: false)
        #if targetEnvironment(simulator)
        case 2: return .software(data.dropFirst(), asks: false)
        case 4: return .software(data.dropFirst(), asks: true)
        #endif
        default: throw IdentityError.keychain(errSecDecode)
        }
    }

    private static func data(_ stored: Stored) -> Data {
        switch stored {
        case .enclave(let d, let asks): Data([asks ? 1 : 3]) + d
        case .software(let d, let asks): Data([asks ? 4 : 2]) + d
        }
    }

    private static func save(_ stored: Stored, _ account: String) throws { try add(data(stored), account) }

    private static func add(_ data: Data, _ account: String) throws {
        known = nil
        var q = query(account)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }

    enum IdentityError: LocalizedError {
        case noEnclave, keychain(OSStatus), voided, unpaired
        var errorDescription: String? {
            switch self {
            case .noEnclave: "This iPhone has no Secure Enclave."
            #if SHARE
            case .voided: "This iPhone’s key stopped working. Open Corral."
            #else
            case .voided: "This iPhone’s key stopped working, so it made a new one. Pair it with your Mac again."
            #endif
            case .unpaired: "Open Corral and pair this iPhone with your Mac first."
            case .keychain(let s): "The keychain refused the key (\(s))."
            }
        }
    }
}
