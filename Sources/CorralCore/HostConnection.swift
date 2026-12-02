import Foundation

/// One host's standing connection: a process (`RemoteHost.command`) whose stdio carries `ServerWire`
/// frames to `corral-server stdio` there. Says hello, subscribes to the host's hooks, answers requests,
/// and reconnects with backoff while the host is unreachable (not when it needs the user: login,
/// install, update). Runs on its own queue; callbacks come on the main queue.
public final class HostConnection: @unchecked Sendable {
    public let host: RemoteHost
    /// What this app needs from a host's server (`hello` features).
    public static let required: Set<String> = ["terminal", "watch", "ls"]
    /// Text before the stdio marker past which the stream is taken as broken.
    static let maxPreamble = 64 << 10
    /// Unsent bytes past which the host is taken as no longer reading.
    static let maxOutgoing = 16 << 20

    /// Main queue.
    public private(set) var state: HostState = .stopped
    public var onState: ((HostState) -> Void)?
    /// Each hook of the host's sessions, and whether the server held it while no app was connected.
    public var onHook: ((HookWire.Message, Bool) -> Void)?
    /// Pushes that answer no request (exited, gone).
    public var onPush: (([String: Any]) -> Void)?
    /// Where the panes of the host's sessions attach (`corral-server attach --socket`).
    public var relayPath: String? { relay?.path }

    private let queue: DispatchQueue
    private let environment: [String: String]
    private let delays: [TimeInterval]
    private let helloTimeout: TimeInterval

    // Everything below is the queue's.
    private var running = false
    private var generation = 0
    private var process: Process?
    private var input: SourceFD?
    private var output: SourceFD?
    private var errors: SourceFD?
    private var readSource: DispatchSourceRead?
    private var errorSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var outgoing = Data()
    private var decoder = ServerWire.Decoder()
    /// Bytes before the marker; nil once it came.
    private var preamble: Data? = Data()
    private var stderr = Data()
    private var connected = false
    /// Decided before the process ended (wrong version, no hello): what `ended` reports.
    private var verdict: HostState?
    private var failures = 0
    /// Bytes read on this connection: `verify` takes any as an answer.
    private var received = 0
    private var retry: DispatchWorkItem?
    private var helloWait: DispatchWorkItem?
    private var nextId = 0
    private var pending: [Int: (timeout: DispatchWorkItem, reply: ([String: Any]?) -> Void)] = [:]
    private let relay: HostRelay?

    public init(host: RemoteHost, relay relayPath: String? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                delays: [TimeInterval] = [2, 5, 30], helloTimeout: TimeInterval = 25) {
        self.host = host
        self.environment = environment
        self.delays = delays
        self.helloTimeout = helloTimeout
        let queue = DispatchQueue(label: "corral.host.\(host.id.uuidString.prefix(8))")
        self.queue = queue
        relay = relayPath.map { HostRelay(path: $0, queue: queue, name: host.name) }
        relay?.send = { [weak self] in self?.send($0) }
        relay?.nextId = { [weak self] in
            guard let self else { return 0 }
            self.nextId += 1
            return self.nextId
        }
    }

    /// Nothing else holds it now (its blocks hold it weakly), so no sync queue hop: deinit may run on the queue.
    deinit {
        let r = relay
        queue.async { r?.stop() }
        for s in [readSource, errorSource, writeSource] as [DispatchSourceProtocol?] { s?.cancel() }
        for fd in [input, output, errors] { fd?.release() }
        if let p = process, p.isRunning { p.terminate() }
        for (_, w) in pending {
            w.timeout.cancel()
            DispatchQueue.main.async { w.reply(nil) }
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self, !self.running else { return }
            self.running = true
            // Not listening, panes can't attach: they end, and the app sees why.
            try? self.relay?.start()
            self.connect()
        }
    }

    /// `done` (main queue) once its relay socket is gone: a new connection may take the path.
    /// Holds the connection until done: its teardown runs on its queue, not in a deinit elsewhere.
    public func stop(_ done: (() -> Void)? = nil) {
        queue.async {
            self.running = false
            self.failures = 0
            self.retry?.cancel()
            self.disconnect()
            self.relay?.stop()
            self.set(.stopped)
            if let done { DispatchQueue.main.async(execute: done) }
        }
    }

