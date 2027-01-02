import SwiftUI

/// Home: what needs you first (from every machine), then each machine's other sessions.
struct MachineList: View {
    @State private var sheet: MachineSheet?
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var search = SearchModel()
    @AppStorage("shownStates") private var shownStates = ""
    @AppStorage("showsBots") private var showsBots = true

    var body: some View {
        @Bindable var search = search
        let filter = self.filter
        let searching = !search.query.trimmingCharacters(in: .whitespaces).isEmpty
        // Only what's known now: a machine out of reach may have been answered meanwhile.
        let waiting = model.remotes.filter { $0.state == .ready }
            .flatMap { r in r.shown.filter(\.needsUser).map { (remote: r, session: $0, link: SessionLink(machine: r.id, session: $0.id)) } }
            .sorted { SessionStatus.order($0.session, $1.session) }
        List {
            if searching {
                SearchResults(search: search)
            } else {
            // Whatever the filter: a question must not go unseen.
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting, id: \.link) { item in
                        SessionItem(remote: item.remote, session: item.session, showsMachine: model.remotes.count > 1)
                    }
                } header: {
                    Text("Needs You").font(.headline).foregroundStyle(Color.primary).textCase(nil)
                }
            }
            if !filter.isEmpty {
                filtered(waiting: !waiting.isEmpty)
            } else {
            if !rooms.isEmpty { bots(rooms) }
            ForEach(model.remotes) { remote in
                MachineSection(remote: remote) { sheet = MachineSheet(remote: remote, page: $0) }
            }
            }
            }
        }
        // Not a row: scrolled, it would be under the bar's buttons.
        .safeAreaBar(edge: .top, spacing: 0) { if !searching { filterBar } }
        .modifier(ConversationSearch(search: search, offered: !model.onlyChats))
        .task(id: "\(search.query)\u{0}\(search.scope.rawValue)") { await search.run(model) }
        .listStyle(.insetGrouped)
        .listSectionSpacing(20)
        // Close to the bar, which has no title.
        .contentMargins(.top, 4, for: .scrollContent)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .snappy, value: waiting.map { "\($0.session.id)\($0.session.asksPermission)" })
        .refreshable { await model.refresh() }
        // Here, not on a machine's header: that is gone once scrolled away.
        .sheet(item: $sheet) { sheet in
            switch sheet.page {
            case .connection: ConnectionView(remote: sheet.remote)
            case .rescan: PairView(updating: sheet.remote.machine.pairing).onDisappear { model.connectAll() }
            }
        }
        .task { model.connectAll() }
        // A bot's reply is posted a moment after its session is done.
        .task(id: model.pulse) {
            var next = [0.3, 1.5, 3][...], answered = true
            // Corral not running there: seen when it is back, as nothing tells.
            while let wait = next.popFirst() ?? (answered ? nil : 20) {
                guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
                answered = await model.bots.refresh(model)
            }
        }
        .navigationDestination(for: BotLink.self) { BotChatView(link: $0).id($0) }
        .navigationDestination(for: SessionLink.self) { link in
            if let remote = model.remote(link.machine) {
                SessionView(remote: remote, session: link.session, drafts: model.drafts).id(link)
            } else {
                ContentUnavailableView("Machine Removed", systemImage: "questionmark.circle")
            }
        }
    }
}

/// Not where only chats are shared: there is nothing to search.
private struct ConversationSearch: ViewModifier {
    @Bindable var search: SearchModel
    let offered: Bool

    func body(content: Content) -> some View {
        if offered {
            content
                .searchable(text: $search.query, prompt: "Search conversations")
                .searchScopes($search.scope, activation: .onSearchPresentation) {
                    ForEach(SearchScope.allCases) { Text($0.title).tag($0) }
                }
        } else { content }
    }
}

extension MachineList {
    /// The states shown, as chosen last; none shows all. With shared chats only there is no bar to change them.
    private var filter: Set<SessionFilter> { model.onlyChats ? [] : SessionFilter.chosen(shownStates) }

