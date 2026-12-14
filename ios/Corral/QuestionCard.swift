import SwiftUI

/// Claude's question (AskUserQuestion) as a card: one question at a time, its choices as rows. A single
/// choice moves on by itself; several take Next. The last sends every answer at once.
struct QuestionCard: View {
    let remote: Remote
    let status: SessionStatus
    @State private var step = 0
    @State private var picks: [[Int]] = []
    @State private var busy = false
    @State private var error: String?
    @State private var sent = 0
    @State private var failed = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var questions: [AskedQuestion] { status.questions ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if questions.indices.contains(step) {
                let q = questions[step]
                header(q)
                Text(q.question)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(Array(q.options.enumerated()), id: \.offset) { i, option in
                            OptionRow(option: option, multiple: q.multiSelect, chosen: chosen(i)) { pick(i, in: q) }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 320)
                .fixedSize(horizontal: false, vertical: true)
                if let error {
                    Text(error).font(.footnote).foregroundStyle(Theme.failed)
                }
                if q.multiSelect {
                    Button { advance() } label: {
                        Text(step == questions.count - 1 ? "Send" : "Next").fontWeight(.semibold).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Theme.accentFill)
                    .controlSize(.large)
                    .disabled(busy || current.isEmpty)
                }
            }
        }
        .disabled(busy || remote.state != .ready)
        .padding(16)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .animation(reduceMotion ? nil : .snappy, value: step)
        .sensoryFeedback(.success, trigger: sent)
        .sensoryFeedback(.error, trigger: failed)
        .onAppear(perform: reset)
        .onChange(of: status.questionId) { reset() }
    }

    private func header(_ q: AskedQuestion) -> some View {
        HStack(spacing: 8) {
            if step > 0 {
                Button { step -= 1 } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Previous Question")
            }
            Label(q.header.isEmpty ? "Question" : q.header, systemImage: "questionmark.bubble.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.attention)
            Spacer()
            if questions.count > 1 {
                Text("\(step + 1) of \(questions.count)").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }

    private var current: [Int] { picks.indices.contains(step) ? picks[step] : [] }

    private func chosen(_ i: Int) -> Bool { current.contains(i) }

    private func pick(_ i: Int, in q: AskedQuestion) {
        guard picks.indices.contains(step) else { return }
        error = nil
        if q.multiSelect {
            if let at = picks[step].firstIndex(of: i) { picks[step].remove(at: at) } else { picks[step].append(i) }
        } else {
            picks[step] = [i]
            advance()
        }
    }

    private func advance() {
        guard !current.isEmpty else { return }
        if step < questions.count - 1 { step += 1 } else { send() }
    }

    private func send() {
        guard !busy, picks.allSatisfy({ !$0.isEmpty }) else { return }
        busy = true
        let answer = picks.map { $0.sorted() }
        Task {
            defer { busy = false }
            do {
                try await remote.choose(status, picks: answer)
                sent += 1
            } catch {
                self.error = error.localizedDescription
                failed += 1
                AccessibilityNotification.Announcement(error.localizedDescription).post()
            }
        }
    }

    private func reset() {
        step = 0
        picks = Array(repeating: [], count: questions.count)
        error = nil
    }
}

private struct OptionRow: View {
    let option: AskedQuestion.Option
    let multiple: Bool
    let chosen: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: multiple ? (chosen ? "checkmark.square.fill" : "square") : (chosen ? "largecircle.fill.circle" : "circle"))
                    .foregroundStyle(chosen ? Theme.accent : Color.secondary)
                    .font(.body)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.label).font(.body.weight(.semibold)).foregroundStyle(Color.primary)
                    if !option.detail.isEmpty, option.detail != option.label {
                        Text(option.detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(chosen ? Theme.accent.opacity(0.14) : Color.primary.opacity(0.05), in: .rect(cornerRadius: 14))
            .contentShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
