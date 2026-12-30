#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import CorralWire
import Dispatch
import Foundation

/// A child that speaks in lines on its stdio. Callbacks come on `target`, in order; `onEnd` last, once.
final class LineProcess: @unchecked Sendable {
    /// A line past this is no message.
    static let maxLine = 16 << 20
    /// Lines not handled yet may take this much: an agent that floods is ended.
    private static let maxWaiting = 64 << 20
    private static let maxErrors = 8 << 10
    private let queue = DispatchQueue(label: "corral.lines")
    private let target: DispatchQueue
    /// Blocks while the child doesn't read, and only itself.
    private let writer = DispatchQueue(label: "corral.lines.write")
    private let pid: pid_t
    private let input: SourceFD, output: SourceFD, errors: SourceFD
    /// Only on `writer`.
    private var inputOpen = true
    private var sources: [DispatchSourceRead] = []
    private var exit: ExitWatch?
    private var line = Data(), said = Data()
    private var waiting = 0
    private var ended = false
    private let onLine: (Data) -> Void, onEnd: (Int32, String) -> Void

    init(_ argv: [String], environment: [String: String], askpass: UUID? = nil, queue target: DispatchQueue = .main, onLine: @escaping (Data) -> Void,
         onEnd: @escaping (Int32, String) -> Void) throws {
        self.target = target
        let pipes = [Pipe(), Pipe(), Pipe()]
        pid = try Spawn.run(argv[0], Array(argv.dropFirst()), env: environment,
                            stdio: (.fd(pipes[0].fileHandleForReading.fileDescriptor), .fd(pipes[1].fileHandleForWriting.fileDescriptor),
                                    .fd(pipes[2].fileHandleForWriting.fileDescriptor)), ownGroup: true)
        #if canImport(Darwin)
        if let askpass { AskpassPids.add(pid, host: askpass) }
        #endif
        // Own copies, closed on exec: a terminal started later must not hold the child's stdin open.
        func own(_ h: FileHandle) -> SourceFD { SourceFD(fcntl(h.fileDescriptor, F_DUPFD_CLOEXEC, 0)) }
        (input, output, errors) = (own(pipes[0].fileHandleForWriting), own(pipes[1].fileHandleForReading), own(pipes[2].fileHandleForReading))
        for p in pipes { try? p.fileHandleForReading.close(); try? p.fileHandleForWriting.close() }
        (self.onLine, self.onEnd) = (onLine, onEnd)
        Sys.noSigPipe(pipe: input.fd)
        queue.sync {
            for (fd, read) in [(output, { self.readLines() }), (errors, { self.readErrors() })] as [(SourceFD, () -> Void)] {
                _ = fcntl(fd.fd, F_SETFL, fcntl(fd.fd, F_GETFL) | O_NONBLOCK)
                let s = DispatchSource.makeReadSource(fileDescriptor: fd.fd, queue: queue)
                s.setEventHandler(handler: read)
                fd.watch(s)
                sources.append(s)
                s.resume()
            }
            exit = ExitWatch(pid: pid, queue: queue) { self.finish() }
        }
    }

    func send(_ data: Data) {
        writer.async { [self] in
            // Closed, its number may be another file's by now.
            guard inputOpen else { return }
            data.withUnsafeBytes { raw in
                var at = 0
                while at < raw.count {
                    let n = Sys.write(input.fd, raw.baseAddress! + at, raw.count - at)
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { return }
                    at += n
                }
            }
        }
    }

    /// Its stdin ends; whatever still runs a moment later is ended.
    func stop(after grace: TimeInterval = 3) {
        closeInput()
        queue.asyncAfter(deadline: .now() + grace) { if !self.ended { kill(-self.pid, SIGTERM) } }
        queue.asyncAfter(deadline: .now() + grace * 2) { if !self.ended { kill(-self.pid, SIGKILL) } }
    }

    /// This process ends: nothing is left to look after it.
    func endNow() {
        closeInput()
        queue.sync { if !ended { _ = kill(-pid, SIGTERM) } }
    }

    private func closeInput() {
        writer.async { [self] in
            if inputOpen { input.release() }
            inputOpen = false
        }
    }

    /// A few reads per wakeup, so ending it gets a turn; `drain`: more than a pipe holds, after it ended.
    private func readAll(_ fd: SourceFD, _ source: Int, drain: Bool, _ take: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        for _ in 0..<(drain ? 64 : ServerWire.readsPerWakeup) where !sources[source].isCancelled {
            let n = Sys.read(fd.fd, &buffer, buffer.count)
            if n > 0 { take(Data(buffer[..<n])); continue }
            if n < 0, errno == EINTR { continue }
            if n == 0 { sources[source].cancel() }
            return
        }
    }

    private func readLines(drain: Bool = false) {
        readAll(output, 0, drain: drain) { data in
            var rest = data[...]
            while let end = rest.firstIndex(of: 10) {
                line.append(rest[..<end])
                rest = rest[(end + 1)...]
                if !line.isEmpty { deliver(line) }
                line = Data()
            }
            line.append(rest)
            if line.count > Self.maxLine { line = Data(); kill(-pid, SIGTERM) }
        }
    }

    private func deliver(_ line: Data) {
        let size = line.count + 512
        guard waiting + size < Self.maxWaiting else { return _ = kill(-pid, SIGKILL) }
        waiting += size
        target.async { [self] in
            onLine(line)
            queue.async { self.waiting -= size }
        }
    }

    private func readErrors(drain: Bool = false) { readAll(errors, 1, drain: drain) { said = (said + $0).suffix(Self.maxErrors) } }

    private func finish() {
        guard !ended else { return }
        ended = true
        // What it started and left behind.
        kill(-pid, SIGKILL)
        readLines(drain: true)
        readErrors(drain: true)
        sources.forEach { $0.cancel() }
        output.release()
        errors.release()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        #if canImport(Darwin)
        AskpassPids.remove(pid)
        #endif
        closeInput()
        exit = nil
        let code = status & 127 == 0 ? status >> 8 & 255 : 128 + (status & 127), text = String(decoding: said, as: UTF8.self)
        target.async { [onEnd] in onEnd(code, text) }
    }
}
