import CorralWire
import SwiftUI

/// One message of an agent session, as the server reads it from the transcript.
nonisolated struct ChatMessage: Identifiable, Equatable, Codable {
    /// Where its line starts (and which of the line's messages), else its content: stays put while the window slides.
    let id: String
    let role: String
    let text: String
    let date: Date?
    /// Where its line starts in the transcript (none for OpenCode).
    let at: Int64?
    /// A question's parts and answers.
    let asked: [Asked]?
    /// A tool call in short; `text` is all of it.
    var title: String? = nil
    /// Its line's images: their sizes, zero where unknown.
    var images: [CGSize] = []

    struct Asked: Equatable, Codable {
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
    /// The agent's file isn't where the server looks for it.
    var isMissing = false
    /// Typed, but not read by the agent yet.
    var queued: [String] = []
}

/// What a conversation screen shows, put together from the server's pages.
nonisolated struct ConversationLog: Equatable, Shortened {
    private(set) var messages: [ChatMessage]?
    private(set) var size: Int64?
    private(set) var file: String?
    /// Where the first message shown starts: earlier pages end there (0 or nil: none).
    private(set) var earliest: Int64?
    /// Typed, but not read by the agent yet.
    private(set) var queued: [String] = []
    /// The server's last messages came since this was opened.
    private var isChecked = false

    /// What a look for news says the phone has. The first one after opening gets the last messages in any case (a byte less,
    /// or an unchanged file brings none): one that got lost is back then.
    var known: (since: Int64?, file: String?) {
        guard let file, let size else { return (nil, nil) }
        return isChecked ? (size, file) : (size - 1, nil)
    }

    /// What one screen keeps at most (earlier pages stop loading there).
    static let maxMessages = 5000

    var hasEarlier: Bool { (earliest ?? 0) > 0 && (messages?.count ?? 0) < Self.maxMessages }

    /// The latest page. What came before it stays, unless a gap opened since the last look or it's another
    /// conversation: then it starts over.
    mutating func take(_ r: ConversationPage) {
        // What was read before stays readable.
        if r.isMissing, messages?.isEmpty == false { return }
        guard let latest = r.messages else { return }
        let start = r.start ?? 0
        queued = r.queued
        isChecked = true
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
        var out = self
        out.isChecked = false
        guard let messages, messages.count > count, let first = messages[messages.count - count].at else { return out }
        out.messages = messages.filter { ($0.at ?? .max) >= first }
        out.earliest = first
        return out
    }

    var count: Int { messages?.count ?? 0 }

    /// Also of an agent that tells no places (OpenCode).
    func newest(_ n: Int) -> ConversationLog {
        guard let messages, messages.count > n, messages[messages.count - n].at == nil else { return tail(n) }
        var out = tail(n)
        out.messages = messages.suffix(n)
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
    /// `since`: the size of `file` at the last look; what it held then may be left out.
    func conversation(_ session: UUID, since: Int64? = nil, file: String? = nil, before: Int64? = nil) async throws -> ConversationPage {
        var fields: [String: Any] = ["session": session.uuidString]
        if let since { fields["since"] = since }
        fields["file"] = file
        if let before { fields["before"] = before }
        let r = try await request("conversation", fields)
        var page = ConversationPage(size: (r["size"] as? NSNumber)?.int64Value, start: (r["start"] as? NSNumber)?.int64Value,
                                    file: r["file"] as? String, note: r["note"] as? String)
        if r["unchanged"] as? Bool == true { return page }
        page.isMissing = r["missing"] as? Bool == true
        page.queued = (r["queued"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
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
                               at: at, asked: asked, title: m["title"] as? String,
                               images: (m["images"] as? [[Int]] ?? []).map { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : .zero })
        }
        return page
    }

    /// An image of a conversation, base64; without `pixels` as it is.
    func conversationImage(_ session: UUID, file: String, at: Int64, n: Int, pixels: Int? = nil) async throws -> String {
        var fields: [String: Any] = ["session": session.uuidString, "file": file, "at": at, "n": n]
        fields["pixels"] = pixels
        guard let data = try await request("conversation-image", fields, timeout: .seconds(60))["data"] as? String else { throw Self.unreadable }
        return data
    }
}

/// An agent session as a conversation: what was asked, answered and run, in readable text. Reloaded when
/// its status changes (and a few times after: agents write their last message once they report being done),
/// and every 2 s while it works and this is on screen. Scrolling to the top loads the messages before.
struct ConversationView: View {
    let remote: Remote
    let session: UUID
    /// Of its status only what shows here, and not read here: `Remote.sessions` changes with every step of every session.
    let activity: String?
    let asksNow: Bool
    @State private var log: ConversationLog
    @State private var note: String?
    @State private var isMissing = false
    @State private var failure: String?
    /// Steps whose run shows one by one, and how often the user opened or closed one.
    @State private var expanded: Set<String> = []
    @State private var toggles = 0
    @State private var shown: ChatImage.Source?
    /// An opened image grows out of its place in the chat; a swipe down puts it back.
    @Namespace private var zoom
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    /// As of when it is on disk.
    @State private var kept: Date?

    /// Opens with what was read last time, then catches up.
    init(remote: Remote, session: UUID, activity: String?, asksNow: Bool) {
        self.remote = remote
        self.session = session
        self.activity = activity
        self.asksNow = asksNow
        _log = State(initialValue: remote.conversations[session] ?? ConversationLog())
    }

    /// Seconds between the looks after a status change that isn't "working".
    static let settling = [0.5, 1, 2, 4]

    private var messages: [ChatMessage]? { log.messages }
    private var sent: [SentMessage] { remote.sent[session] ?? [] }

    var body: some View {
        Group {
            if messages == nil, let failure {
                ContentUnavailableView("Can’t Load the Conversation", systemImage: "exclamationmark.bubble", description: Text(failure))
            } else if let messages, messages.isEmpty, !log.hasEarlier, sent.isEmpty {
                ContentUnavailableView(isMissing ? "Conversation Not Found" : "No Messages Yet", systemImage: isMissing ? "exclamationmark.bubble" : "text.bubble",
                                       description: Text(note ?? "The conversation shows here once the agent writes it."))
            } else if messages != nil {
                MessageScroll(messages: ChatRow.rows(log, sent: sent, activity: activity, open: expanded), stay: toggles) {
                    if log.hasEarlier, remote.failure != nil {
                        Text("Earlier messages load once it’s connected").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 6)
                    } else if log.hasEarlier {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .task(id: Earlier(end: log.earliest, file: log.file, connection: remote.connection)) { await loadEarlier() }
                    }
                } row: { row in
                    ChatRowView(row: row, asksNow: asksNow && row.id == log.messages?.last?.id, isWorking: activity == "working",
                                images: remote.canType ? log.file.map { (remote, session, $0) } : nil,
                                toggle: toggle, open: { shown = $0 })
                        .environment(\.imageZoom, zoom)
                } bottom: {
                    if activity == "working", remote.state == .ready {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Working…").font(.subheadline).foregroundStyle(.secondary)
                        }
                        .transition(.opacity)
                    }
                }
            } else if remote.failure != nil {
                ContentUnavailableView("Not on This iPhone Yet", systemImage: "wifi.slash",
                                       description: Text("Conversations you open while \(remote.name) is connected can be read here later."))
            } else {
                ProgressView()
            }
        }
        .fullScreenCover(item: $shown) { ChatImageViewer(source: $0).navigationTransition(.zoom(sourceID: $0.id, in: zoom)) }
        .onDisappear {
            if log.messages?.isEmpty == false { remote.conversations[session] = log.tail() }
            keep()
        }
        .onChange(of: phase) { _, now in if now == .background { keep() } }
        .task(id: Refresh(connection: remote.connection, activity: activity, sent: sent.last?.id)) {
            if messages == nil, let was: Kept<ConversationLog> = await remote.seen?.chat(remote.owner, session.uuidString), messages == nil {
                log = was.chat
                (kept, remote.readAt[session]) = (was.date, was.date)
            }
            var after = Self.settling[...]
            repeat {
                await load()
                // Nothing shown yet and it failed: tried again, less often.
                let failed = failure != nil && messages == nil
                guard let wait = failed ? 5 : activity == "working" ? 2 : after.popFirst() else {
                    // The agent rests and none of these showed up: they went elsewhere (a menu, an agent that keeps no word of them).
                    if activity != "needsInput", failure == nil, remote.state == .ready, !sent.isEmpty { withAnimation(.snappy) { remote.sent[session] = nil } }
                    return
                }
                guard (try? await Task.sleep(for: .seconds(wait))) != nil else { return }
            } while !Task.isCancelled
        }
    }

    private func keep() {
        guard let read = remote.readAt[session], read != kept, log.messages?.isEmpty == false else { return }
        kept = read
        remote.seen?.keep(log.tail(.max), read, remote.owner, session.uuidString)
    }

    private func toggle(_ steps: [ChatMessage]) {
        let ids = steps.map(\.id)
        if expanded.isDisjoint(with: ids) { expanded.insert(ids[0]) } else { expanded.subtract(ids) }
        toggles += 1
    }

    private struct Earlier: Equatable {
        let end: Int64?
        let file: String?
        let connection: Int
    }

    private struct Refresh: Equatable {
        let connection: Int
        let activity: String?
        let sent: UUID?
    }

    private func load() async {
        guard remote.state == .ready else { return }
        do {
            let known = log.known, r = try await remote.conversation(session, since: known.since, file: known.file)
            failure = nil
            remote.readAt[session] = .now
            (note, isMissing) = (r.note, r.isMissing)
            var next = log
            next.take(r)
            remote.conversationEnds[session] = (next.file, next.size ?? 0)
            let left = SentMessage.missing(sent, in: next)
            guard next != log || left != sent else { return }
            // New messages slide in; the first ones are there at once.
            let slides = !reduceMotion && log.messages?.isEmpty == false && next.messages?.last?.id != log.messages?.last?.id
            withAnimation(slides ? .snappy : nil) {
                log = next
                if left != sent { remote.sent[session] = left }
            }
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
        }
    }

    /// The page before; its new start runs this again while the spinner shows (also after one without messages).
    private func loadEarlier() async {
        while !Task.isCancelled, let end = log.earliest {
            do {
                if remote.state == .ready { return log.prepend(try await remote.conversation(session, before: end), before: end) }
            } catch is WireClient.ServerError {
                // Its last word: asking again gets the same.
                return
            } catch {}
            try? await Task.sleep(for: .seconds(3))
        }
    }
}
