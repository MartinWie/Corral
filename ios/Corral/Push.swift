import CorralWire
import SwiftUI
import UserNotifications

/// Notifications on this iPhone (Settings): off until turned on. Apple's address for this app goes to each paired Mac,
/// with the key it seals notes with.
@Observable
final class Push {
    static let shared = Push()

    enum State: Equatable {
        case off
        /// iOS's question, or Apple's address, is on its way.
        case asking
        case on(token: String)
        /// Turned off for Corral in iOS's Settings.
        case denied
        case failed(String)
    }

    /// What a Mac said to it.
    enum Answer: Equatable { case on, macOff, noRelay, failed(String) }

    private(set) var state = State.off
    private(set) var answers: [UUID: Answer] = [:]
    /// The chat or session on screen, by its notes' thread.
    private(set) var viewing: String?
    /// A tapped note, until the app opened it.
    var tapped: [String: String]?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var connected: () -> [Remote] = { [] }
    /// Macs that have this iPhone's address: told when it is turned off, also later.
    @ObservationIgnored private var known: Set<String> {
        get { Set(defaults.stringArray(forKey: "pushKnown") ?? []) }
        set { defaults.set(Array(newValue), forKey: "pushKnown") }
    }

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    var wanted: Bool {
        get { defaults.bool(forKey: "push") }
        set { defaults.set(newValue, forKey: "push") }
    }

    /// At launch and when the app comes back: Apple may have given it another address.
    func start(_ remotes: @escaping () -> [Remote]) {
        connected = remotes
        if wanted { Task { await register(asks: false) } }
    }

    func turn(_ on: Bool) async {
        wanted = on
        guard !on else { return await register(asks: true) }
        state = .off
        answers = [:]
        UIApplication.shared.unregisterForRemoteNotifications()
        for r in connected() { await tell(r) }
    }

    private func register(asks: Bool) async {
        let center = UNUserNotificationCenter.current()
        if case .on = state {} else { state = .asking }
        var allowed = await center.notificationSettings().authorizationStatus
        if allowed == .notDetermined, asks { allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) == true ? .authorized : .denied }
        guard wanted else { return }
        guard [.authorized, .provisional, .ephemeral].contains(allowed) else { return state = .denied }
        UIApplication.shared.registerForRemoteNotifications()
    }

    func registered(_ token: Data) {
        guard wanted else { return }
        state = .on(token: token.map { String(format: "%02x", $0) }.joined())
        for r in connected() { Task { await tell(r) } }
    }

    func failed(_ why: String) { if wanted { state = .failed(why) } }

    /// Builds from Xcode have an address at Apple's test servers.
    static var sandbox: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// Tells a connected Mac where notes go, or that none are wanted. Servers learn it from their Mac.
    func tell(_ remote: Remote) async {
        let pairing = remote.machine.pairing
        guard remote.machine.info.isMac, remote.reachesApp else { return }
        if !wanted {
            guard known.contains(pairing.uuidString), (try? await remote.app(["cmd": "push", "off": true])) != nil, !wanted else { return }
            known.remove(pairing.uuidString)
            PushKeys.forget(pairing)
            return
        }
        guard case .on(let token) = state else { return }
        guard let key = PushKeys.key(for: pairing) else { return answers[pairing] = .failed("The keychain refused the key.") }
        func ask(_ key: Data) async throws -> Message { try await remote.app(["cmd": "push"].merging(PushTarget(token: token, sandbox: Self.sandbox, key: key).wire) { $1 }) }
        do {
            var r = try await ask(key)
            // A server that was removed from the Mac knows it.
            if r["state"] as? String == "renew", let new = PushKeys.renew(pairing) { r = try await ask(new) }
            guard wanted else { return }
            known.insert(pairing.uuidString)
            answers[pairing] = switch r["state"] as? String { case "macOff": .macOff; case "noRelay": .noRelay; default: .on }
        } catch { answers[pairing] = .failed(error.localizedDescription) }
    }

    /// Before its Mac is forgotten here. False: it couldn't be told, and goes on sending.
    func leave(_ remote: Remote) async -> Bool {
        guard remote.machine.info.isMac, known.contains(remote.machine.pairing.uuidString) else { return true }
        guard remote.reachesApp else { return false }
        return (try? await remote.app(["cmd": "push", "off": true], timeout: .seconds(4))) != nil
    }

    /// Pairings that are gone.
    func keep(pairings: Set<UUID>) {
        for id in PushKeys.all().keys where !pairings.contains(id) { PushKeys.forget(id) }
        known = known.filter { UUID(uuidString: $0).map(pairings.contains) ?? false }
        answers = answers.filter { pairings.contains($0.key) }
    }

    // MARK: Notes

    func show(_ thread: String) {
        viewing = thread
        Task {
            let center = UNUserNotificationCenter.current()
            let seen = await center.deliveredNotifications().filter { $0.request.content.threadIdentifier == thread }.map(\.request.identifier)
            if !seen.isEmpty { center.removeDeliveredNotifications(withIdentifiers: seen) }
        }
    }

    func hide(_ thread: String) { if viewing == thread { viewing = nil } }
}

