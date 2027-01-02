import AppKit
@testable import CorralCore
@testable import CorralKit
import Testing

/// Notifications on iPhones: when, what, and to which.
@MainActor
@Suite(.serialized)
struct PushTests {
    let notes = NotificationTests()
    let target = PushTarget(token: String(repeating: "ab", count: 32), sandbox: false, key: PushSeal.newKey())
    /// Another person's iPhone.
    var theirs: PushTarget { PushTarget(token: String(repeating: "cd", count: 32), sandbox: false, key: target.key) }

    /// One phone that gets notes.
    func fixture(_ access: PairedPhone.Access = .full, _ change: (inout PushSettings) -> Void = { _ in }, env: @escaping (inout ManagerEnvironment) -> Void = { _ in }) -> (Fixture, UUID) {
        let f = Fixture { $0.notifications = true; env(&$0) }
        let phone = f.manager.addPhone(key: PhoneTests.key(1), name: "P", access: access)
        var n = f.manager.workspace.settings.notifications
        (n.push.on, n.push.relay) = (true, "push.example.com")
        change(&n.push)
        f.manager.setNotifications(n)
        f.manager.setPush(target, phone: phone.id)
        return (f, phone.id)
    }

    func open(_ f: Fixture) -> [PushNote] { f.effects.pushes.compactMap { ($0["sealed"] as? String).flatMap { PushNote.open($0, key: target.key) } } }

    @Test func offUntilTurnedOn() async throws {
        let f = Fixture { $0.notifications = true }
        defer { f.cleanup() }
        let phone = f.manager.addPhone(key: PhoneTests.key(1), name: "P", access: .full)
        f.manager.setPush(target, phone: phone.id)
        f.effects.away = true
        let (a, _) = try notes.twoSessions(f)
        f.manager.apply(notes.hook("UserPromptSubmit"), to: a)
        f.manager.apply(notes.hook("PermissionRequest", message: "Bash: ls", tool: "Bash"), to: a)
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(f.effects.notes.count == 1 && f.effects.pushes.isEmpty)
    }

    @Test func awayTheyGetWhatTheMacWouldNotShow() async throws {
        let (f, id) = fixture()
        defer { f.cleanup() }
        f.effects.away = true
        let (_, b) = try notes.twoSessions(f)
        // The session on the Mac's screen, with nobody there.
        f.manager.apply(notes.hook("UserPromptSubmit"), to: b)
        f.manager.apply(notes.hook("PermissionRequest", message: "Bash: git push", tool: "Bash"), to: b)
        await waitUntil { f.effects.pushes.count == 1 }
        let note = try #require(open(f).first)
        #expect(f.effects.notes.isEmpty && note.subtitle == "Claude Code needs permission" && note.body == "Bash: git push")
        // It runs in Corral's window: nothing the phone could open.
        #expect(note.session == nil && f.effects.pushes[0]["sound"] as? Bool == true)
        await waitUntil { if case .sent? = f.manager.push.last[id] { true } else { false } }
        // Finished turns only when asked for.
        f.manager.apply(notes.hook("Stop"), to: b)
        try await Task.sleep(nanoseconds: 60_000_000)
        #expect(f.effects.pushes.count == 1)
        // The app is gone from the phone.
        f.effects.pushStatus = 410
        f.manager.push.test()
        await waitUntil { f.manager.workspace.settings.phones[0].push == nil }
        #expect(f.manager.workspace.settings.phones[0].push == nil && !f.manager.push.isOn)
    }

    func ask(_ f: Fixture, _ id: UUID, _ what: String = "Bash: ls") {
        f.manager.apply(notes.hook("UserPromptSubmit"), to: id)
        f.manager.apply(notes.hook("PermissionRequest", message: what, tool: "Bash"), to: id)
    }

