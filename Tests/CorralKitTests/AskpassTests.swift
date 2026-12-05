import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// ssh's askpass: the app answers only an ssh it started itself, going where a password host says.
struct AskpassTests {
    /// Only ssh this app launched for the host is answered; `via` hosts never get askpass.
    @Test func whoGetsAsked() {
        let viaHost = RemoteHost(name: "t", target: "x", via: "cat", password: true)
        #expect(viaHost.askpassHost == nil && viaHost.askpassEnvironment(askpass: "/a", socket: "/s").isEmpty)
        let h = RemoteHost(name: "box", target: "deploy@203.0.113.9", password: true)
        #expect(h.askpassHost == h.id && h.askpassEnvironment(askpass: "/a", socket: "/s")["SSH_ASKPASS_REQUIRE"] == "force")
        AskpassPids.add(424242, host: h.id)
        #expect(AskpassPids.host(of: 424242) == h.id)
        AskpassPids.remove(424242)
        #expect(AskpassPids.host(of: 424242) == nil)
    }

    @Test func passwordHostsPinTheirSsh() {
        let h = RemoteHost(name: "box", target: "deploy@203.0.113.9", port: 2222, password: true)
        #expect(h.command.prefix(10).contains("/dev/null") && h.command.contains("StrictHostKeyChecking=yes"))
        #expect(h.binding == "deploy@203.0.113.9 2222")
        #expect(h.loginCommand.hasPrefix("ssh -F /dev/null "))
        #expect(RemoteHost(name: "k", target: "box").command.contains("BatchMode=yes"))
        #expect(RemoteHost.askpassAnswers("deploy@203.0.113.9's password: "))
        #expect(!RemoteHost.askpassAnswers("Enter passphrase for key '/k': "))
        #expect(!RemoteHost.askpassAnswers("Are you sure you want to continue connecting (yes/no/[fingerprint])? "))
    }

    /// Anything but an ssh child of the app (here: the test process itself) gets nothing.
    @Test func refusesWhatTheAppDidntStart() async throws {
        let path = NSTemporaryDirectory() + "ap-\(UInt32.random(in: 0...UInt32.max)).sock"
        let host = RemoteHost(name: "box", target: "deploy@203.0.113.9", password: true)
        let server = AskpassServer(path: path, hosts: { [host] }, password: { _ in "s3cret" })
        try server.start()
        defer { server.stop() }
        let status = await Task.detached {
            HostPasswords.askpass(arguments: ["deploy@203.0.113.9's password: "], environment: [RemoteHost.askpassSocketVariable: path])
        }.value
        #expect(status == 1)
        #expect(HostPasswords.askpass(arguments: [], environment: [:]) == nil)
    }
}
