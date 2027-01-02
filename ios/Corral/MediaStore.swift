import AVFoundation
import CorralWire
import CryptoKit
import Foundation
import ImageIO
import Observation
import UIKit

/// An image or video in a session's folder (the server's `media`). A rewritten file is a new one.
struct MediaFile: Identifiable, Hashable, Sendable {
    let path: String
    let size: Int64
    let modified: Double
    let isVideo: Bool
    var id: String { "\(path)@\(modified)" }
    var name: String { (path as NSString).lastPathComponent }
    var date: Date { Date(timeIntervalSince1970: modified) }

    init?(_ e: [String: Any]) {
        guard let path = e["path"] as? String, let size = (e["size"] as? NSNumber)?.int64Value,
              let modified = e["modified"] as? Double, (0...1e11).contains(modified),
              !["", ".", ".."].contains((path as NSString).lastPathComponent) else { return nil }
        self.path = path
        self.size = size
        self.modified = modified
        isVideo = e["kind"] as? String == "video"
    }
}

/// The server's `media` reply.
struct MediaListing {
    var files: [MediaFile]
    /// More than the server sends: only the newest are in.
    var truncated: Bool
    /// The server stopped looking early (a big folder).
    var incomplete: Bool
    /// Instead of files: why there are none to show (a session in the home folder).
    var note: String?
}

/// One session's images and videos: the list, files fetched in parts into a temporary folder (emptied
/// when the app starts and when the session screen goes; a rewritten file's older copy stays until
/// then, the viewer may show it), and small thumbnails. A fetch nobody waits for any more stops.
@Observable
final class MediaStore {
    /// Thumbnails and the viewer load these without asking; bigger ones wait for a tap.
    static let autoLoad: Int64 = 8 << 20
    nonisolated static let thumbnailPixels = 312
    /// Full screen: about twice a phone's screen, enough to zoom (4096 would be 64 MB a page).
    nonisolated static let maxPixels = 3000
    nonisolated static var folder: URL { FileManager.default.temporaryDirectory.appending(path: "corral-media", directoryHint: .isDirectory) }

