import AppKit
import CorralCore
@testable import CorralKit
import Testing

/// Settings › Servers: adding, where each host stands, and the install, login and remove flows.
@MainActor
@Suite(.serialized)
struct ServersPaneTests {

    @Test func whereEachServerStands() throws {
        let mac = try #require(HostInfo(hello: ["instance": "i", "os": "darwin", "sessions": 2]))
        #expect(ServersPane.status(.connected(mac)) == "Connected · macOS · 2 sessions")
        #expect(ServersPane.status(.connected(mac), sessions: 1) == "Connected · macOS · 1 session")
        #expect(ServersPane.status(.offline("Connection refused")) == "Offline: Connection refused. Trying again.")
        #expect(ServersPane.status(.needsLogin("Permission denied (publickey).")) == "SSH needs you to log in: Permission denied (publickey).")
        #expect(ServersPane.status(.needsInstall, installing: true) == "Installing Corral's server…")
        let host = RemoteHost(name: "mini", target: "mini")
        #expect(ServersPane.action(.needsLogin("x"), host: host) == .logIn)
        #expect(ServersPane.action(.needsLogin("x"), host: RemoteHost(name: "t", target: "t", via: "cat")) == nil)
        #expect(ServersPane.action(.needsUpdate(nil), host: host) == .update)
        #expect(ServersPane.action(.connecting, host: host) == nil)
        #expect(ServersPane.retries(.offline("x")) && !ServersPane.retries(.needsInstall))
        #expect(ServersPane.name(for: "ssh://me@box.local:2222") == "box.local")
        #expect(ServersPane.name(for: "me@[fe80::1]:22") == "fe80::1")
        #expect(ServersPane.name(for: "mini") == "mini")
        #expect(ServersPane.isTarget("me@box.local") && ServersPane.isTarget("ssh://me@[fe80::1%en0]:22"))
        for bad in ["", "-oProxyCommand=x", "box\u{15}rm", "a b", "$(x)", "box'", "box;ls"] { #expect(!ServersPane.isTarget(bad), "\(bad)") }
    }

    /// Hosts not saved yet, with an ssh-safe address; peers sharing a name are told apart by address.
    @Test(.ownsGlobals) func offersOnlyPlainNewHosts() async {
        let f = Fixture()
        defer { f.cleanup() }
        Presenter.alert = { _, _, done in done(.alertFirstButtonReturn) }
        f.manager.setHosts([RemoteHost(name: "saved", target: "saved")])
        let pane = ServersPane(manager: f.manager)
        pane.discover = { [
            .init(name: "mini", target: "mini.a.ts.net", source: .tailscale),
            .init(name: "mini", target: "mini.b.ts.net", source: .tailscale),
            .init(name: "odd", target: "odd\u{15}; x", source: .tailscale),
            .init(name: "saved", target: "saved", source: .sshConfig),
            .init(name: "box", target: "box", source: .sshConfig),
        ] }
        pane.loadSuggestions()
        #expect(await eventually { pane.suggestions.count == 5 })
        #expect(pane.addField.objectValues as? [String] == ["mini.a.ts.net · Tailscale", "mini.b.ts.net · Tailscale", "box"])
        pane.addField.stringValue = "mini.b.ts.net · Tailscale"
        pane.addClicked(nil)
        #expect(f.manager.workspace.settings.hosts.last.map { [$0.name, $0.target] } == ["mini", "mini.b.ts.net"])
    }

    @Test(.ownsGlobals) func addInstallLogInRemove() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let pane = ServersPane(manager: f.manager)
        var states: [UUID: HostState] = [:]
        var asked: [String] = []
        var answer = NSApplication.ModalResponse.alertFirstButtonReturn
        Presenter.alert = { a, _, done in asked.append(a.messageText); done(answer) }
        pane.state = { states[$0] ?? .connecting }
        let tail = HostDiscovery.Suggestion(name: "mini", target: "mini.tail.ts.net", source: .tailscale)
        pane.discover = { [tail] }
        pane.loadSuggestions()
        #expect(await eventually { pane.suggestions == [tail] })
        #expect(pane.list.rows == [pane.emptyRow])
        #expect(pane.addField.objectValues as? [String] == ["mini · Tailscale"])

        // A suggestion keeps its name and full address; once saved it's no longer offered.
        pane.addField.stringValue = "mini · Tailscale"
        pane.addClicked(nil)
        let host = try #require(f.manager.workspace.settings.hosts.first)
        #expect(host.name == "mini" && host.target == "mini.tail.ts.net")
        pane.refresh()
        let row = try #require(pane.rows[host.id])
        #expect(pane.list.rows == [row.row] && row.row.caption == "mini.tail.ts.net · Connecting…")
        #expect(row.action.isHidden && row.retry.isHidden)
        #expect(pane.addField.numberOfItems == 0 && pane.addField.stringValue.isEmpty && asked == ["Add a server"])
        asked = []

        pane.addField.stringValue = "mini.tail.ts.net"
        pane.addClicked(nil)
        pane.addField.stringValue = "-oProxyCommand=x"
        pane.addClicked(nil)
        #expect(asked == ["Add a server", "mini.tail.ts.net is already a server", "Add a server", "Couldn't save the server"])
        #expect(f.manager.workspace.settings.hosts.count == 1)

        // Install: what the host is, then the question, then the copy.
        states[host.id] = .needsInstall
        pane.refresh()
        #expect(row.action.title == "Install" && !row.action.isHidden && row.retry.isHidden)
        var installed: [String] = []
        pane.probe = { _ in .success(.init(os: "darwin", arch: "arm64", installed: nil)) }
        pane.install = { h, _ in installed.append(h.target); return .success(()) }
        asked = []
        pane.actionClicked(row.action)
        #expect(pane.installing == [host.id] && row.row.caption.hasSuffix("Installing Corral's server…") && row.action.isHidden)
        #expect(await eventually { pane.installing.isEmpty })
        #expect(asked == ["Install Corral's server on mini?"] && installed == ["mini.tail.ts.net"])

        // A host it can't run on: told why, nothing sent.
        pane.probe = { _ in .success(.init(os: "freebsd", arch: "amd64", installed: nil)) }
        asked = []
        pane.actionClicked(row.action)
        #expect(await eventually { pane.installing.isEmpty })
        #expect(asked == ["Couldn't install Corral's server on mini"] && installed.count == 1)

        // Log In: ssh in a terminal session, where the user can answer it.
        states[host.id] = .needsLogin("Permission denied (publickey).")
        pane.refresh()
        #expect(row.action.title == "Log In" && !row.retry.isHidden)
        pane.actionClicked(row.action)
        let login = try #require(f.selected)
        #expect(f.manager.workspace.sessions[login]?.customName == "Log in to mini")
        #expect(f.terminal(login)?.launch.initialInput == "ssh -- " + shellQuote("mini.tail.ts.net"))
        #expect(pane.form == nil)

        // Remove asks first; Uninstall keeps the host when it fails.
        var uninstalled: [String] = []
        pane.uninstall = { host in uninstalled.append(host.target); return .failure(.failed("no route")) }
        answer = .alertThirdButtonReturn
        pane.removeClicked(row.remove)
        #expect(f.manager.workspace.settings.hosts.count == 1 && uninstalled.isEmpty)
        answer = .alertSecondButtonReturn
        pane.removeClicked(row.remove)
        #expect(await eventually { !uninstalled.isEmpty && pane.installing.isEmpty })
        #expect(f.manager.workspace.settings.hosts.count == 1)
        answer = .alertFirstButtonReturn
        pane.removeClicked(row.remove)
        #expect(f.manager.workspace.settings.hosts.isEmpty)
        pane.refresh()
        #expect(pane.list.rows == [pane.emptyRow] && pane.rows.isEmpty)
        #expect(pane.addField.objectValues as? [String] == ["mini · Tailscale"])

        // Removed while the host answers: nothing asked, nothing sent.
        pane.addField.stringValue = "me@box"
        pane.addClicked(nil)
        let box = try #require(f.manager.workspace.settings.hosts.first)
        #expect(box.name == "box")
        states[box.id] = .needsInstall
        pane.refresh()
        pane.probe = { _ in
            f.manager.setHosts([])
            return .success(.init(os: "darwin", arch: "arm64", installed: nil))
        }
        asked = []
        let boxRow = try #require(pane.rows[box.id])
        pane.actionClicked(boxRow.action)
        #expect(await eventually { pane.installing.isEmpty })
        #expect(asked.isEmpty && installed.count == 1)
    }

