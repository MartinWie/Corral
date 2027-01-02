import Foundation
import CorralCore

/// iPhones paired with this Mac (Settings › Mobile): their lines in authorized_keys here and on every
/// server, and what servers tell them about sessions (`meta`).
extension SessionManager {
    // MARK: Keys

    /// Pairs a phone whose key the user confirmed (words compared, Touch ID): its line goes here and to
    /// every server.
    /// `synced`: after every connected server answered (or `syncWait`), so its pairing code lists them.
    @discardableResult
    func addPhone(key: PhoneKey, name: String, lan: Bool = false, access: PairedPhone.Access = .approve, expiryDays: Int?? = nil,
                  shared: [PairedPhone.Shared] = [], person: String? = nil, synced: ((PairedPhone) -> Void)? = nil) -> PairedPhone {
        var removals = workspace.settings.phoneRemovals
        for old in workspace.settings.phones where old.key == key {
            for place in [PairingInfo.Machine.thisMac] + workspace.settings.hosts.map(\.id.uuidString) { removals[place, default: []].append(old.id) }
        }
        var phones = workspace.settings.phones.filter { $0.key != key }
        var phone = PairedPhone(name: name.isEmpty ? "iPhone" : name, key: key)
        phone.lan = lan
        phone.person = person
        phone.access = access
        phone.shared = shared
        if let expiryDays { phone.expiryDays = expiryDays }
        phones.append(phone)
        setPhones(phones, removals: removals)
        syncPhoneKeys(done: synced.map { done in { done(phone) } })
        schedulePhoneMeta(nil)
        return phone
    }

    /// Access, expiry or networks changed, or renewed: its line is written again everywhere.
    func updatePhone(_ phone: PairedPhone) {
        var phones = workspace.settings.phones
        guard let i = phones.firstIndex(where: { $0.id == phone.id }) else { return }
        let narrower = phone.isNarrower(than: phones[i])
        phones[i] = phone
        setPhones(phones, removals: narrower ? pendingRemovals(of: [phone.id]) : workspace.settings.phoneRemovals)
        syncPhoneKeys()
        push.changed()
    }

    /// A chat changed: iPhones on this Mac's server ask again. Says nothing of what.
    func tellPhonesOfBots() {
        guard workspace.settings.phones.contains(where: { $0.access != .approve }) else { return }
        botNews.run(after: 0.2) { [weak self] in self?.subscription?.send(["t": "bots-changed"]) }
    }

    /// The lines of `phones` as they are on `on` (nil: every server) go too, where no connection replaces them now.
    func pendingRemovals(of phones: [UUID], on: Set<UUID>? = nil) -> [String: [UUID]] {
        var removals = workspace.settings.phoneRemovals
        for host in workspace.settings.hosts.map(\.id) where on?.contains(host) != false && !hosts.state(host).isConnected {
            let old = removals[host.uuidString] ?? []
            removals[host.uuidString] = old + phones.filter { !old.contains($0) }
        }
        return removals
    }

    /// What a server that waits for its update hears of iPhones: only whose lines must go or say less. One with shared chats
    /// only gets none until the update: older servers may not hold it to them.
    private func partingPhones(_ host: UUID) -> [String: Any]? {
        guard let server = workspace.settings.hosts.first(where: { $0.id == host }),
              let pending = workspace.settings.phoneRemovals[host.uuidString], !pending.isEmpty else { return nil }
        return Self.phonesMessage(workspace.settings.phones.filter { pending.contains($0.id) }, reach: server.phoneReach, remove: pending)
    }

    func partFromPhones(_ host: UUID) -> (message: [String: Any], answer: ([String: Any]?) -> Void)? {
        guard let message = partingPhones(host) else { return nil }
        phonesTold[host] = message as NSDictionary
        return (message, { [weak self] reply in
            // Changed meanwhile: told again (`partAgain`).
            guard let self, self.partingPhones(host) as NSDictionary? == message as NSDictionary else { return }
            self.notePhones(reply, to: message, at: host)
        })
    }

