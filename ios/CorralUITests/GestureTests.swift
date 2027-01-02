import XCTest

/// The phone's hands-on checks. Images: swipes through a session's images every way a thumb does: each stop shows one whole image. All need the demo
/// machines and CORRAL_SWIPES (skipped without).
@MainActor final class GestureTests: XCTestCase {
    private let env = ProcessInfo.processInfo.environment
    private lazy var app = XCUIApplication()

    /// The app gets the demo machines; skipped without them or `flag`.
    private func needsDemo(_ flag: String) throws {
        guard env[flag] != nil, let key = env["CORRAL_DEMO_KEY"], let pairing = env["CORRAL_DEMO_PAIRING"] else { throw XCTSkip("no demo environment") }
        app.launchEnvironment["CORRAL_DEMO_KEY"] = key
        app.launchEnvironment["CORRAL_DEMO_PAIRING"] = pairing
    }

    private func shot(_ name: String) {
        guard let dir = env["CORRAL_SHOTS"] else { return }
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }

    /// Once transitions are over.
    private func settledShot(_ name: String) {
        Thread.sleep(forTimeInterval: 0.8)
        shot(name)
    }

    private func bot(_ name: String) -> XCUIElement { app.descendants(matching: .any)["bot-" + name].firstMatch }

    /// One arriving while the app is open, then one tapped: tapping ended the app once. Needs a fresh install: the notes count from "Allow".
    func testNotificationTap() throws {
        guard ProcessInfo.processInfo.environment["CORRAL_NOTES"] != nil else { throw XCTSkip("CORRAL_NOTES=1 runs it") }
        let home = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchEnvironment["CORRAL_NOTES"] = "1"
        // With a machine (CORRAL_LIVE=testNotificationTap scripts/ios-demo.sh) the tap also opens the session's page.
        for key in ["CORRAL_DEMO_KEY", "CORRAL_DEMO_PAIRING"] { app.launchEnvironment[key] = ProcessInfo.processInfo.environment[key] }
        app.launch()
        let allow = home.buttons["Allow"]
        if allow.waitForExistence(timeout: 8) { allow.tap() }
        XCTAssertTrue(home.staticTexts["Note while open"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.state, .runningForeground)
        XCUIDevice.shared.press(.home)
        let note = home.staticTexts["Note to tap"]
        XCTAssertTrue(note.waitForExistence(timeout: 25))
        note.tap()
        sleep(4)
        XCTAssertEqual(app.state, .runningForeground)
        // Not running at all: the tap starts it.
        app.terminate()
        let start = home.staticTexts["Note to start it"]
        XCTAssertTrue(start.waitForExistence(timeout: 45))
        start.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        sleep(4)
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A session's row, scrolled to (Needs You and Bots come first).
    private func row(_ name: String) -> XCUIElement {
        let row = app.staticTexts[name].firstMatch
        _ = app.buttons["filter-all"].waitForExistence(timeout: 20)
        // Clear of the search field, a short way at a time: a swipe can carry it past.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)), to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        // A snapshot, as a row can go for a moment while another machine's sessions come in: asking for its frame then fails the test.
        for _ in 0..<10 where !((try? row.snapshot()).map { $0.frame.maxY < app.frame.height * 0.8 } ?? false) {
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.1)
        }
        return row
    }

    /// Typed, not sent: still there after a look at another session, and after the app was away.
    func testADraftStays() throws {
        try needsDemo("CORRAL_SWIPES")
        app.launch()
        func open(_ name: String) -> XCUIElement {
            row(name).tap()
            let field = app.textViews["Message"]
            XCTAssertTrue(field.waitForExistence(timeout: 15))
            return field
        }
        func back() { app.navigationBars.buttons.firstMatch.tap() }
        let text = "please check the login test again and tell me what is still slow about it, one line for each step"
        var field = open("Dark mode for settings")
        field.tap()
        field.typeText(text)
        back()
        field = open("Release notes 0.4")
        XCTAssertNotEqual(field.value as? String, text)
        back()
        field = open("Dark mode for settings")
        XCTAssertEqual(field.value as? String, text)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        XCTAssertTrue(app.textViews["Message"].waitForExistence(timeout: 20))
        XCTAssertEqual(app.textViews["Message"].value as? String, text)
    }

    /// A session at work opens with its latest messages at once, and scrolling back always shows what came before.
    func testAWorkingSessionOpensWithItsHistory() throws {
        try needsDemo("CORRAL_SWIPES")
        app.launch()
        let spoken = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Step ' OR label BEGINSWITH 'Request '"))
        func numbers() -> [Int] {
            let window = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 100)
            return spoken.allElementsBoundByIndex.filter { $0.exists && $0.frame.intersects(window) }
                .compactMap { Int($0.label.split(whereSeparator: { $0 == " " || $0 == ":" })[1]) }
        }
        let last = app.staticTexts["The profile screen is done. Next is the about screen."]
        for round in 1...3 {
            row("Dark mode for settings").tap()
            Thread.sleep(forTimeInterval: 1.5)
            shot("open-\(round)")
            XCTAssertTrue(last.exists && last.isHittable, "round \(round): the last message isn't there")
            guard round < 3 else { break }
            app.navigationBars.buttons.firstMatch.tap()
            Thread.sleep(forTimeInterval: 0.6)
            shot("back-\(round)")
            XCTAssertTrue(app.staticTexts["Dark mode for settings"].firstMatch.isHittable, "round \(round): its row is blank after going back")
        }
        var earliest = 600, blank: [Int] = []
        for swipe in 1...10 {
            app.swipeDown(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.8)
            let seen = numbers()
            if seen.isEmpty { blank.append(swipe); shot("blank-\(swipe)") }
            earliest = min(earliest, seen.min() ?? earliest)
        }
        shot("history")
        XCTAssertTrue(blank.isEmpty, "nothing on screen after swipes \(blank)")
        XCTAssertLessThan(earliest, 560, "no page before the first one")
    }

