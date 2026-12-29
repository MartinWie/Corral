#if targetEnvironment(simulator)
import CorralWire
import CryptoKit
import Foundation
import UserNotifications

/// Simulator only (screenshots, UI tests): a key and pairing codes from the environment
/// (scripts/ios-demo.sh), kept apart from the simulator's own saved machines.
enum Demo {
    nonisolated static let env = ProcessInfo.processInfo.environment

    /// A note while the app is open, one to tap from the Home Screen and one once the app was ended (`testNotificationTap`).
    static func postNotes() {
        guard env["CORRAL_NOTES"] != nil else { return }
        // As the Mac sends them; the session is gone by now.
        let info = ["pairing": machines()?.all.first?.pairing.uuidString ?? UUID().uuidString, "session": UUID().uuidString]
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            for (name, wait) in [("Note while open", 4.0), ("Note to tap", 14.0), ("Note to start it", 45.0)] {
                let note = UNMutableNotificationContent()
                note.title = "Corral"
                note.body = name
                note.threadIdentifier = name
                note.userInfo = info
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: name, content: note, trigger: UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)))
            }
        }
    }

    static let key: P256.Signing.PrivateKey? = {
        guard let b64 = env["CORRAL_DEMO_KEY"], let pem = Data(base64Encoded: b64) else { return nil }
        return try? P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
    }()

    /// Pairing codes, one per line.
    nonisolated static var pairings: [PairingInfo]? {
        env["CORRAL_DEMO_PAIRING"].map { $0.split(separator: "\n").compactMap { PairingInfo(qr: String($0)) } }
    }

    nonisolated static let directory = FileManager.default.temporaryDirectory.appending(path: "demo-\(UUID().uuidString)")

    static func machines() -> Machines? {
        guard let pairings else { return nil }
        let m = Machines(directory: directory)
        for p in pairings { m.add(p) }
        return m
    }
}
#endif
