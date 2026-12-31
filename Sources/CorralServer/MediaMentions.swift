import CorralCore
import Foundation
import Synchronization
#if canImport(Glibc)
import Glibc
#endif

/// The images and videos a session's conversation names, from its transcripts: several sessions often share one
/// folder, and what the others make there isn't this one's. A file counts when its path was said, or its name
/// (`shot.png`, `out/shot.png`) along with the folder that is in. Read on from where the last look ended.
struct MediaMentions {
    enum Match: Comparable {
        case none
        /// Name and folder were said, but not near each other: another folder's file of that name may be meant.
        case loose
        case sure
    }

    /// Said in full.
    private var paths: Set<String> = []
    /// Said any other way, and folders said in full: with the stretches of lines (`stretch`) they were said in.
    private var names: [String: [Int]] = [:]
    private var folders: [String: [Int]] = [:]
    /// Folders in `names`.
    private var inner: Set<String> = []

    private struct File {
        var inode: UInt64
        var offset: Int64
    }
    private var files: [String: File] = [:]
    /// Lines read so far, of all files.
    private var line = 0

    /// Per set; the longest real conversation (700 MB) stays below.
    static let maxKept = 200_000
    static let chunk = 1 << 20
    /// A path at most this long; read again at each border.
    static let longest = 1_024
    static let stretch = 64

    /// `path`: in full; `root`: the session's folder, whose files need no folder said.
    func match(_ path: String, root: String) -> Match {
        if paths.contains(path) { return .sure }
        var best = Match.none
        for (folder, rest) in Self.splits(path) {
            guard let name = names[rest] else { continue }
            if folder == root { return .sure }
            guard let at = folders[folder] else { continue }
            if Self.near(name, at) { return .sure }
            best = .loose
        }
        return best
    }

    /// Whether something named may be in this folder or below it.
    func leads(to folder: String, root: String) -> Bool {
        folders[folder] != nil || Self.splits(folder).contains { inner.contains($1) && ($0 == root || folders[$0] != nil) }
    }

    /// "/a/b/c": ("/a", "b/c"), ("/a/b", "c").
    private static func splits(_ path: String) -> [(String, String)] {
        path.indices.filter { path[$0] == "/" && $0 > path.startIndex }.map { (String(path[..<$0]), String(path[path.index(after: $0)...])) }
    }

    /// Both ascending.
    private static func near(_ a: [Int], _ b: [Int]) -> Bool {
        var i = 0, j = 0
        while i < a.count, j < b.count {
            if abs(a[i] - b[j]) <= 1 { return true }
            if a[i] < b[j] { i += 1 } else { j += 1 }
        }
        return false
    }

    // MARK: Reading

    /// What the transcript says that it didn't at the last look; false: stopped at `deadline`, the rest comes next time.
    /// `tops`: folders above everything of interest (home), as written.
    mutating func read(_ place: Conversation.Place, tops: [String], home: String, deadline: Date) -> Bool {
        let key = ([place.root] + place.parts).joined(separator: "/")
        return Beneath.open(root: place.root, parts: place.parts) { _, _, fd, st in
            guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { return true }
            var file = files[key] ?? File(inode: UInt64(st.st_ino), offset: 0)
            // Another file by now: what the old one said stays.
            if file.inode != UInt64(st.st_ino) || Int64(st.st_size) < file.offset { file = File(inode: UInt64(st.st_ino), offset: 0) }
            defer { files[key] = file }
            while let data = Beneath.read(fd, count: Self.chunk, at: file.offset), !data.isEmpty {
                let read = max(0, data.count - Self.longest)
                line += scan(data, tops: tops, home: home, counting: read)
                file.offset += Int64(read)
                if data.count < Self.chunk { return true }
                if Date() > deadline { return false }
            }
            return true
        } ?? true
    }

