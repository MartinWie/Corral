import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

/// Messages taken back while they wait for their bots.
@MainActor
@Suite(.serialized) struct BotDeleteTests {
    let t = BotManagerTests()
    var bots: BotManager { t.bots }

    private func post(_ text: String, _ place: BotPlace) throws -> UUID { try #require(bots.post(text, in: place)) }
    /// The chats as the next start reads them.
    private func saved(_ room: UUID) -> [String] { BotStore(root: bots.store.root).messages(room).map(\.text) }

    @Test func oneThatWaitsLeavesTheChatAndTheQueue() async throws {
        defer { t.f.cleanup() }
        let (b, place, id) = try t.asked("one")
        let file = try #require(AttachedFile(root: bots.attachments.root, id: AttachedFile.newId(), name: "plan.txt"))
        try bots.attachments.adopt(Data("x".utf8), as: file)
        let second = try post(AttachedFile.message([file.mention(agent: nil)], "two"), place), third = try post("three", place)
        #expect(bots.deletable(place) == [second, third], "the first one runs")
        #expect(bots.delete(bots.messages(place)[0].id, in: place) != nil)
        #expect(bots.delete(second, in: place) == nil)
        #expect(t.texts(place) == ["one", "three"] && saved(b.id) == ["one", "three"] && bots.attachments.find(file) == nil)
        // An iPhone that got no answer sends it again.
        #expect(bots.post("two", in: place, id: second) == nil && BotStore(root: bots.store.root).state.deleted == [second])
        try await t.answer(b, place, "first")
        try await t.answer(b, place, "last")
        #expect(t.texts(place) == ["one", "three", "first", "last"] && t.typed("three", id) && !t.typed("two", id))
    }

    /// The menu was open while the turn before ended.
    @Test(.ownsGlobals) func oneItsBotHasJustBegunStays() async throws {
        let alert = Presenter.alert
        defer { t.f.cleanup(); Presenter.alert = alert }
        var told: [String] = []
        Presenter.alert = { a, _, _ in told.append(a.messageText) }
        let (b, place, id) = try t.asked("one")
        let second = try post("two", place)
        let w = BotsPageTests.window(t.f), chat = w.container.bots.chat
        w.showBots(place, focus: true)
        let row = try #require(chat.rows.first { $0.message.id == second }), press = try #require(row.onDelete)
        #expect(chat.rows[0].onDelete == nil)
        try await t.answer(b, place, "first")
        await waitUntil { t.typed("two", id) }
        press()
        #expect(told.count == 1 && t.texts(place) == ["one", "two", "first"] && bots.seats(place)[0].running?.message == second)
        chat.refresh()
        #expect(row.onDelete == nil)
    }

    @Test func inAChannelItLeavesEveryQueue() async throws {
        defer { t.f.cleanup() }
        let a = try t.bot("Ada"), b = try t.bot("Ben"), c = BotChannel(name: "team", members: [a.id, b.id]), place = BotPlace(room: c.id)
        bots.save(c)
        try _ = post("@everyone one", place)
        let second = try post("@everyone two", place)
        #expect(bots.seats(place).map(\.queue.count) == [1, 1] && bots.deletable(place) == [second])
        // One has begun, the other still waits.
        try await t.answer(a, place, "done")
        await waitUntil { bots.seats(place).first { $0.bot == a.id }?.running?.message == second }
        #expect(bots.deletable(place).isEmpty && bots.delete(second, in: place) != nil)
        let third = try post("@everyone three", place)
        #expect(bots.delete(third, in: place) == nil && !bots.seats(place).contains { $0.queue.contains { $0.message == third } })
        // Its thread would hang on nothing.
        let fourth = try post("@everyone four", place)
        try _ = post("@Ben and this", BotPlace(room: c.id, thread: fourth))
        #expect(!bots.deletable(place).contains(fourth))
    }

    @Test func oneThatCantBeTakenOffTheDiskStays() throws {
        defer { t.f.cleanup() }
        let (b, place, _) = try t.asked("one")
        let second = try post("two", place), rooms = bots.store.root.appendingPathComponent("rooms").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: rooms)
        #expect(bots.delete(second, in: place) != nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: rooms)
        #expect(t.texts(place) == ["one", "two"] && saved(b.id) == ["one", "two"] && bots.seats(place)[0].queue.count == 1)
    }

    /// For a bot on a server that is away, from the iPhone: everyone their own, the user any.
    @Test func anIPhoneTakesItsOwnBack() throws {
        let f = Fixture()
        defer { f.cleanup(); t.f.cleanup() }
        let m = f.manager!, bots = m.bots, host = RemoteHost(name: "box", target: "box")
        m.setHosts([host])
        try bots.save(Bot(name: "Ada", host: host.id), soul: "x")
        let place = BotPlace(room: bots.bots[0].id)
        let kim = PhoneViewer(author: BotAuthor(id: UUID(), name: "Kim"), rooms: [place.room: .distantPast]), user = PhoneViewer(author: nil, rooms: nil)
        func ask(_ cmd: String, _ viewer: PhoneViewer, _ id: UUID? = nil) -> [String: Any] {
            m.phoneBots(["cmd": cmd, "room": place.room.uuidString, "text": "x", "id": id?.uuidString ?? ""], from: nil, viewer) ?? [:]
        }
        func waits(_ viewer: PhoneViewer) -> [String] {
            (ask("bot-chat", viewer)["messages"] as? [[String: Any]] ?? []).filter { $0["waits"] as? Bool == true }.compactMap { $0["id"] as? String }
        }
        let mine = UUID(), theirs = UUID()
        _ = (ask("bot-post", user, mine), ask("bot-post", kim, theirs))
        #expect(waits(user) == [mine, theirs].map(\.uuidString) && waits(kim) == [theirs.uuidString])
        #expect(ask("bot-delete", kim, mine)["ok"] as? Bool == false && ask("bot-delete", kim, theirs)["ok"] as? Bool == true)
        #expect(ask("bot-delete", user, mine)["ok"] as? Bool == true && ask("bot-delete", user, mine)["ok"] as? Bool == true, "the answer may get lost")
        #expect(bots.messages(place).isEmpty && bots.seats(place).allSatisfy { bots.work($0) == nil })
    }

    @Test func aRightClickOffersIt() throws {
        defer { t.f.cleanup() }
        let (_, place, _) = try t.asked("Look at last night's build, please.")
        try _ = post("And write down what you find.", place)
        let w = BotsPageTests.window(t.f), chat = w.container.bots.chat
        w.showBots(place, focus: true)
        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(chat.rows.map { $0.menu(for: event)?.items.map(\.title) } == [nil, ["Copy", "Delete"]])
        #expect(chat.rows[1].accessibilityCustomActions()?.map(\.name) == ["Delete"])
        BotsPageTests.snapshot(w, "bots-waiting")
        chat.rows[1].menu(for: event)?.performActionForItem(at: 1)
        chat.refresh()
        #expect(chat.rows.count == 1)
    }
}
