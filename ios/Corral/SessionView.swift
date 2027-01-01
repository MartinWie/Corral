import SwiftUI

/// A session's terminal, scaled to the screen's width (pinch to zoom), with its permission prompt or,
/// on a full-access connection, a key strip and a message field below.
struct SessionView: View {
    let remote: Remote
    let session: UUID
    let drafts: Drafts
    @State private var screen: TerminalScreen?
    @State private var error: String?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @State private var media: MediaStore
    @State private var showsMedia = false
    @AppStorage("rawTerminal") private var rawTerminal = false
    /// This screen's own switch between conversation and terminal (Settings sets where it starts).
    @State private var showsTerminal: Bool?

    init(remote: Remote, session: UUID, drafts: Drafts) {
        self.remote = remote
        self.session = session
        self.drafts = drafts
        _media = State(initialValue: MediaStore(remote: remote, session: session))
    }

    /// Works on after this screen is gone: a message that didn't go out comes back to it.
    private var draft: Binding<Drafts.Draft> {
        Binding { [drafts, id = remote.id, session] in drafts[id, session] } set: { [drafts, id = remote.id, session] in drafts[id, session] = $0 }
    }

    private var status: SessionStatus? { remote.sessions.first { $0.id == session } }
    private var ready: Bool { remote.state == .ready }
    /// Which machine and folder: several Macs can have a session of the same name.
    private var subtitle: String {
        [remote.name, status?.meta["folder"] ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    /// Agent sessions read as a conversation; shells are terminals.
    private var hasConversation: Bool {
        let agent = status.map { $0.agent.isEmpty || $0.agent == "shell" ? $0.meta["agent"] ?? "" : $0.agent } ?? ""
        return !agent.isEmpty && agent != "shell"
    }
    // A prompt in the agent's terminal UI shows there. The user's view comes back after it.
    private var conversational: Bool { hasConversation && status?.terminalPrompt != true && !(showsTerminal ?? rawTerminal) }
    /// Full connections only: the server refuses it on approve-only ones.
    private var offersMedia: Bool { ready && remote.canType }

    private var reconnectText: String {
        if case .failed = remote.state { return "Not connected" }
        return "Reconnecting…"
    }

    var body: some View {
        ZStack {
            (conversational ? Color(.systemBackground) : screen?.background ?? Color(.systemBackground)).ignoresSafeArea()
            if conversational {
                ConversationView(remote: remote, session: session, activity: status?.activity, asksNow: status?.asksQuestion == true)
                    .opacity(ready ? 1 : 0.45)
                    .transition(.opacity)
            } else if let screen {
                // Kept through a reconnect, dimmed, until the new attach replaces it.
                TerminalText(screen: screen, history: { await remote.history(session) })
                    .id(ObjectIdentifier(screen))
                    .opacity(ready ? 1 : 0.45)
                    .transition(.opacity)
            } else if let error {
                ContentUnavailableView("Can’t Open Session", systemImage: "exclamationmark.triangle", description: Text(error))
            } else if case .failed(let why) = remote.state {
                ContentUnavailableView {
                    Label("Not Connected", systemImage: "wifi.slash")
                } description: {
                    Text(why)
                } actions: {
                    Button("Try Again") { Task { await remote.connect() } }
                }
            } else {
                ProgressView()
            }
            if ready, status == nil {
                ContentUnavailableView {
                    Label("Session Ended", systemImage: "checkmark.circle")
                } actions: {
                    Button("Back to Sessions") { dismiss() }
                }
                .background(.background)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .top) {
            if screen != nil || conversational, !ready {
                HStack(spacing: 10) {
                    Label(reconnectText, systemImage: "wifi.exclamationmark")
                    if case .failed = remote.state {
                        Button("Try Again") { Task { await remote.connect() } }.foregroundStyle(Theme.accent)
                    }
                }
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
                .padding(.top, 8)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: ready)
        .animation(.easeInOut(duration: 0.25), value: status == nil)
        .animation(.easeOut(duration: 0.25), value: screen != nil)
        .animation(.easeInOut(duration: 0.2), value: conversational)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if ready, let status {
                BottomBar(remote: remote, status: status, screen: screen, draft: draft, covered: showsMedia)
            }
        }
        .pushThread(session.uuidString)
        .navigationTitle(status?.name ?? "Session")
        .navigationSubtitle(subtitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        // Again after every reconnect: the old screen stopped getting output.
        .task(id: Attach(remote: ObjectIdentifier(remote), connection: remote.connection, pid: status?.pid)) {
            guard ready else { return }
            let connection = remote.connection
            do {
                let s = try await remote.attach(session, dark: scheme == .dark)
                // The appearance may have changed during the attach.
                s.setScheme(dark: scheme == .dark)
                s.showsCursor = remote.canType
                s.visible = !conversational
                screen = s
                error = nil
            } catch is CancellationError {
            } catch {
                // A dropped connection shows as reconnecting, not as this session's error.
                if remote.connection == connection, remote.state == .ready { self.error = error.localizedDescription }
            }
        }
        .onChange(of: conversational) { _, now in screen?.visible = !now }
        .onChange(of: scheme) { _, now in screen?.setScheme(dark: now == .dark) }
        .toolbar {
            if hasConversation && status?.terminalPrompt != true {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsTerminal = !(showsTerminal ?? rawTerminal)
                    } label: {
                        Image(systemName: conversational ? "apple.terminal" : "text.bubble").foregroundStyle(Color.primary)
                    }
                    .accessibilityLabel(conversational ? "Show Terminal" : "Show Conversation")
                    .accessibilityIdentifier("viewMode")
                }
            }
            if offersMedia {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showsMedia = true } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                            .foregroundStyle(Color.primary)
                            .overlay(alignment: .topTrailing) {
                                if media.hasNew {
                                    Circle().fill(Theme.accent).frame(width: 8, height: 8).offset(x: 4, y: -3)
                                        .transition(.scale.combined(with: .opacity))
                                }
                            }
                            .animation(.snappy, value: media.hasNew)
                    }
                    .accessibilityLabel(media.hasNew ? "Images and Videos, new" : "Images and Videos")
                    .accessibilityIdentifier("media")
                }
            }
        }
        .sheet(isPresented: $showsMedia) { MediaGrid(store: media) }
        // Event-driven: after each reconnect and whenever the agent's state changes (a turn that made a file).
        .task(id: MediaCheck(connection: remote.connection, activity: status?.activity, offered: offersMedia)) {
            if offersMedia { await media.refresh() }
        }
        .onDisappear {
            // The viewer's full-screen cover hides this screen too; leaving can't happen with the sheet up.
            guard !showsMedia else { return }
            remote.detach(session)
            media.discard()
        }
    }
}

