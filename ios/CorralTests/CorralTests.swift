import AVFoundation
import CorralWire
import CryptoKit
import Foundation
import NIOSSH
import Synchronization
import Testing
import SwiftUI
import UserNotifications
@testable import Corral

/// Waits on the main actor until `check` holds (screens draw on a frame tick).
@MainActor
func eventually(_ seconds: Double = 5, _ check: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if check() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return check()
}

extension TerminalScreen {
    func text(_ y: Int) -> String { String(grid[y].text.characters).trimmingCharacters(in: .whitespaces) }
    func says(_ words: String) -> Bool { grid.indices.contains { text($0).contains(words) } }
}

/// One nobody is asked at.
func machine(_ id: String, _ pairing: UUID = UUID()) -> Machine {
    Machine(pairing: pairing, info: .init(id: id, name: id, user: "u", port: 22, addresses: ["a.example"], hostKeys: ["k"]))
}

@MainActor
struct TerminalScreenTests {
    @Test func serverReviewedPromptsShowAsCards() throws {
        let body = "Publish — Confirm\nDirectory: /demo\nbash: git push\n\nAllow once?"
        let fields: [String: Any] = ["session": UUID().uuidString, "agent": "pi", "activity": "needsInput",
                                     "detail": "Publish — Confirm", "need": "input", "terminalPrompt": true]
        let waiting = try #require(SessionStatus(fields))
        #expect(waiting.terminalPrompt && !waiting.asksPermission && waiting.canAllow)
        var offered = fields
        offered.merge(["need": "permission", "prompt": "token", "request": body, "choices": ["Yes", "No"]]) { $1 }
        let visible = try #require(SessionStatus(offered))
        #expect(visible.asksPermission && visible.prompt == "token" && visible.request == body)
        #expect(visible.choices == ["Yes", "No"] && visible.canAllow && !visible.answerableInList)
        offered["canAllow"] = false
        #expect(SessionStatus(offered)?.canAllow == false)
        let remote = Remote(machine: machine("demo"))
        let host = UIHostingController(rootView: PermissionCard(remote: remote, status: visible))
        host.safeAreaRegions = []
        let size = CGSize(width: 375, height: 340)
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        let png = try #require(image.pngData())
        Attachment.record(png, named: "confirm-card.png")
    }

    @Test func delayedReturnCannotCrossPrompts() throws {
        let fields: [String: Any] = ["session": UUID().uuidString, "agent": "pi", "activity": "needsInput",
                                     "detail": "Name", "promptGeneration": "first"]
        let input = try #require(SessionStatus(fields))
        #expect(input.acceptsDelayedSubmit(from: input))
        var next = input
        next.promptGeneration = "second"
        #expect(!next.acceptsDelayedSubmit(from: input))
        next.promptGeneration = nil
        #expect(!next.acceptsDelayedSubmit(from: input))
        let idle = try #require(SessionStatus(["session": input.id.uuidString, "agent": "claude", "activity": "idle"]))
        #expect(idle.acceptsDelayedSubmit(from: idle))
        var asks = fields
        asks.merge(["session": input.id.uuidString, "need": "permission", "prompt": "p"]) { $1 }
        let permission = try #require(SessionStatus(asks))
        #expect(!permission.acceptsDelayedSubmit(from: input))
    }

    @Test func drawsTextAndColors() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 4))
        screen.feed(Data("plain\r\n\u{1b}[1;31mred\u{1b}[0m after".utf8))
        #expect(await eventually { screen.text(1) == "red after" })
        #expect(screen.text(0) == "plain")
        let red = try #require(screen.grid[1].text.runs.first)
        #expect(red.inlinePresentationIntent == .stronglyEmphasized)
        #expect(red.foregroundColor != nil)
    }

    @Test func wideCharactersKeepColumns() async throws {
        let screen = try #require(TerminalScreen(cols: 10, rows: 2))
        screen.feed(Data("日本x".utf8))
        #expect(await eventually { screen.text(0) == "日本x" })
    }

    @Test func onlyDirtyRowsChange() async throws {
        let screen = try #require(TerminalScreen(cols: 10, rows: 3))
        screen.feed(Data("one\r\ntwo".utf8))
        #expect(await eventually { screen.text(1) == "two" })
        screen.feed(Data("\r\u{1b}[2Ktwo!".utf8))
        #expect(await eventually { screen.text(1) == "two!" })
        #expect(screen.text(0) == "one")
    }

    /// What scrolls keeps its row (only the new line is drawn), also below a line that stays, and each row is there once.
    @Test func scrollingMovesRows() async throws {
        let screen = try #require(TerminalScreen(cols: 10, rows: 6))
        screen.feed(Data("\u{1b}[2;6rtop\u{1b}[2;1Ha\r\n\u{1b}[31mb\u{1b}[0m\r\nsame\r\nsame\r\ne".utf8))
        #expect(await eventually { screen.text(5) == "e" })
        let before = screen.grid
        screen.feed(Data("\r\nf".utf8))
        #expect(await eventually { screen.text(5) == "f" })
        #expect((0..<6).map(screen.text) == ["top", "b", "same", "same", "e", "f"])
        #expect(screen.grid[0] == before[0] && screen.grid[1] == before[2] && screen.grid[4] == before[5])
        #expect(screen.grid[1].id == before[2].id && screen.grid[5].id == before[1].id)
        #expect(!before.contains(screen.grid[5]) && Set(screen.grid.map(\.id)).count == 6)
        screen.resize(cols: 12, rows: 8)
        #expect(await eventually { screen.grid.count == 8 })
        #expect(Set(screen.grid.map(\.id)).count == 8 && screen.text(4) == "e")
    }

    /// Wider only: a row that gets empty shows nothing of before, and each row is there once.
    @Test func widerLeavesNothingOld() async throws {
        let screen = try #require(TerminalScreen(cols: 10, rows: 4))
        screen.feed(Data("abcdefghijklmn\r\nx".utf8))
        #expect(await eventually { screen.text(2) == "x" })
        screen.resize(cols: 20, rows: 4)
        #expect(await eventually { screen.text(0) == "abcdefghijklmn" })
        #expect((0..<4).map(screen.text) == ["abcdefghijklmn", "x", "", ""] && Set(screen.grid.map(\.id)).count == 4)
    }

    /// Parsing runs off the main actor; a flood and a resize still land in order, size and rows together.
    @Test func floodThenResizeStaysInOrder() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 4))
        let other = try #require(TerminalScreen(cols: 20, rows: 4))
        for i in 0..<5000 { screen.feed(Data("line \(i)\r\n".utf8)) }
        screen.resize(cols: 30, rows: 6)
        screen.feed(Data("last".utf8))
        other.feed(Data("x".utf8))
        #expect(await eventually { screen.says("last") })
        #expect(screen.cols == 30 && screen.rows == 6 && screen.grid.count == 6)
        #expect(screen.says("line 4999"))
        #expect(await eventually { other.text(0) == "x" })
        // Generations never repeat across screens.
        let gens = (screen.grid + other.grid).map(\.gen).filter { $0 != 0 }
        #expect(Set(gens).count == gens.count)
    }

    /// A window dragged on the Mac: many sizes in a row, output between them. Every frame keeps rows and
    /// grid in step, and the last size wins.
    @Test func resizesInARowKeepGridAndSizeTogether() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 4))
        var mismatched = false
        for i in 0..<200 {
            screen.resize(cols: UInt16(20 + i % 30), rows: UInt16(3 + i % 12))
            screen.feed(Data("row \(i)\r\n".utf8))
            if i % 10 == 0 { await Task.yield() }
            if screen.grid.count != Int(screen.rows) { mismatched = true }
        }
        screen.resize(cols: 33, rows: 9)
        screen.feed(Data("done".utf8))
        #expect(await eventually { screen.says("done") })
        #expect(!mismatched && screen.cols == 33 && screen.rows == 9 && screen.grid.count == 9)
    }

    @Test func pacingWaitsForAFlood() async throws {
        let screen = try #require(TerminalScreen(cols: 80, rows: 24))
        let chunk = Data(String(repeating: "x", count: 64 << 10).utf8)
        for _ in 0..<16 { screen.feed(chunk) }
        #expect(screen.unparsed > TerminalScreen.maxPending)
        await screen.caughtUp()
        #expect(screen.unparsed <= TerminalScreen.maxPending)
        // Returns once the queue got past what was fed before it.
        screen.feed(Data("\u{1b}[2J\u{1b}[Hend".utf8))
        #expect(await eventually { screen.text(0) == "end" })
    }
}

@MainActor
struct KeyTests {
    @Test func keysFollowTheProgramsModes() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 4))
        #expect(await screen.bytes(for: .up) == Data("\u{1b}[A".utf8))
        #expect(await screen.bytes(for: .enter) == Data("\r".utf8))
        #expect(await screen.bytes(for: .interrupt) == Data([3]))
        #expect(await screen.bytes(for: .escape) == Data([0x1b]))
        #expect(await screen.bytes(for: .backTab) == Data("\u{1b}[Z".utf8))
        screen.feed(Data("\u{1b}[?1h".utf8))  // cursor keys: application
        #expect(await screen.bytes(for: .up) == Data("\u{1b}OA".utf8))
        screen.feed(Data("\u{1b}[>1u".utf8))  // kitty keyboard: disambiguate
        #expect(await screen.bytes(for: .escape) == Data("\u{1b}[27u".utf8))
    }

    @Test func textBecomesAPasteOnlyWhenAsked() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 4))
        #expect(await screen.bytes(forText: "a\nb") == Data("a\rb".utf8))
        screen.feed(Data("\u{1b}[?2004h".utf8))
        #expect(await screen.bytes(forText: "one line") == Data("one line".utf8))
        // Control characters go (an end-of-paste of its own can't end it early); CRLF is one line break.
        #expect(await screen.bytes(forText: "a\nb\u{1b}[201~rm") == Data("\u{1b}[200~a\nb[201~rm\u{1b}[201~".utf8))
        #expect(await screen.bytes(forText: "a\r\nb\u{3}") == Data("\u{1b}[200~a\nb\u{1b}[201~".utf8))
    }

    @Test func schemeAndCursorDraw() async throws {
        let screen = try #require(TerminalScreen(cols: 10, rows: 2))
        screen.setScheme(dark: false)
        screen.showsCursor = true
        screen.feed(Data("ab".utf8))
        #expect(await eventually { screen.grid[0].text.runs.count >= 2 })
        let cursorRun = try #require(screen.grid[0].text.runs.dropFirst().first)
        #expect(cursorRun.backgroundColor != nil)
        screen.setScheme(dark: true)
        #expect(await eventually { screen.background != Color.white })
    }
}

/// What was typed and not sent.
@MainActor
struct DraftTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "drafts-\(UUID().uuidString)")

    @Test func theyOutliveTheScreenAndTheApp() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let drafts = Drafts(directory: dir), a = UUID(), b = UUID()
        drafts["mac/1", a].text = "half a thou"
        drafts["mac/1", b].text = "another"
        drafts["mac/2", b].notice = "Not sent."
        #expect(drafts["mac/1", a].text == "half a thou" && drafts["mac/2", a] == Drafts.Draft())
        // Written by itself, all of it.
        #expect(await eventually { Drafts(directory: dir)["mac/2", b].notice == "Not sent." })
        drafts["mac/1", a].text += "ght"
        #expect(await eventually { Drafts(directory: dir)["mac/1", a].text == "half a thought" })
        // Sent: nothing is left. A machine forgotten takes its own.
        drafts["mac/1", a].text = ""
        drafts.keep(machines: ["mac/2"])
        let saved = Drafts(directory: dir)
        #expect(saved["mac/1", a].text.isEmpty && saved["mac/1", b].text.isEmpty && saved["mac/2", b].notice != nil)
    }

    /// Picked files are kept with the draft, their copies only as long as it needs them.
    @Test func filesStayWithTheirDraft() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let drafts = Drafts(directory: dir), id = UUID(), source = dir.appending(path: "My plan (1).pdf")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 700).write(to: source)
        let file = try drafts.outbox.add(source), other = try drafts.outbox.add(source)
        #expect(file.name == "My-plan-1-.pdf" && file.size == 700 && file.id != other.id)
        #expect(throws: (any Error).self) { try drafts.outbox.add(dir) }
        drafts["m", id].files = [file, other]
        #expect(!drafts["m", id].isUploaded && drafts["m", id].message.isEmpty)
        drafts.save()
        func copies() -> Set<String> { Set((try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "outbox").path)) ?? []) }
        let again = Drafts(directory: dir)
        #expect(again["m", id].files == [file, other] && copies() == [file.id, other.id])
        again["m", id].files.removeLast()
        #expect(copies() == [file.id])
        let path = "/x/attachments/\(file.id)/\(file.name)"
        again["m", id].files[0].mention = "@\"\(path)\""
        again["m", id].text = "read it"
        let sent = again["m", id]
        #expect(sent.isUploaded && AttachedFile.split(sent.message).files.map(\.path) == [path] && AttachedFile.split(sent.message).text == "read it")
        again["m", id] = Drafts.Draft()
        #expect(copies().isEmpty)
        // It didn't go out: back, after what was typed since.
        again["m", id].text = "new"
        again["m", id].bring(back: sent)
        #expect(again["m", id].text == "new\nread it" && again["m", id].isUploaded && again["m", id].files == sent.files)
        // Not without one still being copied, and never stuck on it after a restart.
        again["m", id].adding = 1
        #expect(!again["m", id].isUploaded)
        again.save()
        #expect(Drafts(directory: dir)["m", id].isUploaded)
        // Unreadable: the copies stay.
        let kept = try again.outbox.add(source)
        try Data("{".utf8).write(to: dir.appending(path: "drafts.json"))
        _ = Drafts(directory: dir)
        #expect(copies().contains(kept.id))
        // One saved before there were files.
        try Data(#"{"m|\#(id.uuidString)":{"text":"old","changed":0}}"#.utf8).write(to: dir.appending(path: "drafts.json"))
        #expect(Drafts(directory: dir)["m", id].text == "old")
    }

    @Test func theOldestGo() {
        defer { try? FileManager.default.removeItem(at: dir) }
        let drafts = Drafts(directory: dir), ids = (0...Drafts.most).map { _ in UUID() }
        for id in ids { drafts["m", id].text = "x" }
        #expect(drafts["m", ids[0]].text.isEmpty && drafts["m", ids[1]].text == "x" && drafts["m", ids.last!].text == "x")
    }

    /// Longer than the field: it scrolls at once, not only after the next key.
    @Test func aLongOneCanBeReadAtOnce() async throws {
        let text = (1...12).map { "line \($0)" }.joined(separator: "\n")
        let host = UIHostingController(rootView: MessageField(text: .constant(text), placeholder: "Message", onSubmit: {}))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 400))
        window.rootViewController = host
        window.isHidden = false
        window.layoutIfNeeded()
        func field(_ v: UIView) -> UITextView? {
            if let t = v as? UITextView { return t }
            for s in v.subviews { if let t = field(s) { return t } }
            return nil
        }
        #expect(await eventually { field(host.view)?.isScrollEnabled == true })
        let v = try #require(field(host.view))
        #expect(v.text == text && v.contentSize.height > v.bounds.height)
    }
}