    /// The network changed: a link that doesn't answer within `timeout` is dropped now (ssh's own
    /// keepalive takes ~45 s) and the connection starts over.
    public func verify(timeout: TimeInterval = 5) {
        queue.async { [weak self] in
            guard let self, self.connected else { return }
            let gen = self.generation, seen = self.received
            self.nextId += 1
            let id = self.nextId
            let expiry = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pending[id] = nil
                // Only this link, and only if nothing came at all (a reply can wait behind a snapshot).
                guard self.generation == gen, self.connected, self.received == seen else { return }
                self.fail(.offline("Connection lost"))
            }
            self.pending[id] = (expiry, { _ in })
            self.queue.asyncAfter(deadline: .now() + timeout, execute: expiry)
            self.send(ServerWire.json(["t": "hello", "id": id, "version": ServerWire.version, "client": "app"]))
        }
    }

    /// At once instead of at the next retry (woke up, network changed, the user logged in or installed).
    public func retryNow() {
        queue.async { [weak self] in
            guard let self, self.running, self.process == nil else { return }
            self.retry?.cancel()
            self.failures = 0
            self.connect()
        }
    }

    /// `message` with an id; its reply, or nil (not connected, connection lost, no answer in `timeout`).
    public func request(_ message: [String: Any], timeout: TimeInterval = 10, _ reply: @escaping ([String: Any]?) -> Void) {
        queue.async { [weak self] in
            guard let self, self.connected else { return DispatchQueue.main.async { reply(nil) } }
            self.nextId += 1
            let id = self.nextId
            var m = message
            m["id"] = id
            let expiry = DispatchWorkItem { [weak self] in self?.answer(id, nil) }
            self.pending[id] = (expiry, reply)
            self.queue.asyncAfter(deadline: .now() + timeout, execute: expiry)
            self.send(ServerWire.json(m))
        }
    }

    // MARK: Connection

    private func connect() {
        retry = nil
        let p = Process()
        let command = host.command
        p.executableURL = URL(fileURLWithPath: command[0])
        p.arguments = Array(command.dropFirst())
        p.environment = environment
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        generation += 1
        let gen = generation
        p.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            self?.queue.async { if self?.generation == gen { self?.ended(status) } }
        }
        set(.connecting)
        do { try p.run() } catch {
            return finish(.offline("Can't run \(command[0]): \(error.localizedDescription)"))
        }
        process = p
        // Close-on-exec copies: terminals Corral starts later must not hold the pipes (ssh would never
        // see its stdin end, and the host would keep sending hooks nobody reads).
        func own(_ handle: FileHandle) -> SourceFD {
            let fd = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0)
            try? handle.close()
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            return SourceFD(fd)
        }
        input = own(inPipe.fileHandleForWriting)
        output = own(outPipe.fileHandleForReading)
        errors = own(errPipe.fileHandleForReading)
        _ = fcntl(input!.fd, F_SETNOSIGPIPE, 1)
        decoder = ServerWire.Decoder()
        preamble = Data()
        stderr = Data()
        outgoing = Data()
        verdict = nil
        let out = DispatchSource.makeReadSource(fileDescriptor: output!.fd, queue: queue)
        out.setEventHandler { [weak self] in self?.readOutput() }
        output!.watch(out)
        out.resume()
        readSource = out
        let err = DispatchSource.makeReadSource(fileDescriptor: errors!.fd, queue: queue)
        err.setEventHandler { [weak self] in self?.readErrors() }
        errors!.watch(err)
        err.resume()
        errorSource = err
        let wait = DispatchWorkItem { [weak self] in
            guard let self, !self.connected else { return }
            self.verdict = .offline("No answer from the host")
            self.process?.terminate()
        }
        helloWait = wait
        queue.asyncAfter(deadline: .now() + helloTimeout, execute: wait)
    }

    /// The process ended: retry later when the host was only unreachable.
    private func ended(_ status: Int32) {
        // What it wrote last (an `exited`, why it failed) may still wait in the pipes.
        readOutput()
        readErrors()
        let wasConnected = connected
        let why = verdict ?? (wasConnected ? .offline("Connection lost") : HostState.classify(status: status, stderr: String(decoding: stderr, as: UTF8.self)))
        disconnect()
        finish(why)
    }

    private func finish(_ state: HostState) {
        set(state)
        relay?.down(state)
        guard running, case .offline = state else { return }
        let delay = delays[min(failures, delays.count - 1)]
        failures += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running, self.process == nil else { return }
            self.connect()
        }
        retry = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func disconnect() {
        generation += 1
        helloWait?.cancel()
        helloWait = nil
        for s in [readSource, errorSource, writeSource] as [DispatchSourceProtocol?] { s?.cancel() }
        readSource = nil
        errorSource = nil
        writeSource = nil
        for fd in [input, output, errors] { fd?.release() }
        input = nil
        output = nil
        errors = nil
        if let p = process, p.isRunning { p.terminate() }
        process = nil
        connected = false
        relay?.disconnected()
        outgoing = Data()
        let waiting = pending
        pending = [:]
        for (_, w) in waiting {
            w.timeout.cancel()
            DispatchQueue.main.async { w.reply(nil) }
        }
    }

    private func set(_ s: HostState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state != s else { return }
            self.state = s
            self.onState?(s)
        }
    }

    // MARK: Reading

    private func readOutput() {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while let fd = output?.fd, readSource != nil {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            guard n > 0 else {
                // The other side is gone; its exit status says why.
                readSource?.cancel()
                readSource = nil
                if let p = process, p.isRunning { p.terminate() }
                return
            }
            received += n
            var data = Data(buffer[0..<n])
            if var seen = preamble {
                seen.append(data)
                guard let r = seen.range(of: ServerWire.stdioMarker) else {
                    preamble = seen
                    if seen.count > Self.maxPreamble { fail(.offline("The host's shell prints something before Corral's server starts")) }
                    continue
                }
                preamble = nil
                data = seen[r.upperBound...]
                // Only now: a login shell's rc files could otherwise read it.
                send(ServerWire.json(["t": "hello", "id": "hello", "version": ServerWire.version, "client": "app"]))
            }
            guard let frames = try? decoder.feed(Data(data)) else {
                return fail(.offline("The host sent something Corral doesn't understand"))
            }
            for f in frames where verdict == nil { handle(f) }
        }
    }

    /// Ends this connection attempt with `state` once the process exits.
    private func fail(_ state: HostState) {
        verdict = state
        readSource?.cancel()
        readSource = nil
        process?.terminate()
    }

    private func readErrors() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while let fd = errors?.fd, errorSource != nil {
            let n = read(fd, &buffer, buffer.count)
            if n < 0, errno == EAGAIN || errno == EINTR { return }
            guard n > 0 else {
                // At its end a read source fires without pause.
                errorSource?.cancel()
                errorSource = nil
                return
            }
            stderr.append(contentsOf: buffer[0..<n])
            // The end says why it failed.
            if stderr.count > 8192 { stderr = stderr.suffix(4096) }
        }
    }

    private func handle(_ frame: ServerWire.Frame) {
        let m = frame.kind == .json ? ServerWire.parseJSON(frame.payload) : nil
        if relay?.fromHost(frame, m) == true { return }
        guard let m else { return }
        if let id = m["id"] as? Int { return answer(id, m) }
        switch m["id"] as? String {
        case "hello": return hello(m)
        case "subscribe": return
        default: break
        }
        if m["t"] as? String == "hook" {
            guard let line = m["line"] as? String, let hook = HookWire.decode(line: Data(line.utf8)) else { return }
            let held = m["held"] as? Bool == true
            DispatchQueue.main.async { [weak self] in self?.onHook?(hook, held) }
        } else {
            DispatchQueue.main.async { [weak self] in self?.onPush?(m) }
        }
    }

    private func hello(_ m: [String: Any]) {
        helloWait?.cancel()
        let version = m["version"] as? Int
        guard version == ServerWire.version else { return fail(.needsUpdate(version)) }
        guard Self.required.isSubset(of: Set(m["features"] as? [String] ?? [])) else { return fail(.needsUpdate(nil)) }
        guard let info = HostInfo(hello: m) else { return fail(.offline("The host's server didn't say who it is")) }
        connected = true
        failures = 0
        // After the checks: subscribing hands over the hooks the host held.
        send(ServerWire.json(["t": "subscribe", "id": "subscribe"]))
        set(.connected(info))
        relay?.connected()
    }

    private func answer(_ id: Int, _ m: [String: Any]?) {
        guard let w = pending.removeValue(forKey: id) else { return }
        w.timeout.cancel()
        DispatchQueue.main.async { w.reply(m) }
    }

    // MARK: Writing

    /// Never blocks: the host may be busy writing to us at the same time.
    private func send(_ data: Data) {
        guard input != nil else { return }
        outgoing.append(data)
        flush()
        if outgoing.count > Self.maxOutgoing { fail(.offline("The host stopped reading")) }
    }

    private func flush() {
        while !outgoing.isEmpty, let fd = input?.fd {
            let n = outgoing.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n > 0 {
                outgoing.removeFirst(n)
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                guard writeSource == nil else { return }
                let w = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: queue)
                w.setEventHandler { [weak self] in self?.flush() }
                input?.watch(w)
                w.resume()
                writeSource = w
                return
            }
            // Broken pipe: the process is ending; `ended` follows.
            outgoing = Data()
            return
        }
        writeSource?.cancel()
        writeSource = nil
    }
}
