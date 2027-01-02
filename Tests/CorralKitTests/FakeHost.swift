@testable import CorralCore
import Foundation

/// A host that speaks just enough of the wire for `HostConnection`: says hello, answers everything, and
/// leaves without an answer at the first `close`, or for good at `quit` (its next connection then says the
/// current version and features, as an updated server would).
struct FakeHost {
    let host: RemoteHost
    private let log: URL

    init(in dir: URL, version: Int = ServerWire.version, features: [String] = RemoteHost.serverFeatures) throws {
        let dir = dir.appendingPathComponent("fake-host-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appendingPathComponent("host.py")
        log = dir.appendingPathComponent("log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        try #"""
        import json, struct, sys
        log, marker, old, current = sys.argv[1], bytes.fromhex(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
        def got(t): return open(log).read().split().count(t)
        def send(m):
            body = json.dumps(m).encode()
            sys.stdout.buffer.write(struct.pack(">IB", len(body) + 1, 1) + body)
            sys.stdout.buffer.flush()
        sys.stdout.buffer.write(marker)
        sys.stdout.buffer.flush()
        while True:
            head = sys.stdin.buffer.read(5)
            if len(head) < 5: break
            m = json.loads(sys.stdin.buffer.read(struct.unpack(">IB", head)[0] - 1))
            with open(log, "a") as f: f.write(m["t"] + "\n")
            if m["t"] == "close" and got("close") == 1: break
            if m["t"] == "bot-home" and got("bot-home") == 1: break
            r = {"t": m["t"], "id": m.get("id")}
            if m["t"] == "bot-home":
                r.update(path="/fake/home", files={"SOUL.md": "", "MEMORY.md": "", **m.get("put", {})}, hooks=True)
            if m["t"] == "hello":
                r.update(version=current if got("quit") else old, instance="i%d" % got("quit"), features=sys.argv[6 if got("quit") else 5].split(","), sessions=0)
            send(r)
            if m["t"] == "quit": break
        """#.write(to: script, atomically: true, encoding: .utf8)
        let marker = ServerWire.stdioMarker.map { String(format: "%02x", $0) }.joined()
        host = RemoteHost(name: "fake", target: "fake", via: "exec /usr/bin/python3 "
            + [script.path, log.path, marker, "\(version)", "\(ServerWire.version)", features.joined(separator: ","),
               RemoteHost.serverFeatures.joined(separator: ",")].map(shellQuote).joined(separator: " "))
    }

    /// Messages of kind `t` it received so far.
    func got(_ t: String) -> Int {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").filter { $0 == t }.count
    }
}