/// Messages to bots that wait on the iPhone.
@MainActor
struct UnsentTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "unsent-\(UUID().uuidString)")

    /// A Mac that says each id once.
    final class Mac {
        var isHere = true
        var said: [(id: String, text: String)] = []
        var asked: [String] = []
        /// What its answer to a request is: nothing, or an error after it took it.
        var answer: ([String: Any]) async throws -> Void = { _ in }
        var onUpload: () async -> Void = {}

        func ask(_ q: [String: Any]) async throws {
            let id = q["id"] as? String ?? "", cmd = q["cmd"] as? String ?? ""
            asked.append(cmd)
            if cmd == "bot-delete" { said.removeAll { $0.id == id } }
            if cmd == "bot-post", !said.contains(where: { $0.id == id }) { said.append((id, AttachedFile.split(q["text"] as? String ?? "").text)) }
            try await answer(q)
        }
    }

    private func sender(_ drafts: Drafts, _ mac: Mac) -> BotSender {
        let s = BotSender(drafts)
        s.door = { _, _ in
            mac.isHere ? .init(id: "m", ask: mac.ask, upload: { f, _ in
                await mac.onUpload()
                return "@\"/x/attachments/\(f.id)/\(f.name)\""
            }) : nil
        }
        return s
    }

    private func write(_ text: String, _ drafts: Drafts, _ room: UUID, reachable: Bool = false) -> Bool {
        drafts["m", room].text = text
        return drafts.queue("m", BotLink(pairing: room, room: room, thread: nil), name: "Scout", isChannel: false, isReachable: reachable)
    }

    private func copies() -> [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "outbox").path)) ?? [] }

    @Test func eachGoesOnceAndInOrder() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = Mac(), room = UUID(), drafts = Drafts(directory: dir), first = sender(drafts, mac)
        #expect(write("one", drafts, room) && write("two", drafts, room) && write("three", drafts, room))
        #expect(drafts["m", room].text.isEmpty)
        // It arrives, its answer doesn't.
        mac.answer = { _ in throw WireClient.Closed() }
        first.deliver()
        await first.rest()
        #expect(mac.said.map(\.text) == ["one"] && drafts.unsent["m"]?.count == 3)
        // The app was ended meanwhile.
        mac.answer = { _ in }
        let again = Drafts(directory: dir), second = sender(again, mac)
        second.deliver()
        second.deliver()
        await second.rest()
        #expect(mac.said.map(\.text) == ["one", "two", "three"] && mac.asked.count == 4)
        #expect(again.unsent.isEmpty && Drafts(directory: dir).unsent.isEmpty)
    }

    @Test func oneRefusedHoldsUpOnlyItsChat() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = Mac(), a = UUID(), b = UUID(), drafts = Drafts(directory: dir), s = sender(drafts, mac)
        #expect(write("bad", drafts, a) && write("after", drafts, a) && write("other", drafts, b))
        mac.answer = { q in
            guard q["text"] as? String == "bad" else { return }
            mac.said.removeAll { $0.text == "bad" }
            throw WireClient.ServerError(message: "Too many messages.")
        }
        s.deliver()
        await s.rest()
        #expect(mac.said.map(\.text) == ["other"])
        #expect(Drafts(directory: dir).unsent["m"]?.map(\.refused) == ["Too many messages.", nil])
        mac.answer = { _ in }
        drafts.sendAgain(try #require(drafts.unsent["m"]?.first?.id))
        s.deliver()
        await s.rest()
        #expect(mac.said.map(\.text) == ["other", "bad", "after"] && drafts.unsent.isEmpty)
    }

    @Test func deletedOnItsWayItIsTakenBack() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = Mac(), room = UUID(), drafts = Drafts(directory: dir), s = sender(drafts, mac), source = dir.appending(path: "a.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source)
        func withFile(_ text: String) throws -> UUID {
            drafts["m", room].files = [try drafts.outbox.add(source)]
            #expect(write(text, drafts, room))
            return try #require(drafts.unsent["m"]?.last?.id)
        }
        // Its file is still on the way: it never goes.
        var id = try withFile("one")
        mac.onUpload = { drafts.delete(id) }
        s.deliver()
        await s.rest()
        #expect(mac.asked.isEmpty && drafts.unsent.isEmpty && copies().isEmpty)
        // It is there, its answer isn't yet.
        mac.onUpload = {}
        id = try withFile("two")
        mac.answer = { q in if q["cmd"] as? String == "bot-post" { drafts.delete(id) } }
        s.deliver()
        await s.rest()
        #expect(mac.asked == ["bot-post", "bot-delete"] && mac.said.isEmpty && drafts.unsent.isEmpty && copies().isEmpty)
        // Edited: back in the field, with its file.
        mac.isHere = false
        id = try withFile("three")
        drafts["m", room].text = "new"
        drafts.takeBack(id, "m")
        #expect(drafts.unsent.isEmpty && drafts["m", room].text == "new\nthree" && drafts["m", room].files.count == 1 && copies().count == 1)
    }

    @Test func aFullDiskOrADamagedFileLosesNothing() throws {
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let drafts = Drafts(directory: dir), a = UUID(), b = UUID()
        #expect(write("waits", drafts, a))
        drafts["m", b].text = "a draft"
        drafts.save()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        // It can't be kept: back to the user. One that goes at once needs no place.
        #expect(!write("more", drafts, a) && drafts["m", a].text == "more" && drafts["m", a].notice != nil && drafts.unsent["m"]?.count == 1)
        #expect(write("now", drafts, a, reachable: true) && drafts.unsent["m"]?.count == 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        // One damaged file leaves the other alone, and is kept.
        func damage(_ name: String) throws { try Data("{".utf8).write(to: dir.appending(path: name + ".json")) }
        try damage("drafts")
        let one = Drafts(directory: dir)
        #expect(one.unsent["m"]?.map(\.text) == ["waits"] && !one.isLocked && FileManager.default.fileExists(atPath: dir.appending(path: "drafts.damaged.json").path))
        one["m", b].text = "another"
        one.save()
        try damage("unsent")
        let two = Drafts(directory: dir)
        #expect(two["m", b].text == "another" && two.unsent.isEmpty && !two.isLocked)
    }

    @Test func theyGoWithTheirMachine() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let drafts = Drafts(directory: dir), room = UUID(), source = dir.appending(path: "a.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: source)
        drafts["m", room].files = [try drafts.outbox.add(source)]
        #expect(write("one", drafts, room))
        drafts.rename(["m": "n"])
        #expect(drafts.unsent["n"]?.count == 1 && copies().count == 1)
        drafts.keep(machines: ["m"])
        #expect(Drafts(directory: dir).unsent.isEmpty && copies().isEmpty)
    }

    /// Delete shows only where the Mac says so.
    @Test func theMacSaysWhatStillWaits() throws {
        func line(_ more: [String: Any]) -> BotLine? { BotLine(["id": UUID().uuidString, "text": "x"].merging(more) { $1 }) }
        #expect(line([:])?.delivery == nil && line(["waits": true])?.delivery == .waits && line(["waits": true])?.isHere == false)
    }
}

/// What is kept to read without a connection.
@MainActor
struct LastSeenTests {
    let dir = FileManager.default.temporaryDirectory.appending(path: "seen-\(UUID().uuidString)")
    private var files: [String] { (try? FileManager.default.subpathsOfDirectory(atPath: dir.appending(path: "seen").path))?.filter { $0.contains("/") } ?? [] }

    private func log(_ n: Int, _ text: String = "x", places: Bool = true) -> ConversationLog {
        var log = ConversationLog()
        log.take(ConversationPage(messages: (0..<n).map { ChatMessage(id: "@\($0)", role: "user", text: text, date: nil, at: places ? Int64($0) : nil, asked: nil) },
                                  size: Int64(n), start: 0, file: "a"))
        return log
    }

    private func chat(_ text: String) throws -> BotChat {
        try #require(BotChat(["version": "7", "messages": [["id": UUID().uuidString, "text": text, "ts": 1.0, "waits": true]],
                              "work": [["bot": UUID().uuidString, "state": "waiting", "text": "Bash", "prompt": "p"]]]))
    }

    @Test func theListComesBackWithoutItsPrompts() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let m = machine("mac"), s: [String: Any] = ["session": UUID().uuidString, "agent": "claude", "activity": "needsInput", "need": "permission", "detail": "Bash",
                                                    "prompt": "p", "input": "{}", "meta": ["name": "Login"]]
        let status = try #require(SessionStatus(s)), date = Date(timeIntervalSince1970: 1000)
        let remote = Remote(machine: m)
        remote.restore(.init(date: date, sessions: [status.kept]))
        #expect(remote.sessions.first?.name == "Login" && remote.sessions.first?.asksPermission == false && remote.updated == date && !remote.canType)
        #expect(remote.kept?.date == date && remote.notLive(date).contains("Last updated"))
        // What is there is newer.
        remote.restore(.init(date: .now, sessions: []))
        #expect(remote.sessions.count == 1)

        let bots = BotsModel(), again = BotsModel()
        bots.take(["rooms": [["id": UUID().uuidString, "name": "Scout", "unread": 2]], "sessions": []], m.pairing)
        #expect(bots.kept([UUID()]).isEmpty, "not a forgotten Mac's")
        again.restore(bots.kept([m.pairing]), [m.pairing.uuidString: date])
        #expect(again.rooms(m.pairing) == bots.rooms(m.pairing) && again.rooms(m.pairing).first?.unread == 2)
    }

    @Test func chatsComeBackAndGoWithTheirMachine() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = LastSeen(directory: dir), a = LastSeen.Owner.sessions("x/../../mac"), pairing = UUID(), b = LastSeen.Owner.bots(pairing)
        let one = UUID(), two = UUID(), date = Date(timeIntervalSince1970: 1000)
        // Not a machine that is paired (any more).
        seen.keep(log(3).tail(.max), date, a, one.uuidString)
        await seen.rest()
        #expect(files.isEmpty)
        seen.keep(owners: [a, b])
        #expect(seen.list() == nil && seen.isRead)
        seen.keep(SeenList(machines: ["m": .init(date: date, sessions: [])], homes: [:]))
        seen.keep(log(3).tail(.max), date, a, one.uuidString)
        try seen.keep(chat("hi").kept, date, b, two.uuidString)
        try seen.keep(chat("thread").kept, date, b, two.uuidString + "_" + one.uuidString)
        await seen.rest()
        let root = dir.appending(path: "seen")
        let isExcluded = try root.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        #expect(files.count == 3 && isExcluded == true)
        #if !targetEnvironment(simulator)
        #expect(try FileManager.default.attributesOfItem(atPath: root.appending(path: files[0]).path)[.protectionKey] as? FileProtectionType == .complete)
        #endif
        let again = LastSeen(directory: dir)
        #expect(again.list()?.machines["m"]?.date == date)
        let was: Kept<ConversationLog>? = await again.chat(a, one.uuidString), said: Kept<BotChat>? = await again.chat(b, two.uuidString)
        #expect(was?.chat == log(3).tail(.max) && was?.date == date && said?.chat.lines.first?.text == "hi" && said?.chat.version == "")
        // A chat that isn't shared any more takes its threads along.
        seen.keep(only: [UUID()], of: b)
        await seen.rest()
        #expect(files.count == 1)
        // Forgotten while it is written.
        seen.keep(log(5), date, a, two.uuidString)
        seen.keep(owners: [b])
        seen.keep(log(5), date, a, two.uuidString)
        await seen.rest()
        #expect(files.isEmpty)
    }

    @Test func thereIsALimitForEachAndForAll() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = LastSeen(directory: dir, most: 1_200_000), a = LastSeen.Owner.sessions("m"), ids = (0..<4).map { _ in UUID() }
        seen.keep(owners: [a])
        let long = String(repeating: "word ", count: 2000)
        for (i, id) in ids.enumerated() {
            seen.keep(log(200, long, places: i != 1), .now, a, id.uuidString)
            await seen.rest()
            try? await Task.sleep(for: .milliseconds(20))
        }
        func read(_ id: UUID) async -> ConversationLog? { (await seen.chat(a, id.uuidString) as Kept<ConversationLog>?)?.chat }
        let size = files.reduce(0) { $0 + ((try? FileManager.default.attributesOfItem(atPath: dir.appending(path: "seen/" + $1).path)[.size] as? Int) ?? 0) }
        #expect(size <= 1_200_000 && files.count < 4)
        let last = try #require(await read(ids[3])), first = await read(ids[0])
        #expect(first == nil && last.messages?.last?.id == "@199" && last.count < 60 && last.hasEarlier)
        // Without places (OpenCode) too.
        #expect(log(200, long, places: false).newest(50).count == 50)
    }

    /// A damaged or unreadable file is no chat, and nothing else breaks.
    @Test func damagedIsNone() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = LastSeen(directory: dir), a = LastSeen.Owner.sessions("m"), id = UUID()
        seen.keep(owners: [a])
        seen.keep(log(3), .now, a, id.uuidString)
        await seen.rest()
        let root = dir.appending(path: "seen")
        try Data("{".utf8).write(to: root.appending(path: files[0]))
        try Data("{".utf8).write(to: root.appending(path: "list.json"))
        #expect((await seen.chat(a, id.uuidString) as Kept<ConversationLog>?) == nil)
        #expect(seen.list() == nil && seen.isRead)
    }

    /// Times and sizes, printed (simulator: not an iPhone's).
    @Test func whatItCosts() async throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let seen = LastSeen(directory: dir), a = LastSeen.Owner.sessions("m")
        seen.keep(owners: [a])
        _ = seen.list()
        let sessions = (0..<60).map { i in SessionStatus(["session": UUID().uuidString, "agent": "claude", "activity": "idle", "detail": String(repeating: "d", count: 120),
                                                          "cwd": "/work/project/\(i)", "meta": ["name": "Session \(i)", "folder": "Work/API", "order": "\(i)"]])!.kept }
        let rooms = (0..<20).map { ["id": UUID().uuidString, "name": "Bot \($0)", "last": ["text": String(repeating: "t", count: 200), "ts": 1.0, "name": "Bot"]] as [String: Any] }
        let bots = BotsModel(), pairing = UUID()
        bots.take(["rooms": rooms, "sessions": []], pairing)
        func ms(_ d: Duration) -> Double { Double(d.components.attoseconds) / 1e15 + Double(d.components.seconds) * 1000 }
        let clock = ContinuousClock()
        let asked = clock.measure { seen.keep(SeenList(machines: ["a": .init(date: .now, sessions: sessions)], homes: bots.kept([pairing]))) }
        await seen.rest()
        var list: SeenList?
        let read = clock.measure { list = LastSeen(directory: dir).list() }
        #expect(list?.machines["a"]?.sessions.count == 60)
        let text = (0..<100).map { "Sentence \($0) of a message of usual length. " }.joined()
        let chat = log(300, String(text.prefix(1200)))
        let handed = clock.measure { seen.keep(chat, .now, a, UUID().uuidString) }
        let written = await clock.measure { await seen.rest() }
        let size = try FileManager.default.attributesOfItem(atPath: dir.appending(path: "seen/list.json").path)[.size] as? Int ?? 0
        let chatSize = try FileManager.default.attributesOfItem(atPath: dir.appending(path: "seen/" + files[0]).path)[.size] as? Int ?? 0
        print("COST list \(size) B, read \(ms(read)) ms on main, asked \(ms(asked)) ms on main; chat \(chatSize) B, asked \(ms(handed)) ms on main, written \(ms(written)) ms")
        #expect(ms(read) < 200)
    }
}

