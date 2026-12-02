import Foundation

/// Where the panes of a host's sessions attach (`corral-server attach --socket <path>`): their frames go
/// over the host's one connection (sshd allows 10 sessions per SSH connection, panes can be more), and
/// they outlive it dropping: the panes stay, say why, and get a fresh snapshot when it's back. Requests
/// made or unanswered meanwhile go (again) then; typing is dropped. Runs on its `HostConnection`'s queue.
final class HostRelay {
    let path: String
    private let queue: DispatchQueue
    private let name: String
    /// Output a pane may have waiting before it's dropped for a fresh snapshot (the server's own limit).
    private let maxQueued: Int
    private var bound: UnixSocket.Bound?
    private var acceptSource: DispatchSourceRead?
    private var panes: [ObjectIdentifier: Pane] = [:]
    /// Pane requests by their id on the connection (ids only grow: they order the re-sends).
    private var requests: [Int: Request] = [:]
    private(set) var online = false
    /// What panes were told while the connection is down; a pane attaching meanwhile hears it too.
    private var notice: String?
    /// To the host; set by the connection.
    var send: (Data) -> Void = { _ in }
    /// The connection's next request id (one space for its own requests and the panes').
    var nextId: () -> Int = { 0 }

    struct Request {
        var pane: ObjectIdentifier
        /// The pane's own id, put back on the reply.
        var id: Any
        var data: Data
        var sent: Bool
        /// A resize waiting to go: a newer one for the session replaces it.
        var resizes: UUID?
    }

    init(path: String, queue: DispatchQueue, name: String, maxQueued: Int = 16 << 20) {
        self.path = path
        self.queue = queue
        self.name = name
        self.maxQueued = maxQueued
    }

    func start() throws {
        let (fd, bound) = try UnixSocket.listen(at: path)
        self.bound = bound
        let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        src.setEventHandler { [weak self] in self?.acceptAll(fd) }
        src.setCancelHandler { close(fd) }
        src.resume()
        acceptSource = src
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        UnixSocket.remove(path, bound)
        bound = nil
        online = false
        notice = nil
        let all = panes.values
        panes = [:]
        requests = [:]
        for p in all { p.close() }
    }

    // MARK: The connection

    /// Up (again): what waited goes, then each session shown before gets a fresh snapshot (once).
    func connected() {
        online = true
        notice = nil
        for id in requests.keys.sorted() where requests[id]?.sent == false {
            requests[id]?.sent = true
            send(requests[id]!.data)
        }
        var done: Set<UUID> = []
        for p in panes.values {
            for session in p.confirmed where done.insert(session).inserted {
                forward(["t": "attach", "session": session.uuidString], id: p.attachIds[session] ?? NSNull(), from: p)
            }
        }
    }

    /// Replies to what was on its way won't come: it all goes again once connected.
    func disconnected() {
        guard online else { return }
        online = false
        for id in requests.keys { requests[id]?.sent = false }
    }

    /// Why the connection is down (each change once), into every pane.
    func down(_ state: HostState) {
        let why: String
        switch state {
        case .offline(let reason): why = Self.sentence(reason) + " Reconnecting…"
        case .needsLogin(let reason): why = Self.sentence(reason) + " Log in from Settings › Servers."
        case .needsInstall: why = "Corral's server isn't installed there."
        case .needsUpdate: why = "Corral's server there needs an update."
        case .connecting, .connected, .stopped: return
        }
        guard why != notice else { return }
        notice = why
        for p in panes.values {
            for session in p.attached { tell(p, session) }
        }
    }

    private static func sentence(_ s: String) -> String {
        s.hasSuffix(".") ? s : s + "."
    }

    /// CAN first: it ends a sequence the drop cut off, which would otherwise swallow the text.
    private func tell(_ p: Pane, _ session: UUID) {
        guard let notice else { return }
        let text = "\u{18}\r\n\u{1b}[2m[\(name): \(notice)]\u{1b}[22m\r\n"
        p.send(ServerWire.output(session: session, seq: 0, bytes: Data(text.utf8)), output: false)
    }

