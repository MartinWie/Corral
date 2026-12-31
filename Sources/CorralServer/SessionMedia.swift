import CorralCore
import Foundation
import Synchronization
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(Glibc)
import Glibc
#endif

/// Images and videos made in a session's folder, for the iPhone (`media`, `media-read`). Listed are those its
/// conversation names (`MediaMentions`); a shell and OpenCode have no transcript to tell. The same rules for
/// listing and reading otherwise: regular files inside that folder (no symlinks on the way, no hidden or
/// skipped folders, not deeper than `maxDepth`, a single link), these types, changed since the session
/// started, up to `maxSize`. The folder can't be `/`, home or above it.
enum SessionMedia {
    static let kinds: [String: String] = [
        "png": "image", "jpg": "image", "jpeg": "image", "gif": "image", "webp": "image", "heic": "image",
        "mp4": "video", "mov": "video", "m4v": "video",
    ]
    /// Newest kept.
    static let maxFiles = 200
    static let maxVisited = 20_000
    /// A walk stops here and says it's incomplete (a slow mount mustn't hold the queue).
    static let maxWalk: TimeInterval = 1
    /// The same for a transcript read for the first time (hundreds of MB take a second or two).
    static let maxReading: TimeInterval = 4
    /// Folders below the session's (a file at most this deep plus one).
    static let maxDepth = 6
    static let maxSize: Int64 = 200 << 20
    /// Per `media-read`: small enough to share a slow link with typing.
    static let maxRead = 256 << 10
    /// Dependencies and build caches: not the agent's, and large.
    static let skipped: Set<String> = ["node_modules", "Library", "Pods", "DerivedData", "vendor", "venv", "target"]
    /// A walk answers again for this long (the phone asks on every status change).
    static let reuse: TimeInterval = 2

    struct Entry: Equatable {
        let path: String
        let size: Int64
        let modified: Double
        let kind: String
        var wire: [String: Any] { ["path": path, "size": size, "modified": modified, "kind": kind] }
    }

    enum Failure: Error, Equatable { case tooBroad, unreadable }

    static func kind(_ path: String) -> String? { kinds[(path as NSString).pathExtension.lowercased()] }