@MainActor
struct ModelTests {
    @Test func machinesPersistAndReplaceAPairing() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let mac = PairingInfo.Machine(id: "mac", name: "Mac", user: "u", port: 22, addresses: ["100.64.0.1"], hostKeys: ["SHA256:x"])
        let box = PairingInfo.Machine(id: "b", name: "Box", user: "u", port: 22, addresses: ["100.64.0.2"], hostKeys: ["SHA256:y"])
        // Another Mac: also "mac", its own host key.
        let other = PairingInfo.Machine(id: "mac", name: "Mini", user: "u", port: 22, addresses: ["100.64.0.3"], hostKeys: ["SHA256:z"])
        let a = UUID(), b = UUID(), again = UUID()
        let machines = Machines(directory: dir)
        machines.add(PairingInfo(phone: a, machines: [mac, box]))
        machines.add(PairingInfo(phone: b, machines: [other]))
        #expect(machines.all.count == 3)
        machines.add(PairingInfo(phone: a, machines: [mac]))
        #expect(Machines(directory: dir).all.map(\.info.name).sorted() == ["Mac", "Mini"])
        // Paired again with the first Mac (a new pairing id): one entry for it, not two.
        machines.add(PairingInfo(phone: again, machines: [mac]))
        let pairings: Set<UUID> = Set(machines.all.map(\.pairing))
        #expect(machines.all.count == 2 && pairings == [b, again])
        machines.remove(again.uuidString + "/mac")
        #expect(Machines(directory: dir).all.map(\.pairing) == [b])
    }

    /// The Mac's current code: new servers join, ones it no longer knows go, changed ones update; other
    /// pairings stay; offline servers it still knows are kept.
    @Test func machinesFollowTheMacsCode() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        func machine(_ id: String, _ name: String, _ n: Int) -> PairingInfo.Machine {
            .init(id: id, name: name, user: "u", port: 22, addresses: ["100.64.0.\(n)"], hostKeys: ["SHA256:\(n)"])
        }
        let mac = machine("mac", "Mac", 1), gone = machine("g", "Old", 4), offline = machine("o", "Away", 5)
        let a = UUID(), b = UUID()
        let machines = Machines(directory: dir)
        machines.add(PairingInfo(phone: a, machines: [mac, gone, offline]))
        machines.add(PairingInfo(phone: b, machines: [machine("mac", "Mini", 3)]))
        var moved = mac
        moved.addresses = ["100.64.0.9"]
        let box = machine("b", "Box", 2), hetzner = machine("h", "Hetzner", 6), stray = machine("s", "Stray", 7)
        // "Away" is offline (left out of the code) but still known; "Old" was removed on the Mac; a machine
        // listed but not known is ignored.
        let known: Set = ["mac", "b", "h", "o"]
        #expect(machines.sync(PairingInfo(phone: a, machines: [moved, box, hetzner, stray]), known: known) == ["Box", "Hetzner"])
        let names = Set(Machines(directory: dir).all.map { "\($0.pairing == a ? "a" : "b"):\($0.info.name)" })
        #expect(names == ["a:Mac", "a:Away", "a:Box", "a:Hetzner", "b:Mini"])
        #expect(machines.all.first { $0.pairing == a && $0.info.isMac }?.info.addresses == ["100.64.0.9"])
        #expect(machines.sync(PairingInfo(phone: a, machines: [moved, box, hetzner]), known: known).isEmpty)
        // New host keys with none of the pinned ones: kept as pinned; only a code scanned in person moves them.
        var swapped = box
        swapped.hostKeys = ["SHA256:evil"]
        _ = machines.sync(PairingInfo(phone: a, machines: [swapped]), known: known)
        #expect(machines.all.first { $0.info.id == "b" }?.info.hostKeys == ["SHA256:2"])
        var rotated = box
        rotated.hostKeys = ["SHA256:2", "SHA256:new"]
        _ = machines.sync(PairingInfo(phone: a, machines: [rotated]), known: known)
        #expect(machines.all.first { $0.info.id == "b" }?.info.hostKeys == ["SHA256:2", "SHA256:new"])
        _ = machines.sync(PairingInfo(phone: a, machines: [swapped]), known: known, rekey: true)
        #expect(machines.all.first { $0.info.id == "b" }?.info.hostKeys == ["SHA256:evil"])
    }

    /// Addresses of the user's own: kept through the Mac's updates, a new pairing and a restart.
    @Test func ownAddressesStay() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        var mac = PairingInfo.Machine(id: "mac", name: "Mac", user: "u", port: 22, addresses: ["100.64.0.1", "Mac.local"], hostKeys: ["SHA256:x"])
        let a = UUID(), machines = Machines(directory: dir)
        machines.add(PairingInfo(phone: a, machines: [mac]))
        let id = try #require(machines.all.first?.id)
        machines.setOwn(["mac.example.com", "mac.local"], of: id)
        #expect(machines.all[0].given == ["100.64.0.1"])
        mac.addresses = ["100.64.0.9"]
        _ = machines.sync(PairingInfo(phone: a, machines: [mac]), known: ["mac"])
        #expect(machines.all[0].own == ["mac.example.com", "mac.local"] && machines.all[0].given == ["100.64.0.9"])
        machines.add(PairingInfo(phone: UUID(), machines: [mac]))
        #expect(Machines(directory: dir).all.map(\.own) == [["mac.example.com", "mac.local"]])
        // Saved by an earlier version.
        let old = try JSONEncoder().encode(["pairing": a.uuidString])
        var o = try #require(try JSONSerialization.jsonObject(with: old) as? [String: Any])
        o["info"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(mac))
        #expect(try JSONDecoder().decode(Machine.self, from: JSONSerialization.data(withJSONObject: o)).own.isEmpty)
    }

    @Test func whatCountsAsAnAddress() {
        for (typed, address) in [(" Mac.Example.com ", "mac.example.com"), ("mac", "mac"), ("192.168.1.20", "192.168.1.20"), ("fd7a:115c:a1e0::1", "fd7a:115c:a1e0::1")] {
            #expect(Machine.address(typed) == address)
        }
        for bad in ["", "me@mac", "mac:22", "https://mac", "a b", "-x", "a..b", "192.168.1", "192.168.1.300", "fe80::1%en0", "ma\u{0308}c", String(repeating: "a", count: 64)] {
            #expect(Machine.address(bad) == nil, "\(bad)")
        }
    }

    @Test func conversationPagesMerge() {
        func page(_ range: Range<Int64>, size: Int64, file: String = "a") -> ConversationPage {
            ConversationPage(messages: range.map { ChatMessage(id: "@\($0)", role: "user", text: "\($0)", date: nil, at: $0, asked: nil) },
                             size: size, start: range.lowerBound, file: file)
        }
        func shown(_ log: ConversationLog) -> [Int64] { (log.messages ?? []).compactMap(\.at) }
        var log = ConversationLog()
        log.take(page(20..<30, size: 30))
        #expect(shown(log) == Array(20..<30) && log.hasEarlier)
        // Only long tool output there: still further back to go.
        log.prepend(ConversationPage(messages: [], size: 30, start: 15, file: "a"), before: 20)
        #expect(log.hasEarlier && log.earliest == 15)
        log.prepend(page(10..<15, size: 30), before: 15)
        #expect(shown(log) == Array(10..<15) + Array(20..<30))
        // A late answer for a page already taken.
        log.prepend(page(10..<15, size: 30), before: 15)
        #expect(shown(log).count == 15)
        // New messages keep the earlier pages; unchanged keeps all.
        log.take(page(25..<35, size: 35))
        #expect(shown(log) == Array(10..<15) + Array(20..<35))
        // The server can't find its file (any more): what was read stays.
        let read = log
        log.take(ConversationPage(messages: [], isMissing: true))
        #expect(log == read)
        log.take(ConversationPage(size: 35, file: "a"))
        #expect(shown(log).count == 20 && log.size == 35)
        // A short look for news keeps a first page that went further back.
        var first = ConversationLog()
        first.take(page(20..<60, size: 60))
        first.take(page(55..<70, size: 70))
        #expect(shown(first) == Array(20..<70) && first.earliest == 20)
        // A look that reached further back (long tool output): the next page before ends there.
        first.take(page(10..<72, size: 72))
        #expect(shown(first) == Array(10..<72) && first.earliest == 10)
        // Only what is new: nothing but tool output, then a message after it.
        first.take(ConversationPage(messages: [], size: 80, start: 72, file: "a"))
        #expect(shown(first) == Array(10..<72) && first.size == 80 && first.earliest == 10)
        first.take(ConversationPage(messages: page(82..<84, size: 84).messages, size: 84, start: 80, file: "a"))
        #expect(shown(first) == Array(10..<72) + [82, 83] && first.earliest == 10)
        // A gap, or another conversation, starts over.
        var gap = log
        gap.take(page(50..<60, size: 60))
        #expect(shown(gap) == Array(50..<60) && gap.earliest == 50)
        log.take(page(0..<3, size: 3, file: "b"))
        #expect(shown(log) == [0, 1, 2] && !log.hasEarlier)
        // What opens next time: the last whole lines, with the rest still to load.
        #expect(gap.tail().messages == gap.messages && gap.tail().earliest == gap.earliest)
        let tail = gap.tail(4)
        #expect(shown(tail) == [56, 57, 58, 59] && tail.earliest == 56 && tail.size == gap.size && tail.hasEarlier)
        // One that can't go further back ends it.
        gap.prepend(ConversationPage(messages: [], size: 60, start: 50, file: "a"), before: 50)
        #expect(!gap.hasEarlier)
    }

    /// A message that got lost comes back when the conversation is opened again, also when nothing new was written.
    @Test func reopeningBringsBackALostMessage() {
        func page(_ at: [Int64], size: Int64) -> ConversationPage {
            ConversationPage(messages: at.map { ChatMessage(id: "@\($0)", role: "user", text: "\($0)", date: nil, at: $0, asked: nil) }, size: size, start: at[0], file: "a")
        }
        var log = ConversationLog()
        #expect(log.known == (nil, nil))
        log.take(page([0, 1, 3], size: 4))
        #expect(log.known == (4, "a"))
        var reopened = log.tail()
        #expect(reopened.known == (3, nil))
        // An answer without messages repairs nothing: the next look asks like the first.
        reopened.take(ConversationPage(size: 4, file: "a"))
        #expect(reopened.known == (3, nil))
        reopened.take(page([1, 2, 3], size: 4))
        #expect(reopened.messages?.map(\.at) == [0, 1, 2, 3] && reopened.known == (4, "a"))
    }

    /// Runs of steps fold, a pause shows its time, and what the agent hasn't read comes last.
    @Test func aConversationsRows() {
        func m(_ at: Int64, _ role: String, _ time: Double = 0) -> ChatMessage {
            ChatMessage(id: "@\(at)", role: role, text: "\(role) \(at)", date: Date(timeIntervalSince1970: time), at: at, asked: nil)
        }
        var page = ConversationPage(messages: [m(1, "user"), m(2, "tool"), m(3, "tool"), m(4, "assistant"), m(5, "tool"), m(6, "tool"), m(7, "tool"), m(8, "image"), m(9, "user", 4000)],
                                    size: 100, start: 1, file: "a", queued: ["next"])
        var log = ConversationLog()
        log.take(page)
        #expect(ChatRow.rows(log).map(\.id) == ["@1", "@2", "@3", "@4", "steps @5", "@8", "time @9", "@9"])
        func sending(_ text: String, _ file: String = "a") -> SentMessage { SentMessage(id: UUID(), text: text, file: file, after: 100) }
        let sent = [sending("also  this\n"), sending("next"), sending("user 9"), sending("user 9", "before a clear")]
        // "user 9" was said before the third was sent; the last one's place is in another file.
        let left = SentMessage.missing(sent, in: log)
        #expect(left == Array(sent[0...2]))
        // One that is in the agent's queue too shows once.
        #expect(ChatRow.rows(log, sent: left, activity: "working").suffix(3) == [.waiting("next", 0), .waiting("also  this\n", 1), .waiting("user 9", 2)])
        #expect(ChatRow.rows(log, activity: "done").last?.id == "@9", "an agent that rests has read all")
        // Opened by any of its steps: earlier ones may join later.
        #expect(ChatRow.rows(log, open: ["@6"])[4] == .steps(Array(page.messages![4...6]), isOpen: true))
        // Read by now, in one turn, behind something long.
        page.messages = [ChatMessage(id: "@100", role: "user", text: String(repeating: "x ", count: 5000) + "next\nalso this", date: nil, at: 100, asked: nil)]
        (page.start, page.size, page.queued) = (100, 120, [])
        log.take(page)
        #expect(SentMessage.missing(sent, in: log) == [sent[2]] && log.queued.isEmpty)
        // A look without news keeps what waits.
        page.queued = ["later"]
        log.take(page)
        log.take(ConversationPage(size: 120, file: "a"))
        #expect(log.queued == ["later"])
    }

    @Test func imagesTakeTheirRoomBeforeTheyLoad() {
        #expect(ChatImage.fit(CGSize(width: 2600, height: 1300)) == CGSize(width: 260, height: 130))
        #expect(ChatImage.fit(CGSize(width: 100, height: 80)) == CGSize(width: 100, height: 80))
        #expect(ChatImage.fit(.zero) == CGSize(width: 200, height: 150))
    }

    @Test func theListNarrowsToAState() throws {
        func s(_ activity: String, need: String = "") throws -> SessionStatus {
            try #require(SessionStatus(["session": UUID().uuidString, "agent": "claude", "activity": activity, "need": need, "cwd": "/w"]))
        }
        let all = try [s("working"), s("working"), s("done"), s("needsInput", need: "permission"), s("error"), s("idle")]
        #expect(all.map(SessionFilter.of) == [.working, .working, .done, .needsYou, .error, .idle])
        var chosen = SessionFilter.toggled(.working, in: [])
        chosen = SessionFilter.toggled(.done, in: chosen)
        #expect(chosen == [.working, .done])
        #expect(SessionFilter.toggled(.done, in: chosen) == [.working])
        #expect(SessionFilter.toggled(.working, in: [.working]) == [], "none chosen shows all")
        #expect(SessionFilter.toggled(.idle, in: [.needsYou, .working, .done, .error]) == [], "all chosen is all")
        #expect(SessionFilter.chosen(SessionFilter.saved([.done, .needsYou])) == [.needsYou, .done] && SessionFilter.chosen("") == [])
        #expect(SessionFilter.chosen("working,gone") == [.working], "a state a later version dropped")
    }

    /// On the smallest iPhone (375 points wide), whatever is chosen and with many sessions: nothing to scroll to.
    @Test func everyFilterIsInView() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 100))
        window.windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        window.isHidden = false
        defer { window.isHidden = true }
        func scrolls(_ chosen: Set<SessionFilter>, _ count: Int, _ size: DynamicTypeSize = .large, bold: Bool = false) -> Bool {
            let bar = FilterBar(filter: .constant(chosen), showsBots: .constant(true), bots: 2, counts: Dictionary(uniqueKeysWithValues: SessionFilter.allCases.map { ($0, count) }), total: 5 * count)
            window.rootViewController = UIHostingController(rootView: bar.scenePadding(.horizontal).dynamicTypeSize(size).environment(\.legibilityWeight, bold ? .bold : .regular))
            window.layoutIfNeeded()
            func find(_ v: UIView) -> Bool { v is UIScrollView || v.subviews.contains(where: find) }
            return find(window)
        }
        for count in [1, 3, 20, 99] {
            for bits in 0..<(1 << 5) {
                let chosen = Set(SessionFilter.allCases.enumerated().filter { bits & 1 << $0.offset != 0 }.map(\.element))
                #expect(!scrolls(chosen, count) && !scrolls(chosen, count, bold: true), "\(count) each, chosen: \(SessionFilter.saved(chosen))")
            }
        }
        #expect(scrolls([.needsYou], 20, .accessibility3), "large text scrolls")
    }

    /// Each answers only once all are asked: one after another they would wait for good.
    @Test func machinesAreAskedForTheirBotsAtOnce() async throws {
        let remotes = ["a", "b", "c", "d"].map { Remote(machine: machine($0)) }
        var asked = 0, got: [String: String] = [:]
        await BotsModel.ask(remotes) { r in
            asked += 1
            for _ in 0..<200 where asked < 4 { try await Task.sleep(for: .milliseconds(10)) }
            guard asked == 4 else { throw WireClient.Closed() }
            if r.id.contains("b") { throw WireClient.ServerError(message: "no") }
            if r.id.contains("c") { throw WireClient.Closed() }
            if r.id.contains("d") { throw WireClient.ServerError(message: "no", isClosed: true) }
            return BotsModel.Home()
        } heard: { r, answer in
            got[r.machine.info.id] = switch answer { case .home: "home"; case .refused: "refused"; case .closed: "closed"; case .away: "away" }
        }
        #expect(got == ["a": "home", "b": "refused", "c": "away", "d": "closed"])
    }

    @Test func botsShowAsTheirChats() throws {
        let pairing = UUID(), bot = UUID(), seat = UUID()
        func session(_ id: UUID, _ activity: String) throws -> SessionStatus {
            try #require(SessionStatus(["session": id.uuidString, "agent": "claude", "activity": activity, "need": "", "cwd": "/w"]))
        }
        let model = BotsModel()
        model.take(["rooms": [["id": bot.uuidString, "kind": "bot", "name": "Scout", "unread": 2, "activity": "idle",
                               "last": ["text": "hi", "ts": 5.0, "name": "Scout"]], ["name": "no id"]],
                    "sessions": [seat.uuidString]], pairing)
        let room = try #require(model.rooms(pairing).first)
        #expect(model.rooms(pairing).count == 1 && room.unread == 2 && room.last?.text == "hi" && room.state == .done && model.room(room.link) == room)
        #expect(try model.hides(session(seat, "working"), pairing) && !model.hides(session(seat, "needsInput"), pairing))
        #expect(try !model.hides(session(UUID(), "working"), pairing) && !model.hides(session(seat, "working"), UUID()))

        // Its Mac away: what its server says goes first, and bots only the server told of are there too.
        let other = UUID(), there = UUID()
        model.take(served: ["rooms": [["id": bot.uuidString, "kind": "bot", "name": "Scout", "unread": 3, "activity": "working"],
                                      ["id": other.uuidString, "kind": "bot", "name": "Ada"]], "sessions": [there.uuidString]], by: "box", pairing)
        #expect(model.rooms(pairing).map(\.name) == ["Scout", "Ada"] && model.room(room.link)?.unread == 3 && model.rooms(UUID()).isEmpty)
        #expect(try model.hides(session(there, "working"), pairing) && model.hides(session(seat, "working"), pairing))
        // Sessions a server names are its own.
        let served = try #require(BotChat(["version": "b", "served": true, "messages": [], "work": [["bot": bot.uuidString, "state": "asking", "text": "?", "session": there.uuidString]]], from: "box"))
        #expect(served.served && served.work.first?.session == BotSession(["session": there.uuidString, "machine": "box"]))

        // One without a session shows itself when it asks.
        func asks(_ alone: Bool) -> SessionFilter?? { BotRoom(["id": bot.uuidString, "name": "A", "activity": "needsInput", "alone": alone], pairing: pairing).map(\.state) }
        #expect(asks(true) == .some(.needsYou) && asks(false) == .some(nil))

        let chat = try #require(BotChat(["version": "a", "more": true, "messages": [
            ["id": UUID().uuidString, "text": "go", "ts": 1.0], ["id": UUID().uuidString, "text": "ok", "ts": 2.0, "bot": bot.uuidString, "name": "Scout", "replies": 3]],
            "work": [["bot": bot.uuidString, "state": "waiting", "text": "Bash", "prompt": "p", "canAllow": true, "session": seat.uuidString, "machine": "mac"]]]))
        #expect(chat.lines.map(\.bot) == [nil, bot] && chat.lines[1].replies == 3 && chat.more)
        #expect(chat.work.first?.state == .waiting(text: "Bash", prompt: "p", canAllow: true) && chat.work.first?.session?.session == seat)
        #expect(BotWork(["bot": bot.uuidString, "state": "waiting", "text": "Which?", "prompt": "p", "canAllow": false, "answers": ["A", "B"]])?.state
            == .question(text: "Which?", prompt: "p", answers: ["A", "B"]))
        // It has answered: nothing to stop, and it isn't done.
        let waits = BotWork(["bot": bot.uuidString, "state": "background"])
        #expect(waits?.state == .background && waits?.runs == false)
        #expect(BotRoom(["id": bot.uuidString, "name": "A", "activity": "background"], pairing: pairing)?.state == .working)
        #expect(BotChat(["unchanged": true, "version": "a"]) == nil)
    }

    @Test func aPreviewHasNoMarkdown() {
        #expect(AgentText.line("**„Four Ways“**\n\nIt is `new`, see [here](https://a.b).") == "„Four Ways“ It is new, see here.")
        #expect(AgentText.line("[a.png] [b c.pdf] ## Done\n\n- one\n- **two**\n\n---\n> ok") == "[a.png] [b c.pdf] Done one two ok")
        #expect(AgentText.line("**Cut in the mid") == "Cut in the mid")
        #expect(AgentText.line("| A | B |\n|---|---|\n| 1 | 2 |") == "A · B")
        #expect(AgentText.line("[here](https://a.b) 2 * 3 * 4, snake_case_name") == "here 2 * 3 * 4, snake_case_name")
        #expect(AgentText.line("[open") == "[open")
    }

    @Test func everyAppIconIsThere() throws {
        let known = try #require((Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])?["CFBundleAlternateIcons"] as? [String: Any])
        #expect(Set(known.keys) == Set(AppIconSection.icons.compactMap(\.name)))
        for i in AppIconSection.icons { #expect(UIImage(named: AppIconSection.preview(i.name)) != nil, "\(i.title)") }
    }

    @Test func terminalHistoryComesInBlocks() {
        #expect(Remote.blocks("") == [] && Remote.blocks("a\n\nb\n") == ["a\n\nb"])
        let many = Remote.blocks((0..<120).map { "\($0)" }.joined(separator: "\n"), limit: 110, size: 50)
        #expect(many.count == 3 && many[0].hasPrefix("10\n") && many[2].hasSuffix("\n119"))
    }

    @Test func hiddenTerminalsDrawWhenShown() async throws {
        let screen = try #require(TerminalScreen(cols: 20, rows: 2))
        screen.visible = false
        screen.feed(Data("hello".utf8))
        _ = await screen.bytes(for: .enter)
        try await Task.sleep(for: .milliseconds(200))
        #expect(screen.text(0) != "hello")
        screen.visible = true
        #expect(await eventually { screen.text(0) == "hello" })
    }

    @Test func statusReadsTheServersEntries() throws {
        let id = UUID()
        let s = try #require(SessionStatus(["session": id.uuidString, "agent": "claude", "activity": "needsInput",
                                            "need": "permission", "prompt": "p1", "cwd": "/w/proj",
                                            "meta": ["name": "Fix login", "hidden": ""]]))
        #expect(s.asksPermission && s.name == "Fix login" && !s.hidden)
        let hidden = try #require(SessionStatus(["session": id.uuidString, "cwd": "/w/proj", "meta": ["hidden": "1"]]))
        #expect(hidden.hidden && hidden.name == "proj" && !hidden.asksPermission)
        #expect(SessionStatus(["session": "nope"]) == nil)
    }

    /// The Mac's sidebar order, folders as headers (nested ones inside), folded ones keeping only theirs.
    @Test func listFollowsTheSidebar() throws {
        func s(_ name: String, _ order: Int?, _ folder: String? = nil) -> SessionStatus {
            var meta = ["name": name]
            if let order { meta["order"] = String(order) }
            if let folder { meta["folder"] = folder }
            return SessionStatus(["session": UUID().uuidString, "activity": "idle", "meta": meta])!
        }
        let sessions = [s("late", nil), s("c", 4, "Job/Checks"), s("a", 0), s("b", 2, "Job"), s("d", 5, "Job")]
        func names(_ rows: [ListRow]) -> [String] {
            rows.map {
                switch $0 {
                case .folder(_, let name, let depth, let count): "\(depth)[\(name) \(count)]"
                case .session(let s, let depth): "\(depth)\(s.name)"
                }
            }
        }
        #expect(names(SessionStatus.rows(sessions) { _ in false }) == ["0a", "0[Job 3]", "1b", "1[Checks 1]", "2c", "1d", "0late"])
        #expect(names(SessionStatus.rows(sessions) { $0 == "Job" }) == ["0a", "0[Job 3]", "0late"])
    }
}

