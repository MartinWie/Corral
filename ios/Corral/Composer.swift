import SwiftUI

/// What a message field and the buttons above it share.
@Observable
final class Composing {
    let dictation = Dictation()
    @ObservationIgnored let caret = MessageField.Caret()
    /// The keyboard is up.
    var typing = false
    /// Counted for the taps to be felt.
    var taps = 0
    var failed = 0

    static let dropped = "The connection dropped. Your message may not have arrived."

    /// It didn't get there: in the field again.
    func bring(back sent: Drafts.Draft, to draft: Binding<Drafts.Draft>, notice: String? = nil) {
        dictation.cancel()
        draft.wrappedValue.bring(back: sent)
        if let notice { draft.wrappedValue.notice = notice }
        failed += 1
    }
}

/// The message field of a session and of a bot's chat: files, dictation and Send, below what each has of its own.
struct Composer<Above: View>: View {
    let remote: Remote
    /// nil: a bot's chat.
    let session: UUID?
    let attaches: Bool
    @Binding var draft: Drafts.Draft
    let placeholder: String
    /// A sheet is over it: dictation ends (the viewer plays video).
    var covered = false
    let composing: Composing
    /// The draft is complete.
    let send: () -> Void
    @ViewBuilder let above: () -> Above
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private var dictation: Dictation { composing.dictation }
    /// Files for a bot go with the message, whenever that is; an agent's must be there when it is typed.
    private var isComplete: Bool { session == nil ? draft.adding == 0 && !draft.isBlank : draft.isUploaded }

    var body: some View {
        let change: Animation = reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.3, bounce: 0.25)
        VStack(spacing: 8) {
            above()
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
                if attaches { AttachButton(draft: $draft) }
                MessageField(text: $draft.text, placeholder: dictation.phase == .listening ? "Listening…" : placeholder,
                             caret: composing.caret, onSubmit: submit, onEdit: { draft.notice = nil },
                             onCaret: { dictation.edited($0, caret: $1, busy: $2) }, onFocus: { composing.typing = $0 })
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
                            .disabled(!isComplete)
                            .accessibilityLabel("Send")
                            .accessibilityIdentifier("sendMessage")
                    }
                }
                .buttonBorderShape(.circle)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .animation(change, value: draft.isBlank)
                .animation(change, value: dictation.phase)
            }
            .padding(.horizontal, 12)
        }
        .padding(.vertical, 8)
        .sensoryFeedback(.impact(weight: .light), trigger: composing.taps)
        .sensoryFeedback(.error, trigger: composing.failed)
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
        dictation.start(in: draft.text, caret: composing.caret.at) { [$draft, caret = composing.caret] text, at in
            caret.wanted = at
            $draft.wrappedValue.text = text
        }
    }

    /// Return while dictating only stops it.
    private func submit() {
        guard dictation.phase == .idle else { return dictation.stop() }
        guard isComplete else {
            if !draft.files.isEmpty || draft.adding > 0 { composing.failed += 1 }
            return
        }
        send()
    }
}
