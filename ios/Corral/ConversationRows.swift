import CorralWire
import SwiftUI

/// A message sent from here, until the conversation has it.
struct SentMessage: Identifiable, Equatable {
    let id: UUID
    let text: String
    /// The transcript and its size when it went: only what came after can be it.
    let file: String?
    let after: Int64

    /// Those the conversation doesn't have yet. One in the agent's queue still counts: `ChatRow.rows` shows it once.
    static func missing(_ sent: [SentMessage], in log: ConversationLog) -> [SentMessage] {
        guard !sent.isEmpty else { return sent }
        // After a `/clear` places are in another file.
        func since(_ s: SentMessage) -> Int64 { s.file == log.file ? s.after : 0 }
        let first = sent.map(since).min() ?? 0
        let said = (log.messages ?? []).filter { $0.role == "user" && ($0.at ?? .max) >= first }.map { (at: $0.at ?? .max, text: plain($0.text)) }
        return sent.filter { s in !said.contains { $0.at >= since(s) && s.isIn($0.text) } }
    }

    private func isIn(_ said: String) -> Bool { said.contains(Self.plain(text).prefix(4000)) }

    func isAmong(_ queued: [String]) -> Bool { queued.contains { isIn(Self.plain($0)) } }

    /// Agents cut and wrap what they take.
    private static func plain(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

/// What a conversation is drawn from, top to bottom.
enum ChatRow: Identifiable, Equatable {
    case message(ChatMessage)
    /// Tool calls in a row, open once the user opened one of them (earlier ones may join); whether each shows is part of it, or the list wouldn't measure it again.
    case steps([ChatMessage], isOpen: Bool)
    /// Some time passed before the message with this id.
    case time(Date, String)
    /// Not read by the agent yet; its place among those.
    case waiting(String, Int)

    var id: String {
        switch self {
        case .message(let m): m.id
        case .steps(let all, _): "steps " + all[0].id
        case .time(_, let id): "time " + id
        case .waiting(_, let n): "waiting \(n)"
        }
    }

    /// Fewer calls than this show one by one.
    static let fewSteps = 3
    static let pause: TimeInterval = 3600

    static func rows(_ log: ConversationLog, sent: [SentMessage] = [], activity: String? = nil, open: Set<String> = []) -> [ChatRow] {
        var out: [ChatRow] = [], steps: [ChatMessage] = [], last: Date?
        func flush() {
            if steps.count < fewSteps { out += steps.map(ChatRow.message) } else { out.append(.steps(steps, isOpen: steps.contains { open.contains($0.id) })) }
            steps = []
        }
        for m in log.messages ?? [] {
            if let date = m.date {
                if let last, date.timeIntervalSince(last) >= pause {
                    flush()
                    out.append(.time(date, m.id))
                }
                last = date
            }
            if m.role == "tool" { steps.append(m) } else {
                flush()
                out.append(.message(m))
            }
        }
        flush()
        // Nothing waits for an agent that rests: the list of one that was ended may still name some.
        let queued = activity == "working" || activity == "needsInput" ? log.queued : []
        return out + (queued + sent.filter { !$0.isAmong(queued) }.map(\.text)).enumerated().map { .waiting($1, $0) }
    }
}

struct ChatRowView: View {
    let row: ChatRow
    /// The question up now (its card answers it).
    let asksNow: Bool
    let isWorking: Bool
    /// Where its images come from; nil: this iPhone may not load them.
    let images: (remote: Remote, session: UUID, file: String)?
    let toggle: ([ChatMessage]) -> Void
    let open: (ChatImage.Source) -> Void

    var body: some View {
        switch row {
        case .time(let date, _):
            Text(date, format: Calendar.current.isDateInToday(date) ? .dateTime.hour().minute() : .dateTime.weekday().day().month().hour().minute())
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.top, 6)
        case .waiting(let text, _):
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 4) {
                    UserBubble(text: text).opacity(0.55)
                    Label(isWorking ? "Waiting" : "Sending…", systemImage: "clock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("waiting")
        case .steps(let all, let isOpen):
            VStack(alignment: .leading, spacing: 10) {
                Button { toggle(all) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: 18)
                        Text("\(all.count) steps").font(.footnote.weight(.semibold)).fixedSize()
                        if !isOpen, let last = all.last { Text(last.title ?? last.text).font(.footnote).lineLimit(1) }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint(isOpen ? "Hides the steps" : "Shows each step")
                if isOpen { ForEach(all) { StepRow(message: $0, isWhole: true) } }
            }
        case .message(let m):
            message(m)
        }
    }

    @ViewBuilder private func message(_ m: ChatMessage) -> some View {
        switch m.role {
        case "question":
            QuestionRow(asked: m.asked ?? [], waiting: asksNow)
        case "user":
            HStack {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 6) {
                    pictures(m)
                    if !m.text.isEmpty { UserBubble(text: m.text) }
                }
            }
        case "command":
            HStack {
                Spacer(minLength: 48)
                Text(m.text)
                    .font(.footnote.monospaced())
                    .lineLimit(4)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
            }
        case "note":
            HStack(spacing: 10) {
                VStack { Divider() }
                Text(m.text).font(.caption).foregroundStyle(.secondary).fixedSize()
                VStack { Divider() }
            }
        case "tool":
            StepRow(message: m)
        case "image" where !m.images.isEmpty && images != nil:
            pictures(m)
        case "image":
            Label(m.text, systemImage: "photo").font(.footnote).foregroundStyle(.secondary)
        default:
            AgentText(text: m.text)
        }
    }

    @ViewBuilder private func pictures(_ m: ChatMessage) -> some View {
        if let images, let at = m.at {
            ForEach(m.images.indices, id: \.self) { n in
                ChatImage(source: .init(remote: images.remote, session: images.session, file: images.file, at: at, n: n), size: m.images[n], open: open)
            }
        }
    }
}

/// A tool call: what it was for, or the command itself.
private struct StepRow: View {
    let message: ChatMessage
    /// With the command below what it was for.
    var isWhole = false

