@testable import CorralCore
import Foundation
import Testing

struct RemoteHostTests {
    /// The user's ssh as configured, never prompting, no pty; a target can't pass itself off as an option.
    @Test func sshCommand() {
        let h = RemoteHost(name: "box", target: "-oProxyCommand=evil")
        #expect(h.command.first == "/usr/bin/ssh")
        #expect(h.command.contains("BatchMode=yes") && h.command.contains("-T"))
        #expect(Array(h.command.suffix(3)) == ["--", "-oProxyCommand=evil", "~/.local/share/corral/bin/corral-server stdio"])
        #expect(RemoteHost(name: "t", target: "x", via: "exec corral-server stdio").command == ["/bin/sh", "-c", "exec corral-server stdio"])
    }

    @Test func whyAConnectionNeverStarted() {
        #expect(HostState.classify(status: 255, stderr: "git@box: Permission denied (publickey).\n") == .needsLogin("git@box: Permission denied (publickey)."))
        #expect(HostState.classify(status: 255, stderr: "Host key verification failed.\r\n") == .needsLogin("Host key verification failed."))
        if case .needsLogin = HostState.classify(status: 255, stderr: "@@@ WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED! @@@\nOffending key") {} else {
            Issue.record("changed host key")
        }
        #expect(HostState.classify(status: 127, stderr: "zsh:1: no such file or directory: /home/u/.local/share/corral/bin/corral-server") == .needsInstall)
        #expect(HostState.classify(status: 1, stderr: "bash: line 1: /home/u/.local/share/corral/bin/corral-server: No such file or directory") == .needsInstall)
        #expect(HostState.classify(status: 126, stderr: "sh: /home/u/.local/share/corral/bin/corral-server: Permission denied") == .needsInstall)
        #expect(HostState.classify(status: 2, stderr: "") == .offline("Corral's server didn't start on the host"))
        #expect(HostState.classify(status: 255, stderr: "ssh: connect to host box port 22: Connection refused\n") == .offline("ssh: connect to host box port 22: Connection refused"))
        #expect(HostState.classify(status: 255, stderr: "") == .offline("Connection closed"))
    }

    @Test func helloDescribesTheHost() {
        let info = HostInfo(hello: ["instance": "i1", "os": "linux", "home": "/home/u", "shell": "/bin/bash", "sessions": 2, "memory": 3.5])
        #expect(info?.os == "linux" && info?.sessions == 2 && info?.memory == 3.5)
        #expect(HostInfo(hello: ["os": "linux"]) == nil)
    }

    /// A pane that stops reading loses its waiting output (a snapshot follows), never replies or framing.
    @Test func aPaneFallingBehindDropsOutputOnly() throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { close(fds[1]) }
        _ = fcntl(fds[0], F_SETFL, fcntl(fds[0], F_GETFL) | O_NONBLOCK)
        let q = DispatchQueue(label: "pane")
        let pane = HostRelay.Pane(fd: fds[0], queue: q, maxQueued: 1 << 20)
        let chunk = ServerWire.output(session: UUID(), seq: 0, bytes: Data(repeating: 65, count: 64 << 10))
        let fell: Bool = q.sync {
            pane.send(ServerWire.json(["t": "attached", "id": 2]), output: false)
            var fell = false
            for _ in 0..<64 where !fell { fell = pane.send(chunk, output: true) }
            pane.send(ServerWire.json(["t": "resized", "id": 5]), output: false)
            return fell
        }
        #expect(fell)

        var decoder = ServerWire.Decoder()
        var frames: [ServerWire.Frame] = []
        var buffer = [UInt8](repeating: 0, count: 65536)
        let deadline = Date().addingTimeInterval(5)
        while !frames.contains(where: { $0.kind == .json && ServerWire.parseJSON($0.payload)?["id"] as? Int == 5 }), Date() < deadline {
            let n = read(fds[1], &buffer, buffer.count)
            guard n > 0 else { break }
            frames += try decoder.feed(Data(buffer[0..<n]))
        }
        let ids = frames.filter { $0.kind == .json }.compactMap { ServerWire.parseJSON($0.payload)?["id"] as? Int }
        #expect(ids == [2, 5])
        #expect(frames.filter { $0.kind == .output }.count < 20)
        q.sync { pane.close() }
    }
}