    /// Something changed while `host` heard the last of it: one connection more.
    func partAgain(_ host: UUID) {
        if hosts.state(host) == .needsUpdate(nil), let message = partingPhones(host), phonesTold[host] != message as NSDictionary { hosts.retry(host) }
    }

    /// Its lines go here at once and on each server now or when it next connects.
    func removePhone(_ id: UUID) {
        guard let phone = workspace.settings.phones.first(where: { $0.id == id }) else { return }
        var removals = workspace.settings.phoneRemovals
        removals[PairingInfo.Machine.thisMac, default: []].append(id)
        for place in phone.installed { removals[place, default: []].append(id) }
        for host in workspace.settings.hosts where !phone.installed.contains(host.id.uuidString) {
            // Sent but not confirmed: it may have landed.
            removals[host.id.uuidString, default: []].append(id)
        }
        setPhones(workspace.settings.phones.filter { $0.id != id }, removals: removals.mapValues { Array(Set($0)) })
        syncPhoneKeys()
        if workspace.settings.phones.isEmpty {
            metaSent = [:]
            metaRetries = [:]
        }
    }

    /// Writes the phones' lines here and on `host` (nil: every connected one), with removals that wait.
    /// `done` runs once every server asked has answered, or after `syncWait`.
    func syncPhoneKeys(host only: UUID? = nil, done: (() -> Void)? = nil) {
        if only == nil { writeMacPhoneKeys() }
        // 1 until every request is out: a reply may come at once (a host that just went away).
        var waiting = 1
        var finished = false
        let finish = {
            guard !finished else { return }
            finished = true
            done?()
        }
        for host in workspace.settings.hosts where only == nil || host.id == only {
            let key = host.id.uuidString
            let remove = workspace.settings.phoneRemovals[key] ?? []
            if hosts.state(host.id) == .needsUpdate(nil), !remove.isEmpty { hosts.retry(host.id) }
            guard !workspace.settings.phones.isEmpty || !remove.isEmpty, case .connected = hosts.state(host.id) else { continue }
            waiting += 1
            let message = Self.phonesMessage(workspace.settings.phones, reach: host.phoneReach, remove: remove, guests: guests(on: host.id))
            hosts.request(host.id, message) { [weak self] reply in
                waiting -= 1
                defer { if waiting == 0 { finish() } }
                self?.notePhones(reply, to: message, at: host.id)
            }
        }
        waiting -= 1
        if waiting == 0 { return finish() }
        if done != nil { DispatchQueue.main.asyncAfter(deadline: .now() + Self.syncWait) { finish() } }
    }

    static let syncWait: TimeInterval = 8

    /// A server's `phones` request: each phone's line from where that server lets iPhones in. Whoever only chats has one
    /// where a bot shared with them runs (`guests`), and may have had more before.
    static func phonesMessage(_ phones: [PairedPhone], reach: PhoneReach, remove: [UUID], guests: Set<UUID> = []) -> [String: Any] {
        let out = phones.filter { $0.access == .chats && !guests.contains($0.id) }.map(\.id)
        let set = phones.filter { !out.contains($0.id) }
        return ["t": "phones", "set": set.map { $0.grant(on: reach).wire }, "remove": Set(remove + out).subtracting(set.map(\.id)).map(\.uuidString).sorted()]
    }