    private var symbol: String {
        switch message.text.prefix(while: { $0 != " " && $0 != ":" }).lowercased() {
        case "bash", "run", "background_bash": "terminal"
        case "read", "notebookread": "doc.text"
        case "edit", "write", "multiedit", "notebookedit": "pencil"
        case "grep", "glob", "find", "ls", "toolsearch": "magnifyingglass"
        case "websearch", "webfetch": "globe"
        case "agent", "task": "person.2"
        default: "wrench.adjustable"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).font(.caption).foregroundStyle(.tertiary).frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let title = message.title { Text(title).font(.footnote).lineLimit(2) }
                if isWhole || message.title == nil { Text(message.text).font(.caption.monospaced()).lineLimit(isWhole ? 6 : 2).textSelection(.enabled) }
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// What the user said.
struct UserBubble: View {
    let text: String
    /// Off where a long press opens a menu.
    var selects = true

    var body: some View {
        let (files, said) = AttachedFile.split(text)
        VStack(alignment: .trailing, spacing: 6) {
            ForEach(files, id: \.path) { file in
                Label(file.name, systemImage: file.kind.symbol)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
            }
            if !said.isEmpty {
                Group { if selects { Text(said).textSelection(.enabled) } else { Text(said) } }
                    .font(.body)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.accent.opacity(0.16), in: .rect(cornerRadius: 18))
            }
        }
    }
}

/// What an agent said: prose with inline Markdown, headings, lists, code and tables.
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
                case .heading(let level, let text):
                    Text(Self.markdown(text)).font(level == 1 ? .title3.bold() : level == 2 ? .headline : .subheadline.bold())
                        .textSelection(.enabled)
                        .padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                case .list(let items): ListText(items: items)
                case .quote(let text):
                    Text(Self.markdown(text)).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                        .padding(.leading, 12)
                        .overlay(alignment: .leading) { Capsule().fill(.quaternary).frame(width: 3) }
                case .rule: Divider()
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private final class Parsed { let text: AttributedString; init(_ t: AttributedString) { text = t } }
    /// Rows are drawn again with every look at the conversation: parsing took longer than drawing.
    private static let parsed: NSCache<NSString, Parsed> = {
        let c = NSCache<NSString, Parsed>()
        c.countLimit = 400
        return c
    }()

    /// A message as one line without its Markdown. Cut short by the server, it may have marks that never close.
    static func line(_ message: String) -> String {
        var rest = message[...], parts: [String] = []
        // Its files come first, by name.
        while rest.first == "[", let end = rest.firstIndex(of: "]"), !rest[end...].hasPrefix("](") {
            parts.append(String(rest[...end]))
            rest = rest[rest.index(after: end)...].drop(while: \.isWhitespace)
        }
        func plain(_ s: String) -> String {
            let read = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            return (read.map { String($0.characters) } ?? s).replacing("**", with: "")
        }
        for block in MarkdownBlock.split(String(rest)) {
            switch block {
            case .prose(let t), .heading(_, let t), .quote(let t): parts.append(plain(t))
            case .code(let t): parts.append(t)
            case .list(let items): parts += items.map { plain($0.text) }
            case .table(let t): parts.append(t.header.map(plain).joined(separator: " · "))
            case .rule: break
            }
        }
        return parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func markdown(_ text: String) -> AttributedString {
        if let known = parsed.object(forKey: text as NSString) { return known.text }
        let read = (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
        var made = AttributedString()
        for run in read.runs {
            var part = AttributedString(read[run.range])
            if let link = run.link {
                if !WebLink.isWeb(link) { part.link = nil } else if let host = WebLink.realHost(String(part.characters), link) { part.characters.append(contentsOf: " (\(host))") }
            }
            made += part
        }
        parsed.setObject(Parsed(made), forKey: text as NSString)
        return made
    }
}

private struct ListText: View {
    let items: [MarkdownItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Group {
                        switch item.mark {
                        case .bullet: Text("•").accessibilityHidden(true)
                        case .number(let n): Text(n).monospacedDigit()
                        case .box(let done): Image(systemName: done ? "checkmark.square" : "square").accessibilityLabel(done ? "Done" : "Not done")
                        }
                    }
                    .foregroundStyle(.secondary)
                    Text(AgentText.markdown(item.text)).textSelection(.enabled)
                }
                .font(.body)
                .padding(.leading, CGFloat(min(item.depth, 4)) * 18)
            }
        }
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
