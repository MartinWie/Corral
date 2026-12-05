import Foundation

/// A command Corral runs and waits for (ssh one-shots, tar, the tailscale CLI), off the main thread.
enum Subprocess {
    struct Result {
        var status: Int32
        var out = Data()
        var err = Data()
        var timedOut = false
        /// The process feeding stdin exited with an error.
        var inputFailure: String?
    }

    /// `argv`, its stdin from `input`'s stdout when given; killed after `timeout` or when the task is cancelled.
    /// `askpass`: the password host this ssh is for (`AskpassPids`). Keeps the first `limit` bytes of stdout.
    static func run(_ argv: [String], environment: [String: String], timeout: TimeInterval,
                    input: (argv: [String], environment: [String: String])? = nil, askpass: UUID? = nil,
                    limit: Int = 1 << 20) async -> Result {
        let running = Running()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                DispatchQueue.global().async {
                    done.resume(returning: runBlocking(argv, environment: environment, timeout: timeout, input: input, askpass: askpass, limit: limit, running))
                }
            }
        } onCancel: {
            running.stop()
        }
    }

    private static func runBlocking(_ argv: [String], environment: [String: String], timeout: TimeInterval,
                                    input: (argv: [String], environment: [String: String])?, askpass: UUID?, limit: Int,
                                    _ running: Running) -> Result {
        func process(_ argv: [String], _ env: [String: String]) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
            p.environment = env
            return p
        }
        let p = process(argv, environment)
        let out = Pipe(), err = Pipe(), feederErr = Pipe()
        p.standardOutput = out
        p.standardError = err
        var feeder: Process?
        do {
            if let input {
                let f = process(input.argv, input.environment)
                let link = Pipe()
                f.standardOutput = link
                f.standardError = feederErr
                f.standardInput = FileHandle.nullDevice
                p.standardInput = link
                guard try running.launch(f) else { return Result(status: -1, err: Data("Cancelled".utf8)) }
                feeder = f
            } else {
                p.standardInput = FileHandle.nullDevice
            }
            guard try running.launch(p) else {
                running.stop()
                return Result(status: -1, err: Data("Cancelled".utf8))
            }
            if let askpass { AskpassPids.add(p.processIdentifier, host: askpass) }
        } catch {
            running.stop()
            return Result(status: -1, err: Data("Can't run \(argv[0]): \(error.localizedDescription)".utf8))
        }
        let expiry = DispatchWorkItem { [weak running] in running?.stop(timedOut: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: expiry)
        // stderr on their own threads: a full pipe would stall its process while stdout is read.
        let errData = Box(), feederData = Box()
        let group = DispatchGroup()
        for (pipe, box) in [(err, errData), (feederErr, feederData)] where pipe !== feederErr || feeder != nil {
            group.enter()
            DispatchQueue.global().async {
                box.data = Self.read(pipe.fileHandleForReading)
                try? pipe.fileHandleForReading.close()
                group.leave()
            }
        }
        let outData = Self.read(out.fileHandleForReading, limit: limit)
        try? out.fileHandleForReading.close()
        group.wait()
        p.waitUntilExit()
        if askpass != nil { AskpassPids.remove(p.processIdentifier) }
        feeder?.waitUntilExit()
        expiry.cancel()
        var r = Result(status: p.terminationStatus, out: outData, err: errData.data, timedOut: running.timedOut)
        if let feeder, feeder.terminationReason == .exit, feeder.terminationStatus != 0 {
            r.inputFailure = HostState.lastLine(String(decoding: feederData.data, as: UTF8.self)) ?? "status \(feeder.terminationStatus)"
        }
        return r
    }

    /// Everything until EOF, keeping the first `limit` bytes: the other end may be a host's shell.
    static func read(_ handle: FileHandle, limit: Int = 1 << 20) -> Data {
        var data = Data()
        while let chunk = try? handle.read(upToCount: 64 << 10), !chunk.isEmpty {
            if data.count < limit { data.append(chunk.prefix(limit - data.count)) }
        }
        return data
    }

    /// One run's processes, for its timeout and cancellation: launched under the lock, so a stop
    /// either comes first (nothing starts) or sees them.
    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var processes: [Process] = []
        private var stopped = false
        private var expired = false

        var timedOut: Bool {
            lock.lock()
            defer { lock.unlock() }
            return expired
        }

        func launch(_ p: Process) throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { return false }
            try p.run()
            processes.append(p)
            return true
        }

        func stop(timedOut: Bool = false) {
            lock.lock()
            stopped = true
            if timedOut { expired = true }
            let all = processes
            lock.unlock()
            for p in all where p.isRunning { p.terminate() }
        }
    }

    private final class Box: @unchecked Sendable {
        var data = Data()
    }
}