extension Remote {
    /// What scrolled off a session's screen, oldest first, in blocks of lines; nil: not now.
    func history(_ session: UUID) async -> [String]? {
        guard state == .ready, let r = try? await request("text", ["session": session.uuidString, "history": true]) else { return nil }
        return Self.blocks(r["history"] as? String ?? "")
    }

    /// The newest `limit` lines, `size` to a block (one text of thousands of lines is slow to lay out).
    static func blocks(_ text: String, limit: Int = 3000, size: Int = 50) -> [String] {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).suffix(limit)
        if lines.last?.isEmpty == true { lines.removeLast() }
        let all = Array(lines)
        return stride(from: 0, to: all.count, by: size).map { all[$0..<min($0 + size, all.count)].joined(separator: "\n") }
    }
}

private struct TerminalText: View {
    let screen: TerminalScreen
    let history: () async -> [String]?
    /// Above the live screen: as of the last drag up from it.
    @State private var past: [String] = []
    @State private var loaded: ContinuousClock.Instant?
    @AppStorage("terminalZoom") private var zoom = 1.0
    @GestureState private var pinch = 1.0

    var body: some View {
        GeometryReader { geo in
            // The grid fits the width at 1x (SF Mono's measured advance, rounded down so the last column
            // stays). While pinching only the drawing scales; the font changes when it ends.
            let fit = max(4, ((geo.size.width - 10) / (CGFloat(screen.cols) * Theme.monoAdvance) * 10).rounded(.down) / 10)
            ScrollView([.horizontal, .vertical]) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(past.indices, id: \.self) { Text(past[$0]).fixedSize().foregroundStyle(Color.primary.opacity(0.8)) }
                    Rows(screen: screen)
                }
                    .font(.system(size: fit * zoom, design: .monospaced))
                .padding(.horizontal, 4)
                .frame(minWidth: geo.size.width, alignment: .leading)
                .scaleEffect(pinch, anchor: .topLeading)
            }
            // Opens at the bottom and follows new rows; a screen shorter than the view sits at the top.
            .defaultScrollAnchor(.bottomLeading, for: .initialOffset)
            .defaultScrollAnchor(.bottomLeading, for: .sizeChanges)
            .defaultScrollAnchor(.topLeading, for: .alignment)
            .scrollIndicators(.hidden)
            .scrollDismissesKeyboard(.interactively)
            // Only from the live end: further up, more lines would shift what is being read.
            .onScrollPhaseChange { _, now, at in
                let g = at.geometry
                if now == .interacting, g.contentOffset.y + g.containerSize.height > g.contentSize.height - 40 { Task { await look() } }
            }
            // The first ones make it a new view, which opens at its end.
            .id(past.isEmpty)
        }
        .task { await look() }
        .gesture(MagnifyGesture()
            .updating($pinch) { value, state, _ in state = min(4 / zoom, max(1 / zoom, value.magnification)) }
            .onEnded { value in zoom = min(4, max(1, zoom * value.magnification)) })
        .onTapGesture(count: 2) { withAnimation(.snappy) { zoom = zoom > 1 ? 1 : 2 } }
    }

    private func look() async {
        if let loaded, .now - loaded < .seconds(2) { return }
        loaded = .now
        if let now = await history(), now != past { past = now }
    }
}

