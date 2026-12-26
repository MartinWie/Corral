#if canImport(Darwin)
import Darwin
import Foundation

/// A child that speaks in lines on its stdio. Callbacks come on the main queue, in order; `onEnd` last, once.
final class LineProcess: @unchecked Sendable {
    /// A line past this is no message.
    static let maxLine = 16 << 20
    private static let maxErrors = 8 << 10
    private let queue = DispatchQueue(label: "corral.lines")
    /// Blocks while the child doesn't read, and only itself.
    private let writer = DispatchQueue(label: "corral.lines.write")
    private let pid: pid_t
    private let input: SourceFD, output: SourceFD, errors: SourceFD
    private var sources: [DispatchSourceRead] = []
    private var exit: ExitWatch?
    private var line = Data(), said = Data()
    private var ended = false
    private let onLine: (Data) -> Void, onEnd: (Int32, String) -> Void

    init(_ argv: [String], environment: [String: String], askpass: UUID? = nil, onLine: @escaping (Data) -> Void,
         onEnd: @escaping (Int32, String) -> Void) throws {
        let pipes = [Pipe(), Pipe(), Pipe()]
        pid = try Spawn.run(argv[0], Array(argv.dropFirst()), env: environment,
                            stdio: (.fd(pipes[0].fileHandleForReading.fileDescriptor), .fd(pipes[1].fileHandleForWriting.fileDescriptor),
                                    .fd(pipes[2].fileHandleForWriting.fileDescriptor)), ownGroup: true)
        if let askpass { AskpassPids.add(pid, host: askpass) }
        // Own copies, closed on exec: a terminal started later must not hold the child's stdin open.
        func own(_ h: FileHandle) -> SourceFD { SourceFD(fcntl(h.fileDescriptor, F_DUPFD_CLOEXEC, 0)) }
        (input, output, errors) = (own(pipes[0].fileHandleForWriting), own(pipes[1].fileHandleForReading), own(pipes[2].fileHandleForReading))
        for p in pipes { try? p.fileHandleForReading.close(); try? p.fileHandleForWriting.close() }
        (self.onLine, self.onEnd) = (onLine, onEnd)
        Sys.noSigPipe(pipe: input.fd)
        for (fd, read) in [(output, readLines), (errors, readErrors)] as [(SourceFD, () -> Void)] {
            _ = fcntl(fd.fd, F_SETFL, fcntl(fd.fd, F_GETFL) | O_NONBLOCK)
            let s = DispatchSource.makeReadSource(fileDescriptor: fd.fd, queue: queue)
            s.setEventHandler(handler: read)
            fd.watch(s)
            sources.append(s)
            s.resume()
        }
        queue.sync { exit = ExitWatch(pid: pid, queue: queue) { self.finish() } }
    }

    func send(_ data: Data) {
        writer.async { [input] in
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
        writer.async { [input] in input.release() }
        queue.asyncAfter(deadline: .now() + grace) { if !self.ended { kill(-self.pid, SIGTERM) } }
        queue.asyncAfter(deadline: .now() + grace * 2) { if !self.ended { kill(-self.pid, SIGKILL) } }
    }

    private func readAll(_ fd: SourceFD, _ source: Int, _ take: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while !sources[source].isCancelled {
            let n = Sys.read(fd.fd, &buffer, buffer.count)
            if n > 0 { take(Data(buffer[..<n])); continue }
            if n < 0, errno == EINTR { continue }
            if n == 0 { sources[source].cancel() }
            return
        }
    }

    private func readLines() {
        readAll(output, 0) { data in
            var rest = data[...]
            while let end = rest.firstIndex(of: 10) {
                line.append(rest[..<end])
                rest = rest[(end + 1)...]
                if !line.isEmpty { DispatchQueue.main.async { [line, onLine] in onLine(line) } }
                line = Data()
            }
            line.append(rest)
            if line.count > Self.maxLine { line = Data(); kill(-pid, SIGTERM) }
        }
    }

    private func readErrors() { readAll(errors, 1) { said = (said + $0).suffix(Self.maxErrors) } }

    private func finish() {
        guard !ended else { return }
        ended = true
        readLines()
        readErrors()
        sources.forEach { $0.cancel() }
        output.release()
        errors.release()
        // What it started and left behind.
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        AskpassPids.remove(pid)
        writer.async { [input] in input.release() }
        exit = nil
        let code = status & 127 == 0 ? status >> 8 & 255 : 128 + (status & 127), text = String(decoding: said, as: UTF8.self)
        DispatchQueue.main.async { [onEnd] in onEnd(code, text) }
    }
}
#endif
