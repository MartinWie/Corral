import AppKit
import CorralCore
import CryptoKit
@testable import CorralKit
import Testing

/// Settings › Mobile: pairing by pasted key (no camera here), the word check, Touch ID, the code the
/// phone scans, editing and removing.
@MainActor
@Suite(.serialized)
struct PhonesPaneTests {
    func fixture(_ home: URL) -> Fixture {
        Fixture {
            $0.phoneHome = home.path
            $0.serverBinary = "/Apps/Corral.app/Contents/MacOS/corral-server"
            $0.sshHostKeys = { ["ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"] }
            $0.localAddresses = { (["100.70.1.2"], ["192.168.1.20"]) }
        }
    }

    @Test(.ownsGlobals) func pairEditAndRemove() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        let pane = PhonesPane(manager: f.manager)
        pane.makeScanner = { nil }
        var authenticated = 0, authOK = true
        pane.authenticate = { _, done in authenticated += 1; done(authOK) }
        let point = P256.Signing.PrivateKey().publicKey.x963Representation
        let qr = PhoneQR.encode(point: point, name: "Test Phone")
        var asked: [String] = [], answers: [String: NSApplication.ModalResponse] = [:]
        var shownCode: NSImage?
        var pairingAccess = -1
        Presenter.alert = { a, _, done in
            asked.append(a.messageText)
            // Full access is offered first; this test pairs approve-only to check widening later.
            if a.messageText.hasPrefix("Do these words"), let grid = a.accessoryView?.subviews.compactMap({ $0 as? NSGridView }).first,
               let access = grid.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSPopUpButton {
                pairingAccess = access.indexOfSelectedItem
                access.selectItem(at: 0)
            }
            if let field = a.accessoryView as? NSTextField, a.messageText.hasPrefix("Paste") { field.stringValue = qr }
            if let image = a.accessoryView as? NSImageView { shownCode = image.image }
            done(answers.first { a.messageText.hasPrefix($0.key) }?.value ?? .alertFirstButtonReturn)
        }

        // The words don't match: nothing is paired, Touch ID isn't asked.
        pane.addClicked(nil)
        #expect(asked == ["Paste the iPhone's key", "Do these words match the iPhone?"])
        #expect(f.manager.workspace.settings.phones.isEmpty && authenticated == 0)

        // They match, but Touch ID fails.
        answers["Do these words"] = .alertSecondButtonReturn
        authOK = false
        pane.addClicked(nil)
        #expect(f.manager.workspace.settings.phones.isEmpty && authenticated == 1)

        authOK = true
        asked = []
        pane.addClicked(nil)
        let phone = try #require(f.manager.workspace.settings.phones.first)
        #expect(phone.name == "Test Phone" && phone.access == .approve && phone.expiryDays == 90 && pairingAccess == 1)
        #expect(await eventually(5) { asked.last == "Scan this with Test Phone" && shownCode != nil })
        let line = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        #expect(line.contains("--approve-only") && line.contains(#"from="100.64.0.0/10,fd7a:115c:a1e0::/48""#))
        #expect(pane.rows[phone.id]?.row.caption.hasPrefix("Approve only · Key works until") == true)