/// What sits under the terminal: the permission or question card while one is up, else the keyboard row.
private struct BottomBar: View {
    let remote: Remote
    let status: SessionStatus
    let screen: TerminalScreen?
    @Binding var draft: Drafts.Draft
    var covered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            if status.asksPermission {
                PermissionCard(remote: remote, status: status)
                    .id(status.prompt)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            } else if status.asksQuestion {
                QuestionCard(remote: remote, status: status)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            } else if !remote.canType {
                Label(status.terminalPrompt ? "Answer this prompt on your computer." : "This iPhone can only approve prompts. Change it in Corral on your Mac.", systemImage: "lock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            } else if let screen {
                InputBar(remote: remote, session: status.id, screen: screen, draft: $draft, covered: covered)
                    .transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.35), value: status.asksPermission)
        .animation(.spring(duration: 0.35), value: status.asksQuestion)
    }
}

struct PermissionCard: View {
    let remote: Remote
    let status: SessionStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(status.choices == nil ? "Permission needed" : "Confirmation needed", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.attention)
            // All of it (scrolls): what Allow lets run.
            if let r = status.request, !r.isEmpty {
                ScrollView {
                    Text(r)
                        .font(.footnote.monospaced())
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 180)
                .fixedSize(horizontal: false, vertical: true)
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
            }
            PromptAnswer(remote: remote, session: status, prominent: true)
        }
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }
}

struct InputBar: View {
    let remote: Remote
    let session: UUID
    let screen: TerminalScreen
    @Binding var draft: Drafts.Draft
    /// A sheet is over it: dictation ends (the viewer plays video).
    var covered = false
    @State private var taps = 0
    @State private var failed = 0
    @State private var dictation = Dictation()
    @State private var caret = MessageField.Caret()
    /// The keyboard is up: the key row offers to put it away.
    @State private var typing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    /// SF Symbols, ⌃C as text.
    private static let keys: [(TerminalScreen.Key, String)] = [
        (.enter, "return"), (.escape, "escape"), (.interrupt, "⌃C"), (.up, "arrow.up"), (.down, "arrow.down"),
        (.tab, "arrow.right.to.line"), (.backTab, "arrow.left.to.line"), (.left, "arrow.left"),
        (.right, "arrow.right"), (.backspace, "delete.left"),
    ]

