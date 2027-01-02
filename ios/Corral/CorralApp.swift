import CorralWire
import Network
import SwiftUI

@main
struct CorralApp: App {
    @UIApplicationDelegateAdaptor private var push: PushDelegate
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var phase
    @State private var wasAway = false

    private func startPush() { Push.shared.start { [weak model] in model?.remotes.filter { $0.state == .ready } ?? [] } }

    var body: some Scene {
        WindowGroup {
            RootView()
                .task { startPush() }
                .environment(model)
                .overlay { PrivacyCover(phase: phase) }
                .onChange(of: Push.shared.tapped, initial: true) { _, note in
                    guard let note else { return }
                    Push.shared.tapped = nil
                    model.open(note: note)
                }
                .onChange(of: phase) { _, now in
                    if now != .inactive { PhoneIdentity.Prompt.shared.settled() }
                    // Connections don't survive the background; they come back when the app does.
                    if now == .background {
                        model.left()
                        PhoneIdentity.lock()
                        Task { await ChatFiles.trim() }
                        wasAway = true
                    }
                    // Only back from the background: Face ID's own sheet makes the app inactive, and a
                    // cancelled check would ask again at once.
                    if now == .active, wasAway {
                        wasAway = false
                        startPush()
                        model.back()
                    }
                }
        }
    }
}

@Observable
final class AppModel {
    let machines: Machines = {
        #if targetEnvironment(simulator)
        if let demo = Demo.machines() { return demo }
        #endif
        return Machines()
    }()
    let drafts: Drafts
    let sender: BotSender
    let seen = LastSeen()
    /// Face ID comes first: nothing shows before it.
    private(set) var isLocked = PhoneIdentity.asks
    /// One per saved machine, rebuilt only when those change: views only read it.
    private(set) var remotes: [Remote] = []

    /// Event-driven: when the network comes back, failed machines try again at once.
    @ObservationIgnored private let path = NWPathMonitor()
    @ObservationIgnored private var online = true

    init() {
        drafts = Drafts()
        sender = BotSender(drafts)
        MediaStore.clearAll()
        rebuild()
        prepareSender()
        if !isLocked { restore() }
        path.pathUpdateHandler = { [weak self] p in
            let now = p.status == .satisfied
            Task { @MainActor in
                guard let self else { return }
                defer { self.online = now }
                if now, !self.online { for r in self.remotes { r.networkReturned() } }
            }
        }
        path.start(queue: .main)
    }

    deinit { path.cancel() }

    func remote(_ id: String) -> Remote? { remotes.first { $0.id == id } }

    func connectAll() {
        if machines.isLocked || drafts.isLocked { unlocked() }
        for r in remotes { Task { await r.connect() } }
    }