    /// Answers the lines in the first `counting` bytes.
    @discardableResult
    mutating func scan(_ data: Data, tops: [String], home: String, counting: Int = 0) -> Int {
        data.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            var lines = Lines(first: line, breaks: Array(Hits(byte: 0x0A, p: p)))
            for i in Hits(byte: UInt8(ascii: "."), p: p) {
                if let end = Self.mediaEnd(p, i) { said(Self.before(p, i, to: end), at: lines.stretch(i), tops: tops, home: home) }
            }
            for (written, top) in tops.map({ ($0, $0) }) + [("~", home)] {
                let n = Array(written.utf8)
                lines.at = 0
                for i in Hits(byte: n[0], p: p) where i + n.count < p.count && p[i + n.count] == UInt8(ascii: "/") && memcmp(p.baseAddress! + i, n, n.count) == 0 {
                    folder(Self.after(p, i + n.count + 1), in: top, at: lines.stretch(i))
                }
            }
            return lines.breaks.count { $0 < counting }
        }
    }

    private struct Lines {
        let first: Int
        let breaks: [Int]
        var at = 0

        /// Asked in ascending order.
        mutating func stretch(_ i: Int) -> Int {
            while at < breaks.count, breaks[at] < i { at += 1 }
            return (first + at) / MediaMentions.stretch
        }
    }

    /// Where `byte` is. `memchr`: most of a long transcript is image data with none of what is looked for.
    private struct Hits: Sequence, IteratorProtocol {
        let byte: UInt8
        let p: UnsafeRawBufferPointer
        var at = 0

        mutating func next() -> Int? {
            guard at < p.count, let base = p.baseAddress, let hit = memchr(base + at, Int32(byte), p.count - at) else { return nil }
            let i = UnsafeRawPointer(hit) - base
            at = i + 1
            return i
        }
    }

    /// The end of a media file's extension that starts at `dot`.
    private static func mediaEnd(_ p: UnsafeRawBufferPointer, _ dot: Int) -> Int? {
        var end = dot + 1
        while end < p.count, end - dot <= 5, isWord(p[end]) { end += 1 }
        guard (4...5).contains(end - dot) else { return nil }
        return SessionMedia.kinds[String(decoding: p[(dot + 1)..<end], as: UTF8.self).lowercased()] == nil ? nil : end
    }

    private static func isWord(_ b: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(b) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(b) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b)
    }

    /// The text up to `end`, from the last quote, line break or escape on. A shell's "\ " is a space.
    private static func before(_ p: UnsafeRawBufferPointer, _ dot: Int, to end: Int) -> String {
        var start = dot
        while start > 0, dot - start < longest {
            let b = p[start - 1]
            if b < 0x20 || b == UInt8(ascii: "\"") { break }
            if b == UInt8(ascii: "\\") {
                let twice = start > 1 && p[start - 2] == b
                if twice, p[start] == UInt8(ascii: " ") { start -= 2; continue }
                // The letter of an escape (\n, or \\n in JSON within JSON) isn't text.
                if !twice || [UInt8(ascii: "n"), UInt8(ascii: "t"), UInt8(ascii: "r")].contains(p[start]) { start = min(dot, start + 1) }
                break
            }
            start -= 1
        }
        return String(decoding: p[start..<end], as: UTF8.self).replacingOccurrences(of: "\\", with: "")
    }

    /// The text from `start` up to a quote, line break or escape.
    private static func after(_ p: UnsafeRawBufferPointer, _ start: Int) -> String {
        var end = start
        while end < p.count, end - start < longest, p[end] >= 0x20, p[end] != UInt8(ascii: "\""), p[end] != UInt8(ascii: "\\") { end += 1 }
        return String(decoding: p[start..<end], as: UTF8.self)
    }

    // MARK: Understanding

    private static let edges: Set<Character> = [" ", "\t", "'", "`", "(", ")", "[", "]", "<", ">", "=", ":", ",", ";", "|", "*", "{", "}", "@", "“", "”", "„", "’", "‘"]
    /// Places a name could start.
    private static let maxStarts = 8
    /// What file systems allow for one name.
    private static let maxName = 255

    /// `text` ends with a media file's name. Where that starts isn't known (names may have spaces): each place it could.
    private mutating func said(_ text: String, at stretch: Int, tops: [String], home: String) {
        var starts = [text.startIndex]
        for i in text.indices.reversed() where Self.edges.contains(text[i]) {
            starts.append(text.index(after: i))
            if starts.count > Self.maxStarts { break }
        }
        for s in starts {
            var name = String(text[s...])
            while name.contains("//") { name = name.replacingOccurrences(of: "//", with: "/") }
            if name.hasPrefix("~/") { name = home + name.dropFirst() }
            guard name.split(separator: "/").allSatisfy({ $0.utf8.count <= Self.maxName }) else { continue }
            if name.hasPrefix("/") {
                if tops.contains(where: { name.hasPrefix($0 + "/") }) {
                    if paths.count < Self.maxKept { paths.insert(name) }
                    Self.parents(name) { Self.keep($0, at: stretch, in: &folders) }
                    continue
                }
                // `OUT + "/a.png"`; anything longer is elsewhere.
                name.removeFirst()
                guard !name.contains("/") else { continue }
            }
            // "$OUT/a.png": where that is was said in full elsewhere.
            if name.hasPrefix("$"), let slash = name.firstIndex(of: "/") { name = String(name[name.index(after: slash)...]) }
            while name.hasPrefix("./") || name.hasPrefix("../") { name = String(name[name.index(after: name.firstIndex(of: "/")!)...]) }
            guard !name.isEmpty, !name.hasPrefix("."), !name.hasPrefix("/") else { continue }
            Self.keep(name, at: stretch, in: &names)
            Self.parents(name) { if inner.count < Self.maxKept { inner.insert($0) } }
        }
    }

    /// `rest`, below `top`, and the folders above it. With a space in it, also as if it ended there.
    private mutating func folder(_ rest: String, in top: String, at stretch: Int) {
        let word = String(rest.prefix { !Self.edges.contains($0) })
        for r in word == rest ? [rest] : [word, rest] {
            Self.parents(top + "/" + r + (r.hasSuffix("/") || r.utf8.count > Self.maxName ? "" : "/")) { Self.keep($0, at: stretch, in: &folders) }
        }
    }

    private static func parents(_ path: String, _ body: (String) -> Void) {
        for i in path.indices where path[i] == "/" && i > path.startIndex { body(String(path[..<i])) }
    }

    private static func keep(_ s: String, at stretch: Int, in map: inout [String: [Int]]) {
        if let last = map[s]?.last {
            if last < stretch { map[s]!.append(stretch) }
        } else if map.count < maxKept {
            map[s] = [stretch]
        }
    }

    // MARK: Kept between looks

    private static let known = Mutex<[UUID: (used: Date, mentions: MediaMentions)]>([:])
    /// Not asked about for this long: read anew.
    static let kept: TimeInterval = 3_600

    /// Of `session`'s transcripts, up to date unless reading them took until `deadline`.
    static func of(_ session: UUID, _ places: [Conversation.Place], tops: [String], home: String, deadline: Date) -> (mentions: MediaMentions, whole: Bool) {
        // Out of there while it changes, or that would copy it.
        var m = known.withLock { all in
            all = all.filter { Date().timeIntervalSince($0.value.used) < kept }
            return all.removeValue(forKey: session)?.mentions
        } ?? MediaMentions()
        var whole = true
        for place in places where !m.read(place, tops: tops, home: home, deadline: deadline) {
            whole = false
            break
        }
        known.withLock { $0[session] = (Date(), m) }
        return (m, whole)
    }

    static func forget(_ session: UUID) { known.withLock { $0[session] = nil } }
}