    var body: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if typing {
                        Button { Self.hideKeyboard() } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .buttonStyle(.glass)
                            .accessibilityLabel("Hide Keyboard")
                            .accessibilityIdentifier("hideKeyboard")
                            .transition(.scale.combined(with: .opacity))
                    }
                    ForEach(Self.keys, id: \.1) { key, label in
                        Button { send(key) } label: {
                            if key == .interrupt { Text(label) } else { Image(systemName: label) }
                        }
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .frame(minWidth: 24)
                            .buttonStyle(.glass)
                            .buttonRepeatBehavior(Self.repeats(key) ? .enabled : .disabled)
                            .accessibilityLabel(Self.spoken(key))
                    }
                }
                .padding(.horizontal, 12)
                .animation(.snappy, value: typing)
            }
            .scrollIndicators(.hidden)
            // Fades at the edge: the strip scrolls.
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.88), .init(color: .clear, location: 1)],
                                 startPoint: .leading, endPoint: .trailing))
            if let notice = draft.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
                    .transition(.opacity)
            }
            DictationBar(dictation: dictation)
            AttachedStrip(remote: remote, session: session, draft: $draft)
            HStack(spacing: 8) {
                if remote.takesFiles { AttachButton(draft: $draft) }
                MessageField(text: $draft.text, placeholder: dictation.phase == .listening ? "Listening…" : "Message",
                             caret: caret, onSubmit: submit, onEdit: { draft.notice = nil },
                             onCaret: { dictation.edited($0, caret: $1, busy: $2) }, onFocus: { typing = $0 })
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                // The mic stays with text in the field, to add to it; Send waits until dictation is over (the text is checked first).
                HStack(spacing: 8) {
                    MicButton(dictation: dictation, start: dictate)
                    if dictation.phase == .idle, !draft.isBlank {
                        Button(action: submit) { ActionIcon(name: "arrow.up").padding(5) }
                            .buttonStyle(.glassProminent)
                            .tint(Theme.accentFill)
                            .disabled(!draft.isUploaded)
                            .accessibilityLabel("Send")
                            .accessibilityIdentifier("sendMessage")
                    }
                }
                .buttonBorderShape(.circle)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.25), value: draft.isBlank)
                .animation(reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.25), value: dictation.phase)
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .sensoryFeedback(.error, trigger: failed)
        .sensoryFeedback(.start, trigger: dictation.phase == .listening) { _, now in now }
        .animation(.easeInOut(duration: 0.2), value: draft.notice)
        // The last words still land in the draft.
        .onDisappear { dictation.stop() }
        // Not on inactive: the permission sheets make the scene inactive too.
        .onChange(of: scenePhase) { _, now in if now == .background { dictation.stop() } }
        .onChange(of: covered) { _, now in if now { dictation.stop() } }
        .dictationProblem(dictation)
    }

    private func dictate() {
        draft.notice = nil
        dictation.start(in: draft.text, caret: caret.at) { [$draft, caret] text, at in
            caret.wanted = at
            $draft.wrappedValue.text = text
        }
    }

    private static func repeats(_ key: TerminalScreen.Key) -> Bool {
        [.up, .down, .left, .right, .backspace].contains(key)
    }

    private func send(_ key: TerminalScreen.Key) {
        draft.notice = nil
        screen.encode(key) { [remote, session] data in
            if remote.type(session, data) { taps += 1 } else { failed += 1 }
        }
    }

    static func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// Kept when it couldn't go out; Return while dictating only stops it (the text is checked first).
    private func submit() {
        guard dictation.phase == .idle else { return dictation.stop() }
        guard draft.isUploaded else {
            if !draft.files.isEmpty || draft.adding > 0 { failed += 1 }
            return
        }
        let sent = draft
        draft.notice = nil
        // Cleared at once; back in the field if it didn't go out after all.
        if remote.send(message: sent.message, to: session, screen: screen, failed: { [$draft] in
            dictation.cancel()
            $draft.wrappedValue.bring(back: sent)
            failed += 1
        }, withheld: { [$draft] in
            $draft.wrappedValue.notice = "Return not sent: the session changed. Check it, then tap return."
            failed += 1
        }, unsure: { [$draft] in
            dictation.cancel()
            $draft.wrappedValue.bring(back: sent)
            $draft.wrappedValue.notice = "The connection dropped. Your message may not have arrived."
            failed += 1
        }) {
            draft = Drafts.Draft()
            taps += 1
        } else {
            failed += 1
        }
    }

    private static func spoken(_ key: TerminalScreen.Key) -> String {
        switch key {
        case .escape: "Escape"
        case .interrupt: "Control C"
        case .tab: "Tab"
        case .backTab: "Shift Tab"
        case .up: "Up"
        case .down: "Down"
        case .left: "Left"
        case .right: "Right"
        case .backspace: "Delete"
        case .enter: "Return"
        }
    }
}

