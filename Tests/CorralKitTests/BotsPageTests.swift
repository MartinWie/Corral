import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

@MainActor
@Suite(.serialized) struct BotsPageTests {
    /// Two bots, a channel with a thread, one bot at work.
    static func populate(_ f: Fixture) throws -> BotChannel {
        let bots = f.manager.bots
        Self.useShippedPictures()
        var a = Bot(name: "Scout"), b = Bot(name: "Max", access: .ask)
        a.picture = "art:octopus"
        b.picture = "art:shark-pixel"
        try bots.save(a, soul: "You look into bugs.")
        try bots.save(b, soul: "You fix them.")
        let c = BotChannel(name: "releases", members: [a.id, b.id], lead: a.id)
        bots.save(c)
        let ask = BotMessage(text: "Why did last night's build fail?")
        let reply = BotMessage(bot: a.id, name: "Scout", text: """
            ## Found it
            The **signing step** timed out. Two things:
            - `codesign` waited for the network, see [the log](https://example.com/log)
            - the retry was off

            ```
            error: timestamp service unavailable
            ```
            @Max can you turn the retry on?
            """)
        for m in [ask, reply, BotMessage(bot: b.id, name: "Max", text: "On it."),
                  BotMessage(text: "Is that safe?", thread: reply.id),
                  BotMessage(bot: a.id, name: "Scout", text: "Yes, it retries **twice** at most.", thread: reply.id)] {
            bots.store.append(m, to: c.id)
        }
        bots.post("@Max how far are you?", in: BotPlace(room: c.id))
        let id = bots.seats(BotPlace(room: c.id))[0].session!
        f.manager.launchReady(id)
        for event in ["UserPromptSubmit", "PermissionRequest"] {
            var e = HookEvent(agent: .claude, event: event, message: "Bash: git push origin retry", tool: "Bash")
            e.sessionId = f.manager.workspace.sessions[id]?.agentSessionId
            e.toolInput = #"{"command":"git push origin retry","description":"Push the fix"}"#
            f.manager.handleHook(HookWire.Message(surface: id, event: e))
        }
        return c
    }

    /// The test runner's bundle has none: the repo's.
    static func useShippedPictures() {
        BotPictures.folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Resources/app/avatars").standardizedFileURL
    }

    @Test func everyShippedPictureIsThere() {
        Self.useShippedPictures()
        #expect(BotPictures.shipped.count == 60 && Set(BotPictures.shipped).count == 60)
        for p in BotPictures.shipped {
            let file = BotPictures.folder!.appendingPathComponent("\(p.dropFirst(4)).png")
            #expect(NSImage(contentsOf: file) != nil, "\(p)")
        }
        #expect(BotPictures.name("art:crab-pixel") == "Crab, pixel art" && BotPictures.name("art:happy-crab") == "Crab, happy" && BotPictures.name("art:crab") == "Crab")
    }