    /// Takes the host's frames meant for panes; false for the rest (the connection's own).
    func fromHost(_ frame: ServerWire.Frame, _ m: [String: Any]?) -> Bool {
        switch frame.kind {
        case .output:
            guard frame.payload.count >= 24, let session = ServerWire.uuid(frame.payload.prefix(16)) else { return true }
            let data = ServerWire.frame(.output, frame.payload)
            for p in panes.values where p.attached.contains(session) { deliver(data, to: p) }
            return true
        case .input:
            return true
        case .json:
            guard let m else { return false }
            if let id = m["id"] as? Int, let r = requests.removeValue(forKey: id) {
                guard let p = panes[r.pane] else { return true }
                if m["t"] as? String == "attached", let s = (m["session"] as? String).flatMap(UUID.init(uuidString:)), p.attached.contains(s) {
                    p.confirmed.insert(s)
                }
                var reply = m
                reply["id"] = r.id
                p.send(ServerWire.json(reply), output: false)
                return true
            }
            // Ended: its panes exit with its code; the app hears it too.
            if m["t"] as? String == "exited", let s = (m["session"] as? String).flatMap(UUID.init(uuidString:)) {
                let data = ServerWire.frame(.json, frame.payload)
                for p in panes.values where p.attached.contains(s) {
                    p.send(data, output: false)
                    p.forget(s)
                }
            }
            return false
        }
    }

    private func deliver(_ data: Data, to p: Pane) {
        guard p.send(data, output: true) else { return }
        // It fell behind: what it missed comes as a snapshot.
        for session in p.attached { forward(["t": "attach", "session": session.uuidString], id: p.attachIds[session] ?? NSNull(), from: p) }
    }

    // MARK: Panes

