import AppKit
import Testing
@testable import CorralCore
@testable import CorralKit

@MainActor
@Suite(.serialized) struct BotTriggersTests {
    let f = Fixture.withHooks()
    var m: SessionManager { f.manager }
    var bots: BotManager { f.manager.bots }

    func bot(_ change: (inout Bot) -> Void = { _ in }) throws -> (Bot, BotPlace) {
        var b = Bot(name: "Scout")
        change(&b)
        try bots.save(b, soul: "You are Scout.")
        return (bots.bot(b.id)!, BotPlace(room: b.id))
    }

    /// The turn that is on ends with `text`.
    func answer(_ place: BotPlace, _ text: String) async throws {
        let id = try #require(bots.seats(place).first?.session)
        func hook(_ event: String) {
            var e = HookEvent(agent: .claude, event: event)
            e.sessionId = m.workspace.sessions[id]?.agentSessionId
            e.lastMessage = text
            m.handleHook(HookWire.Message(surface: id, event: e))
        }
        m.launchReady(id)
        await waitUntil { m.live[id]?.typing.isEmpty ?? true }
        hook("UserPromptSubmit")
        #expect(bots.seat(session: id)?.hasStarted == true)
        hook("Stop")
        try? await Task.sleep(for: .milliseconds(30))
    }

    func texts(_ p: BotPlace) -> [String] { bots.messages(p).map(\.text) }

