#if os(Linux)
import Dispatch
import Foundation
import Glibc

/// `FSWatcher` on inotify: calls `handler` on `queue` with changed paths, coalesced by `latency`.
public final class FSWatcher {
    /// Folders watched below one root: each takes one of the user's inotify watches (often 8192 or more in all).
    static let maxFolders = 4096
    private static let events = UInt32(IN_CLOSE_WRITE | IN_MODIFY | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_ATTRIB | IN_DELETE_SELF | IN_MOVE_SELF | IN_DONT_FOLLOW)
    private let queue: DispatchQueue, latency: TimeInterval, deep: Bool
    private let handler: ([String]) -> Void
    private var fd: SourceFD?
    private var source: DispatchSourceRead?
    /// The folder of each watch, and the one file in it that is meant (nil: all of it).
    private var folders: [Int32: String] = [:]
    private var only: Set<String> = []
    private var changed: [String] = []
    private var waiting = false
    private let paths: [String]
    /// A root went, maybe replaced, or the kernel dropped events: all is looked at anew.
    private var stale = false
    /// Below a big folder are many: listed beside the queue, which may be the one that serves terminals.
    private static let walking = DispatchQueue(label: "corral.watch", qos: .utility)
    /// The walk under way; an earlier one's folders are no longer wanted.
    private var walk = 0
    private var walks = 0
    /// Something happened in a folder the walk hadn't told of yet.
    private var early = false
    /// Watches that ended before the walk told of them.
    private var ended: Set<Int32> = []

    /// `deep`: folders below the given ones too.
    public init(paths: [String], latency: TimeInterval = 2.0, queue: DispatchQueue = .main, deep: Bool = true,
                handler: @escaping ([String]) -> Void) {
        (self.queue, self.latency, self.deep, self.handler, self.paths) = (queue, latency, deep, handler, paths)
        let n = inotify_init1(Int32(IN_NONBLOCK) | Int32(IN_CLOEXEC))
        guard n >= 0 else { return }
        let fd = SourceFD(n), source = DispatchSource.makeReadSource(fileDescriptor: n, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        fd.watch(source)
        (self.fd, self.source) = (fd, source)
        addAll()
        source.resume()
    }

    private func addAll() {
        for path in paths {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                add(path)
            } else {
                // Its folder: a watch on the file itself ends when the file is replaced.
                only.insert(path)
                watch((path as NSString).deletingLastPathComponent)
            }
        }
    }

    private func renew() {
        guard stale, let fd else { return }
        stale = false
        for wd in folders.keys { inotify_rm_watch(fd.fd, wd) }
        (folders, only, walk) = ([:], [], walk + 1)
        addAll()
    }

    deinit {
        source?.cancel()
        fd?.release()
    }

    private func watch(_ folder: String) {
        guard let fd, folders.count < Self.maxFolders else { return }
        let wd = inotify_add_watch(fd.fd, folder, Self.events)
        if wd >= 0 { folders[wd] = folder }
    }

    /// The folder and, when `deep`, those below it. `found`: files there already are news.
    private func add(_ folder: String, found: Bool = false) {
        watch(folder)
        guard deep, let fd else { return }
        let number = walk, room = Self.maxFolders - folders.count
        walks += 1
        // Holds on to itself, and the descriptor, until it is through.
        Self.walking.async { [self] in
            var next = [folder], new: [Int32: String] = [:], files: [String] = [], isRoot = true, isFull = false
            while let dir = next.popLast() {
                // Before it is listed: what comes meanwhile is heard of.
                if !isRoot {
                    guard new.count < room else {
                        isFull = true
                        break
                    }
                    let wd = inotify_add_watch(fd.fd, dir, Self.events)
                    if wd >= 0 { new[wd] = dir }
                }
                isRoot = false
                for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                    let path = dir + "/" + name
                    var st = stat()
                    guard lstat(path, &st) == 0 else { continue }
                    if st.st_mode & S_IFMT == S_IFDIR { next.append(path) } else if found, files.count < 200 { files.append(path) }
                }
            }
            queue.async { [new, files, isFull] in self.walked(number, new, files, isFull: isFull) }
        }
    }

    private func walked(_ number: Int, _ new: [Int32: String], _ files: [String], isFull: Bool) {
        walks -= 1
        defer { if walks == 0 { (early, ended) = (false, []) } }
        guard number == walk else { return }
        folders.merge(new.filter { !ended.contains($0.key) }) { $1 }
        if isFull { Diag.log("Corral: a watched folder has too many folders; changes in some go unseen") }
        files.forEach(note)
        if early, files.isEmpty { paths.forEach(note) }
        tellSoon()
    }

    private func read() {
        guard let fd else { return }
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let n = Sys.read(fd.fd, &buffer, buffer.count)
            guard n > 0 else { break }
            buffer.withUnsafeBytes { raw in
                var at = 0
                let head = MemoryLayout<inotify_event>.size
                while at + head <= n {
                    let wd = raw.loadUnaligned(fromByteOffset: at, as: Int32.self), mask = raw.loadUnaligned(fromByteOffset: at + 4, as: UInt32.self)
                    let length = Int(raw.loadUnaligned(fromByteOffset: at + 12, as: UInt32.self))
                    let name = String(decoding: raw[(at + head)..<min(n, at + head + length)].prefix { $0 != 0 }, as: UTF8.self)
                    event(wd, mask, name)
                    at += head + length
                }
            }
        }
        tellSoon()
    }

    private func tellSoon() {
        guard !changed.isEmpty, !waiting else { return }
        waiting = true
        queue.asyncAfter(deadline: .now() + latency) { [weak self] in
            guard let self else { return }
            let paths = self.changed
            (self.changed, self.waiting) = ([], false)
            self.renew()
            self.handler(paths)
        }
    }

    private func event(_ wd: Int32, _ mask: UInt32, _ name: String) {
        if mask & UInt32(IN_Q_OVERFLOW) != 0 {
            stale = true
            return paths.forEach(note)
        }
        guard let folder = folders[wd] else {
            guard walks > 0 else { return }
            // Also what follows when `renew` lets go of one.
            if mask & UInt32(IN_IGNORED) != 0 { ended.insert(wd) } else { early = true }
            return
        }
        // Its folder is gone or elsewhere now. A watch follows that one, not the path.
        if mask & UInt32(IN_IGNORED | IN_DELETE_SELF | IN_MOVE_SELF) != 0 {
            folders[wd] = nil
            let roots = paths.filter { $0 == folder || only.contains($0) && ($0 as NSString).deletingLastPathComponent == folder }
            if !roots.isEmpty { stale = true }
            return roots.forEach(note)
        }
        let path = name.isEmpty ? folder : folder + "/" + name
        if deep, only.isEmpty, mask & UInt32(IN_ISDIR) != 0, mask & UInt32(IN_CREATE | IN_MOVED_TO) != 0 {
            // What was written into it before its watch was there.
            add(path, found: true)
        }
        if only.isEmpty || only.contains(path) { note(path) }
    }

    private func note(_ path: String) {
        if changed.count < 200, !changed.contains(path) { changed.append(path) }
    }
}
#endif