    static func real(_ path: String) -> String? {
        guard let r = realpath(path, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    /// The folder, resolved; never `/`, home or a folder holding it (everything recent there isn't the agent's).
    static func folder(_ root: String, home: String) -> Result<String, Failure> {
        guard let base = real(root) else { return .failure(.unreadable) }
        let home = real(home) ?? home
        if base == "/" || base == home || home.hasPrefix(base + "/") { return .failure(.tooBroad) }
        return .success(base)
    }

    /// Built products: their icons and assets aren't what the agent made.
    static let packages: Set<String> = ["app", "appex", "bundle", "framework", "xcframework", "xcarchive", "plugin"]

    /// A folder or file name the walk passes over (and `read` refuses).
    static func excluded(_ name: String) -> Bool {
        name.hasPrefix(".") || skipped.contains(name) || packages.contains((name as NSString).pathExtension.lowercased())
    }

    /// What list and read both require of the file itself. A second's slack before the start: file
    /// systems keep coarser times than the clock (seen on a container's bind mount).
    static func shown(_ st: stat, since: Date) -> Bool {
        st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 && Int64(st.st_size) <= maxSize
            && Beneath.modified(st) >= since.timeIntervalSince1970 - 1
    }

    /// Where paths that matter begin: home, and what a folder outside it is in.
    private static func tops(_ roots: [String], home: String) -> [String] {
        let homes = [home, real(home) ?? home]
        let others = roots.filter { r in !homes.contains { r.hasPrefix($0 + "/") } }.map { "/" + $0.split(separator: "/")[0] }
        return Array(Set(homes + others))
    }

    struct Listing {
        var entries: [Entry]
        /// More than `maxFiles`: only the newest are in.
        var truncated: Bool
        /// The walk stopped early (time or entries).
        var incomplete: Bool
    }

    private static let recent = Mutex<[String: (at: Date, listing: Listing)]>([:])

    /// Whose files a list shows.
    enum Of: Equatable {
        /// All of the folder's: nothing tells what the session made.
        case folder
        /// What this session's conversations name; none: nothing was said yet.
        case conversations(UUID, [Conversation.Place])
    }

    /// Changed since `since`, newest first.
    static func list(root: String, home: String, since: Date, of: Of = .folder) -> Result<Listing, Failure> {
        let base: String
        switch folder(root, home: home) {
        case .success(let b): base = b
        case .failure(let f): return .failure(f)
        }
        let key = base + "|" + String(since.timeIntervalSince1970) + "|\(of)"
        if let hit = recent.withLock({ $0[key] }), Date().timeIntervalSince(hit.at) < reuse { return .success(hit.listing) }
        guard let walk = FileManager.default.enumerator(at: URL(fileURLWithPath: base, isDirectory: true),
                                                        includingPropertiesForKeys: nil) else { return .failure(.unreadable) }
        var found: [Entry] = []
        var visited = 0
        var incomplete = false
        var mentions: MediaMentions?
        // As it may be written (/tmp is /private/tmp).
        let written = root.count > 1 && root.hasSuffix("/") ? String(root.dropLast()) : root
        let roots = written.hasPrefix("/") && written != base ? [base, written] : [base]
        switch of {
        case .folder: break
        case .conversations(let session, let places):
            let read = MediaMentions.of(session, places, tops: tops(roots, home: home), home: home, deadline: Date().addingTimeInterval(maxReading))
            (mentions, incomplete) = (read.mentions, !read.whole)
        }
        func match(_ path: String) -> MediaMentions.Match { mentions.map { m in roots.map { m.match($0 + "/" + path, root: $0) }.max()! } ?? .sure }
        /// Files whose name fits, by how well.
        var loose: [Entry] = [], sure: Set<String> = []
        let deadline = Date().addingTimeInterval(maxWalk)
        for case let url as URL in walk {
            visited += 1
            if visited > maxVisited || (visited % 256 == 0 && Date() > deadline) {
                incomplete = true
                break
            }
            // lstat: a link is never followed, and times match what `read` reports.
            var st = stat()
            guard lstat(url.path, &st) == 0 else { continue }
            if st.st_mode & S_IFMT == S_IFDIR {
                if walk.level > maxDepth || excluded(url.lastPathComponent)
                    || mentions.map({ m in !roots.contains { m.leads(to: $0 + "/" + url.path.dropFirst(base.count + 1), root: $0) } }) == true { walk.skipDescendants() }
                continue
            }
            guard !excluded(url.lastPathComponent), let kind = kind(url.path), shown(st, since: since),
                  url.path.hasPrefix(base + "/") else { continue }
            let entry = Entry(path: String(url.path.dropFirst(base.count + 1)), size: Int64(st.st_size), modified: Beneath.modified(st), kind: kind)
            switch match(entry.path) {
            case .none: continue
            case .loose: loose.append(entry)
            case .sure:
                found.append(entry)
                sure.insert(url.lastPathComponent)
            }
        }
        // Another folder's file of a name that is this session's elsewhere.
        found += loose.filter { !sure.contains(($0.path as NSString).lastPathComponent) }
        found.sort { $0.modified > $1.modified }
        let listing = Listing(entries: Array(found.prefix(maxFiles)), truncated: found.count > maxFiles, incomplete: incomplete)
        recent.withLock { cache in
            cache = cache.filter { Date().timeIntervalSince($0.value.at) < reuse }
            cache[key] = (Date(), listing)
        }
        return .success(listing)
    }

    /// Opens a file `list` would show.
    private static func withShown<T>(root: String, home: String, since: Date, path rel: String, _ body: (Int32, stat) -> T?) -> T? {
        let parts = rel.components(separatedBy: "/")
        guard parts.count <= maxDepth + 1, kind(rel) != nil, !parts.contains(where: excluded),
              case .success(let base) = folder(root, home: home) else { return nil }
        return Beneath.open(root: base, parts: parts) { _, _, fd, st in shown(st, since: since) ? body(fd, st) : nil }
    }

    /// Up to `maxRead` bytes at `offset` of a file `list` would show, and its size and modification time then.
    static func read(root: String, home: String, since: Date, path rel: String, offset: Int64, length: Int) -> (data: Data, size: Int64, modified: Double)? {
        guard offset >= 0 else { return nil }
        return withShown(root: root, home: home, since: since, path: rel) { fd, st in
            Beneath.read(fd, count: min(length, maxRead), at: offset).map { ($0, Int64(st.st_size), Beneath.modified(st)) }
        }
    }

    #if canImport(ImageIO)
    /// Bigger images aren't thumbnailed here (the phone shows a placeholder): a small file can still
    /// decode to gigabytes (PNG isn't scaled while decoding), so pixels count too.
    static let maxThumbnailSource: Int64 = 64 << 20
    static let maxThumbnailPixels = 100_000_000

    /// A JPEG of an image `list` would show, at most `pixels` on a side: the grid needs a few KB, not the file.
    static func thumbnail(root: String, home: String, since: Date, path rel: String, pixels: Int) -> (data: Data, modified: Double)? {
        guard kind(rel) == "image" else { return nil }
        return withShown(root: root, home: home, since: since, path: rel) { fd, st in
            guard Int64(st.st_size) <= maxThumbnailSource else { return nil }
            guard let file = Beneath.read(fd, count: Int(st.st_size), at: 0), file.count == Int(st.st_size), let source = CGImageSourceCreateWithData(file as CFData, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
                  w > 0, h > 0, w * h <= maxThumbnailPixels,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(16, min(pixels, 1024)),
                  ] as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return (out as Data, Beneath.modified(st))
        }
    }
    #endif
}
