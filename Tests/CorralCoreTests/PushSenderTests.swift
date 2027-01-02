@testable import CorralCore
import Foundation
import Testing

@Suite struct PushSenderTests {
    final class Relay: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [Result<Int, PushSender.Failure>]
        private(set) var bodies: [[String: Any]] = []
        init(_ answers: [Result<Int, PushSender.Failure>] = []) { self.answers = answers }
        var sender: PushSender {
            var s = PushSender { [self] url, body in
                lock.withLock {
                    bodies.append((try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
                    bodies[bodies.count - 1]["url"] = url.absoluteString
                    return answers.isEmpty ? .success(200) : answers.removeFirst()
                }
            }
            s.pauses = [0.01, 0.01]
            return s
        }
    }

    let target = PushTarget(token: String(repeating: "ab", count: 32), sandbox: true, key: PushSeal.newKey())
    let relay = URL(string: "https://push.example.com/x")!

    #if canImport(CryptoKit)
    @Test func aNoteArrivesSealed() async throws {
        let r = Relay(), session = UUID()
        let note = PushNote(title: "Ada", subtitle: "#team", body: String(repeating: "ä🦀", count: 900), machine: "mac", session: session, date: Date(timeIntervalSince1970: 5))
        #expect(await r.sender.send(note, to: target, relay: relay, sound: true) == .sent)
        let m = try #require(r.bodies.first)
        #expect(m["url"] as? String == "https://push.example.com/x/v1/push" && m["token"] as? String == target.token && m["sandbox"] as? Bool == true)
        #expect(m["collapse"] as? String == PushSeal.mark(session.uuidString, key: target.key) && m["sound"] as? Bool == true)
        let sealed = try #require(m["sealed"] as? String), open = try #require(PushNote.open(sealed, key: target.key))
        #expect(sealed.count <= 3400 && open.title == "Ada" && open.session == session && open.body.hasSuffix("…") && open.date == note.date)
        #expect(PushNote.open(sealed, key: PushSeal.newKey()) == nil)
    }
    #endif

    @Test func itTriesAgainOnlyWhereThatHelps() async {
        let note = PushNote(title: "a", body: "b")
        func outcome(_ answers: [Result<Int, PushSender.Failure>]) async -> (PushSender.Outcome, Int) {
            let r = Relay(answers)
            return (await r.sender.send(note, to: target, relay: relay, sound: false), r.bodies.count)
        }
        var o = await outcome([.failure(.init("no route")), .success(502), .success(200)])
        #expect(o == (.sent, 3))
        o = await outcome([.success(410)])
        #expect(o == (.gone, 1))
        o = await outcome([.success(400)])
        #expect(o == (.failed("The relay refused it (400)."), 1))
        o = await outcome([.success(429), .success(503), .failure(.init("no route"))])
        #expect(o == (.failed("no route"), 3))
    }

    @Test func aNewerOneEndsTheOlder() async {
        let r = Relay([.success(500)]), room = UUID(), phone = UUID()
        var slow = r.sender
        slow.pauses = [30]
        let q = PushQueue(slow)
        let done: [(UUID, PushSender.Outcome)] = await withCheckedContinuation { k in
            q.send(PushNote(title: "a", body: "old", room: room), to: [phone: target], relay: relay, sound: false, on: .main) { _, _, _ in Issue.record("told of the old one") }
            Task {
                // The old one failed once and waits for its next try.
                for _ in 0..<1000 where r.bodies.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
                q.send(PushNote(title: "a", body: "new", room: room), to: [phone: target], relay: relay, sound: false, on: .main) { k.resume(returning: [($0, $2)]) }
            }
        }
        #expect(done.first?.1 == .sent && r.bodies.count == 2)
        for _ in 0..<100 where q.pending > 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        #expect(q.pending == 0)
    }

    @Test func curlReachesARelay() async throws {
        // Nothing listens there.
        guard case .failure = await PushSender.curl(URL(string: "http://127.0.0.1:9/v1/push")!, Data("{}".utf8)) else { Issue.record("answered"); return }
        let echo = await Subprocess.run(["/bin/cat"], environment: [:], timeout: 5, stdin: Data("in".utf8))
        #expect(echo.status == 0 && echo.out == Data("in".utf8))
        #expect(await Subprocess.run(["/bin/cat"], environment: [:], timeout: 5, stdin: Data(count: Subprocess.maxStdin + 1)).status != 0)
    }

    /// CORRAL_LIVE_RELAY: a relay (relay/) that passes on to something answering 200.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CORRAL_LIVE_RELAY"] != nil)) func throughARealRelay() async throws {
        let relay = try #require(PushRelay.url(ProcessInfo.processInfo.environment["CORRAL_LIVE_RELAY"] ?? ""))
        let long = PushNote(title: String(repeating: "ä", count: 300), subtitle: "s", body: String(repeating: "\u{1F980}\"\n", count: 900), session: UUID())
        #expect(await PushSender().send(long, to: target, relay: relay, sound: true) == .sent)
    }

    @Test func settingsAndAddresses() throws {
        #expect(PushRelay.url("push.example.com")?.absoluteString == "https://push.example.com" && PushRelay.url("http://localhost:8080") != nil)
        for typed in ["HTTPS://push.example.com/a", "Https://push.example.com/a"] { #expect(PushRelay.url(typed)?.absoluteString == "https://push.example.com/a", "\(typed)") }
        #expect(PushRelay.url("HTTP://LocalHost:8080")?.scheme == "http")
        for bad in ["", "HTTP://push.example.com", "http://push.example.com", "ftp://a.b", "https://u:p@a.b", "https://a.b/?q=1", "https://"] { #expect(PushRelay.url(bad) == nil, "\(bad)") }
        let s = try JSONDecoder().decode(NotificationSettings.self, from: Data(#"{"push":{"relay":"a.b","needs":"?"}}"#.utf8)).push
        #expect(!s.on && s.needs && s.bots && !s.finished && s.url?.host == "a.b" && !PushSettings().on)
        #expect(PushTarget(wire: target.wire) == target)
        #expect(PushTarget(wire: ["token": "zz", "key": target.key.base64EncodedString()]) == nil)
        #expect(PushTarget(wire: ["token": target.token, "key": "AAAA"]) == nil)
        var phone = PairedPhone(name: "P", key: try #require(PhoneKey(point: Data([4] + [UInt8](repeating: 1, count: 64)))))
        phone.push = target
        #expect(try JSONDecoder().decode(PairedPhone.self, from: JSONEncoder().encode(phone)).push == target)
    }
}
