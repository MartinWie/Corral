import Foundation

/// One host's standing connection: a process (`RemoteHost.command`) whose stdio carries `ServerWire`
/// frames to `corral-server stdio` there. Says hello, subscribes to the host's hooks, answers requests,
/// and reconnects with backoff while the host is unreachable (not when it needs the user: login,
/// install, update). Runs on its own queue; callbacks come on the main queue.
public final class HostConnection: @unchecked Sendable {
    public let host: RemoteHost
    /// Text before the stdio marker past which the stream is taken as broken.
    static let maxPreamble = 64 << 10
    /// Unsent bytes past which the host is taken as no longer reading.
    static let maxOutgoing = 16 << 20

    /// Main queue.
    public private(set) var state: HostState = .stopped
    public var onState: ((HostState) -> Void)?
    /// Each hook of the host's sessions, and whether the server held it while no app was connected.
    public var onHook: ((HookWire.Message, Bool) -> Void)?
    /// What a server that waits for its update must hear all the same (main queue), and who gets its answer; nil: nothing.
    public var parting: (() -> (message: [String: Any], answer: ([String: Any]?) -> Void)?)?
    /// Pushes that answer no request (exited, gone).
    public var onPush: (([String: Any]) -> Void)?

    private let queue: DispatchQueue
    /// Everything for the main queue, in order.
    private let main = MainMailbox()
    private let environment: [String: String]
    private let delays: [TimeInterval]
    private let helloTimeout: TimeInterval
    /// How long an old server gets to quit (it gives its sessions 2 s).
    private let quitTimeout: TimeInterval = 8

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
    /// Bytes for the host, from `outSent` on (written ones are dropped in batches, not per write).
    private var outgoing = Data()
    private var outSent = 0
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
    /// Asked to restart a server this app can't talk to (another wire version): the next hello is followed by its quit.
    private var endsOldServer = false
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
            main.post { w.reply(nil) }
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
            if let done { self.main.post(done) }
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

