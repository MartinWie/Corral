import CorralWire
import CryptoKit
import CryptoTokenKit
import Foundation
import LocalAuthentication
import NIOSSH
import Security
import UIKit

/// This phone's SSH key: P-256 in the Secure Enclave, usable only after Face ID or the passcode. The
/// keychain keeps the Enclave's wrapped handle (useless on any other device). The simulator has no
/// Enclave: it gets a software key there, never on a device.
enum PhoneIdentity {
    /// How long one check covers new connections: the unlocked key is kept that long.
    static let reuseWindow: TimeInterval = 300

    private static let account = "phone-key"
    private static let service = "dev.corral.identity"

    /// The public point (x9.63, 65 bytes), created on first use.
    static func publicPoint() throws -> Data {
        #if targetEnvironment(simulator)
        if let demo = Demo.key { return demo.publicKey.x963Representation }
        #endif
        switch try stored() ?? create() {
        case .enclave(let data):
            return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data).publicKey.x963Representation
        case .software(let data):
            return try P256.Signing.PrivateKey(rawRepresentation: data).publicKey.x963Representation
        }
    }

    /// Only touched on the main actor; the Task hands it back once.
    private struct Unlocked: @unchecked Sendable {
        let key: NIOSSHPrivateKeyBox
        let context: LAContext
    }

    private static var unlocked: (key: NIOSSHPrivateKeyBox, context: LAContext, until: Date)?
    /// Unlocked now (no Face ID needed to connect).
    static var isUnlocked: Bool { unlocked.map { $0.until > Date() } ?? false }

    /// Bumped by `lock()`: an unlock finishing after it isn't kept.
    private static var lockGeneration = 0
    private static var unlocking: Task<Unlocked, Error>?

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
            if UIApplication.shared.applicationState == .active { showing = false }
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
        if let running = unlocking { return try await running.value.key }
        let task = Task { () throws -> Unlocked in
            let context = LAContext()
            #if targetEnvironment(simulator)
            // The simulator has no Face ID to ask; its key is a software one anyway.
            if let demo = Demo.key { return Unlocked(key: NIOSSHPrivateKeyBox(key: NIOSSHPrivateKey(p256Key: demo)), context: context) }
            #else
            try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            #endif
            let key: NIOSSHPrivateKey
            switch try stored() ?? create() {
            case .enclave(let data):
                do {
                    let enclave = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data, authenticationContext: context)
                    _ = try enclave.signature(for: Data("corral".utf8))
                    key = NIOSSHPrivateKey(secureEnclaveP256Key: enclave)
                } catch where Self.gone(error) {
                    // Gone from the Enclave: replace it, the Mac needs the new one.
                    try reset()
                    _ = try create()
                    throw IdentityError.voided
                }
            case .software(let data):
                key = NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: data))
            }
            return Unlocked(key: NIOSSHPrivateKeyBox(key: key), context: context)
        }
        unlocking = task
        Prompt.shared.begin()
        defer {
            unlocking = nil
            Prompt.shared.end()
        }
        let started = lockGeneration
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
    }

    private static func reset() throws {
        let status = SecItemDelete(query() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw IdentityError.keychain(status) }
    }

    private enum Stored { case enclave(Data), software(Data) }

    private static func create() throws -> Stored {
        let stored: Stored
        if SecureEnclave.isAvailable {
            var error: Unmanaged<CFError>?
            guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                               [.privateKeyUsage, .userPresence], &error) else {
                throw error!.takeRetainedValue() as Error
            }
            stored = .enclave(try SecureEnclave.P256.Signing.PrivateKey(accessControl: access).dataRepresentation)
        } else {
            #if targetEnvironment(simulator)
            stored = .software(P256.Signing.PrivateKey().rawRepresentation)
            #else
            throw IdentityError.noEnclave
            #endif
        }
        try save(stored)
        return stored
    }

    private static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static func stored() throws -> Stored? {
        var q = query()
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = out as? Data, let kind = data.first else {
            throw IdentityError.keychain(status)
        }
        switch kind {
        case 1: return .enclave(data.dropFirst())
        #if targetEnvironment(simulator)
        case 2: return .software(data.dropFirst())
        #endif
        default: throw IdentityError.keychain(errSecDecode)
        }
    }

    private static func save(_ stored: Stored) throws {
        var q = query()
        switch stored {
        case .enclave(let d): q[kSecValueData as String] = Data([1]) + d
        case .software(let d): q[kSecValueData as String] = Data([2]) + d
        }
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw IdentityError.keychain(status) }
    }

    enum IdentityError: LocalizedError {
        case noEnclave, keychain(OSStatus), voided
        var errorDescription: String? {
            switch self {
            case .noEnclave: "This iPhone has no Secure Enclave."
            case .voided: "This iPhone’s key stopped working, so it made a new one. Pair it with your Mac again."
            case .keychain(let s): "The keychain refused the key (\(s))."
            }
        }
    }
}
