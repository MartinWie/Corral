import SwiftUI
import UIKit

/// An image of a conversation, small; a tap opens it.
struct ChatImage: View {
    struct Source: Identifiable {
        let remote: Remote
        let session: UUID
        let file: String
        let at: Int64
        let n: Int
        var id: String { "\(session) \(file) \(at) \(n)" }
    }

    let source: Source
    /// Zero: unknown.
    let size: CGSize
    let open: (Source) -> Void
    @State private var image: UIImage?
    @State private var failed = false

    nonisolated private static let pixels = 720
    private static let loaded: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 48 << 20
        return c
    }()

    /// Known before it is there: nothing moves when it comes.
    static func fit(_ size: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return CGSize(width: 200, height: 150) }
        let scale = min(260 / size.width, 240 / size.height, 1)
        return CGSize(width: max(44, size.width * scale), height: max(44, size.height * scale))
    }

    var body: some View {
        let fit = Self.fit(size)
        Button { open(source) } label: {
            ZStack {
                Rectangle().fill(.quaternary.opacity(0.5))
                if let image { Image(uiImage: image).resizable().scaledToFit().transition(.opacity) } else if failed {
                    Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .frame(width: fit.width, height: fit.height)
            .clipShape(.rect(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: source.remote.connection) { await load() }
        .accessibilityLabel("Image")
        .accessibilityHint("Opens it")
        .accessibilityIdentifier("chat-image")
    }

    private func load() async {
        guard image == nil else { return }
        let key = source.id as NSString
        if let known = Self.loaded.object(forKey: key) { return image = known }
        failed = false
        do {
            let data = try await source.remote.conversationImage(source.session, file: source.file, at: source.at, n: source.n, pixels: Self.pixels)
            guard let made = await Self.decode(data) else { return failed = true }
            Self.loaded.setObject(made, forKey: key, cost: Int(made.size.width * made.scale * made.size.height * made.scale) * 4)
            image = made
        } catch {
            // Scrolled away: it asks again when it comes back.
            if !Task.isCancelled { failed = true }
        }
    }

    /// A server on Linux sends it as it is.
    @concurrent private static func decode(_ base64: String) async -> UIImage? {
        Data(base64Encoded: base64).flatMap { MediaStore.downsample($0, to: pixels) }
    }
}

/// One image full screen; pinch or double-tap zooms.
struct ChatImageViewer: View {
    let source: ChatImage.Source
    @Environment(\.dismiss) private var dismiss
    @State private var url: URL?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Group {
                if let url { ZoomableImage(url: url).accessibilityElement().accessibilityLabel("Image").accessibilityAddTraits(.isImage) } else if let error {
                    ContentUnavailableView {
                        Label("Can’t Open", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close", systemImage: "xmark", role: .close) { dismiss() }.tint(Color.primary)
                }
                if let url {
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }.tint(Color.primary)
                    }
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .task { await load() }
        .onDisappear { if let url { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
    }

    private func load() async {
        error = nil
        do {
            let data = try await source.remote.conversationImage(source.session, file: source.file, at: source.at, n: source.n)
            guard let made = await Self.write(data) else { return error = "The server sent something unreadable." }
            // Closed meanwhile.
            if Task.isCancelled { try? FileManager.default.removeItem(at: made.deletingLastPathComponent()) } else { url = made }
        } catch is CancellationError {
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? SSHLink.describe(error)
        }
    }

    /// Among the media files, which go when the app starts.
    @concurrent private static func write(_ base64: String) async -> URL? {
        guard let data = Data(base64Encoded: base64), let type = data.first else { return nil }
        let folder = MediaStore.folder.appending(path: UUID().uuidString), kinds: [UInt8: String] = [0x89: "png", 0xFF: "jpg", 0x47: "gif", 0x52: "webp"]
        let url = folder.appending(path: "Image." + (kinds[type] ?? "png"))
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try data.write(to: url, options: .completeFileProtectionUnlessOpen)
            return url
        } catch {
            return nil
        }
    }
}