        // Full access asks again; cancelled, nothing changes.
        answers["Edit"] = .alertFirstButtonReturn
        answers["Give"] = .alertFirstButtonReturn
        var popups: [NSPopUpButton] = []
        let original = Presenter.alert
        Presenter.alert = { a, w, done in
            if let grid = a.accessoryView as? NSGridView {
                popups = (0..<grid.numberOfRows).compactMap { grid.cell(atColumnIndex: 1, rowIndex: $0).contentView as? NSPopUpButton }
                popups[0].selectItem(at: 1)
                popups[1].selectItem(at: 3)
                popups[2].selectItem(at: 1)
            }
            original(a, w, done)
        }
        pane.edit(phone)
        #expect(f.manager.workspace.settings.phones.first?.access == .approve)
        // Wider reach needs Touch ID again; refused, nothing changes.
        answers["Give"] = .alertSecondButtonReturn
        authOK = false
        let before = authenticated
        pane.edit(phone)
        #expect(authenticated == before + 1 && f.manager.workspace.settings.phones.first?.access == .approve)
        authOK = true
        pane.edit(phone)
        let edited = try #require(f.manager.workspace.settings.phones.first)
        #expect(edited.access == .full && edited.expiryDays == nil && edited.lan && edited.person == nil)
        // Someone else's: naming them is free, making it the user's again asks for Touch ID.
        func used(by name: String) {
            Presenter.alert = { a, w, done in
                let grid = a.accessoryView as? NSGridView
                (grid?.cell(atColumnIndex: 1, rowIndex: 3).contentView as? NSPopUpButton)?.selectItem(at: 1)
                (grid?.cell(atColumnIndex: 1, rowIndex: 4).contentView as? NSTextField)?.stringValue = name
                original(a, w, done)
            }
            pane.edit(edited)
        }
        used(by: "")
        #expect(f.manager.workspace.settings.phones.first?.person == "Test Phone", "someone else, whatever they are called")
        var mine = edited
        mine.person = nil
        f.manager.updatePhone(mine)
        let asks = authenticated
        used(by: " Kim ")
        #expect(f.manager.workspace.settings.phones.first?.person == "Kim" && authenticated == asks)
        authOK = false
        if let kims = f.manager.workspace.settings.phones.first {
            Presenter.alert = { a, w, done in
                ((a.accessoryView as? NSGridView)?.cell(atColumnIndex: 1, rowIndex: 3).contentView as? NSPopUpButton)?.selectItem(at: 0)
                original(a, w, done)
            }
            pane.edit(kims)
        }
        #expect(f.manager.workspace.settings.phones.first?.person == "Kim" && authenticated == asks + 1)
        authOK = true
        let full = try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8)
        #expect(!full.contains("--approve-only") && !full.contains("expiry-time") && full.contains("192.168.0.0/16"))

        answers["Remove"] = .alertFirstButtonReturn
        pane.removeClicked(try #require(pane.rows[phone.id]?.remove))
        #expect(f.manager.workspace.settings.phones.isEmpty)
        #expect(try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8) == "")
    }

    /// The code holds this Mac (tailnet address first, LAN only when allowed) with its host key.
    @Test func pairingCodeNamesThisMac() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        var phone = f.manager.addPhone(key: try #require(PhoneKey(point: P256.Signing.PrivateKey().publicKey.x963Representation)), name: "P")
        var info: PairingInfo?
        f.manager.pairingInfo(for: phone) { info = $0 }
        #expect(await eventually(5) { info != nil })
        let mac = try #require(info?.machines.first)
        #expect(info?.phone == phone.id && mac.id == PairingInfo.Machine.thisMac && mac.port == 22)
        #expect(mac.addresses == ["100.70.1.2"])
        #expect(mac.hostKeys == f.env.sshHostKeys().compactMap(SSHFingerprint.of) && mac.hostKeys.count == 1)
        phone.lan = true
        info = nil
        f.manager.pairingInfo(for: phone) { info = $0 }
        #expect(await eventually(5) { info != nil })
        #expect(info?.machines.first?.addresses == ["100.70.1.2", "192.168.1.20"])
        #expect(PairingInfo(qr: try #require(info).qr) == info)
    }

    @Test func captionSaysWhenItLastConnected() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        let pane = PhonesPane(manager: f.manager)
        let key = try #require(PhoneKey(point: P256.Signing.PrivateKey().publicKey.x963Representation))
        var p = PairedPhone(name: "Test Phone", key: key)
        #expect(!pane.caption(p).contains("connected"))
        let now = Date()
        p.lastSeen = now.addingTimeInterval(-3 * 3600)
        #expect(pane.caption(p, now: now).contains("Last connected 3 hours ago"))
    }

    /// Someone else's phone: "Only some chats", then which; more chats later ask for Touch ID, fewer don't.
    @Test(.ownsGlobals) func sharingSomeChats() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpz-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        let bots = f.manager.bots, pane = PhonesPane(manager: f.manager)
        try bots.save(Bot(name: "Scout", access: .full), soul: "x")
        try bots.save(Bot(name: "Helper", access: .ask), soul: "x")
        bots.setMyName("Alex")
        var reasons: [String] = [], picks = [true, false], warning = "", owner = -1, name = ""
        pane.authenticate = { r, done in reasons.append(r); done(true) }
        let original = Presenter.alert
        defer { Presenter.alert = original }
        Presenter.alert = { a, _, done in
            let grid = a.accessoryView as? NSGridView ?? a.accessoryView?.subviews.compactMap { $0 as? NSGridView }.first
            if let grid {
                (grid.cell(atColumnIndex: 1, rowIndex: 0).contentView as? NSPopUpButton)?.selectItem(at: 2)
                owner = (grid.cell(atColumnIndex: 1, rowIndex: 3).contentView as? NSPopUpButton)?.indexOfSelectedItem ?? -1
                name = (grid.cell(atColumnIndex: 1, rowIndex: 4).contentView as? NSTextField)?.stringValue ?? ""
            }
            if a.messageText.hasPrefix("Which chats"), let list = a.accessoryView as? NSStackView {
                warning = a.informativeText
                for (b, on) in zip(list.arrangedSubviews.compactMap { $0 as? NSButton }, picks) { b.state = on ? .on : .off }
            }
            done(a.messageText.hasPrefix("Do these words") ? .alertSecondButtonReturn : .alertFirstButtonReturn)
        }
        pane.confirm(try #require(PhoneKey(point: P256.Signing.PrivateKey().publicKey.x963Representation)), name: "K's iPhone", person: "Kim")
        let phone = try #require(f.manager.workspace.settings.phones.first)
        #expect(owner == 1 && name == "Kim" && phone.person == "Kim" && phone.access == .chats && phone.shared.map(\.room) == [bots.bots[0].id])
        #expect(warning.contains("Scout works without asking") && !warning.contains("Helper") && reasons == ["share these chats with Kim"])
        #expect(pane.caption(phone).hasPrefix("Only Scout · Used by Kim"))
        #expect(try String(contentsOf: home.appendingPathComponent(".ssh/authorized_keys"), encoding: .utf8).contains("corral-server chats --phone"))
        let since = phone.shared[0].since
        picks = [true, true]
        pane.edit(phone)
        let more = try #require(f.manager.workspace.settings.phones.first)
        #expect(more.shared.count == 2 && more.shared[0].since == since && reasons.count == 2)
        picks = [false, true]
        pane.edit(more)
        #expect(f.manager.workspace.settings.phones.first?.shared.map(\.room) == [bots.bots[1].id] && reasons.count == 2)
        picks = [false, false]
        pane.edit(try #require(f.manager.workspace.settings.phones.first))
        #expect(f.manager.workspace.settings.phones.first?.shared.count == 1, "nothing chosen changes nothing")
    }

    /// Remove and Edit name the servers that can't hear of it now, and until when; with all connected, none. Removing such a
    /// server says that the keys stay.
    @Test(.ownsGlobals) func changesNameTheServersTheyWaitOn() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        let m = f.manager!
        defer { m.hosts.stopAll(); f.cleanup() }
        var (box, lab) = (try FakeHost(in: f.dir).host, try FakeHost(in: f.dir, features: Array(RemoteHost.serverFeatures.dropLast())).host)
        (box.name, lab.name) = ("box", "lab")
        let nas = RemoteHost(name: "nas", target: "nas", via: "exit 1")
        m.hosts.connects = true
        m.setHosts([box])
        await waitUntil(timeout: 15) { m.hosts.state(box.id).isConnected }
        let phone = m.addPhone(key: try #require(PhoneKey(point: P256.Signing.PrivateKey().publicKey.x963Representation)), name: "Pocket")
        var texts: [String] = []
        let original = Presenter.alert
        defer { Presenter.alert = original }
        Presenter.alert = { a, _, done in texts.append(a.informativeText); done(.cancel) }
        let pane = PhonesPane(manager: m), servers = ServersPane(manager: m)
        func ask() throws {
            texts = []
            pane.refresh()
            pane.removeClicked(try #require(pane.rows[phone.id]).remove)
            pane.edit(phone)
        }
        try ask()
        #expect(texts.count == 2 && texts[0] == "Corral deletes its key from this Mac and each connected server now.")
        #expect(texts.last?.hasSuffix("A new key period starts today.") == true)

        m.setHosts([box, lab, nas])
        await waitUntil(timeout: 15) { m.hosts.state(lab.id) == .needsUpdate(nil) }
        try ask()
        let places = "on lab until you update it in Settings › Servers, on nas until it is connected again. Until then the iPhone keeps its access and notifications there."
        #expect(texts.count == 2 && texts[0] == "Corral deletes its key from this Mac and each connected server now. This waits " + places)
        #expect(texts.last?.hasSuffix("A new key period starts today. Changes wait " + places) == true)

        texts = []
        servers.refresh()
        for host in [box, lab] { servers.removeClicked(try #require(servers.rows[host.id]).remove) }
        #expect(texts.map { $0.contains("The keys of your iPhones stay on that server.") } == [false, true])
        #expect(m.workspace.settings.phones.count == 1 && m.workspace.settings.hosts.count == 3)
    }

    /// Pairing asks what Edit offers: access, key time and networks are set from the start.
    @Test(.ownsGlobals) func pairingAsksAccessAndKeyTime() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpa-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        let pane = PhonesPane(manager: f.manager)
        var reason = ""
        pane.authenticate = { r, done in reason = r; done(true) }
        let original = Presenter.alert
        defer { Presenter.alert = original }
        Presenter.alert = { a, _, done in
            if a.messageText.hasPrefix("Do these words"), let grid = a.accessoryView?.subviews.compactMap({ $0 as? NSGridView }).first {
                let popups = (0..<grid.numberOfRows).compactMap { grid.cell(atColumnIndex: 1, rowIndex: $0).contentView as? NSPopUpButton }
                popups[0].selectItem(at: 1)
                popups[1].selectItem(at: 0)
                popups[2].selectItem(at: 1)
                return done(.alertSecondButtonReturn)
            }
            done(.alertFirstButtonReturn)
        }
        let key = try #require(PhoneKey(point: P256.Signing.PrivateKey().publicKey.x963Representation))
        pane.confirm(key, name: "Pocket")
        let phone = try #require(f.manager.workspace.settings.phones.first)
        #expect(phone.access == .full && phone.expiryDays == 30 && phone.lan && reason.contains("full access"))
    }

    /// The styled code still reads back as what it holds.
    @Test func pairingCodeScans() throws {
        let text = "corral-pair:" + String(repeating: "AbC123+/", count: 60)
        let image = try #require(QRImage.make(text, size: 280))
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 560, pixelsHigh: 560, bitsPerSample: 8, samplesPerPixel: 4,
                                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.black.setFill()  // dark mode's pane behind the card
        NSRect(x: 0, y: 0, width: 560, height: 560).fill()
        image.draw(in: NSRect(x: 0, y: 0, width: 560, height: 560))
        NSGraphicsContext.restoreGraphicsState()
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let found = detector.features(in: try #require(CIImage(bitmapImageRep: rep))).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        #expect(found == [text])
    }

    /// sshd here still takes the account password: the page says so and offers the command; keys only: nothing.
    @Test func passwordLoginsGetANote() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpw-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = fixture(home)
        defer { f.cleanup() }
        let pane = PhonesPane(manager: f.manager)
        pane.showRemoteLogin(true, passwords: true)
        #expect(pane.acceptsPasswords && !pane.keysOnly.isHidden && pane.loginRow.caption.contains("password"))
        pane.showRemoteLogin(true, passwords: false)
        #expect(!pane.acceptsPasswords && pane.keysOnly.isHidden && !pane.loginRow.caption.contains("password"))
    }

    /// Held by the check, the page would go on the check's thread: views must go on the main one.
    @Test func theLoginCheckDoesNotHoldThePage() {
        let asked = DispatchSemaphore(value: 0), answer = DispatchSemaphore(value: 0)
        let f = Fixture { $0.remoteLoginOn = { asked.signal(); answer.wait(); return false } }
        defer { f.cleanup() }
        weak var page: PhonesPane?
        autoreleasepool {
            let pane = PhonesPane(manager: f.manager)
            page = pane
            pane.checkRemoteLogin()
            asked.wait()
        }
        #expect(page == nil)
        answer.signal()
    }
}