    @Test(.ownsGlobals) func atTheMacTheyHearOnlyOnceTheUserLeft() async throws {
        PushDelivery.pause = 0.1
        defer { PushDelivery.pause = nil }
        let (f, _) = fixture { $0.details = false; $0.finished = true }
        defer { f.cleanup() }
        let (a, b) = try notes.twoSessions(f)
        // Still there, look after look.
        ask(f, a)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        #expect(f.effects.pushes.isEmpty)
        // Answered before leaving.
        f.manager.apply(.userSubmitted, to: a)
        f.effects.away = true
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(f.effects.pushes.isEmpty)
        // Left with it open, the one on screen too.
        for id in [a, b] {
            f.effects.away = false
            ask(f, id)
            f.effects.away = true
            await waitUntil { !f.effects.pushes.isEmpty }
            #expect(open(f).map(\.body) == [""] && f.effects.pushes[0]["collapse"] as? String == PushSeal.mark(id.uuidString, key: target.key))
            f.effects.pushes = []
            f.manager.apply(.userSubmitted, to: id)
        }
        // Finished on screen: read there if someone touched the Mac after it, else not.
        for (idle, told) in [(0.0, 0), (60.0, 1)] {
            (f.effects.away, f.effects.idle) = (false, idle)
            f.manager.apply(notes.hook("UserPromptSubmit"), to: b)
            f.manager.apply(notes.hook("Stop"), to: b)
            try await Task.sleep(nanoseconds: 1_100_000_000)
            #expect(f.effects.pushes.isEmpty)
            f.effects.idle = 500
            try await Task.sleep(nanoseconds: 300_000_000)
            #expect(f.effects.pushes.count == told, "idle \(idle)")
        }
    }