    private func acceptAll(_ listenFD: Int32) {
        while true {
            let fd = accept(listenFD, nil, nil)
            if fd < 0 { return }
            var uid: uid_t = 0, gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); continue }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
            let p = Pane(fd: fd, queue: queue, maxQueued: maxQueued)
            p.onFrame = { [weak self, weak p] frame in
                guard let self, let p else { return }
                self.fromPane(frame, p)
            }
            p.onClose = { [weak self, weak p] in
                guard let self, let p else { return }
                self.gone(p)
            }
            panes[ObjectIdentifier(p)] = p
            p.start()
        }
    }

    /// Only what a pane does: the connection is shared, so no `quit`, `close` or `unsubscribe`, and a
    /// session starts with the host's environment (`terminal`), never this Mac's.
    private func fromPane(_ frame: ServerWire.Frame, _ p: Pane) {
        switch frame.kind {
        case .input:
            if online { send(ServerWire.frame(.input, frame.payload)) }
        case .output:
            p.close()
        case .json:
            guard let m = ServerWire.parseJSON(frame.payload) else { return p.close() }
            let session = (m["session"] as? String).flatMap(UUID.init(uuidString:))
            let id = m["id"] ?? NSNull()
            func refuse(_ error: String) { p.send(ServerWire.json(["t": "error", "id": id, "error": error]), output: false) }
            switch m["t"] as? String {
            case "hello":
                p.send(ServerWire.json(["t": "hello", "id": id, "version": ServerWire.version, "server": "relay"]), output: false)
            case "attach":
                guard let session else { return refuse("no session") }
                p.attached.insert(session)
                p.attachIds[session] = id
                if !online { tell(p, session) }
                forward(m, id: id, from: p)
            case "detach":
                guard let session else { return refuse("no session") }
                p.forget(session)
                if panes.values.contains(where: { $0.attached.contains(session) }) {
                    p.send(ServerWire.json(["t": "detached", "id": id]), output: false)
                } else {
                    forward(m, id: id, from: p)
                }
            case "resize":
                forward(m, id: id, from: p, resizes: session)
            case "spawn" where m["terminal"] is [String: Any] && m["path"] == nil:
                forward(m, id: id, from: p)
            default:
                refuse("not for a host's panes")
            }
        }
    }

    private func forward(_ m: [String: Any], id original: Any, from p: Pane, resizes: UUID? = nil) {
        let pane = ObjectIdentifier(p)
        if !online, let resizes, let old = requests.first(where: { !$0.value.sent && $0.value.pane == pane && $0.value.resizes == resizes }) {
            var out = m
            out["id"] = old.key
            requests[old.key]?.data = ServerWire.json(out)
            requests[old.key]?.id = original
            return
        }
        let id = nextId()
        var out = m
        out["id"] = id
        let data = ServerWire.json(out)
        requests[id] = Request(pane: pane, id: original, data: data, sent: online, resizes: resizes)
        if online { send(data) }
    }

    /// A pane closed: the host stops sending what no other pane shows.
    private func gone(_ p: Pane) {
        let mine = ObjectIdentifier(p)
        guard panes.removeValue(forKey: mine) != nil else { return }
        requests = requests.filter { $0.value.pane != mine }
        guard online else { return }
        for session in p.attached where !panes.values.contains(where: { $0.attached.contains(session) }) {
            send(ServerWire.json(["t": "detach", "session": session.uuidString, "id": nextId()]))
        }
    }

    /// One pane's connection: non-blocking both ways (a busy pane must not stall the host's others).
    final class Pane {
        private let socket: SourceFD
        private let queue: DispatchQueue
        private let maxQueued: Int
        private var decoder = ServerWire.Decoder()
        private var readSource: DispatchSourceRead?
        private var writeSource: DispatchSourceWrite?
        /// Unsent frames from `head` on; `written` bytes of the first are out already.
        private var frames: [(data: Data, output: Bool)] = []
        private var head = 0
        private var written = 0
        private var queued = 0
        private var open = true
        /// Sessions it asked to attach to, and those the host confirmed (re-attached after a drop).
        var attached: Set<UUID> = []
        var confirmed: Set<UUID> = []
        var attachIds: [UUID: Any] = [:]
        var onFrame: (ServerWire.Frame) -> Void = { _ in }
        var onClose: () -> Void = {}

        init(fd: Int32, queue: DispatchQueue, maxQueued: Int) {
            socket = SourceFD(fd)
            self.queue = queue
            self.maxQueued = maxQueued
        }

        func start() {
            let r = DispatchSource.makeReadSource(fileDescriptor: socket.fd, queue: queue)
            r.setEventHandler { [weak self] in self?.readAvailable() }
            socket.watch(r)
            r.resume()
            readSource = r
        }

        func forget(_ session: UUID) {
            attached.remove(session)
            confirmed.remove(session)
            attachIds[session] = nil
        }

        private func readAvailable() {
            var buffer = [UInt8](repeating: 0, count: 65536)
            while open {
                let n = read(socket.fd, &buffer, buffer.count)
                if n > 0 {
                    guard let frames = try? decoder.feed(Data(buffer[0..<n])) else { return close() }
                    for f in frames where open { onFrame(f) }
                    continue
                }
                if n < 0, errno == EAGAIN || errno == EINTR { return }
                return close()
            }
        }

        /// True when it fell behind: its waiting output was dropped.
        @discardableResult
        func send(_ data: Data, output: Bool) -> Bool {
            guard open else { return false }
            frames.append((data, output))
            queued += data.count
            flush()
            guard output, queued > maxQueued else { return false }
            frames = frames[head...].enumerated().filter { $0.offset == 0 && written > 0 || !$0.element.output }.map(\.element)
            head = 0
            queued = frames.reduce(0) { $0 + $1.data.count }
            return true
        }

        private func flush() {
            while open, head < frames.count {
                let frame = frames[head].data
                let n = frame.withUnsafeBytes { write(socket.fd, $0.baseAddress! + written, $0.count - written) }
                if n > 0 {
                    written += n
                    guard written == frame.count else { continue }
                    written = 0
                    queued -= frame.count
                    head += 1
                    if head == frames.count {
                        frames.removeAll(keepingCapacity: true)
                        head = 0
                    } else if head >= 256 {
                        frames.removeFirst(head)
                        head = 0
                    }
                    continue
                }
                if n < 0, errno == EINTR { continue }
                if n < 0, errno == EAGAIN {
                    guard writeSource == nil else { return }
                    let w = DispatchSource.makeWriteSource(fileDescriptor: socket.fd, queue: queue)
                    w.setEventHandler { [weak self] in self?.flush() }
                    socket.watch(w)
                    w.resume()
                    writeSource = w
                    return
                }
                return close()
            }
            writeSource?.cancel()
            writeSource = nil
        }

        func close() {
            guard open else { return }
            open = false
            readSource?.cancel()
            readSource = nil
            writeSource?.cancel()
            writeSource = nil
            socket.release()
            frames = []
            head = 0
            queued = 0
            onClose()
        }
    }
}