    let remote: Remote
    let session: UUID
    private(set) var listing = MediaListing(files: [], truncated: false, incomplete: false)
    var files: [MediaFile] { listing.files }
    private(set) var loaded = false
    private(set) var error: String?
    private(set) var progress: [String: Double] = [:]
    /// Evicted under memory pressure; a tile asks again.
    @ObservationIgnored private let thumbnails: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        return c
    }()

    private struct Fetch {
        let task: Task<URL, Error>
        let token: UUID
        /// The viewer waits on it: its parts go ahead of thumbnails'.
        var urgent = false
        var waiters = 0
        var gone = 0
        var cancelled: Bool { gone > 0 && gone >= waiters }
    }
    @ObservationIgnored private var fetches: [String: Fetch] = [:]
    /// Parts in flight, two at most: they share the connection with the terminals.
    @ObservationIgnored private var flying = 0
    @ObservationIgnored private var queue: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var urgentQueue: [CheckedContinuation<Void, Never>] = []

    init(remote: Remote, session: UUID) {
        self.remote = remote
        self.session = session
    }

    private var directory: URL {
        Self.folder.appending(path: remote.id.replacingOccurrences(of: "/", with: "_"), directoryHint: .isDirectory)
            .appending(path: session.uuidString, directoryHint: .isDirectory)
    }

    /// Newer than what was seen in this session (kept by the connection, across visits).
    var hasNew: Bool {
        guard let newest = files.first?.modified else { return false }
        return remote.mediaSeen[session].map { newest > $0 } ?? true
    }

    func markSeen() {
        if let newest = files.first?.modified { remote.mediaSeen[session] = newest }
    }

    /// At launch: what an earlier run left.
    static func clearAll() {
        let fm = FileManager.default, tmp = fm.temporaryDirectory
        throwAway(folder)
        Task.detached {
            for old in (try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent.hasPrefix("corral-media-gone-") {
                try? fm.removeItem(at: old)
            }
        }
    }

    /// The session screen went: stop fetching and drop the files.
    func discard() {
        for f in fetches.values { f.task.cancel() }
        fetches = [:]
        Self.throwAway(directory)
    }

    /// Renamed at once (a fetch starting next writes into a fresh folder), deleted in the background.
    private static func throwAway(_ dir: URL) {
        let fm = FileManager.default
        let gone = fm.temporaryDirectory.appending(path: "corral-media-gone-" + UUID().uuidString, directoryHint: .isDirectory)
        guard (try? fm.moveItem(at: dir, to: gone)) != nil else { return }
        Task.detached { try? fm.removeItem(at: gone) }
    }

    func refresh() async {
        do {
            listing = try await remote.media(session)
            error = nil
            loaded = true
        } catch is CancellationError {
        } catch {
            self.error = SSHLink.describe(error)
            loaded = true
        }
    }

    /// The file on this phone, fetched once per version; cancelled when every caller left.
    func local(_ f: MediaFile, urgent: Bool = true) async throws -> URL {
        let target = directory.appending(path: Self.versionFolder(f), directoryHint: .isDirectory).appending(path: f.name)
        if let size = try? target.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == f.size { return target }
        let key = f.id
        if fetches[key] == nil || fetches[key]!.cancelled {
            let token = UUID()
            fetches[key] = Fetch(task: Task { try await self.fetch(f, to: target, token: token) }, token: token)
        }
        fetches[key]!.waiters += 1
        if urgent { fetches[key]!.urgent = true }
        let task = fetches[key]!.task, token = fetches[key]!.token
        defer {
            if var entry = fetches[key], entry.token == token {
                entry.waiters -= 1
                fetches[key] = entry.waiters == 0 ? nil : entry
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            Task { @MainActor [weak self] in self?.left(key, token) }
        }
    }

    private func left(_ key: String, _ token: UUID) {
        guard var entry = fetches[key], entry.token == token else { return }
        entry.gone += 1
        if entry.cancelled { entry.task.cancel() }
        fetches[key] = entry
    }

    /// For the grid: made by the server where it can, else from the image itself up to `autoLoad`
    /// (videos would need the whole file for one frame).
    func thumbnail(_ f: MediaFile) async -> UIImage? {
        if let hit = thumbnails.object(forKey: f.id as NSString) { return hit }
        guard !f.isVideo else { return nil }
        var image: UIImage?
        if remote.makesThumbnails {
            await enter(urgent: false)
            defer { leave() }
            guard !Task.isCancelled, let base64 = try? await remote.mediaThumbnail(session, path: f.path, pixels: Self.thumbnailPixels) else { return nil }
            image = await Self.decode(base64)
        } else if f.size <= Self.autoLoad, let url = try? await local(f, urgent: false) {
            image = await Self.downsample(url, to: Self.thumbnailPixels)
        }
        if let image { thumbnails.setObject(image, forKey: f.id as NSString) }
        return image
    }

    /// Into its own part file: a cancelled fetch still finishing its last part can't touch the next one's.
    private func fetch(_ f: MediaFile, to target: URL, token: UUID) async throws -> URL {
        let part = target.deletingLastPathComponent().appending(path: ".\(token.uuidString).part")
        try await Self.prepare(part)
        var done = false
        func show(_ p: Double?) { if fetches[f.id]?.token == token { progress[f.id] = p } }
        defer {
            show(nil)
            if !done { Task.detached { try? FileManager.default.removeItem(at: part) } }
        }
        let parts = ReadAhead { [weak self] offset -> (data: String, size: Int64, modified: Double) in
            guard let self else { throw CancellationError() }
            await enter(urgent: fetches[f.id].map { $0.token == token && $0.urgent } ?? false)
            // Waited behind other parts: maybe nobody wants this one any more.
            if Task.isCancelled {
                leave()
                throw CancellationError()
            }
            defer { leave() }
            return try await remote.mediaPart(session, path: f.path, offset: offset)
        }
        defer { parts.stop() }
        var offset: Int64 = 0
        show(0)
        while offset < f.size {
            try Task.checkCancellation()
            let r = try await parts.part(at: offset, of: f.size)
            // Changed while it was fetched: the list is stale.
            guard r.size == f.size, r.modified == f.modified else {
                Task { await refresh() }
                throw MediaError.changed
            }
            let n = try await Self.append(r.data, to: part, at: offset)
            guard n > 0 else { throw MediaError.changed }
            offset += Int64(n)
            show(Double(offset) / Double(max(f.size, 1)))
        }
        try await Self.finish(part, as: target)
        done = true
        return target
    }

    private func enter(urgent: Bool) async {
        if flying < 2 {
            flying += 1
            return
        }
        await withCheckedContinuation { c in
            if urgent { urgentQueue.append(c) } else { queue.append(c) }
        }
    }

    private func leave() {
        if !urgentQueue.isEmpty {
            urgentQueue.removeFirst().resume()
        } else if !queue.isEmpty {
            queue.removeFirst().resume()
        } else {
            flying -= 1
        }
    }

    /// `<path hash>/<modified>/<name>`: the name stays the file's own (sharing shows it).
    private static func pathFolder(_ f: MediaFile) -> String {
        SHA256.hash(data: Data(f.path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func versionFolder(_ f: MediaFile) -> String { pathFolder(f) + "/" + String(Int64(f.modified * 1000)) }

    /// Not to be opened while the iPhone is locked; what is open then can be read on.
    nonisolated static let protection = FileProtectionType.completeUnlessOpen

    /// The part file, empty, and its folder (a 0-byte file is done at once).
    @concurrent static func prepare(_ part: URL) async throws {
        try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: part.path, contents: nil, attributes: [.protectionKey: protection]) else { throw CocoaError(.fileWriteUnknown) }
    }

    /// Off the main actor: decoding and writing a part.
    @concurrent static func append(_ base64: String, to part: URL, at offset: Int64) async throws -> Int {
        guard let data = Data(base64Encoded: base64) else { throw MediaError.unreadable }
        let out = try FileHandle(forWritingTo: part)
        defer { try? out.close() }
        try out.seek(toOffset: UInt64(offset))
        try out.write(contentsOf: data)
        return data.count
    }

    @concurrent static func finish(_ part: URL, as target: URL) async throws {
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: part, to: target)
    }

    @concurrent static func decode(_ base64: String) async -> UIImage? {
        Data(base64Encoded: base64).flatMap { UIImage(data: $0) }?.preparingForDisplay()
    }

    /// Off the main actor; ImageIO scales without decoding the whole image.
    @concurrent static func downsample(_ url: URL, to pixels: Int) async -> UIImage? {
        CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { downsample($0, to: pixels) }
    }

    nonisolated static func downsample(_ data: Data, to pixels: Int) -> UIImage? {
        CGImageSourceCreateWithData(data as CFData, nil).flatMap { downsample($0, to: pixels) }
    }

    nonisolated private static func downsample(_ source: CGImageSource, to pixels: Int) -> UIImage? {
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    enum MediaError: LocalizedError {
        case changed, unreadable
        var errorDescription: String? {
            switch self {
            case .changed: "It changed while loading. Try again."
            case .unreadable: "The server sent something unreadable."
            }
        }
    }
}

extension UIImage {
    /// What it takes in memory.
    nonisolated var bytes: Int { cgImage.map { $0.bytesPerRow * $0.height } ?? 0 }
}

/// A file's parts, one after another, the next one on its way meanwhile: with one per round trip the line stood idle.
final class ReadAhead<Part: Sendable> {
    private let ask: (Int64) async throws -> Part
    private var next: (offset: Int64, task: Task<Part, Error>)?

    init(_ ask: @escaping (Int64) async throws -> Part) { self.ask = ask }

    func part(at offset: Int64, of size: Int64) async throws -> Part {
        let now: Task<Part, Error>
        if let next, next.offset == offset { now = next.task } else {
            stop()
            now = Task { [ask] in try await ask(offset) }
        }
        let after = offset + Int64(AttachedFile.maxPart)
        next = after < size ? (after, Task { [ask] in try await ask(after) }) : nil
        return try await withTaskCancellationHandler { try await now.value } onCancel: { now.cancel() }
    }

    func stop() {
        next?.task.cancel()
        next = nil
    }
}