/// Against a throwaway sshd (scripts/ios-e2e.sh): skipped without it.
@MainActor
struct LinkTests {
    nonisolated static let env = ProcessInfo.processInfo.environment
    nonisolated static var configured: Bool { env["CORRAL_E2E_PORT"] != nil }

    static func machine(hostKeys: [String]? = nil) -> PairingInfo.Machine {
        PairingInfo.Machine(id: "e2e", name: "E2E", user: env["CORRAL_E2E_USER"] ?? "", port: Int(env["CORRAL_E2E_PORT"] ?? "") ?? 0,
                            addresses: ["127.0.0.1"], hostKeys: hostKeys ?? [env["CORRAL_E2E_HOSTKEY"] ?? ""])
    }

    static func key(_ name: String = "CORRAL_E2E_KEY") throws -> NIOSSHPrivateKeyBox {
        let pem = String(decoding: try #require(Data(base64Encoded: env[name] ?? "")), as: UTF8.self)
        return NIOSSHPrivateKeyBox(key: NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(pemRepresentation: pem)))
    }

    static func connected(_ name: String = "CORRAL_E2E_KEY") async throws -> WireClient {
        let client = WireClient()
        try await client.connect(to: machine(), key: try key(name))
        return client
    }

    static func run(_ script: String, on client: WireClient, in folder: String = "/", cols: Int = 30, rows: Int = 4) async throws -> UUID {
        let reply = try await client.request("spawn", ["path": "/bin/sh", "args": ["-c", script], "env": ["PATH": "/usr/bin:/bin"], "cwd": folder, "cols": cols, "rows": rows])
        return try #require((reply["session"] as? String).flatMap(UUID.init(uuidString:)))
    }

    /// The Mac's name on the local network comes first; elsewhere nothing answers to it.
    @Test(.enabled(if: configured)) func aNameNobodyHasIsSkipped() async throws {
        #expect(SSHLink.isLocalName("Mac.local") && !SSHLink.isLocalName("mac.local.example.com"))
        var machine = Self.machine()
        machine.id = PairingInfo.Machine.thisMac
        machine.addresses.insert("corral-nobody-has-this.local", at: 0)
        let client = WireClient()
        // The user's own go first, once each.
        var tried: [String] = [], result: [String: AddressTry] = [:]
        try await client.connect(to: machine, own: ["corral-nor-this.local", "127.0.0.1"], key: try Self.key()) {
            if $1 == .trying { tried.append($0) }
            result[$0] = $1
            return true
        }
        client.close()
        #expect(tried == ["corral-nor-this.local", "127.0.0.1"])
        #expect(result["corral-nor-this.local"] != .connected && result["127.0.0.1"] == .connected)
        tried = []
        let second = WireClient()
        try await second.connect(to: machine, key: try Self.key()) {
            if $1 == .trying { tried.append($0) }
            return true
        }
        second.close()
        #expect(tried == ["corral-nobody-has-this.local", "127.0.0.1"])
    }

    /// Takes no connection and refuses none, as an address behind a VPN that is off: listening on ::1, its queue full.
    final class DeadAddress {
        static let address = "::1"
        private var fds: [Int32] = []
        init(port: Int) throws {
            var a = sockaddr_in6()
            a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = in_port_t(port).bigEndian
            a.sin6_addr = in6addr_loopback
            func with(_ fd: Int32, _ call: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32 {
                withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { call(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            }
            let listener = socket(AF_INET6, SOCK_STREAM, 0)
            fds.append(listener)
            var on: Int32 = 1
            setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
            try #require(with(listener, bind) == 0 && listen(listener, 1) == 0)
            for _ in 0..<8 {
                let fd = socket(AF_INET6, SOCK_STREAM, 0)
                fds.append(fd)
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                _ = with(fd, connect)
            }
        }
        deinit { for fd in fds { close(fd) } }
    }

    /// Tailscale is off: its address takes its whole timeout, the one after it is there meanwhile.
    @Test(.enabled(if: configured)) func aDeadAddressHoldsNobodyUp() async throws {
        var machine = Self.machine()
        let dead = try DeadAddress(port: machine.port)
        defer { withExtendedLifetime(dead) {} }
        machine.addresses = [DeadAddress.address, "127.0.0.1"]
        let client = WireClient(), key = try Self.key()
        var tries: [String: AddressTry] = [:]
        let took = try await ContinuousClock().measure {
            try await client.connect(to: machine, key: key) {
                tries[$0] = $1
                return true
            }
        }
        client.close()
        #expect(took < .seconds(3), "\(took)")
        #expect(tries["127.0.0.1"] == .connected && tries[DeadAddress.address] != .connected)

        // A refusal ends it once the one before failed too, and cancelling doesn't wait for anything.
        tries = [:]
        let stranger = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        do {
            _ = try await SSHLink.open(to: machine, key: stranger) {
                tries[$0] = $1
                return true
            }
            Issue.record("A strange key got in")
        } catch {
            guard case SSHLink.LinkError.refused = error else { throw error }
        }
        #expect(tries == [DeadAddress.address: .failed("No answer"), "127.0.0.1": .failed("Refused")])
        machine.addresses = [DeadAddress.address]
        let only = machine, connecting = Task { try await SSHLink.open(to: only, key: stranger) }
        try await Task.sleep(for: .milliseconds(200))
        let ended = await ContinuousClock().measure {
            connecting.cancel()
            _ = await connecting.result
        }
        #expect(ended < .seconds(1), "\(ended)")
        await #expect(throws: CancellationError.self) { _ = try await connecting.value }
    }

    /// A key the Mac took out is said so, not hidden by the addresses after it; a newer connect ends an older one.
    @Test(.enabled(if: configured)) func aRefusalAtTheMacIsFinal() async throws {
        var machine = Self.machine()
        machine.id = PairingInfo.Machine.thisMac
        machine.addresses.append("corral-nobody-has-this.local")
        var tried: [String] = []
        let stranger = NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey())
        do {
            _ = try await SSHLink.open(to: machine, own: ["127.0.0.1"], key: stranger) {
                if $1 == .trying { tried.append($0) }
                return true
            }
            Issue.record("A strange key got in")
        } catch {
            guard case SSHLink.LinkError.refused = error else { throw error }
        }
        #expect(tried == ["127.0.0.1"])
        tried = []
        await #expect(throws: CancellationError.self) {
            _ = try await SSHLink.open(to: machine, own: ["corral-nor-this.local"], key: stranger) {
                if $1 == .trying { tried.append($0) }
                return tried.count < 2
            }
        }
        #expect(tried == ["corral-nor-this.local", "127.0.0.1"])
    }

