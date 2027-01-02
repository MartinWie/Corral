import CorralWire
import LocalAuthentication
import SwiftUI

/// What the phone asks Corral on the Mac for (through a machine's server): search, new sessions.
enum SearchScope: String, CaseIterable, Identifiable {
    case all, open, closed
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All"
        case .open: "Open"
        case .closed: "Closed"
        }
    }
}

struct SearchResult: Identifiable {
    let key: String
    let pairing: UUID
    let machine: String
    let agent: String
    let title: String
    let place: String
    let server: String?
    let session: UUID?
    let updated: Date?
    let snippet: String?
    var id: String { pairing.uuidString + key }

    init?(_ e: [String: Any], pairing: UUID) {
        guard let key = e["key"] as? String else { return nil }
        self.key = key
        self.pairing = pairing
        machine = e["machine"] as? String ?? PairingInfo.Machine.thisMac
        agent = e["agent"] as? String ?? ""
        title = (e["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Untitled"
        place = e["place"] as? String ?? "outside"
        server = e["server"] as? String
        session = (e["session"] as? String).flatMap(UUID.init(uuidString:))
        updated = (e["updated"] as? Double).map(Date.init(timeIntervalSince1970:))
        snippet = e["snippet"] as? String
    }
}

enum Agents {
    static func name(_ agent: String) -> String {
        switch agent {
        case "claude": "Claude"
        case "codex": "Codex"
        case "opencode": "OpenCode"
        case "pi": "PI"
        case "shell", "": "Shell"
        default: agent.prefix(1).uppercased() + agent.dropFirst()
        }
    }

    static func symbol(_ agent: String) -> String {
        agent == "shell" || agent.isEmpty ? "terminal" : "sparkle"
    }
}

/// The Mac's search over open, closed and outside conversations, as its search panel ranks them.
@Observable
final class SearchModel {
    var query = ""
    var scope = SearchScope.all
    private(set) var results: [SearchResult] = []
    private(set) var searching = false
    private(set) var failure: String?
    /// The latest run: an older one ending late mustn't clear `searching`.
    @ObservationIgnored private var runs = 0

    /// Debounced by the caller's task id; each pairing's Mac answers for its own machines.
    func run(_ model: AppModel) async {
        runs += 1
        let mine = runs
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        searching = !q.isEmpty
        defer { if runs == mine { searching = false } }
        guard !q.isEmpty else {
            results = []
            failure = nil
            return
        }
        guard (try? await Task.sleep(for: .milliseconds(220))) != nil else { return }
        let relays = model.relays
        guard !relays.isEmpty else {
            failure = "Not connected to your Mac."
            return
        }
        let scope = scope.rawValue
        let asks = relays.map { r in
            Task { () -> ([SearchResult], String?) in
                do {
                    let reply = try await r.app(["cmd": "search", "query": q, "scope": scope])
                    return ((reply["results"] as? [[String: Any]] ?? []).compactMap { SearchResult($0, pairing: r.machine.pairing) }, nil)
                } catch {
                    return ([], error.localizedDescription)
                }
            }
        }
        var found: [SearchResult] = []
        var error: String?
        for ask in asks {
            let (part, e) = await withTaskCancellationHandler { await ask.value } onCancel: { ask.cancel() }
            found += part
            error = error ?? e
        }
        guard !Task.isCancelled else { return }
        results = found
        failure = found.isEmpty ? error : nil
    }
}

struct SearchResults: View {
    @Environment(AppModel.self) private var model
    let search: SearchModel
    @State private var opening: String?

    var body: some View {
        Group {
            if let failure = search.failure {
                ContentUnavailableView("Can’t Search", systemImage: "exclamationmark.magnifyingglass", description: Text(failure))
            } else if search.results.isEmpty, !search.searching {
                ContentUnavailableView.search(text: search.query)
            } else {
                ForEach(search.results) { r in
                    Button { open(r) } label: { ResultRow(result: r, machine: machineName(r), opening: opening == r.id) }
                        .buttonStyle(.plain)
                        .disabled(opening != nil)
                }
            }
        }
        .animation(.snappy, value: search.results.map(\.id))
    }

    private func machineName(_ r: SearchResult) -> String? {
        guard model.remotes.count > 1 else { return nil }
        return model.machine(r.machine, in: r.pairing)?.name ?? r.server
    }

    /// Open: straight in. Closed or outside: the Mac reopens or resumes it (without leaving what it shows).
    private func open(_ r: SearchResult) {
        if r.place == "open", let s = r.session, let remote = model.machine(r.machine, in: r.pairing), remote.sessions.contains(where: { $0.id == s }) {
            return model.stack.append(SessionLink(machine: remote.id, session: s))
        }
        guard let target = model.machine(r.machine, in: r.pairing), let relay = model.relay(for: target.machine) else {
            model.notice = .init(text: "Not connected to that machine.", failed: true)
            return
        }
        opening = r.id
        Task {
            defer { opening = nil }
            do {
                let reply = try await relay.app(["cmd": "open", "key": r.key], timeout: .seconds(20))
                guard let s = (reply["session"] as? String).flatMap(UUID.init(uuidString:)),
                      let remote = model.machine(reply["machine"] as? String, in: r.pairing) else { return }
                guard await remote.waitForSession(s) else {
                    return model.notice = .init(text: "It opened on the Mac but didn’t show up here.", failed: true)
                }
                model.stack.append(SessionLink(machine: remote.id, session: s))
            } catch {
                model.notice = .init(text: error.localizedDescription, failed: true)
            }
        }
    }
}

private struct ResultRow: View {
    let result: SearchResult
    let machine: String?
    let opening: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(Color.secondary.opacity(0.12)).frame(width: 30, height: 30)
                if opening {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: Agents.symbol(result.agent)).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(result.title).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 8)
                    if let d = result.updated {
                        Text(d, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if let s = result.snippet, !s.isEmpty {
                    Text(Self.highlighted(s)).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                }
                HStack(spacing: 6) {
                    if result.place == "open" {
                        Circle().fill(Theme.done).frame(width: 6, height: 6)
                    }
                    Text(([machine, Agents.name(result.agent), result.place == "open" ? "Open" : "Closed"] as [String?]).compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }

    /// The Mac marks matches with \u{1}…\u{2}.
    static func highlighted(_ s: String) -> AttributedString {
        var out = AttributedString()
        var bold = false
        var run = ""
        func flush() {
            var a = AttributedString(run)
            if bold {
                a.foregroundColor = .primary
                a.inlinePresentationIntent = .stronglyEmphasized
            }
            out += a
            run = ""
        }
        for ch in s.replacingOccurrences(of: "\n", with: " ") {
            if ch == "\u{1}" || ch == "\u{2}" {
                flush()
                bold = ch == "\u{1}"
            } else {
                run.append(ch)
            }
        }
        flush()
        return out
    }
}

/// The agents and folders a machine offers for a new session.
@Observable
final class SessionPlaces {
    private(set) var agents: [String] = []
    private(set) var dirs: [String] = []
    private(set) var loading = false
    var agent: String?
    var failure: String?

    /// Called off once another machine is chosen: an answer that still comes is the wrong machine's.
    func load(_ ask: () async throws -> Message) async {
        loading = true
        // Another machine's mustn't stay up meanwhile.
        agents = []
        dirs = []
        do {
            let r = try await ask()
            guard !Task.isCancelled else { return }
            agents = r["agents"] as? [String] ?? []
            dirs = r["dirs"] as? [String] ?? []
            if agent.map({ !agents.contains($0) }) ?? true { agent = agents.first }
            failure = nil
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
        loading = false
    }
}

/// "+": a session on one of the machines, with an agent and folder the Mac offers.
struct NewSessionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var machineId: String?
    @State private var places = SessionPlaces()
    @State private var folder = ""
    @State private var starting = false

    /// Machines this phone may start sessions on, that reach their Mac.
    private var machines: [Remote] {
        model.remotes.filter { $0.canType && $0.state == .ready && model.relay(for: $0.machine) != nil }
    }

    private var target: Remote? { machines.first { $0.id == machineId } }

    var body: some View {
        NavigationStack {
            Form {
                if machines.isEmpty {
                    ContentUnavailableView("No Machine Ready", systemImage: "desktopcomputer",
                                           description: Text("New sessions need a connected machine with full access and the latest Corral on your Mac."))
                } else {
                    if machines.count > 1 {
                        Section("Machine") {
                            Picker("Machine", selection: $machineId) {
                                ForEach(machines) { Text($0.name).tag(Optional($0.id)) }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        }
                    }
                    Section("Agent") {
                        if places.loading {
                            ProgressView().frame(maxWidth: .infinity)
                        } else {
                            AgentGrid(agents: places.agents, selection: $places.agent)
                        }
                    }
                    if !places.agents.isEmpty {
                        Section {
                            TextField("Path on \(target?.name ?? "the machine")", text: $folder)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.body.monospaced())
                            ForEach(places.dirs, id: \.self) { d in
                                Button { folder = d } label: {
                                    HStack {
                                        Text(Self.short(d)).font(.callout.monospaced()).lineLimit(1).truncationMode(.head)
                                        Spacer()
                                        if folder == d { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                                    }
                                    .contentShape(.rect)
                                }
                                .buttonStyle(.plain)
                            }
                        } header: {
                            Text("Folder")
                        } footer: {
                            Text("Empty: the agent’s default folder. ~ is the home folder there.")
                        }
                    }
                    if let failure = places.failure {
                        Section { Text(failure).foregroundStyle(Theme.failed) }
                    }
                }
            }
            .navigationTitle("New Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start", systemImage: "checkmark") { start() }
                        .disabled(places.agent == nil || target == nil || starting)
                }
            }
            .task(id: machineId) { await loadPlaces() }
            .onAppear { if machineId == nil { machineId = (machines.first { $0.machine.info.isMac } ?? machines.first)?.id } }
        }
    }

    private static func short(_ path: String) -> String {
        let home = path.split(separator: "/").prefix(2).joined(separator: "/")
        return path.hasPrefix("/Users/") || path.hasPrefix("/home/") ? "~" + path.dropFirst(home.count + 1) : path
    }

    private func loadPlaces() async {
        guard let target, let relay = model.relay(for: target.machine) else { return }
        await places.load { try await relay.app(["cmd": "places", "machine": target.machine.info.id]) }
    }

    private func start() {
        guard let target, let agent = places.agent, let relay = model.relay(for: target.machine) else { return }
        starting = true
        Task {
            defer { starting = false }
            do {
                let path = folder.trimmingCharacters(in: .whitespaces)
                let r = try await relay.app(["cmd": "new", "agent": agent, "cwd": path, "machine": target.machine.info.id], timeout: .seconds(20))
                guard let s = (r["session"] as? String).flatMap(UUID.init(uuidString:)) else { return }
                guard await target.waitForSession(s) else {
                    places.failure = "It started on the Mac but didn’t show up here."
                    return
                }
                dismiss()
                model.stack.append(SessionLink(machine: target.id, session: s))
            } catch {
                places.failure = error.localizedDescription
            }
        }
    }
}

private struct AgentGrid: View {
    let agents: [String]
    @Binding var selection: String?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], spacing: 8) {
            ForEach(agents, id: \.self) { a in
                let on = selection == a
                Button { selection = a } label: {
                    VStack(spacing: 6) {
                        Image(systemName: Agents.symbol(a)).font(.title3)
                        Text(Agents.name(a)).font(.subheadline.weight(.medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 64)
                    .foregroundStyle(on ? Color.white : Color.primary)
                    .background(on ? Theme.accent : Color.secondary.opacity(0.1), in: .rect(cornerRadius: 14))
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .animation(.snappy, value: selection)
        .padding(.vertical, 4)
    }
}

/// The phone's own settings.
struct PhoneSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("rawTerminal") private var rawTerminal = false
    /// True: with a new key.
    let pair: (Bool) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Raw Terminal View", isOn: $rawTerminal)
                } footer: {
                    Text("Shows agent sessions as their terminal instead of the conversation. Shells always show their terminal.")
                }
                PushSection()
                DictationSection()
                AppIconSection()
                FaceIDSection {
                    dismiss()
                    pair(true)
                }
                Section {
                    Button("Pair with a Mac", systemImage: "qrcode.viewfinder") {
                        dismiss()
                        pair(false)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", systemImage: "checkmark") { dismiss() } }
            }
        }
    }
}

/// The icon on the Home Screen; iOS confirms a change itself.
struct AppIconSection: View {
    /// Those of the asset catalog, each with a small `Preview…` image: iOS doesn't let an app load its icons.
    static let icons: [(name: String?, title: String)] = [(nil, "Coral"), ("Cute", "Cute coral"), ("OnlyCoral", "Coral without terminal"), ("OnlyCoralLight", "Light"), ("OnlyCoralBlack", "Black")]
    static func preview(_ name: String?) -> String { "Preview" + (name ?? "AppIcon") }

    @State private var chosen = UIApplication.shared.alternateIconName
    @State private var failure: String?

    var body: some View {
        Section {
            HStack(spacing: 0) {
                ForEach(Self.icons, id: \.title) { icon in
                    Button { choose(icon.name) } label: {
                        Image(Self.preview(icon.name))
                            .resizable()
                            .frame(width: 48, height: 48)
                            .clipShape(.rect(cornerRadius: 11))
                            .padding(3)
                            .overlay { if icon.name == chosen { RoundedRectangle(cornerRadius: 14).stroke(Theme.accent, lineWidth: 2) } }
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(icon.title)
                    .accessibilityAddTraits(icon.name == chosen ? .isSelected : [])
                }
            }
        } header: { Text("App Icon") } footer: { if let failure { Text(failure).foregroundStyle(Theme.failed) } }
    }

    private func choose(_ name: String?) {
        guard name != chosen else { return }
        Task {
            do {
                try await UIApplication.shared.setAlternateIconName(name)
                (chosen, failure) = (name, nil)
            } catch { failure = "The icon couldn’t be changed. Try again." }
        }
    }
}

private struct FaceIDSection: View {
    let pairAgain: () -> Void
    @State private var on = PhoneIdentity.asks
    @State private var isBusy = false
    @State private var asksToPair = false
    @State private var failure: String?
    @Environment(AppModel.self) private var model

    private static let name: String = {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        return switch context.biometryType { case .faceID: "Face ID"; case .touchID: "Touch ID"; default: "Passcode" }
    }()

    var body: some View {
        Section {
            Toggle("Require \(Self.name)", isOn: Binding(get: { on }, set: turn))
                .disabled(isBusy)
                .accessibilityIdentifier("requireFaceID")
        } footer: {
            Text(failure ?? (on ? "Before Corral connects to your Mac and servers." : "Whoever holds this iPhone unlocked can use Corral, and your Mac and servers through it."))
        }
        .alert("Pair Again to Turn This Off", isPresented: $asksToPair) {
            Button("Pair Again", action: pairAgain)
            Button("Cancel", role: .cancel) {}
        } message: {
            let many = Set(model.machines.all.map(\.pairing)).count > 1
            Text("This iPhone’s key was made to always ask. Pairing again makes one that doesn’t; until that is done nothing changes. "
                + (many ? "Your other Macs and their servers then refuse this iPhone until you pair it there too. " : "")
                + "Remove the old entry on the Mac after that, in Settings › Mobile.")
        }
    }

    private func turn(_ now: Bool) {
        guard now || !PhoneIdentity.keyAsks else { return asksToPair = true }
        (on, isBusy, failure) = (now, true, nil)
        Task {
            do { try await PhoneIdentity.setAsks(now) } catch LAError.passcodeNotSet {
                failure = "This iPhone has no passcode. Set one in iOS Settings first."
            } catch LAError.userCancel, LAError.appCancel, LAError.systemCancel {} catch {
                failure = "Couldn’t change it: \(error.localizedDescription)"
            }
            (on, isBusy) = (PhoneIdentity.asks, false)
        }
    }
}

extension Remote {
    /// A session the Mac just started or reopened shows in this machine's list shortly after its reply
    /// (up to 5 s); false if it doesn't.
    func waitForSession(_ id: UUID) async -> Bool {
        for _ in 0..<50 {
            if sessions.contains(where: { $0.id == id }) { return true }
            guard (try? await Task.sleep(for: .milliseconds(100))) != nil else { return false }
        }
        return sessions.contains { $0.id == id }
    }
}