    func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            for r in remotes { group.addTask { await r.refresh() } }
        }
        await bots.refresh(self)
    }

    func disconnectAll() {
        for r in remotes { r.disconnect() }
    }

    /// The list as it was when the app was left.
    private func restore() {
        guard !seen.isRead, let was = seen.list() else { return }
        for r in remotes { if let m = was.machines[r.id] { r.restore(m) } }
        let known = Set(machines.all.map(\.pairing.uuidString))
        bots.restore(was.homes.filter { known.contains($0.key) })
    }

    private func unlockedByUser() {
        if isLocked { isLocked = false }
        restore()
    }

    func keepList() {
        let machines = Dictionary(uniqueKeysWithValues: remotes.compactMap { r in r.kept.map { (r.id, $0) } })
        seen.keep(SeenList(machines: machines, homes: bots.kept(Set(self.machines.all.map(\.pairing)))))
    }

    @ObservationIgnored private var isAway = false

    func back() {
        isAway = false
        // Still connected from before: with Face ID that counts for nothing.
        if PhoneIdentity.asks { disconnectAll() }
        connectAll()
    }

    /// In the background now. iOS leaves the app a few seconds: messages on their way go out first.
    func left() {
        isAway = true
        keepList()
        for r in remotes where r.connection > 0 && !r.onlyChats { seen.keep(only: Set(r.sessions.map(\.id)), of: r.owner) }
        isLocked = PhoneIdentity.asks
        guard sender.isBusy else { return disconnectAll() }
        var task = UIBackgroundTaskIdentifier.invalid
        let end: @MainActor @Sendable () -> Void = { [weak self] in
            guard task != .invalid else { return }
            // Or the user is back.
            if let self, self.isAway { self.disconnectAll() }
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        task = UIApplication.shared.beginBackgroundTask(expirationHandler: end)
        guard task != .invalid else { return disconnectAll() }
        Task {
            await sender.rest()
            end()
        }
    }

    /// Its Mac is told first that this iPhone wants no more notes.
    func leave(_ remote: Remote) async {
        if await !Push.shared.leave(remote) {
            notice = Notice(text: "\(remote.name) couldn’t be told. Remove this iPhone there too, in Settings › Mobile, or it keeps notifying you.", failed: true)
        }
        forget(remote.machine)
    }

    /// Used from the next connect on; at once where there is none.
    func setAddresses(_ own: [String], of remote: Remote) {
        guard own != remote.machine.own else { return }
        machines.setOwn(own, of: remote.id)
        rebuild()
        // Not with Face ID after each edit: past the unlock window the user reconnects.
        if remote.state != .ready, PhoneIdentity.isUnlocked { reconnect(remote) }
    }

    func reconnect(_ remote: Remote) {
        // Its page can outlive it: the Mac took the server out.
        guard remotes.contains(where: { $0 === remote }) else { return }
        remote.disconnect()
        Task { await remote.connect() }
    }

    private func forget(_ machine: Machine) {
        machines.remove(machine.id)
        rebuild()
        // No machine left: the next pairing starts with a new key (a way out for one that stopped working).
        if machines.all.isEmpty { try? PhoneIdentity.forget() }
    }

    /// A machine already saved whose pinned host keys this one doesn't share (reinstalled, or not the same).
    func changesKeys(of m: PairingInfo.Machine) -> Bool {
        machines.all.contains { $0.info.id == m.id && $0.info.user == m.user && Set($0.info.hostKeys).isDisjoint(with: m.hostKeys) }
    }

    /// Connecting waits for the pairing sheet to close (Face ID over a closing sheet).
    func paired(_ info: PairingInfo) {
        let ids = machines.add(info)
        drafts.rename(ids)
        for (old, new) in ids { if let name = nicknames.removeValue(forKey: old) { nicknames[new] = name } }
        folded = Set(folded.map { key in
            let parts = key.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
            return ([ids[String(parts[0])] ?? String(parts[0])] + parts.dropFirst().map(String.init)).joined(separator: "|")
        })
        UserDefaults.standard.set(nicknames, forKey: "machineNames")
        UserDefaults.standard.set(Array(folded), forKey: "folded")
        rebuild()
    }

    /// A code scanned again for a pairing: new and changed machines in, none dropped (it lists only the
    /// servers connected at that moment).
    func updated(_ info: PairingInfo) {
        let known = Set(machines.all.filter { $0.pairing == info.phone }.map(\.info.id)).union(info.machines.map(\.id))
        _ = machines.sync(info, known: known, rekey: true)
        rebuild()
    }

    /// A note at the bottom of the home screen (a server the Mac added, a request that failed).
    var notice: Notice?

    struct Notice: Equatable {
        let text: String
        var failed = false
    }
    /// The home screen's stack: search and new sessions open theirs here.
    var stack = NavigationPath()
    let bots = BotsModel()

    /// Names given on this phone only, by machine id.
    @ObservationIgnored private var nicknames: [String: String] = UserDefaults.standard.dictionary(forKey: "machineNames") as? [String: String] ?? [:]

    func rename(_ remote: Remote, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        remote.nickname = name.isEmpty || name == remote.machine.info.name ? nil : name
        nicknames[remote.id] = remote.nickname
        UserDefaults.standard.set(nicknames, forKey: "machineNames")
    }

    /// Folded machines and folders (`machine id` or `machine id|folder path`), as on the Mac's sidebar.
    private(set) var folded: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "folded") ?? [])

    func toggleFold(_ key: String) {
        if folded.remove(key) == nil { folded.insert(key) }
        UserDefaults.standard.set(Array(folded), forKey: "folded")
    }

    /// The connection that reaches Corral on the Mac for `machine`: its own, else another of its pairing.
    func relay(for machine: Machine) -> Remote? {
        if let own = remote(machine.id), own.reachesApp { return own }
        let mates = remotes.filter { $0.machine.pairing == machine.pairing && $0.reachesApp }
        return mates.first { $0.machine.info.isMac } ?? mates.first
    }

    /// One connection per pairing that reaches its Mac, the Mac's own first: a server's relay searches only
    /// that server. In pairing order, so results keep their place.
    var relays: [Remote] {
        var seen = Set<UUID>()
        return remotes.compactMap { r in
            guard seen.insert(r.machine.pairing).inserted else { return nil }
            let mates = remotes.filter { $0.machine.pairing == r.machine.pairing && $0.reachesApp }
            return mates.first { $0.machine.info.isMac } ?? mates.first
        }
    }

    /// Where a session of the Mac's answer lives here (`machine`: "mac" or a server id).
    func machine(_ id: String?, in pairing: UUID) -> Remote? {
        remotes.first { $0.machine.pairing == pairing && $0.machine.info.id == (id ?? PairingInfo.Machine.thisMac) }
    }

    private func synced(_ info: PairingInfo, known: Set<String>) {
        let before = machines.all
        let added = machines.sync(info, known: known)
        guard machines.all != before else { return }
        rebuild()
        if !added.isEmpty {
            notice = Notice(text: added.count == 1 ? "\(added[0]) added from your Mac" : "\(added.count) servers added from your Mac")
        }
        connectAll()
    }

    /// Started while the iPhone was locked: what is saved can be read now.
    private func unlocked() {
        machines.load()
        drafts.load()
        rebuild()
        if !isLocked { restore() }
    }

    private func rebuild() {
        let old = Dictionary(uniqueKeysWithValues: remotes.map { ($0.id, $0) })
        remotes = machines.all.map { m in
            if let r = old[m.id] {
                if r.machine != m { r.machine = m }
                return r
            }
            let r = Remote(machine: m)
            r.nickname = nicknames[m.id]
            r.onReady = { [weak self, weak r] in
                self?.sender.connected()
                if let r { Task { await Push.shared.tell(r) } }
            }
            r.seen = seen
            r.onUnlock = { [weak self] in self?.unlockedByUser() }
            r.onNarrowed = { [weak self, weak r] in
                guard let self, let r else { return }
                if r.machine.info.isMac, r.state != .connecting { self.bots.forget(r.machine.pairing, self) }
                self.keepList()
            }
            r.onChats = { [weak self] in self?.bots.changes += 1 }
            r.onMachines = { [weak self] info, known in self?.synced(info, known: known) }
            return r
        }
        let kept = Set(remotes.map(ObjectIdentifier.init))
        for r in old.values where !kept.contains(ObjectIdentifier(r)) { r.disconnect() }
        // None known isn't none there.
        guard !machines.isLocked else { return }
        // Names, folds and drafts of forgotten machines go with them.
        let ids = Set(remotes.map(\.id))
        drafts.keep(machines: ids)
        seen.keep(owners: Set(remotes.map(\.owner)).union(machines.all.map { .bots($0.pairing) }))
        if remotes.count < old.count { keepList() }
        Push.shared.keep(pairings: Set(machines.all.map(\.pairing)))
        PushFaces.keep(pairings: Set(machines.all.map(\.pairing)))
        bots.share(self)
        let nameCount = nicknames.count
        nicknames = nicknames.filter { ids.contains($0.key) }
        if nicknames.count != nameCount { UserDefaults.standard.set(nicknames, forKey: "machineNames") }
        let keptFolds = folded.filter { $0 == MachineList.botsFold || ids.contains(String($0.split(separator: "|", maxSplits: 1)[0])) }
        if keptFolds != folded {
            folded = keptFolds
            UserDefaults.standard.set(Array(folded), forKey: "folded")
        }
    }
}

