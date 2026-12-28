@testable import CorralCore
import Foundation
import Testing

struct PhonePairingTests {
    /// A valid-looking uncompressed point (the curve check is the Mac's, with CryptoKit).
    static func point(_ seed: UInt8) -> Data { Data([0x04] + (0..<64).map { UInt8(truncatingIfNeeded: Int($0) &* 7 &+ Int(seed)) }) }

    @Test func keysRoundTripAndRejectOtherShapes() throws {
        let key = try #require(PhoneKey(point: Self.point(1)))
        #expect(key.openSSH.hasPrefix("ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTY"))
        #expect(PhoneKey(openSSH: key.openSSH + " comment") == key)
        #expect(key.point == Self.point(1))
        #expect(PhoneKey(point: Data([0x04] + [UInt8](repeating: 1, count: 63))) == nil)
        #expect(PhoneKey(point: Data([0x02] + [UInt8](repeating: 1, count: 64))) == nil)
        #expect(PhoneKey(openSSH: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl") == nil)
        // Extra bytes after the point, or a type that lies.
        let padded = (key.blob + Data([0])).base64EncodedString()
        #expect(PhoneKey(openSSH: "ecdsa-sha2-nistp256 " + padded) == nil)
        #expect(PhoneKey(openSSH: "ecdsa-sha2-nistp384 " + key.blob.base64EncodedString()) == nil)
        let data = try JSONEncoder().encode(key)
        #expect(try JSONDecoder().decode(PhoneKey.self, from: data) == key)
    }

    /// What sshd offers a client that tried nothing yet; passwords count through keyboard-interactive too.
    @Test func loginMethodsComeFromSSHsRefusal() {
        let keys = SSHLoginMethods.parse("Warning: added.\nme@127.0.0.1: Permission denied (publickey).\n")
        #expect(keys == ["publickey"] && !SSHLoginMethods.takesPasswords(keys!))
        let both = SSHLoginMethods.parse("me@127.0.0.1: Permission denied (publickey,password,keyboard-interactive).")
        #expect(both.map(SSHLoginMethods.takesPasswords) == true)
        #expect(SSHLoginMethods.parse("me@127.0.0.1: Permission denied (publickey,keyboard-interactive).").map(SSHLoginMethods.takesPasswords) == true)
        #expect(SSHLoginMethods.parse("ssh: connect to host 127.0.0.1 port 22: Connection refused") == nil)
    }

    @Test func wordsAreSixStableAndDiffer() throws {
        let a = try #require(PhoneKey(point: Self.point(1))), b = try #require(PhoneKey(point: Self.point(2)))
        #expect(a.words.count == 6 && a.words == a.words)
        #expect(a.words != b.words)
        #expect(PhoneWords.all.count == 7776 && Set(PhoneWords.all).count == 7776)
    }

    @Test func qrCarriesKeyAndCleanName() throws {
        let text = PhoneQR.encode(point: Self.point(3), name: "Kim’s iPhone: 15")
        let (key, name, person) = try #require(PhoneQR.decode(text))
        #expect(person.isEmpty && PhoneQR.decode(PhoneQR.encode(point: Self.point(3), name: "P", person: "Kim: A"))?.person == "Kim: A")
        #expect(key == PhoneKey(point: Self.point(3)))
        #expect(name == "Kim’s iPhone: 15")
        #expect(PhoneQR.decode("corral-phone:1:AAAA:x") == nil)
        #expect(PhoneQR.decode("other:" + text) == nil)
        let sneaky = PhoneQR.prefix + text.dropFirst(PhoneQR.prefix.count).split(separator: ":")[0] + ":a%0Ab%1Bc%E2%80%AEd"
        #expect(PhoneQR.decode(sneaky)?.name == "abcd")
    }