    @Test(.ownsGlobals) func aSleepingMacLeavesItToTheServers() async throws {
        PushDelivery.settle = 0.4
        defer { PushDelivery.settle = 8 }
        let (f, _) = fixture()
        defer { f.cleanup() }
        let (a, b) = try notes.twoSessions(f), push = f.manager.push
        // Lid closed on an open prompt: told as it goes to sleep.
        ask(f, a, "Bash: one")
        push.willSleep()
        await waitUntil { f.effects.pushes.count == 1 }
        #expect(open(f).map(\.body) == ["Bash: one"])
        #expect(!push.takes)
        // What comes in around waking up waits; what a server told, or what is answered, isn't told again.
        f.effects.away = true
        ask(f, b, "Bash: two")
        push.didWake()
        #expect(push.takes)
        ask(f, a, "Bash: three")
        push.toldElsewhere(b.uuidString, nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(f.effects.pushes.count == 1)
        await waitUntil { f.effects.pushes.count == 2 }
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(open(f).map(\.body) == ["Bash: one", "Bash: three"])
    }

    /// The server's word about a note may come after the next one about the same session.
    @Test(.ownsGlobals) func aNewerNoteOutlivesWordOfTheOneBefore() async throws {
        PushDelivery.settle = 0.2
        defer { PushDelivery.settle = 8 }
        let (f, _) = fixture()
        defer { f.cleanup() }
        let (a, _) = try notes.twoSessions(f), push = f.manager.push
        f.effects.away = true
        push.willSleep()
        push.didWake()
        ask(f, a, "Bash: one")
        ask(f, a, "Bash: two")
        push.toldElsewhere(a.uuidString, PushNote(title: "", body: "Bash: one").mark)
        await waitUntil { !f.effects.pushes.isEmpty }
        #expect(open(f).map(\.body) == ["Bash: two"])
    }

    @Test func anExpiredPhoneHearsNothingAndAKnownKeyIsReplaced() async throws {
        let (f, id) = fixture()
        defer { f.cleanup() }
        let host = RemoteHost(name: "box", target: "box", via: "cat")
        f.manager.setHosts([host])
        f.manager.setHosts([])
        #expect(f.manager.workspace.settings.phones[0].pushStale == target.key)
        #expect(f.manager.phonePush(target.wire, phone: id, from: nil)["state"] as? String == "renew" && f.manager.push.isOn)
        let new = PushTarget(token: target.token, sandbox: false, key: PushSeal.newKey())
        #expect(f.manager.phonePush(new.wire, phone: id, from: nil)["state"] as? String == "on" && f.manager.workspace.settings.phones[0].pushStale == nil)
        // An answer about an address it no longer has takes nothing away.
        f.effects.pushStatus = 410
        f.manager.push.test()
        f.manager.setPush(target, phone: id)
        try await Task.sleep(nanoseconds: 200_000_000)
        #expect(f.manager.workspace.settings.phones[0].push == target)
        var p = f.manager.workspace.settings.phones[0]
        p.renewed = Date(timeIntervalSinceNow: -100 * 86400)
        f.manager.updatePhone(p)
        #expect(!f.manager.push.isOn)
        let order = PushOrder(relay: URL(string: "https://a.b")!, settings: PushSettings(), machine: "m", phones: [.init(id: id, target: target, full: true, expires: p.expires)])
        #expect(order.targets(bots: false).isEmpty)
    }

    @Test func phonesSetItUpOverThisMacsServerOnly() throws {
        let f = Fixture(), id = f.manager.addPhone(key: PhoneTests.key(1), name: "P").id
        defer { f.cleanup() }
        func ask(_ fields: [String: Any], phone: UUID?, host: UUID? = nil) -> [String: Any] {
            var out: [String: Any] = [:]
            f.manager.phoneRequest(fields.merging(["cmd": "push"]) { $1 }, from: host, phone: phone, restricted: true) { out = $0 }
            return out
        }
        #expect(ask(target.wire, phone: nil)["ok"] as? Bool == false && ask(target.wire, phone: UUID())["ok"] as? Bool == false)
        #expect(ask(target.wire, phone: id, host: UUID())["ok"] as? Bool == false && ask(["token": "x"], phone: id)["ok"] as? Bool == false)
        #expect(f.manager.workspace.settings.phones[0].push == nil)
        #expect(ask(target.wire, phone: id)["state"] as? String == "macOff" && f.manager.workspace.settings.phones[0].push == target)
        var n = f.manager.workspace.settings.notifications
        n.push.on = true
        f.manager.setNotifications(n)
        #expect(ask(target.wire, phone: id)["state"] as? String == (PushRelay.standard == nil ? "noRelay" : "on"))
        n.push.relay = "push.example.com"
        f.manager.setNotifications(n)
        #expect(ask(target.wire, phone: id)["state"] as? String == "on")
        #expect(ask(["off": true], phone: id)["state"] as? String == "off" && f.manager.workspace.settings.phones[0].push == nil)
    }

    @Test func theSettings() throws {
        let f = Fixture { $0.notifications = true }
        defer { f.cleanup() }
        let pane = NotificationsPane(manager: f.manager)
        #expect(pane.pushSwitch.state == .off && !pane.relayField.isEnabled && pane.pushSwitches.allSatisfy { !$0.isEnabled } && !pane.pushTestButton.isEnabled)
        pane.pushSwitch.state = .on
        pane.pushChanged(pane.pushSwitch)
        #expect(f.manager.push.settings.on && pane.relayField.isEnabled)
        pane.relayField.stringValue = "http://push.example.com"
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(pane.relayRow.caption == "Enter an address that starts with https://.")
        pane.relayField.stringValue = " push.example.com "
        pane.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification))
        #expect(f.manager.push.settings.url?.host == "push.example.com" && pane.pushRow.caption.contains("Pair an iPhone"))
        pane.pushSwitches[1].state = .on
        pane.pushEntryChanged(pane.pushSwitches[1])
        #expect(f.manager.push.settings.finished)
        let id = f.manager.addPhone(key: PhoneTests.key(1), name: "P").id
        pane.refresh()
        #expect(pane.pushRow.caption.contains("Open Corral on the iPhone"))
        f.manager.setPush(target, phone: id)
        pane.refresh()
        #expect(pane.pushRow.caption == "P: on." && pane.pushTestButton.isEnabled)
        let push = f.manager.push.settings, phones = f.manager.workspace.settings.phones
        #expect(NotificationsPane.phonesCaption(push, phones, [id: .failed("No route.")], unable: ["box"])
                == "P: the last notification failed. No route. Install curl on box to get notifications from there.")
    }

    /// With the user at the Mac a waiting note is looked at again and again: by one timer, however often all are looked at meanwhile.
    @Test(.ownsGlobals) func aWaitingNoteHasOneTimer() async throws {
        (PushDelivery.settle, PushDelivery.pause) = (0.01, 0.2)
        defer { (PushDelivery.settle, PushDelivery.pause) = (8, nil) }
        nonisolated(unsafe) var looks = 0
        let (f, _) = fixture(env: { $0.userIdle = { looks += 1; return 0 } })
        defer { f.cleanup() }
        let (a, _) = try notes.twoSessions(f)
        ask(f, a)
        for _ in 0..<4 {
            f.manager.push.didWake()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        looks = 0
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect((1...6).contains(looks) && f.effects.pushes.isEmpty, "\(looks) looks")
    }

    @Test func aBotsMessage() async throws {
        for access in [PairedPhone.Access.full, .approve] {
            let (f, _) = fixture(access)
            defer { f.cleanup() }
            f.effects.away = true
            let bots = f.manager.bots
            try bots.save(Bot(name: "Ada"), soul: "x")
            let bot = bots.bots[0], place = BotPlace(room: bot.id)
            #expect(bots.tell("Hello **you**", from: bot.id, in: place))
            if access == .full {
                await waitUntil { !f.effects.pushes.isEmpty }
                let note = try #require(open(f).first)
                #expect(note.title == "Ada" && note.room == bot.id && note.session == nil && note.body.contains("Hello") && bots.unread(bot.id) == 1)
            } else {
                try await Task.sleep(nanoseconds: 100_000_000)
                #expect(f.effects.pushes.isEmpty)
            }
        }
    }

    @Test func anIPhonePairedAgainIsToldOnce() {
        let (f, _) = fixture()
        defer { f.cleanup() }
        let m = f.manager!, old = m.addPhone(key: PhoneTests.key(2), name: "Old"), new = m.addPhone(key: PhoneTests.key(3), name: "New")
        m.setPush(target, phone: old.id)
        m.setPush(target, phone: new.id)
        func has(_ p: PairedPhone) -> Bool { m.workspace.settings.phones.first { $0.id == p.id }?.push == target }
        #expect(!has(old) && has(new))
        // Both had it before this was so.
        var phones = m.workspace.settings.phones
        for i in phones.indices { phones[i].push = target }
        m.setPhones(phones, removals: [:])
        m.setPush(target, phone: new.id)
        #expect(!has(old) && has(new))
    }

    /// A server's word on what it told may come before this Mac learns of it itself. Another message still goes out.
    @Test(.ownsGlobals) func whatAServerToldIsntToldTwice() async throws {
        PushDelivery.settle = 0.3
        defer { PushDelivery.settle = 8 }
        let (f, _) = fixture()
        defer { f.cleanup() }
        f.effects.away = true
        let m = f.manager!, bots = m.bots, push = m.push
        try bots.save(Bot(name: "Ada"), soul: "x")
        let ada = bots.bots[0], place = BotPlace(room: ada.id), about = PushNote.about(bot: ada.id, room: ada.id, thread: nil)
        let guest = m.addPhone(key: PhoneTests.key(2), name: "G", access: .chats, shared: [.init(room: ada.id)], person: "Kim")
        m.setPush(theirs, phone: guest.id)
        push.toldElsewhere(about, PushNote(title: "", body: "Done").mark)
        #expect(bots.tell("Done", from: ada.id, in: place))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(f.effects.pushes.isEmpty)
        // The next with the same words is another.
        #expect(bots.tell("Done", from: ada.id, in: place))
        await waitUntil { f.effects.pushes.count == 2 }
        #expect(f.effects.pushes.count == 2)
        // Asleep: the server tells the guests too.
        push.willSleep()
        f.effects.pushes = []
        #expect(bots.tell("Night", from: ada.id, in: place))
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(f.effects.pushes.isEmpty)
        push.didWake()
        push.toldElsewhere(about, PushNote(title: "", body: "Night").mark)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(f.effects.pushes.isEmpty)
        // Asleep again before it had settled: told to all of them now.
        push.didWake()
        #expect(bots.tell("Late", from: ada.id, in: place))
        push.willSleep()
        await waitUntil { f.effects.pushes.count == 2 }
        #expect(f.effects.pushes.count == 2)
    }

    /// One raised while the connection was gone: told here, unless its server did.
    @Test(.ownsGlobals) func aPromptFromWhileItWasAway() async throws {
        PushDelivery.settle = 0.2
        defer { PushDelivery.settle = 8 }
        let (f, _) = fixture()
        defer { f.cleanup() }
        f.effects.away = true
        let (a, b) = try notes.twoSessions(f), m = f.manager!
        m.push.toldElsewhere(b.uuidString, nil)
        for id in [a, b] {
            for e in [HookEvent(agent: .claude, event: "UserPromptSubmit"), HookEvent(agent: .claude, event: "PermissionRequest", message: "Bash: ls", tool: "Bash")] {
                m.handleHook(HookWire.Message(surface: id, event: e), held: true)
            }
        }
        #expect(m.status(a)?.activity == .needsInput && f.effects.pushes.isEmpty)
        try await Task.sleep(nanoseconds: 600_000_000)
        #expect(f.effects.pushes.map { $0["collapse"] as? String } == [PushSeal.mark(a.uuidString, key: target.key)])
    }

    /// People a chat is shared with hear what bots say there, and nothing else, wherever the user is.
    @Test func sharedChatsNotifyTheirPeople() async throws {
        let (f, owner) = fixture()
        defer { f.cleanup() }
        f.effects.away = false
        let m = f.manager!, bots = m.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        try bots.save(Bot(name: "Ben"), soul: "x")
        let (ada, ben) = (bots.bots[0], bots.bots[1])
        let guest = m.addPhone(key: PhoneTests.key(2), name: "G", access: .chats, shared: [.init(room: ada.id)], person: "Kim")
        m.setPush(theirs, phone: guest.id)
        #expect(bots.tell("Not for them", from: ben.id, in: BotPlace(room: ben.id)))
        #expect(bots.tell("Hello", from: ada.id, in: BotPlace(room: ada.id)))
        await waitUntil { open(f).contains { $0.body.contains("Hello") } }
        try await Task.sleep(nanoseconds: 100_000_000)
        #expect(open(f).count { $0.room == ada.id } == 1 && !open(f).contains { $0.room == ben.id })
        let order = PushOrder(relay: URL(string: "https://a.b")!, settings: PushSettings(), machine: "m",
                              phones: [.init(id: owner, target: target, full: true)], guests: [.init(id: guest.id, target: target, full: false, rooms: [ada.id])])
        func note(_ room: UUID?, thread: UUID? = nil) -> PushNote { PushNote(title: "", body: "", room: room, thread: thread) }
        #expect(Array(order.guests(of: note(ada.id)).keys) == [guest.id] && order.guests(of: note(ben.id)).isEmpty && order.guests(of: note(nil)).isEmpty)
        #expect(order.guests(of: note(ada.id, thread: UUID())).isEmpty)
        #expect(Array(order.targets(bots: false).keys) == [owner])
    }
}
