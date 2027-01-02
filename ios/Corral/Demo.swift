#if targetEnvironment(simulator)
import CorralWire
import CryptoKit
import Foundation
import Synchronization
import UIKit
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
        let face = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 128)).pngData { c in
            UIColor.systemTeal.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in
            for (n, headline) in ["", "Needs permission", "#team"].enumerated() {
                let note = UNMutableNotificationContent()
                (note.title, note.subtitle, note.body, note.threadIdentifier) = ("Ada", headline, "Note from a bot", "bot \(n)")
                note.userInfo = ["pairing": UUID().uuidString, "bot": UUID().uuidString]
                let shown = PushContent.message(note) { _, _ in face } ?? note
                UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "bot \(n)", content: shown, trigger: UNTimeIntervalNotificationTrigger(timeInterval: 10, repeats: false)))
            }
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

    /// Face ID is required, and doesn't pass while this file is there.
    private nonisolated static let noFace = env["CORRAL_DEMO_LOCKED"]
    nonisolated static var asksFace: Bool { noFace != nil }
    nonisolated static var refusesFace: Bool { noFace.map(FileManager.default.fileExists(atPath:)) ?? false }

    static let key: P256.Signing.PrivateKey? = {
        guard let b64 = env["CORRAL_DEMO_KEY"], let pem = Data(base64Encoded: b64) else { return nil }
        return try? P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
    }()

    /// Pairing codes, one per line.
    nonisolated static var pairings: [PairingInfo]? {
        env["CORRAL_DEMO_PAIRING"].map { $0.split(separator: "\n").compactMap { PairingInfo(qr: String($0)) } }
    }

    /// `CORRAL_DEMO_HOME`: the same after the app was ended.
    nonisolated static let directory = FileManager.default.temporaryDirectory.appending(path: "demo-" + (env["CORRAL_DEMO_HOME"] ?? UUID().uuidString))

    static func machines() -> Machines? {
        guard let pairings else { return nil }
        let m = Machines(directory: directory)
        for p in pairings { m.add(p) }
        return m
    }
}

/// Speaks its lines a word at a time, with a pause after each, until it is stopped.
nonisolated final class ScriptedSpeech: SoundSource, Recognizer {
    private let lines = ["Please check the login page.", "Then run the tests again."]
    private let step: Duration = .milliseconds(180)
    private let running = Mutex<(run: UUID, out: AsyncStream<Sound>.Continuation)?>(nil)

    func start(_ run: UUID, level: @escaping @MainActor @Sendable (Double) -> Void) async throws -> AsyncStream<Sound> {
        let (stream, out) = AsyncStream<Sound>.makeStream()
        running.withLock { $0 = (run, out) }
        let voice = Task {
            while !Task.isCancelled {
                await level(.random(in: 0.2...0.9))
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
        out.onTermination = { _ in voice.cancel() }
        return stream
    }

    func stop(_ run: UUID) async {
        running.withLock { r in
            guard r?.run == run else { return }
            r?.out.finish()
            r = nil
        }
    }

    func loaded(_ progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> any Recognizer { self }

    func hear(_ sound: AsyncStream<Sound>, _ take: @escaping @MainActor @Sendable (_ words: String, _ done: Bool) -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [lines, step] in
                for line in lines {
                    let words = line.split(separator: " ")
                    for n in 1...words.count {
                        try await Task.sleep(for: step)
                        await take(words.prefix(n).joined(separator: " "), n == words.count)
                    }
                    try await Task.sleep(for: step * 4)
                }
                try await Task.sleep(for: .seconds(3600))
            }
            group.addTask { for await _ in sound {} }
            // Whatever ends the sound ends it.
            try await group.next()
            group.cancelAll()
        }
    }
}

#endif
