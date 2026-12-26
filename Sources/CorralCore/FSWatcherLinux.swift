#if os(Linux)
import Dispatch
import Foundation
import Glibc

/// `FSWatcher` on inotify: calls `handler` on `queue` with changed paths, coalesced by `latency`.
public final class FSWatcher {
    /// Folders watched below one root: each takes one of the user's inotify watches (often 8192 or more in all).
    static let maxFolders = 4096
    private static let events = UInt32(IN_CLOSE_WRITE | IN_MODIFY | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_ATTRIB | IN_DONT_FOLLOW)
    private let queue: DispatchQueue, latency: TimeInterval, deep: Bool
    private let handler: ([String]) -> Void
    private var fd: SourceFD?
    private var source: DispatchSourceRead?
    /// The folder of each watch, and the one file in it that is meant (nil: all of it).
    private var folders: [Int32: String] = [:]
    private var only: Set<String> = []
    private var changed: [String] = []
    private var waiting = false

    /// `deep`: folders below the given ones too.
    public init(paths: [String], latency: TimeInterval = 2.0, queue: DispatchQueue = .main, deep: Bool = true,
                handler: @escaping ([String]) -> Void) {
        (self.queue, self.latency, self.deep, self.handler) = (queue, latency, deep, handler)
        let n = inotify_init1(Int32(IN_NONBLOCK) | Int32(IN_CLOEXEC))
        guard n >= 0 else { return }
        let fd = SourceFD(n), source = DispatchSource.makeReadSource(fileDescriptor: n, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        fd.watch(source)
        (self.fd, self.source) = (fd, source)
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
        source.resume()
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

    /// The folder and, when `deep`, those below it. `found` gets the files there already.
    private func add(_ folder: String, found: ((String) -> Void)? = nil) {
        var next = [folder]
        while let dir = next.popLast(), folders.count < Self.maxFolders {
            watch(dir)
            guard deep else { return }
            for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] {
                let path = dir + "/" + name
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                if st.st_mode & S_IFMT == S_IFDIR { next.append(path) } else { found?(path) }
            }
        }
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
        guard !changed.isEmpty, !waiting else { return }
        waiting = true
        queue.asyncAfter(deadline: .now() + latency) { [weak self] in
            guard let self else { return }
            let paths = self.changed
            (self.changed, self.waiting) = ([], false)
            self.handler(paths)
        }
    }

    private func event(_ wd: Int32, _ mask: UInt32, _ name: String) {
        guard let folder = folders[wd] else { return }
        // The kernel dropped the watch: its folder is gone.
        if mask & UInt32(IN_IGNORED) != 0 { folders[wd] = nil; return }
        let path = name.isEmpty ? folder : folder + "/" + name
        if deep, only.isEmpty, mask & UInt32(IN_ISDIR) != 0, mask & UInt32(IN_CREATE | IN_MOVED_TO) != 0 {
            // What was written into it before its watch was there.
            add(path) { [self] in note($0) }
        }
        if only.isEmpty || only.contains(path) { note(path) }
    }

    private func note(_ path: String) {
        if changed.count < 200, !changed.contains(path) { changed.append(path) }
    }
}
#endif
