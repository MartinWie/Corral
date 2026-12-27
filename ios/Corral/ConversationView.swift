import CorralWire
import SwiftUI

/// One message of an agent session, as the server reads it from the transcript.
struct ChatMessage: Identifiable, Equatable {
    /// Where its line starts (and which of the line's messages), else its content: stays put while the window slides.
    let id: String
    let role: String
    let text: String
    let date: Date?
    /// Where its line starts in the transcript (none for OpenCode).
    let at: Int64?
    /// A question's parts and answers.
    let asked: [Asked]?

    struct Asked: Equatable {
        let header: String
        let question: String
        let answer: String?
    }
}

/// One answer to `conversation`: the messages before `before` (the end by default), or nil when the end
/// is unchanged since `since` (the transcript's size).
struct ConversationPage {
    var messages: [ChatMessage]?
    var size: Int64?
    /// Where the first message's line starts: the page before ends there (0 or nil: none).
    var start: Int64?
    /// The transcript's file: another one is a new conversation.
    var file: String?
    var note: String?
}

/// What a conversation screen shows, put together from the server's pages.
struct ConversationLog: Equatable {
    private(set) var messages: [ChatMessage]?
    private(set) var size: Int64?
    private(set) var file: String?
    /// Where the first message shown starts: earlier pages end there (0 or nil: none).
    private(set) var earliest: Int64?

    /// What one screen keeps at most (earlier pages stop loading there).
    static let maxMessages = 5000

    var hasEarlier: Bool { (earliest ?? 0) > 0 && (messages?.count ?? 0) < Self.maxMessages }

    /// The latest page. What came before it stays, unless a gap opened since the last look or it's another
    /// conversation: then it starts over.
    mutating func take(_ r: ConversationPage) {
        guard let latest = r.messages else { return }
        let start = r.start ?? 0
        defer { size = r.size }
        if r.file == file, let messages, let size, start <= size, (r.size ?? 0) >= size, latest.allSatisfy({ $0.at != nil }) {
            // Fewer bytes of messages than before may reach further back.
            if let e = earliest { earliest = min(e, start) }
            self.messages = Array((messages.filter { ($0.at ?? .max) < start } + latest).suffix(Self.maxMessages))
            return
        }
        file = r.file
        earliest = r.start
        messages = latest
    }

    /// Its last messages (whole lines), to open with next time; what came before loads again.
    func tail(_ count: Int = 100) -> ConversationLog {
        guard let messages, messages.count > count, let first = messages[messages.count - count].at else { return self }
        var out = self
        out.messages = messages.filter { ($0.at ?? .max) >= first }
        out.earliest = first
        return out
    }

    /// The page before `end`. One without messages (long tool output) still moves `earliest` back.
    mutating func prepend(_ r: ConversationPage, before end: Int64) {
        guard let older = r.messages, let current = messages, r.file == file, earliest == end else { return }
        let start = r.start ?? 0
        earliest = start < end ? start : 0
        messages = Array((older.filter { ($0.at ?? 0) < end } + current).suffix(Self.maxMessages))
    }
}

extension Remote {
    func conversation(_ session: UUID, since: Int64? = nil, before: Int64? = nil) async throws -> ConversationPage {
        var fields: [String: Any] = ["session": session.uuidString]
        if let since { fields["since"] = since }
        if let before { fields["before"] = before }
        let r = try await request("conversation", fields)
        var page = ConversationPage(size: (r["size"] as? NSNumber)?.int64Value, start: (r["start"] as? NSNumber)?.int64Value,
                                    file: r["file"] as? String, note: r["note"] as? String)
        if r["unchanged"] as? Bool == true { return page }
        var seen: [String: Int] = [:]
        page.messages = (r["messages"] as? [[String: Any]] ?? []).compactMap { m -> ChatMessage? in
            guard let role = m["role"] as? String, let text = m["text"] as? String else { return nil }
            let ts = m["ts"] as? Double, at = (m["at"] as? NSNumber)?.int64Value
            let base = at.map { "@\($0)" } ?? "\(role)|\(ts ?? 0)|\(text.hashValue)"
            seen[base, default: 0] += 1
            let asked = (m["asked"] as? [[String: Any]])?.compactMap { a in
                (a["question"] as? String).map { ChatMessage.Asked(header: a["header"] as? String ?? "", question: $0, answer: a["answer"] as? String) }
            }
            return ChatMessage(id: base + "|\(seen[base]!)", role: role, text: text, date: ts.map(Date.init(timeIntervalSince1970:)),
                               at: at, asked: asked)
        }
        return page
    }
}