    @ViewBuilder private var filterBar: some View {
        let states = model.remotes.flatMap { r in listed(r).map(SessionFilter.of) } + rooms.compactMap(\.state)
        if !model.onlyChats, states.count > 1 || !filter.isEmpty || !allRooms.isEmpty {
            FilterBar(filter: Binding { filter } set: { shownStates = SessionFilter.saved($0) }, showsBots: $showsBots, bots: allRooms.count,
                      counts: Dictionary(states.map { ($0, 1) }, uniquingKeysWith: +), total: states.count)
                .scenePadding(.horizontal)
                .padding(.vertical, 6)
        }
    }

    /// Every Mac's chats, those with an unread answer or a question first.
    private var allRooms: [BotRoom] {
        let all = Set(model.remotes.map(\.machine.pairing)).sorted { $0.uuidString < $1.uuidString }.flatMap(model.rooms)
        func isNews(_ r: BotRoom) -> Bool { r.unread > 0 || r.activity == "needsInput" }
        return all.filter(isNews) + all.filter { !isNews($0) }
    }

    /// Hidden, one that asks still shows: nothing else would tell.
    private var rooms: [BotRoom] { showsBots || model.onlyChats ? allRooms : allRooms.filter { $0.state == .needsYou } }

    private func listed(_ r: Remote) -> [SessionStatus] { r.listed.filter { !model.bots.hides($0, r.machine.pairing) } }

    private func bots(_ rooms: [BotRoom]) -> some View {
        let old = Set(rooms.filter { model.bots.door($0.link, model) == nil }.map(\.id)), all = old.count == rooms.count
        return Section {
            if !model.folded.contains(Self.botsFold) {
                ForEach(rooms) { r in
                    NavigationLink(value: r.link) {
                        BotRoomRow(room: r, unsent: model.unsent(in: r), date: !all && old.contains(r.id) ? model.bots.date(r.pairing, model) : nil)
                    }
                }
            }
        } header: {
            FoldButton(title: "Bots", key: Self.botsFold, note: all ? botsSeen : nil).textCase(nil)
        }
    }

    /// While nobody answers for any of them.
    private var botsSeen: String? {
        let macs = model.remotes.filter { $0.machine.info.isMac }
        if let mac = macs.first(where: model.bots.isClosed) { return model.bots.notLive(mac.machine.pairing, model.bots.date(mac.machine.pairing, model), model) }
        return macs.filter { $0.state != .ready }.compactMap { model.bots.date($0.machine.pairing, model) }.max().map { "Last updated \($0.seen)" }
    }

    static let botsFold = "bots"

    /// The sessions in the chosen states, by machine, without their folders.
    /// Below those that need the user (`waiting`: there are any).
    @ViewBuilder private func filtered(waiting: Bool) -> some View {
        let chosen = filter.subtracting([.needsYou])
        let found = model.remotes.map { r in (remote: r, sessions: listed(r).filter { chosen.contains(.of($0)) }.sorted(by: SessionStatus.order)) }
            .filter { !$0.sessions.isEmpty }
        let chats = rooms.filter { r in r.state.map { $0 == .needsYou || chosen.contains($0) } == true }
        if !chats.isEmpty { bots(chats) }
        if found.isEmpty, !chats.contains(where: { $0.state != .needsYou }), !chosen.isEmpty || (chats.isEmpty && !waiting) {
            Text(filter.count == 1 ? filter.first!.empty : "No sessions in these states").foregroundStyle(.secondary)
        }
        ForEach(found, id: \.remote.id) { item in
            Section {
                ForEach(item.sessions) { SessionItem(remote: item.remote, session: $0) }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.remote.name).font(.headline).foregroundStyle(Color.primary)
                    if item.remote.state != .ready, let updated = item.remote.updated { Text(item.remote.notLive(updated)).font(.caption) }
                }
                .textCase(nil)
            }
        }
    }
}

