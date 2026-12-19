import SwiftUI

/// Allow and Deny for a session's permission prompt (list row and session screen). One answer at a
/// time; an error belongs to the prompt it was for.
struct PromptAnswer: View {
    let remote: Remote
    let session: SessionStatus
    var prominent = false
    @State private var busy = false
    /// The error and the prompt it was for.
    @State private var error: (prompt: String?, text: String)?
    @State private var allowed = 0
    @State private var denied = 0
    @State private var failed = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error, error.prompt == session.prompt {
                Text(error.text).font(.footnote).foregroundStyle(Theme.failed)
            }
            HStack(spacing: 10) {
                Button { answer(false) } label: { Text(session.reviewed == nil ? "Deny" : "No").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                    .foregroundStyle(Color.primary)
                Button { answer(true) } label: {
                    Text(session.reviewed == nil ? "Allow" : "Yes").fontWeight(.semibold).frame(maxWidth: .infinity)
                }
                .disabled(session.reviewed?.yesSelected == false)
                .buttonStyle(.glassProminent)
                .tint(Theme.accentFill)
            }
            .controlSize(prominent ? .large : .regular)
            .disabled(busy || remote.state != .ready)
        }
        .sensoryFeedback(.success, trigger: allowed)
        .sensoryFeedback(.impact(weight: .light), trigger: denied)
        .sensoryFeedback(.error, trigger: failed)
        .onChange(of: session.prompt) { busy = false; error = nil }
    }

    private func answer(_ allow: Bool) {
        guard !busy else { return }
        busy = true
        let prompt = session.prompt
        Task {
            defer { busy = false }
            do {
                try await remote.answer(session, allow: allow)
                error = nil
                if allow { allowed += 1 } else { denied += 1 }
            } catch {
                self.error = (prompt, error.localizedDescription)
                failed += 1
                AccessibilityNotification.Announcement(error.localizedDescription).post()
            }
        }
    }
}
