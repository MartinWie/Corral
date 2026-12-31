#if canImport(Darwin)
import CoreServices
import Foundation

/// FSEvents watcher: calls `handler` on `queue` with changed paths, coalesced by `latency`. On Linux: inotify
/// (`FSWatcherLinux.swift`).
public final class FSWatcher {
    private var stream: FSEventStreamRef?
    private let queue: DispatchQueue
    /// The stream keeps it, so an event under way never meets a freed one.
    private final class Handler {
        let call: ([String]) -> Void
        init(_ call: @escaping ([String]) -> Void) { self.call = call }
    }

    public init(paths: [String], latency: TimeInterval = 2.0, queue: DispatchQueue = .main, deep: Bool = true,
                handler: @escaping ([String]) -> Void) {
        self.queue = queue
        let existing = paths.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return }

        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passRetained(Handler(handler)).toOpaque(),
            retain: nil, release: { info in info.map { Unmanaged<Handler>.fromOpaque($0).release() } }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            let cfPaths = unsafeBitCast(paths, to: NSArray.self)
            let list = (0..<count).compactMap { cfPaths[$0] as? String }
            handler.call(list)
        }
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents
                           | kFSEventStreamCreateFlagNoDefer)
        stream = FSEventStreamCreate(nil, callback, &context, existing as CFArray,
                                     FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags)
        if let stream {
            FSEventStreamSetDispatchQueue(stream, queue)
            FSEventStreamStart(stream)
        }
    }

    deinit {
        guard let stream else { return }
        func end() {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        // Its events come on its queue: ended there, none is under way.
        if queue === DispatchQueue.main, Thread.isMainThread { end() } else { queue.async { end() } }
    }
}

#endif