extension Remote {
    /// What the list shows: a machine out of reach may have been answered meanwhile, so nothing there needs you.
    var listed: [SessionStatus] { state == .ready ? shown : shown.filter { !$0.needsUser } }
}

/// The states the list can be narrowed to.
enum SessionFilter: String, CaseIterable, Identifiable {
    case needsYou, working, done, error, idle

    var id: String { rawValue }

    var title: String {
        switch self {
        case .needsYou: "Needs You"
        case .working: "Working"
        case .done: "Done"
        case .error: "Error"
        case .idle: "Idle"
        }
    }

    var empty: String {
        switch self {
        case .needsYou: "Nothing needs you right now"
        case .working: "Nothing is working right now"
        case .done: "Nothing finished that you haven’t seen"
        case .error: "No errors"
        case .idle: "Nothing is idle"
        }
    }

    /// As on the rows (`SessionStatus.symbol`).
    var symbol: String {
        switch self {
        case .needsYou: "text.bubble.fill"
        case .working: "ellipsis"
        case .done: "checkmark"
        case .error: "exclamationmark"
        case .idle: "moon.zzz.fill"
        }
    }

    var tint: Color {
        switch self {
        case .needsYou: Theme.attention
        case .working: Theme.working
        case .done: Theme.done
        case .error: Theme.failed
        case .idle: .secondary
        }
    }

    static func saved(_ chosen: Set<SessionFilter>) -> String { allCases.filter(chosen.contains).map(\.rawValue).joined(separator: ",") }
    static func chosen(_ saved: String) -> Set<SessionFilter> { Set(saved.split(separator: ",").compactMap { SessionFilter(rawValue: String($0)) }) }

    /// The state a session is in: one each.
    static func of(_ s: SessionStatus) -> SessionFilter {
        if s.needsUser { return .needsYou }
        switch s.activity {
        case "working": return .working
        case "done": return .done
        case "error": return .error
        default: return .idle
        }
    }

    /// A tap on a state adds or removes it. Every one chosen is all of them again.
    static func toggled(_ f: SessionFilter, in chosen: Set<SessionFilter>) -> Set<SessionFilter> {
        let next = chosen.symmetricDifference([f])
        return next.count == allCases.count ? [] : next
    }
}

/// All, and the states there are sessions in, by name; where those don't fit, a symbol and how many, only the chosen ones
/// by name, and where that is too wide too, closer together and without names. All fit on the smallest iPhone; only large text
/// makes the row scroll. Chosen ones stay when they empty. What needs the user stands out. The menu has what isn't a state: whether bots show.
struct FilterBar: View {
    @Binding var filter: Set<SessionFilter>
    @Binding var showsBots: Bool
    let bots: Int
    let counts: [SessionFilter: Int]
    let total: Int

    /// Which states have their name; `tight`: none, and less room around them.
    private enum Names { case all, chosen, tight }