    @Test(.enabled(if: configured)) func watchesASessionThroughSSH() async throws {
        let client = try await Self.connected()
        var output: [UUID: TerminalScreen] = [:]
        var pushes: [String] = []
        client.onOutput = { output[$0]?.feed($1) }
        client.onPush = { pushes.append($0.type) }
        defer { client.close() }
        let hello = try await client.request("hello")

        let id = try await Self.run("printf 'from the server'; sleep 30", on: client, cols: 40, rows: 5)
        let observing = try await client.request("observe")
        #expect((observing["sessions"] as? [[String: Any]])?.contains { $0["session"] as? String == id.uuidString } == true)

        _ = try await client.request("attach", ["session": id.uuidString]) { reply in
            output[id] = TerminalScreen(cols: UInt16(reply["cols"] as? Int ?? 0), rows: UInt16(reply["rows"] as? Int ?? 0))
        }
        let screen = try #require(output[id])
        #expect(screen.cols == 40 && screen.rows == 5)
        #expect(await eventually { screen.says("from the server") })

        #expect(hello["restricted"] as? Bool == false)
        // Its line's --phone: the server noted this connection.
        let seen = try await client.request("phones-seen")["seen"] as? [String: Double]
        #expect(seen?[(Self.env["CORRAL_E2E_PHONE"] ?? "").uppercased()] != nil)
        // Typed into a session that echoes it.
        let echoId = try await Self.run("exec cat", on: client)
        _ = try await client.request("attach", ["session": echoId.uuidString]) { reply in
            output[echoId] = TerminalScreen(cols: 30, rows: 4)
        }
        let echoScreen = try #require(output[echoId])
        client.input(echoId, await echoScreen.bytes(forText: "typed on the phone"))
        client.input(echoId, await echoScreen.bytes(for: .enter))
        #expect(await eventually { echoScreen.says("typed on the phone") })
        _ = try await client.request("close", ["session": echoId.uuidString])

        // The Mac resizes it: the phone's grid follows.
        let mac = try await Self.connected()
        defer { mac.close() }
        client.onPush = { m in
            pushes.append(m.type)
            if m.type == "size", let c = m["cols"] as? Int, let r = m["rows"] as? Int { screen.resize(cols: UInt16(c), rows: UInt16(r)) }
        }
        _ = try await mac.request("resize", ["session": id.uuidString, "cols": 50, "rows": 7])
        #expect(await eventually { screen.cols == 50 && screen.rows == 7 && screen.grid.count == 7 })

        _ = try await client.request("close", ["session": id.uuidString])
    }

    /// No Corral is open at the throwaway machine: its server says so, which is no refusal.
    @Test(.enabled(if: configured)) func aClosedCorralIsNoRefusal() async throws {
        let remote = Remote(machine: Machine(pairing: UUID(), info: Self.machine()))
        await remote.connect()
        defer { remote.disconnect() }
        await #expect { _ = try await remote.app(["cmd": "bots"]) } throws: { ($0 as? WireClient.ServerError)?.isClosed == true }
    }

    /// Sent right after each other: each goes in with its own Return.
    @Test(.enabled(if: configured)) func messagesGoInOneAfterAnother() async throws {
        let client = try await Self.connected()
        defer { client.close() }
        let script = "while IFS= read -r line; do echo \"got <$line>\"; done"
        let id = try await Self.run(script, on: client, cols: 40, rows: 12)
        let remote = Remote(machine: Machine(pairing: UUID(), info: Self.machine()))
        await remote.connect()
        defer { remote.disconnect() }
        #expect(remote.state == .ready && remote.canType)
        let screen = try await remote.attach(id, dark: false)
        var problems = 0
        for text in ["one", "two", "three"] {
            let taken = remote.send(message: text, to: id, screen: screen, failed: { problems += 1 }, withheld: { problems += 1 },
                                    unsure: { problems += 1 })
            #expect(taken)
        }
        func got() -> [String] {
            screen.grid.indices.map(screen.text).filter { $0.hasPrefix("got <") }
        }
        #expect(await eventually { got().count == 3 })
        #expect(got() == ["got <one>", "got <two>", "got <three>"] && problems == 0, "\(got())")

        // The terminal is attached anew meanwhile: neither goes through, and the next one isn't held back.
        for text in ["four", "five"] {
            _ = remote.send(message: text, to: id, screen: screen, failed: { problems += 1 }, withheld: { problems += 1 }, unsure: { problems += 1 })
        }
        let again = try await remote.attach(id, dark: false)
        #expect(await eventually { problems == 2 })
        let taken = remote.send(message: "six", to: id, screen: again, failed: { problems += 1 }, withheld: { problems += 1 })
        #expect(taken)
        #expect(await eventually { again.says("six>") })
        #expect(problems == 2)
        _ = try await client.request("close", ["session": id.uuidString])
    }

    /// A session makes an image in its folder: the full key lists and reads it in parts, the approve-only one can't.
    @Test(.enabled(if: configured)) func mediaComesInParts() async throws {
        let dir = try #require(Self.env["CORRAL_E2E_MEDIA"])
        let client = try await Self.connected()
        defer { client.close() }
        let id = try await Self.run("head -c 2500000 /dev/zero > shot.png; printf made; sleep 30", on: client, in: dir)
        var files: [MediaFile] = []
        let end = Date().addingTimeInterval(5)
        while files.first?.size != 2_500_000, Date() < end {
            files = (try await client.request("media", ["session": id.uuidString])["files"] as? [[String: Any]] ?? []).compactMap(MediaFile.init)
            try await Task.sleep(for: .milliseconds(100))
        }
        let shot = try #require(files.first)
        #expect(shot.path == "shot.png" && !shot.isVideo)
        var got = 0
        while got < shot.size {
            let r = try await client.request("media-read", ["session": id.uuidString, "path": shot.path, "offset": got])
            let data = try #require((r["data"] as? String).flatMap { Data(base64Encoded: $0) })
            #expect(!data.isEmpty && (r["size"] as? Int) == 2_500_000)
            got += data.count
        }
        #expect(got == 2_500_000)

        let watcher = try await Self.connected("CORRAL_E2E_WATCHER")
        defer { watcher.close() }
        await #expect(throws: WireClient.ServerError.self) { try await watcher.request("media", ["session": id.uuidString]) }
    }

    /// A photo from the camera, held sideways: its pixels are upright in the file, and no metadata says to turn it.
    @Test func takenPhotosAreUpright() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let flat = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20), format: format).image { c in
            UIColor.red.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let held = UIImage(cgImage: try #require(flat.cgImage), scale: 1, orientation: .right)
        let outbox = Outbox(root: dir)
        let file = try await Task.detached { try outbox.add(photo: held, taken: Date(timeIntervalSince1970: 0)) }.value
        #expect(file.name.hasPrefix("Photo-19") && file.name.hasSuffix(".jpg") && !file.name.contains(":"))
        let saved = try #require(UIImage(contentsOfFile: outbox.url(file).path))
        #expect(saved.imageOrientation == .up && saved.cgImage?.width == 20 && saved.cgImage?.height == 40)
    }

    /// A document goes to the session's machine as the app sends it, and goes on where a try before stopped.
    @Test(.enabled(if: configured)) func aFileGoesAlong() async throws {
        let remote = Remote(machine: Machine(pairing: UUID(), info: try Self.machine()))
        await remote.connect()
        defer { remote.disconnect() }
        #expect(remote.state == .ready && remote.takesFiles)
        let dir = FileManager.default.temporaryDirectory.appending(path: "up-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = Data((0..<900_000).map { UInt8(truncatingIfNeeded: $0 / 3) }), source = dir.appending(path: "plan.pdf")
        try data.write(to: source)
        let outbox = Outbox(root: dir.appending(path: "outbox")), file = try outbox.add(source)
        _ = try await remote.request(AttachedFile.feature, ["file": file.id, "name": file.name, "size": file.size, "offset": 0,
                                                            "data": data.prefix(1000).base64EncodedString()])
        var steps: [Double] = []
        let mention = try await remote.upload(file, from: outbox.url(file), for: nil) { steps.append($0) }
        let there = try #require(AttachedFile.split(mention).files.first)
        #expect((steps.first ?? 0) > 0 && steps == steps.sorted() && there.name == "plan.pdf")
        // The simulator shares the Mac's disk.
        #expect(FileManager.default.contents(atPath: there.path) == data)
    }

    /// The line a phone gets by default: watching and answering only, through the same server.
    @Test(.enabled(if: configured)) func approveOnlyWatchesButCantRun() async throws {
        let full = try await Self.connected()
        defer { full.close() }
        let id = try await Self.run("printf 'watch me'; sleep 30", on: full)

        let phone = try await Self.connected("CORRAL_E2E_WATCHER")
        var screen: TerminalScreen?
        phone.onOutput = { if $0 == id { screen?.feed($1) } }
        defer { phone.close() }
        var listed: [String] = []
        _ = try await phone.request("observe") { reply in
            listed = (reply["sessions"] as? [[String: Any]] ?? []).compactMap { $0["session"] as? String }
        }
        #expect(listed.contains(id.uuidString))
        _ = try await phone.request("attach", ["session": id.uuidString]) { reply in
            screen = TerminalScreen(cols: UInt16(reply["cols"] as? Int ?? 0), rows: UInt16(reply["rows"] as? Int ?? 0))
        }
        #expect(await eventually { screen?.says("watch me") == true })

        await #expect(throws: WireClient.ServerError.self) {
            try await phone.request("spawn", ["path": "/bin/sh", "cwd": "/", "cols": 10, "rows": 2])
        }
        // Its typing is dropped: the hello says so, and nothing reaches the session.
        let hello = try await phone.request("hello")
        #expect(hello["restricted"] as? Bool == true)
        phone.input(id, Data("echo leaked\r".utf8))
        let probe = try await phone.request("text", ["session": id.uuidString])
        #expect((probe["text"] as? String)?.contains("leaked") == false)
        await #expect(throws: WireClient.ServerError.self) {
            try await phone.request("answer", ["session": id.uuidString, "prompt": "stale", "allow": true])
        }
        _ = try await full.request("close", ["session": id.uuidString])
    }

    @Test(.enabled(if: configured)) func refusesAnUnpinnedHostKey() async throws {
        let client = WireClient()
        await #expect {
            try await client.connect(to: Self.machine(hostKeys: ["SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"]), key: try Self.key())
        } throws: { error in
            if case SSHLink.LinkError.unknownHostKey = error { return true }
            return false
        }
        await #expect(throws: SSHLink.LinkError.self) {
            try await client.connect(to: Self.machine(hostKeys: []), key: try Self.key())
        }
    }

    @Test(.enabled(if: configured)) func refusesAKeyTheServerDoesntKnow() async throws {
        let client = WireClient()
        let stranger = NIOSSHPrivateKeyBox(key: NIOSSHPrivateKey(p256Key: P256.Signing.PrivateKey()))
        await #expect {
            try await client.connect(to: Self.machine(), key: stranger)
        } throws: { error in
            if case SSHLink.LinkError.refused = error { return true }
            return false
        }
    }
}

/// The chat as it scrolls, in a window of its own.
@MainActor
@Suite struct ReviewedTests {
    func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "reviewed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func linksOnlyLeadToTheWeb() {
        func links(_ text: String) -> [URL] { AgentText.markdown(text).runs.compactMap(\.link) }
        #expect(links("[a](shortcuts://run) [b](tel:123) [c](https://a.example/x)") == [URL(string: "https://a.example/x")!])
        #expect(String(AgentText.markdown("[bank.example](https://evil.example)").characters) == "bank.example (evil.example)")
    }

    /// iOS may start the app before the iPhone is unlocked: what can't be read isn't none.
    @Test func whatCantBeReadStays() throws {
        let dir = try folder(), file = dir.appending(path: "machines.json"), drafts = dir.appending(path: "drafts.json"), fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        let machine = machine("mac")
        try JSONEncoder().encode([machine]).write(to: file)
        let session = UUID(), first = Drafts(directory: dir)
        first[machine.id, session].text = "unsent"
        first.save()
        for f in [file, drafts] { try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path) }
        let machines = Machines(directory: dir), later = Drafts(directory: dir)
        #expect(machines.isLocked && machines.all.isEmpty)
        machines.remove("x")
        later[machine.id, UUID()].text = "new"
        later.save()
        for f in [file, drafts] { try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path) }
        machines.load()
        later.load()
        #expect(!machines.isLocked && machines.all == [machine] && later[machine.id, session].text == "unsent")
        // Paired again: the same Mac under a new id.
        let code = PairingInfo(phone: UUID(), machines: [machine.info]), ids = machines.add(code)
        #expect(ids == [machine.id: machines.all[0].id])
        later.rename(ids)
        later.keep(machines: [machines.all[0].id])
        #expect(later[machines.all[0].id, session].text == "unsent")
    }

    @Test func theNextPartIsOnItsWay() async throws {
        let size = Int64(AttachedFile.maxPart) * 3 + 10
        var asked: [Int64] = [], short = false
        let parts = ReadAhead { offset -> Int64 in
            asked.append(offset)
            // The first comes only once the second is asked for.
            for _ in 0..<200 where asked.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            return asked.count < 2 ? 0 : min(Int64(short ? 100 : AttachedFile.maxPart), size - offset)
        }
        var offset: Int64 = 0
        while offset < size {
            let n = try await parts.part(at: offset, of: size)
            try #require(n > 0)
            offset += n
        }
        #expect(offset == size && asked == (0..<4).map { $0 * Int64(AttachedFile.maxPart) })
        // A part shorter than asked for: the one on its way isn't what comes next.
        (asked, short) = ([], true)
        #expect(try await parts.part(at: 0, of: size) == 100)
        #expect(try await parts.part(at: 100, of: size) == 100 && asked.contains(100))
        parts.stop()
    }

    @Test func oldFilesMakeRoom() async throws {
        let dir = try folder(), fm = FileManager.default
        defer { try? fm.removeItem(at: dir) }
        for (i, name) in ["old", "newer", "now"].enumerated() {
            let f = dir.appending(path: name, directoryHint: .isDirectory)
            try fm.createDirectory(at: f, withIntermediateDirectories: true)
            try Data(count: 100).write(to: f.appending(path: "a"))
            try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i) * 10 - 100)], ofItemAtPath: f.appending(path: "a").path)
        }
        await ChatFiles.trim(dir.appending(path: "old"), to: 250)
        #expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["now", "old"])
        // Later: only the one that may still be on screen.
        await ChatFiles.trim(dir.appending(path: "now"), now: .now + 300)
        #expect(try fm.contentsOfDirectory(atPath: dir.path).sorted() == ["now", "old"])
        await ChatFiles.trim(dir.appending(path: "now"), now: .now + 700)
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["now"])
    }

    /// Big ones count for more: 80 photos took over 100 MB.
    @Test func previewsAreKeptBySize() async throws {
        let files = ChatFiles(), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let all = try (0..<80).map { i in try #require(ChatFile(["file": String(format: "%012x", i), "name": "a.png"])) }
        for f in all { files.keep(UIGraphicsImageRenderer(size: CGSize(width: 720, height: 540), format: format).image { _ in }, f.id) }
        var bytes = 0
        for f in all { bytes += await files.preview(f, room: UUID(), from: nil)?.bytes ?? 0 }
        #expect(bytes > ChatFiles.keptPreviews / 2 && bytes <= ChatFiles.keptPreviews, "\(bytes)")
        #expect(await files.preview(all[79], room: UUID(), from: nil) != nil)
    }
}

