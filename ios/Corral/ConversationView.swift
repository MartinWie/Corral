import SwiftUI

/// One message of an agent session, as the server reads it from the transcript.
struct ChatMessage: Identifiable, Equatable {
    /// Its content and how many times the same came before: stays put while the window slides.
    let id: String
    let role: String
    let text: String
    let date: Date?
}

extension Remote {
    /// The conversation's last messages; nil messages: unchanged since `since` (the transcript's size).
    func conversation(_ session: UUID, since: Int64?) async throws -> (messages: [ChatMessage]?, size: Int64?, note: String?) {
        var fields: [String: Any] = ["session": session.uuidString]
        if let since { fields["since"] = since }
        let r = try await request("conversation", fields)
        let size = (r["size"] as? NSNumber)?.int64Value
        if r["unchanged"] as? Bool == true { return (nil, size, nil) }
        var seen: [String: Int] = [:]
        let messages = (r["messages"] as? [[String: Any]] ?? []).compactMap { m -> ChatMessage? in
            guard let role = m["role"] as? String, let text = m["text"] as? String else { return nil }
            let ts = m["ts"] as? Double
            let base = "\(role)|\(ts ?? 0)|\(text.hashValue)"
            seen[base, default: 0] += 1
            return ChatMessage(id: base + "|\(seen[base]!)", role: role, text: text, date: ts.map(Date.init(timeIntervalSince1970:)))
        }
        return (messages, size, r["note"] as? String)
    }
}

/// An agent session as a conversation: what was asked, answered and run, in readable text. Reloaded when
/// its status changes, and every 2 s while it works and this is on screen.
struct ConversationView: View {
    let remote: Remote
    let session: UUID
    @State private var messages: [ChatMessage]?
    @State private var size: Int64?
    @State private var note: String?
    @State private var failure: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activity: String? { remote.sessions.first { $0.id == session }?.activity }

    var body: some View {
        Group {
            if messages == nil, let failure {
                ContentUnavailableView("Can’t Load the Conversation", systemImage: "exclamationmark.bubble", description: Text(failure))
            } else if let messages, messages.isEmpty {
                ContentUnavailableView("No Messages Yet", systemImage: "text.bubble",
                                       description: Text(note ?? "The conversation shows here once the agent writes it."))
            } else if let messages {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(messages) { MessageRow(message: $0) }
                        if activity == "working" {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Working…").font(.subheadline).foregroundStyle(.secondary)
                            }
                            .transition(.opacity)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 760)
                    .frame(maxWidth: .infinity)
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                .scrollDismissesKeyboard(.interactively)
            } else {
                ProgressView()
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: messages?.count)
        .task(id: Refresh(connection: remote.connection, activity: activity)) {
            repeat {
                await load()
                guard activity == "working", (try? await Task.sleep(for: .seconds(2))) != nil else { return }
            } while !Task.isCancelled
        }
    }

    private struct Refresh: Equatable {
        let connection: Int
        let activity: String?
    }

    private func load() async {
        guard remote.state == .ready else { return }
        let r: (messages: [ChatMessage]?, size: Int64?, note: String?)
        do {
            r = try await remote.conversation(session, since: size)
        } catch {
            if !(error is CancellationError) { failure = error.localizedDescription }
            return
        }
        failure = nil
        size = r.size
        note = r.note
        if let m = r.messages, m != messages { messages = m }
    }
}

private struct MessageRow: View {
    let message: ChatMessage

    var body: some View {
        switch message.role {
        case "user":
            HStack {
                Spacer(minLength: 48)
                Text(message.text)
                    .font(.body)
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.accent.opacity(0.16), in: .rect(cornerRadius: 18))
            }
        case "tool":
            Label {
                Text(message.text).font(.footnote.monospaced()).lineLimit(2).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "chevron.right.2").font(.caption2.weight(.bold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, 2)
        default:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(Self.blocks(message.text).enumerated()), id: \.offset) { _, block in
                    if block.code {
                        ScrollView(.horizontal) {
                            Text(block.text).font(.footnote.monospaced()).textSelection(.enabled).padding(12)
                        }
                        .scrollIndicators(.hidden)
                        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                    } else {
                        Text(Self.markdown(block.text)).font(.body).textSelection(.enabled)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Prose and ``` code blocks.
    static func blocks(_ text: String) -> [(text: String, code: Bool)] {
        var out: [(String, Bool)] = []
        var code = false
        var current: [Substring] = []
        func flush() {
            let t = current.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !t.isEmpty { out.append((t, code)) }
            current = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                code.toggle()
            } else {
                current.append(line)
            }
        }
        flush()
        return out
    }

    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}
