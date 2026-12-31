import CorralWire
import SwiftUI
import UIKit

/// Share › Corral: what another app shares, sent to a bot or channel.
final class ShareViewController: UIViewController {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString)")
    private var loading: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        // iOS may use the process again: a check before counts for that sheet only.
        PhoneIdentity.lock()
        Self.sweep()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let items = SharedItems(box: Outbox(root: folder))
        let shared = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        loading = Task { await items.load(shared) }
        let host = UIHostingController(rootView: ShareView(items: items, board: (try? ShareBoard.read()) ?? ShareBoard()) { [weak self] in self?.leave($0) })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    /// What a sheet that was swiped away or ended by iOS left.
    private static func sweep() {
        let old = Date(timeIntervalSinceNow: -3600), tmp = FileManager.default.temporaryDirectory
        for url in (try? FileManager.default.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.creationDateKey])) ?? []
        where url.lastPathComponent.hasPrefix("share-") && (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate).map({ $0 < old }) == true {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func leave(_ sent: Bool) {
        loading?.cancel()
        PhoneIdentity.lock()
        try? FileManager.default.removeItem(at: folder)
        if sent { extensionContext?.completeRequest(returningItems: nil) } else { extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
    }
}

private struct ShareView: View {
    let items: SharedItems
    let board: ShareBoard
    let leave: (_ sent: Bool) -> Void
    @State private var sender = ShareSender(unlock: { key = try await PhoneIdentity.unlock(reason: "Send to a bot") }, open: Self.open)
    @State private var text = ""
    @State private var chosen: String?
    @State private var work: Task<Void, Never>?
    @AppStorage("lastChat") private var last = ""

    /// Unlocked once per message, for all its connections.
    private static var key: NIOSSHPrivateKeyBox?

    private static func open(_ machine: Machine) async throws -> ShareSender.Link {
        guard let key else { throw PhoneIdentity.IdentityError.unpaired }
        let client = WireClient()
        let hello = try await client.connect(to: machine.info, own: machine.own, key: key) { _, _ in !Task.isCancelled }
        return ShareSender.Link(features: Set(hello["features"] as? [String] ?? []),
                                request: { try await client.request($0, $1, timeout: $2, closesLink: false) }, close: { client.close() })
    }

    private var chat: ShareBoard.Chat? { board.chats.first { $0.id == chosen } }
    private var isSending: Bool { if case .sending = sender.phase { true } else { false } }
    private var message: String { ([text.trimmingCharacters(in: .whitespacesAndNewlines)] + items.links).filter { !$0.isEmpty }.joined(separator: "\n") }
    private var isReady: Bool { chat != nil && !items.isLoading && (!message.isEmpty || !items.files.isEmpty) }

    var body: some View {
        NavigationStack {
            Group {
                if board.chats.isEmpty {
                    ContentUnavailableView("No Bots Yet", systemImage: "bubble.left.and.bubble.right",
                                           description: Text("Open Corral once while it’s connected to your Mac."))
                } else { form }
            }
            .navigationTitle("Send to a Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") {
                    work?.cancel()
                    Self.key = nil
                    leave(false)
                }.disabled(sender.isPosting) }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending { ProgressView() } else {
                        Button(isFailed ? "Try Again" : "Send", action: send).disabled(!isReady || sender.phase == .sent).accessibilityIdentifier("shareSend")
                    }
                }
            }
        }
        .tint(Theme.accent)
        .interactiveDismissDisabled(isSending)
        .sensoryFeedback(.success, trigger: sender.phase == .sent) { _, now in now }
        .sensoryFeedback(.error, trigger: isFailed) { _, now in now }
        // One that is gone: not to another by itself.
        .onAppear { chosen = last.isEmpty ? board.chats.first?.id : board.chats.first { $0.id == last }?.id }
        // Typed meanwhile, it stays.
        .onChange(of: items.isLoading, initial: true) { _, loading in
            if !loading { text = ([text] + items.texts).filter { !$0.isEmpty }.joined(separator: "\n") }
        }
    }

    private var isFailed: Bool { if case .failed = sender.phase { true } else { false } }

    private var form: some View {
        Form {
            Section {
                TextField("Message", text: $text, axis: .vertical).lineLimit(1...6).accessibilityIdentifier("shareText")
                ForEach(items.links, id: \.self) { Label($0, systemImage: "link").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary) }
                ForEach(items.files) { f in
                    Label {
                        HStack {
                            Text(f.name).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(f.size, format: .byteCount(style: .file)).foregroundStyle(.secondary)
                        }
                    } icon: { Image(systemName: AttachedFile.kind(f.name).symbol) }
                        .swipeActions { Button("Remove", role: .destructive) { items.remove(f) } }
                }
                if items.isLoading { ProgressView() }
            } footer: { status }
            .disabled(isSending)
            Section("To") {
                ForEach(board.chats) { c in
                    Button { chosen = c.id } label: {
                        HStack(spacing: 12) {
                            Face(chat: c)
                            Text(c.name).foregroundStyle(Color.primary)
                            Spacer()
                            if c.id == chosen { Image(systemName: "checkmark").fontWeight(.semibold) }
                        }
                    }
                    .accessibilityAddTraits(c.id == chosen ? .isSelected : [])
                }
            }
            .disabled(isSending)
        }
    }

    @ViewBuilder private var status: some View {
        switch sender.phase {
        case .writing: if let p = items.problem { Text(p).foregroundStyle(Theme.failed) }
        case .sending(nil): Text("Connecting…")
        case .sending(let part?): ProgressView(value: min(1, part)) { Text("Sending") }.font(.footnote)
        case .sent: Label("Sent", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.done)
        case .failed(let why): Text(why).foregroundStyle(Theme.failed)
        }
    }

    private func send() {
        guard let chat else { return }
        last = chat.id
        work = Task {
            defer { Self.key = nil }
            await sender.send(message, items.files, from: items.box, to: chat, on: board)
            guard sender.phase == .sent else { return }
            // Long enough to be seen.
            try? await Task.sleep(for: .milliseconds(700))
            leave(true)
        }
    }

    private struct Face: View {
        let chat: ShareBoard.Chat

        var body: some View {
            Group {
                if let image = PushFaces.png(chat.pairing, chat.room).flatMap(UIImage.init(data:)) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: chat.channel ? "number" : "person.fill").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity).background(.quaternary)
                }
            }
            .frame(width: 32, height: 32)
            .clipShape(.circle)
            .accessibilityHidden(true)
        }
    }
}