@Suite struct SessionPlacesTests {
    /// The machine chosen before answers after the one chosen now.
    @Test func aLateAnswerIsLeftOut() async throws {
        let places = SessionPlaces(), (late, answer) = AsyncStream.makeStream(of: Void.self)
        var asked = false
        let before = Task {
            await places.load {
                asked = true
                // As a request does: called off, it still waits for its answer.
                await Task { for await _ in late { break } }.value
                return Message(fields: ["agents": ["codex"], "dirs": ["/old"]])
            }
        }
        #expect(await eventually { asked })
        before.cancel()
        let now = Task { await places.load { Message(fields: ["agents": ["claude"], "dirs": ["/new"]]) } }
        await now.value
        answer.yield()
        await before.value
        #expect(places.agents == ["claude"] && places.dirs == ["/new"] && places.agent == "claude" && !places.loading)
    }
}

@Suite struct MessageScrollTests {
    struct Line: Identifiable, Equatable { let id: Int; var height: CGFloat = 0 }
    @Observable final class Log {
        var lines: [Line] = []
        var working = false
        /// Times the loader of earlier messages came up.
        var loads = 0
        /// The message field below the chat.
        var field: CGFloat = 50
        var stay = 0
    }
    struct Chat: View {
        let log: Log
        var body: some View {
            NavigationStack { MessageScroll(messages: log.lines, stay: log.stay) { ProgressView().task(id: log.lines.first?.id) { log.loads += 1 } } row: { l in
                Text("Message \(l.id)").frame(height: l.height)
            } bottom: { if log.working { Color.gray.frame(height: 30) } }
                .safeAreaInset(edge: .bottom, spacing: 0) { Color.blue.frame(height: log.field) }
                .navigationTitle("Chat").navigationBarTitleDisplayMode(.inline) }
        }
    }

    static func height(_ i: Int) -> CGFloat { 40 + CGFloat(abs(i) * 37 % 160) }
    static func lines(_ r: ClosedRange<Int>) -> [Line] { r.map { Line(id: $0, height: height($0)) } }

