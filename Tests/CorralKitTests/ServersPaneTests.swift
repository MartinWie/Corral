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
        #expect(ServersPane.status(.offline("Connection refused")) == "Offline. Connection refused. Corral tries again.")
        #expect(ServersPane.status(.needsLogin("Permission denied (publickey).")) == "SSH needs you to log in: Permission denied (publickey).")
        #expect(ServersPane.status(.needsInstall, installing: true) == "Installing Corral's server…")
        let host = RemoteHost(name: "mini", target: "mini")
        #expect(ServersPane.action(.needsLogin("x"), host: host) == .logIn)
        #expect(ServersPane.action(.needsLogin("x"), host: RemoteHost(name: "t", target: "t", via: "cat")) == nil)
        #expect(ServersPane.action(.needsUpdate(nil), host: host) == .update)
        #expect(ServersPane.action(.connecting, host: host) == nil)
        #expect(ServersPane.retries(.offline("x")) && ServersPane.retries(.needsUpdate(nil)) && !ServersPane.retries(.needsInstall))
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
        #expect(pane.addField.items == ["mini.a.ts.net · Tailscale", "mini.b.ts.net · Tailscale", "box"])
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
        #expect(pane.addField.items == ["mini · Tailscale"])

        // A suggestion keeps its name and full address; once saved it's no longer offered.
        pane.addField.stringValue = "mini · Tailscale"
        pane.addClicked(nil)
        let host = try #require(f.manager.workspace.settings.hosts.first)
        #expect(host.name == "mini" && host.target == "mini.tail.ts.net")
        pane.refresh()
        let row = try #require(pane.rows[host.id])
        #expect(pane.list.rows == [row.row] && row.row.caption == "mini.tail.ts.net · Connecting…")
        #expect(row.action.isHidden && row.retry.isHidden)
        #expect(pane.addField.items.isEmpty && pane.addField.stringValue.isEmpty && asked == ["Add a server"])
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
        #expect(pane.asking == [host.id] && row.row.caption.hasSuffix("Installing Corral's server…") && row.action.isHidden)
        #expect(await eventually { pane.asking.isEmpty })
        #expect(asked == ["Install Corral's server on mini?"] && installed == ["mini.tail.ts.net"])

        // A host it can't run on: told why, nothing sent.
        pane.probe = { _ in .success(.init(os: "freebsd", arch: "amd64", installed: nil)) }
        asked = []
        pane.actionClicked(row.action)
        #expect(await eventually { pane.asking.isEmpty })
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
        #expect(await eventually { !uninstalled.isEmpty && pane.asking.isEmpty })
        #expect(f.manager.workspace.settings.hosts.count == 1)
        answer = .alertFirstButtonReturn
        pane.removeClicked(row.remove)
        #expect(f.manager.workspace.settings.hosts.isEmpty)
        pane.refresh()
        #expect(pane.list.rows == [pane.emptyRow] && pane.rows.isEmpty)
        #expect(pane.addField.items == ["mini · Tailscale"])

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
        #expect(await eventually { pane.asking.isEmpty })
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
    @Test(.ownsGlobals) func passwordSignIn() throws {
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

    /// A choice in Edit: what the server says, changed only when saved differently.
    @Test(.ownsGlobals) func startAfterARestart() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let pane = ServersPane(manager: f.manager)
        let mini = RemoteHost(name: "mini", target: "mini"), box = RemoteHost(name: "box", target: "box")
        var said = [mini.id: Autostart.Status(), box.id: Autostart.Status(needsLinger: true)]
        var states: [UUID: HostState] = [:], sent: [String] = [], asked: [NSAlert] = [], lingered = 0
        var answer = NSApplication.ModalResponse.alertSecondButtonReturn
        var choose: NSControl.StateValue?, offered: (on: Bool, enabled: Bool, note: String)?
        Presenter.alert = { a, _, done in
            guard let form = pane.form else { asked.append(a); return done(answer) }
            offered = (form.startBox.state == .on, form.startBox.isEnabled, form.startNote.stringValue)
            if let choose { form.startBox.state = choose }
            done(.alertFirstButtonReturn)
        }
        pane.state = { states[$0] ?? .connecting }
        pane.startup = { id, on, reply in
            sent.append("\(id == mini.id ? "mini" : "box") \(on.map(String.init) ?? "?")")
            if let on { said[id]?.on = on }
            reply(said[id]?.wire)
        }
        pane.keepRunning = { _ in
            lingered += 1
            guard lingered > 1 else { return .failure(.failed("Access denied")) }
            said[box.id]?.needsLinger = false
            return .success(())
        }
        f.manager.setHosts([mini, box])
        pane.refresh()
        let (m, b) = (try #require(pane.rows[mini.id]), try #require(pane.rows[box.id]))
        /// Edit, saved with the box as it is (nil) or set.
        func edit(_ r: ServersPane.HostRow, _ on: NSControl.StateValue? = nil) { choose = on; pane.editClicked(r.edit) }
        func on(_ h: RemoteHost) -> Bool? { pane.starts[h.id]?.status?.on }
        edit(m)
        #expect(sent.isEmpty && offered?.enabled == false && offered?.note == "You can change this while the server is connected.")
        func info(_ os: String, _ instance: String = "i") throws -> HostState { .connected(try #require(HostInfo(hello: ["instance": instance, "os": os]))) }
        states = [mini.id: try info("darwin"), box.id: try info("linux")]
        pane.refresh()
        pane.refresh()
        #expect(pane.list.rows == [m.row, b.row] && sent == ["mini ?", "box ?"])
        edit(b)
        #expect(offered?.on == false && offered?.enabled == true && offered?.note.contains("when box starts") == true)
        edit(m)
        #expect(offered?.note.contains("when you log in on mini") == true && sent.count == 2 && asked.isEmpty)

        edit(m, .on)
        #expect(pane.startChoice(mini).enabled == false)
        #expect(await eventually { on(mini) == true && pane.startChoice(mini).enabled })
        #expect(sent.last == "mini true" && asked.isEmpty && m.row.caption.hasSuffix(" · Starts after a restart"))
        edit(m, .off)
        #expect(await eventually { on(mini) == false && pane.startChoice(mini).enabled } && sent.last == "mini false")
        #expect(!m.row.caption.contains("restart"))

        // Lingering is said first; declined, nothing changes; refused there, it stays off.
        edit(b, .on)
        #expect(asked.count == 1 && asked[0].informativeText.contains("enable-linger") && on(box) == false && lingered == 0)
        answer = .alertFirstButtonReturn
        edit(b, .on)
        #expect(await eventually { asked.last?.messageText == "Couldn't change box" && pane.startChoice(box).enabled })
        #expect(on(box) == false && asked.last?.informativeText == "Access denied." && !sent.contains("box true"))
        edit(b, .on)
        #expect(await eventually { on(box) == true && pane.startChoice(box).enabled } && sent.last == "box true")

        // Changed there by hand: shown when the page shows again. What can't be says why.
        said = [mini.id: .init(on: true), box.id: .init(why: "No systemd.")]
        pane.askStarts(again: true)
        edit(b)
        #expect(on(mini) == true && offered?.on == false && offered?.enabled == false && offered?.note == "No systemd.")
        // Gone with the connection, asked again by the next run of the server.
        states[mini.id] = .offline("x")
        states[box.id] = try info("linux", "j")
        sent = []
        pane.refresh()
        #expect(on(mini) == nil && sent == ["box ?"])
        // No answer: said, and it stays as it was. Saved while the server reconnects: done once it answers.
        states[mini.id] = try info("darwin", "k")
        pane.refresh()
        let answers = pane.startup
        pane.startup = { _, _, reply in reply(nil) }
        edit(m, .off)
        pane.startup = { id, on, reply in on == nil ? answers(id, on, reply) : reply(nil) }
        pane.askStarts(again: true)
        #expect(await eventually { asked.last?.informativeText == "mini didn't answer." && pane.startChoice(mini).enabled } && on(mini) == true)
        pane.askStarts(again: true)
        #expect(on(mini) == true && !sent.contains("mini false"))
    }

    /// A new install asks once, when the server can: never after an update, never on its own.
    @Test(.ownsGlobals, arguments: [true, false]) func asksAfterAnInstall(yes: Bool) async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let pane = ServersPane(manager: f.manager), host = RemoteHost(name: "mini", target: "mini")
        var state = HostState.needsInstall, asked: [String] = [], on = false
        Presenter.alert = { a, _, done in
            asked.append(a.messageText)
            done(a.messageText.hasPrefix("Install") || yes ? .alertFirstButtonReturn : .alertSecondButtonReturn)
        }
        pane.state = { _ in state }
        pane.probe = { _ in .success(.init(os: "darwin", arch: "arm64", installed: nil)) }
        pane.install = { _, _ in .success(()) }
        pane.startup = { _, set, reply in on = set ?? on; reply(Autostart.Status(on: on).wire) }
        f.manager.setHosts([host])
        pane.refresh()
        pane.actionClicked(try #require(pane.rows[host.id]).action)
        #expect(await eventually { asked.count == 1 && pane.asking.isEmpty })
        state = .connected(try #require(HostInfo(hello: ["instance": "i", "os": "darwin"])))
        pane.refresh()
        #expect(asked == ["Install Corral's server on mini?", "Start Corral's server on mini after a restart?"])
        #expect(await eventually { pane.startChoice(host).enabled && on == yes })
        state = .connected(try #require(HostInfo(hello: ["instance": "j", "os": "darwin"])))
        pane.refresh()
        #expect(asked.count == 2 && pane.startChoice(host).on == yes)
    }

    /// Opt-in (CORRAL_SNAPSHOTS=<dir>): the page with a Mac that starts after a restart and two Linux servers, light and dark.
    @Test(.ownsGlobals, .enabled(if: SnapshotTests.dir != nil)) func snapshot() throws {
        let out = URL(fileURLWithPath: try #require(SnapshotTests.dir))
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        defer { Theme.update(background: nil, foreground: nil, windowTheme: nil) }
        for (name, appearance, bg, fg) in [("dark", NSAppearance.Name.darkAqua, UInt32(0x282C34), UInt32(0xFFFFFF)), ("light", .aqua, 0xFFFFFF, 0x1D1D1F)] {
            Theme.update(background: RGB(hex: bg).color, foreground: RGB(hex: fg).color, windowTheme: nil)
            let f = Fixture()
            defer { f.cleanup() }
            let hosts = [("Mac mini", "mini", "darwin"), ("Build Server", "build", "linux"), ("Old Box", "box", "linux")].map { ($0.2, RemoteHost(name: $0.0, target: $0.1)) }
            f.manager.setHosts(hosts.map(\.1))
            let pane = ServersPane(manager: f.manager)
            pane.state = { id in
                HostInfo(hello: ["instance": "i", "os": hosts.first { $0.1.id == id }?.0 ?? "", "sessions": 2]).map(HostState.connected) ?? .connecting
            }
            pane.startup = { id, _, reply in
                let i = hosts.firstIndex { $0.1.id == id }
                reply((i == 0 ? Autostart.Status(on: true) : i == 1 ? .init()
                    : .init(why: "Only an administrator can let your programs start there before you log in (loginctl enable-linger).")).wire)
            }
            pane.refresh()
            let box = NSView(frame: NSRect(x: 0, y: 0, width: 720, height: 620))
            box.appearance = NSAppearance(named: appearance)
            box.wantsLayer = true
            box.layer?.backgroundColor = Theme.tokens.card.cgColor
            pane.page.translatesAutoresizingMaskIntoConstraints = true
            pane.page.frame = box.bounds
            box.addSubview(pane.page)
            SnapshotTests.render(box, to: out.appendingPathComponent("servers-\(name).png"))
        }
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
        let form = HostForm(host: RemoteHost(name: "box", target: "box"), keys: ["/k/id_ed25519"], hasPassword: false,
                            start: .init(on: true, enabled: true, note: String(repeating: "A long note. ", count: 12)))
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