    /// Ends the host's server and its sessions; the connection then starts the installed one. Also one that
    /// speaks another wire version: every version knows `quit`. Not connected, it counts for this attempt only:
    /// a host back hours later keeps its sessions.
    public func restartServer() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            if self.connected { return self.sendQuit() }
            self.endsOldServer = true
            guard self.process == nil else { return }
            self.retry?.cancel()
            self.failures = 0
            self.connect()
        }
    }

    /// `message` with an id; its reply, or nil (not connected, connection lost, no answer in `timeout`).
    public func request(_ message: [String: Any], timeout: TimeInterval = 10, _ reply: @escaping ([String: Any]?) -> Void) {
        queue.async { [weak self] in
            guard let self else { return DispatchQueue.main.async { reply(nil) } }
            guard self.connected else { return self.main.post { reply(nil) } }
            self.ask(message, timeout: timeout, reply)
        }
    }

    private func ask(_ message: [String: Any], timeout: TimeInterval, _ reply: @escaping ([String: Any]?) -> Void) {
        nextId += 1
        let id = nextId
        var m = message
        m["id"] = id
        let expiry = DispatchWorkItem { [weak self] in self?.answer(id, nil) }
        pending[id] = (expiry, reply)
        queue.asyncAfter(deadline: .now() + timeout, execute: expiry)
        send(ServerWire.json(m))
    }

    /// `message` without a reply (dropped when not connected).
    public func post(_ message: [String: Any]) {
        queue.async { [weak self] in
            guard let self, self.connected else { return }
            self.send(ServerWire.json(message))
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
        let askpass = host.askpassHost
        let queue = queue
        p.terminationHandler = { [weak self] p in
            let pid = p.processIdentifier, status = p.terminationStatus
            // On the queue: after the add below, even when ssh exits at once.
            queue.async {
                AskpassPids.remove(pid)
                if self?.generation == gen { self?.ended(status) }
            }
        }
        set(.connecting)
        do { try p.run() } catch {
            return finish(.offline("Can't run \(command[0]): \(error.localizedDescription)"))
        }
        process = p
        if let askpass { AskpassPids.add(p.processIdentifier, host: askpass) }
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
        Sys.noSigPipe(pipe: input!.fd)
        decoder = ServerWire.Decoder()
        preamble = Data()
        stderr = Data()
        outgoing = Data(); outSent = 0
        verdict = nil
        readSource = output!.onReadable(queue) { [weak self] in self?.readOutput() }
        errorSource = errors!.onReadable(queue) { [weak self] in self?.readErrors() }
        let wait = DispatchWorkItem { [weak self] in
            guard let self, !self.connected else { return }
            self.fail(.offline("No answer from the host"))
        }
        helloWait = wait
        queue.asyncAfter(deadline: .now() + helloTimeout, execute: wait)
    }

    /// The process ended: retry later when the host was only unreachable.
    private func ended(_ status: Int32) {
        // What it wrote last (an `exited`, why it failed) may still wait in the pipes.
        readOutput(drain: true)
        readErrors()
        let wasConnected = connected
        let why = verdict ?? (wasConnected ? .offline("Connection lost") : HostState.classify(status: status, stderr: String(decoding: stderr, as: UTF8.self)))
        disconnect()
        finish(why)
    }

    private func finish(_ state: HostState) {
        endsOldServer = false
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
        main.dropHooks()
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
        if let p = process, p.isRunning { Self.end(p) }
        process = nil
        connected = false
        relay?.disconnected()
        outgoing = Data(); outSent = 0
        let waiting = pending
        pending = [:]
        for (_, w) in waiting {
            w.timeout.cancel()
            main.post { w.reply(nil) }
        }
    }

    private func set(_ s: HostState) {
        main.post { [weak self] in
            guard let self, self.state != s else { return }
            self.state = s
            self.onState?(s)
        }
    }

    // MARK: Reading

    /// `drain`: everything left (the process ended), not a few reads per wakeup.
    private func readOutput(drain: Bool = false) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        var reads = 0
        while let fd = output?.fd, readSource != nil {
            // A few reads per wakeup: the source fires again, and other work (typed keys) gets a turn.
            reads += 1
            if !drain, reads > ServerWire.readsPerWakeup { return }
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
        if let p = process, p.isRunning { Self.end(p) }
    }

    /// SIGTERM, then SIGKILL if it's still there in 2 s: the state changes when ssh exits, and one
    /// that's wedged (stopped, stuck) mustn't hold it. Not reaped while running, so the pid is its own.
    private static func end(_ p: Process) {
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [weak p] in
            guard let p, p.isRunning else { return }
            kill(pid, SIGKILL)
        }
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
            main.post(hook: true) { [weak self] in self?.onHook?(hook, held) }
        } else if connected {
            main.post(hook: true) { [weak self] in self?.onPush?(m) }
        }
    }

    private func hello(_ m: [String: Any]) {
        helloWait?.cancel()
        let version = m["version"] as? Int
        let fits = version == ServerWire.version
        guard fits, RemoteHost.serves(m) else {
            let old = HostState.needsUpdate(fits ? nil : version)
            guard fits, !endsOldServer, (m["features"] as? [String])?.contains("phones") == true else { return giveUp(old) }
            return part(old)
        }
        guard let info = HostInfo(hello: m) else { return fail(.offline("The host's server didn't say who it is")) }
        connected = true
        failures = 0
        // After the checks: subscribing hands over the hooks the host held.
        send(ServerWire.json(["t": "subscribe", "id": "subscribe", "stays": true]))
        set(.connected(info))
        relay?.connected()
        // Asked for while it was connecting.
        if endsOldServer { sendQuit() }
    }

    /// Before a server that waits for its update is left: `parting`, once.
    private func part(_ old: HostState) {
        let gen = generation
        main.post { [weak self] in
            guard let self else { return }
            let parting = self.parting?()
            self.queue.async { [weak self] in
                guard let self, self.generation == gen, self.verdict == nil else { return }
                guard let parting else { return self.giveUp(old) }
                // It takes `phones` from a subscriber only. The hooks that come with it count as any.
                self.send(ServerWire.json(["t": "subscribe", "id": "subscribe"]))
                self.ask(parting.message, timeout: 10) { [weak self] reply in
                    parting.answer(reply)
                    // Behind those hooks: leaving drops what still waits for the main queue.
                    self?.queue.async { if let self, self.generation == gen, self.verdict == nil { self.giveUp(old) } }
                }
            }
        }
    }

    private func giveUp(_ old: HostState) {
        guard endsOldServer else { return fail(old) }
        sendQuit()
        // It closes the link as it goes; the retry finds the new one.
        verdict = .offline("Its server is restarting")
        let gen = generation
        queue.asyncAfter(deadline: .now() + quitTimeout) { [weak self] in
            if let self, self.generation == gen { self.fail(old) }
        }
    }

    private func sendQuit() {
        endsOldServer = false
        failures = 0
        nextId += 1
        send(ServerWire.json(["t": "quit", "id": nextId]))
    }

    private func answer(_ id: Int, _ m: [String: Any]?) {
        guard let w = pending.removeValue(forKey: id) else { return }
        w.timeout.cancel()
        main.post { w.reply(m) }
    }

    // MARK: Writing

    /// Never blocks: the host may be busy writing to us at the same time.
    private func send(_ data: Data) {
        guard input != nil else { return }
        outgoing.append(data)
        flush()
        if outgoing.count - outSent > Self.maxOutgoing { fail(.offline("The host stopped reading")) }
    }

    private func flush() {
        while outSent < outgoing.count, let fd = input?.fd {
            let n = outgoing.withUnsafeBytes { write(fd, $0.baseAddress! + outSent, $0.count - outSent) }
            if n > 0 {
                outSent += n
                if outSent == outgoing.count { outgoing.removeAll(keepingCapacity: true); outSent = 0 }
                else if outSent >= 1 << 20, outSent * 2 >= outgoing.count { outgoing.removeSubrange(0..<outSent); outSent = 0 }
                continue
            }
            if n < 0, errno == EINTR { continue }
            if n < 0, errno == EAGAIN {
                guard writeSource == nil else { return }
                writeSource = input?.onWritable(queue) { [weak self] in self?.flush() }
                return
            }
            // Broken pipe: the process is ending; `ended` follows.
            outgoing = Data(); outSent = 0
            return
        }
        writeSource?.cancel()
        writeSource = nil
    }
}

/// Hops to the main queue in the order posted, several per hop. Hooks and pushes are the host's to
/// send: past `hookLimit` waiting, the oldest go (the server's own replay keeps the newest too).
final class MainMailbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(hook: Bool, run: () -> Void)] = []
    private var hooks = 0
    private var scheduled = false
    let hookLimit: Int

    init(hookLimit: Int = 4096) { self.hookLimit = hookLimit }

    func post(hook: Bool = false, _ run: @escaping () -> Void) {
        lock.lock()
        if hook {
            if hooks >= hookLimit, let i = items.firstIndex(where: \.hook) { items.remove(at: i) } else { hooks += 1 }
        }
        items.append((hook, run))
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule { DispatchQueue.main.async { self.drain() } }
    }

    /// Hooks of a link that's gone.
    func dropHooks() {
        lock.lock()
        items.removeAll { $0.hook }
        hooks = 0
        lock.unlock()
    }

    private func drain() {
        lock.lock()
        let batch = items
        items = []
        hooks = 0
        scheduled = false
        lock.unlock()
        for item in batch { item.run() }
    }
}