    @Test func oneThatCameDueWhileCorralWasClosedGoesOffOnce() async throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        // One just made counts from when it is saved, not from when its form was opened.
        bots.save(triggers: [BotTrigger(bot: b.id, name: "Report", prompt: "Report.", when: .every(minutes: 60), last: Date(timeIntervalSinceNow: -90_000))], of: b.id)
        #expect(texts(place).isEmpty && bots.triggers(of: b.id)[0].last.timeIntervalSinceNow > -3000)
        // The clock was set back meanwhile: from now, too.
        bots.store.change { $0.triggers[0].last = Date(timeIntervalSinceNow: 90_000) }
        bots.triggers.refresh()
        #expect(bots.triggers(of: b.id)[0].last.timeIntervalSinceNow < 1)
        bots.store.change { $0.triggers[0].last = Date(timeIntervalSinceNow: -90_000) }
        bots.triggers.refresh()
        await waitUntil { !texts(place).isEmpty }
        #expect(bots.messages(place).first?.trigger?.name == "Report" && texts(place) == ["Report."])
        let last = try #require(bots.triggers(of: b.id).first?.last)
        #expect(last.timeIntervalSinceNow > -3000)
        let id = try #require(bots.seats(place).first?.session)
        #expect(f.terminal(id)?.launch.command?.contains("the trigger “Report”") == true)
        // Due again while it is still at it: not twice.
        bots.triggers.tick(now: Date(timeIntervalSinceNow: 4000))
        #expect(texts(place) == ["Report."])
        try await answer(place, "All well.")
        bots.triggers.tick(now: Date(timeIntervalSinceNow: 8000))
        #expect(texts(place) == ["Report.", "All well.", "Report."])
    }

    @Test func aCommandCallsOne() async throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        bots.save(triggers: [BotTrigger(bot: b.id, name: "Review it", prompt: "Review the file.", when: .call),
                             BotTrigger(bot: b.id, name: "Report", prompt: "Report.")], of: b.id)
        func call(_ args: String...) -> [String: Any] {
            guard case .request(let r)? = try? CorralCLI.parse(["trigger"] + args, env: [:], cwd: "/", stdin: { "from a pipe\n" }) else { return [:] }
            var answer: [String: Any] = [:]
            _ = m.handleControl(r.request) { answer = $0 }
            return answer
        }
        #expect((call("Scout", "Review it")["error"] as? String)?.contains("control is off") == true)
        m.setControl(true)
        #expect(call("scout", "review it", "a.txt", "b.txt")["note"] as? String == "Told Scout.")
        // Every call counts, also while it is at the last one.
        #expect(call("Scout", "Review it", "-")["ok"] as? Bool == true && call("Scout", "Review it")["ok"] as? Bool == true)
        #expect(bots.messages(place).map { $0.trigger?.data } == ["a.txt b.txt", "from a pipe", nil])
        let id = try #require(bots.seats(place).first?.session)
        #expect(f.terminal(id)?.launch.command?.contains("> a.txt b.txt") == true && bots.triggers(of: b.id)[0].due() == nil)
        // Only one made for it, that is there and on.
        #expect((call("Scout", "Report")["error"] as? String)?.hasSuffix("It has: Review it.") == true)
        #expect((call("Max", "Report")["error"] as? String)?.contains("No bot") == true)
        #expect((call("Scout", "Review it", String(repeating: "x", count: BotTalk.maxMessage + 1))["error"] as? String)?.contains("too much") == true)
        for _ in 3..<BotManager.maxCalls { _ = call("Scout", "Review it") }
        #expect((call("Scout", "Review it")["error"] as? String)?.contains("still has") == true)
        var off = bots.triggers(of: b.id)
        off[0].on = false
        bots.save(triggers: off, of: b.id)
        #expect((call("Scout", "Review it")["error"] as? String)?.contains("is off") == true)
        // Not by a bot: it could wake itself for ever.
        var own: [String: Any] = [:]
        _ = m.handleControl(["cmd": "trigger", "bot": "Scout", "name": "Review it", "caller": id.uuidString]) { own = $0 }
        #expect((own["error"] as? String)?.contains("Bots can't") == true)
        #expect(call("Scout").isEmpty && CorralCLI.commands.isSuperset(of: ["trigger", "hosts"]))
        #expect(BotTrigger.command(bot: "Scout", name: "Review it") == "~/.local/bin/corral trigger Scout 'Review it'")
        #expect(BotTrigger(bot: b.id, prompt: "x", when: .call).problem != nil)
    }

    @Test func aQuietOneShowsOnlyWhatIsWorthTelling() async throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        let t = BotTrigger(bot: b.id, name: "Mail", prompt: "Look.", quiet: true)
        bots.save(triggers: [t], of: b.id)
        bots.setOff(t)
        #expect(texts(place) == ["Look."])
        try await answer(place, BotTalk.silent)
        #expect(texts(place).isEmpty && bots.unread(b.id) == 0 && bots.seats(place).first?.running == nil)
        bots.setOff(t)
        try await answer(place, "Mail from the bank.")
        #expect(texts(place) == ["Mail from the bank."] && bots.unread(b.id) == 1)
        // The user's next message brings nothing of it along.
        bots.post("thanks", in: place)
        let id = try #require(bots.seats(place).first?.session)
        await waitUntil { m.live[id]?.typing.isEmpty ?? true }
        #expect(f.terminal(id)?.bindings.contains("text:thanks") == true)
        // Never saved: gone with a restart.
        bots.setOff(t)
        #expect(BotStore(root: bots.store.root).messages(b.id).allSatisfy { $0.trigger == nil })
    }

    @Test func aFileThatChangesSetsItOff() async throws {
        let (quiet, gap) = (TriggerRunner.quiet, TriggerRunner.gap)
        (TriggerRunner.quiet, TriggerRunner.gap) = (0.1, 0)
        defer { (TriggerRunner.quiet, TriggerRunner.gap) = (quiet, gap); f.cleanup() }
        let (b, place) = try bot()
        let file = f.dir.appendingPathComponent("watched.txt")
        try "a".write(to: file, atomically: true, encoding: .utf8)
        bots.save(triggers: [BotTrigger(bot: b.id, name: "Notes", prompt: "Read it.", when: .file(file.path))], of: b.id)
        // Its own making may still be reported for a moment.
        try await Task.sleep(for: .seconds(1))
        let before = texts(place).count
        try "b".write(to: file, atomically: true, encoding: .utf8)
        await waitUntil(timeout: 15) { texts(place).count > before || before > 0 }
        let said = try #require(bots.messages(place).first)
        #expect(said.trigger?.data == PiPaths.canonical(file.path) && said.text == "Read it.", "\(said.trigger?.data ?? "-") \(file.path)")
        // Off: nothing is watched.
        var t = bots.triggers(of: b.id)[0]
        t.on = false
        bots.save(triggers: [t], of: b.id)
        try await answer(place, "ok")
        let count = texts(place).count
        try "c".write(to: file, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .seconds(1.2))
        #expect(texts(place).count == count)
    }

    /// A log written all the time, in a folder that isn't there yet.
    @Test func aFileThatNeverRestsSetsItOffToo() async throws {
        let (quiet, gap) = (TriggerRunner.quiet, TriggerRunner.gap)
        (TriggerRunner.quiet, TriggerRunner.gap) = (5, 2)
        defer { (TriggerRunner.quiet, TriggerRunner.gap) = (quiet, gap); f.cleanup() }
        let (b, place) = try bot()
        let dir = f.dir.appendingPathComponent("later/deep"), file = dir.appendingPathComponent("app.log")
        bots.save(triggers: [BotTrigger(bot: b.id, name: "Log", prompt: "Look.", when: .file(file.path))], of: b.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let writing = Task {
            for i in 0..<200 where !Task.isCancelled {
                try? Data("\(i)".utf8).write(to: file)
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        await waitUntil(timeout: 30) { !texts(place).isEmpty }
        writing.cancel()
        #expect(texts(place).first == "Look." && bots.messages(place).first?.trigger?.data?.hasSuffix("app.log") == true)
    }

    @Test func aCommandsNewOutputSetsItOff() async throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        let file = f.dir.appendingPathComponent("out.txt")
        try "one".write(to: file, atomically: true, encoding: .utf8)
        let command = "cat \(shellQuote(file.path))"
        bots.save(triggers: [BotTrigger(bot: b.id, name: "Out", prompt: "What's new?", when: .output(command: command, minutes: 5))], of: b.id)
        var hours = 1.0
        func look() { bots.triggers.tick(now: Date(timeIntervalSinceNow: hours * 3600)); hours += 1 }
        // The first look only learns what there is.
        look()
        await waitUntil(timeout: 10) { bots.triggers(of: b.id).first?.seen != nil }
        #expect(bots.triggers(of: b.id).first?.seen == TriggerRunner.digest("one") && texts(place).isEmpty)
        try "two".write(to: file, atomically: true, encoding: .utf8)
        look()
        await waitUntil(timeout: 10) { !texts(place).isEmpty }
        #expect(bots.messages(place).first?.trigger?.data == "two")
        try await answer(place, "ok")
        // It fails: said once.
        try FileManager.default.removeItem(at: file)
        look()
        await waitUntil(timeout: 10) { bots.messages(place).last?.notice == true }
        #expect(texts(place).last?.contains("The command of “Out” failed: it ended with 1") == true)
        look()
        try await Task.sleep(for: .milliseconds(300))
        #expect(bots.messages(place).count { $0.notice == true } == 1)
    }

    @Test func itSpeaksInItsChannelWhileTheBotIsThere() throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        var c = BotChannel(name: "dev", members: [b.id], lead: nil)
        bots.save(c)
        let t = BotTrigger(bot: b.id, channel: c.id, name: "T", prompt: "Go.")
        bots.save(triggers: [t], of: b.id)
        bots.setOff(t)
        #expect(texts(BotPlace(room: c.id)) == ["Go."] && texts(place).isEmpty)
        c.members = []
        bots.save(c)
        bots.stop(BotPlace(room: c.id))
        bots.setOff(t)
        #expect(texts(place) == ["Go."])
        bots.delete(bot: b.id)
        #expect(bots.store.state.triggers.isEmpty)
    }

    @Test func aChangedSoulIsKeptOrUndone() async throws {
        defer { f.cleanup() }
        let (b, place) = try bot()
        bots.post("hi", in: place)
        let file = bots.store.home(b).appendingPathComponent("SOUL.md")
        try "You are Scout, better.".write(to: file, atomically: true, encoding: .utf8)
        try await answer(place, "done")
        #expect(texts(place).last?.hasPrefix("Its soul changed") == true)
        #expect(bots.store.soulVersions(b).map(\.text) == ["You are Scout, better.", "You are Scout."])
        var never = bots.bots[0]
        never.soulRule = .never
        try bots.save(never, soul: "You are Scout, better.")
        bots.post("again", in: place)
        try "You are Rex.".write(to: file, atomically: true, encoding: .utf8)
        try await answer(place, "done")
        #expect(texts(place).last?.contains("undone") == true && bots.store.read("SOUL.md", of: b) == "You are Scout, better.")
        // Saved with its form open meanwhile, the soul untouched: that is no yes to what the bot wrote.
        bots.post("more", in: place)
        try "You are Max.".write(to: file, atomically: true, encoding: .utf8)
        let form = BotEditor(bots, bot: bots.bots[0])
        #expect(form.save() == nil)
        try await answer(place, "done")
        #expect(texts(place).last?.contains("undone") == true && bots.store.read("SOUL.md", of: b) == "You are Scout, better.")
        let removed = try FileManager.default.contentsOfDirectory(atPath: bots.store.root.appendingPathComponent("removed").path)
        #expect(removed.contains { $0.hasSuffix("-SOUL.md") })
    }

    // MARK: Forms

    @Test func theFormMakesTriggers() throws {
        defer { f.cleanup() }
        let (b, _) = try bot()
        bots.save(BotChannel(name: "dev", members: [b.id], lead: nil))
        let form = BotEditor(bots, bot: b), t = form.triggers
        #expect(form.save() == nil && bots.triggers(of: b.id).isEmpty)
        t.addOne()
        #expect(form.save() == "Say what the bot should do." && form.tabs.selectedSegment == 3)
        t.prompt.string = "Look at the mail."
        t.kind.selectItem(at: 1)
        t.kindChanged()
        t.time.dateValue = Calendar.current.date(bySettingHour: 7, minute: 30, second: 0, of: Date())!
        t.addOne()
        t.name.stringValue = "PRs"
        t.prompt.string = "Review them."
        t.kind.selectItem(at: 3)
        t.command.stringValue = "gh pr list"
        t.lookEvery.minutes = 120
        #expect(t.lookEvery.number.stringValue == "2" && t.lookEvery.unit.titleOfSelectedItem == "hours")
        t.channel.selectItem(at: 1)
        t.quiet.state = .on
        #expect(form.save() == nil)
        let made = bots.triggers(of: b.id)
        #expect(made.map(\.name) == ["Weekdays at 07:30", "PRs"] && made[0].when == .daily(minute: 450, days: Set(2...6)))
        #expect(made[1].when == .output(command: "gh pr list", minutes: 120) && made[1].quiet && made[1].channel == bots.channels[0].id)

        let again = BotEditor(bots, bot: b).triggers
        #expect(again.name.stringValue == "Weekdays at 07:30" && again.kind.indexOfSelectedItem == 1)
        again.picker.selectItem(at: 1)
        again.picked()
        #expect(again.command.stringValue == "gh pr list" && again.quiet.state == .on && again.channel.titleOfSelectedItem == "#dev")
        again.kind.selectItem(at: 2)
        #expect(again.problem()?.hasPrefix("PRs: Choose the file") == true)
        again.path.path = "/tmp"
        #expect(again.problem() == nil && again.triggers[1].when == .file("/tmp"))
        // The command to run follows both names as they are typed.
        again.kind.selectItem(at: 4)
        // What each kind misses while Corral is closed is said; a command calls whenever it does.
        #expect(!again.note.isHidden && again.note.stringValue.hasPrefix("This watches a file or folder on this Mac"))
        again.kindChanged()
        #expect(again.note.isHidden && BotTriggersForm.notes.count == BotTriggersForm.kinds.count)
        again.name.stringValue = "Look here"
        again.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: again.name))
        again.botName = "Max"
        #expect(again.call.stringValue == "~/.local/bin/corral trigger Max 'Look here'")
        #expect(again.problem() == nil && again.triggers[1].when == .call)
        again.name.stringValue = ""
        #expect(again.problem()?.hasPrefix("Give it a name") == true)
        again.removeOne()
        again.removeOne()
        #expect(again.triggers.isEmpty && !again.remove.isEnabled && again.problem() == nil)
    }

    @Test func theSoulPageCutsNothingOff() throws {
        defer { f.cleanup() }
        let (b, _) = try bot()
        for soul in ["Older.", "Newer."] { try bots.store.writeSoul(soul, of: b) }
        let form = BotEditor(bots, bot: b)
        form.show(page: 1)
        form.fit()
        for menu in [form.versions, form.soulRule] {
            let row = try #require(menu.superview as? NSStackView)
            #expect(menu.frame.maxX <= BotForm.width)
            for v in row.arrangedSubviews { #expect(v.frame.width >= v.intrinsicContentSize.width) }
        }
    }

    @Test func aReplacedSoulStaysWithItsDate() throws {
        defer { f.cleanup() }
        let (b, _) = try bot()
        // Written by hand, so not kept yet.
        let file = bots.store.home(b).appendingPathComponent("SOUL.md"), written = Date(timeIntervalSinceNow: 3600)
        try "By hand.".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: file.path)
        let form = BotEditor(bots, bot: b)
        #expect(form.versions.numberOfItems == bots.store.soulVersions(b).count)
        form.versions.selectItem(at: 1)
        form.versionPicked()
        #expect(form.soul.string == "You are Scout.")
        form.versions.selectItem(at: 0)
        form.versionPicked()
        #expect(form.soul.string == "By hand.")
        form.soul.string = "Mine."
        #expect(form.save() == nil)
        let all = bots.store.soulVersions(b)
        #expect(all.map(\.text) == ["Mine.", "By hand.", "You are Scout."])
        #expect(abs(all[1].date.timeIntervalSince(written)) < 1)
    }

    @Test func theFormEditsSoulAndMemory() throws {
        defer { f.cleanup() }
        let (b, _) = try bot()
        try bots.store.writeSoul("Older.", of: b)
        try bots.store.writeSoul("Newer.", of: b)
        let memory = bots.store.home(b).appendingPathComponent("MEMORY.md")
        let form = BotEditor(bots, bot: b)
        #expect(form.soul.string == "Newer." && form.versions.numberOfItems == 3)
        #expect(form.versions.indexOfSelectedItem == 0 && form.versions.itemTitles.map { $0.hasPrefix("Current (") } == [true, false, false])
        form.versions.selectItem(at: 1)
        form.versionPicked()
        #expect(form.soul.string == "Older.")
        form.soulRule.selectItem(at: 2)
        // The bot noted something while the form was open.
        try "Likes tea.".write(to: memory, atomically: true, encoding: .utf8)
        #expect(form.save() == nil)
        #expect(bots.store.read("MEMORY.md", of: b) == "Likes tea." && bots.store.read("SOUL.md", of: b) == "Older." && bots.bots[0].soulRule == .never)
        #expect(bots.bots[0].memoryEdited == nil)

        let next = BotEditor(bots, bot: bots.bots[0])
        next.memory.string = "Likes coffee."
        try "Likes water.".write(to: memory, atomically: true, encoding: .utf8)
        #expect(next.save()?.contains("changed its memory while this was open") == true && next.tabs.selectedSegment == 2)
        #expect(next.save() == nil && bots.store.read("MEMORY.md", of: b) == "Likes coffee." && bots.bots[0].memoryEdited != nil)
        // What the bot had noted isn't gone.
        let removed = bots.store.root.appendingPathComponent("removed")
        let kept = try FileManager.default.contentsOfDirectory(at: removed, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasSuffix("-MEMORY.md") }
        #expect(try kept.map { try String(contentsOf: $0, encoding: .utf8) } == ["Likes water."])
    }
}