/// An agent session as a conversation: what was asked, answered and run, in readable text. Reloaded when
/// its status changes (and a few times after: agents write their last message once they report being done),
/// and every 2 s while it works and this is on screen. Scrolling to the top loads the messages before.
struct ConversationView: View {
    let remote: Remote
    let session: UUID
    @State private var log: ConversationLog
    @State private var note: String?
    @State private var failure: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Opens with what was read last time, then catches up.
    init(remote: Remote, session: UUID) {
        self.remote = remote
        self.session = session
        _log = State(initialValue: remote.conversations[session] ?? ConversationLog())
    }

    /// Seconds between the looks after a status change that isn't "working".
    static let settling = [0.5, 1, 2, 4]

    private var messages: [ChatMessage]? { log.messages }
    private var status: SessionStatus? { remote.sessions.first { $0.id == session } }
    private var activity: String? { status?.activity }

    var body: some View {
        Group {
            if messages == nil, let failure {
                ContentUnavailableView("Can’t Load the Conversation", systemImage: "exclamationmark.bubble", description: Text(failure))
            } else if let messages, messages.isEmpty, !log.hasEarlier {
                ContentUnavailableView("No Messages Yet", systemImage: "text.bubble",
                                       description: Text(note ?? "The conversation shows here once the agent writes it."))
            } else if let messages {
                MessageScroll(messages: messages) {
                    if log.hasEarlier {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .task(id: Earlier(end: log.earliest, file: log.file, connection: remote.connection)) { await loadEarlier() }
                    }
                } row: { m in
                    MessageRow(message: m, waiting: m.id == messages.last?.id && status?.asksQuestion == true)
                } bottom: {
                    if activity == "working" {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Working…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                    }
                }
            } else {
                ProgressView()
            }
        }
        .onDisappear { if log.messages?.isEmpty == false { remote.conversations[session] = log.tail() } }
        .task(id: Refresh(connection: remote.connection, activity: activity)) {
            var after = Self.settling[...]
            repeat {
                await load()
                // Nothing shown yet and it failed: tried again, less often.
                let failed = failure != nil && messages == nil
                guard let wait = failed ? 5 : activity == "working" ? 2 : after.popFirst(),
                      (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
            } while !Task.isCancelled
        }
    }

    private struct Earlier: Equatable {
        let end: Int64?
        let file: String?
        let connection: Int
    }

    private struct Refresh: Equatable {
        let connection: Int
        let activity: String?
    }

    private func load() async {
        guard remote.state == .ready else { return }
        do {
            let r = try await remote.conversation(session, since: log.file == nil ? nil : log.size)
            failure = nil
            note = r.note
            var next = log
            next.take(r)
            guard next != log else { return }
            // New messages slide in; the first ones are there at once.
            let slides = !reduceMotion && log.messages?.isEmpty == false && next.messages?.last?.id != log.messages?.last?.id
            withAnimation(slides ? .snappy : nil) { log = next }
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
        }
    }

    /// The page before; its new start runs this again while the spinner shows (also after one without messages).
    private func loadEarlier() async {
        while !Task.isCancelled, let end = log.earliest {
            if remote.state == .ready, let r = try? await remote.conversation(session, before: end) {
                return log.prepend(r, before: end)
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }
}

/// Messages that open at their end and follow new ones, with `top` above the first (the loader of earlier ones). Further
/// up what is read stays where it is, whatever comes in above or below; a button leads back to the end.
struct MessageScroll<Message: Identifiable & Equatable, Top: View, Row: View, Bottom: View>: View {
    let messages: [Message]
    @ViewBuilder let top: () -> Top
    @ViewBuilder let row: (Message) -> Row
    @ViewBuilder let bottom: () -> Bottom
    @State private var place = ScrollPosition()
    @State private var atEnd = true
    @State private var isScrolling = false
    /// Where the blocks are counted from, so that they stay the same ones: the first message there was.
    @State private var origin: Message.ID?
    @State private var keeper = ScrollKeeper()

    private static var nearEnd: CGFloat { 40 }

    private struct Extent: Equatable {
        let below: CGFloat, content: CGFloat, visible: CGFloat
        init(_ g: ScrollGeometry) {
            below = g.contentSize.height + g.contentInsets.bottom - g.contentOffset.y - g.containerSize.height
            (content, visible) = (g.contentSize.height, g.containerSize.height)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                top()
                ForEach(MessageBlock.cut(messages, from: origin)) { b in
                    let first = b.messages.first?.id.hashValue ?? 0
                    BlockView(messages: b.messages, row: row)
                        .onGeometryChange(for: ScrollKeeper.Block.self) { g in
                            let f = g.frame(in: .named(Self.content))
                            return .init(first: first, top: f.minY, bottom: f.maxY)
                        } action: { now in
                            keeper.blocks[b.id] = now
                            if !atEnd, !isScrolling { keeper.moved(b.id) }
                        }
                        .onDisappear { keeper.blocks[b.id] = nil }
                }
                bottom()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .coordinateSpace(.named(Self.content))
            .background(ScrollFinder { keeper.scroll = $0 })
        }
        .scrollPosition($place)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        .onAppear { origin = origin ?? messages.first?.id }
        .onScrollPhaseChange { _, now in
            isScrolling = now != .idle
            if !isScrolling, !atEnd { keeper.hold() }
        }
        .onScrollGeometryChange(for: Extent.self, of: Extent.init) { was, now in
            if now.below <= Self.nearEnd {
                atEnd = true
                keeper.release()
            // Only the user leaves the end: content that just grew is followed.
            } else if atEnd, isScrolling || was.content == now.content && was.visible == now.visible {
                atEnd = false
                if !isScrolling { keeper.hold() }
            } else if !atEnd, !isScrolling {
                keeper.restore()
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !atEnd {
                Button { withAnimation(.snappy) { place.scrollTo(edge: .bottom) } } label: {
                    Image(systemName: "arrow.down").font(.body.weight(.semibold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(12)
                .accessibilityLabel("Go to the latest message")
                .accessibilityIdentifier("to-end")
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: atEnd)
    }

    private static var content: String { "messages" }
}

/// Messages in a row: the unit that is drawn or not. A lazy stack guesses the heights of what it hasn't drawn, and what
/// is read jumps when it guesses anew.
struct MessageBlock<Message: Identifiable>: Identifiable {
    static var size: Int { 20 }
    /// Counted from `origin`: negative for earlier ones.
    let id: Int
    let messages: ArraySlice<Message>

    static func cut(_ all: [Message], from origin: Message.ID?) -> [MessageBlock] {
        guard !all.isEmpty else { return [] }
        let zero = origin.flatMap { o in all.firstIndex { $0.id == o } } ?? 0
        func block(_ i: Int) -> Int { Int((Double(i - zero) / Double(size)).rounded(.down)) }
        return (block(0)...block(all.count - 1)).map { b in
            MessageBlock(id: b, messages: all[max(0, zero + b * size)..<min(all.count, zero + (b + 1) * size)])
        }
    }
}

/// A block, or while it is far off the room it takes.
private struct BlockView<Message: Identifiable & Equatable, Row: View>: View {
    let messages: ArraySlice<Message>
    let row: (Message) -> Row
    @State private var isNear = true
    /// As measured, for this width.
    @State private var size: CGSize?

    var body: some View {
        Group {
            if !isNear, let size {
                Color.clear.frame(height: size.height)
            } else {
                VStack(alignment: .leading, spacing: 14) { ForEach(messages) { row($0) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGSize.self, of: \.size) { size = $0 }
            }
        }
        .onGeometryChange(for: Bool.self) { g in
            let f = g.frame(in: .scrollView), view = g.bounds(of: .scrollView)?.height ?? 0
            return f.maxY > -1000 && f.minY < view + 1000
        } action: { isNear = $0 }
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { if let size, abs(size.width - $0) > 0.5 { self.size = nil } }
        .onChange(of: messages) { size = nil }
    }
}

/// Keeps what is at the top of the view where it is on screen while nobody scrolls.
@MainActor
final class ScrollKeeper {
    nonisolated struct Block: Equatable, Sendable {
        /// Tells its first message.
        let first: Int
        let top: CGFloat, bottom: CGFloat
    }

    weak var scroll: UIScrollView?
    /// Where the blocks are in the content.
    var blocks: [Int: Block] = [:]
    /// The one at the top of the view, with the offset then.
    private var held: (id: Int, block: Block, y: CGFloat)?

    func hold() {
        guard let y = scroll?.contentOffset.y else { return }
        let above = blocks.filter { $0.value.top <= y + 1 }.max { $0.value.top < $1.value.top }
        held = (above ?? blocks.min { $0.value.top < $1.value.top }).map { ($0.key, $0.value, y) }
    }

    func release() { held = nil }
    func moved(_ block: Int) { if held?.id == block { restore() } }

    func restore() {
        guard let held, let scroll, let now = blocks[held.id] else { return }
        // Earlier messages may have filled it up from above.
        let by = now.first == held.block.first ? now.top - held.block.top : now.bottom - held.block.bottom
        let y = held.y + by
        if abs(y - scroll.contentOffset.y) > 0.3 { scroll.contentOffset.y = y }
        self.held = (held.id, now, y)
    }
}

/// Finds the scroll view it is in.
private struct ScrollFinder: UIViewRepresentable {
    let found: (UIScrollView) -> Void

    final class Finder: UIView {
        var found: (UIScrollView) -> Void = { _ in }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            var v = superview
            while let now = v, !(now is UIScrollView) { v = now.superview }
            if let s = v as? UIScrollView { found(s) }
        }
    }

    func makeUIView(context: Context) -> Finder {
        let v = Finder()
        v.isUserInteractionEnabled = false
        v.found = found
        return v
    }
    func updateUIView(_ v: Finder, context: Context) {}
}

/// What the user said.
struct UserBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.body)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Theme.accent.opacity(0.16), in: .rect(cornerRadius: 18))
    }
}

private struct MessageRow: View {
    let message: ChatMessage
    /// The question up now (its card answers it).
    var waiting = false

    var body: some View {
        switch message.role {
        case "question":
            QuestionRow(asked: message.asked ?? [], waiting: waiting)
        case "user":
            HStack {
                Spacer(minLength: 48)
                UserBubble(text: message.text)
            }
        case "tool":
            Label {
                Text(message.text).font(.footnote.monospaced()).lineLimit(2).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "chevron.right.2").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, 2)
        default:
            AgentText(text: message.text)
        }
    }
}

/// What an agent said: prose with inline Markdown, code and tables.
struct AgentText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(MarkdownBlock.split(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .code(let text):
                    ScrollView(.horizontal) {
                        Text(text).font(.footnote.monospaced()).textSelection(.enabled).padding(12)
                    }
                    .scrollIndicators(.hidden)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                case .table(let table): TableText(table: table)
                case .prose(let text): Text(Self.markdown(text)).font(.body).textSelection(.enabled)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

/// A table; one wider than the screen scrolls sideways.
struct TableText: View {
    let table: MarkdownTable

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                row(table.header, isHeader: true)
                ForEach(Array(table.rows.enumerated()), id: \.offset) { _, cells in
                    Divider().gridCellUnsizedAxes(.horizontal)
                    row(cells)
                }
            }
            .background(.quaternary.opacity(0.2))
            .clipShape(.rect(cornerRadius: 12))
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .clipShape(.rect(cornerRadius: 12))
    }

    private func row(_ cells: [String], isHeader: Bool = false) -> some View {
        GridRow {
            ForEach(Array(cells.enumerated()), id: \.offset) { i, cell in
                let align = table.align[i]
                WidthCap(limit: 240) {
                    Text(AgentText.markdown(cell)).font(isHeader ? .subheadline.weight(.semibold) : .subheadline)
                        .multilineTextAlignment(align == .right ? .trailing : align == .center ? .center : .leading)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                // The whole column: a row's background is drawn cell by cell.
                .frame(maxWidth: isHeader ? .infinity : nil, alignment: align == .right ? .trailing : align == .center ? .center : .leading)
                .background(.quaternary.opacity(isHeader ? 0.5 : 0))
                .gridColumnAlignment(align == .right ? .trailing : align == .center ? .center : .leading)
            }
        }
    }
}

/// As wide as its content likes, up to `limit`: there it wraps. (A plain frame lets text in a sideways scroll view run on.)
private struct WidthCap: Layout {
    let limit: CGFloat

    private func size(_ v: LayoutSubview) -> CGSize {
        let ideal = v.sizeThatFits(.unspecified)
        return ideal.width <= limit ? ideal : v.sizeThatFits(.init(width: limit, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { subviews.first.map(size) ?? .zero }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let v = subviews.first else { return }
        v.place(at: bounds.origin, proposal: .init(size(v)))
    }
}

/// A question Claude asked: each part with its answer, as a quiet card.
private struct QuestionRow: View {
    let asked: [ChatMessage.Asked]
    let waiting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(asked.enumerated()), id: \.offset) { _, a in
                VStack(alignment: .leading, spacing: 6) {
                    if !a.header.isEmpty {
                        Text(a.header.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    Text(a.question).font(.subheadline.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    if let answer = a.answer {
                        Label(answer, systemImage: "checkmark")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                    } else {
                        Text(waiting ? "Waiting for your answer" : "Not answered")
                            .font(.footnote)
                            .foregroundStyle(waiting ? Theme.attention : .secondary)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .combine)
    }
}
