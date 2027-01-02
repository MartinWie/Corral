import CorralWire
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
    /// When the chat was read last, and as of when it is on disk.
    @State private var updated: Date?
    @State private var kept: Date?
    @Environment(\.scenePhase) private var phase

    static let page = 60

    private var mac: Remote? { model.mac(link.pairing) }
    private var room: BotRoom? { model.rooms(link.pairing).first { $0.id == link.room } }
    /// Who answers: the Mac or the bot's server.
    private var door: Remote? { model.bots.door(link, model) }
    private var ready: Bool { door != nil }
    /// Its Mac is there, but not Corral.
    private var isClosed: Bool { !ready && mac.map(model.bots.isClosed) == true }
    /// Written here and not in the chat yet.
    private var unsent: [BotLine] {
        guard let mac else { return [] }
        let known = Set(chat?.lines.map(\.id) ?? []), here = (model.drafts.unsent[mac.id] ?? []).filter { $0.room == link.room && !$0.isDeleted }
        let arrived = model.drafts.arrived.filter { $0.room == link.room }, stuck = here.firstIndex { $0.refused != nil } ?? here.count
        func delivery(_ i: Int) -> BotLine.Delivery {
            if let why = here[i].refused { return .refused(why) }
            return model.sender.sending.contains(here[i].id) ? .sending : i > stuck ? .behind : .unsent
        }
        return (arrived.map { ($0, .sending) } + here.indices.map { (here[$0], delivery($0)) })
            .filter { $0.0.thread == link.thread && !known.contains($0.0.id) }.map { BotLine($0, in: model.drafts.outbox, $1) }
    }

    /// Nobody can be asked to delete one that waits.
    private var past: [BotLine] {
        (chat?.lines ?? []).map { l in
            var l = l
            l.delivery = nil
            return l
        }
    }

    var body: some View {
        let unsent = unsent
        Group {
            if chat != nil || !unsent.isEmpty {
                if chat?.lines.isEmpty != false, chat?.work.isEmpty != false, unsent.isEmpty {
                    ContentUnavailableView("Say Hello", systemImage: "bubble.left.and.bubble.right",
                                           description: Text(room?.channel == true ? "Mention a bot with @ to ask it." : "Write a message to get started."))
                } else {
                    messages((ready ? chat?.lines ?? [] : past) + unsent)
                }
            } else if !ready {
                ContentUnavailableView(isClosed ? "Corral Isn’t Open" : "Not Connected", systemImage: isClosed ? "macbook" : "wifi.slash",
                                       description: Text("You can still write. Your message is sent once " + (isClosed ? "Corral is open on \(mac?.name ?? "your Mac") again" : "your Mac can be reached again") + ", while this app is open."))
            } else if let failure {
                ContentUnavailableView("Can’t Load the Chat", systemImage: "exclamationmark.bubble", description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .opacity(chat == nil || !refused ? 1 : 0.45)
        // Takes its room: a short chat begins at the top.
        .safeAreaInset(edge: .top, spacing: 0) {
            if !ready && (chat != nil || !unsent.isEmpty) || refused && chat != nil {
                Label(ready ? failure ?? "Can’t load the chat" : model.bots.notLive(link.pairing, updated, model), systemImage: ready || isClosed ? "exclamationmark.bubble" : "wifi.exclamationmark")
                    .font(.footnote.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .padding(.top, 8)
                    .padding(.horizontal, 12)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: ready)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // Not where this iPhone may only watch, or the chat is gone.
            if let mac, mac.state != .ready || mac.reach != .watching, chat != nil || !refused {
                BotComposer(mac: door ?? mac, attaches: door?.takesFiles ?? true, draft: draft(mac), members: room?.channel == true ? chat?.bots ?? [] : [],
                            working: ready && chat?.work.contains { $0.state != .background } == true, placeholder: link.thread == nil ? "Message" : "Reply",
                            send: { send(mac) }, stop: { try await tell("bot-stop") })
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
            if chat == nil, let was: Kept<BotChat> = await model.seen.chat(.bots(link.pairing), name), chat == nil {
                (chat, updated, kept) = (was.chat, was.date, was.date)
            }
            var after = ConversationView.settling[...]
            repeat {
                await load()
                guard let wait = isClosed ? 20 : chat?.work.contains(where: \.runs) == true ? 2 : chat == nil && !refused ? 5 : after.popFirst() ?? (chat != nil && refused ? 20 : nil),
                      (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
            } while !Task.isCancelled
        }
        // Read by now: the list's badge goes.
        .onDisappear {
            keep()
            Task { await model.bots.refresh(model) }
        }
        .onChange(of: phase) { _, now in if now == .background { keep() } }
    }

    private var name: String { link.room.uuidString + (link.thread.map { "_" + $0.uuidString } ?? "") }

    private func keep() {
        // Not one that isn't shared any more.
        guard let chat, let updated, updated != kept, model.bots.room(link) != nil else { return }
        kept = updated
        model.seen.keep(chat.kept, updated, .bots(link.pairing), name)
    }

    private struct Refresh: Equatable {
        let pulse: Int
        let count: Int
        let told: Int
    }

    private func messages(_ lines: [BotLine]) -> some View {
        MessageScroll(messages: lines) {
            if let chat, chat.more {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 6)
                    .task(id: chat.lines.first?.id) { count = max(count, chat.lines.count) + Self.page }
            }
        } row: { line in
            BotLineRow(line: line, face: chat?.bots.first { $0.id == line.bot }, link: link,
                       thread: room?.channel == true && chat?.served == false && link.thread == nil && !line.notice && !line.isHere ? BotLink(pairing: link.pairing, room: link.room, thread: line.id) : nil,
                       act: act)
        } bottom: {
            ForEach(chat?.work ?? []) { w in
                BotWorkRow(work: w, face: chat?.bots.first { $0.id == w.bot }, pairing: link.pairing, session: w.session.flatMap(sessionLink)) { allow, prompt, pick in
                    try await tell("bot-answer", ["prompt": prompt, "allow": allow].merging(pick.map { ["pick": $0] } ?? [:]) { $1 })
                }
                .disabled(!ready)
                .opacity(ready ? 1 : 0.45)
            }
        }
    }

    private func send(_ mac: Remote) -> Bool {
        let went = model.drafts.queue(mac.id, link, name: room?.name ?? "Chat", isChannel: room?.channel == true || link.thread != nil,
                                      isReachable: model.bots.answering(link, model) != nil)
        model.sender.deliver()
        return went
    }

    /// From the menu of a message that isn't with its bots yet.
    private func act(_ line: BotLine, _ act: BotLineRow.Act) {
        withAnimation(reduceMotion ? nil : .snappy) {
            switch act {
            case .again: model.drafts.sendAgain(line.id)
            case .edit: if let mac { model.drafts.takeBack(line.id, mac.id) }
            case .delete where line.isHere: model.drafts.delete(line.id)
            case .delete:
                Task {
                    do { try await tell("bot-delete", ["id": line.id.uuidString]) } catch { model.notice = .init(text: error.localizedDescription, failed: true) }
                }
            }
        }
        model.sender.deliver()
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
            let arrived = Set(model.drafts.arrived.map(\.id))
            let r = try await door.app(ask)
            failure = nil
            refused = false
            updated = .now
            defer { model.drafts.settle(arrived) }
            guard let next = BotChat(r.fields, from: door.machine.info.id) else { return }
            let slides = !reduceMotion && chat != nil && chat?.lines.last?.id != next.lines.last?.id
            withAnimation(slides ? .snappy : nil) { chat = next }
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
            let answer = error as? WireClient.ServerError
            refused = answer?.isClosed == false
            // Corral on the Mac ended: its server may have the chat.
            if answer != nil, door.machine.info.isMac { await model.bots.refresh(model) }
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
    enum Act { case again, edit, delete }
    let act: (BotLine, Act) -> Void
    @Environment(AppModel.self) private var model

    var body: some View {
        if line.delivery != nil {
            VStack(alignment: .trailing, spacing: 4) {
                sent
                delivery
                threadLink
            }
            .contentShape(.rect)
            .contextMenu { menu }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else if line.notice {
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
        if !line.text.isEmpty { UserBubble(text: line.text, selects: line.delivery == nil) }
    }

    @ViewBuilder private var delivery: some View {
        Group {
            switch line.delivery {
            case .unsent: Label("Not sent yet", systemImage: "clock").foregroundStyle(.secondary)
            case .behind: Label("Waits for the message before it", systemImage: "clock").foregroundStyle(.secondary)
            case .sending: Label("Sending…", systemImage: "arrow.up").foregroundStyle(.secondary)
            case .refused(let why):
                VStack(alignment: .trailing, spacing: 6) {
                    Text("Not sent: \(why)").foregroundStyle(Theme.failed).multilineTextAlignment(.trailing)
                    Button("Send Again") { act(line, .again) }.fontWeight(.medium).foregroundStyle(Theme.accent).buttonStyle(.plain)
                }
            case .waits, nil: EmptyView()
            }
        }
        .font(.footnote)
        .accessibilityIdentifier("delivery")
    }

    @ViewBuilder private var menu: some View {
        if !line.text.isEmpty { Button("Copy", systemImage: "doc.on.doc") { UIPasteboard.general.string = line.text } }
        if line.isHere, line.delivery != .sending { Button("Edit", systemImage: "pencil") { act(line, .edit) } }
        Button("Delete", systemImage: "trash", role: .destructive) { act(line, .delete) }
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
            case .background:
                Label("Waiting for a job to finish", systemImage: "hourglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 32)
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

/// The message field, with a channel's bots to mention and Stop while one works.
private struct BotComposer: View {
    let mac: Remote
    let attaches: Bool
    @Binding var draft: Drafts.Draft
    let members: [BotFace]
    let working: Bool
    let placeholder: String
    /// Takes the draft; false: it stays in the field.
    let send: () -> Bool
    let stop: () async throws -> Void
    @State private var composing = Composing()

    var body: some View {
        Composer(remote: mac, session: nil, attaches: attaches, draft: $draft, placeholder: placeholder, composing: composing, send: submit) {
            if working || composing.typing && !members.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        if working {
                            Button("Stop", systemImage: "stop.fill") { halt() }.accessibilityIdentifier("botStop")
                        }
                        if composing.typing {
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
        }
        .animation(.snappy, value: working)
        .animation(.snappy, value: composing.typing)
    }

    private func mention(_ name: String) {
        let gap = draft.text.isEmpty || draft.text.last?.isWhitespace == true ? "" : " "
        draft.text += gap + "@" + name + " "
        composing.caret.wanted = draft.text.utf16.count
        composing.dictation.edited(draft.text, caret: draft.text.utf16.count)
    }

    private func submit() {
        guard !draft.files.isEmpty || !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if send() { composing.taps += 1 } else { composing.failed += 1 }
    }

    private func halt() {
        composing.taps += 1
        Task {
            do { try await stop() } catch {
                draft.notice = error.localizedDescription
                composing.failed += 1
            }
        }
    }
}
