import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

@MainActor
@Suite(.serialized) struct BotsWindowTests {
    /// Two bots, a channel with a thread, one bot at work.
    static func populate(_ f: Fixture) throws -> BotChannel {
        let bots = f.manager.bots
        Self.useShippedPictures()
        var a = Bot(name: "Scout", emoji: "🔎"), b = Bot(name: "Max", emoji: "🛠️", access: .ask)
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
        #expect(BotPictures.shipped.count == 24)
        for p in BotPictures.shipped {
            let file = BotPictures.folder!.appendingPathComponent("\(p.dropFirst(4)).png")
            #expect(NSImage(contentsOf: file) != nil, "\(p)")
        }
        #expect(BotPictures.name("art:crab-pixel") == "Crab, pixel art")
    }

    @Test(.ownsGlobals) func aPickedPictureIsKeptSquareAndRetired() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        Self.useShippedPictures()
        let bots = f.manager.bots, form = BotEditor(bots, bot: nil)
        // A new bot has a creature; the next one another.
        #expect(form.picture.picture == "art:octopus")
        form.name.stringValue = "Ada"
        #expect(form.save() == nil)
        #expect(BotEditor(bots, bot: nil).picture.picture == "art:shark")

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

        // Typing an emoji picks it; the image leaves with it, not for good.
        let again = BotEditor(bots, bot: bots.bots[0])
        again.emoji.stringValue = "🐙"
        again.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: again.emoji))
        #expect(again.save() == nil)
        #expect(bots.bots[0].picture == nil && bots.bots[0].emoji == "🐙")
        #expect(!FileManager.default.fileExists(atPath: kept.path))
        #expect(FileManager.default.fileExists(atPath: bots.store.root.appendingPathComponent("removed/\(kept.lastPathComponent)").path))
        #expect(bots.store.pictureFile("file:../x") == nil && BotPictures.square(f.dir.appendingPathComponent("none.png")) == nil)
    }

    @Test func showsRoomsMessagesAndThreads() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f)
        let w = BotsWindowController(f.manager.bots)
        w.window?.setContentSize(NSSize(width: 1000, height: 680))
        w.open(BotPlace(room: c.id))
        #expect(w.rail.arrangedSubviews.compactMap { ($0 as? BotRailRow)?.label.stringValue } == ["Scout", "Max", "releases"])
        #expect(w.chat.rows.count == 4 && w.thread.isHidden)
        #expect(w.chat.rows[1].threadButton?.title == "2 replies")
        // Allow answers the prompt in its terminal.
        let buttons = (w.chat.activity.arrangedSubviews.last as? NSStackView)?.arrangedSubviews.compactMap { $0 as? BotActionButton } ?? []
        #expect(buttons.map(\.title) == ["Allow", "Deny", "Open Terminal", "Stop"])
        w.chat.rows[1].onThread?()
        #expect(!w.thread.isHidden && w.thread.rows.count == 3)
        if let dir = SnapshotTests.dir {
            w.window?.contentView?.layoutSubtreeIfNeeded()
            w.chat.scrollToEnd()
            SnapshotTests.render(w.root, to: URL(fileURLWithPath: dir).appendingPathComponent("bots.png"))
            for (name, form) in [("bot-form", BotEditor(f.manager.bots, bot: f.manager.bots.bots[0])),
                                 ("channel-form", BotChannelEditor(f.manager.bots, channel: c))] as [(String, BotForm)] {
                form.appearance = NSAppearance(named: .aqua)
                form.wantsLayer = true
                SnapshotTests.render(form, to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
            }
        }
        buttons[0].press()
        let id = try #require(f.manager.bots.seats(BotPlace(room: c.id)).first?.session)
        #expect(f.terminal(id)?.bindings.last == "text:1")
        w.closeThread(nil)
        #expect(w.thread.isHidden)
    }

    @Test func sendingAndDrafts() throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let c = try Self.populate(f)
        let w = BotsWindowController(f.manager.bots), scout = f.manager.bots.bots[0]
        w.open(BotPlace(room: scout.id))
        w.chat.composer.string = "half a thought"
        w.open(BotPlace(room: c.id))
        #expect(w.chat.composer.string.isEmpty)
        w.open(BotPlace(room: scout.id))
        #expect(w.chat.composer.string == "half a thought")
        w.chat.composer.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(w.chat.composer.string.isEmpty)
        w.refresh()
        #expect(w.chat.rows.map(\.message.text) == ["half a thought"])
    }

    @Test(.ownsGlobals) func formsCreateValidateAndDelete() async throws {
        let f = Fixture.withHooks()
        defer { f.cleanup() }
        let w = BotsWindowController(f.manager.bots)
        #expect(!w.empty.isHidden && w.chat.isHidden)
        var asked: [NSAlert] = []
        Presenter.alert = { alert, _, done in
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
        #expect(ada.name == "Ada" && ada.access == .ask && w.room == ada.id)
        #expect(f.manager.bots.store.read("SOUL.md", of: ada).contains("You are Ada"))

        let channel = BotChannelEditor(f.manager.bots, channel: nil)
        #expect(channel.save() == "Give the channel a name.")
        channel.name.stringValue = "#dev"
        #expect(channel.save() == nil)
        #expect(f.manager.bots.channels.first.map { $0.name == "dev" && $0.lead == ada.id } == true)

        w.open(BotPlace(room: ada.id))
        Presenter.alert = { alert, _, done in done(alert.accessoryView == nil ? .alertFirstButtonReturn : .alertThirdButtonReturn) }
        w.editRoom(nil)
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
        await waitUntil { form.model.numberOfItems == 3 }
        #expect(form.model.objectValues as? [String] == [ModelField.standard, "opus", "haiku"])
        #expect(form.model.stringValue == "my-model")
        // Claude's model means nothing to another agent; back again it is there.
        let other = try #require(form.agent.itemTitles.first { $0 != AgentKind.claude.displayName })
        form.agent.selectItem(withTitle: other)
        form.agentChanged()
        #expect(form.model.stringValue.isEmpty)
        await waitUntil { form.model.numberOfItems == 2 }
        #expect(form.model.objectValues.last as? String == "openai/x")
        form.agent.selectItem(withTitle: AgentKind.claude.displayName)
        form.agentChanged()
        #expect(form.model.stringValue == "my-model" && form.model.numberOfItems == 3)
        NotificationCenter.default.post(name: NSComboBox.willPopUpNotification, object: form.model)
        #expect(form.model.isOpen)
        NotificationCenter.default.post(name: NSComboBox.willDismissNotification, object: form.model)
        #expect(!form.model.isOpen)
        form.model.stringValue = ModelField.standard
        #expect(form.save() == nil && bots.bots[0].model.isEmpty)
    }

    @Test func markdownKeepsWebLinksOnly() {
        let r = Theme.ramp(.card)
        let s = BotText.render("[a](https://x.example) [b](file:///etc/passwd) **c**\n- d", r)
        var links: [URL] = []
        s.enumerateAttribute(.link, in: NSRange(location: 0, length: s.length)) { v, _, _ in if let u = v as? URL { links.append(u) } }
        #expect(links == [URL(string: "https://x.example")!])
        #expect(s.string == "a b c\n•  d")
    }

    @Test func theSettingChangesTheDefault() {
        let f = Fixture()
        defer { f.cleanup() }
        let s = SettingsWindowController(manager: f.manager)
        s.refresh()
        #expect(s.botAccessPopup.titleOfSelectedItem == "Full access")
        s.botAccessPopup.selectItem(at: 1)
        s.botAccessChanged(s.botAccessPopup)
        #expect(f.manager.workspace.settings.botAccess == .ask)
    }
}
