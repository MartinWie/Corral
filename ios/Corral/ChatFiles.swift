import CorralWire
import QuickLook
import QuickLookThumbnailing
import SwiftUI

/// A file of a bot's chat, kept on the Mac or the bot's server.
nonisolated struct ChatFile: Identifiable, Hashable, Sendable, Codable {
    let id: String
    let name: String
    /// nil: not on the Mac (yet).
    let size: Int64?
    let isComing: Bool
    /// Still on this iPhone, with a message that waits.
    var local: URL?
    var kind: AttachedFile.Kind { AttachedFile.kind(name) }
    /// Shown by this app's own viewer; the rest (a GIF moves) by Quick Look.
    var isStill: Bool { kind == .image && !name.lowercased().hasSuffix(".gif") }

    init?(_ m: [String: Any]) {
        guard let id = m["file"] as? String, let name = m["name"] as? String, name == AttachedFile.clean(name),
              id.utf8.count == 12, id.allSatisfy(\.isHexDigit) else { return nil }
        self.id = id
        self.name = name
        size = (m["size"] as? NSNumber)?.int64Value
        isComing = m["coming"] as? Bool == true
    }

    init(_ f: OutgoingFile, at url: URL) { (id, name, size, isComing, local) = (f.id, f.name, f.size, false, url) }
}

/// Files of the chats, asked for through the Mac: previews made there, and whole ones into a temporary folder
/// (emptied when the app starts).
@Observable
final class ChatFiles {
    private(set) var progress: [String: Double] = [:]
    private(set) var problems: [String: String] = [:]
    @ObservationIgnored private var fetches: [String: Task<URL?, Never>] = [:]
    /// In bytes: about two screens of them. Those on screen stay anyway, older ones are asked for again.
    static let keptPreviews = 24 << 20
    @ObservationIgnored private let previews: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = keptPreviews
        return c
    }()

    func preview(_ file: ChatFile, room: UUID, from mac: Remote?) async -> UIImage? {
        if let hit = previews.object(forKey: file.id as NSString) { return hit }
        if let local = file.local {
            let ask = QLThumbnailGenerator.Request(fileAt: local, size: CGSize(width: 360, height: 360), scale: 2, representationTypes: .thumbnail)
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: ask).uiImage else { return nil }
            keep(image, file.id)
            return image
        }
        guard file.size != nil, let r = try? await mac?.app(["cmd": "bot-file", "room": room.uuidString, "file": file.id, "pixels": 720], timeout: .seconds(30)),
              let png = r["png"] as? String, let image = await MediaStore.decode(png) else { return nil }
        keep(image, file.id)
        return image
    }

    func keep(_ image: UIImage, _ id: String) { previews.setObject(image, forKey: id as NSString, cost: image.bytes) }

    /// The whole file; nil: it failed (`problems`) or was called off.
    func open(_ file: ChatFile, room: UUID, from mac: Remote?) async -> URL? {
        if let local = file.local { return local }
        if let running = fetches[file.id] { return await running.value }
        problems[file.id] = nil
        let task = Task { () -> URL? in
            do { return try await fetch(file, room, mac) } catch {
                if !(error is CancellationError) { problems[file.id] = (error as? LocalizedError)?.errorDescription ?? SSHLink.describe(error) }
                return nil
            }
        }
        fetches[file.id] = task
        defer {
            fetches[file.id] = nil
            progress[file.id] = nil
        }
        return await task.value
    }

    func stop(_ file: ChatFile) { fetches[file.id]?.cancel() }

    private func fetch(_ file: ChatFile, _ room: UUID, _ mac: Remote?) async throws -> URL {
        let folder = Self.chats.appending(path: file.id, directoryHint: .isDirectory), target = folder.appending(path: file.name)
        if FileManager.default.fileExists(atPath: target.path) {
            // Opened last, for `trim`.
            try? FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: target.path)
            return target
        }
        guard let mac else { throw WireClient.Closed() }
        let part = folder.appending(path: ".part")
        var isDone = false
        defer { if !isDone { try? FileManager.default.removeItem(at: folder) } }
        try await MediaStore.prepare(part)
        let parts = ReadAhead { try await mac.app(["cmd": "bot-file", "room": room.uuidString, "file": file.id, "offset": $0], timeout: .seconds(60)) }
        defer { parts.stop() }
        var offset: Int64 = 0, size = max(1, file.size ?? 1)
        progress[file.id] = 0
        while offset < size {
            try Task.checkCancellation()
            let r = try await parts.part(at: offset, of: size)
            guard let data = r["data"] as? String, let all = (r["size"] as? NSNumber)?.int64Value, all > 0, all <= AttachedFile.maxSize else { throw WireClient.ServerError(message: "That file can’t be read.") }
            let n = try await MediaStore.append(data, to: part, at: offset)
            guard n > 0 else { throw WireClient.ServerError(message: "That file can’t be read.") }
            offset += Int64(n)
            size = all
            progress[file.id] = Double(offset) / Double(size)
        }
        try await MediaStore.finish(part, as: target)
        isDone = true
        await Self.trim(folder)
        return target
    }

    nonisolated private static let chats = MediaStore.folder.appending(path: "chats", directoryHint: .isDirectory)
    nonisolated static let kept: Int64 = 500 << 20
    /// Another app may still be taking one that was shared with it.
    nonisolated static let spare: TimeInterval = 600

    /// The app may live for days: what was opened more than `spare` ago goes, and the oldest past `most`. Never the one just
    /// fetched into `new`, or else the one opened last: it may be on screen.
    @concurrent static func trim(_ new: URL? = nil, to most: Int64 = kept, now: Date = .now) async {
        let fm = FileManager.default, keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let folders = (try? fm.contentsOfDirectory(at: new?.deletingLastPathComponent() ?? chats, includingPropertiesForKeys: nil)) ?? []
        var all = folders.map { folder -> (url: URL, date: Date, size: Int64) in
            let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []).compactMap { try? $0.resourceValues(forKeys: keys) }
            return (folder, files.compactMap(\.contentModificationDate).max() ?? .now, files.reduce(0) { $0 + Int64($1.fileSize ?? 0) })
        }.sorted { $0.date < $1.date }
        var size = all.reduce(0) { $0 + $1.size }
        let last = (new ?? all.last?.url)?.lastPathComponent
        while let oldest = all.first, size > most || now.timeIntervalSince(oldest.date) > spare {
            all.removeFirst()
            guard oldest.url.lastPathComponent != last else { continue }
            try? fm.removeItem(at: oldest.url)
            size -= oldest.size
        }
    }
}