    let log = Log(), window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
    init() async throws {
        log.lines = Self.lines(1...100)
        window.windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        window.rootViewController = UIHostingController(rootView: Chat(log: log))
        window.isHidden = false
        try await settle()
    }
    /// Until nothing moved for 8 frames: a change is laid out with the next one or two.
    func settle() async throws {
        var last: [CGFloat] = [], quiet = 0
        for _ in 0..<120 where quiet < 8 {
            try await Task.sleep(for: .milliseconds(16))
            let s = scroll, now = [s.contentSize.height, s.contentOffset.y, s.contentInset.bottom, s.bounds.height]
            quiet = now == last ? quiet + 1 : 0
            last = now
        }
    }
    var scroll: UIScrollView {
        // Not `lazy.compactMap(find).first`: that looks twice at each level, 3 ms in all.
        func find(_ v: UIView) -> UIScrollView? {
            if let s = v as? UIScrollView { return s }
            for u in v.subviews { if let s = find(u) { return s } }
            return nil
        }
        return find(window)!
    }
    var below: CGFloat { scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.contentOffset.y - scroll.bounds.height }
    /// Until `by` is left below.
    func up(_ by: CGFloat) async throws {
        // As a finger does: anything else counts as the app's own and is taken back.
        let s = scroll
        s.delegate?.scrollViewWillBeginDragging?(s)
        for _ in 0..<300 where by > 0 ? below < by : below > 1 {
            // Less than a screen, so every row on the way is laid out.
            s.contentOffset.y -= by > 0 ? 300 : -min(300, below)
            try await Task.sleep(for: .milliseconds(8))
        }
        s.delegate?.scrollViewDidEndDragging?(s, willDecelerate: false)
        try await settle()
    }
    /// What is on screen, above the line that shows work and left of the button.
    func shot() -> Data {
        let area = CGRect(x: 0, y: 60, width: 300, height: 500), format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: area.size, format: format).image { _ in
            window.drawHierarchy(in: window.bounds.offsetBy(dx: -area.minX, dy: -area.minY), afterScreenUpdates: false)
        }
        return image.pngData()!
    }

    /// Looks at every frame: also one that is put right with the next would flicker.
    final class Frames: NSObject {
        let look: () -> Void
        init(_ look: @escaping () -> Void) { self.look = look }
        @objc func tick() { look() }
    }

    /// A row opened by hand at the end: it grows down, its top stays. Closed again, the end is followed as before.
    @Test func aRowOpenedAtTheEndStays() async throws {
        defer { window.isHidden = true }
        let height = log.lines[98].height
        log.lines[98].height += 400
        log.stay += 1
        try await settle()
        // All of it went below what is on screen.
        #expect(abs(below - 400) < 2, "\(below)")
        log.lines[98].height = height
        log.stay += 1
        try await settle()
        #expect(below < 2)
        log.lines += Self.lines(101...103)
        try await settle()
        #expect(below < 2)
    }

    @Test func whatIsReadStaysPut() async throws {
        defer { window.isHidden = true }
        #expect(below < 2)
        // At the end it follows.
        log.lines += Self.lines(101...103)
        try await settle()
        #expect(below < 2, "\(below)")
        // In the ones laid out at once, then far up in the lazy ones.
        for (round, way) in [CGFloat(1500), 15000].enumerated() {
            try await up(way)
            // What fades in with the scrolling is there.
            var before = shot(), quiet = 0
            for _ in 0..<120 where quiet < 8 {
                try await Task.sleep(for: .milliseconds(16))
                let now = shot()
                quiet = now == before ? quiet + 1 : 0
                before = now
            }
            #expect(below >= way, "round \(round): \(below)")
            var other = 0, looked = 0
            let still = before, frames = Frames { looked += 1; if shot() != still { other += 1 } }
            let link = CADisplayLink(target: frames, selector: #selector(Frames.tick))
            link.add(to: .main, forMode: .common)
            defer { link.invalidate() }
            for step in 0..<5 {
                let n = log.lines.last!.id, start = log.lines[0].id
                switch step {
                case 0: log.lines += Self.lines(n + 1...n + 3)
                case 1: log.working.toggle()
                case 2: log.lines[log.lines.count - 1].height += 300
                case 3: log.lines += Self.lines(n + 1...n + 45)
                // Earlier ones above it, as they load.
                default: log.lines = Self.lines(start - 50...start - 1) + log.lines
                }
                try await settle()
                #expect(other == 0 && looked > 3, "round \(round) step \(step): \(other) of \(looked) frames moved")
                (other, looked) = (0, 0)
            }
            link.invalidate()
        }
        // Back at the end it follows again.
        try await up(0)
        log.lines += Self.lines(500...502)
        try await settle()
        #expect(below < 2, "\(below)")
    }

    /// A message and the line that shows work come together: both have their room.
    @Test func theLineBelowGrowsWithAMessage() async throws {
        defer { window.isHidden = true }
        log.lines = Self.lines(1...3)
        try await settle()
        let before = scroll.contentSize.height
        log.lines += Self.lines(4...4)
        log.working = true
        try await settle()
        #expect(abs(scroll.contentSize.height - before - Self.height(4) - 30 - 28) < 1 && below < 2, "\(scroll.contentSize.height - before)")
        log.working = false
        try await settle()
        #expect(abs(scroll.contentSize.height - before - Self.height(4) - 14) < 1)
    }

    /// Read further up, and then nothing of it is left, or less is below: never an empty screen.
    @Test func whatIsReadCanGo() async throws {
        defer { window.isHidden = true }
        log.working = true
        try await up(4000)
        #expect(below > 3000)
        log.lines = Self.lines(1000...1010)
        try await settle()
        #expect(below < 2 && scroll.contentOffset.y >= -scroll.adjustedContentInset.top, "\(below)")
        log.lines = Self.lines(1000...1040)
        try await settle()
        log.lines[log.lines.count - 1].height += 600
        try await settle()
        try await up(500)
        log.lines[log.lines.count - 1].height -= 600
        try await settle()
        #expect(below > -1, "\(below)")
    }

    /// Only near the top: a long chat otherwise loads all of itself, page after page.
    @Test func earlierMessagesLoadOnlyNearTheTop() async throws {
        defer { window.isHidden = true }
        #expect(log.loads == 0)
        log.lines = Self.lines(-200...0) + log.lines
        try await settle()
        #expect(log.loads == 0 && below < 2, "\(log.loads) loads, \(below)")
        // The heights above are guesses until they are reached.
        let s = scroll
        s.delegate?.scrollViewWillBeginDragging?(s)
        for _ in 0..<400 where s.contentOffset.y > 300 {
            s.contentOffset.y -= 300
            try await Task.sleep(for: .milliseconds(8))
        }
        s.delegate?.scrollViewDidEndDragging?(s, willDecelerate: false)
        try await settle()
        #expect(log.loads > 0, "at \(s.contentOffset.y)")
    }

    /// What grows, slides in or takes room at the bottom never ends following: only the user does.
    @Test func theEndIsFollowed() async throws {
        defer { window.isHidden = true }
        for step in 0..<30 {
            withAnimation(step % 2 == 0 ? .snappy : nil) {
                switch step % 3 {
                case 0: log.lines += Self.lines(200 + step * 10...202 + step * 10)
                case 1: log.lines[log.lines.count - 1].height += 180
                default: log.working.toggle()
                }
            }
            if step == 12 { withAnimation { log.field = 350 } }
            if step == 20 { withAnimation { log.field = 50 } }
            try await Task.sleep(for: .milliseconds(step % 4 * 40))
        }
        try await settle()
        #expect(below < 2, "\(below)")
        // Each as tall as it is: rows made off screen once had a bar's height on top.
        log.lines += Self.lines(900...905)
        try await settle()
        let list = try #require(scroll as? MessageListView<Int>)
        for l in log.lines.suffix(6) { #expect(list.heights[.message(l.id)] == l.height, "\(l)") }
        // Above the field, not behind it.
        #expect(scroll.contentInset.bottom >= 50 && scroll.contentInset.bottom < 150, "\(scroll.contentInset)")
    }

    /// Opening a long chat and every message that comes in cost no more than what is on screen.
    @Test func aLongChatStaysQuick() async throws {
        defer { window.isHidden = true }
        let clock = ContinuousClock()
        var slowest = Duration.zero
        log.lines = Self.lines(-4000...100)
        for i in 101...130 {
            let took = clock.measure {
                log.lines += Self.lines(i...i)
                window.layoutIfNeeded()
            }
            try await Task.sleep(for: .milliseconds(16))
            slowest = max(slowest, took)
        }
        #expect(slowest < .milliseconds(100), "\(slowest)")
        #expect(below < 2)
    }
}

@Suite struct DictatedTextTests {
    @Test func aSentenceIsReplacedUntilItIsDone() {
        var t = DictatedText()
        for (words, done) in [("Fix", false), ("Fix the bug in", false), ("Fix the login.", true), (" Then", false), (" Then run the tests.", true)] { t.hear(words, done: done) }
        #expect(t.text == "Fix the login. Then run the tests." && t.caret == t.text.utf16.count)
        // An empty last result takes nothing away.
        t.hear("", done: true)
        #expect(t.text == "Fix the login. Then run the tests.")
    }

    @Test func wordsGoInAtTheCaret() {
        var t = DictatedText("Fix the bug, please", caret: 7)
        t.hear("login", done: false)
        #expect(t.text == "Fix the login bug, please")
        t.hear("login page", done: true)
        #expect(t.text == "Fix the login page bug, please" && t.caret == 18)
        // No gap before punctuation, none doubled.
        t = DictatedText("Fix , please", caret: 4)
        t.hear("this", done: true)
        #expect(t.text == "Fix this, please")
        // Never inside a character.
        t = DictatedText("👍🏽", caret: 1)
        t.hear("yes", done: true)
        #expect(t.text == "yes 👍🏽")
    }

    @Test func typingMeanwhileStaysAndIsNotSaidTwice() {
        var t = DictatedText()
        t.hear("Look at the bog", done: false)
        t.edited("Look at the bug", caret: 15)
        // The rest of the sentence only.
        t.hear("Look at the bog in the", done: false)
        t.hear("Look at the bog in the server.", done: true)
        #expect(t.text == "Look at the bug in the server.")
        t.hear("Then stop.", done: true)
        #expect(t.text == "Look at the bug in the server. Then stop.")
        // Cleared: only what comes after.
        t.hear("One two", done: false)
        t.edited("", caret: 0)
        t.hear("One two three", done: true)
        #expect(t.text == "three")
        // It ends before what was on screen: the rest isn't said again with the next one.
        t = DictatedText()
        t.hear("one two three four", done: false)
        t.edited("one two three four!", caret: 19)
        t.hear("one two", done: true)
        t.hear("three four five", done: true)
        #expect(t.text == "one two three four! five")
        // The caret put elsewhere.
        t = DictatedText("a c")
        t.edited("a c", caret: 2)
        t.hear("b", done: true)
        #expect(t.text == "a b c")
    }

    @Test func whatIsNewInASentence() {
        func new(_ kept: String, _ words: String) -> String { DictatedText.after(kept, in: words).new.trimmingCharacters(in: .whitespaces) }
        #expect(new("log in", "login page") == "page")
        #expect(new("the login", "the log in page") == "page")
        #expect(new("Look at the bog", "Look at the bug, then stop") == "then stop")
        #expect(new("Look at", "Look at the bug") == "the bug")
        #expect(new("Look", "Look") == "" && new("Look at", "Look") == "" && new("", "Look") == "Look")
        #expect(new("ログイン", "ログインページを見て") == "ページを見て")
        var t = DictatedText()
        t.hear("看这个", done: false)
        t.edited("看这个。", caret: 4)
        t.hear("看这个页面", done: true)
        #expect(t.text == "看这个。页面")
    }

    @Test func theLanguagesOffered() {
        #expect(DictationLanguage.offered(["en-DE", "de-DE", "en-US", "de-AT", "emoji", "fr-FR"]) == ["en-DE", "de-DE", "fr-FR"])
        #expect(DictationLanguage.shown(chosen: nil, own: ["en-DE", "de-DE"]) == ("en-DE", ["en-DE", "de-DE"]))
        #expect(DictationLanguage.shown(chosen: "de-AT", own: ["en-DE", "de-DE"]) == ("de-AT", ["en-DE", "de-AT"]))
        #expect(DictationLanguage.shown(chosen: "it-IT", own: ["en-DE", "de-DE", "fr-FR"]) == ("it-IT", ["en-DE", "de-DE", "it-IT"]))
        #expect(DictationLanguage.shown(chosen: nil, own: []) == ("en-US", ["en-US"]))
        #expect(DictationLanguage.shown(chosen: nil, own: ["de-DE"]) == ("de-DE", ["de-DE", "en-US"]))
    }
}

/// Gives a line each time the test says so, one per piece of sound: nothing without the microphone.
nonisolated final class Lines: SoundSource, Recognizer {
    struct Run { let id: UUID, out: AsyncStream<Sound>.Continuation }
    let runs = Mutex<[Run]>([]), stopped = Mutex<[UUID]>([])
    private let lines = Mutex<[(String, Bool)]>([])
    let loading: @Sendable () throws -> Void
    /// The microphone takes this long to start.
    let delay: Duration

    init(delay: Duration = .zero, loading: @escaping @Sendable () throws -> Void = {}) { (self.delay, self.loading) = (delay, loading) }

    func say(_ words: String, done: Bool = false) {
        lines.withLock { $0.append((words, done)) }
        runs.withLock { _ = $0.last?.out.yield(Sound(buffer: AVAudioPCMBuffer())) }
    }
    func start(_ run: UUID, level: @escaping @MainActor @Sendable (Double) -> Void) async throws -> AsyncStream<Sound> {
        try? await Task { [delay] in try await Task.sleep(for: delay) }.value
        await level(0.5)
        let (stream, out) = AsyncStream<Sound>.makeStream()
        runs.withLock { $0.append(Run(id: run, out: out)) }
        return stream
    }
    func stop(_ run: UUID) async {
        stopped.withLock { $0.append(run) }
        runs.withLock { r in r.filter { $0.id == run }.forEach { $0.out.finish() } }
    }
    /// A call.
    func interrupt() { runs.withLock { $0.last?.out.finish() } }
    /// Every microphone that was started is off again.
    var isOff: Bool { runs.withLock { r in stopped.withLock { s in r.allSatisfy { s.contains($0.id) } } } }

    func loaded(_ progress: @escaping @MainActor @Sendable (Double) -> Void) async throws -> any Recognizer {
        try loading()
        return self
    }
    func hear(_ sound: AsyncStream<Sound>, _ take: @escaping @MainActor @Sendable (_ words: String, _ done: Bool) -> Void) async throws {
        for await _ in sound {
            guard let (words, done) = lines.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else { continue }
            if words == "fail" { throw URLError(.unknown) }
            await take(words, done)
        }
        // The last words come after the sound ends.
        if !Task.isCancelled { await take("the end", true) }
    }
}

/// Real speech is checked on the Mac (scripts/ios-speech.sh): the simulator has no recognizer.
@Suite @MainActor struct DictationTests {
    let name = "dictation-\(UUID().uuidString)"
    var defaults: UserDefaults { UserDefaults(suiteName: name)! }

    func dictation(_ lines: Lines, allowed: Bool = true, knows: Bool = true) -> Dictation {
        Dictation(source: lines, defaults: defaults, find: { _ in knows ? lines : nil }, allowed: { allowed })
    }

    @Test func pausesAndTypingDontEndIt() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let lines = Lines(), d = dictation(lines)
        var text = "Hello."
        d.start(in: text, caret: nil) { new, caret in
            #expect(caret == new.utf16.count)
            text = new
        }
        #expect(d.phase == .asking && !d.language.isEmpty && d.languages.contains(d.language))
        #expect(await eventually { d.phase == .listening })
        #expect(d.level == 0.5 && UIApplication.shared.isIdleTimerDisabled)
        lines.say("Fix the")
        lines.say("Fix the bog.", done: true)
        #expect(await eventually { text == "Hello. Fix the bog." })
        text = "Hello. Fix the bug."
        d.edited(text, caret: text.utf16.count)
        #expect(d.phase == .listening)
        lines.say("Then stop.", done: true)
        #expect(await eventually { text == "Hello. Fix the bug. Then stop." })
        d.stop()
        #expect(d.phase == .finishing && !UIApplication.shared.isIdleTimerDisabled)
        #expect(await eventually { d.phase == .idle && lines.isOff })
        #expect(text == "Hello. Fix the bug. Then stop. the end" && d.level == 0 && d.problem == nil)
        // Once more, in the same field.
        d.start(in: text, caret: nil) { new, _ in text = new }
        #expect(await eventually { d.phase == .listening })
        lines.say("Again.", done: true)
        #expect(await eventually { text.hasSuffix("the end Again.") })
        d.cancel()
        #expect(await eventually { lines.isOff })
    }

    @Test func aCallEndsItWithWhatWasHeard() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let lines = Lines(), d = dictation(lines)
        var text = ""
        d.start(in: "", caret: nil) { new, _ in text = new }
        #expect(await eventually { d.phase == .listening })
        lines.say("Fix it.", done: true)
        #expect(await eventually { text == "Fix it." })
        lines.interrupt()
        #expect(await eventually { d.phase == .idle && lines.isOff })
        #expect(text == "Fix it. the end" && d.problem == nil)
    }

    @Test func aFailureTurnsTheMicrophoneOffAndSaysSo() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let lines = Lines(), d = dictation(lines)
        d.start(in: "", caret: nil) { _, _ in }
        #expect(await eventually { d.phase == .listening })
        lines.say("fail")
        #expect(await eventually { d.phase == .idle && lines.isOff })
        #expect(d.problem != nil)
    }

    /// The first run's microphone is still starting: ending it leaves the second alone.
    @Test func startingAgainAtOnceKeepsTheNewOne() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let lines = Lines(delay: .milliseconds(150)), d = dictation(lines)
        var text = ""
        d.start(in: "", caret: nil) { _, _ in }
        try await Task.sleep(for: .milliseconds(50))
        d.cancel()
        d.start(in: "", caret: nil) { new, _ in text = new }
        #expect(await eventually { d.phase == .listening })
        try await Task.sleep(for: .milliseconds(300))
        #expect(d.phase == .listening)
        lines.say("Still here.", done: true)
        #expect(await eventually { text == "Still here." })
        d.cancel()
        #expect(await eventually { lines.isOff })
        // Left while it starts.
        d.start(in: "", caret: nil) { _, _ in Issue.record("no words") }
        d.cancel()
        try await Task.sleep(for: .milliseconds(300))
        #expect(d.phase == .idle && lines.isOff && d.problem == nil)
    }

    @Test func aSelectionIsLeftAlone() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let lines = Lines(), d = dictation(lines)
        var text = ""
        d.start(in: "", caret: nil) { new, _ in text = new }
        #expect(await eventually { d.phase == .listening })
        lines.say("Fix the bog")
        #expect(await eventually { text == "Fix the bog" })
        d.edited(text, caret: 11, busy: true)
        lines.say("Fix the bog now")
        lines.say("Fix the bog now.", done: true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(text == "Fix the bog")
        // Typed over it.
        text = "Fix the bug"
        d.edited(text, caret: 11)
        #expect(text == "Fix the bug now.")
        d.cancel()
    }

    @Test func whatStopsItIsSaid() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        func problem(_ d: Dictation) async -> Dictation.Problem? {
            d.start(in: "", caret: nil) { _, _ in Issue.record("no words") }
            #expect(await eventually { d.phase == .idle })
            return d.problem
        }
        #expect(await problem(dictation(Lines(), allowed: false))?.inSettings == true)
        #expect(await problem(dictation(Lines(), knows: false))?.message.contains("can’t be dictated") == true)
        // Offline: the language isn't remembered, and another can be picked.
        let good = Lines(), bad = Lines(loading: { throw URLError(.notConnectedToInternet) })
        let d = Dictation(source: good, defaults: defaults, find: { $0 == "it-IT" ? bad : good }, allowed: { true })
        d.start(in: "", caret: nil) { _, _ in }
        #expect(await eventually { d.phase == .listening })
        let first = d.language
        d.speak("it-IT")
        #expect(await eventually { d.phase == .idle })
        #expect(d.problem?.message.contains("downloaded once") == true && d.problem?.isLanguage == true)
        #expect(defaults.string(forKey: "dictationLanguage") == nil)
        d.speak(first)
        #expect(await eventually { d.phase == .listening })
        d.cancel()
    }

    @Test func anotherLanguageGoesOnInTheSameText() async throws {
        defer { defaults.removePersistentDomain(forName: name) }
        let first = Lines(), second = Lines()
        let d = Dictation(source: first, defaults: defaults, find: { $0 == "it-IT" ? second : first }, allowed: { true })
        var text = ""
        d.start(in: "", caret: nil) { new, _ in text = new }
        #expect(await eventually { d.phase == .listening })
        first.say("One two")
        #expect(await eventually { text == "One two" })
        d.speak("it-IT")
        #expect(d.language == "it-IT" && d.languages.contains("it-IT"))
        #expect(await eventually { d.phase == .listening })
        #expect(defaults.string(forKey: "dictationLanguage") == "it-IT")
        first.say("One two three", done: true)
        second.say("tre", done: true)
        first.say("")
        #expect(await eventually { text == "One two tre" })
        // Leaving: nothing comes any more.
        d.cancel()
        second.say("quattro", done: true)
        try await Task.sleep(for: .milliseconds(100))
        #expect(d.phase == .idle && d.problem == nil && text == "One two tre")
    }

    @Test func theFieldKeepsTheCaretBehindTheWords() {
        let caret = MessageField.Caret(), field = UITextView()
        var moved: [Int] = []
        let c = MessageField.Coordinator(parent: MessageField(text: .constant("Fix the bug"), placeholder: "", caret: caret, onSubmit: {}, onCaret: { _, at, _ in moved.append(at) }))
        field.delegate = c
        c.set("Fix the bug", caret: nil, in: field)
        #expect(field.text == "Fix the bug" && caret.at == 11)
        c.set("Fix the login bug", caret: 13, in: field)
        #expect(field.text == "Fix the login bug" && field.selectedRange == NSRange(location: 13, length: 0) && caret.at == 13)
        c.set("Fix 👍🏽 login bug", caret: nil, in: field)
        c.set("Fix 👍🏿 login bug", caret: nil, in: field)
        #expect(field.text == "Fix 👍🏿 login bug")
        c.set("", caret: nil, in: field)
        #expect(field.text.isEmpty && caret.at == 0 && moved.isEmpty)
    }
}

@Suite struct PushTests {
    @Test func aSealedNoteOpensOnThisPhoneOnly() throws {
        let pairing = UUID(), session = UUID(), key = PushSeal.newKey()
        let sealed = try #require(PushNote(title: "Fix login", subtitle: "Claude Code needs permission", body: "Bash: ls", machine: "mac", session: session).sealed(key))
        func content() -> UNMutableNotificationContent {
            let c = UNMutableNotificationContent()
            (c.title, c.body, c.userInfo) = ("Corral", "Something needs a look.", ["sealed": sealed])
            return c
        }
        let open = content(), closed = content()
        PushContent.fill(open, keys: [UUID(): PushSeal.newKey(), pairing: key])
        #expect(open.title == "Fix login" && open.body == "Bash: ls" && open.threadIdentifier == session.uuidString)
        #expect(open.userInfo as? [String: String] == ["pairing": pairing.uuidString, "machine": "mac", "session": session.uuidString])
        // A server that was removed has the old key: no sound. Keys that can't be read yet say nothing about it.
        let unread = content()
        for c in [closed, unread] { c.sound = .default }
        PushContent.fill(closed, keys: [pairing: PushSeal.newKey()])
        PushContent.fill(unread, keys: [:])
        #expect(closed.title == "Corral" && closed.sound == nil && closed.interruptionLevel == .passive)
        #expect(unread.title == "Corral" && unread.sound != nil && unread.interruptionLevel == .active)
        #expect(PushContent.message(open) { _, _ in Data() } == nil)
    }