    /// A mood at a time, opened at the picture's own; the app icon has the coral besides.
    @Test(.ownsGlobals) func picturesByMoodAndTheAppIcon() throws {
        let f = Fixture.withHooks(), alert = Presenter.alert, folder = DockIcon.folder
        defer { f.cleanup(); Presenter.alert = alert; DockIcon.folder = folder }
        Self.useShippedPictures()
        DockIcon.folder = BotPictures.folder!.deletingLastPathComponent().appendingPathComponent("icons")
        let form = BotPicturePicker(f.manager.bots.store, picture: "art:walrus-pixel"), size = form.fittingSize
        #expect(form.mood.titleOfSelectedItem == "Pixel art" && form.tiles.last?.selected == true && form.tiles.count == 12)
        form.mood.selectItem(at: 1)
        _ = form.mood.target?.perform(form.mood.action, with: form.mood)
        #expect(form.tiles.first?.picture == "art:calm-octopus" && form.picture == "art:walrus-pixel" && form.fittingSize == size && form.ownTile.superview != nil)
        if let out = SnapshotTests.dir {
            form.frame.size = size
            SnapshotTests.render(form, to: URL(fileURLWithPath: out).appendingPathComponent("picture-picker.png"))
        }

        let settings = SettingsWindowController(manager: f.manager)
        var pick: String? = DockIcon.cute
        Presenter.alert = { a, _, done in
            let picker = a.accessoryView as? BotPicturePicker
            #expect(picker?.ownTile.superview == nil && picker?.mood.itemTitles.first == "Corral")
            picker?.choose(pick)
            if let out = SnapshotTests.dir, let picker { SnapshotTests.render(picker, to: URL(fileURLWithPath: out).appendingPathComponent("icon-picker.png")) }
            done(.alertFirstButtonReturn)
        }
        settings.chooseAppIcon(nil)
        #expect(f.manager.workspace.settings.appIcon == DockIcon.cute && f.effects.icons.count == 1 && f.effects.icons[0] != nil)
        let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(f.manager.workspace.settings))
        #expect(saved.appIcon == DockIcon.cute)
        settings.chooseAppIcon(nil)
        #expect(f.effects.icons.count == 1)
        pick = nil
        settings.chooseAppIcon(nil)
        #expect(f.manager.workspace.settings.appIcon == nil && f.effects.icons.count == 2 && f.effects.icons[1] == nil)
        // One whose picture is gone: the bundle's.
        #expect(DockIcon.image("art:gone") == nil && DockIcon.image("file:x") == nil && DockIcon.image("art:happy-crab")?.size.width == 512)
    }

    @Test(.ownsGlobals) func aPickedPictureIsKeptSquareAndRetired() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        Self.useShippedPictures()
        let bots = f.manager.bots, form = BotEditor(bots, bot: nil)
        // A new bot has a creature; the next one another.
        #expect(form.picture.picture == "art:happy-octopus")
        form.name.stringValue = "Ada"
        #expect(form.save() == nil)
        #expect(BotEditor(bots, bot: nil).picture.picture == "art:happy-shark")

        let wide = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 900, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let file = f.dir.appendingPathComponent("wide.png")
        try wide.representation(using: .png, properties: [:])!.write(to: file)
        let old = Presenter.openPanel
        defer { Presenter.openPanel = old }
        Presenter.openPanel = { _, _, done in done(file) }
        let edit = BotEditor(bots, bot: bots.bots[0])
        edit.picture.pick()
        #expect(edit.save() == nil)
        let picture = try #require(bots.bots[0].picture), kept = try #require(bots.store.pictureFile(picture))
        let image = try #require(NSBitmapImageRep(data: Data(contentsOf: kept)))
        #expect(image.pixelsWide == 256 && image.pixelsHigh == 256)

        // Another one chosen: the image leaves, not for good. A bot always has a picture.
        let again = BotEditor(bots, bot: bots.bots[0])
        #expect(again.picture.plainTile.superview == nil)
        again.picture.choose("art:crab")
        #expect(again.save() == nil)
        #expect(bots.bots[0].picture == "art:crab")
        let bare = Bot(name: "Bare")
        // The phone can load that one too, and no other.
        try bots.save(bare, soul: "x")
        func loads(_ picture: String) -> Bool {
            f.manager.phoneBots(["cmd": "bot-picture", "picture": picture], from: nil)?["png"] != nil
        }
        #expect(bots.bots[1].picture == nil && loads(BotPictures.picture(bare)))
        #expect(!loads(BotPictures.shipped.first { s in !bots.bots.contains { BotPictures.picture($0) == s } }!))
        #expect(BotPictures.shipped.contains(BotPictures.picture(bare)) && BotPictures.picture(bare) == BotPictures.picture(bare))
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        #expect(FileManager.default.fileExists(atPath: bots.store.root.appendingPathComponent("removed/\(kept.lastPathComponent)").path))
        #expect(bots.store.pictureFile("file:../x") == nil && BotPictures.square(f.dir.appendingPathComponent("none.png")) == nil)
    }

    /// Someone a chat is shared with: that chat from then on, and nothing else of the Mac.
    @Test func sharedChatsShowOnlyThemselves() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!, bots = m.bots
        try bots.save(Bot(name: "Scout"), soul: "x")
        try bots.save(Bot(name: "Secret"), soul: "x")
        // Drawn by their ids, two can be the same.
        bots.store.change { ($0.bots[0].picture, $0.bots[1].picture) = ("art:octopus", "art:crab") }
        let (scout, secret) = (bots.bots[0], bots.bots[1]), place = BotPlace(room: scout.id)
        #expect(bots.tell("Before", from: scout.id, in: place))
        try await Task.sleep(nanoseconds: 20_000_000)
        let kim = m.addPhone(key: PhoneTests.key(3), name: "Kim's", access: .chats, shared: [.init(room: scout.id)], person: "Kim")
        func ask(_ cmd: String, _ fields: [String: Any] = [:], phone: UUID? = nil, chats: Bool = true) -> [String: Any] {
            var out: [String: Any] = [:]
            m.phoneRequest(fields.merging(["cmd": cmd]) { $1 }, from: nil, phone: phone ?? kim.id, restricted: true, chats: chats) { out = $0 }
            return out
        }
        #expect(bots.tell("After", from: scout.id, in: place))
        let home = ask("bots"), rooms = home["rooms"] as? [[String: Any]] ?? []
        #expect(rooms.map { $0["name"] as? String } == ["Scout"] && rooms[0]["about"] == nil && rooms[0]["kindName"] == nil && rooms[0]["unread"] as? Int == 1)
        #expect((home["sessions"] as? [String])?.isEmpty == true)
        let chat = ask("bot-chat", ["room": scout.id.uuidString, "seen": true])
        #expect((chat["messages"] as? [[String: Any]])?.map { $0["text"] as? String } == ["After"] && (chat["sessions"] as? [[String: Any]])?.isEmpty == true)
        // Read by them; the user still has theirs to read.
        #expect((ask("bots")["rooms"] as? [[String: Any]])?.first?["unread"] as? Int == 0 && bots.unread(scout.id) == 2)
        #expect(ask("bot-post", ["room": scout.id.uuidString, "text": "Hi"])["ok"] as? Bool == true)
        #expect(bots.store.messages(place).last { $0.notice != true }?.author == BotAuthor(id: kim.id, name: "Kim"))
        #expect(ask("bot-picture", ["picture": BotPictures.picture(scout)])["ok"] as? Bool == true)
        for (cmd, fields) in [("bot-chat", ["room": secret.id.uuidString]), ("bot-post", ["room": secret.id.uuidString, "text": "x"]), ("bot-stop", ["room": secret.id.uuidString]),
                              ("bot-picture", ["picture": BotPictures.picture(secret)]), ("search", ["query": "a"]), ("places", [:]), ("new", ["agent": "shell"]), ("open", [:]), ("close", [:])] {
            #expect(ask(cmd, fields)["ok"] as? Bool == false, "\(cmd)")
        }
        // An unknown phone, or one that isn't held to chats by the Mac's list, gets nothing over such a connection.
        #expect(ask("bots", phone: UUID())["ok"] as? Bool == false)
        let mine = m.addPhone(key: PhoneTests.key(4), name: "Mine", access: .full)
        #expect(ask("bots", phone: mine.id)["ok"] as? Bool == false)
        // The list holds it to chats however its connection was let in.
        #expect(ask("search", ["query": "a"], chats: false)["ok"] as? Bool == false)
        // Servers hear nothing of it but to drop its line.
        let wire = SessionManager.phonesMessage([kim, mine], reach: .tailnet, remove: [])
        #expect((wire["set"] as? [[String: Any]])?.count == 1 && wire["remove"] as? [String] == [kim.id.uuidString])
        // Unless a bot of theirs runs there: a line for chats only.
        let there = SessionManager.phonesMessage([kim, mine], reach: .tailnet, remove: [], guests: [kim.id])
        #expect((there["set"] as? [[String: Any]])?.map { $0["access"] as? String } == ["chats", "full"] && (there["remove"] as? [String])?.isEmpty == true)
        // A thread from before is theirs neither to read nor to hear of; notices may name folders.
        bots.store.append(BotMessage(bot: scout.id, name: "Scout", text: "No folder /Users/x/secret there.", notice: true), to: scout.id)
        let lines = (ask("bot-chat", ["room": scout.id.uuidString])["messages"] as? [[String: Any]])?.compactMap { $0["text"] as? String } ?? []
        #expect(lines.last == "Something here needs the owner." && !lines.contains { $0.contains("/Users") })
        // Over, or paired again: what is still open counts for nothing.
        var over = kim
        (over.expiryDays, over.renewed) = (1, Date(timeIntervalSinceNow: -2 * 86_400))
        m.updatePhone(over)
        #expect(ask("bots")["ok"] as? Bool == false)
        m.updatePhone(kim)
        #expect(ask("bots")["ok"] as? Bool == true)
        let again = m.addPhone(key: PhoneTests.key(4), name: "Mine", access: .chats, shared: [.init(room: scout.id)])
        #expect(ask("bots", phone: mine.id, chats: false)["ok"] as? Bool == false && ask("bots", phone: again.id)["ok"] as? Bool == true)
        // No longer shared.
        var none = kim
        none.shared = []
        m.updatePhone(none)
        #expect((ask("bots")["rooms"] as? [[String: Any]])?.isEmpty == true && ask("bot-chat", ["room": scout.id.uuidString])["ok"] as? Bool == false)
    }

    /// The name comes from the Mac's list, by the iPhone the server saw: nothing in the request changes it.
    @Test func botsLearnWhoWrites() throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!, bots = m.bots, bot = Bot(name: "Scout")
        try bots.save(bot, soul: "x")
        let mine = m.addPhone(key: PhoneTests.key(1), name: "Mine", access: .full)
        func post(_ text: String, _ phone: UUID?) -> BotAuthor? {
            _ = m.phoneBots(["cmd": "bot-post", "room": bot.id.uuidString, "text": text, "author": "Alex", "from": "Alex", "by": mine.id.uuidString], from: nil, phone: phone)
            return bots.store.messages(BotPlace(room: bot.id)).last { $0.notice != true }?.author
        }
        func seen(_ phone: UUID?) -> [String?] {
            let messages = m.phoneBots(["cmd": "bot-chat", "room": bot.id.uuidString], from: nil, phone: phone)?["messages"] as? [[String: Any]] ?? []
            let people = messages.filter { $0["notice"] == nil && $0["bot"] == nil }
            return people.map { $0["author"] as? String }
        }
        // Nobody else has one: it can only be the user.
        #expect(post("a", mine.id) == nil && post("b", nil) == nil)
        let kims = m.addPhone(key: PhoneTests.key(2), name: "Alex", access: .full, person: "Kim")
        #expect(post("c", kims.id) == BotAuthor(id: kims.id, name: "Kim") && post("d", mine.id) == nil)
        #expect(post("e", UUID())?.id == nil && post("f", nil)?.name.contains("unknown") == true)
        bots.setMyName(" Alex\n")
        #expect(bots.store.state.myName == "Alex")
        #expect(seen(mine.id) == [nil, nil, "Kim", nil, "Someone on an unknown iPhone", "Someone on an unknown iPhone"])
        #expect(seen(kims.id).prefix(4) == ["Alex", "Alex", nil, "Alex"])
        let row = BotMessageRow(try #require(bots.store.messages(BotPlace(room: bot.id)).first { $0.author?.name == "Kim" }), bot: nil, picture: nil, replies: 0, threads: false)
        #expect(row.name.stringValue == "Kim")
    }

    /// A bot's file is in the chat at once, then here; the phone gets it through the chat it is in, and only that.
    @Test func botsSendFiles() async throws {
        let f = Fixture()
        defer { f.cleanup() }
        let m = f.manager!, bots = m.bots
        try bots.save(Bot(name: "Scout", access: .ask), soul: "x")
        try bots.save(Bot(name: "Other"), soul: "x")
        let scout = bots.bots[0], place = BotPlace(room: scout.id), own = bots.store.home(scout)
        let picture = NSImage(size: NSSize(width: 60, height: 40), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        let png = try #require(picture.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:]))
        try png.write(to: own.appendingPathComponent("a chart.png"))
        let outside = f.dir.appendingPathComponent("secret.txt")
        try Data("s".utf8).write(to: outside)
        #expect(bots.tell("Look:\n![](a chart.png)\nMEDIA:\(outside.path)", from: scout.id, in: place))
        let said = try #require(bots.messages(place).last), files = AttachedFile.split(said.text)
        #expect(files.text == "Look:" && files.files.map(\.name) == ["a-chart.png", "secret.txt"] && bots.inbox.isWaiting)
        let view = BotChatView(bots)
        view.show(place)
        #expect(view.rows.last?.fileStates == [.coming, .coming])
        await waitUntil(timeout: 10) { !bots.inbox.isWaiting }
        #expect(bots.attachments.find(files.files[0]) != nil && bots.attachments.find(files.files[1]) == nil)
        #expect(bots.messages(place).last?.text.contains("asks first") == true && bots.messages(place).last?.notice == true)
        view.refresh()
        let row = try #require(view.rows.first { !$0.tiles.isEmpty })
        #expect(row.fileStates == [.here(files.files[0].path), .gone])
        await confirmation { shown in
            let show = BotFileLook.show
            defer { BotFileLook.show = show }
            BotFileLook.show = { shown() }
            #expect(row.tiles[0].open() && !row.tiles[1].open())
        }
        #expect(view.look.paths == [files.files[0].path])

        func ask(_ fields: [String: Any], restricted: Bool = false, from host: UUID? = nil) async -> [String: Any] {
            await withCheckedContinuation { c in
                m.phoneRequest(["cmd": "bot-file", "room": scout.id.uuidString, "file": files.files[0].id].merging(fields) { $1 }, from: host, restricted: restricted) { r in
                    nonisolated(unsafe) let r = r
                    c.resume(returning: r)
                }
            }
        }
        let part = await ask(["offset": 0])
        #expect(part["data"] as? String == png.base64EncodedString() && part["size"] as? Int64 == Int64(png.count))
        #expect(await ask(["pixels": 40])["png"] as? String != nil)
        for no in [["room": bots.bots[1].id.uuidString, "offset": 0], ["file": files.files[1].id, "offset": 0], ["file": "../../../etc", "offset": 0], ["offset": -1]] as [[String: Any]] {
            #expect(await ask(no)["ok"] as? Bool == false, "\(no)")
        }
        #expect(await ask(["offset": 0], restricted: true)["ok"] as? Bool == false)
        #expect(await ask(["offset": 0], from: UUID())["ok"] as? Bool == false)
        let chat = m.phoneBots(["cmd": "bot-chat", "room": scout.id.uuidString], from: nil)?["messages"] as? [[String: Any]]
        let listed = try #require(chat?.first?["files"] as? [[String: Any]])
        #expect(listed.map { $0["size"] != nil } == [true, false] && listed[1]["coming"] == nil)
        // With the bot, what was still to come goes.
        #expect(bots.tell("MEDIA:/nowhere/x.png", from: scout.id, in: place))
        bots.delete(bot: scout.id)
        #expect(!bots.inbox.isWaiting)
    }

    private static func page(_ i: Int, _ f: Fixture, kind: Int = 3) -> BotEditor {
        let form = BotEditor(f.manager.bots, bot: f.manager.bots.bots[0])
        if i == 3 {
            form.triggers.addOne()
            form.triggers.name.stringValue = "Open pull requests"
            form.triggers.botName = form.bot.name
            form.triggers.kind.selectItem(at: kind)
            form.triggers.kindChanged()
            form.triggers.prompt.string = "Review the new ones and tell me what needs me."
        }
        form.show(page: i)
        return form
    }

    /// The main window, never on screen.
    static func window(_ f: Fixture) -> MainWindowController {
        let w = MainWindowController(manager: f.manager)
        w.window?.setContentSize(NSSize(width: 1180, height: 720))
        w.window?.layoutIfNeeded()
        return w
    }

    static func snapshot(_ w: MainWindowController, _ name: String) {
        guard let dir = SnapshotTests.dir, let view = w.window?.contentView else { return }
        w.window?.layoutIfNeeded()
        w.container.bots.chat.scrollToEnd()
        SnapshotTests.render(view, to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
    }

    @Test func showsMessagesAndThreads() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f)
        let w = Self.window(f), page = w.container.bots
        w.showBots(BotPlace(room: c.id), focus: true)
        #expect(w.container.coveringPage == .bots && f.selected == nil && w.window?.title == "#releases")
        #expect(page.header.title.stringValue == "# releases" && page.header.subtitle.stringValue == "Scout (lead), Max")
        #expect(page.chat.rows.count == 4 && page.thread.isHidden)
        #expect(page.chat.rows[1].threadButton?.title == "2 replies")
        // The header stays clear of the messages.
        w.window?.layoutIfNeeded()
        #expect(page.header.frame.height == BotHeader.height && page.frame.maxY <= page.header.frame.minY + 0.5)
        // Allow answers the prompt in its terminal.
        let buttons = (page.chat.activity.arrangedSubviews.last as? NSStackView)?.arrangedSubviews.compactMap { $0 as? BotActionButton } ?? []
        #expect(buttons.map(\.title) == ["Allow", "Deny", "Open Terminal", "Stop"])
        Self.snapshot(w, "bots-channel")
        page.chat.rows[1].onThread?()
        #expect(!page.thread.isHidden && page.thread.rows.count == 3)
        #expect(f.manager.bots.shown == .chat(page.thread.place!))
        Self.snapshot(w, "bots-thread")
        if let dir = SnapshotTests.dir {
            for (name, form) in [("bot-form", BotEditor(f.manager.bots, bot: f.manager.bots.bots[0])),
                                 ("bot-form-soul", Self.page(1, f)), ("bot-form-memory", Self.page(2, f)), ("bot-form-trigger", Self.page(3, f)), ("bot-form-call", Self.page(3, f, kind: 4)), ("bot-form-time", Self.page(3, f, kind: 1)),
                                 ("channel-form", BotChannelEditor(f.manager.bots, channel: c))] as [(String, BotForm)] {
                form.appearance = NSAppearance(named: .aqua)
                form.wantsLayer = true
                SnapshotTests.render(form, to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
            }
        }
        buttons[0].press()
        let id = try #require(f.manager.bots.seats(BotPlace(room: c.id)).first?.session)
        #expect(f.terminal(id)?.bindings.last == "text:1")
        // ⌘W closes the thread first, then leaves the chat.
        w.closeSession(nil)
        #expect(page.thread.isHidden && w.container.coveringPage == .bots)
        w.closeSession(nil)
        #expect(w.container.coveringPage != .bots && f.manager.bots.shown == nil)
    }

    @Test func theLastChatOpensAgainAtTheNextStart() throws {
        let f = Fixture()
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shell = try #require(f.selected)
        for name in ["Scout", "Octo"] { try f.manager.bots.save(Bot(name: name), soul: "x") }
        let octo = f.manager.bots.bots[1].id
        func restart() -> MainWindowController {
            f.manager.prepareForTermination()
            f.makeManager()
            let w = Self.window(f)
            f.manager.start()
            return w
        }
        Self.window(f).showBots(BotPlace(room: octo), focus: true)
        var w = restart()
        #expect(f.selected == nil && f.manager.bots.shown == .chat(BotPlace(room: octo)))
        #expect(w.window?.title == "Octo")
        // Left for a session: that one, as before.
        f.manager.select(shell)
        w = restart()
        #expect(f.selected == shell && w.container.coveringPage != .bots)
        // Its bot is gone: a session.
        w.showBots(BotPlace(room: octo), focus: true)
        f.manager.prepareForTermination()
        try FileManager.default.removeItem(at: f.manager.bots.store.root.appendingPathComponent("bots.json"))
        w = restart()
        #expect(f.selected == shell && w.container.coveringPage != .bots)
    }

    @Test func theHeaderSwitchesBetweenChatAndTerminal() async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        Self.useShippedPictures()
        let bots = f.manager.bots
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shell = try #require(f.selected)
        var new = Bot(name: "Octo")
        new.picture = "art:octopus"
        try bots.save(new, soul: "x")
        let octo = bots.bots[0], place = BotPlace(room: octo.id)
        let w = Self.window(f), header = w.container.bots.header
        w.showBots(place, focus: true)
        #expect(header.title.stringValue == "Octo" && header.subtitle.stringValue == "Claude Code · Full access")
        #expect(!header.toggle.isEnabled, "no terminal before the first message")
        bots.post("hi", in: place)
        let id = try #require(bots.seats(place).first?.session)
        #expect(header.toggle.isEnabled && header.toggle.symbol == BotHeader.terminalSymbol)
        Self.snapshot(w, "bots-chat")

        header.toggle.fire()
        #expect(f.selected == id && w.container.coveringPage == nil && bots.shown == .terminal(place))
        #expect(!header.isHidden && header.toggle.symbol == BotHeader.chatSymbol)
        // Its terminal starts below the header, and other sessions get the whole card again.
        w.window?.layoutIfNeeded()
        let view = try #require(f.terminal(id)?.view), card = w.container.card
        #expect(card.convert(view.bounds, from: view).maxY <= header.frame.minY)
        Self.snapshot(w, "bots-terminal")
        f.manager.select(shell)
        w.window?.layoutIfNeeded()
        let other = try #require(f.terminal(shell)?.view)
        #expect(header.isHidden && card.convert(other.bounds, from: other).maxY > card.bounds.height - 10)

        f.manager.select(id)
        header.toggle.fire()
        #expect(f.selected == nil && w.container.coveringPage == .bots && bots.shown == .chat(place))
        // Whoever reveals the session (a notification) gets the chat; ending it while watched does too.
        f.manager.select(shell)
        f.manager.reveal(id)
        #expect(w.container.coveringPage == .bots)
        header.toggle.fire()
        f.manager.close(id)
        #expect(w.container.coveringPage == .bots && f.selected == nil)
        // Closed after a quiet while: the switch brings it back.
        header.toggle.fire()
        #expect(f.selected == id && f.manager.live[id] != nil)
        // ⇧⌘B again goes back to the session shown before.
        w.showBots(nil, focus: true)
        w.toggleBots(nil)
        #expect(f.selected == shell)
    }

    @Test func severalBotsOfAChannelOfferTheirTerminals() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f), bots = f.manager.bots
        bots.post("@Scout and you?", in: BotPlace(room: c.id))
        let w = Self.window(f), page = w.container.bots
        w.showBots(BotPlace(room: c.id), focus: false)
        let menu = page.terminalMenu(page.sessions(BotPlace(room: c.id)))
        #expect(Set(menu.items.map(\.title)) == ["Max’s Terminal", "Scout’s Terminal"])
        page.pickTerminal(menu.items[0])
        #expect(f.selected == menu.items[0].representedObject as? UUID)
        #expect(page.header.subtitle.stringValue == "\(menu.items[0].title.lowercased().hasPrefix("max") ? "Max" : "Scout")’s terminal")
    }

    @Test func theSidebarListsRoomsNotTheirSessions() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        f.manager.newSession(agent: .shell, cwd: f.dir.path)
        let shell = try #require(f.selected)
        let c = try Self.populate(f), bots = f.manager.bots
        let w = Self.window(f), s = w.sidebar, max = bots.bots[1]
        let ws = f.manager.workspace
        #expect(s.roots.map(\.kind) == [.botsHeader, .device(nil)])
        #expect(s.roots[0].children.map(\.kind) == [.room(bots.bots[0].id), .room(max.id), .room(c.id)])
        #expect(s.roots[1].children.map(\.kind) == [.session(shell)], "neither the bots' sessions nor their folder")
        #expect(ws.visibleSessionsInOrder == [shell] && ws.openSessionsInOrder.count == 2)

        let cell = try #require(s.outlineView(s.outline, viewFor: nil, item: s.node(.room(c.id))) as? RoomRowView)
        #expect(cell.model == RoomRowModel(title: "releases", picture: nil, server: nil, activity: .needsInput, unread: 0))
        #expect(cell.trailing.stringValue == "NEEDS YOU")
        // A row opens its chat; the chat and its terminal keep it selected.
        func selected() -> SidebarNode.Kind? { (s.outline.item(atRow: s.outline.selectedRow) as? SidebarNode)?.kind }
        s.outline.selectRowIndexes([s.outline.row(forItem: s.node(.room(c.id)))], byExtendingSelection: false)
        #expect(w.container.coveringPage == .bots && w.container.bots.room == c.id && selected() == .room(c.id))
        w.container.bots.header.toggle.fire()
        #expect(f.selected != nil && selected() == .room(c.id))
        w.showBots(BotPlace(room: max.id), focus: false)
        #expect(selected() == .room(max.id))
        f.manager.select(shell)
        #expect(selected() == .session(shell))
        Self.snapshot(w, "bots-sidebar")

        for b in bots.bots { bots.delete(bot: b.id) }
        bots.delete(channel: c.id)
        #expect(s.roots.map(\.kind) == [.session(shell)])
    }

    @Test func deletingOrLeavingTheChatOnScreen() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        for n in ["Ada", "Bob"] { try bots.save(Bot(name: n), soul: "x") }
        let ada = bots.bots[0], bob = bots.bots[1]
        let w = Self.window(f), s = w.sidebar
        func row() -> SidebarNode.Kind? { (s.outline.item(atRow: s.outline.selectedRow) as? SidebarNode)?.kind }
        w.showBots(BotPlace(room: ada.id), focus: false)
        bots.delete(bot: ada.id)
        #expect(bots.shown == .chat(BotPlace(room: bob.id)) && row() == .room(bob.id) && w.window?.title == "Bob")
        // Left with no session to go to: its row opens it again.
        w.closeSession(nil)
        #expect(bots.shown == nil && row() == nil && w.window?.title == "Corral")
        s.outline.selectRowIndexes([s.outline.row(forItem: s.node(.room(bob.id)))], byExtendingSelection: false)
        #expect(bots.shown == .chat(BotPlace(room: bob.id)))
        bots.delete(bot: bob.id)
        #expect(bots.shown == nil && !w.container.bots.empty.isHidden)
    }

    /// Edits show in the header above the terminal, whose settings button works there too.
    @Test(.ownsGlobals) func theTerminalsHeaderFollowsEdits() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        bots.post("hi", in: BotPlace(room: bots.bots[0].id))
        let id = try #require(bots.seats(BotPlace(room: bots.bots[0].id)).first?.session)
        let w = Self.window(f), page = w.container.bots
        // As after a start with its terminal selected: no chat was shown yet.
        f.manager.select(id)
        #expect(page.room == nil && bots.shown != nil)
        let old = Presenter.alert
        defer { Presenter.alert = old }
        Presenter.alert = { alert, _, done in
            (alert.accessoryView as? BotEditor)?.name.stringValue = "Grace"
            done(.alertFirstButtonReturn)
        }
        page.header.edit.fire()
        #expect(bots.bots[0].name == "Grace" && page.header.title.stringValue == "Grace")
    }

    @Test func nextAttentionGoesOnFromTheChat() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots, w = Self.window(f)
        var rooms: [UUID] = []
        for n in ["Ada", "Bob", "Cid"] {
            let b = Bot(name: n)
            try bots.save(b, soul: "x")
            rooms.append(b.id)
            bots.post("hi", in: BotPlace(room: b.id))
            let id = try #require(bots.seats(BotPlace(room: b.id)).first?.session)
            f.manager.launchReady(id)
            for event in ["UserPromptSubmit", "PermissionRequest"] {
                var e = HookEvent(agent: .claude, event: event, tool: "Bash")
                e.sessionId = f.manager.workspace.sessions[id]?.agentSessionId
                f.manager.handleHook(HookWire.Message(surface: id, event: e))
            }
        }
        var seen: [UUID?] = []
        for _ in 0..<4 {
            f.manager.selectNextAttention()
            seen.append(w.container.bots.room)
        }
        #expect(Set(seen.prefix(3).compactMap { $0 }) == Set(rooms) && seen[3] == seen[0])
    }

    /// A folder of the user's named "Bots" isn't taken for the bots' own.
    @Test func theUsersBotsFolderStaysTheirs() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let mine = f.manager.newFolder(name: "Bots")
        f.manager.newSession(agent: .shell, cwd: f.dir.path, folder: mine)
        let bots = f.manager.bots
        for n in ["Ada", "Bob"] {
            let b = Bot(name: n)
            try bots.save(b, soul: "x")
            bots.post("hi", in: BotPlace(room: b.id))
        }
        let ws = f.manager.workspace
        #expect(ws.children(of: mine).count == 1 && ws.folders.count == 2)
    }

    @Test(.ownsGlobals) func theUsersPicture() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f), bots = f.manager.bots
        let w = Self.window(f), page = w.container.bots
        w.showBots(BotPlace(room: c.id), focus: false)
        var picker: BotPicturePicker?
        let old = Presenter.alert
        defer { Presenter.alert = old }
        Presenter.alert = { alert, _, done in
            picker = alert.accessoryView as? BotPicturePicker
            picker?.choose("art:crab")
            done(.alertFirstButtonReturn)
        }
        // A bot's picture isn't the user's to change there.
        #expect(page.chat.rows[1].onPicture == nil)
        page.chat.rows[0].pictureClicked()
        #expect(picker?.plainTile.superview != nil && bots.store.state.me == "art:crab")
        let settings = SettingsWindowController(manager: f.manager)
        Presenter.alert = { alert, _, done in
            (alert.accessoryView as? BotPicturePicker)?.plainTile.onClick?()
            done(.alertFirstButtonReturn)
        }
        settings.bots.choosePicture(nil)
        #expect(bots.store.state.me == nil)
    }

    @Test func sendingAndDrafts() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f)
        let w = Self.window(f), page = w.container.bots, scout = f.manager.bots.bots[0]
        w.showBots(BotPlace(room: scout.id), focus: true)
        page.chat.composer.string = "half a thought"
        w.showBots(BotPlace(room: c.id), focus: true)
        #expect(page.chat.composer.string.isEmpty)
        w.showBots(BotPlace(room: scout.id), focus: true)
        #expect(page.chat.composer.string == "half a thought")
        page.chat.composer.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(page.chat.composer.string.isEmpty)
        page.refresh()
        #expect(page.chat.rows.map(\.message.text) == ["half a thought"])
    }

    /// Pasted or dropped, files and pictures go with the message; text stays text.
    @Test(.ownsGlobals) func filesArePastedIntoTheChat() async throws {
        let f = Fixture.withHooks(), alert = Presenter.alert
        var told: [String] = []
        Presenter.alert = { a, _, done in told.append(a.informativeText); done(.alertFirstButtonReturn) }
        defer { f.cleanup(); Presenter.alert = alert }
        let c = try Self.populate(f), bots = f.manager.bots
        let w = Self.window(f), chat = w.container.bots.chat, scout = bots.bots[0]
        w.showBots(BotPlace(room: scout.id), focus: true)
        let board = NSPasteboard(name: .init("corral-test-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        func paste() -> Bool { chat.composer.preferredPasteboardType(from: board.types ?? [], restrictedToTypesFrom: chat.composer.readablePasteboardTypes)
            .map { chat.composer.readSelection(from: board, type: $0) } ?? false }
        let plan = f.dir.appendingPathComponent("My plan.pdf"), folder = f.dir.appendingPathComponent("folder", isDirectory: true)
        try Data("%PDF".utf8).write(to: plan)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // As the Finder copies it: with its name as text.
        board.clearContents()
        board.writeObjects([plan as NSURL, "My plan.pdf" as NSString])
        #expect(paste() && chat.composer.string.isEmpty && chat.outgoing.items.map(\.file.name) == ["My-plan.pdf"])
        // A screenshot.
        let shot = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        board.clearContents()
        board.setData(shot.tiffRepresentation, forType: .tiff)
        #expect(paste())
        // Text that comes with a picture of itself.
        board.clearContents()
        board.setData(shot.tiffRepresentation, forType: .tiff)
        board.setString("Look at these", forType: .string)
        #expect(paste() && chat.composer.string == "Look at these" && chat.outgoing.items.count == 2)
        // Sent at once: goes when both are copied. Another chat keeps its own.
        chat.sendMessage()
        await waitUntil { !bots.messages(BotPlace(room: scout.id)).isEmpty }
        let (files, text) = AttachedFile.split(try #require(bots.messages(BotPlace(room: scout.id)).last { $0.bot == nil && $0.notice != true }).text)
        #expect(files.map(\.name) == ["My-plan.pdf", "Pasted-picture.png"] && text == "Look at these" && chat.outgoing.items.isEmpty && chat.composer.string.isEmpty)
        #expect(files.allSatisfy { bots.attachments.find($0) != nil } && NSImage(contentsOfFile: files[1].path)?.isValid == true)

        // A folder can't go; one taken out leaves nothing behind.
        chat.outgoing.add([folder])
        await waitUntil { !told.isEmpty }
        #expect(told.first?.contains("it is a folder") == true && chat.outgoing.items.isEmpty)
        chat.outgoing.add([plan])
        await waitUntil { chat.outgoing.isReady }
        let kept = try #require(chat.outgoing.items.first)
        w.showBots(BotPlace(room: c.id), focus: true)
        #expect(chat.outgoing.items.isEmpty)
        w.showBots(BotPlace(room: scout.id), focus: true)
        #expect(chat.outgoing.items.map(\.file) == [kept.file])
        chat.outgoing.remove(kept)
        await waitUntil { bots.unsent.find(kept.file) == nil }
        #expect(bots.unsent.find(kept.file) == nil && FileManager.default.fileExists(atPath: plan.path))
        // Sent while one is copied that can't be: nothing goes without it.
        chat.composer.string = "With the folder"
        chat.outgoing.add([plan, folder])
        chat.sendMessage()
        await waitUntil { told.count == 2 && chat.outgoing.isReady }
        #expect(chat.composer.string == "With the folder" && chat.outgoing.items.count == 1 && bots.messages(BotPlace(room: scout.id)).filter { $0.bot == nil && $0.notice != true }.count == 1)
        // Only files, sent and taken out while they are copied: what comes later waits for Send.
        chat.composer.string = ""
        chat.outgoing.items.forEach(chat.outgoing.remove)
        chat.outgoing.add([plan])
        chat.sendMessage()
        chat.outgoing.items.forEach(chat.outgoing.remove)
        chat.composer.string = "Half a tho"
        chat.outgoing.add([plan])
        await waitUntil { chat.outgoing.isReady }
        #expect(chat.composer.string == "Half a tho" && chat.outgoing.items.count == 1)
        chat.outgoing.items.forEach(chat.outgoing.remove)
        // At most ten, told once.
        told = []
        chat.outgoing.add(Array(repeating: plan, count: BotFiles.maxFiles + 5))
        #expect(told.count == 1 && chat.outgoing.items.count == BotFiles.maxFiles && told.last?.contains("up to 10") == true)
        await waitUntil { chat.outgoing.isReady }
        w.window?.layoutIfNeeded()
        #expect(chat.outgoing.frame.height == BotOutgoing.rowHeight && chat.outgoing.frame.width == chat.composer.enclosingScrollView!.frame.width)
        if let out = SnapshotTests.dir { SnapshotTests.render(chat, to: URL(fileURLWithPath: out).appendingPathComponent("chat-files.png")) }
    }

    /// Its buttons act on the chat on screen, a long prompt leaves room for the rest, and what was sent isn't undone back.
    @Test func eachChatHasItsOwn() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        for n in ["Ada", "Ben"] { try bots.save(Bot(name: n), soul: "x") }
        let (a, b) = (BotPlace(room: bots.bots[0].id), BotPlace(room: bots.bots[1].id)), w = Self.window(f), page = w.container.bots
        for p in [a, b] { bots.post("go", in: p) }
        w.showBots(a, focus: true)
        let before = page.chat.activity.arrangedSubviews.first
        #expect(before != nil)
        w.showBots(b, focus: true)
        #expect(page.chat.activity.arrangedSubviews.first !== before)
        let stop = try #require((page.chat.activity.arrangedSubviews.last as? NSStackView)?.arrangedSubviews.compactMap { $0 as? BotActionButton }.first { $0.title == "Stop" })
        stop.press()
        #expect(bots.messages(b).last?.text == "Stopped." && bots.messages(a).last?.text == "go")

        let field = page.chat.composer
        field.insertText("secret", replacementRange: field.selectedRange())
        #expect(page.chat.undoManager(for: field)?.canUndo == true)
        page.chat.sendMessage()
        #expect(page.chat.undoManager(for: field)?.canUndo == false)
    }

    /// Nobody answers and Claude denies the call itself: what showed the question goes on to "working" by itself.
    @Test func aPromptThatEndsByItselfShowsInTheChat() throws {
        let f = Fixture.withHooks { $0.notifications = true }
        defer { f.cleanup() }
        let bots = f.manager.bots, b = Bot(name: "Ada"), place = BotPlace(room: b.id)
        try bots.save(b, soul: "x")
        let w = Self.window(f), outline = w.sidebar.outline
        w.showBots(place, focus: false)
        bots.post("tidy up", in: place)
        let id = try #require(bots.seats(place).first?.session)
        f.manager.launchReady(id)
        func hook(_ event: String, _ command: String? = nil) throws {
            var payload: [String: Any] = ["session_id": f.manager.workspace.sessions[id]?.agentSessionId ?? ""]
            if let command { payload["tool_name"] = "Bash"; payload["tool_input"] = ["command": command] }
            let line = try #require(HookWire.encode(surface: id.uuidString, agent: "claude", event: event, payload: payload))
            f.manager.handleHook(try #require(HookWire.decode(line: line)))
        }
        let row = outline.row(forItem: w.sidebar.node(.room(b.id)))
        let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? RoomRowView)
        func chat() -> String {
            func labels(_ v: NSView) -> [String] { ((v as? NSTextField).map { [$0.stringValue] } ?? []) + v.subviews.flatMap(labels) }
            return labels(w.container.bots.chat.activity).joined(separator: "\n")
        }
        // On screen in the active app it posts no notification.
        f.effects.active = false
        try hook("UserPromptSubmit")
        #expect(chat().hasPrefix("Ada is working…") && cell.trailing.stringValue == "WORKING")
        try hook("PermissionRequest", "make clean")
        try hook("PostToolUse", "ls")
        #expect(chat().hasPrefix("Ada needs permission: Bash") && chat().contains("make clean") && cell.trailing.stringValue == "NEEDS YOU")
        #expect(f.effects.badges.last == "1" && f.effects.notes.last?.session == id)
        let withdrawn = f.effects.withdrawn.count
        try hook("PostToolBatch")
        #expect(chat().hasPrefix("Ada is working…") && cell.trailing.stringValue == "WORKING")
        #expect(f.effects.badges.last == .some(nil) && f.effects.withdrawn.dropFirst(withdrawn) == [id.uuidString])
        #expect(f.manager.controlState(id) == "working" && bots.seat(session: id)?.hasStarted == true)
    }

    @Test func aLongPromptScrolls() throws {
        let f = Fixture.withHooks { $0.notifications = false }
        defer { f.cleanup() }
        let c = try Self.populate(f), w = Self.window(f), page = w.container.bots
        w.window?.setContentSize(NSSize(width: 900, height: 480))
        w.showBots(BotPlace(room: c.id), focus: true)
        let seat = try #require(f.manager.bots.seats(BotPlace(room: c.id)).first { f.manager.bots.work($0).map { if case .waiting = $0 { true } else { false } } ?? false }), id = try #require(seat.session)
        f.manager.apply(.hook(HookEvent(agent: .claude, event: "PermissionRequest", message: "Bash: " + String(repeating: "a long command that goes on\n", count: 200), tool: "Bash")), to: id)
        page.refresh()
        w.window?.layoutIfNeeded()
        let box = try #require(page.chat.activity.arrangedSubviews.compactMap { $0 as? NSScrollView }.first)
        #expect(box.frame.height <= page.chat.frame.height * 0.35 + 1 && box.frame.height > 10, "\(box.frame) \(page.chat.frame)")
        #expect(page.chat.composer.enclosingScrollView!.frame.minY >= 0 && page.chat.scroll.frame.height > 40, "\(page.chat.scroll.frame)")
    }

    /// At the end it stays there, whatever changes around it; further up what is read stays.
    @Test func itFollowsTheEnd() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        let place = BotPlace(room: bots.bots[0].id), view = BotChatView(bots)
        func add(_ r: ClosedRange<Int>) { for i in r { bots.store.append(BotMessage(bot: place.room, name: "Ada", text: "Message \(i)\nand more"), to: place.room) } }
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        add(1...BotChatView.shown)
        view.show(place)
        func below() -> CGFloat { view.scroll.documentView!.frame.height - view.scroll.contentView.bounds.maxY }
        view.layoutSubtreeIfNeeded()
        #expect(abs(below()) < 1)
        for size in [NSSize(width: 300, height: 500), NSSize(width: 300, height: 250), NSSize(width: 700, height: 600)] {
            view.setFrameSize(size)
            view.layoutSubtreeIfNeeded()
            #expect(abs(below()) < 1, "\(size): \(below())")
        }
        // The newest first; nothing older while the end is read.
        view.fill()
        #expect(view.rows.count == BotChatView.step && view.follows)
        // As the user's hand does.
        func scroll(to y: CGFloat) {
            view.scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: view.scroll)
        }
        func read() -> (String, CGFloat)? {
            let top = view.scroll.contentView.bounds.minY
            return view.rows.first { $0.frame.minY > top }.map { ($0.message.text, $0.frame.minY - top) }
        }
        // On the way up older ones join above, and what is read stays where it is.
        while view.rows.count < BotChatView.shown {
            let count = view.rows.count
            scroll(to: 100)
            #expect(!view.follows)
            let was = try #require(read())
            view.fill()
            view.layoutSubtreeIfNeeded()
            let now = try #require(read())
            try #require(view.rows.count > count)
            #expect(now.0 == was.0 && abs(now.1 - was.1) < 1, "\(was) \(now)")
        }
        #expect(view.rows.first?.message.text.hasPrefix("Message 1\n") == true)
        scroll(to: 3000)
        let was = try #require(read())
        // The oldest leave for them.
        add(1001...1012)
        view.refresh()
        view.layoutSubtreeIfNeeded()
        let now = try #require(read())
        #expect(now.0 == was.0 && abs(now.1 - was.1) < 1, "\(was) \(now)")
    }

    /// Older messages come by themselves: near the top, and where the newest don't fill the view.
    @Test func olderMessagesLoadByThemselves() async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        let place = BotPlace(room: bots.bots[0].id)
        for i in 1...BotChatView.shown { bots.store.append(BotMessage(bot: place.room, name: "Ada", text: "Message \(i)"), to: place.room) }
        func open(height: CGFloat) -> BotChatView {
            let view = BotChatView(bots)
            view.translatesAutoresizingMaskIntoConstraints = true
            view.frame = NSRect(x: 0, y: 0, width: 600, height: height)
            view.show(place)
            view.layoutSubtreeIfNeeded()
            return view
        }
        let view = open(height: 400)
        try await Task.sleep(for: .milliseconds(100))
        #expect(view.rows.count == BotChatView.step)
        view.scroll.contentView.scroll(to: NSPoint(x: 0, y: 50))
        await waitUntil(timeout: 5) { view.rows.count > BotChatView.step }
        #expect(view.rows.count > BotChatView.step && !view.follows)
        // Taller than what it opens with.
        let tall = open(height: 3000)
        await waitUntil(timeout: 5) { tall.scroll.documentView!.frame.height > 3000 }
        #expect(tall.scroll.documentView!.frame.height > 3000 && tall.follows)
    }

    /// `corral`, a bot or another window changed it while the form was open.
    @Test func aFormDoesntUndoWhatChangedMeanwhile() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada", access: .ask), soul: "x")
        let id = bots.bots[0].id, form = BotEditor(bots, bot: bots.bots[0]), gone = BotEditor(bots, bot: bots.bots[0])
        bots.save(triggers: [BotTrigger(bot: id, name: "New", prompt: "p", when: .call)], of: id)
        #expect(form.save()?.contains("was changed while you were editing") == true && bots.triggers(of: id).count == 1)
        #expect(form.save() == nil && bots.triggers(of: id).isEmpty)
        try bots.save(Bot(name: "Ben"), soul: "x")
        let channel = BotChannelEditor(bots, channel: nil)
        channel.name.stringValue = "dev"
        try bots.save(Bot(name: "Cleo"), soul: "x")
        bots.delete(bot: id)
        #expect(channel.save() == nil && bots.channels[0].members == [bots.bots.first { $0.name == "Ben" }!.id])
        #expect(gone.save()?.contains("was deleted") == true && bots.bots.count == 2)
        // The model typed stays with another place, and goes with another agent only.
        let next = BotEditor(bots, bot: bots.bots[0])
        next.model.model = "mine"
        next.placeChanged()
        #expect(next.model.model == "mine")
    }

    @Test(.ownsGlobals) func formsCreateValidateAndDelete() async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let w = Self.window(f), page = w.container.bots
        w.showBots(nil, focus: true)
        #expect(!page.empty.isHidden && page.chat.isHidden && page.header.isHidden)
        Self.snapshot(w, "no-bots")
        var asked: [NSAlert] = []
        Presenter.alert = { alert, _, done in
            if alert.accessoryView is BotKindForm { return done(.alertFirstButtonReturn) }
            asked.append(alert)
            guard let form = alert.accessoryView as? BotEditor else { return done(.alertFirstButtonReturn) }
            // Without a name first, then with one.
            if asked.count == 2 { form.name.stringValue = "Ada"; form.access.selectItem(at: 2) }
            done(.alertFirstButtonReturn)
        }
        w.newBot(nil)
        await waitUntil { !f.manager.bots.bots.isEmpty }
        let ada = try #require(f.manager.bots.bots.first)
        #expect(asked.count == 2 && asked[1].informativeText == "Give the bot a name.")
        #expect(ada.name == "Ada" && ada.access == .ask && page.room == ada.id)
        #expect(f.manager.bots.store.read("SOUL.md", of: ada).contains("You are Ada"))

        let channel = BotChannelEditor(f.manager.bots, channel: nil)
        #expect(channel.save() == "Give the channel a name.")
        channel.name.stringValue = "#dev"
        #expect(channel.save() == nil)
        #expect(f.manager.bots.channels.first.map { $0.name == "dev" && $0.lead == ada.id } == true)

        w.showBots(BotPlace(room: ada.id), focus: true)
        Presenter.alert = { alert, _, done in done(alert.accessoryView == nil ? .alertFirstButtonReturn : .alertThirdButtonReturn) }
        page.editRoom(nil)
        await waitUntil { f.manager.bots.bots.isEmpty }
        #expect(f.manager.bots.bots.isEmpty)
    }

    @Test func theModelListFollowsTheAgent() async throws {
        let f = Fixture.withHooks { $0.agentModels = { $0 == .claude ? ["opus", "haiku"] : ["openai/x"] } }
        defer { f.cleanup() }
        let bots = f.manager.bots
        var b = Bot(name: "Ada", agent: .claude, model: "my-model")
        try bots.save(b, soul: "x")
        b = bots.bots[0]
        let form = BotEditor(bots, bot: b)
        await waitUntil { form.model.items.count == 3 }
        #expect(form.model.items == [ModelField.standard, "opus", "haiku"])
        #expect(form.model.stringValue == "my-model")
        // Claude's model means nothing to another agent; back again it is there.
        let other = try #require(form.agent.itemTitles.first { $0 != AgentKind.claude.displayName })
        form.agent.selectItem(withTitle: other)
        form.agentChanged()
        #expect(form.model.stringValue.isEmpty)
        await waitUntil { form.model.items.count == 2 }
        #expect(form.model.items.last == "openai/x")
        form.agent.selectItem(withTitle: AgentKind.claude.displayName)
        form.agentChanged()
        #expect(form.model.stringValue == "my-model" && form.model.items.count == 3)
        form.model.stringValue = ModelField.standard
        #expect(form.save() == nil && bots.bots[0].model.isEmpty)
    }

    @Test func aTableIsDrawnAsOne() {
        let s = BotText.render("Prices:\n| a | b |\n|---|--:|\n| 1 | |\nAfter", Theme.ramp(.card))
        var cells: [(Int, Int, NSTextAlignment)] = []
        s.enumerateAttribute(.paragraphStyle, in: NSRange(location: 0, length: s.length)) { v, _, _ in
            if let p = v as? NSParagraphStyle, let b = p.textBlocks.first as? NSTextTableBlock { cells.append((b.startingRow, b.startingColumn, p.alignment)) }
        }
        #expect(cells.map(\.0) == [0, 0, 1, 1] && cells.map(\.1) == [0, 1, 0, 1] && cells[3].2 == .right)
        #expect(!s.string.contains("|") && s.string.hasSuffix("\nAfter"))
    }

    /// A label leaves out a table's lines until it is clicked: the message draws them itself, where the click then shows them.
    @Test func aTableHasItsLinesBeforeAClick() throws {
        let text = "Seven of them are needed.\n\n| Simulators | Needed? | GB |\n|---|---|--:|\n| One, two and three | **Yes.** The script can't make them again, and one holds the test data. | 20 |\n| Four | No. | 6 |\n\nAfter it."
        let row = BotMessageRow(BotMessage(bot: nil, text: text), bot: nil, picture: nil, replies: 0, threads: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        content.addSubview(row)
        NSLayoutConstraint.activate([row.leadingAnchor.constraint(equalTo: content.leadingAnchor), row.topAnchor.constraint(equalTo: content.topAnchor),
                                     row.widthAnchor.constraint(equalToConstant: 520)])
        content.layoutSubtreeIfNeeded()
        func picture(_ name: String) throws -> NSBitmapImageRep {
            let rep = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
            row.cacheDisplay(in: row.bounds, to: rep)
            if let dir = ProcessInfo.processInfo.environment["CORRAL_TABLE_SHOTS"] {
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
            }
            return rep
        }
        /// Rows of pixels that are one line from side to side: a table's edges.
        func edges(_ rep: NSBitmapImageRep) -> [Int] {
            let scale = CGFloat(rep.pixelsWide) / row.bounds.width, from = Int((row.body.frame.minX + 20) * scale), to = Int((row.body.frame.minX + 150) * scale)
            return (0..<rep.pixelsHigh).filter { y in stride(from: from, to: to, by: 3).allSatisfy { (rep.colorAt(x: $0, y: y)?.alphaComponent ?? 0) > 0.1 } }
        }
        let before = edges(try picture("before"))
        #expect(!before.isEmpty)
        row.body.selectText(nil)
        row.body.currentEditor()?.selectedRange = NSRange(location: 0, length: 0)
        #expect(row.body.currentEditor() != nil)
        #expect(edges(try picture("clicked")) == before)
        window.makeFirstResponder(nil)
        #expect(edges(try picture("after")) == before)
        window.close()
    }

    @Test func markdownKeepsWebLinksOnly() {
        let r = Theme.ramp(.card)
        let s = BotText.render("[a](https://x.example) [b](file:///etc/passwd) **c**\n- d", r)
        var links: [URL] = []
        s.enumerateAttribute(.link, in: NSRange(location: 0, length: s.length)) { v, _, _ in if let u = v as? URL { links.append(u) } }
        #expect(links == [URL(string: "https://x.example")!])
        #expect(s.string == "a b c\n•  d")
    }

    @Test(.ownsGlobals) func settingsListBotsAndChannels() async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let pane = SettingsWindowController(manager: f.manager).bots!
        func titles() -> [String] { pane.list.rows.compactMap { ($0 as? SettingsRow)?.titleLabel.stringValue } }
        #expect(titles() == ["No bots yet"] && pane.newChannelButton.isHidden)
        let c = try Self.populate(f), bots = f.manager.bots
        #expect(titles() == bots.bots.map(\.name) + bots.channels.map { "#\($0.name)" } && !pane.newChannelButton.isHidden)
        let old = Presenter.alert
        defer { Presenter.alert = old }
        Presenter.alert = { alert, _, done in
            (alert.accessoryView as? BotChannelEditor)?.name.stringValue = "renamed"
            done(.alertFirstButtonReturn)
        }
        let row = try #require(pane.list.rows[bots.bots.count] as? SettingsRow)
        pane.editClicked(try #require(row.accessory as? NSButton))
        #expect(bots.channel(c.id)?.name == "renamed" && titles().contains("#renamed"))
    }

    @Test(.ownsGlobals) func aTriggersMessageShowsAsTheTriggers() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots
        try bots.save(Bot(name: "Ada"), soul: "x")
        let room = bots.bots[0].id, mark = BotTrigger.Mark(id: UUID(), name: "Open pull requests", quiet: false, data: "#12 Fix the login\n#13 Dark icons")
        var quiet = mark
        quiet.quiet = true
        bots.store.append(BotMessage(text: "Review the new ones and tell me what needs me.", trigger: mark), to: room)
        bots.store.append(BotMessage(bot: room, name: "Ada", text: "#12 is fine. #13 needs your look at the colours."), to: room)
        bots.store.append(BotMessage(text: "Hidden", trigger: quiet), to: room, saved: false)
        let w = Self.window(f), page = w.container.bots
        w.showBots(BotPlace(room: room), focus: true)
        #expect(page.chat.rows.count == 2 && page.chat.rows[0].body.stringValue.hasSuffix("#12 Fix the login\n#13 Dark icons"))
        #expect(page.chat.rows[0].onPicture == nil && page.chat.rows[0].picture != nil)
        Self.snapshot(w, "bots-trigger")
    }

    @Test(.ownsGlobals) func settingsMoveABot() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let bots = f.manager.bots, box = RemoteHost(name: "box", target: "box")
        try bots.save(Bot(name: "Ada"), soul: "x")
        var bob = Bot(name: "Bob")
        bob.directory = f.dir.path
        try bots.save(bob, soul: "x")
        let pane = SettingsWindowController(manager: f.manager).bots!
        #expect((pane.list.rows.first as? SettingsRow)?.accessory is NSButton)
        f.manager.setHosts([box])
        pane.refresh()
        func place(_ i: Int) throws -> NSPopUpButton {
            try #require(((pane.list.rows[i] as? SettingsRow)?.accessory as? NSStackView)?.arrangedSubviews.first as? NSPopUpButton)
        }
        let ada = try place(0)
        #expect(ada.itemTitles == ["This Mac", "box"] && ada.indexOfSelectedItem == 0)
        ada.selectItem(at: 1)
        pane.placeChanged(ada)
        #expect(bots.bots[0].host == box.id && bots.bots[0].unsent == .moved(from: nil))
        #expect(try place(0).titleOfSelectedItem == "box")
        // One with a folder of the user's gets the form, with the place chosen.
        let old = Presenter.alert
        defer { Presenter.alert = old }
        var form: BotEditor?
        Presenter.alert = { alert, _, done in form = alert.accessoryView as? BotEditor; done(.alertSecondButtonReturn) }
        let other = try place(1)
        other.selectItem(at: 1)
        pane.placeChanged(other)
        #expect(form?.place.titleOfSelectedItem == "box" && form?.folder.onServer == true && bots.bots[1].host == nil)
        #expect(try place(1).titleOfSelectedItem == "This Mac")
        // New bots.
        pane.hostPopup.selectItem(at: 1)
        pane.hostChanged(pane.hostPopup)
        #expect(BotEditor(bots, bot: nil).place.titleOfSelectedItem == "box")
    }

    @Test func theSettingChangesTheDefault() {
        let f = Fixture()
        defer { f.cleanup() }
        let s = SettingsWindowController(manager: f.manager)
        s.refresh()
        #expect(s.bots.accessPopup.titleOfSelectedItem == "Full access")
        s.bots.accessPopup.selectItem(at: 1)
        s.bots.accessChanged(s.bots.accessPopup)
        #expect(f.manager.workspace.settings.botAccess == .ask)
    }
}

private extension NSButton {
    /// A click, if it takes one.
    func fire() { if isEnabled { _ = sendAction(action, to: target) } }
}