    /// This Mac's file holds the paired phones' lines; it drops only lines of phones removed here (another
    /// Mac using this one as a server writes its own).
    private func writeMacPhoneKeys() {
        guard let home = env.phoneHome else { return }
        let existing = AuthorizedKeys.phones(in: (try? String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8)) ?? "")
        let phones = workspace.settings.phones
        let removing = Set(workspace.settings.phoneRemovals[PairingInfo.Machine.thisMac] ?? []).subtracting(phones.map(\.id))
        var set: [UUID: String] = [:]
        if let server = env.serverBinary {
            if !AuthorizedKeys.usable(server: server) { Diag.log("Corral: iPhones can't run \(server): its path has spaces or shell characters") }
            for p in phones { set[p.id] = AuthorizedKeys.line(for: p.grant, server: server) }
        }
        // A phone without a line now (no usable server binary) loses its old one: it named another binary.
        let lineless = existing.intersection(phones.map(\.id)).subtracting(set.keys)
        do {
            try AuthorizedKeys.apply(home: home, set: set, remove: removing.union(lineless))
            notePhones(installed: Set(set.keys), at: PairingInfo.Machine.thisMac, removed: removing.union(lineless))
        } catch {
            Diag.log("Corral: can't write authorized_keys: \(error.localizedDescription)")
        }
        checkOpenPhones()
    }

    /// What iPhones have open here was let in by their lines as they were.
    private func checkOpenPhones() { subscription?.send(["t": "phones-check", "id": 0]) }

    /// `host`'s answer to `message`: what it confirmed is done.
    private func notePhones(_ reply: [String: Any]?, to message: [String: Any], at host: UUID) {
        guard let there = reply?["installed"] as? [String] else { return }
        let set = (message["set"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }, removed = message["remove"] as? [String] ?? []
        func ids(_ list: [String]) -> Set<UUID> { Set(list.compactMap(UUID.init(uuidString:))) }
        let installed = ids(there)
        notePhones(installed: installed, at: host.uuidString, removed: ids(removed).subtracting(installed).union(ids(set).intersection(installed)))
    }

    /// Which phones have a line at `place` now; `removed`: removals that are done.
    private func notePhones(installed: Set<UUID>, at place: String, removed: Set<UUID>) {
        var phones = workspace.settings.phones
        for i in phones.indices {
            phones[i].installed.removeAll { $0 == place }
            if installed.contains(phones[i].id) { phones[i].installed.append(place) }
        }
        var removals = workspace.settings.phoneRemovals
        if let left = removals[place]?.filter({ !removed.contains($0) }) {
            removals[place] = left.isEmpty ? nil : left
        }
        setPhones(phones, removals: removals)
    }

    /// At launch: the app may have moved since its lines were written (they name its server binary).
    func syncPhoneKeysAtLaunch() {
        guard !workspace.settings.phones.isEmpty || workspace.settings.phoneRemovals[PairingInfo.Machine.thisMac] != nil else { return }
        writeMacPhoneKeys()
    }

    /// Servers leaving Settings: their phone lines go while they're still connected; what's kept for them
    /// here goes either way (a server added again is a new one).
    func phonesHostsRemoved(_ removed: Set<UUID>) {
        guard !removed.isEmpty else { return }
        let keys = Set(removed.map(\.uuidString))
        for host in removed { phonesTold[host] = nil }
        push.removing(removed)
        let ids = workspace.settings.phones.map(\.id)
        for host in removed {
            let pending = workspace.settings.phoneRemovals[host.uuidString] ?? []
            guard !(ids + pending).isEmpty, case .connected = hosts.state(host) else { continue }
            hosts.request(host, ["t": "phones", "remove": (ids + pending).map(\.uuidString)]) { _ in }
        }
        var phones = workspace.settings.phones
        for i in phones.indices {
            phones[i].installed.removeAll(where: keys.contains)
            phones[i].pushStale = phones[i].push?.key
        }
        setPhones(phones, removals: workspace.settings.phoneRemovals.filter { !keys.contains($0.key) })
    }

    /// When each phone last connected: the newest any server (this Mac's too) has seen. Advisory: a full
    /// client can report any phone of that machine.
    func refreshPhonesSeen() {
        guard !workspace.settings.phones.isEmpty else { return }
        let take: ([String: Any]?) -> Void = { [weak self] reply in
            guard let self, let seen = reply?["seen"] as? [String: Double] else { return }
            // Its clock may differ from this Mac's: how long ago, by its own "now".
            let now = Date()
            let skew = (reply?["now"] as? Double).map { now.timeIntervalSince1970 - $0 } ?? 0
            var phones = self.workspace.settings.phones
            for i in phones.indices {
                guard let t = seen[phones[i].id.uuidString] else { continue }
                let date = min(Date(timeIntervalSince1970: t + skew), now)
                if phones[i].lastSeen.map({ $0 < date }) ?? true { phones[i].lastSeen = date }
            }
            self.setPhones(phones, removals: self.workspace.settings.phoneRemovals)
        }
        askServer(["t": "phones-seen"], done: take)
        for host in workspace.settings.hosts {
            guard case .connected = hosts.state(host.id) else { continue }
            hosts.request(host.id, ["t": "phones-seen"], take)
        }
    }

    /// A server came back: its keys and what its sessions are.
    func phonesHostConnected(_ host: UUID) {
        syncPhoneKeys(host: host)
        schedulePhoneMachines()
        metaSent = metaSent.filter { workspace.sessions[$0.key]?.host != host }
        metaRetries = metaRetries.filter { workspace.sessions[$0.key]?.host != host }
        schedulePhoneMeta(nil)
    }

    /// A new connection to this Mac's server (it may be a new run, which knows nothing).
    func phonesServerConnected() {
        machinesSent = nil
        checkOpenPhones()
        push.connected(nil)
        schedulePhoneMachines()
        metaSent = metaSent.filter { workspace.sessions[$0.key]?.host != nil }
        // A new server run: sessions that ran out of retries get them again.
        metaRetries = metaRetries.filter { workspace.sessions[$0.key]?.host != nil }
        schedulePhoneMeta(nil)
    }

    // MARK: Meta

    func schedulePhoneMeta(_ id: UUID?) {
        guard !workspace.settings.phones.isEmpty else { return }
        if let id { metaDirty?.insert(id) } else { metaDirty = nil }
        metaSync.run { [weak self] in self?.syncPhoneMeta() }
    }

    /// Every session's place in the sidebar (depth first), so the phone lists them in the same order.
    func sidebarOrder() -> [UUID: Int] {
        var order: [UUID: Int] = [:]
        func walk(_ items: [TreeItem]) {
            for item in items {
                switch item {
                case .session(let id): order[id] = order.count
                case .folder(_, let children): walk(children)
                }
            }
        }
        walk(workspace.tree)
        return order
    }

    /// What the phone shows for a session besides its status.
    func phoneMeta(_ id: UUID, _ r: SessionRecord, order: [UUID: Int] = [:]) -> [String: String] {
        var m: [String: String] = ["title": r.displayTitle, "agent": r.agent.rawValue]
        if let n = order[id] { m["order"] = String(n) }
        if let name = r.givenName { m["name"] = name }
        if let p = workspace.parent(of: id), let parent = p { m["folder"] = folderPath(parent) }
        if let conversation = r.agentSessionId { m["conversation"] = conversation }
        if isHeld(id) { m["hidden"] = "1" }
        // For notifications while this Mac is away.
        if let seat = bots.seat(session: id) {
            (m["bot"], m["botId"], m["room"], m["thread"]) = (bots.bot(seat.bot)?.name, seat.bot.uuidString, seat.place.room.uuidString, seat.place.thread?.uuidString)
            if seat.tidying != nil { m["mute"] = "1" }
        }
        if r.spawned == true, workspace.settings.quietSpawned { m["quiet"] = "1" }
        if r.bgJobId != nil, live[id]?.status.activity == .working { m["atWork"] = "1" }
        return m
    }

    /// Sends each server what changed for its sessions, one request per server.
    /// After a server restart sessions come back a couple at a time, over many seconds: retries wait
    /// 1, 2, 4, 8, 16 and 30 s (about a minute in all).
    static let maxMetaRetries = 6
    static func metaRetryDelay(_ attempt: Int) -> TimeInterval { min(30, pow(2, Double(attempt - 1))) }

    func syncPhoneMeta() {
        let dirty = metaDirty
        metaDirty = []
        guard !workspace.settings.phones.isEmpty else { return }
        var local: [[String: Any]] = [], remote: [UUID: [[String: Any]]] = [:]
        let ids = dirty.map { Array($0) } ?? Array(workspace.sessions.keys)
        let order = sidebarOrder()
        for id in ids {
            guard let r = workspace.sessions[id], r.closedAt == nil || isHeld(id),
                  r.host != nil || r.serverHosted == true else {
                metaSent[id] = nil
                metaRetries[id] = nil
                continue
            }
            if let h = r.host, !hosts.state(h).isConnected { continue }
            let fields = phoneMeta(id, r, order: order), sent = metaSent[id] ?? [:]
            guard fields != sent else { continue }
            var entry: [String: Any] = ["session": id.uuidString]
            for (k, v) in fields where sent[k] != v { entry[k] = v }
            for k in sent.keys where fields[k] == nil { entry[k] = "" }
            metaSent[id] = fields
            if let h = r.host { remote[h, default: []].append(entry) } else { local.append(entry) }
        }
        if dirty == nil {
            metaSent = metaSent.filter { workspace.sessions[$0.key] != nil }
            metaRetries = metaRetries.filter { workspace.sessions[$0.key] != nil }
        }
        // Not delivered: sent again next time.
        func forget(_ entries: [[String: Any]]) {
            for e in entries { if let id = (e["session"] as? String).flatMap(UUID.init(uuidString:)) { metaSent[id] = nil } }
        }
        // Sessions the server doesn't run yet (a pane's spawn may come after this): sent again shortly.
        func answered(_ entries: [[String: Any]], _ reply: [String: Any]?) {
            guard let reply else { return forget(entries) }
            let asked = Set(entries.compactMap { ($0["session"] as? String).flatMap(UUID.init(uuidString:)) })
            let unknown = Set((reply["unknown"] as? [String] ?? []).compactMap(UUID.init(uuidString:))).intersection(asked)
            for e in entries {
                if let id = (e["session"] as? String).flatMap(UUID.init(uuidString:)), !unknown.contains(id) { metaRetries[id] = nil }
            }
            guard !unknown.isEmpty else { return }
            var again: [UUID] = []
            for id in unknown {
                metaSent[id] = nil
                let n = (metaRetries[id] ?? 0) + 1
                metaRetries[id] = n
                // Past the cap the next status or structure change sends it again.
                if n <= Self.maxMetaRetries { again.append(id) }
            }
            for id in again where metaRetryPending.insert(id).inserted {
                let delay = Self.metaRetryDelay(metaRetries[id] ?? 1) * metaRetryScale
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.metaRetryPending.remove(id)
                    self?.schedulePhoneMeta(id)
                }
            }
        }
        if !local.isEmpty {
            askServer(["t": "meta", "owner": bots.store.owner.uuidString, "sessions": local]) { answered(local, $0) }
        }
        for (host, entries) in remote {
            hosts.request(host, ["t": "meta", "owner": bots.store.owner.uuidString, "sessions": entries]) { answered(entries, $0) }
        }
    }
}