    /// The sheet sets the key and port; Edit takes them off again.
    @Test(.ownsGlobals) func keyAndPort() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let ssh = f.dir.appendingPathComponent("ssh")
        try FileManager.default.createDirectory(at: ssh, withIntermediateDirectories: true)
        try Data("-----BEGIN OPENSSH PRIVATE KEY-----\nx\n".utf8).write(to: ssh.appendingPathComponent("server.pem"))
        try Data("ssh-ed25519 AAAA x\n".utf8).write(to: ssh.appendingPathComponent("server.pem.pub"))
        try Data("Host x\n".utf8).write(to: ssh.appendingPathComponent("config"))
        let key = ssh.appendingPathComponent("server.pem").path
        #expect(HostDiscovery.privateKeys(in: ssh.path) == [key])

        let pane = ServersPane(manager: f.manager)
        pane.sshDir = ssh.path
        var fill: (HostForm) -> Void = { _ in }
        Presenter.alert = { _, _, done in
            if let form = pane.form { fill(form) }
            done(.alertFirstButtonReturn)
        }
        fill = { form in
            form.port.stringValue = "2222"
            form.auth.selectItem(at: HostForm.Auth.key.rawValue)
            form.key.selectItem(at: form.key.itemArray.firstIndex { $0.representedObject as? String == key } ?? 0)
        }
        pane.addField.stringValue = "root@203.0.113.7"
        pane.addClicked(nil)
        let host = try #require(f.manager.workspace.settings.hosts.first)
        #expect(host.name == "203.0.113.7" && host.identityFile == key && host.port == 2222)
        #expect(host.command.suffix(9) == ["-i", key, "-o", "IdentitiesOnly=yes", "-p", "2222", "--", "root@203.0.113.7",
                                           RemoteHost.remoteServer + " stdio"])
        #expect(host.loginCommand == "ssh -i \(shellQuote(key)) -o IdentitiesOnly=yes -p 2222 -- \(shellQuote("root@203.0.113.7"))")

        pane.refresh()
        fill = { form in
            #expect(form.key.selectedItem?.representedObject as? String == key && form.port.stringValue == "2222")
            #expect(form.chosenAuth == .key && form.user.stringValue == "root" && form.hostname.stringValue == "203.0.113.7")
            form.port.stringValue = ""
            form.auth.selectItem(at: HostForm.Auth.ssh.rawValue)
            form.name.stringValue = "Build box"
        }
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        let edited = try #require(f.manager.workspace.settings.hosts.first)
        #expect(edited.id == host.id && edited.name == "Build box" && edited.identityFile == nil && edited.port == nil)
        #expect(!edited.reaches(like: host) && edited.reaches(like: RemoteHost(id: host.id, name: "x", target: host.target)))
        #expect(edited.phoneReach == .tailnet)

        // iPhones from more networks take Touch ID; refused, nothing changes. Narrowing doesn't ask.
        var asked: [String] = [], allow = false
        pane.authenticate = { reason, done in asked.append(reason); done(allow) }
        fill = { form in form.phones.selectItem(at: PhoneReach.allCases.firstIndex(of: .anywhere)!) }
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        #expect(asked == ["let iPhones reach Build box from any network"] && f.manager.workspace.settings.hosts.first?.phoneReach == .tailnet)
        allow = true
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        #expect(f.manager.workspace.settings.hosts.first?.phoneReach == .anywhere)
        fill = { form in form.phones.selectItem(at: PhoneReach.allCases.firstIndex(of: .lan)!) }
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        #expect(asked.count == 2 && f.manager.workspace.settings.hosts.first?.phoneReach == .lan)
    }

    /// A password goes to the store (never the Keychain in tests), and ssh asks for it through the app.
    @Test func passwordSignIn() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let pane = ServersPane(manager: f.manager)
        var fill: (HostForm) -> Void = { form in
            form.user.stringValue = "deploy"
            form.auth.selectItem(at: HostForm.Auth.password.rawValue)
        }
        var alerts: [String] = []
        Presenter.alert = { a, _, done in
            alerts.append(a.messageText)
            if let form = pane.form { fill(form) }
            done(.alertFirstButtonReturn)
        }
        pane.addField.stringValue = "203.0.113.9"
        pane.addClicked(nil)
        // No password typed: not saved.
        #expect(f.manager.workspace.settings.hosts.isEmpty && alerts.last == "Couldn't save the server")
        fill = { form in
            form.user.stringValue = "deploy"
            form.auth.selectItem(at: HostForm.Auth.password.rawValue)
            form.password.stringValue = "s3cret"
        }
        pane.addClicked(nil)
        let host = try #require(f.manager.workspace.settings.hosts.first)
        #expect(host.target == "deploy@203.0.113.9" && host.usesPassword && pane.passwords.has(host))
        #expect(host.command.contains("BatchMode=no") && !host.command.contains("BatchMode=yes"))
        let env = f.manager.hosts.environment(for: host)
        #expect(f.manager.hosts.askpass == nil || env["SSH_ASKPASS_REQUIRE"] == "force")
        pane.refresh()
        // Editing keeps it without retyping; switching away drops it.
        fill = { form in #expect(form.chosenAuth == .password && form.password.stringValue.isEmpty) }
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        #expect(pane.passwords.has(host))
        // Another address: typed again, else not saved.
        var alerts2 = 0
        fill = { form in form.port.stringValue = "2200" }
        let before = alerts.count
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        alerts2 = alerts.count - before
        #expect(alerts2 == 2 && alerts.last == "Couldn't save the server" && f.manager.workspace.settings.hosts.first?.port == nil)
        fill = { form in form.auth.selectItem(at: HostForm.Auth.ssh.rawValue) }
        pane.editClicked(try #require(pane.rows[host.id]).edit)
        #expect(!pane.passwords.has(host) && f.manager.workspace.settings.hosts.first?.usesPassword == false)
    }

    /// The window shows the page and follows host changes.
    @Test func settingsHasTheServersPage() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let w = SettingsWindowController(manager: f.manager)
        #expect(w.pages[.servers] === w.servers.page)
        f.manager.setHosts([RemoteHost(name: "box", target: "me@box")])
        let id = try #require(f.manager.workspace.settings.hosts.first?.id)
        #expect(w.servers.rows[id]?.row.caption == "me@box · Not connected.")
    }
}

extension ServersPaneTests {
    /// Switching how ssh signs in never grows the form past what the alert laid out.
    @Test func hostFormKeepsItsSize() {
        let form = HostForm(host: RemoteHost(name: "box", target: "box"), keys: ["/k/id_ed25519"], hasPassword: false)
        let size = form.view.frame.size
        for auth in [HostForm.Auth.key, .password, .ssh, .key] {
            form.auth.selectItem(at: auth.rawValue)
            form.authChosen(form.auth)
            form.view.layoutSubtreeIfNeeded()
            #expect(form.view.frame.size == size)
            #expect(form.view.subviews.allSatisfy { $0.frame.minY >= -0.5 && $0.frame.maxY <= size.height + 0.5 }, "\(auth)")
        }
    }
}