    /// The same in the two other places: a session's images and videos, and what a bot sent (Quick Look).
    func testAnImageElsewhereClosesWithASwipe() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        func opensAndCloses(_ tile: XCUIElement, _ what: String) {
            XCTAssertTrue(tile.waitForExistence(timeout: 15), what)
            Thread.sleep(forTimeInterval: 1)
            let place = tile.frame
            tile.tap()
            Thread.sleep(forTimeInterval: 2.5)
            XCTAssertFalse(tile.isHittable, what + " isn't open")
            shot("5-\(what)")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)))
            Thread.sleep(forTimeInterval: 1.5)
            XCTAssertTrue(tile.isHittable, what + " is still open")
            XCTAssertEqual(tile.frame.minY, place.minY, accuracy: 1, what)
        }
        let scout = bot("Scout")
        XCTAssertTrue(scout.waitForExistence(timeout: 20))
        scout.tap()
        opensAndCloses(app.buttons["chatFile-login-after.png"], "bot-image")
        app.navigationBars.buttons.firstMatch.tap()
        row("Dark mode for settings").tap()
        XCTAssertTrue(app.buttons["media"].waitForExistence(timeout: 10))
        app.buttons["media"].tap()
        opensAndCloses(app.buttons["media-settings-dark.png"], "media-image")
        opensAndCloses(app.buttons["media-settings-switch.mp4"], "media-video")
    }

    /// An opened image closes with a swipe down, as Photos does, and the chat is where it was. Zoomed in, a drag only moves it.
    func testAnImageClosesWithASwipe() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        func drag(_ from: CGFloat, _ to: CGFloat, hold: TimeInterval = 0) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to)), withVelocity: .default, thenHoldForDuration: hold)
            Thread.sleep(forTimeInterval: 1)
        }
        row("Dark mode for settings").tap()
        let image = app.buttons.matching(identifier: "chat-image").firstMatch, share = app.buttons["Share"]
        XCTAssertTrue(app.textViews["Message"].waitForExistence(timeout: 15))
        // Somewhere in the middle of the chat: not its end, where it would be put anyway.
        for _ in 0..<6 where !(image.exists && image.isHittable && image.frame.minY > 150) { app.swipeDown(velocity: .slow) }
        Thread.sleep(forTimeInterval: 1.5)
        let place = image.frame
        shot("5-chat-before")
        func open() {
            image.tap()
            XCTAssertTrue(share.waitForExistence(timeout: 10))
            Thread.sleep(forTimeInterval: 1)
        }
        func isBack(_ how: String) {
            XCTAssertTrue(share.waitForNonExistence(timeout: 3), how)
            Thread.sleep(forTimeInterval: 0.5)
            XCTAssertEqual(image.frame.minY, place.minY, accuracy: 1, how)
        }
        open()
        shot("5-image-open")
        drag(0.45, 0.8)
        isBack("swiped down")
        shot("5-chat-after")
        open()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        Thread.sleep(forTimeInterval: 1)
        shot("5-image-zoomed")
        // Past the image's top edge too.
        for _ in 0..<4 { drag(0.3, 0.8) }
        XCTAssertTrue(share.exists, "zoomed in, a drag moves the image")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        Thread.sleep(forTimeInterval: 1)
        drag(0.45, 0.8)
        isBack("swiped down after zooming")
        open()
        app.buttons["Close"].tap()
        isBack("closed")
    }

    /// The way a thumb does it: a short flick, slanted, upwards, or after fingers that hardly pinched.
    func testAnImageClosesHoweverItIsSwiped() throws {
        try needsDemo("CORRAL_LIVE")
        continueAfterFailure = true
        app.launch()
        func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
        func drag(_ from: XCUICoordinate, _ to: XCUICoordinate, _ v: XCUIGestureVelocity) { from.press(forDuration: 0.01, thenDragTo: to, withVelocity: v, thenHoldForDuration: 0) }
        let ways: [(String, () -> Void)] = [
            ("fast down", { self.app.swipeDown(velocity: .fast) }),
            ("short flick down", { drag(at(0.5, 0.5), at(0.5, 0.6), 1500) }),
            ("slanted down", { drag(at(0.4, 0.45), at(0.65, 0.7), .default) }),
            ("shorter flick down", { drag(at(0.5, 0.5), at(0.5, 0.56), 1500) }),
            ("quick flick down", { drag(at(0.5, 0.5), at(0.5, 0.6), 3000) }),
            ("up", { drag(at(0.5, 0.55), at(0.5, 0.25), .default) }),
            ("fast up", { self.app.swipeUp(velocity: .fast) }),
            ("down after a slight pinch", {
                self.app.images["Image"].firstMatch.pinch(withScale: 1.04, velocity: 0.5)
                Thread.sleep(forTimeInterval: 0.6)
                drag(at(0.5, 0.45), at(0.5, 0.8), .default)
            }),
        ]
        let scout = bot("Scout")
        XCTAssertTrue(scout.waitForExistence(timeout: 20))
        func all(_ tile: XCUIElement, _ place: String, _ ways: [(String, () -> Void)]) {
            XCTAssertTrue(tile.waitForExistence(timeout: 15), place)
            let close = app.buttons["Close"]
            for (how, swipe) in ways {
                tile.tap()
                XCTAssertTrue(close.waitForExistence(timeout: 10), "\(place): not open for \(how)")
                Thread.sleep(forTimeInterval: 1)
                swipe()
                let gone = close.waitForNonExistence(timeout: 2.5)
                XCTAssertTrue(gone, "\(place): still open after \(how)")
                if !gone { close.tap() }
                Thread.sleep(forTimeInterval: 0.7)
            }
        }
        scout.tap()
        all(app.buttons["chatFile-login-after.png"], "bot", ways)
        app.navigationBars.buttons.firstMatch.tap()
        row("Dark mode for settings").tap()
        XCTAssertTrue(app.buttons["media"].waitForExistence(timeout: 10))
        app.buttons["media"].tap()
        all(app.buttons["media-settings-dark.png"], "session", Array(ways.dropLast()))
        all(app.buttons["media-settings-switch.mp4"], "video", [ways[0], ways[5]])
    }

    /// Another icon, as iOS confirms it.
    func testAnotherIcon() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 20))
        settings.tap()
        for (name, isDark) in [("Black", true), ("Coral without terminal", false), ("Coral", false)] {
            let icon = app.buttons[name].firstMatch
            XCTAssertTrue(icon.waitForExistence(timeout: 10), name)
            // Left from a run that failed.
            if icon.isSelected { continue }
            icon.tap()
            Thread.sleep(forTimeInterval: 3)
            // No query finds iOS's note: its icon by its color, its button by its place.
            let screen = XCUIScreen.main.screenshot()
            if let dir = env["CORRAL_SHOTS"] {
                try? screen.pngRepresentation.write(to: URL(fileURLWithPath: dir).appendingPathComponent("7-icon-\(name).png"))
            }
            let image = try XCTUnwrap(screen.image.cgImage), side = 8
            let spot = try XCTUnwrap(image.cropping(to: CGRect(x: image.width * 14 / 100, y: image.height * 455 / 1000, width: side, height: side)))
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            context?.draw(spot, in: CGRect(x: 0, y: 0, width: side, height: side))
            XCTAssertEqual(pixels[0] < 90, isDark, "\(name): red is \(pixels[0])")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.577)).tap()
            Thread.sleep(forTimeInterval: 1)
            XCTAssertTrue(icon.isSelected, name)
        }
    }

    /// The filters take every tap: after a chat, Settings, a search, a scroll and the background.
    func testFiltersTakeEveryTap() throws {
        try needsDemo("CORRAL_LIVE")
        continueAfterFailure = true
        app.launch()
        let working = app.buttons["filter-working"], all = app.buttons["filter-all"]
        XCTAssertTrue(working.waitForExistence(timeout: 20))
        func chosen(_ chip: XCUIElement) -> Bool {
            for _ in 0..<10 where !chip.isSelected { Thread.sleep(forTimeInterval: 0.2) }
            return chip.isSelected
        }
        func taps(_ after: String) {
            XCTAssertTrue(working.waitForExistence(timeout: 5), after)
            working.tap()
            XCTAssertTrue(chosen(working), "working after \(after)")
            all.tap()
            XCTAssertTrue(chosen(all), "all after \(after)")
        }
        taps("start")
        app.staticTexts["Fix login redirect"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1.5)
        app.navigationBars.buttons.firstMatch.tap()
        taps("a chat")
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.switches.firstMatch.waitForExistence(timeout: 5))
        app.navigationBars["Settings"].buttons.firstMatch.tap()
        taps("Settings")
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("login")
        Thread.sleep(forTimeInterval: 1)
        for name in ["Cancel", "close", "Close"] where app.buttons[name].firstMatch.isHittable { app.buttons[name].firstMatch.tap(); break }
        taps("a search")
        app.swipeUp()
        app.swipeDown()
        taps("a scroll")
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
        taps("the background")
        // A little scrolled: not under the bar's buttons.
        let at = { (y: CGFloat) in self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: y)) }
        at(0.7).press(forDuration: 0.1, thenDragTo: at(0.643), withVelocity: .slow, thenHoldForDuration: 0.5)
        Thread.sleep(forTimeInterval: 1)
        shot("8-scrolled")
        XCTAssertGreaterThanOrEqual(all.frame.minY, app.buttons["Settings"].frame.maxY, "under the bar's buttons")
        taps("a small scroll")
    }

    /// The demo doesn't require Face ID: the app switcher shows the app as it was.
    func testTheAppSwitcherShowsTheAppWithoutFaceID() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        XCTAssertTrue(bot("Scout").waitForExistence(timeout: 20))
        let screen = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
            .press(forDuration: 0.05, thenDragTo: screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 1)
        Thread.sleep(forTimeInterval: 1.5)
        shot("6-app-switcher")
        XCTAssertFalse(app.images["privacyCover"].exists)
        app.activate()
    }

    /// Pictures, steps, lists and what still waits for the agent; a message shows as soon as it is sent.
    func testAConversationShowsItAll() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        row("Dark mode for settings").tap()
        let waiting = app.descendants(matching: .any).matching(identifier: "waiting")
        XCTAssertTrue(waiting.firstMatch.waitForExistence(timeout: 15))
        XCTAssertEqual(waiting.count, 1)
        Thread.sleep(forTimeInterval: 1.5)
        shot("chat-end")
        app.textViews["Message"].tap()
        app.textViews["Message"].typeText("and the profile screen")
        app.buttons["sendMessage"].tap()
        let both = expectation(for: NSPredicate { _, _ in waiting.count == 2 }, evaluatedWith: app)
        wait(for: [both], timeout: 3)
        app.buttons["hideKeyboard"].tap()
        Thread.sleep(forTimeInterval: 1)
        shot("chat-sent")
        app.swipeDown(velocity: .slow)
        Thread.sleep(forTimeInterval: 1.5)
        let steps = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '5 steps'")).firstMatch
        XCTAssertTrue(steps.waitForExistence(timeout: 5))
        shot("chat-middle")
        steps.tap()
        XCTAssertTrue(app.staticTexts["Run the settings tests"].waitForExistence(timeout: 3))
        Thread.sleep(forTimeInterval: 0.5)
        shot("chat-steps")
        // What comes after makes room.
        XCTAssertGreaterThan(app.buttons.matching(identifier: "chat-image").allElementsBoundByIndex.map(\.frame.minY).max() ?? 0,
                             app.staticTexts["Read settings-dark.png"].frame.maxY)
        app.swipeDown(velocity: .slow)
        Thread.sleep(forTimeInterval: 1.5)
        shot("chat-start")
        app.buttons.matching(identifier: "chat-image").firstMatch.tap()
        XCTAssertTrue(app.buttons["Share"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot("chat-image")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Share"].waitForNonExistence(timeout: 5))
    }

    /// Messages come in all the time: the end is followed, further up nothing moves, and flicks go where they should.
    func testALiveChatHoldsStill() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        row("Dark mode for settings").tap()
        let window = app.windows.firstMatch.frame.insetBy(dx: 0, dy: 110)
        /// What is said on screen, by its number, with its place.
        func seen(_ word: String) -> [Int: CGFloat] {
            var out: [Int: CGFloat] = [:]
            func walk(_ e: XCUIElementSnapshot) {
                let words = e.label.split(whereSeparator: { $0 == " " || $0 == ":" })
                if e.elementType == .staticText, words.count > 1, words[0] == word, let n = Int(words[1]), e.frame.intersects(window) { out[n] = e.frame.minY }
                e.children.forEach(walk)
            }
            // The whole screen at once: asking element by element takes seconds.
            if let all = try? app.snapshot() { walk(all) }
            return out
        }
        func followed(_ when: String) {
            Thread.sleep(forTimeInterval: 2)
            let first = seen("Live").keys.max() ?? 0
            Thread.sleep(forTimeInterval: 3)
            let then = seen("Live").keys.max() ?? 0
            XCTAssertGreaterThan(then, first + 1, "\(when): new messages aren't followed")
        }
        followed("opened")
        for round in 1...2 {
            for _ in 0..<(round * 3) { app.swipeDown(velocity: round == 2 ? .fast : .default) }
            Thread.sleep(forTimeInterval: 2)
            let before = seen("Step").merging(seen("Live")) { a, _ in a }
            XCTAssertFalse(before.isEmpty, "round \(round): blank")
            Thread.sleep(forTimeInterval: 4)
            let after = seen("Step").merging(seen("Live")) { a, _ in a }
            XCTAssertEqual(before, after, "round \(round): what is read moved")
            app.buttons["to-end"].tap()
            followed("back at the end \(round)")
        }
        // A thumb gets there too, while they come in.
        app.swipeDown()
        for _ in 0..<4 { app.swipeUp(velocity: .fast) }
        followed("flicked to the end")
        let field = app.textViews["Message"]
        field.tap()
        followed("with the keyboard")
        shot("live")
    }

    /// A photo from the library is on the machine before it can be sent, and one taken off again doesn't go.
    func testAPhotoGoesAlong() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        row("Dark mode for settings").tap()
        XCTAssertTrue(app.buttons["attach"].waitForExistence(timeout: 15))
        app.buttons["attach"].tap()
        shot("attach-menu")
        app.buttons["Photos and Videos"].tap()
        let photos = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'"))
        XCTAssertTrue(photos.firstMatch.waitForExistence(timeout: 20))
        photos.element(boundBy: 0).tap()
        photos.element(boundBy: 1).tap()
        app.buttons["Add"].firstMatch.tap()
        let send = app.buttons["sendMessage"], remove = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Remove '"))
        XCTAssertTrue(send.waitForExistence(timeout: 20))
        let done = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: send)
        wait(for: [done], timeout: 30)
        XCTAssertEqual(remove.count, 2)
        shot("attached")
        remove.element(boundBy: 0).tap()
        app.textViews["Message"].tap()
        app.textViews["Message"].typeText("which colors are these")
        shot("attached-typed")
        send.tap()
        XCTAssertTrue(send.waitForNonExistence(timeout: 10))
        XCTAssertEqual(remove.count, 0)
    }

    /// Scripted speech (the app never listens in the simulator): text in the field stays, typing doesn't end it.
    func testDictation() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        row("Dark mode for settings").tap()
        let field = app.textViews.firstMatch, mic = app.buttons["dictate"], stop = app.buttons["stopDictation"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Hi.")
        mic.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 5))
        let heard = { (s: String) in self.expectation(for: NSPredicate(format: "value CONTAINS %@", s), evaluatedWith: field) }
        wait(for: [heard("Please check")], timeout: 10)
        shot("dictating")
        wait(for: [heard("Hi. Please check the login page. Then run the tests again.")], timeout: 10)
        field.typeText(" Thanks")
        XCTAssertTrue(stop.exists)
        XCTAssertFalse(app.buttons["sendMessage"].exists)
        stop.tap()
        XCTAssertTrue(app.buttons["sendMessage"].waitForExistence(timeout: 5))
        XCTAssertTrue(mic.exists)
        XCTAssertEqual(field.value as? String, "Hi. Please check the login page. Then run the tests again. Thanks")
        sleep(2)
        shot("dictated")
        // Once more in the same field.
        mic.tap()
        wait(for: [heard("Thanks Please check the login page.")], timeout: 10)
        XCTAssertTrue(stop.exists)
        stop.tap()
        XCTAssertTrue(app.buttons["sendMessage"].waitForExistence(timeout: 5))
    }

    /// The addresses of a machine: one of the user's own that doesn't answer, then the Mac's.
    func testTheConnectionPage() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        func add(_ address: String) {
            app.buttons["Add Address"].tap()
            let field = app.alerts.textFields.firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            field.typeText(address)
            app.alerts.buttons["Save"].tap()
        }
        let options = app.buttons["MacBook Pro options"]
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 20))
        // Clear of the search field, which would take the tap.
        for _ in 0..<6 where !options.waitForExistence(timeout: 2) || options.frame.maxY > app.frame.maxY - 120 { app.swipeUp(velocity: .slow) }
        options.tap()
        if app.buttons["Scan Updated Code"].waitForExistence(timeout: 3) {
            app.buttons["Scan Updated Code"].tap()
            Thread.sleep(forTimeInterval: 2)
            shot("rescan")
            app.swipeDown(velocity: .fast)
            Thread.sleep(forTimeInterval: 1)
            options.tap()
        }
        app.buttons["Connection"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["In use"].firstMatch.waitForExistence(timeout: 15) || app.buttons["Reconnect Now"].exists)
        shot("connection")
        add("me@mac")
        XCTAssertTrue(app.alerts["Not saved"].waitForExistence(timeout: 5))
        app.alerts.buttons["OK"].tap()
        add("corral-nobody.local")
        app.buttons["Reconnect Now"].tap()
        // The next address doesn't wait for one nobody answers at.
        let used = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS '127.0.0.1' AND label CONTAINS 'In use'")).firstMatch
        XCTAssertTrue(used.waitForExistence(timeout: 15))
        shot("connection-own")
        add("192.168.1.20")
        Thread.sleep(forTimeInterval: 1)
        shot("connection-two")
        app.buttons["Done"].tap()
    }

    func testEveryStopShowsOneWholeImage() throws {
        try needsDemo("CORRAL_SWIPES")
        app.launch()
        row("Dark mode for settings").tap()
        XCTAssertTrue(app.buttons["media"].waitForExistence(timeout: 10))
        app.buttons["media"].tap()
        let tiles = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'media-'"))
        XCTAssertTrue(tiles.firstMatch.waitForExistence(timeout: 10))
        let count = tiles.count
        XCTAssertGreaterThan(count, 3)
        tiles.firstMatch.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)

        let window = app.windows.firstMatch.frame
        func drag(from: CGFloat, to: CGFloat, y: CGFloat = 0.5, dy: CGFloat = 0, _ v: XCUIGestureVelocity, hold: TimeInterval = 0) {
            app.coordinate(withNormalizedOffset: CGVector(dx: from, dy: y))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: to, dy: y + dy)), withVelocity: v, thenHoldForDuration: hold)
        }
        var bad: [String] = []
        func check(_ step: String) {
            Thread.sleep(forTimeInterval: 0.7)
            // A video's page has no image.
            if app.navigationBars.staticTexts.allElementsBoundByIndex.contains(where: { $0.label.hasSuffix(".mp4") }) { return }
            let shown = app.images.allElementsBoundByIndex.filter { $0.label.hasSuffix(".png") && $0.frame.intersects(window) && $0.frame.intersection(window).width > 2 }
            let whole = shown.count == 1 && abs(shown[0].frame.midX - window.midX) < 1.5 && shown[0].frame.width <= window.width + 1
            guard !whole else { return }
            bad.append("\(step): " + shown.map { "\($0.label) \($0.frame)" }.joined(separator: ", "))
            let kept = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            kept.lifetime = .keepAlways
            add(kept)
            shot("swipe-\(bad.count)")
        }
        check("open")
        for i in 1..<count { drag(from: 0.85, to: 0.15, .fast); check("next \(i)") }
        for i in 1..<count { drag(from: 0.15, to: 0.85, .fast); check("back \(i)") }
        // Quick ones on top of each other, a slow half one, a diagonal one, past both ends.
        // From the second one: a drag to the right on the first closes the viewer.
        drag(from: 0.85, to: 0.15, .fast); check("second")
        drag(from: 0.9, to: 0.3, .fast); drag(from: 0.9, to: 0.3, .fast); check("quick next")
        drag(from: 0.1, to: 0.7, .fast); drag(from: 0.1, to: 0.7, .fast); check("quick back")
        drag(from: 0.8, to: 0.38, .slow, hold: 0.2); check("half next")
        drag(from: 0.2, to: 0.62, .slow, hold: 0.2); check("half back")
        drag(from: 0.8, to: 0.2, y: 0.4, dy: 0.2, .default); check("diagonal next")
        drag(from: 0.2, to: 0.8, y: 0.6, dy: -0.2, .default); check("diagonal back")
        // Zoomed and back out, then on.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        Thread.sleep(forTimeInterval: 0.6)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).doubleTap()
        check("zoomed out")
        drag(from: 0.85, to: 0.15, .fast); check("next after zoom")
        drag(from: 0.15, to: 0.85, .fast); check("back after zoom")
        XCTAssertTrue(bad.isEmpty, bad.joined(separator: "\n"))
        // It closes with a swipe down on any page, and to the right only on the first.
        let close = app.buttons["Close"]
        func closed() -> Bool { tiles.firstMatch.waitForExistence(timeout: 3) && tiles.firstMatch.isHittable }
        XCTAssertFalse(tiles.firstMatch.isHittable)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
            .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)), withVelocity: .fast, thenHoldForDuration: 0)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(closed(), "a swipe down")
        tiles.firstMatch.tap()
        XCTAssertTrue(close.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1.5)
        drag(from: 0.15, to: 0.85, .fast)
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(closed(), "a swipe to the right on the first")
    }

    /// Someone else's phone: the chats shared with it and nothing of sessions; permissions wait for their owner.
    func testSharedChats() throws {
        try needsDemo("CORRAL_LIVE")
        app.launch()
        XCTAssertTrue(bot("Scout").waitForExistence(timeout: 20) && bot("Harbor").exists)
        XCTAssertFalse(bot("team").exists || app.buttons["newSession"].exists || app.searchFields.firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Your turn"].exists)
        settledShot("shared-list")
        bot("Harbor").tap()
        XCTAssertTrue(app.staticTexts["Waits for Alex to answer"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Allow"].exists || app.buttons["botSession"].exists)
        settledShot("shared-waits")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(bot("Scout").waitForExistence(timeout: 5))
        bot("Scout").tap()
        let field = app.textViews["Message"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("Hello")
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["On it."].firstMatch.waitForExistence(timeout: 12))
        settledShot("shared-chat")
    }

    /// A photo from Photos to a bot, without Corral open: its chat has it afterwards.
    func testAPhotoIsShared() throws {
        try needsDemo("CORRAL_SWIPES")
        let photos = XCUIApplication(bundleIdentifier: "com.apple.mobileslideshow")
        app.launch()
        let scout = bot("Scout")
        XCTAssertTrue(scout.waitForExistence(timeout: 20))
        Thread.sleep(forTimeInterval: 3)
        app.terminate()
        photos.launch()
        for title in ["Continue", "Not Now"] { let b = photos.buttons[title]; if b.waitForExistence(timeout: 3) { b.tap() } }
        let picture = photos.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(picture.waitForExistence(timeout: 15), photos.debugDescription)
        photos.buttons["Select"].firstMatch.tap()
        picture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let share = photos.buttons["Share"].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 5), photos.debugDescription)
        share.tap()
        let corral = photos.cells["Corral Mobile"].firstMatch
        XCTAssertTrue(corral.waitForExistence(timeout: 15), photos.debugDescription)
        corral.tap()
        let send = photos.buttons["shareSend"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 15), photos.debugDescription)
        let row = photos.buttons.containing(NSPredicate(format: "label CONTAINS 'Scout'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        let text = photos.descendants(matching: .any)["shareText"].firstMatch
        text.tap()
        text.typeText("What is this?")
        settledShot("share-sheet")
        send.tap()
        // Closes by itself only once it is sent.
        XCTAssertTrue(text.waitForNonExistence(timeout: 20))
        settledShot("share-sent")
        app.launch()
        XCTAssertTrue(scout.waitForExistence(timeout: 20))
        scout.tap()
        XCTAssertTrue(app.staticTexts["What is this?"].firstMatch.waitForExistence(timeout: 10))
        settledShot("share-chat")
    }

    /// The Mac's bots: their chats, an answer, a permission, a channel's thread.
    func testChatsWithBots() throws {
        try needsDemo("CORRAL_SWIPES")
        app.launch()
        func says(_ text: String) -> Bool { app.staticTexts[text].firstMatch.waitForExistence(timeout: 10) }
        XCTAssertTrue(bot("Scout").waitForExistence(timeout: 20))
        settledShot("bots-list")
        bot("Scout").tap()
        XCTAssertTrue(says("Fixed the login page. Before and after:"))
        let file = app.buttons["chatFile-login-after.png"]
        XCTAssertTrue(file.waitForExistence(timeout: 5))
        settledShot("bots-chat")
        file.tap()
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(file.isHittable)
        settledShot("bots-file")
        app.buttons["Close"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        XCTAssertTrue(file.isHittable)
        let field = app.textViews["Message"]
        field.tap()
        field.typeText("Thanks")
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(says("Thanks") && app.buttons["botStop"].waitForExistence(timeout: 5))
        // All of the last row is above what floats over the end.
        XCTAssertLessThanOrEqual(app.staticTexts["Working…"].firstMatch.frame.maxY, app.buttons["botStop"].frame.minY)
        settledShot("bots-working")
        XCTAssertTrue(says("On it.") && app.buttons["botStop"].waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(bot("Harbor").waitForExistence(timeout: 5))
        bot("Harbor").tap()
        XCTAssertTrue(app.buttons["Allow"].waitForExistence(timeout: 10))
        settledShot("bots-permission")
        app.buttons["Allow"].tap()
        XCTAssertTrue(says("Done, both are gone.") && app.buttons["Allow"].waitForNonExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(bot("team").waitForExistence(timeout: 5))
        bot("team").tap()
        XCTAssertTrue(app.buttons["2 replies"].waitForExistence(timeout: 10))
        settledShot("bots-channel")
        app.buttons["2 replies"].tap()
        XCTAssertTrue(says("Profile it first."))
        settledShot("bots-thread")
    }

    /// Written while the Mac is away, kept while the app is closed, sent once it is back, in order.
    func testWritingWithoutAConnection() throws {
        try needsDemo("CORRAL_LIVE")
        let away = URL(fileURLWithPath: try XCTUnwrap(env["CORRAL_AWAY"])), look = env["CORRAL_SHOT_PREFIX"] ?? ""
        app.launchEnvironment["CORRAL_DEMO_HOME"] = UUID().uuidString
        app.launch()
        let field = app.textViews["Message"], waiting = app.staticTexts.matching(NSPredicate(format: "label == %@", "Not sent yet"))
        /// Below the fold on a small iPhone with large text.
        func scout() -> XCUIElement {
            let row = bot("Scout")
            for _ in 0..<8 where !row.waitForExistence(timeout: 3) || !row.isHittable { app.swipeUp(velocity: .slow) }
            return row
        }
        func write(_ text: String) {
            field.tap()
            field.typeText(text)
            app.buttons["sendMessage"].tap()
        }
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        scout().tap()
        XCTAssertTrue(app.staticTexts["Fixed the login page. Before and after:"].waitForExistence(timeout: 10))
        try Data().write(to: away)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Not connected. Last updated'")).firstMatch.waitForExistence(timeout: 20))
        write("First, is the build still green?")
        write("A typo")
        write("Then tag the release.")
        XCTAssertTrue(waiting.element(boundBy: 2).waitForExistence(timeout: 5))
        settledShot(look + "unsent-message")
        app.staticTexts["A typo"].press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["Delete"].waitForExistence(timeout: 5) && app.buttons["Edit"].exists)
        settledShot(look + "unsent-menu")
        app.buttons["Delete"].tap()
        XCTAssertTrue(app.staticTexts["A typo"].waitForNonExistence(timeout: 5))

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        let row = scout()
        settledShot(look + "unsent-list")
        row.tap()
        XCTAssertTrue(app.staticTexts["Then tag the release."].waitForExistence(timeout: 10))
        settledShot(look + "unsent-after-restart")
        try FileManager.default.removeItem(at: away)
        XCTAssertTrue(app.staticTexts["Fixed the login page. Before and after:"].waitForExistence(timeout: 60))
        XCTAssertTrue(waiting.firstMatch.waitForNonExistence(timeout: 20))
        let first = app.staticTexts["First, is the build still green?"], then = app.staticTexts["Then tag the release."]
        XCTAssertTrue(first.waitForExistence(timeout: 5) && then.exists && first.frame.minY < then.frame.minY)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", "Then tag the release.")).count, 1)
        settledShot(look + "unsent-sent")
    }

    /// Read while the Mac is away, also after a start without it; nothing that needs it can be used.
    func testReadingWithoutAConnection() throws {
        try needsDemo("CORRAL_LIVE")
        let away = URL(fileURLWithPath: try XCTUnwrap(env["CORRAL_AWAY"])), look = env["CORRAL_SHOT_PREFIX"] ?? ""
        app.launchEnvironment["CORRAL_DEMO_HOME"] = UUID().uuidString
        app.launch()
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        // A run before may have left another filter.
        app.buttons["filter-all"].tap()
        // There once the bots are.
        XCTAssertTrue(app.buttons["filter-menu"].waitForExistence(timeout: 20))
        let old = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Not connected. Last updated'")).firstMatch
        func scrollTo(_ e: XCUIElement) -> XCUIElement {
            // Not under the search field either.
            for _ in 0..<25 where !e.waitForExistence(timeout: 1) || !e.isHittable || e.frame.maxY > app.frame.maxY - 110 {
                let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                from.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45)), withVelocity: .slow, thenHoldForDuration: 0.1)
            }
            return e
        }
        func back() { app.navigationBars.buttons.firstMatch.tap() }
        let said = app.staticTexts["Fixed the login page. Before and after:"], session = "Dark mode for settings"
        let bubbles = app.scrollViews["messages"].staticTexts
        scrollTo(bot("Scout")).tap()
        XCTAssertTrue(said.waitForExistence(timeout: 10))
        back()
        scrollTo(app.staticTexts[session]).tap()
        XCTAssertTrue(bubbles.firstMatch.waitForExistence(timeout: 10))
        back()
        Thread.sleep(forTimeInterval: 1)
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        try Data().write(to: away)
        app.terminate()

        app.launch()
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        XCTAssertTrue(scrollTo(bot("Scout")).exists && scrollTo(old).exists)
        settledShot(look + "offline-list")
        let dark = scrollTo(app.staticTexts[session])
        settledShot(look + "offline-sessions")
        dark.tap()
        XCTAssertTrue(bubbles.firstMatch.waitForExistence(timeout: 10) && old.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["You can write and answer here once MacBook Pro is connected."].waitForExistence(timeout: 30))
        XCTAssertFalse(app.textViews["Message"].exists || app.staticTexts["Working…"].exists)
        settledShot(look + "offline-session")
        back()
        for _ in 0..<5 { app.collectionViews.firstMatch.swipeDown() }
        scrollTo(bot("Scout")).tap()
        XCTAssertTrue(said.waitForExistence(timeout: 10) && old.exists)
        settledShot(look + "offline-chat")

        // Face ID that doesn't pass shows none of it.
        app.terminate()
        app.launchEnvironment["CORRAL_DEMO_LOCKED"] = away.path
        app.launch()
        XCTAssertTrue(app.buttons["Unlock"].waitForExistence(timeout: 10))
        XCTAssertFalse(bot("Scout").exists || app.staticTexts[session].exists)
        settledShot(look + "offline-locked")
        try FileManager.default.removeItem(at: away)
    }

    /// Corral closed on a Mac that is connected: its bots stay, and what is written waits for it.
    func testBotsStayWhileCorralIsClosed() throws {
        try needsDemo("CORRAL_LIVE")
        let closed = URL(fileURLWithPath: try XCTUnwrap(env["CORRAL_CLOSED"])), look = env["CORRAL_SHOT_PREFIX"] ?? ""
        app.launchEnvironment["CORRAL_DEMO_HOME"] = UUID().uuidString
        app.launch()
        let said = app.staticTexts["Fixed the login page. Before and after:"], waiting = app.staticTexts["Not sent yet"]
        let why = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Corral isn’t open on MacBook Pro. Last updated'")).firstMatch
        func scout() -> XCUIElement {
            let row = bot("Scout")
            for _ in 0..<8 where !row.waitForExistence(timeout: 3) || !row.isHittable { app.swipeUp(velocity: .slow) }
            return row
        }
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        app.buttons["filter-all"].tap()
        scout().tap()
        XCTAssertTrue(said.waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        try Data().write(to: closed)
        // Left and started again, to hear of it at once.
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        // First, as the reason may be below the fold too.
        let row = scout()
        XCTAssertTrue(why.waitForExistence(timeout: 20) && row.exists)
        settledShot(look + "closed-list")
        row.tap()
        XCTAssertTrue(said.waitForExistence(timeout: 10) && why.exists)
        app.textViews["Message"].tap()
        app.textViews["Message"].typeText("Is the build still green?")
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        settledShot(look + "closed-chat")
        try FileManager.default.removeItem(at: closed)
        XCTAssertTrue(why.waitForNonExistence(timeout: 70) && waiting.waitForNonExistence(timeout: 30))
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == 'Is the build still green?'")).count, 1)
    }

    /// Face ID comes before what was open above the list too, and it is still open after.
    func testTheLockIsAboveWhatIsOpen() throws {
        try needsDemo("CORRAL_LIVE")
        let look = env["CORRAL_SHOT_PREFIX"] ?? "", refuse = FileManager.default.temporaryDirectory.appending(path: "no-face-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: refuse) }
        app.launchEnvironment["CORRAL_DEMO_LOCKED"] = refuse.path
        app.launch()
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        app.buttons["filter-all"].tap()
        let unlock = app.buttons["Unlock"], screen = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func switcher() {
            screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
                .press(forDuration: 0.05, thenDragTo: screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 1)
        }
        func locks(_ what: XCUIElement, _ name: String) throws {
            XCTAssertTrue(what.waitForExistence(timeout: 15), name)
            settledShot(look + "lock-\(name)-open")
            try Data().write(to: refuse)
            // Still running, in the app switcher.
            switcher()
            settledShot(look + "lock-\(name)-switcher")
            app.activate()
            XCTAssertTrue(what.waitForExistence(timeout: 5), name + " after the app switcher")
            XCUIDevice.shared.press(.home)
            Thread.sleep(forTimeInterval: 2)
            switcher()
            settledShot(look + "lock-\(name)-left")
            app.activate()
            XCTAssertTrue(unlock.waitForExistence(timeout: 10), name)
            // Nor for VoiceOver.
            XCTAssertFalse(what.exists || app.keyboards.firstMatch.exists || app.buttons["filter-all"].exists, name)
            settledShot(look + "lock-\(name)")
            unlock.tap()
            XCTAssertFalse(unlock.waitForNonExistence(timeout: 2), name)
            try FileManager.default.removeItem(at: refuse)
            unlock.tap()
            XCTAssertTrue(unlock.waitForNonExistence(timeout: 10) && what.waitForExistence(timeout: 5) && what.isHittable, name)
        }
        app.buttons["Settings"].tap()
        try locks(app.navigationBars["Settings"], "settings")
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.buttons["newSession"].waitForExistence(timeout: 5))

        let row = bot("Scout")
        for _ in 0..<8 where !row.waitForExistence(timeout: 3) || !row.isHittable { app.swipeUp(velocity: .slow) }
        row.tap()
        let field = app.textViews["Message"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("A secret")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        try locks(field, "keyboard")
        XCTAssertEqual(field.value as? String, "A secret")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        let image = app.buttons.matching(NSPredicate(format: "label CONTAINS 'login-before'")).firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        image.tap()
        try locks(app.buttons["Share"], "image")
    }

    func testTheListNarrowsToAState() throws {
        try needsDemo("CORRAL_SWIPES")
        app.launch()
        /// Every state in view without scrolling.
        func fits() {
            let end = app.buttons["filter-menu"].frame.minX
            for id in ["all", "needsYou", "working", "done", "idle"] { XCTAssertLessThanOrEqual(app.buttons["filter-" + id].frame.maxX, end, id) }
        }
        let working = app.buttons["filter-working"], login = app.staticTexts["Fix login redirect"], dark = app.staticTexts["Dark mode for settings"]
        XCTAssertTrue(working.waitForExistence(timeout: 20) && login.waitForExistence(timeout: 10))
        settledShot("list-all")
        working.tap()
        // What needs the user stays in every state.
        let notes = app.staticTexts["Release notes 0.4"]
        XCTAssertTrue(notes.waitForNonExistence(timeout: 5) && dark.exists && login.exists)
        fits()
        settledShot("list-working")
        // A second state adds to it, a second tap takes one away.
        let needsYou = app.buttons["filter-needsYou"], all = app.buttons["filter-all"]
        needsYou.tap()
        XCTAssertTrue(login.waitForExistence(timeout: 5) && dark.exists && working.isSelected && needsYou.isSelected && !all.isSelected)
        settledShot("list-two")
        // The next start shows the same.
        app.terminate()
        app.launch()
        XCTAssertTrue(login.waitForExistence(timeout: 20) && working.isSelected && needsYou.isSelected && !all.isSelected)
        working.tap()
        XCTAssertTrue(dark.waitForNonExistence(timeout: 5) && login.exists)
        all.tap()
        XCTAssertTrue(bot("Scout").waitForExistence(timeout: 5) && login.exists && all.isSelected && !needsYou.isSelected)
        let menu = app.buttons["filter-menu"], scout = bot("Scout")
        fits()
        menu.tap()
        let bots = app.buttons["Show Bots"]
        XCTAssertTrue(bots.waitForExistence(timeout: 5))
        settledShot("list-menu")
        bots.tap()
        XCTAssertTrue(scout.waitForNonExistence(timeout: 5))
        menu.tap()
        bots.tap()
        XCTAssertTrue(scout.waitForExistence(timeout: 5))
    }
}