/// Tap to start and tap again to stop, or hold while speaking and let go to stop. One view for both
/// states, so a hold that starts dictation isn't cut off when the icon changes.
struct MicButton: View {
    let dictation: Dictation
    let start: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pressed: (at: ContinuousClock.Instant, started: Bool)?
    /// Reset by SwiftUI also when the touch is cancelled (a system alert), which never calls onEnded.
    @GestureState private var down = false
    /// Longer than a tap: letting go stops.
    static let hold: Duration = .milliseconds(350)

    var body: some View {
        let phase = dictation.phase, active = phase != .idle, heard = phase == .listening || phase == .finishing
        ActionIcon(name: !active ? "mic.fill" : heard ? "waveform" : "mic")
            .foregroundStyle(active ? Color.white : Color.primary)
            .padding(12)
            .glassEffect(active ? .regular.tint(Theme.accentFill).interactive() : .regular.interactive(), in: .circle)
            // Grows with the voice: it is heard.
            .background {
                Circle().fill(Theme.accentFill.opacity(phase == .listening ? 0.3 : 0))
                    .scaleEffect(phase == .listening && !reduceMotion ? 1 + 0.45 * dictation.level : 0.9)
                    .animation(.easeOut(duration: 0.12), value: dictation.level)
            }
            .scaleEffect(pressed != nil ? 0.92 : 1)
            .animation(.snappy(duration: 0.15), value: pressed != nil)
            .contentShape(.circle)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($down) { _, state, _ in state = true }
                .onChanged { _ in
                    guard pressed == nil else { return }
                    pressed = (.now, !active)
                    if !active { start() }
                }
                .onEnded { _ in
                    guard let p = pressed else { return }
                    pressed = nil
                    // Held: let go ends it. A tap that started it leaves it running; a tap while running stops it.
                    if !p.started || ContinuousClock.now - p.at >= Self.hold { dictation.stop() }
                })
            .onChange(of: down) { _, now in if !now { pressed = nil } }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(active ? "Stop Dictation" : "Dictate")
            .accessibilityIdentifier(active ? "stopDictation" : "dictate")
            .accessibilityAction { active ? dictation.stop() : start() }
    }
}

struct ActionIcon: View {
    let name: String
    var body: some View {
        Image(systemName: name).font(.body.weight(.semibold)).frame(width: 22, height: 22)
    }
}

private struct MediaCheck: Hashable {
    let connection: Int
    let activity: String?
    let offered: Bool
}

private struct Attach: Hashable {
    let remote: ObjectIdentifier
    let connection: Int
    let pid: Int?
}

/// A permission's command, the same in the list and on the session.
struct CommandText: View {
    let text: String
    /// nil: all of it.
    var lines: Int? = 3

    var body: some View {
        Text(text)
            .font(.footnote.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(lines)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 10))
    }
}

/// The rows alone: a pinch (in the parent) doesn't redo them, and a row is redrawn only when its
/// generation changed.
private struct Rows: View {
    let screen: TerminalScreen
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(screen.grid.indices, id: \.self) { i in
                RowText(row: screen.grid[i]).equatable()
            }
        }
        // One element for VoiceOver, built only while it runs.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(voiceOver ? screen.grid.map { String($0.text.characters) }.joined(separator: "\n") : "Terminal")
    }
}

private struct RowText: View, Equatable {
    let row: TerminalScreen.Row

    var body: some View { Text(row.text).lineLimit(1).fixedSize() }
}