extension SessionManager {
    // MARK: Pairing code

    /// Each phone's current pairing code goes to this Mac's server, which hands a phone its own when it
    /// connects (`machines`): a server added later reaches the phone without scanning again, one removed
    /// leaves it. Only this Mac does it: the phone trusts what the Mac it paired with says, over the
    /// connection pinned in person. `known`: every machine the phone may keep, offline servers included.
    func schedulePhoneMachines() {
        machinesSync.run(after: 0.3) { [weak self] in self?.syncPhoneMachines() }
    }

    static let noMachines = try? JSONSerialization.data(withJSONObject: [] as [Any], options: .sortedKeys)

    private func syncPhoneMachines() {
        guard env.serverSocket != nil else { return }
        machinesGeneration += 1
        let generation = machinesGeneration
        let servers = workspace.settings.hosts.map(\.id), known = [PairingInfo.Machine.thisMac] + servers.map(\.uuidString)
        if workspace.settings.phones.isEmpty, machinesSent == Self.noMachines { return }
        // Resolving servers can take seconds: an older pass finishing late is dropped.
        pairingInfos(for: workspace.settings.phones) { [weak self] infos in
            guard let self, generation == self.machinesGeneration else { return }
            let guests = servers.map { (host: $0.uuidString, phones: self.guestRooms(on: $0)) }
            // Someone else's hears only of the servers its bots are on.
            let chats = Dictionary(self.workspace.settings.phones.filter { $0.access == .chats }.map { p in
                (p.id, [PairingInfo.Machine.thisMac] + guests.filter { $0.phones[p.id] != nil }.map(\.host))
            }) { a, _ in a }
            let lists: [[String: Any]] = infos.keys.sorted { $0.uuidString < $1.uuidString }.map {
                ["phone": $0.uuidString, "code": infos[$0]!.qr, "known": chats[$0] ?? known]
            }
            let data = try? JSONSerialization.data(withJSONObject: lists, options: .sortedKeys)
            guard data != self.machinesSent else { return }
            self.askServer(["t": "machines-set", "lists": lists]) { [weak self] reply in
                guard let self, generation == self.machinesGeneration, reply?["t"] as? String == "machines-set" else { return }
                self.machinesSent = data
            }
        }
    }