    @Test func aNoteCountsOnce() throws {
        let name = "seen-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let key = PushSeal.newKey(), now = Date()
        func sealed(_ body: String, hoursAgo: Double = 0) throws -> String { try #require(PushNote(title: "Ada", body: body, date: now - hoursAgo * 3600).sealed(key)) }
        /// As each note finds it: the extension may have been started anew.
        func shown(_ sealed: String, after seconds: Double = 0) -> UNMutableNotificationContent {
            let c = UNMutableNotificationContent()
            (c.title, c.sound, c.userInfo) = ("Corral", .default, ["sealed": sealed])
            PushContent.fill(c, keys: [UUID(): key], seen: SeenNotes(defaults), now: now + seconds)
            return c
        }
        let a = try sealed("a"), b = try sealed("a")
        #expect(shown(a).title == "Ada" && shown(b).sound != nil, "the same words twice are two notes")
        // The sender tried again: it takes the place of the first.
        let again = shown(a, after: 60)
        #expect(again.title == "Ada" && again.sound == nil && again.interruptionLevel == .passive)
        #expect(shown(a, after: 600).title == "Corral" && shown(a, after: 24 * 3600).title == "Corral")
        // The iPhone was off.
        let late = try sealed("late", hoursAgo: 24), tooLate = try sealed("too late", hoursAgo: 26)
        #expect(shown(late).body == "late" && shown(late, after: 600).title == "Corral")
        #expect(shown(tooLate).title == "Corral")
        func count() -> Int { defaults.dictionary(forKey: "seenNotes")?.count ?? 0 }
        #expect(count() == 3)
        _ = shown(try #require(PushNote(title: "Ada", body: "next day", date: now + 26 * 3600).sealed(key)), after: 26 * 3600)
        #expect(count() == 1, "those no longer taken are forgotten")
        defaults.set(Dictionary(uniqueKeysWithValues: (0..<SeenNotes.most).map { ("\($0)", [now.timeIntervalSince1970, now.timeIntervalSince1970 + 3600 + Double($0)]) }), forKey: "seenNotes")
        #expect(shown(try sealed("one more")).title == "Ada" && count() == SeenNotes.most && defaults.dictionary(forKey: "seenNotes")?["0"] == nil)
    }

    @Test func aBotsNoteShowsItsPicture() throws {
        let pairing = UUID(), bot = UUID(), key = PushSeal.newKey()
        let png = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 8, height: 8)) }
        defer { PushFaces.forget(PushFaces.key(pairing, bot)) }
        let sealed = try #require(PushNote(title: "Ada", subtitle: "Needs permission", body: "rm x", room: bot, bot: bot).sealed(key))
        let note = UNMutableNotificationContent()
        note.userInfo = ["sealed": sealed]
        PushContent.fill(note, keys: [pairing: key])
        #expect(PushContent.message(note) == nil)
        PushFaces.set(Data([1]), name: "art:crab", pairing, bot)
        PushFaces.set(png, name: "art:whale", pairing, bot)
        #expect(PushFaces.names()[PushFaces.key(pairing, bot)] == "art:whale" && PushFaces.png(pairing, bot) == png)
        let shown = try #require(PushContent.message(note))
        #expect(shown.title == "Ada · Needs permission" && shown.body == "rm x" && shown.threadIdentifier == bot.uuidString)
        #expect(shown.userInfo["room"] as? String == bot.uuidString)
        PushFaces.keep(pairings: [pairing])
        #expect(PushFaces.png(pairing, bot) == png)
        PushFaces.keep(pairings: [])
        #expect(PushFaces.png(pairing, bot) == nil)
    }

    /// The demo's key is always the same.
    @Test(.enabled(if: Demo.env["CORRAL_DEMO_KEY"] == nil)) func faceIDIsOffAndANewKeyTakesOver() async throws {
        defer { try? PhoneIdentity.forget() }
        // A key from before the setting asks until another takes over.
        try PhoneIdentity.makeOld()
        #expect(PhoneIdentity.keyAsks && PhoneIdentity.asks && !PhoneIdentity.isUnlocked)
        try await PhoneIdentity.setAsks(false)
        _ = try PhoneIdentity.publicPoint(next: true)
        #expect(PhoneIdentity.asks)
        try PhoneIdentity.adopt()
        #expect(!PhoneIdentity.keyAsks && !PhoneIdentity.asks && PhoneIdentity.isUnlocked)
        try PhoneIdentity.forget()
        #expect(!PhoneIdentity.asks && PhoneIdentity.isUnlocked)
        let old = try PhoneIdentity.publicPoint(), next = try PhoneIdentity.publicPoint(next: true), still = try PhoneIdentity.publicPoint()
        #expect(old != next && still == old)
        try PhoneIdentity.adopt()
        #expect(try PhoneIdentity.publicPoint() == next)
        #expect(try PhoneIdentity.publicPoint(next: true) != next)
        try await PhoneIdentity.setAsks(true)
        #expect(PhoneIdentity.asks && !PhoneIdentity.isUnlocked)
        _ = try await PhoneIdentity.unlock(reason: "")
        #expect(PhoneIdentity.isUnlocked)
        PhoneIdentity.lock()
        #expect(!PhoneIdentity.isUnlocked)
        try await PhoneIdentity.setAsks(false)
        #expect(PhoneIdentity.isUnlocked)
    }

    @Test func pushIsOffAtFirstAndKeysGoWithTheirMac() throws {
        let name = "push-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let push = Push(defaults: defaults), a = UUID(), b = UUID()
        #expect(!push.wanted && push.state == .off)
        push.registered(Data([1, 2]))
        #expect(push.state == .off, "an address that comes after it was turned off")
        push.wanted = true
        push.registered(Data([1, 255]))
        #expect(push.state == .on(token: "01ff"))
        let key = try #require(PushKeys.key(for: a))
        #expect(PushKeys.key(for: a) == key && PushKeys.key(for: b) != key)
        push.keep(pairings: [a])
        #expect(PushKeys.all()[a] == key && PushKeys.all()[b] == nil)
        PushKeys.forget(a)
        #expect(PushKeys.all()[a] == nil)
    }
}

/// Share › Corral in other apps.
@Suite struct ShareTests {
    /// Machines that answer as told; notes what they were asked.
    final class Fake {
        var away: Set<String> = []
        var asked: [String] = []
        var ids: Set<String> = []
        var texts: [String] = []
        var refuses: Set<String> = []
        /// Connect only after this.
        var slow: [String: Duration] = [:]
        /// Takes the post, but its answer gets lost.
        var loses = 0
        var rooms: [String] = []
        var closed = 0
        var opened = 0

        func open(_ m: Machine) async throws -> ShareSender.Link {
            if away.contains(m.info.id) {
                try await Task.sleep(for: .milliseconds(50))
                throw SSHLink.LinkError.unreachable("")
            }
            // As a connection that comes up while it is being cancelled.
            if let wait = slow[m.info.id] { await Task.detached { try? await Task.sleep(for: wait) }.value }
            opened += 1
            return .init(request: { [self] type, fields, _ in
                if type == AttachedFile.feature {
                    let have = (fields["offset"] as? Int64 ?? 0) + Int64((fields["data"] as? String).flatMap { Data(base64Encoded: $0) }?.count ?? 0)
                    return Message(fields: have == fields["size"] as? Int64 ? ["mention": "@/in/\(fields["name"]!)"] : ["have": NSNumber(value: have)])
                }
                let r = fields["request"] as! [String: Any], cmd = r["cmd"] as! String
                asked.append("\(m.info.id) \(cmd)")
                if cmd == "bots" { return Message(fields: ["rooms": rooms.map { ["id": $0] }]) }
                if refuses.contains(m.info.id) { throw WireClient.ServerError(message: "Corral isn’t running.") }
                if ids.insert(r["id"] as! String).inserted { texts.append(r["text"] as! String) }
                if loses > 0 {
                    loses -= 1
                    throw WireClient.Closed()
                }
                return Message(fields: [:])
            }, close: { self.closed += 1 })
        }
    }

    let pairing = UUID(), room = UUID()
    let box = Outbox(root: FileManager.default.temporaryDirectory.appending(path: "share-test-\(UUID().uuidString)"))
    var chat: ShareBoard.Chat { .init(pairing: pairing, room: room, name: "Scout", channel: false) }
    var board: ShareBoard { ShareBoard(machines: [machine(PairingInfo.Machine.thisMac, pairing), machine("hub", pairing)], chats: [chat]) }
    func sender(_ f: Fake) -> ShareSender { ShareSender(unlock: {}, open: f.open) }

    @Test func goesToTheMacOrWhileItIsAwayToTheServer() async throws {
        let f = Fake(), mac = PairingInfo.Machine.thisMac
        f.rooms = [room.uuidString]
        var s = sender(f)
        await s.send("Look https://a.b", [], from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.asked == ["\(mac) bot-post"] && f.texts == ["Look https://a.b"])
        // Sent is sent.
        await s.send("Look https://a.b", [], from: box, to: chat, on: board)
        #expect(f.asked.count == 1)
        f.away = [mac]
        s = sender(f)
        await s.send("two", [], from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.asked.suffix(2) == ["hub bots", "hub bot-post"])
        // There, but Corral isn't running.
        (f.away, f.refuses) = ([], [mac])
        s = sender(f)
        await s.send("three", [], from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.texts == ["Look https://a.b", "two", "three"])
        // A bot the server doesn't have.
        f.rooms = []
        s = sender(f)
        await s.send("four", [], from: box, to: chat, on: board)
        #expect(s.phase == .failed("Corral isn’t running.") && f.texts.count == 3)
        for _ in 0..<50 where f.closed < f.opened { try await Task.sleep(for: .milliseconds(20)) }
        #expect(f.closed == f.opened)
    }

    @Test func aSlowMacIsntWaitedFor() async throws {
        let f = Fake(), mac = PairingInfo.Machine.thisMac
        f.rooms = [room.uuidString]
        f.slow = [mac: .milliseconds(400)]
        let s = ShareSender(patience: .milliseconds(60), unlock: {}, open: f.open)
        await s.send("one", [], from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.asked == ["hub bots", "hub bot-post"] && f.opened == 1)
        for _ in 0..<60 where f.closed < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(f.opened == 2 && f.closed == 2 && f.texts == ["one"])
        // No server has it: the Mac after all.
        f.rooms = []
        let t = ShareSender(patience: .milliseconds(60), unlock: {}, open: f.open)
        await t.send("two", [], from: box, to: chat, on: board)
        #expect(t.phase == .sent && f.asked.last == "\(mac) bot-post" && f.texts == ["one", "two"])
        // The Mac was forgotten here, its server not.
        f.rooms = [room.uuidString]
        let alone = ShareBoard(machines: [machine("hub", pairing)], chats: [chat]), u = sender(f)
        await u.send("three", [], from: box, to: chat, on: alone)
        #expect(u.phase == .sent && f.texts.last == "three")
    }

    @Test func cancelledIsntSent() async {
        let f = Fake(), s = sender(f)
        f.slow = [PairingInfo.Machine.thisMac: .milliseconds(100)]
        let work = Task { await s.send("one", [], from: box, to: chat, on: ShareBoard(machines: [machine(PairingInfo.Machine.thisMac, pairing)], chats: [chat])) }
        try? await Task.sleep(for: .milliseconds(30))
        work.cancel()
        await work.value
        #expect(f.texts.isEmpty && s.phase != .sent)
    }

    @Test func aRetryIsntSaidTwice() async {
        let f = Fake(), s = sender(f)
        f.loses = 1
        await s.send("one", [], from: box, to: chat, on: board)
        guard case .failed = s.phase else { return #expect(Bool(false), "\(s.phase)") }
        #expect(!f.asked.contains { $0.hasPrefix("hub") }, "the Mac may have it")
        await s.send("one", [], from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.texts == ["one"] && f.ids.count == 1)
    }

    @Test func filesGoToTheMacOrTheServer() async throws {
        defer { try? FileManager.default.removeItem(at: box.root) }
        let f = Fake(), mac = PairingInfo.Machine.thisMac, file = FileManager.default.temporaryDirectory.appending(path: "Plan \(UUID().uuidString).txt")
        try Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        try FileManager.default.createDirectory(at: box.root, withIntermediateDirectories: true)
        let items = SharedItems(box: box)
        await items.load([NSItemProvider(contentsOf: file)!, NSItemProvider(object: URL(string: "https://a.b/c")! as NSURL), NSItemProvider(object: "Read this" as NSString)])
        #expect(items.files.map(\.size) == [5] && items.links == ["https://a.b/c"] && items.texts == ["Read this"] && items.problem == nil && !items.isLoading)
        f.rooms = [room.uuidString]
        f.away = [mac]
        var s = sender(f)
        await s.send("x", items.files, from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.asked == ["hub bots", "hub bot-post"] && f.texts.count == 1 && f.texts[0].contains("@/in/"))
        (f.away, f.texts, f.asked) = ([], [], [])
        s = sender(f)
        await s.send("x", items.files, from: box, to: chat, on: board)
        #expect(s.phase == .sent && f.texts.count == 1 && f.texts[0].contains("@/in/") && f.texts[0].hasSuffix("x"))
        items.remove(items.files[0])
        let left = try FileManager.default.contentsOfDirectory(atPath: box.root.path)
        #expect(items.files.isEmpty && left.isEmpty)
    }

    @Test func whatOtherAppsHandOver() throws {
        #expect(SharedItems.kind([.heic, .jpeg]) == .file(.jpeg) && SharedItems.kind([.heic]) == .file(.heic))
        #expect(SharedItems.kind([.url]) == .link && SharedItems.kind([.url, .plainText]) == .link && SharedItems.kind([.utf8PlainText]) == .text)
        #expect(SharedItems.kind([.pdf, .fileURL]) == .file(.pdf) && SharedItems.kind([.plainText, .fileURL]) == .file(.plainText))
        #expect(SharedItems.kind([.fileURL]) == .file(.fileURL) && SharedItems.kind([.quickTimeMovie]) == .file(.quickTimeMovie) && SharedItems.kind([]) == nil)
        // HEIC becomes JPEG.
        try FileManager.default.createDirectory(at: box.root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: box.root) }
        let photo = FileManager.default.temporaryDirectory.appending(path: "IMG_\(UUID().uuidString).HEIC")
        defer { try? FileManager.default.removeItem(at: photo) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { $0.fill(CGRect(x: 0, y: 0, width: 40, height: 20)) }
        try #require(image.heicData()).write(to: photo)
        let made = try SharedItems.take(photo, .heic, box)
        #expect(made.name.hasSuffix(".jpg") && UIImage(contentsOfFile: box.url(made).path) != nil)
        #expect(try Data(contentsOf: box.url(made)).prefix(2) == Data([0xFF, 0xD8]))
        #expect(throws: Outbox.Problem.self) { try SharedItems.take(box.root, .folder, box) }
        // The sheet is gone.
        let gone = Outbox(root: box.root.appending(path: "gone"))
        #expect(throws: CancellationError.self) { try SharedItems.take(photo, .heic, gone) }
        #expect(!FileManager.default.fileExists(atPath: gone.root.path))
    }

    @Test func theBoardListsTheChats() throws {
        let kept = try ShareBoard.read()
        defer { (kept ?? ShareBoard()).write() }
        board.write()
        #expect(try ShareBoard.read() == board)
        var more = board
        more.chats.append(.init(pairing: pairing, room: UUID(), name: "team", channel: true))
        more.write()
        #expect(try ShareBoard.read() == more)
        ShareBoard().write()
        #expect(try ShareBoard.read() == nil)

        // A server answers first: the Mac's other chats stay until it says otherwise.
        let machines = board.machines
        func next(_ known: [ShareBoard.Chat], answered: Bool, watching: Bool = false) -> ShareBoard {
            ShareBoard.next(after: more, machines: machines, known: [pairing: known], answered: answered ? [pairing] : [], watching: watching ? [pairing] : [])
        }
        #expect(next([chat], answered: false) == more && next([], answered: false) == more)
        #expect(next([chat], answered: true) == board && next([], answered: true) == ShareBoard())
        #expect(next([chat], answered: false, watching: true) == ShareBoard())
        #expect(ShareBoard.next(after: more, machines: [], known: [:], answered: [], watching: []) == ShareBoard())
    }
}

/// Someone else's iPhone: chats only, also on a server that didn't answer yet.
@Test func aServersSilenceDoesntWidenSharedChats() {
    let shared = UUID(), mac = machine(PairingInfo.Machine.thisMac, shared), key = "onlyChats." + mac.id
    UserDefaults.standard.set(true, forKey: key)
    defer { UserDefaults.standard.removeObject(forKey: key) }
    let theirs = [Remote(machine: mac), Remote(machine: machine("hub", shared))]
    #expect(AppModel.onlyChats(theirs) && !AppModel.onlyChats([]))
    #expect(!AppModel.onlyChats(theirs + [Remote(machine: machine(PairingInfo.Machine.thisMac, UUID()))]))
}
