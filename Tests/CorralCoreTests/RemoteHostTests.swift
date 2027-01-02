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
        #expect(RemoteHost(name: "t", target: "x", via: "exec into box \"$@\"").command
            == ["/bin/sh", "-c", "exec into box \"$@\"", "corral", "sh", "-c", "exec ~/.local/share/corral/bin/corral-server stdio"])
    }

    /// One-shot commands run under sh whatever the login shell; `via` gets them as arguments, never as its own text.
    @Test func commandsOnTheHost() {
        let h = RemoteHost(name: "box", target: "box")
        #expect(Array(h.command(running: "uname -sm; echo 'a b'").suffix(3)) == ["--", "box", "sh -c 'uname -sm; echo '\\''a b'\\'''"])
        #expect(h.command.contains("ControlMaster=no"))
        #expect(RemoteHost(name: "t", target: "x", via: "v").command(running: "uname") == ["/bin/sh", "-c", "v", "corral", "sh", "-c", "uname"])
    }

    @Test func whatAProbeFinds() {
        let linux = HostInstaller.parse(Data("Welcome!\ncorral-probe\nLinux\nx86_64\n0\n".utf8))
        #expect(linux == HostInstaller.Probe(os: "linux", arch: "x86_64", installed: nil) && linux?.platform == "linux-x86_64")
        #expect(HostInstaller.parse(Data("corral-probe\nLinux\nriscv64\n0\n".utf8))?.supported == false)
        let mac = HostInstaller.parse(Data("corral-probe\nDarwin\narm64\n1\n{\"build\":3,\"version\":\"0.3\"}".utf8))
        #expect(mac?.installed == InstallManifest(build: 3, version: "0.3") && mac?.supported == true)
        // A shell running under Rosetta still says x86_64.
        #expect(HostInstaller.parse(Data("corral-probe\nDarwin\nx86_64\n1\n".utf8))?.supported == true)
        #expect(HostInstaller.parse(Data("corral-probe\nDarwin\nx86_64\n0\n".utf8))?.supported == false)
        #expect(HostInstaller.parse(Data("zsh: command not found: uname\n".utf8)) == nil)
        #expect(mac?.platform == "darwin-arm64")
        #expect(HostInstaller.parse(Data("corral-probe\nLinux\naarch64\n0\n".utf8))?.platform == "linux-aarch64")
    }

    /// An install's bin/VERSION, or the app bundle's Info.plist.
    @Test func whatAServerCameWith() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rht-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let install = root.appendingPathComponent("install"), app = root.appendingPathComponent("Corral.app/Contents")
        for dir in [install.appendingPathComponent("bin"), app.appendingPathComponent("MacOS")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try JSONEncoder().encode(InstallManifest(build: 5, version: "0.5")).write(to: install.appendingPathComponent("bin/VERSION"))
        try (["CFBundleVersion": "28", "CFBundleShortVersionString": "0.2.11"] as NSDictionary).write(to: app.appendingPathComponent("Info.plist"))
        #expect(InstallManifest.near(binary: install.appendingPathComponent("bin/corral-server")) == InstallManifest(build: 5, version: "0.5"))
        #expect(InstallManifest.near(binary: app.appendingPathComponent("MacOS/corral-server")) == InstallManifest(build: 28, version: "0.2.11"))
        #expect(InstallManifest.near(binary: root.appendingPathComponent("corral-server")) == nil)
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
        let info = HostInfo(hello: ["instance": "i1", "os": "linux", "home": "/home/u", "shell": "/bin/bash", "sessions": 2, "memory": 3.5,
                                    "build": 28, "app": "0.2.11"])
        #expect(info?.os == "linux" && info?.sessions == 2 && info?.memory == 3.5 && info?.build == 28 && info?.app == "0.2.11")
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
