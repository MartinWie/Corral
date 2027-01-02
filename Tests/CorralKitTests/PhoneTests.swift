import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Settings › Mobile: paired phones' keys in this Mac's authorized_keys (a temp home here) and what the
/// server is told about sessions for them.
@MainActor
struct PhoneTests {
    let modes = ServerModeTests()

    static func key(_ seed: UInt8) -> PhoneKey { PhoneKey(point: Data([0x04] + [UInt8](repeating: seed, count: 64)))! }

    @Test func pairingWritesRestrictedLinesHereAndRemovingTakesThemOut() throws {
        let server = ServerModeTests.FakeServer()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = modes.fixture(server) { $0.phoneHome = home.path }
        defer { f.cleanup() }
        let file = home.appendingPathComponent(".ssh/authorized_keys")
        // Another Mac using this one as a server wrote its phone's line: it stays.
        let other = PairedPhone(name: "Other Mac's", key: Self.key(9))
        try AuthorizedKeys.apply(home: home.path, set: [other.id: try #require(AuthorizedKeys.line(for: other.grant, server: "/x/corral-server"))], remove: [])
        let foreign = try String(contentsOf: file, encoding: .utf8)
        let phone = f.manager.addPhone(key: Self.key(1), name: "Test Phone")
        var text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix(foreign) && AuthorizedKeys.phones(in: text) == [other.id, phone.id])
        text = String(text.dropFirst(foreign.count))
        #expect(text.hasPrefix(#"restrict,command="/Apps/Corral.app/Contents/MacOS/corral-server stdio --phone \#(phone.id.uuidString.lowercased()) --approve-only""#))
        #expect(f.manager.workspace.settings.phones.first?.installed == [PairingInfo.Machine.thisMac])
        var full = try #require(f.manager.workspace.settings.phones.first)
        full.access = .full
        f.manager.updatePhone(full)
        text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("--phone \(phone.id.uuidString.lowercased())\",from=") && AuthorizedKeys.phones(in: text) == [other.id, phone.id])
        // Pairing the same key again replaces it.
        f.manager.addPhone(key: Self.key(1), name: "Again")
        #expect(f.manager.workspace.settings.phones.count == 1)
        f.manager.removePhone(try #require(f.manager.workspace.settings.phones.first?.id))
        #expect(try String(contentsOf: file, encoding: .utf8) == foreign)
        #expect(f.manager.workspace.settings.phones.isEmpty && f.manager.workspace.settings.phoneRemovals.isEmpty)
    }

    /// With a phone paired, the server gets each session's title, agent and folder once, and only what
    /// changed after that; without one it gets nothing.
    @Test func serverSessionsGetMetaOnlyWithAPhone() async throws {
        let server = ServerModeTests.FakeServer()
        let f = modes.fixture(server)
        defer { f.cleanup() }
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        let id = try #require(f.selected)
        func metas() -> [[String: Any]] {
            server.requests.filter { $0["t"] as? String == "meta" }.flatMap { $0["sessions"] as? [[String: Any]] ?? [] }
                .filter { $0["session"] as? String == id.uuidString }
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(metas().isEmpty)
        f.manager.addPhone(key: Self.key(2), name: "P")
        await waitUntil { !metas().isEmpty }
        #expect(metas().first?["agent"] as? String == "claude" && metas().first?["title"] is String)
        f.manager.rename(id, to: "Fix login")
        await waitUntil { metas().count == 2 }
        let second = try #require(metas().last)
        #expect(second["name"] as? String == "Fix login" && second["agent"] == nil)
    }

    /// Each phone's current code goes to this Mac's server (for the phone to fetch), with every saved
    /// machine as known; removing the last phone empties it.
    @Test func serverHoldsEachPhonesCurrentCode() async throws {
        let server = ServerModeTests.FakeServer()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpm-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let f = modes.fixture(server) { $0.phoneHome = home.path }
        defer { f.cleanup() }
        func sets() -> [[[String: Any]]] {
            server.requests.filter { $0["t"] as? String == "machines-set" }.map { $0["lists"] as? [[String: Any]] ?? [] }
        }
        let phone = f.manager.addPhone(key: Self.key(4), name: "P")
        await waitUntil { sets().last?.count == 1 }
        let list = try #require(sets().last?.first)
        #expect(list["phone"] as? String == phone.id.uuidString)
        #expect((list["code"] as? String).flatMap(PairingInfo.init(qr:))?.phone == phone.id)
        #expect(list["known"] as? [String] == [PairingInfo.Machine.thisMac])
        f.manager.removePhone(phone.id)
        await waitUntil { sets().last?.isEmpty == true }
    }

    /// A session the server never learns of is asked about a few more times, further apart, not for good.
    @Test func metaForAnUnknownSessionStopsRetrying() async throws {
        let server = ServerModeTests.FakeServer()
        let f = modes.fixture(server) {
            let plain = $0.serverRequest
            $0.serverRequest = { socket, m in
                guard m["t"] as? String == "meta" else { return plain(socket, m) }
                server.requests.append(m)
                return ["t": "ok", "unknown": (m["sessions"] as? [[String: Any]] ?? []).compactMap { $0["session"] }]
            }
        }
        defer { f.cleanup() }
        f.manager.metaRetryScale = 0.02
        #expect(SessionManager.metaRetryDelay(1) == 1 && SessionManager.metaRetryDelay(5) == 16 && SessionManager.metaRetryDelay(6) == 30)
        f.manager.newSession(agent: .claude, cwd: f.dir.path)
        f.manager.addPhone(key: Self.key(4), name: "P")
        let metas = { server.requests.filter { $0["t"] as? String == "meta" }.count }
        // A status change on the way (the launch, about 4 s in) sends it once more, by design.
        await waitUntil { metas() >= 1 + SessionManager.maxMetaRetries }
        try await Task.sleep(nanoseconds: 5_000_000_000)
        let settled = metas()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(metas() == settled && settled <= 3 + SessionManager.maxMetaRetries, "\(settled) then \(metas())")
    }

    /// A server leaving Settings takes what was kept for it: installed marks and waiting removals.
    @Test func removedServersLeaveNothingBehind() throws {
        let server = ServerModeTests.FakeServer()
        let f = modes.fixture(server)
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box")
        f.manager.setHosts([host])
        var phone = f.manager.addPhone(key: Self.key(3), name: "P")
        phone.installed = [PairingInfo.Machine.thisMac, host.id.uuidString]
        f.manager.setPhones([phone], removals: [host.id.uuidString: [UUID()]])
        f.manager.setHosts([])
        #expect(f.manager.workspace.settings.phones.first?.installed == [PairingInfo.Machine.thisMac])
        #expect(f.manager.workspace.settings.phoneRemovals.isEmpty)
    }

    /// A server's iPhone setting changed: its phones count as not set up there until it confirms the new
    /// line (a server offline keeps the old one meanwhile, and Settings › Mobile says so).
    @Test func changedServerSettingWaitsForTheServer() throws {
        let server = ServerModeTests.FakeServer()
        let f = modes.fixture(server)
        defer { f.cleanup() }
        var host = RemoteHost(name: "box", target: "box")
        let other = RemoteHost(name: "other", target: "other")
        f.manager.setHosts([host, other])
        var phone = f.manager.addPhone(key: Self.key(6), name: "P")
        phone.installed = [PairingInfo.Machine.thisMac, host.id.uuidString, other.id.uuidString]
        f.manager.setPhones([phone], removals: [:])
        host.name = "renamed"
        f.manager.setHosts([host, other])
        #expect(f.manager.workspace.settings.phones.first?.installed.count == 3)
        host.phones = .anywhere
        f.manager.setHosts([host, other])
        #expect(f.manager.workspace.settings.phones.first?.installed == [PairingInfo.Machine.thisMac, other.id.uuidString])
    }

    /// A server that waits for its update hears at once which iPhones may no longer log in there, or may do less, and
    /// nothing else. What it didn't confirm stays pending.
    @Test func aServerWaitingForItsUpdateStillTakesKeysAway() async throws {
        let f = modes.fixture(ServerModeTests.FakeServer())
        let fake = try FakeHost(in: f.dir, features: Array(RemoteHost.serverFeatures.dropLast()))
        let m = f.manager!, id = fake.host.id, place = id.uuidString
        defer { m.hosts.stopAll(); f.cleanup() }
        m.setHosts([fake.host])
        let room = UUID(), other = UUID()
        let made = [m.addPhone(key: Self.key(1), name: "Gone", access: .full), m.addPhone(key: Self.key(2), name: "Lost", access: .full),
                    m.addPhone(key: Self.key(3), name: "Mine", access: .full),
                    m.addPhone(key: Self.key(4), name: "Kim", access: .chats, shared: [.init(room: room), .init(room: other)])]
        m.setPhones(made.map { var p = $0; p.installed = [place]; return p }, removals: [:])
        let ids = made.map(\.id.uuidString)
        fake.keys = Set(ids)
        func phone(_ i: Int) -> PairedPhone { m.workspace.settings.phones.first { $0.id == made[i].id }! }
        func settled(_ count: Int) async {
            await waitUntil(timeout: 15) { fake.phones.count == count && m.hosts.state(id) == .needsUpdate(nil) }
        }

        // Removed while it was out of reach: told as it connects.
        m.removePhone(made[0].id)
        #expect(m.workspace.settings.phoneRemovals[place] == [made[0].id])
        m.hosts.connects = true
        m.hosts.sync([fake.host])
        await settled(1)
        #expect(fake.all == ["hello", "subscribe", "phones"] && fake.keys == Set(ids.dropFirst()))
        #expect(fake.phones[0].set.isEmpty && fake.phones[0].remove == [ids[0]] && m.workspace.settings.phoneRemovals[place] == nil)

        // Removed while it waits: one connection more.
        m.removePhone(made[1].id)
        await settled(2)
        #expect(fake.all == ["hello", "subscribe", "phones", "hello", "subscribe", "phones"] && fake.keys == [ids[2], ids[3]])
        #expect(m.workspace.settings.phoneRemovals[place] == nil)

        // Less access: its line says so. Someone else's with fewer chats has none there until the update.
        var mine = phone(2)
        mine.access = .approve
        m.updatePhone(mine)
        await settled(3)
        #expect(fake.phones[2].set == [ids[2]: "approve"] && fake.phones[2].remove.isEmpty && m.workspace.settings.phoneRemovals[place] == nil)
        var kim = phone(3)
        kim.shared.removeLast()
        m.updatePhone(kim)
        await settled(4)
        #expect(fake.phones[3].set.isEmpty && fake.phones[3].remove == [ids[3]] && fake.keys == [ids[2]])
        #expect(m.workspace.settings.phoneRemovals[place] == nil && !phone(3).installed.contains(place))

        // Nothing less: it isn't asked. It connects again with nothing to say.
        mine = phone(2)
        mine.name = "Renamed"
        mine.renewed = Date()
        m.updatePhone(mine)
        m.hosts.retry(id)
        await waitUntil(timeout: 15) { fake.got("hello") == 5 && m.hosts.state(id) == .needsUpdate(nil) }
        #expect(fake.phones.count == 4 && fake.got("subscribe") == 4)

        // Not confirmed: it stays pending, without trying on and on.
        fake.refuse(true)
        m.removePhone(made[2].id)
        await settled(5)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fake.phones.count == 5 && m.workspace.settings.phoneRemovals[place] == [made[2].id])
        fake.refuse(false)
        m.hosts.retry(id)
        await settled(6)
        #expect(fake.keys.isEmpty && m.workspace.settings.phoneRemovals[place] == nil)
        #expect(Set(fake.all) == ["hello", "subscribe", "phones"])
    }

    /// Where iPhones may log in from got narrower, and the hooks the server hands over on the way aren't lost.
    @Test func aNarrowerNetworkReachesAServerWaitingForItsUpdate() async throws {
        let f = modes.fixture(ServerModeTests.FakeServer())
        let fake = try FakeHost(in: f.dir, features: Array(RemoteHost.serverFeatures.dropLast()))
        let m = f.manager!, id = fake.host.id
        defer { m.hosts.stopAll(); f.cleanup() }
        var host = fake.host
        host.phones = .anywhere
        m.setHosts([host])
        let phone = m.addPhone(key: Self.key(1), name: "P", access: .full)
        let session = m.newSession(agent: .claude, host: id)
        m.launchReady(session)
        try fake.hold(try #require(HookWire.encode(surface: session.uuidString, agent: "claude", event: "UserPromptSubmit", payload: nil)))
        m.hosts.connects = true
        m.hosts.sync([host])
        await waitUntil(timeout: 15) { m.hosts.state(id) == .needsUpdate(nil) }
        #expect(fake.all == ["hello"] && m.live[session]?.status.activity != .working)
        host.phones = .tailnet
        m.setHosts([host])
        await waitUntil(timeout: 15) { fake.phones.count == 1 && m.hosts.state(id) == .needsUpdate(nil) }
        #expect(fake.phones.first?.set == [phone.id.uuidString: "full"] && m.workspace.settings.phoneRemovals[id.uuidString] == nil)
        #expect(m.live[session]?.status.activity == .working)
    }

    /// One that doesn't know iPhones has no key to lose: it hears nothing.
    @Test func aServerWithoutIPhonesHearsNothingOfThem() async throws {
        let f = modes.fixture(ServerModeTests.FakeServer())
        let fake = try FakeHost(in: f.dir, features: RemoteHost.serverFeatures.filter { $0 != "phones" })
        let m = f.manager!, id = fake.host.id
        defer { m.hosts.stopAll(); f.cleanup() }
        m.setHosts([fake.host])
        m.removePhone(m.addPhone(key: Self.key(1), name: "Gone").id)
        m.hosts.connects = true
        m.hosts.sync([fake.host])
        await waitUntil(timeout: 15) { m.hosts.state(id) == .needsUpdate(nil) }
        #expect(fake.all == ["hello"] && m.workspace.settings.phoneRemovals[id.uuidString]?.count == 1)
    }

    @Test func whatMakesAnIPhonesAccessNarrower() {
        var old = PairedPhone(name: "P", key: Self.key(1)), new = old
        old.access = .full
        #expect(new.isNarrower(than: old))
        new = old
        new.renewed = old.renewed.addingTimeInterval(60)
        #expect(!new.isNarrower(than: old) && old.isNarrower(than: new))
        new.expiryDays = nil
        #expect(!new.isNarrower(than: old) && old.isNarrower(than: new))
        let a = PairedPhone.Shared(room: UUID()), b = PairedPhone.Shared(room: UUID())
        (old.access, old.shared, new) = (.chats, [a], old)
        (new.access, new.shared) = (.chats, [a, b])
        #expect(!new.isNarrower(than: old) && old.isNarrower(than: new))
    }

    /// Last connected: read against the server's clock, never later than now, never going back; an old
    /// server's error changes nothing.
    @Test func lastSeenFollowsTheServersClock() throws {
        let server = ServerModeTests.FakeServer()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cpl-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        var answer: [String: Any]? = ["t": "error"]
        let f = modes.fixture(server) {
            $0.phoneHome = home.path
            let plain = $0.serverRequest
            $0.serverRequest = { socket, m in m["t"] as? String == "phones-seen" ? answer : plain(socket, m) }
        }
        defer { f.cleanup() }
        let phone = f.manager.addPhone(key: Self.key(3), name: "Test Phone")
        f.manager.refreshPhonesSeen()
        #expect(f.manager.workspace.settings.phones.first?.lastSeen == nil)
        // The server's clock runs a day ahead; it saw the phone an hour before its "now".
        let ahead = Date().timeIntervalSince1970 + 86400
        answer = ["t": "phones-seen", "now": ahead, "seen": [phone.id.uuidString: ahead - 3600]]
        f.manager.refreshPhonesSeen()
        let seen = try #require(f.manager.workspace.settings.phones.first?.lastSeen)
        #expect(abs(seen.timeIntervalSinceNow + 3600) < 60)
        // Older news doesn't move it back; no "now" (an older build): clamped to now.
        answer = ["t": "phones-seen", "seen": [phone.id.uuidString: ahead]]
        f.manager.refreshPhonesSeen()
        let clamped = try #require(f.manager.workspace.settings.phones.first?.lastSeen)
        #expect(clamped > seen && clamped <= Date())
        answer = ["t": "phones-seen", "now": ahead, "seen": [phone.id.uuidString: ahead - 7200]]
        f.manager.refreshPhonesSeen()
        #expect(f.manager.workspace.settings.phones.first?.lastSeen == clamped)
    }

    /// Each server gets the phones' lines for the networks it allows.
    @Test func serversGetLinesForHowThisMacReachesThem() throws {
        let phone = PairedPhone(name: "P", key: Self.key(5))
        let gone = UUID()
        let open = SessionManager.phonesMessage([phone], reach: .anywhere, remove: [gone])
        let set = try #require(open["set"] as? [[String: Any]])
        #expect(open["t"] as? String == "phones" && set.first?["anywhere"] as? Bool == true && open["remove"] as? [String] == [gone.uuidString])
        let strict = try #require(SessionManager.phonesMessage([phone], reach: .tailnet, remove: [])["set"] as? [[String: Any]])
        #expect(strict.first?["anywhere"] == nil && strict.first?["lan"] as? Bool == false)
        let near = try #require(SessionManager.phonesMessage([phone], reach: .lan, remove: [])["set"] as? [[String: Any]])
        #expect(near.first?["lan"] as? Bool == true)
    }
}
