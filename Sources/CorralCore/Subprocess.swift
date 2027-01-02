import Foundation

/// A command Corral runs and waits for (ssh one-shots, tar, the tailscale CLI), off the main thread.
enum Subprocess {
    struct Result {
        var status: Int32
        var out = Data()
        var err = Data()
        var timedOut = false
        var inputFailure: String?
    }

    private final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        func cancel() { lock.withLock { cancelled = true } }
        var requested: Bool { lock.withLock { cancelled } }
    }

    static let maxStdin = 16 << 10

    static func run(_ argv: [String], environment: [String: String], timeout: TimeInterval,
                    input: (argv: [String], environment: [String: String])? = nil, askpass: UUID? = nil,
                    limit: Int = 1 << 20, stdin: Data? = nil, onError: (@Sendable (Data) -> Void)? = nil) async -> Result {
        let stop = Stop(), deadline = DispatchTime.now() + timeout
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    done.resume(returning: runBlocking(argv, environment, input, askpass, limit, stdin, deadline, stop, onError))
                }
            }
        } onCancel: { stop.cancel() }
    }

    private static func runBlocking(_ argv: [String], _ env: [String: String], _ input: ([String], [String: String])?,
                                    _ askpass: UUID?, _ limit: Int, _ text: Data?, _ deadline: DispatchTime, _ stop: Stop,
                                    _ onError: ((Data) -> Void)?) -> Result {
        let out = Pipe(), err = Pipe(), feederErr = Pipe(), link = Pipe()
        var child: pid_t?, feeder: pid_t?, registered: pid_t?
        var result = Result(status: -1), packingError = Data()
        func reap(_ pid: pid_t, blocking: Bool) -> Int32? {
            var status: Int32 = 0
            while true {
                let rc = waitpid(pid, &status, blocking ? 0 : WNOHANG)
                if rc == 0 { return nil }
                if rc > 0 { return status & 127 == 0 ? status >> 8 : 128 + (status & 127) }
                if errno != EINTR { return -1 }
            }
        }
        defer {
            if let registered { AskpassPids.remove(registered) }
            for pid in [child, feeder].compactMap({ $0 }) { kill(-pid, SIGKILL); _ = reap(pid, blocking: true) }
        }
        do {
            guard !stop.requested else { return result }
            guard DispatchTime.now() < deadline else { result.timedOut = true; return result }
            if let (args, environment) = input {
                feeder = try Spawn.run(args[0], Array(args.dropFirst()), env: environment,
                    stdio: (.null, .fd(link.fileHandleForWriting.fileDescriptor), .fd(feederErr.fileHandleForWriting.fileDescriptor)), ownGroup: true)
            }
            // Written before anything reads: only what a pipe holds.
            if let text {
                guard text.count <= maxStdin else { result.err = Data("Too much input".utf8); return result }
                try link.fileHandleForWriting.write(contentsOf: text)
            }
            child = try Spawn.run(argv[0], Array(argv.dropFirst()), env: env,
                stdio: (input == nil && text == nil ? .null : .fd(link.fileHandleForReading.fileDescriptor), .fd(out.fileHandleForWriting.fileDescriptor), .fd(err.fileHandleForWriting.fileDescriptor)), ownGroup: true)
            if let askpass, let child { AskpassPids.add(child, host: askpass); registered = child }
            for pipe in [link, out, err, feederErr] { try pipe.fileHandleForWriting.close() }
            try link.fileHandleForReading.close()
        } catch {
            result.err = Data("Can't run \(argv[0]): \(error.localizedDescription)".utf8)
            return result
        }
        // Don't reap a group leader while a descendant might still hold an output pipe:
        // its pid stays reserved until cleanup. Never wait for EOF after the deadline.
        let pipes = [out, err, feederErr]
        return withExtendedLifetime(pipes) {
            var fds = pipes.map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
            var buffer = [UInt8](repeating: 0, count: 64 << 10)
            // Its output closes just before it can be reaped: looked at again soon, then less often.
            var pause: Int32 = 1
            while child != nil || feeder != nil {
                if stop.requested || DispatchTime.now() >= deadline {
                    result.timedOut = !stop.requested
                    result.status = -1
                    break
                }
                if fds.allSatisfy({ $0.fd < 0 }) {
                    if let pid = child, let status = reap(pid, blocking: false) {
                        child = nil; result.status = status
                        if registered != nil { AskpassPids.remove(pid); registered = nil }
                    }
                    if let pid = feeder, let status = reap(pid, blocking: false) {
                        feeder = nil
                        if status != 0 { result.inputFailure = HostState.lastLine(String(decoding: packingError, as: UTF8.self)) ?? "status \(status)" }
                    }
                    if child == nil && feeder == nil { break }
                }
                // Output wakes it at once; the timeout only bounds how late a cancel or the deadline is seen.
                let open = fds.contains { $0.fd >= 0 }
                let now = DispatchTime.now().uptimeNanoseconds, end = deadline.uptimeNanoseconds
                let left = Int32(clamping: end > now ? (end - now) / 1_000_000 : 0)
                let count = poll(&fds, nfds_t(fds.count), max(1, min(open ? 100 : pause, left)))
                if !open { pause = min(20, pause * 2) }
                if count < 0 && errno != EINTR { result.status = -1; break }
                guard count > 0 else { continue }
                for i in fds.indices where fds[i].revents != 0 {
                    let n = Sys.read(fds[i].fd, &buffer, buffer.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { fds[i].fd = -1; continue }
                    func append(_ data: inout Data, _ cap: Int) {
                        if data.count < cap { data.append(contentsOf: buffer.prefix(min(n, cap - data.count))) }
                    }
                    if i == 1 { onError?(Data(buffer.prefix(n))) }
                    switch i { case 0: append(&result.out, limit); case 1: append(&result.err, 1 << 20); default: append(&packingError, 1 << 20) }
                }
            }
            return result
        }
    }
}
