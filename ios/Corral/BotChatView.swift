import SwiftUI

/// A chat with a bot, a channel, or a channel's thread, as the Mac has it, or while that is away the bot's server. Loaded again when a session's state
/// changes, a few times after (what a bot said is posted once its turn is over), and every 2 s while one works.
struct BotChatView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let link: BotLink
    @State private var chat: BotChat?
    @State private var count = Self.page
    /// Counts what was sent from here.
    @State private var told = 0
    @State private var failure: String?
    /// The Mac said no (the chat is gone): asked again only when something changes.
    @State private var refused = false

    static let page = 60

    private var mac: Remote? { model.mac(link.pairing) }
    private var room: BotRoom? { model.bots.room(link) }
    /// Who answers: the Mac or the bot's server.
    private var door: Remote? { model.bots.door(link, model) }
    private var ready: Bool { door != nil }

    var body: some View {
        Group {
            if let chat {
                if chat.lines.isEmpty, chat.work.isEmpty {
                    ContentUnavailableView("Say Hello", systemImage: "bubble.left.and.bubble.right",
                                           description: Text(room?.channel == true ? "Mention a bot with @ to ask it." : "Write a message to get started."))
                } else {
                    messages(chat)
                }
            } else if let failure {
                ContentUnavailableView("Can’t Load the Chat", systemImage: "exclamationmark.bubble", description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(chat == nil || ready && !refused ? 1 : 0.45)
        .overlay(alignment: .top) {
            if ready, !refused, chat?.served == true {
                Label("Your Mac is away. Its server answers.", systemImage: "server.rack")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 8)
                    .transition(.opacity)
                    .accessibilityIdentifier("botServed")
            } else if !ready || refused && chat != nil {
                Label(ready ? failure ?? "Can’t load the chat" : "Not connected to your Mac", systemImage: ready ? "exclamationmark.bubble" : "wifi.exclamationmark")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 8)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: ready)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let mac, let door, chat != nil {
                // Files go through the Mac.
                BotComposer(mac: door, attaches: door.takesFiles && door.machine.info.isMac, draft: draft(mac), members: room?.channel == true ? chat?.bots ?? [] : [],
                            working: chat?.work.isEmpty == false, placeholder: link.thread == nil ? "Message" : "Reply",
                            send: { try await tell("bot-post", ["text": $0, "id": $1.uuidString]) }, stop: { try await tell("bot-stop") })
            }
        }
        .pushThread((link.thread ?? link.room).uuidString)
        .navigationTitle(link.thread != nil ? "Thread" : (room?.channel == true ? "# " : "") + (room?.name ?? "Chat"))
        .navigationSubtitle(link.thread != nil ? "# " + (room?.name ?? "") : room?.about ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Several bots have several: each one that asks offers its own.
            if let only = chat?.sessions.first, chat?.sessions.count == 1, let session = sessionLink(only) {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: session) { Image(systemName: "apple.terminal").foregroundStyle(Color.primary) }
                        .accessibilityLabel("Show Session")
                        .accessibilityIdentifier("botSession")
                }
            }
        }
        .task(id: Refresh(pulse: model.pulse, count: count, told: told)) {
            var after = ConversationView.settling[...]
            repeat {
                await load()
                guard let wait = chat?.work.contains(where: \.runs) == true ? 2 : chat == nil && !refused ? 5 : after.popFirst() ?? (chat != nil && refused ? 20 : nil),
                      (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
            } while !Task.isCancelled
        }
        // Read by now: the list's badge goes.
        .onDisappear { Task { await model.bots.refresh(model) } }
    }

    private struct Refresh: Equatable {
        let pulse: Int
        let count: Int
        let told: Int
    }

    private func messages(_ chat: BotChat) -> some View {
        MessageScroll(messages: chat.lines) {
            if chat.more {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 6)
                    .task(id: chat.lines.first?.id) { count = max(count, chat.lines.count) + Self.page }
            }
        } row: { line in
            BotLineRow(line: line, face: chat.bots.first { $0.id == line.bot }, link: link,
                       thread: room?.channel == true && !chat.served && link.thread == nil && !line.notice ? BotLink(pairing: link.pairing, room: link.room, thread: line.id) : nil)
        } bottom: {
            ForEach(chat.work) { w in
                BotWorkRow(work: w, face: chat.bots.first { $0.id == w.bot }, pairing: link.pairing, session: w.session.flatMap(sessionLink)) { allow, prompt, pick in
                    try await tell("bot-answer", ["prompt": prompt, "allow": allow].merging(pick.map { ["pick": $0] } ?? [:]) { $1 })
                }
            }
        }
    }

    private func sessionLink(_ s: BotSession) -> SessionLink? {
        model.machine(s.machine, in: link.pairing).map { SessionLink(machine: $0.id, session: s.session) }
    }

    private func draft(_ mac: Remote) -> Binding<Drafts.Draft> {
        Binding { [drafts = model.drafts, id = mac.id, key = link.thread ?? link.room] in drafts[id, key] }
            set: { [drafts = model.drafts, id = mac.id, key = link.thread ?? link.room] in drafts[id, key] = $0 }
    }

    private var place: [String: Any] {
        var p: [String: Any] = ["room": link.room.uuidString]
        if let t = link.thread { p["thread"] = t.uuidString }
        return p
    }

    private func load() async {
        // Opened from a notification: the list hasn't asked for the rooms yet.
        // Or the Mac left or is back: only the list asked who answers, and it is covered.
        if room == nil || door == nil || door?.machine.info.isMac == false && mac?.hasBots == true { await model.bots.refresh(model) }
        guard let door else { return }
        do {
            var ask = place
            ask["cmd"] = "bot-chat"
            ask["count"] = count
            ask["seen"] = true
            if let v = chat?.version { ask["since"] = v }
            let r = try await door.app(ask)
            failure = nil
            refused = false
            guard let next = BotChat(r.fields, from: door.machine.info.id) else { return }
            let slides = !reduceMotion && chat != nil && chat?.lines.last?.id != next.lines.last?.id
            withAnimation(slides ? .snappy : nil) { chat = next }
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
            refused = error is WireClient.ServerError
            // Corral on the Mac ended: its server may have the chat.
            if refused, door.machine.info.isMac { await model.bots.refresh(model) }
        }
    }

    private func tell(_ cmd: String, _ fields: [String: Any] = [:]) async throws {
        guard let door else { throw WireClient.Closed() }
        _ = try await door.app(place.merging(fields) { _, new in new }.merging(["cmd": cmd]) { _, new in new })
        await load()
        // Its answer is asked for, however long the chat was quiet.
        told += 1
    }
}

