import CorralCore
import Foundation
import Testing

/// Whether a Linux host's logout ends a server's sessions: logind's config as logind reads it.
struct LogindTests {
    func root(_ files: [String: String]) throws -> String {
        let r = NSTemporaryDirectory() + "logind-\(UUID().uuidString)/"
        for (path, text) in files {
            let url = URL(fileURLWithPath: r + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        return r
    }

    @Test func dropInsWinAndRootIsSpared() throws {
        #expect(Logind.config(root: try root([:])) == Logind.Config())
        let r = try root([
            "etc/systemd/logind.conf": "[Login]\n#KillUserProcesses=no\nKillUserProcesses=no\n",
            "etc/systemd/logind.conf.d/50-kill.conf": "[Login]\nKillUserProcesses=yes\n",
            "var/lib/systemd/linger/dev": "",
        ])
        let c = Logind.config(root: r)
        #expect(c.killUserProcesses)
        #expect(Logind.killsAtLogout(c, user: "dev") && !Logind.killsAtLogout(c, user: "root"))
        #expect(Logind.lingers("dev", root: r) && !Logind.lingers("other", root: r))
        var only = c
        only.onlyUsers = ["ci"]
        #expect(!Logind.killsAtLogout(only, user: "dev"))
        // Other sections don't count.
        #expect(!Logind.config(root: try root(["etc/systemd/logind.conf": "[Other]\nKillUserProcesses=yes\n"])).killUserProcesses)
    }
}