    /// The machines `phone` may reach, for the code it scans: this Mac (when Remote Login has host keys)
    /// and each connected server, its address as ssh resolves it. Off the main thread for ssh -G.
    func pairingInfo(for phone: PairedPhone, _ done: @escaping (PairingInfo) -> Void) {
        pairingInfos(for: [phone]) { done($0[phone.id] ?? PairingInfo(phone: phone.id, machines: [])) }
    }

    /// The same for several phones, each server resolved once.
    func pairingInfos(for phones: [PairedPhone], _ done: @escaping ([UUID: PairingInfo]) -> Void) {
        let keys = env.sshHostKeys().compactMap(SSHFingerprint.of)
        let addresses = env.localAddresses()
        let wanted = Set(phones.flatMap(\.installed))
        let servers: [(RemoteHost, HostInfo)] = workspace.settings.hosts.compactMap { host in
            guard wanted.contains(host.id.uuidString), case .connected(let info) = hosts.state(host.id),
                  !info.hostKeys.isEmpty else { return nil }
            return (host, info)
        }
        let environment = hosts.environment()
        DispatchQueue.global(qos: .userInitiated).async {
            // NSHost can wait on DNS.
            let name = Host.current().localizedName ?? "Mac"
            let remote = servers.compactMap { host, info -> PairingInfo.Machine? in
                guard let r = host.resolved(environment: environment) else { return nil }
                let user = r.user ?? host.user ?? (info.home as NSString).lastPathComponent
                // Only keys this Mac's own ssh checked (known_hosts): what the server reports alone could
                // come from someone in between. A server reached without one is left out of the code.
                let keys = info.hostKeys.compactMap(SSHFingerprint.of).filter(r.known.contains)
                guard !keys.isEmpty else { return nil }
                // Only what its line lets in: over Tailscale only, its own address isn't the phone's way there.
                var addresses = info.tailnet
                if host.phoneReach != .tailnet, !addresses.contains(r.address) { addresses.append(r.address) }
                guard !addresses.isEmpty else { return nil }
                return .init(id: host.id.uuidString, name: host.name, user: user, port: r.port, addresses: addresses, hostKeys: keys)
            }
            var infos: [UUID: PairingInfo] = [:]
            for phone in phones {
                var machines: [PairingInfo.Machine] = []
                let here = addresses.tailnet + (phone.lan ? addresses.lan : [])
                if !keys.isEmpty, !here.isEmpty {
                    machines.append(.init(id: PairingInfo.Machine.thisMac, name: name, user: NSUserName(), port: 22, addresses: here, hostKeys: keys))
                }
                infos[phone.id] = PairingInfo(phone: phone.id, machines: machines + remote.filter { phone.installed.contains($0.id) })
            }
            DispatchQueue.main.async { done(infos) }
        }
    }
}

/// Whether this Mac's sshd answers (System Settings › General › Sharing › Remote Login).
public enum RemoteLogin {
    public static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Sharing-Settings.extension")!

    public static func answers(port: UInt16 = 22, timeout: Int32 = 300) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&p, 1, timeout) > 0 else { return false }
        var err: Int32 = 0
        var len = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len)
        return err == 0
    }
}
