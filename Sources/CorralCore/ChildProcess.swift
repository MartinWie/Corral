import Foundation

/// Runs a command to its exit and collects what it printed. Waits for the exit, not for the pipes'
/// end of file: a process the command starts (a daemon it wakes, or in the test suite another test's
/// child) can inherit a pipe and hold it open for as long as it lives. Killed after `timeout`.
enum ChildProcess {
    enum Errors { case discard, merge, separate }

    struct Output {
        /// -1 when it outlived the timeout and the kill.
        var status: Int32
        var out: Data
        var err: Data
    }

    static func run(_ bin: String, _ args: [String], environment: [String: String]? = nil,
                    errors: Errors = .discard, timeout: TimeInterval) throws -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        if let environment { p.environment = environment }
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        let err = errors == .separate ? Pipe() : nil
        // Our ends must not leak into processes started meanwhile elsewhere (a terminal, another
        // test's shell): they would hold the pipe open for as long as they live.
        for pipe in [out, err].compactMap({ $0 }) {
            for fd in [pipe.fileHandleForReading.fileDescriptor, pipe.fileHandleForWriting.fileDescriptor] {
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            }
        }
        p.standardOutput = out
        p.standardError = errors == .merge ? out : err ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        // A reader per pipe while it runs: a full pipe (64 KB) would block the command.
        let drained = DispatchGroup(), stop = Flag()
        let outData = drain(out, drained, stop), errData = err.map { drain($0, drained, stop) }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            _ = exited.wait(timeout: .now() + 2)
        }
        // The pipes end right after the exit, unless a process the command started holds them:
        // then the readers give up instead of waiting for it.
        _ = drained.wait(timeout: .now() + 1)
        stop.set()
        return Output(status: p.isRunning ? -1 : p.terminationStatus, out: outData.value, err: errData?.value ?? Data())
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        var value: Data { lock.withLock { data } }
        func append(_ bytes: ArraySlice<UInt8>) { lock.withLock { data.append(contentsOf: bytes) } }
    }

    /// Reads until the end of the pipe or until `stop` is set. Its own thread, polling, so a
    /// pipe someone else keeps open never parks a dispatch worker.
    private static func drain(_ pipe: Pipe, _ group: DispatchGroup, _ stop: Flag) -> Collected {
        let collected = Collected()
        group.enter()
        Thread.detachNewThread {
            // The pipe (and so its descriptor) stays open until this reader is done with it.
            withExtendedLifetime(pipe) {
                var poller = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                var buffer = [UInt8](repeating: 0, count: 65536)
                while !stop.isSet {
                    let ready = poll(&poller, 1, 100)
                    if ready < 0, errno == EINTR { continue }
                    if ready < 0 { break }
                    if ready == 0 { continue }
                    let n = Darwin.read(poller.fd, &buffer, buffer.count)
                    if n <= 0 { break }
                    collected.append(buffer[0..<n])
                }
            }
            group.leave()
        }
        return collected
    }
}