    /// Shared chats have a command of their own, and a changed line is told from one that only moved.
    @Test func sharedChatsHaveTheirOwnLine() throws {
        var phone = PairedPhone(name: "P", key: try #require(PhoneKey(point: Self.point(5))), renewed: Date(timeIntervalSince1970: 1_800_000_000))
        let bin = "/opt/corral/bin/corral-server"
        let watching = try #require(AuthorizedKeys.line(for: phone.grant, server: bin))
        let room = UUID()
        phone.access = .chats
        phone.shared = [.init(room: room, since: Date(timeIntervalSince1970: 5))]
        let line = try #require(AuthorizedKeys.line(for: phone.grant, server: bin))
        #expect(line.contains(#"corral-server chats --phone \#(phone.id.uuidString.lowercased())""#) && !line.contains("stdio"))
        #expect(phone.rooms == [room: Date(timeIntervalSince1970: 5)])
        func rule(_ l: String) -> AuthorizedKeys.Rule? { AuthorizedKeys.rule(of: phone.id, in: "ssh-ed25519 AAAA me\n" + l + "\n") }
        let now = try #require(rule(line)), before = try #require(rule(watching))
        #expect(now != before && now.onlyChats && !now.onlyWatches && before.onlyWatches && !before.onlyChats && AuthorizedKeys.rule(of: UUID(), in: line) == nil)
        // To the minute, as the line has it.
        #expect(try abs(#require(now.expires).timeIntervalSince(#require(phone.expires))) < 61 && !AuthorizedKeys.Rule(text: "", expires: nil).isOver)
        let moved = try #require(AuthorizedKeys.line(for: phone.grant, server: "/Apps/corral-server"))
        #expect(rule(moved) == now)
        let back = try JSONDecoder().decode(PairedPhone.self, from: JSONEncoder().encode(phone))
        #expect(back.shared == phone.shared && back.access == .chats)
        phone.access = .full
        #expect(phone.rooms == nil)
    }

    @Test func linesAreRestrictedAndReplaceOnlyTheirOwn() throws {
        var phone = PairedPhone(name: "Phone", key: try #require(PhoneKey(point: Self.point(4))),
                                renewed: Date(timeIntervalSince1970: 1_800_000_000))
        let utc = try #require(TimeZone(identifier: "UTC"))
        let line = try #require(AuthorizedKeys.line(for: phone.grant, server: "/opt/corral/bin/corral-server", timeZone: utc))
        let id = phone.id.uuidString.lowercased()
        #expect(line.hasPrefix(#"restrict,command="/opt/corral/bin/corral-server stdio --phone \#(id) --approve-only",from="100.64.0.0/10,fd7a:115c:a1e0::/48",expiry-time="202704"#))
        #expect(line.hasSuffix(phone.key.openSSH + " " + AuthorizedKeys.comment(phone.id)))
        // No "Z": OpenSSH before 9.1 skips a line with it.
        #expect(line.contains(#"expiry-time="202704150800" ecdsa"#))
        phone.access = .full
        phone.lan = true
        phone.expiryDays = nil
        let full = try #require(AuthorizedKeys.line(for: phone.grant, server: "/opt/corral/bin/corral-server"))
        #expect(full.contains(#"stdio --phone \#(id)",from="100.64.0.0/10,fd7a:115c:a1e0::/48,10.0.0.0/8"#) && !full.contains("expiry"))
        #expect(full.hasPrefix("restrict,"))
        for bad in ["", "rel/corral-server", "/a b/corral-server", "/a\"/x", "/a\\b", "/a\nb", "/a$(x)", "/a;b", "/a`b`", "/a'b"] {
            #expect(AuthorizedKeys.line(for: phone.grant, server: bad) == nil, "\(bad)")
        }

        let mine = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl me@laptop"
        let text = mine + "\n# note\n" + line + "\n"
        #expect(AuthorizedKeys.phones(in: text) == [phone.id])
        let replaced = AuthorizedKeys.updated(text, set: [phone.id: full], remove: [])
        #expect(replaced == mine + "\n# note\n" + full + "\n")
        #expect(AuthorizedKeys.updated(replaced, set: [:], remove: [phone.id]) == mine + "\n# note\n")
        #expect(AuthorizedKeys.updated("", set: [:], remove: [phone.id]) == "")
        // A file without a final newline keeps its last line whole.
        #expect(AuthorizedKeys.updated(mine, set: [phone.id: line], remove: []) == mine + "\n" + line + "\n")
    }

    /// A server's line lets the phone in from the networks that server allows (its setting, not the phone's).
    @Test func serversTakeThePhoneFromTheNetworksTheyAllow() throws {
        var phone = PairedPhone(name: "P", key: try #require(PhoneKey(point: Self.point(7))))
        phone.lan = true
        let server = "/x/corral-server"
        let tailnet = try #require(AuthorizedKeys.line(for: phone.grant(on: .tailnet), server: server))
        #expect(tailnet.contains(#"from="100.64.0.0/10,fd7a:115c:a1e0::/48""#), "the phone's own LAN choice is for this Mac")
        let lan = try #require(AuthorizedKeys.line(for: phone.grant(on: .lan), server: server))
        #expect(lan.contains(#"from="100.64.0.0/10,fd7a:115c:a1e0::/48,10.0.0.0/8"#))
        let open = try #require(AuthorizedKeys.line(for: phone.grant(on: .anywhere), server: server))
        #expect(!open.contains("from=") && open.hasPrefix(#"restrict,command="/x/corral-server stdio --phone"#))
        #expect(open.contains("--approve-only") && open.contains("expiry-time="))
        // The wire keeps it; an older grant without it stays limited.
        #expect(PhoneGrant(wire: phone.grant(on: .anywhere).wire)?.anywhere == true)
        #expect(PhoneGrant(wire: phone.grant.wire)?.anywhere == false && phone.grant.wire["anywhere"] == nil)

        // Saved per server; one saved before this setting existed allows its tailnet only.
        var host = RemoteHost(name: "box", target: "box")
        #expect(host.phoneReach == .tailnet)
        host.phones = .anywhere
        let back = try JSONDecoder().decode(RemoteHost.self, from: try JSONEncoder().encode(host))
        #expect(back.phoneReach == .anywhere)
        let old = try JSONDecoder().decode(RemoteHost.self, from: Data(#"{"id":"\#(host.id.uuidString)","name":"box","target":"box"}"#.utf8))
        #expect(old.phoneReach == .tailnet)
        let unknown = try JSONDecoder().decode(RemoteHost.self, from: Data(#"{"id":"\#(host.id.uuidString)","name":"box","target":"box","phones":"mars"}"#.utf8))
        #expect(unknown.phoneReach == .tailnet)

        // Settings from before: servers where a phone allowed on the local network is set up keep exactly that.
        var lanPhone = PairedPhone(name: "L", key: try #require(PhoneKey(point: Self.point(8))))
        lanPhone.lan = true
        let a = RemoteHost(name: "a", target: "a"), b = RemoteHost(name: "b", target: "b")
        lanPhone.installed = [a.id.uuidString]
        var settings = AppSettings()
        settings.hosts = [a, b]
        settings.phones = [lanPhone]
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        json["phonesPerServer"] = nil
        let migrated = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(migrated.hosts.map(\.phoneReach) == [.lan, .tailnet] && migrated.phonesPerServer)
        // Once saved with the setting, a server narrowed back to Tailscale stays so.
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved.hosts.map(\.phoneReach) == [.tailnet, .tailnet])
    }

    @Test func applyWritesWithSSHPermissions() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("cp-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: home) }
        let phone = PairedPhone(name: "P", key: try #require(PhoneKey(point: Self.point(5))))
        let line = try #require(AuthorizedKeys.line(for: phone.grant, server: "/x/corral-server"))
        try AuthorizedKeys.apply(home: home, set: [phone.id: line], remove: [])
        let fm = FileManager.default
        #expect((try fm.attributesOfItem(atPath: home + "/.ssh")[.posixPermissions] as? Int) == 0o700)
        #expect((try fm.attributesOfItem(atPath: home + "/.ssh/authorized_keys")[.posixPermissions] as? Int) == 0o600)
        #expect(try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8) == line + "\n")
        try AuthorizedKeys.apply(home: home, set: [:], remove: [phone.id])
        #expect(try String(contentsOfFile: home + "/.ssh/authorized_keys", encoding: .utf8) == "")
        #expect(try fm.contentsOfDirectory(atPath: home + "/.ssh") == ["authorized_keys"])
        // A file that isn't UTF-8 (a Latin-1 comment) is never rewritten from nothing.
        let latin = Data("ssh-ed25519 AAAA j".utf8) + Data([0xFC]) + Data("rgen@pc\n".utf8)
        try latin.write(to: URL(fileURLWithPath: home + "/.ssh/authorized_keys"))
        #expect(throws: (any Error).self) { try AuthorizedKeys.apply(home: home, set: [phone.id: line], remove: []) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: home + "/.ssh/authorized_keys")) == latin)
    }

    @Test func phonesSurviveSettingsAndTheWire() throws {
        var phone = PairedPhone(name: "P", key: try #require(PhoneKey(point: Self.point(6))))
        phone.installed = [PairingInfo.Machine.thisMac]
        var settings = AppSettings()
        settings.phones = [phone]
        settings.phoneRemovals = [UUID().uuidString: [UUID()]]
        let back = try JSONDecoder().decode(AppSettings.self, from: try JSONEncoder().encode(settings))
        #expect(back.phones == [phone] && back.phoneRemovals == settings.phoneRemovals)
        let wired = try #require(PhoneGrant(wire: phone.grant.wire))
        #expect(wired.id == phone.id && wired.key == phone.key && wired.access == .approve)
        #expect(abs((wired.expires?.timeIntervalSince1970 ?? 0) - (phone.expires?.timeIntervalSince1970 ?? 1)) < 1)
        #expect(PhoneGrant(wire: ["id": phone.id.uuidString, "key": "ssh-rsa AAAA"]) == nil)
    }

    /// Fingerprints match ssh-keygen's, read from a folder of host keys made for the test.
    @Test func hostKeyFingerprintsMatchOpenSSH() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chk-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        for type in ["ed25519", "ecdsa"] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = ["-q", "-t", type, "-N", "", "-C", "test", "-f", "\(dir)/ssh_host_\(type)_key"]
            try p.run()
            p.waitUntilExit()
        }
        let keys = SSHHostKeys.local(dir: dir)
        #expect(keys.count == 2 && keys.allSatisfy { !$0.hasSuffix("test") })
        for key in keys {
            let type = key.hasPrefix("ssh-ed25519") ? "ed25519" : "ecdsa"
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
            p.arguments = ["-lf", "\(dir)/ssh_host_\(type)_key.pub"]
            p.standardOutput = out
            try p.run()
            p.waitUntilExit()
            let printed = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: " ")[1]
            #expect(SSHHostKeys.fingerprint(key) == String(printed))
        }
        #expect(SSHHostKeys.fingerprint("ssh-ed25519 AAAAC3NzaC1yc2E=") == nil)
        let info = PairingInfo(phone: UUID(), machines: [.init(id: PairingInfo.Machine.thisMac, name: "Mac", user: "me", port: 22,
                                                               addresses: ["100.101.102.103"], hostKeys: keys.compactMap(SSHHostKeys.fingerprint))])
        #expect(PairingInfo(qr: info.qr) == info && info.qr.count < 1000)
        #expect(HostInfo(hello: ["instance": "i", "hostKeys": keys + ["junk"]])?.hostKeys == keys)
    }
}