    var body: some View {
        HStack(spacing: 4) {
            ViewThatFits(in: .horizontal) {
                chips(.all)
                chips(.chosen)
                chips(.tight)
                ScrollView(.horizontal) { chips(.chosen) }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .clipShape(.capsule)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if bots > 0 {
                Menu {
                    Toggle("Show Bots", systemImage: "person.2", isOn: $showsBots.animation(.snappy))
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(showsBots ? Color.secondary : Theme.accent)
                        .frame(width: 32, height: 36)
                        .contentShape(.rect)
                }
                .accessibilityLabel("List Options")
                .accessibilityValue(showsBots ? "" : "Bots hidden")
                .accessibilityIdentifier("filter-menu")
            }
        }
    }

    private func chips(_ names: Names) -> some View {
        HStack(spacing: names == .tight ? 3 : 6) {
            chip("All", names, id: "all", count: total, tint: Theme.accent, on: filter.isEmpty) { filter = [] }
            ForEach(SessionFilter.allCases.filter { filter.contains($0) || counts[$0, default: 0] > 0 }) { f in
                let count = counts[f, default: 0]
                chip(f.title, symbol: f.symbol, names, id: f.rawValue, count: count, tint: f.tint, on: filter.contains(f),
                     calls: f == .needsYou && count > 0) {
                    filter = SessionFilter.toggled(f, in: filter)
                }
            }
        }
    }

    /// `calls`: in its color also while not chosen.
    private func chip(_ title: String, symbol: String? = nil, _ names: Names, id: String, count: Int, tint: Color, on: Bool, calls: Bool = false,
                      _ tap: @escaping () -> Void) -> some View {
        let named = symbol == nil || names == .all || names == .chosen && on
        return Button {
            withAnimation(.snappy, tap)
        } label: {
            HStack(spacing: names == .tight ? 3 : 6) {
                if let symbol, names != .chosen || !on { Image(systemName: symbol).font(.footnote.weight(.semibold)).foregroundStyle(tint) }
                if named { Text(title).fontWeight(.medium).fixedSize() }
                Text("\(count)").monospacedDigit().fixedSize().foregroundStyle(on || calls ? tint : Color.secondary)
            }
            .font(names == .tight ? .footnote : .subheadline)
            .foregroundStyle(on ? tint : Color.primary)
            .padding(.horizontal, names == .tight ? 6 : 11)
            // Close together, they share what room there is: easier to hit.
            .frame(maxWidth: names == .tight ? .infinity : nil, minHeight: 36)
            .background(on ? tint.opacity(0.18) : Color(.secondarySystemGroupedBackground), in: .capsule)
            .overlay { if calls || on { Capsule().strokeBorder(tint.opacity(0.45)) } }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("filter-" + id)
    }
}

/// A session's row (a link into it) and, for a permission prompt, the command with Allow and Deny.
private struct SessionItem: View {
    @Environment(AppModel.self) private var model
    let remote: Remote
    let session: SessionStatus
    var showsMachine = false
    var depth = 0

    var body: some View {
        let link = SessionLink(machine: remote.id, session: session.id)
        NavigationLink(value: link) {
            SessionRow(session: session, machine: showsMachine ? remote.name : nil, isLive: remote.state == .ready)
                .padding(.leading, CGFloat(depth) * FolderRow.indent)
        }
        .contextMenu {
            // As closing it on the Mac: an agent's conversation stays in Closed and Search.
            if remote.canType, model.relay(for: remote.machine) != nil {
                Button("Close Session", systemImage: "xmark.circle", role: .destructive) { close() }
            }
        }
        if session.asksPermission || session.asksQuestion {
            AnswerRow(remote: remote, session: session, link: link)
                .listRowSeparator(.hidden, edges: .top)
                .listRowInsets(EdgeInsets(top: 0, leading: 62, bottom: 12, trailing: 16))
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
    }
}

extension SessionItem {
    private func close() {
        guard let relay = model.relay(for: remote.machine) else { return }
        Task {
            do {
                _ = try await relay.app(["cmd": "close", "session": session.id.uuidString, "machine": remote.machine.info.id])
            } catch {
                model.notice = .init(text: error.localizedDescription, failed: true)
            }
        }
    }
}

/// A Mac folder's header: tap to fold, as in the sidebar.
private struct FolderRow: View {
    static let indent: CGFloat = 18
    let name: String
    let depth: Int
    let count: Int
    let folded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 10) {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                    .frame(width: 12)
                Image(systemName: folded ? "folder" : "folder.fill")
                    .foregroundStyle(.secondary)
                    .contentTransition(.symbolEffect(.replace))
                Text(name).font(.body.weight(.medium)).lineLimit(1)
                Spacer(minLength: 8)
                if folded {
                    Text("\(count)").font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, CGFloat(depth) * Self.indent)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), folder, \(count) sessions")
        .accessibilityValue(folded ? "Folded" : "Open")
        .accessibilityHint(folded ? "Shows its sessions" : "Hides its sessions")
    }
}

struct SessionLink: Hashable {
    let machine: String
    let session: UUID
}

private struct MachineSheet: Identifiable {
    enum Page: String { case connection, rescan }
    let remote: Remote
    let page: Page
    var id: String { remote.id + page.rawValue }
}

private struct MachineSection: View {
    @Environment(AppModel.self) private var model
    let remote: Remote
    @State private var confirmForget = false
    let open: (MachineSheet.Page) -> Void
    @State private var renaming = false
    @State private var newName = ""