/// One message: the user's on the right, a bot's or another person's with picture and name, Corral's own small and quiet.
private struct BotLineRow: View {
    let line: BotLine
    let face: BotFace?
    let link: BotLink
    let thread: BotLink?
    @Environment(AppModel.self) private var model

    var body: some View {
        if line.notice {
            Text(line.name.isEmpty ? line.text : "\(line.name): \(line.text)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
        } else if let author = line.author {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .frame(width: 32, height: 32)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(author).font(.subheadline.weight(.semibold))
                        time
                    }
                    sent
                    threadLink
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if line.bot == nil {
            VStack(alignment: .trailing, spacing: 4) {
                if let t = line.trigger {
                    Label(t, systemImage: "bolt.fill").font(.caption).foregroundStyle(.secondary)
                }
                sent
                threadLink
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack(alignment: .top, spacing: 10) {
                BotAvatar(pairing: link.pairing, picture: face?.picture, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(line.name).font(.subheadline.weight(.semibold))
                        BotMark.Icon(mark: face?.mark)
                        time
                    }
                    if !line.text.isEmpty { AgentText(text: line.text) }
                    if !line.files.isEmpty { ChatFilesView(files: line.files, link: link).padding(.top, 2) }
                    threadLink
                }
            }
        }
    }

    /// A person's: their files on top, as they were picked.
    @ViewBuilder private var sent: some View {
        if !line.files.isEmpty { ChatFilesView(files: line.files, link: link).frame(maxWidth: 260) }
        if !line.text.isEmpty { UserBubble(text: line.text) }
    }

    private var time: some View {
        Text(line.date, format: Calendar.current.isDateInToday(line.date) ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute())
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder private var threadLink: some View {
        if let thread {
            Button { model.stack.append(thread) } label: {
                Text(line.replies == 0 ? "Reply in thread" : line.replies == 1 ? "1 reply" : "\(line.replies) replies")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(line.replies == 0 ? Color.secondary : Theme.accent)
                    .padding(.vertical, 4)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
    }
}

/// A bot at work, or what it asks.
private struct BotWorkRow: View {
    let work: BotWork
    let face: BotFace?
    let pairing: UUID
    let session: SessionLink?
    /// `pick`: which answer to a question.
    let answer: (_ allow: Bool, _ prompt: String, _ pick: Int?) async throws -> Void
    @Environment(AppModel.self) private var model
    @State private var busy = false
    /// The error and the prompt it was for.
    @State private var error: (prompt: String, text: String)?
    @State private var failed = 0

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            BotAvatar(pairing: pairing, picture: face?.picture, size: 32)
            switch work.state {
            case .busy(let what):
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(what).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(minHeight: 32)
                .accessibilityElement(children: .combine)
            case .owner(let name):
                Label("Waits for \(name) to answer", systemImage: "hourglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 32)
            case .asking(let what):
                card("Needs an answer") {
                    if !what.isEmpty { Text(what).font(.subheadline) }
                    open("Answer in Session")
                }
            case .question(let text, let prompt, let answers):
                card("Asks") {
                    Text(text + (answers.isEmpty ? "\n\nSkip it, then write your answer." : "")).font(.subheadline)
                    if let error, error.prompt == prompt { Text(error.text).font(.footnote).foregroundStyle(Theme.failed) }
                    ForEach(Array(answers.enumerated()), id: \.offset) { i, title in
                        Button { tap(true, prompt, pick: i) } label: { Text(title).frame(maxWidth: .infinity) }
                            .buttonStyle(.glass)
                            .foregroundStyle(Color.primary)
                    }
                    .disabled(busy)
                    Button("Skip") { tap(false, prompt) }.font(.subheadline).foregroundStyle(.secondary).disabled(busy)
                }
            case .waiting(let text, let prompt, let canAllow):
                card("Permission needed") {
                    CommandText(text: text, lines: nil)
                    if let error, error.prompt == prompt { Text(error.text).font(.footnote).foregroundStyle(Theme.failed) }
                    HStack(spacing: 10) {
                        Button { tap(false, prompt) } label: { Text("Deny").frame(maxWidth: .infinity) }
                            .buttonStyle(.glass)
                            .foregroundStyle(Color.primary)
                        if canAllow {
                            Button { tap(true, prompt) } label: { Text("Allow").fontWeight(.semibold).frame(maxWidth: .infinity) }
                                .buttonStyle(.glassProminent)
                                .tint(Theme.accentFill)
                        } else {
                            // Not all of it is shown: its own screen has the whole prompt.
                            open("Review")
                        }
                    }
                    .disabled(busy)
                }
            }
        }
        .sensoryFeedback(.error, trigger: failed)
    }

    private func card(_ title: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label((face.map { $0.name + ": " } ?? "") + title, systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.attention)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 16))
    }

    @ViewBuilder private func open(_ title: String) -> some View {
        if let session {
            Button { model.stack.append(session) } label: { Text(title).fontWeight(.semibold).frame(maxWidth: .infinity) }.buttonStyle(.glass)
        } else {
            Text("Answer it on your Mac.").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func tap(_ allow: Bool, _ prompt: String, pick: Int? = nil) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await answer(allow, prompt, pick)
                error = nil
            } catch {
                self.error = (prompt, error.localizedDescription)
                failed += 1
            }
        }
    }
}