final class PushDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        #if targetEnvironment(simulator)
        Demo.postNotes()
        try? PhoneIdentity.keepDemo()
        #endif
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data) { Push.shared.registered(token) }
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) { Push.shared.failed(error.localizedDescription) }

    // Not the `async` variants: those answer on a background thread, and UIKit ends the app for it when a note is tapped.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent note: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        let thread = note.request.content.threadIdentifier
        nonisolated(unsafe) let done = done
        // What is on screen needs no banner.
        DispatchQueue.main.async { done(Push.shared.viewing == thread ? [] : [.banner, .list, .sound]) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo.reduce(into: [String: String]()) { out, e in
            if let k = e.key as? String, let v = e.value as? String { out[k] = v }
        }
        nonisolated(unsafe) let done = done
        DispatchQueue.main.async {
            Push.shared.tapped = info
            done()
        }
    }
}

/// Settings › Notifications.
struct PushSection: View {
    @Environment(AppModel.self) private var model
    private var push: Push { .shared }
    @State private var on = Push.shared.wanted

    var body: some View {
        Section {
            Toggle("Notifications", isOn: $on)
                .onChange(of: on) { _, now in Task { await push.turn(now) } }
            if on, push.state == .denied {
                Button("Allow in iOS Settings", systemImage: "gear") {
                    if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
        } footer: { Text(footer) }
    }

    private var footer: String {
        guard on else { return "When an agent needs you or a bot writes, while you are away from your Mac. Also turn it on there: Settings › Notifications › iPhone." }
        switch push.state {
        case .off, .asking: return "Asking Apple for this iPhone’s address…"
        case .denied: return "iOS doesn’t let Corral notify you."
        case .failed(let why): return "Apple gave no address: \(why)"
        case .on: break
        }
        let macs = model.remotes.filter { $0.machine.info.isMac }
        return macs.map { mac in
            switch push.answers[mac.machine.pairing] {
            case nil: "\(mac.name): connect to it once to finish."
            case .on?: "\(mac.name): on."
            case .macOff?: "\(mac.name): turn it on there too, in Settings › Notifications › iPhone."
            case .noRelay?: "\(mac.name): it has no relay yet. Enter one there in Settings › Notifications › iPhone."
            case .failed(let why)?: "\(mac.name): \(why)"
            }
        }.joined(separator: "\n")
    }
}

extension View {
    /// Its notes need no banner while it is on screen, and leave Notification Center.
    func pushThread(_ thread: String) -> some View {
        onAppear { Push.shared.show(thread) }.onDisappear { Push.shared.hide(thread) }
    }
}

extension AppModel {
    /// The session or chat of a tapped note; false: its machine is gone.
    @discardableResult
    func open(note: [String: String]) -> Bool {
        guard let pairing = note["pairing"].flatMap(UUID.init(uuidString:)) else { return false }
        func id(_ key: String) -> UUID? { note[key].flatMap(UUID.init(uuidString:)) }
        var path = NavigationPath()
        if let room = id("room"), machines.all.contains(where: { $0.pairing == pairing }) {
            path.append(BotLink(pairing: pairing, room: room, thread: id("thread")))
        } else if let session = id("session"), let remote = machine(note["machine"], in: pairing) {
            path.append(SessionLink(machine: remote.id, session: session))
        } else { return false }
        stack = path
        return true
    }
}