    var body: some View {
        let ready = remote.state == .ready
        // Ones needing you are listed on top while connected.
        let sessions = remote.shown.filter { !(ready && $0.needsUser) && !model.bots.hides($0, remote.machine.pairing) }
        let foldedMachine = model.folded.contains(remote.id)
        Section {
            if foldedMachine {
                EmptyView()
            } else if sessions.isEmpty {
                switch remote.state {
                case .idle, .connecting:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Connecting…").foregroundStyle(.secondary)
                    }
                case .failed(let why):
                    Failure(why: why, connection: { open(.connection) }) { Task { await remote.connect() } }
                case .ready where remote.onlyChats:
                    Text(model.bots.rooms(remote.machine.pairing).isEmpty ? "No chats are shared with you right now" : "Chats are shared with you").foregroundStyle(.secondary)
                case .ready:
                    Text(remote.shown.isEmpty ? "No sessions" : "Nothing else running").foregroundStyle(.secondary)
                }
            } else {
                if let why = remote.failure {
                    Failure(why: why, updated: remote.updated, connection: { open(.connection) }) { Task { await remote.connect() } }
                        .disabled(remote.state == .connecting)
                }
                // Rows stay through reconnects, a little lighter, until the new list comes.
                ForEach(SessionStatus.rows(sessions) { model.folded.contains(remote.id + "|" + $0) }) { row in
                    switch row {
                    case .folder(let path, let name, let depth, let count):
                        FolderRow(name: name, depth: depth, count: count, folded: model.folded.contains(remote.id + "|" + path)) {
                            withAnimation(.snappy) { model.toggleFold(remote.id + "|" + path) }
                        }
                    case .session(let s, let depth):
                        SessionItem(remote: remote, session: s, depth: depth)
                    }
                }
            }
        } header: {
            HStack(spacing: 6) {
                FoldButton(title: remote.name, key: remote.id, state: remote.state,
                           note: sessions.isEmpty ? nil : remote.state == .connecting && remote.failure == nil || foldedMachine && !ready ? remote.updated.map { "Last updated \($0.seen)" } ?? "Reconnecting…" : foldedMachine ? "\(sessions.count)" : nil)
                Spacer()
                Menu {
                    Button("Rename", systemImage: "pencil") {
                        newName = remote.name
                        renaming = true
                    }
                    Button("Reconnect", systemImage: "arrow.clockwise") { model.reconnect(remote) }
                    Button("Connection", systemImage: "network") { open(.connection) }
                    if remote.machine.info.isMac {
                        // Picked up by itself while this Mac is reachable; this is for when it isn't.
                        Button("Scan Updated Code", systemImage: "qrcode.viewfinder") { open(.rescan) }
                    }
                    Button("Forget This Machine", systemImage: "trash", role: .destructive) { confirmForget = true }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(.rect)
                }
                .padding(.vertical, -10)
                .tint(Color.secondary)
                .accessibilityLabel("\(remote.name) options")
            }
            .textCase(nil)
            // Not on the section: it hands them to each of its rows, and then none opens.
            .alert("Rename \(remote.name)", isPresented: $renaming) {
                TextField(remote.machine.info.name, text: $newName)
                Button("Cancel", role: .cancel) {}
                Button("Rename") { model.rename(remote, to: newName) }
            } message: {
                Text("Only on this iPhone. Leave it empty for the Mac’s name.")
            }
            .confirmationDialog("Forget \(remote.name)?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) { Task { await model.leave(remote) } }
            } message: {
                Text(model.remotes.count == 1
                     ? "Also remove this iPhone in Corral on the Mac. It’s the last machine, so this iPhone makes a new key when you pair again."
                     : "Also remove this iPhone in Corral on the Mac, so its key stops working there.")
            }
        }
        .animation(.snappy, value: sessions.map { "\($0.id)\($0.asksPermission)" })
        .animation(.easeInOut(duration: 0.2), value: ready)
    }
}

