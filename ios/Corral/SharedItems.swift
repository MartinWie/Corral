import CorralWire
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

/// What another app shares, as a message can have it: files copied to `box`, links and text.
@Observable
final class SharedItems {
    private(set) var files: [OutgoingFile] = []
    private(set) var links: [String] = []
    private(set) var texts: [String] = []
    private(set) var isLoading = true
    private(set) var problem: String?
    let box: Outbox
    static let most = 10
    /// The Mac takes no longer message.
    static let maxText = 90_000
    /// For one item: a video may come from iCloud first.
    static let patience: Duration = .seconds(90)

    init(box: Outbox) { self.box = box }

    var isEmpty: Bool { files.isEmpty && links.isEmpty && texts.isEmpty }

    func load(_ providers: [NSItemProvider]) async {
        if providers.count > Self.most { problem = "Up to \(Self.most) files go with a message." }
        for p in providers.prefix(Self.most) {
            guard !Task.isCancelled else { return }
            do {
                switch Self.kind(p.registeredTypeIdentifiers.compactMap { UTType($0) }) {
                case .link: links.append(try await Self.object(p, URL.self).absoluteString)
                case .text:
                    let text = try await Self.object(p, String.self)
                    if text.count > Self.maxText { problem = "The text is too long: only its start goes along." }
                    texts.append(String(text.prefix(Self.maxText)))
                case .file(let type): files.append(try await Self.file(p, type, box))
                case nil: problem = "Corral can’t take one of these."
                }
            } catch { problem = error.localizedDescription }
        }
        isLoading = false
    }

    func remove(_ file: OutgoingFile) {
        files.removeAll { $0.id == file.id }
        box.drop([file])
    }

    enum Kind: Equatable { case link, text, file(UTType) }

    /// A picture an agent can read before the original, a file before its own address or text.
    static func kind(_ types: [UTType]) -> Kind? {
        for wanted in [UTType.jpeg, .png, .gif, .webP, .image, .audiovisualContent] {
            if let t = types.first(where: { $0.conforms(to: wanted) }) { return .file(t) }
        }
        let isFile = types.contains { $0.conforms(to: .fileURL) }
        if !isFile {
            if types.contains(where: { $0.conforms(to: .url) }) { return .link }
            if types.contains(where: { $0.conforms(to: .plainText) }) { return .text }
        }
        return (types.first { $0.conforms(to: .data) && !$0.conforms(to: .url) } ?? types.first { $0.conforms(to: .fileURL) }).map(Kind.file)
    }

    /// `start` may answer late, or never.
    private static func answer<T: Sendable>(_ start: (@escaping @Sendable (Result<T, any Error>) -> Void) -> Progress?) async throws -> T {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, any Error>) in
            let end = Once(c)
            let progress = start { _ = end($0) }
            Task {
                try? await Task.sleep(for: patience)
                if end(.failure(Outbox.Problem(errorDescription: "One of these didn’t load in time."))) { progress?.cancel() }
            }
        }
    }

    private static func object<T: _ObjectiveCBridgeable & Sendable>(_ p: NSItemProvider, _: T.Type) async throws -> T where T._ObjectiveCType: NSItemProviderReading {
        try await answer { done in
            p.loadObject(ofClass: T.self) { value, error in done(value.map { .success($0) } ?? .failure(error ?? CocoaError(.fileReadUnknown))) }
        }
    }

    private static func file(_ p: NSItemProvider, _ type: UTType, _ box: Outbox) async throws -> OutgoingFile {
        if type.conforms(to: .fileURL) {
            let url = try await object(p, URL.self)
            return try await Task.detached {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try take(url, type, box)
            }.value
        }
        return try await answer { done in
            // The file is there only during this call.
            p.loadFileRepresentation(for: type) { url, _, error in
                done(Result {
                    guard let url else { throw error ?? CocoaError(.fileReadUnknown) }
                    return try take(url, type, box)
                })
            }
        }
    }

    /// Agents read JPEG, not HEIC. Made from a smaller picture: the share sheet has little memory.
    nonisolated static func take(_ url: URL, _ type: UTType, _ box: Outbox) throws -> OutgoingFile {
        // Cancelled meanwhile: nothing would clean up after it.
        guard FileManager.default.fileExists(atPath: box.root.path) else { throw CancellationError() }
        // Before it is copied, a folder with all it has.
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw Outbox.Problem(errorDescription: "“\(url.lastPathComponent)” is a folder.") }
        let isHEIC = type.conforms(to: .heic) || type.conforms(to: .heif) || ["heic", "heif"].contains(url.pathExtension.lowercased())
        guard isHEIC || url.pathExtension.isEmpty else { return try box.add(url) }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let name = url.deletingPathExtension().lastPathComponent
        guard isHEIC else {
            let named = folder.appending(path: name).appendingPathExtension(for: type)
            try FileManager.default.copyItem(at: url, to: named)
            return try box.add(named)
        }
        let to = folder.appending(path: name + ".jpg")
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 3072]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let out = CGImageDestinationCreateWithURL(to as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return try box.add(url) }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { return try box.add(url) }
        return try box.add(to)
    }
}

/// Resumes a continuation with the first of several answers; true for that one.
nonisolated private final class Once<T: Sendable>: Sendable {
    private let waiting: Mutex<CheckedContinuation<T, any Error>?>
    init(_ c: CheckedContinuation<T, any Error>) { waiting = Mutex(c) }

    func callAsFunction(_ result: Result<T, any Error>) -> Bool {
        guard let c = waiting.withLock({ w in defer { w = nil }; return w }) else { return false }
        c.resume(with: result)
        return true
    }
}
