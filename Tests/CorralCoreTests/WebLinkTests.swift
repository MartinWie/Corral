import CorralWire
import CryptoKit
import Foundation
import Testing
@testable import CorralCore

@Suite struct WebLinkTests {
    @Test func aLinkSaysWhereItLeads() throws {
        func real(_ text: String, _ url: String) -> String? { WebLink.realHost(text, URL(string: url)!) }
        #expect(real("the report", "https://evil.example/x") == nil && real("www.Bank.com", "https://bank.com/a") == nil)
        #expect(real("bank.com", "https://evil.example") == "evil.example" && real("https://bank.com/login", "https://evil.example") == "evil.example")
        #expect(real("see bank.com:443 now", "https://bank.com.evil.example") == "bank.com.evil.example")
        #expect(real("https://bank.com@evil.example/", "https://evil.example/") == nil && real("Version 2.0", "https://a.example") == nil)
        #expect(WebLink.isWeb(URL(string: "HTTPS://a.b")!) && !WebLink.isWeb(URL(string: "shortcuts://run")!) && !WebLink.isWeb(URL(string: "file:///etc")!))
    }

    /// Checked against CryptoKit; the same for the same chat, another for another phone.
    @Test func aNotesMarkTellsNothing() {
        let key = PushSeal.newKey(), mac = HMAC<SHA256>.authenticationCode(for: Data("room.bot".utf8), using: SymmetricKey(data: key))
        #expect(PushSeal.mark("room.bot", key: key) == String(mac.map { String(format: "%02x", $0) }.joined().prefix(32)))
        #expect(PushSeal.mark("room.bot", key: PushSeal.newKey()) != PushSeal.mark("room.bot", key: key))
    }

    @Test func aBotsWorkerStaysOneOverARestart() throws {
        var r = SessionRecord(cwd: "/w")
        r.fromBot = true
        #expect(try JSONDecoder().decode(SessionRecord.self, from: JSONEncoder().encode(r)).fromBot == true)
    }
}