/// A section's title: a tap folds or opens it.
private struct FoldButton: View {
    @Environment(AppModel.self) private var model
    let title: String
    let key: String
    var state: Remote.State?
    var note: String?

    var body: some View {
        let folded = model.folded.contains(key)
        Button {
            withAnimation(.snappy) { model.toggleFold(key) }
        } label: {
            HStack(spacing: 6) {
                Text(title).font(.headline).foregroundStyle(Color.primary)
                if let state { ConnectionDot(state: state) }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(folded ? 0 : 90))
                if let note { Text(note).font(.caption.monospacedDigit()).foregroundStyle(Color(.secondaryLabel)).multilineTextAlignment(.leading) }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(folded ? "Folded" : "Open")
    }
}

private struct Failure: View {
    let why: String
    /// What is above it is from then.
    var updated: Date?
    let connection: () -> Void
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let updated { Text("Not connected. Last updated \(updated.seen)").font(.callout.weight(.medium)) }
            Text(why).font(.callout).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                Button("Try Again", action: retry)
                Button("Connection", action: connection)
            }
            .font(.callout.weight(.semibold))
            // In a list row one tap would press both.
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }
}

private struct ConnectionDot: View {
    let state: Remote.State

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
            .accessibilityLabel(label)
    }

    private var color: Color {
        switch state {
        case .ready: Theme.done
        case .failed: Theme.failed
        default: Color.secondary.opacity(0.5)
        }
    }

    private var label: String {
        switch state {
        case .ready: "Connected"
        case .failed: "Not connected"
        default: "Connecting"
        }
    }
}

struct SessionRow: View {
    let session: SessionStatus
    var machine: String?
    var isLive = true
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 12) {
            StatusGlyph(session: session).opacity(isLive ? 1 : 0.5)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary.opacity(isLive ? 1 : 0.75))
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                Text(machine.map { "\($0) · \(session.subtitle)" } ?? session.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if typeSize.isAccessibilitySize {
                    Text(session.label).font(.subheadline.weight(.medium)).foregroundStyle(session.tint)
                }
                // The agent's question, readable (a permission's command has its own row).
                if let q = session.question {
                    Text(q)
                        .font(.subheadline)
                        .foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(3)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            if !typeSize.isAccessibilitySize {
                Text(session.label)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(session.tint)
                    .fixedSize()
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// The prompt's command and Allow / Deny, as its own row under the session (not inside its link). A
/// long or multi-line request, and Claude's questions, are answered on the session's screen.
private struct AnswerRow: View {
    let remote: Remote
    let session: SessionStatus
    let link: SessionLink

    var body: some View {
        if session.asksQuestion {
            // Claude's question: its choices are on the session's screen.
            NavigationLink(value: link) {
                Text("Answer").fontWeight(.semibold).frame(maxWidth: .infinity)
            }
            .buttonStyle(.glass)
        } else {
            permission
        }
    }

    private var permission: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let d = session.answerableInList ? session.request : session.detail, !d.isEmpty { CommandText(text: d) }
            if session.answerableInList {
                PromptAnswer(remote: remote, session: session)
            } else {
                NavigationLink(value: link) {
                    Text("Review and Answer").fontWeight(.semibold).frame(maxWidth: .infinity)
                }
                .buttonStyle(.glass)
            }
        }
    }
}

/// Working pulses, waiting stands out, the rest is a quiet dot.
struct StatusGlyph: View {
    let session: SessionStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().fill(session.tint.opacity(0.15)).frame(width: 30, height: 30)
            Image(systemName: session.symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(session.tint)
                .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating,
                              isActive: session.activity == "working" && !reduceMotion)
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityHidden(true)
    }
}