/// With Face ID required, the app switcher's snapshot shows no terminal. Not over Face ID's own sheet (the app is inactive
/// then too), but always once in the background, even if Face ID was still up. Comes at once, fades away.
private struct PrivacyCover: View {
    let phase: ScenePhase

    private var covered: Bool {
        phase != .active && PhoneIdentity.asks && (phase == .background || !PhoneIdentity.Prompt.shared.showing)
    }

    var body: some View {
        ZStack {
            if covered {
                Rectangle().fill(.regularMaterial).ignoresSafeArea()
                    .overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary).accessibilityIdentifier("privacyCover") }
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(covered ? nil : .easeOut(duration: 0.15), value: covered)
        .allowsHitTesting(covered)
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var pairing = false
    @State private var settings = false
    @State private var creating = false
    @State private var renewing = false
    /// Pairing waits for the settings sheet to go.
    @State private var pairAfterSettings = false
    private var isLocked: Bool { model.isLocked && !model.machines.all.isEmpty }

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.stack) {
            Group {
                if model.machines.all.isEmpty {
                    Welcome { pairing = true }.transition(.opacity)
                } else {
                    MachineList().transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.35), value: model.machines.all.isEmpty)
            // No title: the buttons share the bar with the list's top.
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !model.machines.all.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Settings", systemImage: "gearshape") { settings = true }
                    }
                    if !model.onlyChats {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("New Session", systemImage: "plus") {
                                guard !model.relays.isEmpty else { return model.notice = .init(text: "Not connected. A new session needs your Mac or a server.", failed: true) }
                                creating = true
                            }
                                .accessibilityIdentifier("newSession")
                        }
                    }
                }
            }
            .sheet(isPresented: $pairing, onDismiss: {
                renewing = false
                model.connectAll()
            }) { PairView(renewing: renewing) }
            .sheet(isPresented: $creating) { NewSessionView() }
            .sheet(isPresented: $settings, onDismiss: {
                if pairAfterSettings { pairing = true }
                pairAfterSettings = false
            }) { PhoneSettingsView {
                renewing = $0
                pairAfterSettings = true
            } }
        }
        .accessibilityHidden(isLocked)
        .overlay {
            if isLocked {
                ContentUnavailableView {
                    Label("Corral Is Locked", systemImage: "lock.fill")
                } actions: {
                    Button("Unlock") { model.connectAll() }.buttonStyle(.glassProminent).tint(Theme.accentFill)
                }
                .background(Color(.systemBackground))
            }
        }
        // Not the list's: a tapped note opens above it.
        .task { model.connectAll() }
        .overlay(alignment: .bottom) {
            if let notice = model.notice {
                Label(notice.text, systemImage: notice.failed ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: notice) {
                        AccessibilityNotification.Announcement(notice.text).post()
                        // A newer note cancels this one's wait: it mustn't clear that one.
                        guard (try? await Task.sleep(for: .seconds(4))) != nil else { return }
                        model.notice = nil
                    }
            }
        }
        .animation(.spring(duration: 0.4), value: model.notice)
        .tint(Theme.accent)
    }
}

private struct Welcome: View {
    let pair: () -> Void
    @ScaledMetric(relativeTo: .largeTitle) private var titleSize = 34.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Image(systemName: "macbook.and.iphone")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(Theme.accent)
                .symbolEffect(.bounce, options: .nonRepeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
            VStack(spacing: 10) {
                Text("Your agents,\nin your pocket")
                    .font(.system(size: titleSize, weight: .bold, design: .rounded))
                    .multilineTextAlignment(.center)
                Text("Watch and control sessions directly from your phone, connected via Tailscale or your local network.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            Spacer()
            Button(action: pair) {
                Text("Pair with a Mac").font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .tint(Theme.accentFill)
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        .padding()
    }
}
