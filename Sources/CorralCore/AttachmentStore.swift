import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Files sent along with messages, kept in Corral's folder on this machine (`attach-file` requests). They come in
/// parts and in order; one cut short goes on where it stopped. Nothing here is deleted but uploads
/// left unfinished and what came with a message taken back.
public struct AttachmentStore: Sendable {
    public let root: URL
    static let part = ".part"
    /// An upload nobody went on with.
    static let abandoned: TimeInterval = 7 * 86_400

    public init(root: URL = CorralPaths.support.appendingPathComponent(AttachedFile.folder, isDirectory: true)) { self.root = root }

    /// {file, name, size, offset?, data?} → {have, path?}: how much is here, and where it lies once that is all of it.
    /// Without `data` it only tells. A part that doesn't go on where the file ends is answered the same, unwritten.
    public func reply(_ m: [String: Any]) -> [String: Any] {
        func fail(_ why: String) -> [String: Any] { ["t": "error", "error": why] }
        guard let id = m["file"] as? String, let name = m["name"] as? String, let size = (m["size"] as? NSNumber)?.int64Value,
              let file = AttachedFile(root: root, id: id, name: AttachedFile.clean(name)) else { return fail("bad file") }
        guard size > 0 else { return fail("“\(name)” is empty.") }
        guard size <= AttachedFile.maxSize else { return fail("“\(name)” is larger than \(AttachedFile.maxSize >> 20) MB.") }
        let folder = root.appendingPathComponent(id, isDirectory: true).path, partial = folder + "/" + Self.part
        func there(_ have: Int64) -> [String: Any] {
            var o: [String: Any] = ["t": AttachedFile.feature, "have": have]
            if have == size { o["path"] = file.path }
            return o
        }
        if let done = Self.size(file.path) { return done == size ? there(size) : fail("Another file has its place. Add it again.") }
        // All of it, but never put in its place: the last byte comes once more.
        let have = min(Self.size(partial) ?? 0, size - 1)
        guard let data = (m["data"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return there(have) }
        let offset = (m["offset"] as? NSNumber)?.int64Value ?? 0
        // First: any number may come in, and adding to it could overflow.
        guard offset == have else { return there(have) }
        guard !data.isEmpty, data.count <= AttachedFile.maxPart, Int64(data.count) <= size - have else { return fail("bad part") }
        do {
            if offset == 0 {
                dropAbandoned()
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            }
            try Self.append(data, to: partial, at: offset)
            guard offset + Int64(data.count) == size else { return there(offset + Int64(data.count)) }
            guard rename(partial, file.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            return there(size)
        } catch {
            return fail("“\(name)” couldn't be saved there: \(error.localizedDescription)")
        }
    }

    /// Takes a copy of a file on this machine.
    public func adopt(_ from: BotFiles.Place, as file: AttachedFile) throws {
        try put(file) { partial in
            try from.open { fd, size, _ in
                var at: Int64 = 0
                while at < size {
                    guard let data = Beneath.read(fd, count: 4 << 20, at: at), !data.isEmpty else { throw BotFiles.Refusal("it changed while it was sent") }
                    try Self.append(data.prefix(Int(min(size - at, Int64(data.count)))), to: partial, at: at)
                    at += Int64(data.count)
                }
            }
        }
    }

    /// The same, from bytes that came another way.
    public func adopt(_ data: Data, as file: AttachedFile) throws { try put(file) { try Self.append(data, to: $0, at: 0) } }

    private func put(_ file: AttachedFile, _ write: (_ partial: String) throws -> Void) throws {
        guard let mine = AttachedFile(root: root, id: file.id, name: file.name), Self.size(mine.path) == nil else { return }
        let partial = partial(file)
        try FileManager.default.createDirectory(atPath: (partial as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(partial)
        do { try write(partial) } catch {
            unlink(partial)
            throw error
        }
        guard rename(partial, mine.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    private func partial(_ file: AttachedFile) -> String { root.appendingPathComponent(file.id, isDirectory: true).path + "/" + Self.part }

    /// Takes `file` over from another store on the same disk; nil: it isn't there, or can't be moved.
    public func take(_ file: AttachedFile, from other: AttachmentStore) -> AttachedFile? {
        guard let there = other.find(file) else { return nil }
        let folder = { (s: AttachmentStore) in s.root.appendingPathComponent(there.id, isDirectory: true).path }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return rename(folder(other), folder(self)) == 0 ? find(file) : nil
    }

    /// Forgets what an earlier try brought: it may be of another version.
    public func startOver(_ file: AttachedFile) { unlink(partial(file)) }

    public func remove(_ file: AttachedFile) {
        // Its folder comes from a checked id.
        guard AttachedFile(root: root, id: file.id, name: file.name) != nil else { return }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(file.id, isDirectory: true))
    }

    /// The file here, if it is all here. Its place comes from its id, never from a path in a message.
    public func find(_ file: AttachedFile) -> AttachedFile? {
        AttachedFile(root: root, id: file.id, name: file.name).flatMap { Self.size($0.path) == nil ? nil : $0 }
    }

    /// Of a regular file, no link; nil: there is none.
    public static func size(_ path: String) -> Int64? {
        var st = stat()
        return lstat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG ? Int64(st.st_size) : nil
    }

    /// Up to `count` bytes of it.
    public static func read(_ path: String, offset: Int64, count: Int) -> Data? {
        let url = URL(fileURLWithPath: path)
        return Beneath.open(root: url.deletingLastPathComponent().path, parts: [url.lastPathComponent]) { _, _, fd, _ in Beneath.read(fd, count: count, at: offset) }
    }

    private static func append(_ data: Data, to path: String, at offset: Int64) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try data.withUnsafeBytes { bytes in
            var done = 0
            while done < bytes.count {
                let n = pwrite(fd, bytes.baseAddress! + done, bytes.count - done, off_t(offset) + off_t(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else {
                    let why = POSIXError(.init(rawValue: errno) ?? .EIO)
                    // A part is there whole or not at all.
                    ftruncate(fd, off_t(offset))
                    throw why
                }
                done += n
            }
        }
    }

    private func dropAbandoned() {
        let fm = FileManager.default
        for id in (try? fm.contentsOfDirectory(atPath: root.path)) ?? [] {
            let folder = root.appendingPathComponent(id, isDirectory: true).path
            var st = stat()
            guard (try? fm.contentsOfDirectory(atPath: folder)) == [Self.part], lstat(folder + "/" + Self.part, &st) == 0,
                  Date().timeIntervalSince1970 - Beneath.modified(st) > Self.abandoned else { continue }
            unlink(folder + "/" + Self.part)
            rmdir(folder)
        }
    }
}
