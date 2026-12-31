import AppKit
import CorralCore
import CryptoKit
import LocalAuthentication

/// Settings › Mobile: phones that reach this Mac and the servers over SSH. Pairing happens in person:
/// the Mac reads the phone's key from its screen, both show the same six words, Touch ID or the password
/// confirms, then the phone scans the Mac's code (addresses and pinned host keys, nothing secret).
final class PhonesPane: NSObject {
    let manager: SessionManager
    private(set) var page: SettingsPage!
    private(set) var list: SettingsList!
    private(set) var loginRow: SettingsRow!
    private(set) var emptyRow: SettingsRow!
    let openSharing = QuietButton(title: "Open Sharing Settings", target: nil, action: nil)
    let addButton = QuietButton(title: "Pair iPhone…", kind: .prominent)
    private(set) var rows: [UUID: PhoneRow] = [:]
    private var signature: [String]?
    private(set) var remoteLoginOn: Bool?
    /// sshd here also takes the account password (from the network).
    private(set) var acceptsPasswords = false
    let keysOnly = QuietButton(title: "Keys Only…", target: nil, action: nil)
    /// The scanning alert while it shows, and how to end it from a scan.
    private var scanning: (alert: NSAlert, scanner: PhoneScanner)?
    /// Pair iPhone asked the server whether it's current; a second click waits.
    private var checkingServer = false
    static let scanned = NSApplication.ModalResponse(rawValue: 1500)

    /// Seams for tests: no camera, no Touch ID.
    var makeScanner: () -> PhoneScanner? = { PhoneScanner() }
    var authenticate: (String, @escaping (Bool) -> Void) -> Void = { reason, done in
        LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { ok, _ in
            DispatchQueue.main.async { done(ok) }
        }
    }

    final class PhoneRow {
        let id: UUID
        let row: SettingsRow
        let code = QuietButton(title: "Pairing Code", target: nil, action: nil)
        let renew = QuietButton(title: "Renew", target: nil, action: nil)
        let edit = QuietButton(title: "Edit", target: nil, action: nil)
        let remove: GhostButton

        init(id: UUID, row: SettingsRow, remove: GhostButton) {
            self.id = id
            self.row = row
            self.remove = remove
        }
    }

    nonisolated(unsafe) private var activeObserver: NSObjectProtocol?