/// The files of one message: images and videos as pictures, others by name. A tap opens them.
struct ChatFilesView: View {
    let files: [ChatFile]
    let link: BotLink
    /// In Quick Look.
    @State private var shown: URL?
    @State private var picture: Picture?
    @Namespace private var zoom

    private struct Picture: Identifiable {
        let id: String
        let url: URL
    }

    var body: some View {
        let pictures = files.filter { $0.kind != .document }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(files.filter { $0.kind == .document }) { tile($0) }
            if pictures.count == 1 {
                tile(pictures[0], large: true)
            } else if !pictures.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible())], spacing: 6) {
                    ForEach(pictures) { tile($0) }
                }
            }
        }
        .quickLookPreview($shown)
        .fullScreenCover(item: $picture) { ChatImageViewer(file: $0.url).navigationTransition(.zoom(sourceID: $0.id, in: zoom)) }
    }

    private func tile(_ file: ChatFile, large: Bool = false) -> some View {
        ChatFileTile(file: file, link: link, large: large) { url in
            if file.isStill { picture = Picture(id: file.id, url: url) } else { shown = url }
        }
        .matchedTransitionSource(id: file.id, in: zoom)
    }
}

private struct ChatFileTile: View {
    @Environment(AppModel.self) private var model
    let file: ChatFile
    let link: BotLink
    let large: Bool
    let open: (URL) -> Void
    @State private var image: UIImage?

    private struct Need: Equatable { let here: Bool; let ready: Bool }

    private var store: ChatFiles { model.bots.files }
    private var about: String {
        if let p = store.problems[file.id] { return p }
        if file.isComing { return "On its way…" }
        return file.size?.formatted(.byteCount(style: .file)) ?? (model.bots.door(link, model)?.machine.info.isMac == false ? "On your Mac, which is away" : "Not on your Mac anymore")
    }

    var body: some View {
        Button {
            if store.progress[file.id] != nil { return store.stop(file) }
            Task { if let url = await store.open(file, room: link.room, from: model.bots.door(link, model)) { open(url) } }
        } label: {
            if file.kind == .document { document } else { picture }
        }
        .buttonStyle(.plain)
        .disabled(file.size == nil)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(file.name), \(about)")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("chatFile-" + file.name)
        .task(id: Need(here: file.size != nil, ready: model.bots.door(link, model) != nil)) {
            guard file.kind != .document, image == nil else { return }
            image = await store.preview(file, room: link.room, from: model.bots.door(link, model))
        }
    }

    private var document: some View {
        HStack(spacing: 10) {
            Image(systemName: file.kind.symbol).font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.subheadline.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(about).font(.caption).foregroundStyle(store.problems[file.id] == nil ? Color.secondary : Theme.failed)
            }
            if let p = store.progress[file.id] { ProgressView(value: p).progressViewStyle(.circular).controlSize(.small) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 14))
        .contentShape(.rect)
    }

    /// The same size with and without its picture: what is read must not move when that comes.
    private var picture: some View {
        Color.clear
            .frame(height: large ? 220 : 120)
            .frame(maxWidth: .infinity)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: large ? .fit : .fill).transition(.opacity)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: file.kind.symbol).font(.title2)
                        Text(file.name).font(.caption).lineLimit(1).truncationMode(.middle)
                        if image == nil, file.size == nil || store.problems[file.id] != nil { Text(about).font(.caption2) }
                    }
                    .foregroundStyle(.secondary)
                    .padding(8)
                }
            }
            .overlay {
                if let p = store.progress[file.id] {
                    ProgressView(value: p).progressViewStyle(.circular).padding(10).background(.regularMaterial, in: .circle)
                } else if file.kind == .video, image != nil {
                    Image(systemName: "play.fill").font(.title3).padding(12).background(.regularMaterial, in: .circle)
                }
            }
            .background(.quaternary.opacity(0.35))
            .clipShape(.rect(cornerRadius: 14))
            .contentShape(.rect)
            .animation(.easeOut(duration: 0.2), value: image != nil)
    }
}