/// A machine's list as the Mac's sidebar has it: folder headers and sessions, each at its depth.
enum ListRow: Identifiable {
    case folder(path: String, name: String, depth: Int, count: Int)
    case session(SessionStatus, depth: Int)

    var id: String {
        switch self {
        case .folder(let path, _, _, _): "folder:" + path
        case .session(let s, _): s.id.uuidString
        }
    }
}

extension SessionStatus {
    /// Its place in the Mac's sidebar; the Mac tells it a moment after a session starts.
    var sidebarPlace: Int? { meta["order"].flatMap(Int.init) }

    /// In the sidebar's order (status order for sessions without one, after the rest), grouped under
    /// their folders' headers; a folded folder keeps only its header.
    static func rows(_ sessions: [SessionStatus], folded: (String) -> Bool) -> [ListRow] {
        let sorted = sessions.sorted { a, b in
            switch (a.sidebarPlace, b.sidebarPlace) {
            case let (x?, y?): x < y
            case (.some, nil): true
            case (nil, .some): false
            case (nil, nil): order(a, b)
            }
        }
        final class Folder {
            let path: String
            var items: [Item] = []
            var count = 0
            init(_ path: String) { self.path = path }
        }
        enum Item { case folder(Folder), session(SessionStatus) }
        let root = Folder("")
        var folders: [String: Folder] = [:]
        for s in sorted {
            var at = root
            at.count += 1
            var path = ""
            for part in (s.meta["folder"] ?? "").split(separator: "/") {
                path += path.isEmpty ? String(part) : "/" + part
                if let f = folders[path] {
                    at = f
                } else {
                    let f = Folder(path)
                    folders[path] = f
                    at.items.append(.folder(f))
                    at = f
                }
                at.count += 1
            }
            at.items.append(.session(s))
        }
        var out: [ListRow] = []
        func walk(_ f: Folder, depth: Int) {
            for item in f.items {
                switch item {
                case .session(let s): out.append(.session(s, depth: depth))
                case .folder(let sub):
                    out.append(.folder(path: sub.path, name: String(sub.path.split(separator: "/").last ?? ""), depth: depth, count: sub.count))
                    if !folded(sub.path) { walk(sub, depth: depth + 1) }
                }
            }
        }
        walk(root, depth: 0)
        return out
    }

    /// Needing you first, then working, then by name.
    static func order(_ a: SessionStatus, _ b: SessionStatus) -> Bool {
        let ra = a.rank, rb = b.rank
        return ra != rb ? ra < rb : a.name.localizedStandardCompare(b.name) == .orderedAscending
    }

    private var rank: Int {
        switch activity {
        case "needsInput": 0
        case "working": 1
        case "error": 2
        case "done": 3
        default: 4
        }
    }

    var label: String {
        switch activity {
        case "working": "Working"
        case "needsInput": need == "permission" ? "Approve?" : "Your turn"
        case "done": "Done"
        case "error": "Error"
        default: "Idle"
        }
    }

    var symbol: String {
        switch activity {
        case "working": "ellipsis"
        case "needsInput": need == "permission" ? "hand.raised.fill" : "text.bubble.fill"
        case "done": "checkmark"
        case "error": "exclamationmark"
        default: agent.isEmpty ? "terminal" : "moon.zzz.fill"
        }
    }

    var tint: Color {
        switch activity {
        case "working": Theme.working
        case "needsInput": Theme.attention
        case "done": Theme.done
        case "error": Theme.failed
        default: .secondary
        }
    }

    /// Folder and agent, as the Mac's sidebar groups them.
    var subtitle: String {
        var parts = [String]()
        if let f = meta["folder"], !f.isEmpty { parts.append(f) }
        parts.append(Agents.name(agent))
        return parts.joined(separator: " · ")
    }

    /// What the agent asks, when it waits for an answer that isn't Allow / Deny.
    var question: String? {
        guard activity == "needsInput", !asksPermission, let d = detail, !d.isEmpty else { return nil }
        return d
    }
}