    init(manager: SessionManager) {
        self.manager = manager
        super.init()
        build()
        refresh()
        // Back from Terminal or Sharing: Remote Login and passwords may have changed.
        activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.page.window?.isVisible == true, !self.page.isHiddenOrHasHiddenAncestor else { return }
                self.checkRemoteLogin()
            }
        }
    }

    deinit { activeObserver.map(NotificationCenter.default.removeObserver) }

    private func build() {
        page = SettingsPage(title: SettingsPane.iphone.title, subtitle: SettingsPane.iphone.subtitle)
        small(openSharing, #selector(openSharingClicked(_:)))
        small(keysOnly, #selector(keysOnlyClicked(_:)))
        openSharing.isHidden = true
        keysOnly.isHidden = true
        let buttons = NSStackView(views: [keysOnly, openSharing])
        buttons.spacing = 8
        buttons.setHuggingPriority(.required, for: .horizontal)
        loginRow = SettingsRow(title: "Remote Login", caption: "Checking…", accessory: buttons)
        page.addSection("This Mac", SettingsList([loginRow]))
        emptyRow = SettingsRow(title: "No iPhones yet", caption: "Install Corral on the iPhone and keep it next to this Mac to pair it.")
        list = SettingsList([emptyRow])
        page.addSection("iPhones", list)
        small(addButton, #selector(addClicked(_:)))
        page.addSection(nil, SettingsList([SettingsRow(title: "Pair an iPhone",
                                                       caption: "This Mac scans a code on the iPhone. Then the iPhone scans a code on this Mac.",
                                                       accessory: addButton)]))
    }

    private func small(_ b: NSButton, _ action: Selector) {
        b.target = self
        b.action = action
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private var phones: [PairedPhone] { manager.workspace.settings.phones }

    // MARK: State

    func refresh() {
        let sig = phones.map { "\($0.id) \($0.name)" }
        if sig != signature {
            signature = sig
            var next: [UUID: PhoneRow] = [:]
            for p in phones { next[p.id] = rows[p.id] ?? makeRow(p) }
            rows = next
            list.setRows(phones.isEmpty ? [emptyRow] : phones.compactMap { rows[$0.id]?.row })
        }
        for p in phones {
            guard let r = rows[p.id] else { continue }
            r.row.titleLabel.stringValue = p.name
            r.row.caption = caption(p)
            r.renew.isHidden = p.expires.map { $0.timeIntervalSinceNow > 14 * 86400 } ?? true
            for (b, what) in [(r.code, "Pairing code for"), (r.renew, "Renew"), (r.edit, "Edit"), (r.remove, "Remove")] {
                b.setAccessibilityLabel("\(what) \(p.name)")
            }
        }
    }

    func caption(_ p: PairedPhone, now: Date = Date()) -> String {
        var parts: [String]
        switch p.access {
        case .approve: parts = ["Approve only"]
        case .full: parts = ["Full access"]
        case .chats:
            let names = p.shared.compactMap { s in manager.bots.bot(s.room)?.name ?? manager.bots.channel(s.room).map { "#\($0.name)" } }
            parts = [names.isEmpty ? "No chats" : "Only " + names.joined(separator: ", ")]
        }
        if let who = p.person { parts.append("Used by \(who)") }
        if let e = p.expires {
            let day = e.formatted(date: .abbreviated, time: .omitted)
            parts.append(e < now ? "Key expired \(day)" : "Key works until \(day)")
        } else {
            parts.append("Key doesn't expire")
        }
        if p.lan { parts.append("Reaches this Mac over Tailscale and the local network") }
        let open = manager.workspace.settings.hosts.filter { p.installed.contains($0.id.uuidString) && $0.phoneReach == .anywhere }
        if !open.isEmpty { parts.append("Any network for " + open.map(\.name).joined(separator: ", ")) }
        if let seen = p.lastSeen {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .full
            parts.append("Last connected " + f.localizedString(for: min(seen, now), relativeTo: now))
        }
        let hosts = manager.workspace.settings.hosts.filter { p.access != .chats || manager.guestRooms(on: $0.id)[p.id] != nil }.map(\.id.uuidString)
        let places = [PairingInfo.Machine.thisMac] + hosts, missing = places.filter { !p.installed.contains($0) }.map(placeName)
        if !missing.isEmpty { parts.append("Not set up yet on " + missing.joined(separator: ", ")) }
        // Shared no more while that server was away.
        let left = p.installed.filter { !places.contains($0) }.map(placeName)
        if !left.isEmpty { parts.append("Key still to be removed from " + left.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private func placeName(_ place: String) -> String {
        place == PairingInfo.Machine.thisMac ? "this Mac" : manager.workspace.settings.hosts.first { $0.id.uuidString == place }?.name ?? "a server"
    }

    private func makeRow(_ p: PairedPhone) -> PhoneRow {
        let remove = GhostButton(symbol: "minus.circle", size: 12, frame: NSRect(x: 0, y: 0, width: 20, height: 20),
                                 target: self, action: #selector(removeClicked(_:)))
        remove.surface = .card
        remove.toolTip = "Remove"
        let accessory = NSStackView()
        accessory.orientation = .horizontal
        accessory.spacing = 8
        accessory.setHuggingPriority(.required, for: .horizontal)
        let r = PhoneRow(id: p.id, row: SettingsRow(title: p.name, caption: "", accessory: accessory), remove: remove)
        small(r.code, #selector(codeClicked(_:)))
        small(r.renew, #selector(renewClicked(_:)))
        small(r.edit, #selector(editClicked(_:)))
        for v in [r.renew, r.code, r.edit, remove] { accessory.addArrangedSubview(v) }
        return r
    }

    /// Whether sshd answers here and how it lets people in, asked off the main thread (each time the page shows).
    func checkRemoteLogin() {
        let answers = manager.env.remoteLoginOn, methods = manager.env.sshLoginMethods
        DispatchQueue.global(qos: .userInitiated).async {
            let on = answers()
            let passwords = on && (methods().map(SSHLoginMethods.takesPasswords) ?? false)
            DispatchQueue.main.async { [weak self] in self?.showRemoteLogin(on, passwords: passwords) }
        }
    }

    func showRemoteLogin(_ on: Bool, passwords: Bool = false) {
        remoteLoginOn = on
        acceptsPasswords = passwords
        let tailnet = !manager.env.localAddresses().tailnet.isEmpty
        var caption = !on ? "Off. iPhones can reach your servers, but not this Mac. They also learn about new servers only when they scan the Pairing Code again. To change this, turn on Remote Login in Sharing."
            : tailnet ? "On. Paired iPhones reach this Mac over Tailscale."
            : "On. This Mac has no Tailscale. Only iPhones that you allow on the local network can reach it, and only at home."
        if passwords {
            caption += " This Mac also accepts your password over the network. iPhones don't need that, so we recommend turning it off."
        }
        loginRow.caption = caption
        openSharing.isHidden = on
        keysOnly.isHidden = !passwords
    }

    /// The command that turns SSH passwords off; the user runs it (it needs their password for sudo).
    @objc func keysOnlyClicked(_ sender: Any?) {
        let command = NSTextField(wrappingLabelWithString: SSHLoginMethods.keysOnlyCommand)
        command.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        command.isSelectable = true
        command.frame = NSRect(x: 0, y: 0, width: 380, height: 58)
        let a = NSAlert("Turn off SSH passwords?",
                        "Run this command in Terminal. It asks for your password once. After that, SSH connections to this Mac need a key. "
                            + "Nothing changes when you log in at this Mac. To undo it, run: sudo rm \(SSHLoginMethods.keysOnlyFile)",
                        buttons: ["Copy Command", "Close"])
        a.accessoryView = command
        Presenter.alert(a, page.sheetWindow) { r in
            guard r == .alertFirstButtonReturn else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(SSHLoginMethods.keysOnlyCommand, forType: .string)
        }
    }

    // MARK: Actions

    @objc func openSharingClicked(_ sender: Any?) { manager.env.openURL(RemoteLogin.settingsURL) }

    private func phone(for sender: NSView, _ match: (PhoneRow) -> NSView) -> PairedPhone? {
        guard let id = rows.values.first(where: { match($0) === sender })?.id else { return nil }
        return phones.first { $0.id == id }
    }

    /// A background server from an earlier Corral can't serve iPhones: restart it first (it keeps running
    /// across app updates). None running: the phone's connection starts the current one.
    @objc func addClicked(_ sender: Any?) {
        guard scanning == nil, !checkingServer else { return }
        checkingServer = true
        manager.askServer(["t": "hello"]) { [weak self] hello in
            guard let self else { return }
            guard let features = hello?["features"] as? [String], !features.contains("machines") else {
                self.checkingServer = false
                return self.scan()
            }
            let a = NSAlert("Restart the background server?",
                            "It is from an older version of Corral and can't work with iPhones. " + ServerRestart.text(sessions: hello?["sessions"] as? Int ?? 0),
                            buttons: ["Restart", "Cancel"])
            Presenter.alert(a, self.page.sheetWindow) { [weak self] r in
                self?.checkingServer = false
                guard r == .alertFirstButtonReturn else { return }
                self?.manager.restartServer { self?.scan() }
            }
        }
    }

    private func scan() {
        guard scanning == nil else { return }
        guard let scanner = makeScanner() else { return paste() }
        let a = NSAlert("Pair an iPhone", "On the iPhone, open Corral and tap Pair with a Mac. Then hold its code in front of this Mac's camera.",
                        buttons: ["Cancel", "Paste Key Instead…"])
        a.accessoryView = scanner.view
        scanning = (a, scanner)
        scanner.accept = { PhoneQR.decode($0) != nil }
        var code: String?
        scanner.onCode = { [weak a] c in
            code = c
            guard let a else { return }
            if let parent = a.window.sheetParent { parent.endSheet(a.window, returnCode: Self.scanned) }
            else { NSApp.stopModal(withCode: Self.scanned) }
        }
        scanner.start { [weak a] in
            a?.informativeText = "Corral found no camera. Paste the key from the iPhone instead."
        }
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self else { return }
            scanner.stop()
            self.scanning = nil
            if r == Self.scanned, let code, let (key, name, person) = PhoneQR.decode(code) {
                self.confirm(key, name: name, person: person)
            } else if r == .alertSecondButtonReturn {
                self.paste()
            }
        }
    }

    /// For a Mac without a camera: the key as text (Copy on the iPhone, Universal Clipboard).
    func paste() {
        // The whole key in view, wrapped: one line showed only its end. Copied on the iPhone (Universal
        // Clipboard): already filled in, the words check it.
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 64))
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.usesSingleLineMode = false
        field.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        field.placeholderString = "corral-phone:… or ecdsa-sha2-nistp256 …"
        if let text = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
           PhoneQR.decode(text) != nil {
            field.stringValue = text
        }
        let a = NSAlert("Paste the iPhone's key", "On the iPhone, tap Copy Key below the code.", buttons: ["Continue", "Cancel"])
        a.accessoryView = field
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn else { return }
            let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if let (key, name, person) = PhoneQR.decode(text) { return self.confirm(key, name: name, person: person) }
            if let key = PhoneKey(openSSH: text) { return self.confirm(key, name: "iPhone") }
            self.alert("This isn't an iPhone key", "Copy it again from Corral on the iPhone.")
        }
    }

    /// The words must match what the phone shows; then Touch ID or the password, then the phone's code.
    func confirm(_ key: PhoneKey, name: String, person suggested: String = "") {
        guard (try? P256.Signing.PublicKey(x963Representation: key.point)) != nil else {
            return alert("This isn't an iPhone key", "The key is damaged. Copy it again from Corral on the iPhone.")
        }
        let grid = Self.wordGrid(key.words)
        // What Edit offers, asked now. Without Tailscale here, Tailscale only would leave it nothing to reach.
        let choices = Self.choiceGrid(access: .full, expiryDays: 90, person: nil, suggested: suggested, me: manager.bots.store.state.myName,
                                      lan: manager.env.localAddresses().tailnet.isEmpty, width: grid.frame.width)
        let words = NSView(frame: NSRect(x: 0, y: 0, width: grid.frame.width, height: grid.frame.height + 20 + choices.grid.frame.height))
        grid.frame.origin.y = words.frame.height - grid.frame.height
        words.addSubview(grid)
        words.addSubview(choices.grid)
        let a = NSAlert("Do these words match the iPhone?",
                        "Corral on \(name.isEmpty ? "the iPhone" : name) shows six words. Pair only if they are the same, in the same order.\n\n"
                            + "“Approve only”: it can watch sessions and answer their prompts.\n“Full access”: it can also type in sessions, start them and close them.\n“Only some chats”: for another person.",
                        buttons: ["Don't Match", "They Match"])
        a.accessoryView = words
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self, r == .alertSecondButtonReturn else { return }
            let access = Self.accesses[max(0, choices.access.indexOfSelectedItem)]
            let days = PairedPhone.expiryChoices[max(0, choices.expiry.indexOfSelectedItem)], who = choices.who(name)
            // Their own phone: what they are called, unless Settings › Bots says so already.
            let called = Bot.cleanName(choices.person.stringValue), mine = who == nil && !called.isEmpty && self.manager.bots.store.state.myName == nil ? called : nil
            guard access == .chats else { return self.pair(key, name, access, [], days, lan: choices.network.indexOfSelectedItem == 1, who, mine: mine) }
            self.chooseChats(who ?? name, shared: []) { [weak self] in self?.pair(key, name, access, $0, days, lan: choices.network.indexOfSelectedItem == 1, who) }
        }
    }

    private func pair(_ key: PhoneKey, _ name: String, _ access: PairedPhone.Access, _ shared: [PairedPhone.Shared], _ days: Int?, lan: Bool, _ who: String?, mine: String? = nil) {
        let reason = switch access {
        case .full: "add a phone with full access to your sessions"
        case .approve: "add a phone that can reach your sessions"
        case .chats: "share these chats with \(who ?? name)"
        }
        self.authenticate(reason) { [weak self] ok in
            guard let self, ok else { return }
            if let mine { self.manager.bots.setMyName(mine) }
            // The code waits for the servers' answers: it lists only machines that have the key.
            self.manager.addPhone(key: key, name: name, lan: lan, access: access,
                                  expiryDays: .some(days), shared: shared, person: who) { [weak self] phone in
                guard let self else { return }
                self.refresh()
                self.showCode(phone)
            }
            self.refresh()
        }
    }

    /// Which chats, of a bot or a channel. Nothing but these, and only what is said from now on.
    func chooseChats(_ who: String, shared: [PairedPhone.Shared], then: @escaping ([PairedPhone.Shared]) -> Void) {
        let bots = manager.bots, rooms = bots.bots.map { ($0.id, $0.name) } + bots.channels.map { ($0.id, "#\($0.name)") }
        guard !rooms.isEmpty else { return alert("No chats to share yet", "Make a bot or a channel first, then choose it here.") }
        let boxes = rooms.map { id, name in
            let b = NSButton(checkboxWithTitle: name, target: nil, action: nil)
            b.state = shared.contains { $0.room == id } ? .on : .off
            return b
        }
        let list = NSStackView(views: boxes)
        list.orientation = .vertical
        list.alignment = .leading
        list.frame.size = NSSize(width: 300, height: list.fittingSize.height)
        // Those that work without asking do for them what they would do for the user.
        let loose = bots.bots.filter { bots.access($0) == .full }, free = loose.map(\.name)
        // A connected agent's access is its own.
        let advice = loose.contains { $0.connection == nil } ? " Set “Ask first” in a bot's settings before you share it." : ""
        let away = bots.bots.contains { $0.host != nil } ? " Bots on a server also answer while this Mac is off. For that, their iPhone gets the server's address and a key that opens only these chats." : ""
        let a = NSAlert("Which chats may \(who) use?",
                        "They see all new messages there, yours too. They can write and send files. They can't open sessions or terminals, and only you answer permission questions. A bot remembers what you told it before and could mention it." + away
                            + (free.isEmpty ? "" : "\n\n\(free.joined(separator: ", ")) \(free.count == 1 ? "works" : "work") without asking. Anyone who writes there can make \(free.count == 1 ? "it" : "them") run commands and read files where \(free.count == 1 ? "it runs" : "they run").\(advice)"),
                        buttons: ["Share", "Cancel"])
        a.accessoryView = list
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn else { return }
            let picked = zip(rooms, boxes).filter { $1.state == .on }.map(\.0.0)
            guard !picked.isEmpty else { return self.alert("Nothing shared", "Choose at least one chat.") }
            then(picked.map { id in shared.first { $0.room == id } ?? .init(room: id) })
        }
    }

    /// The six words as the iPhone shows them: numbered tiles, two to a row, read across.
    static func wordGrid(_ words: [String]) -> NSView {
        let width: CGFloat = 150, height: CGFloat = 36, gap: CGFloat = 8
        let rows = (words.count + 1) / 2
        let grid = NSView(frame: NSRect(x: 0, y: 0, width: width * 2 + gap, height: CGFloat(rows) * (height + gap) - gap))
        for (i, word) in words.enumerated() {
            let tile = NSBox(frame: NSRect(x: CGFloat(i % 2) * (width + gap), y: grid.frame.height - CGFloat(i / 2 + 1) * height - CGFloat(i / 2) * gap,
                                           width: width, height: height))
            tile.boxType = .custom
            tile.titlePosition = .noTitle
            tile.borderWidth = 0
            tile.cornerRadius = 8
            tile.fillColor = .quaternarySystemFill
            tile.contentViewMargins = .zero
            let number = NSTextField(labelWithString: "\(i + 1)")
            number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            number.textColor = .secondaryLabelColor
            let text = NSTextField(labelWithString: word)
            text.font = .monospacedSystemFont(ofSize: 15, weight: .semibold)
            text.lineBreakMode = .byTruncatingTail
            for (label, x) in [(number, CGFloat(12)), (text, CGFloat(28))] {
                label.sizeToFit()
                label.frame = NSRect(x: x, y: ((height - label.frame.height) / 2).rounded(), width: min(label.frame.width, width - x - 8),
                                     height: label.frame.height)
                label.setAccessibilityElement(false)
                tile.contentView?.addSubview(label)
            }
            tile.setAccessibilityElement(true)
            tile.setAccessibilityRole(.staticText)
            tile.setAccessibilityLabel("\(i + 1): \(word)")
            grid.addSubview(tile)
        }
        return grid
    }

    /// The code the phone scans: where it may connect and the host keys it pins.
    func showCode(_ phone: PairedPhone) {
        manager.pairingInfo(for: manager.workspace.settings.phones.first { $0.id == phone.id } ?? phone) { [weak self] info in
            guard let self else { return }
            guard !info.machines.isEmpty else {
                let why = self.remoteLoginOn == false
                    ? "Remote Login is off on this Mac, and no server can be listed yet. Turn it on in Sharing, then click Pairing Code."
                    : self.manager.env.sshHostKeys().isEmpty
                    ? "This Mac's SSH host keys can't be read, so the iPhone couldn't check it's talking to this Mac. Turn Remote Login off and on in Sharing, then click Pairing Code."
                    : !phone.lan && self.manager.env.localAddresses().tailnet.isEmpty
                    ? "\(phone.name) may only connect over Tailscale, and this Mac has no Tailscale address. Click Edit to allow the local network, or install Tailscale on both."
                    : "This Mac has no network address the iPhone can use, and no server can be listed yet. Connect to Wi-Fi or Tailscale, then click Pairing Code."
                return self.alert("Nothing for \(phone.name) to reach yet", why)
            }
            let image = NSImageView(image: QRImage.make(info.qr, size: 280) ?? NSImage())
            image.frame = NSRect(x: 0, y: 0, width: 280, height: 280)
            let names = info.machines.map { $0.id == PairingInfo.Machine.thisMac ? "this Mac" : $0.name }.joined(separator: ", ")
            let listed = Set(info.machines.map(\.id))
            var text = "Tells \(phone.name) where to find \(names) and how to recognize \(info.machines.count == 1 ? "it" : "them"). Nothing secret."
            for host in self.manager.workspace.settings.hosts where !listed.contains(host.id.uuidString) {
                text += "\n\n" + self.leftOut(host, phone: self.manager.workspace.settings.phones.first { $0.id == phone.id } ?? phone)
            }
            let a = NSAlert("Scan this with \(phone.name)", text, buttons: ["Done"])
            a.accessoryView = image
            Presenter.alert(a, self.page.sheetWindow) { _ in }
        }
    }

    /// Why a saved server isn't in a phone's code.
    func leftOut(_ host: RemoteHost, phone: PairedPhone) -> String {
        guard case .connected(let info) = manager.hosts.state(host.id) else {
            return "\(host.name) isn't in it: it's not connected. Show the code again once it is."
        }
        if !Set(RemoteHost.serverFeatures).isSubset(of: info.features) {
            return "\(host.name) isn't in it: its Corral server is from an earlier version. Update it in Settings › Servers."
        }
        if info.hostKeys.isEmpty {
            return "\(host.name) isn't in it: its SSH host keys can't be read there, so the iPhone couldn't check it."
        }
        if host.phoneReach == .tailnet, info.tailnet.isEmpty {
            return "\(host.name) isn't in it: iPhones may only reach it over Tailscale, and it has no Tailscale address. Choose another network for iPhones in Settings › Servers › Edit, or install Tailscale there."
        }
        if !phone.installed.contains(host.id.uuidString) {
            return "\(host.name) isn't in it yet: \(phone.name)'s key isn't on it. Show the code again in a moment."
        }
        return "\(host.name) isn't in it: this Mac can't vouch for its host key. Connect once with ssh in Terminal, then show the code again."
    }

    @objc func codeClicked(_ sender: NSButton) {
        guard let p = phone(for: sender, { $0.code }) else { return }
        showCode(p)
    }

    @objc func renewClicked(_ sender: NSButton) {
        guard let p = phone(for: sender, { $0.renew }) else { return }
        // A later end is more reach (a lost phone's key working again): Touch ID first.
        authenticate("let \(p.name)'s key work longer") { [weak self] ok in
            guard let self, ok, var next = self.phones.first(where: { $0.id == p.id }) else { return }
            next.renewed = Date()
            self.manager.updatePhone(next)
            self.refresh()
        }
    }

    static let accessTitles = ["Approve only", "Full access", "Only some chats…"], accesses: [PairedPhone.Access] = [.approve, .full, .chats]
    static let networkTitles = ["Tailscale only", "Tailscale and local network"]
    static func expiryTitle(_ days: Int?) -> String {
        switch days {
        case nil: return "No end date"
        case 365: return "1 year"
        case let d?: return "\(d) days"
        }
    }

    @objc func editClicked(_ sender: NSButton) {
        guard let p = phone(for: sender, { $0.edit }) else { return }
        edit(p)
    }

    /// Access, key time, networks and whose it is, as pairing and Edit ask them.
    struct Choices {
        let grid: NSGridView
        let access: NSPopUpButton, expiry: NSPopUpButton, network: NSPopUpButton, owner: NSPopUpButton
        let person: NSTextField

        /// nil: the user themselves. Someone else without a name goes by their phone's.
        func who(_ phone: String) -> String? {
            let name = Bot.cleanName(person.stringValue)
            if owner.indexOfSelectedItem == 0, accesses[max(0, access.indexOfSelectedItem)] != .chats { return nil }
            return name.isEmpty ? Bot.cleanName(phone.isEmpty ? "iPhone" : phone) : name
        }
    }

    /// `suggested`: what the phone's user calls themselves.
    static func choiceGrid(access: PairedPhone.Access, expiryDays: Int?, person: String?, suggested: String = "", me: String? = nil, lan: Bool, width: CGFloat = 360) -> Choices {
        func popup(_ titles: [String], _ selected: Int) -> NSPopUpButton {
            let b = Dropdown()
            b.addItems(withTitles: titles)
            b.selectItem(at: selected)
            return b
        }
        let a = popup(accessTitles, accesses.firstIndex(of: access) ?? 0)
        let e = popup(PairedPhone.expiryChoices.map(expiryTitle), PairedPhone.expiryChoices.firstIndex { $0 == expiryDays } ?? 1)
        let n = popup(networkTitles, lan ? 1 : 0)
        // Another name than the user's: probably someone else's phone.
        let other = person != nil || !suggested.isEmpty && me.map { $0.caseInsensitiveCompare(suggested) != .orderedSame } == true
        let o = popup(["Me", "Someone else"], other ? 1 : 0)
        let who = BoxField()
        who.stringValue = person ?? suggested
        who.placeholderString = "Name"
        who.setAccessibilityLabel("Name")
        who.widthAnchor.constraint(greaterThanOrEqualToConstant: 180).isActive = true
        let grid = NSGridView(views: [[NSTextField(labelWithString: "Access"), a],
                                      [NSTextField(labelWithString: "Key works for"), e],
                                      [NSTextField(labelWithString: "This Mac from"), n],
                                      [NSTextField(labelWithString: "Used by"), o],
                                      [NSTextField(labelWithString: "Name"), who]])
        grid.rowSpacing = 8
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.frame = NSRect(x: 0, y: 0, width: width, height: grid.fittingSize.height)
        return Choices(grid: grid, access: a, expiry: e, network: n, owner: o, person: who)
    }

    func edit(_ p: PairedPhone) {
        let choices = Self.choiceGrid(access: p.access, expiryDays: p.expiryDays, person: p.person, lan: p.lan)
        let grid = choices.grid, access = choices.access
        let a = NSAlert("Edit \(p.name)", "“Approve only”: it can watch sessions and answer their prompts.\n“Only some chats”: for another person.\n\nBots learn who uses this iPhone. A new key period starts today.",
                        buttons: ["Save", "Cancel"])
        a.accessoryView = grid
        Presenter.alert(a, page.sheetWindow) { [weak self] r in
            guard let self, r == .alertFirstButtonReturn else { return }
            let wanted = Self.accesses[max(0, access.indexOfSelectedItem)], full = wanted == .full
            guard wanted == .chats else { return self.apply(p, wanted, [], full: full, choices) }
            self.chooseChats(choices.who(p.name) ?? p.name, shared: p.shared) { [weak self] in self?.apply(p, wanted, $0, full: false, choices) }
        }
    }

    private func apply(_ p: PairedPhone, _ wanted: PairedPhone.Access, _ shared: [PairedPhone.Shared], full: Bool, _ choices: Choices) {
        let expiry = choices.expiry, lan = choices.network.indexOfSelectedItem == 1, person = choices.who(p.name)
        let days = PairedPhone.expiryChoices[max(0, expiry.indexOfSelectedItem)]
        // Applied to the phone as it is then (a server may have answered meanwhile).
        let apply = { [weak self] in
            guard let self, var next = self.phones.first(where: { $0.id == p.id }) else { return }
            next.access = wanted
            next.shared = shared
            if days != next.expiryDays {
                next.expiryDays = days
                next.renewed = Date()
            }
            next.lan = lan
            next.person = person
            self.manager.updatePhone(next)
            self.refresh()
        }
        // More reach than before asks for Touch ID, as pairing did.
        // A new key time counts from today: any end later than the current one widens.
        let newEnd = days == p.expiryDays ? p.expires : days.map { Date().addingTimeInterval(TimeInterval($0) * 86400) }
        let later = switch (newEnd, p.expires) {
        case (nil, nil): false
        case (nil, _): true
        case (_, nil): false
        case let (n?, o?): n > o
        }
        // So does speaking as someone else, or as the user.
        let widens = (full && p.access != .full) || (wanted == .approve && p.access == .chats)
            || !Set(shared.map(\.room)).isSubset(of: p.shared.map(\.room)) || later || (lan && !p.lan) || (p.person != nil && person != p.person)
        guard widens else { return apply() }
        let confirm: () -> Void = { [weak self] in
            self?.authenticate("let \(p.name) do more with your sessions") { ok in if ok { apply() } }
        }
        guard full, p.access != .full else { return confirm() }
        let warn = NSAlert("Give \(p.name) full access?",
                           "It can then type in sessions and start new ones. That lets it run any command as you, on this Mac and on your servers.",
                           buttons: ["Cancel", "Give Full Access"])
        Presenter.alert(warn, self.page.sheetWindow) { r in
            if r == .alertSecondButtonReturn { confirm() }
        }
    }

    @objc func removeClicked(_ sender: NSButton) {
        guard let p = phone(for: sender, { $0.remove }) else { return }
        Presenter.confirm("Remove \(p.name)?", "Corral deletes its key from this Mac now, and from each server at the next connection.",
                          button: "Remove", on: page.sheetWindow) { [weak self] in
            self?.manager.removePhone(p.id)
            self?.refresh()
        }
    }

    private func alert(_ title: String, _ text: String) { Presenter.tell(title, text, on: page.sheetWindow) }
}