/// The message field, with a channel's bots to mention, dictation, and Stop while one works.
private struct BotComposer: View {
    let mac: Remote
    let attaches: Bool
    @Binding var draft: Drafts.Draft
    let members: [BotFace]
    let working: Bool
    let placeholder: String
    /// The id is the message's: sent again after a lost answer, it isn't said twice.
    let send: (String, UUID) async throws -> Void
    let stop: () async throws -> Void
    @State private var dictation = Dictation()
    @State private var caret = MessageField.Caret()
    @State private var typing = false
    @State private var taps = 0
    @State private var failed = 0
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 8) {
            if working || typing && !members.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        if working {
                            Button("Stop", systemImage: "stop.fill") { halt() }.accessibilityIdentifier("botStop")
                        }
                        if typing {
                            ForEach(members) { m in Button("@" + m.name) { mention(m.name) } }
                        }
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .buttonStyle(.glass)
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
                .transition(.opacity)
            }
            if let notice = draft.notice {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(Theme.failed)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24)
            }
            if dictation.phase != .idle { DictationBar(dictation: dictation).transition(.opacity) }
            AttachedStrip(remote: mac, session: nil, draft: $draft)
            HStack(spacing: 8) {
                if attaches { AttachButton(draft: $draft) }
                MessageField(text: $draft.text, placeholder: dictation.phase == .listening ? "Listening…" : placeholder,
                             caret: caret, onSubmit: submit, onEdit: { draft.notice = nil },
                             onCaret: { dictation.edited($0, caret: $1, busy: $2) }, onFocus: { typing = $0 })
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                MicButton(dictation: dictation, start: dictate)
                if dictation.phase == .idle, !draft.isBlank {
                    Button(action: submit) { ActionIcon(name: "arrow.up").padding(5) }
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.circle)
                        .tint(Theme.accentFill)
                        .disabled(!draft.isUploaded)
                        .accessibilityLabel("Send")
                        .accessibilityIdentifier("botSend")
                }
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .animation(.snappy, value: working)
        .animation(.snappy, value: typing)
        .sensoryFeedback(.impact(weight: .light), trigger: taps)
        .sensoryFeedback(.error, trigger: failed)
        .sensoryFeedback(.start, trigger: dictation.phase == .listening) { _, now in now }
        .animation(.snappy, value: dictation.phase == .idle)
        // The last words still land in the draft.
        .onDisappear { dictation.stop() }
        .onChange(of: scenePhase) { _, now in if now == .background { dictation.stop() } }
        .dictationProblem(dictation)
    }

    private func dictate() {
        draft.notice = nil
        dictation.start(in: draft.text, caret: caret.at) { [$draft, caret] text, at in
            caret.wanted = at
            $draft.wrappedValue.text = text
        }
    }

    private func mention(_ name: String) {
        let gap = draft.text.isEmpty || draft.text.last?.isWhitespace == true ? "" : " "
        draft.text += gap + "@" + name + " "
        caret.wanted = draft.text.utf16.count
        dictation.edited(draft.text, caret: draft.text.utf16.count)
    }

    /// Cleared at once; back in the field when it didn't get there.
    private func submit() {
        guard dictation.phase == .idle else { return dictation.stop() }
        guard draft.isUploaded else {
            if !draft.files.isEmpty || draft.adding > 0 { failed += 1 }
            return
        }
        let sent = draft
        guard !sent.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft = Drafts.Draft()
        taps += 1
        let id = sent.unsure.flatMap { $0.text == sent.message ? $0.id : nil } ?? UUID()
        Task { [$draft] in
            do {
                try await send(sent.message, id)
            } catch {
                dictation.cancel()
                $draft.wrappedValue.bring(back: sent)
                $draft.wrappedValue.unsure = .init(text: sent.message, id: id)
                // An answer that never came may mean it arrived.
                $draft.wrappedValue.notice = error is WireClient.ServerError ? error.localizedDescription
                    : "The connection dropped. Your message may not have arrived."
                failed += 1
            }
        }
    }

    private func halt() {
        taps += 1
        Task {
            do { try await stop() } catch {
                draft.notice = error.localizedDescription
                failed += 1
            }
        }
    }
}
