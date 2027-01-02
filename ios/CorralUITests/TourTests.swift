import XCTest

/// The screenshot tour (scripts/ios-demo.sh): demo machines from the environment, a PNG per stop into
/// CORRAL_SHOTS. Skipped without them.
final class TourTests: XCTestCase {
    let env = ProcessInfo.processInfo.environment
    var shots = ""
    var prefix = ""
    var app: XCUIApplication!

    override func setUpWithError() throws {
        guard let dir = env["CORRAL_SHOTS"], let key = env["CORRAL_DEMO_KEY"], let pairing = env["CORRAL_DEMO_PAIRING"] else {
            throw XCTSkip("no demo environment")
        }
        shots = dir
        prefix = env["CORRAL_SHOT_PREFIX"] ?? ""
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["CORRAL_DEMO_KEY"] = key
        app.launchEnvironment["CORRAL_DEMO_PAIRING"] = pairing
    }

    /// Lists only make what's on screen: scroll until it is.
    func find(_ text: String, timeout: TimeInterval = 20) -> XCUIElement {
        let e = app.staticTexts[text]
        let end = Date().addingTimeInterval(timeout)
        while !e.exists, Date() < end {
            if e.waitForExistence(timeout: 1) { break }
            app.swipeUp()
        }
        return e
    }

    func shot(_ name: String) {
        // Let transitions settle.
        Thread.sleep(forTimeInterval: 0.8)
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: URL(fileURLWithPath: shots).appendingPathComponent("\(prefix)\(name).png"))
    }

    func testWelcomeAndPairing() throws {
        app.launchEnvironment["CORRAL_DEMO_PAIRING"] = ""
        app.launch()
        XCTAssertTrue(app.buttons["Pair with a Mac"].waitForExistence(timeout: 10))
        shot("01-welcome")
        app.buttons["Pair with a Mac"].tap()
        XCTAssertTrue(app.staticTexts["What’s your name?"].waitForExistence(timeout: 10))
        shot("pair-name")
        app.buttons["Skip"].tap()
        XCTAssertTrue(app.staticTexts["Show this to your Mac"].waitForExistence(timeout: 10))
        shot("02-pair-code")
        app.buttons["Next"].tap()
        XCTAssertTrue(app.staticTexts["Compare the words"].waitForExistence(timeout: 5))
        shot("03-pair-words")
        app.buttons["They Match"].tap()
        XCTAssertTrue(app.staticTexts["Scan your Mac’s code"].waitForExistence(timeout: 5))
        shot("04-pair-scan")
    }

    func testSessions() throws {
        app.launch()
        // A run before may have left another filter.
        XCTAssertTrue(app.buttons["filter-all"].waitForExistence(timeout: 20))
        app.buttons["filter-all"].tap()
        let login = app.staticTexts["Fix login redirect"]
        XCTAssertTrue(login.waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Build Server"].waitForExistence(timeout: 20) || find("Nightly benchmarks").exists)
        app.swipeDown()
        shot("05-home")

        login.tap()
        XCTAssertTrue(app.staticTexts["Permission needed"].waitForExistence(timeout: 10))
        shot("06-permission")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        // Below the bots: not made until it is scrolled to.
        let dark = find("Dark mode for settings")
        XCTAssertTrue(dark.exists)
        dark.tap()
        let field = app.textViews.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        shot("07-session")
        // The mic and Send once typed.
        // By identifier: the keyboard has a Dictate key of its own.
        XCTAssertTrue(app.buttons["dictate"].exists)
        field.tap()
        field.typeText("Also check the onboarding screens")
        XCTAssertTrue(app.buttons["Send"].waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["dictate"].exists)
        shot("08-typing")

        // What the agent made in the session's folder.
        let media = app.buttons["media"]
        XCTAssertTrue(media.waitForExistence(timeout: 10))
        media.tap()
        let image = app.buttons["media-settings-dark.png"]
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)
        shot("09-media")
        image.tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        shot("10-media-viewer")
        app.buttons["Close"].tap()
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        app.buttons["Done"].tap()
        app.navigationBars.buttons.element(boundBy: 0).tap()

        let bench = find("Nightly benchmarks")
        XCTAssertTrue(bench.exists)
        bench.tap()
        Thread.sleep(forTimeInterval: 1)
        shot("11-server-session")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.swipeDown()
        XCTAssertTrue(app.buttons["Allow"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["Allow"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
        shot("12-after-allow")
    }
}
