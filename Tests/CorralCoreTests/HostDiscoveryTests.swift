@testable import CorralCore
import Foundation
import Testing

struct HostDiscoveryTests {
    @Test func sshConfigHosts() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("hd-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let ssh = home.appendingPathComponent(".ssh")
        try FileManager.default.createDirectory(at: ssh.appendingPathComponent("config.d"), withIntermediateDirectories: true)
        try """
            # comment
            Include config.d/*
            Host box box-alias
              HostName 10.0.0.2
            Host=build
            Host = "quoted"
            Host =glued ""
            Host *.internal !secret web-? *
            Match host foo
            host lower # trailing comment
            Host box
            """.write(to: ssh.appendingPathComponent("config"), atomically: true, encoding: .utf8)
        try "Host included\n".write(to: ssh.appendingPathComponent("config.d/work"), atomically: true, encoding: .utf8)
        // Includes that loop are read once.
        try "Include ~/.ssh/config\nHost looped\n".write(to: ssh.appendingPathComponent("config.d/loop"), atomically: true, encoding: .utf8)
        let hosts = HostDiscovery.sshConfigHosts(at: ssh.appendingPathComponent("config").path, home: home.path)
        #expect(hosts == ["looped", "included", "box", "box-alias", "build", "quoted", "glued", "lower"])
        #expect(HostDiscovery.sshConfigHosts(at: ssh.appendingPathComponent("missing").path, home: home.path).isEmpty)
    }

    @Test func tailscalePeers() {
        let json = """
            {"Self": {"HostName": "this-mac"},
             "Peer": {
               "a": {"HostName": "phone", "DNSName": "phone.tail.ts.net.", "OS": "iOS", "Online": true},
               "b": {"HostName": "zeta", "DNSName": "zeta.tail.ts.net.", "OS": "linux", "Online": true},
               "c": {"HostName": "Alpha", "DNSName": "", "OS": "macOS", "Online": false},
               "d": {"HostName": "beta", "DNSName": "beta.tail.ts.net.", "OS": "macOS", "Online": true}}}
            """
        let peers = HostDiscovery.tailscalePeers(Data(json.utf8))
        #expect(peers.map(\.name) == ["beta", "zeta", "Alpha"])
        #expect(peers.map(\.target) == ["beta.tail.ts.net", "zeta.tail.ts.net", "Alpha"])
        #expect(peers.last?.online == false)
        #expect(HostDiscovery.tailscalePeers(Data("not json".utf8)).isEmpty)
    }

    /// ssh needs the agent the user's rc files point at, not launchd's; one from a cache of an
    /// earlier boot that's gone isn't used.
    @Test func agentSocketFromTheLoginShell() throws {
        let path = NSTemporaryDirectory() + "hd-\(UInt32.random(in: 0...UInt32.max)).sock"
        let (fd, bound) = try UnixSocket.listen(at: path)
        defer { close(fd); UnixSocket.remove(path, bound) }
        let process = ["SSH_AUTH_SOCK": "/private/tmp/com.apple.launchd.x/Listeners"]
        #expect(ShellEnvironment.value("SSH_AUTH_SOCK", process: process, shell: ["SSH_AUTH_SOCK": path]) == path)
        #expect(ShellEnvironment.value("SSH_AUTH_SOCK", process: process, shell: ["SSH_AUTH_SOCK": "/gone.sock"]) == process["SSH_AUTH_SOCK"])
        #expect(ShellEnvironment.value("SSH_AUTH_SOCK", process: process, shell: [:]) == process["SSH_AUTH_SOCK"])
    }

    @Test func savedHosts() throws {
        var settings = AppSettings()
        settings.hosts = [RemoteHost(name: "box", target: "u@box")]
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.hosts == settings.hosts)
        #expect(try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).hosts.isEmpty)
    }
}
