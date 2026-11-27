import XCTest

// Spec 037 Stage 1 end-to-end tests, simulator only (Behavior 10). The UI-test app feeds Tier 1
// public clips instead of the microphone and returns to TaipoTestHost. Assertions use the host's
// text length only, never recognized text. No screenshots or attachments (Owner decision J): the
// scheme turns automatic capture off and scripts/ios/check-xcresult-attachments.sh checks the result.
// Tests run in name order: Full Access off first.
final class TaipoUITests: XCTestCase {
    static let appID = "com.unknowntpo.taipo.ios.uitest"
    static let hostID = "com.unknowntpo.taipo.ios.testhost"

    override func setUp() { continueAfterFailure = false }

    // MARK: - Helpers

    func wait(_ element: XCUIElement, _ predicate: String, _ timeout: TimeInterval) -> Bool {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: predicate), object: element)
        return XCTWaiter().wait(for: [expectation], timeout: timeout) == .completed
    }

    func label(_ app: XCUIApplication, containing text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Settings → General → Keyboard → Keyboards: adds Taipo once and sets Full Access.
    func ensureKeyboard(fullAccess: Bool) {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()
        for name in ["General", "Keyboard"] {
            let cell = settings.staticTexts[name].firstMatch
            XCTAssertTrue(cell.waitForExistence(timeout: 10), "Settings: \(name) missing")
            cell.tap()
        }
        let keyboards = settings.cells["KEYBOARDS"].firstMatch.exists ? settings.cells["KEYBOARDS"].firstMatch
            : settings.staticTexts["Keyboards"].firstMatch
        XCTAssertTrue(keyboards.waitForExistence(timeout: 10), "Settings: Keyboards missing")
        keyboards.tap()
        var taipo = label(settings, containing: "Taipo")
        if !taipo.waitForExistence(timeout: 3) {
            let addButton = label(settings, containing: "Add New Keyboard")
            XCTAssertTrue(addButton.waitForExistence(timeout: 5), "Settings: Add New Keyboard missing")
            addButton.tap()
            let entry = label(settings, containing: "Taipo")
            var found = entry.waitForExistence(timeout: 10)
            for _ in 0..<8 where !found || !entry.isHittable {
                settings.swipeUp()
                found = entry.waitForExistence(timeout: 2)
            }
            XCTAssertTrue(found, "Settings: Taipo not offered")
            entry.tap()
            taipo = label(settings, containing: "Taipo")
            XCTAssertTrue(taipo.waitForExistence(timeout: 10))
        }
        taipo.tap()
        let toggle = settings.switches.firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "Settings: Full Access switch missing")
        if (toggle.value as? String == "1") != fullAccess {
            toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
            let allow = settings.alerts.buttons["Allow"]
            if allow.waitForExistence(timeout: 5) { allow.tap() }
        }
        XCTAssertEqual(settings.switches.firstMatch.value as? String, fullAccess ? "1" : "0", "Full Access not set")
        settings.terminate()
    }

    /// Taps 🌐 until the Taipo voice key shows.
    func switchToTaipo(_ app: XCUIApplication) -> Bool {
        for _ in 0..<12 {
            if app.buttons["voiceKey"].waitForExistence(timeout: 4) { return true }
            let globe = app.buttons["Next keyboard"]
            guard globe.exists else { return false }
            globe.tap()
        }
        return false
    }

    func openHost() -> XCUIApplication {
        let host = XCUIApplication(bundleIdentifier: Self.hostID)
        host.terminate()
        host.launch()
        host.buttons["hostClear"].tap()
        let field = host.descendants(matching: .any)["hostField"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        let shown = switchToTaipo(host)
        XCTAssertTrue(shown, "Taipo keyboard not shown in the host")
        return host
    }

    func hostLength(_ host: XCUIApplication) -> Int {
        Int(host.staticTexts["hostLen"].label.replacingOccurrences(of: "len ", with: "")) ?? -1
    }

    func launchApp(s2: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        app.launch()
        let toggle = app.switches["s2Toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        if (toggle.value as? String == "1") != s2 { toggle.switches.firstMatch.tap() }
        XCTAssertEqual(app.switches["s2Toggle"].value as? String, s2 ? "1" : "0")
        return app
    }

    /// Waits until the host shows more than `old` characters, then checks the count stays put (one insert).
    func expectInsertedOnce(_ host: XCUIApplication, after old: Int, _ what: String) {
        XCTAssertTrue(wait(host.staticTexts["hostLen"], "label != 'len \(old)'", 30), "\(what): nothing inserted")
        let length = hostLength(host)
        XCTAssertGreaterThan(length, old, "\(what): text got shorter")
        sleep(3)
        XCTAssertEqual(hostLength(host), length, "\(what): inserted more than once")
    }

    // MARK: - Tests

    /// IV36: j i 3, tap 我, without Full Access (the 330 pt height keeps the candidate bar on screen).
    func test1_TypingWithoutFullAccess() throws {
        ensureKeyboard(fullAccess: false)
        let host = openHost()
        for key in ["j", "i", "3"] {
            let button = host.buttons["key-\(key)"]
            XCTAssertTrue(button.waitForExistence(timeout: 3), "key \(key) missing")
            button.tap()
        }
        let candidate = host.buttons["我"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 3), "candidate 我 not shown")
        candidate.tap()
        let field = host.descendants(matching: .any)["hostField"].firstMatch
        XCTAssertTrue(wait(field, "value == '我'", 5), "field is not 我")
    }

    /// IV2: the voice key without Full Access explains and opens nothing.
    func test2_VoiceKeyWithoutFullAccess() throws {
        let app = XCUIApplication()
        app.terminate()
        let host = openHost()
        host.buttons["voiceKey"].tap()
        XCTAssertTrue(label(host, containing: "完整取用").waitForExistence(timeout: 5), "no Full Access explanation")
        sleep(2)
        XCTAssertNotEqual(app.state, .runningForeground, "the app opened without Full Access")
    }

    /// IV32: S1 — voice key opens the app, stop returns to the host, the result is inserted once.
    func test3_S1RoundTrip() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(s2: false)
        let host = openHost()
        host.buttons["voiceKey"].tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app did not open")
        let stop = app.buttons["stopButton"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "not recording")
        stop.tap()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 30), "no auto return to the host")
        expectInsertedOnce(host, after: 0, "S1")
    }

    /// IV7, IV33: S2 switch on — the first voice key jumps and returns; later ones only signal.
    func test4_S2Session() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(s2: true)
        let host = openHost()
        let voice = host.buttons["voiceKey"]
        voice.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "first voice key did not open the app")
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 20), "no auto return after the session started")
        XCTAssertTrue(label(host, containing: "錄音中").waitForExistence(timeout: 10), "recording not shown after return")
        voice.tap()
        expectInsertedOnce(host, after: 0, "S2 segment 1")
        let first = hostLength(host)

        voice.tap()
        XCTAssertTrue(label(host, containing: "錄音中").waitForExistence(timeout: 10), "second start not shown")
        for _ in 0..<4 {
            XCTAssertNotEqual(app.state, .runningForeground, "the second voice key opened the app")
            usleep(500_000)
        }
        voice.tap()
        expectInsertedOnce(host, after: first, "S2 segment 2")

        app.activate()
        let end = app.buttons["endSession"]
        XCTAssertTrue(end.waitForExistence(timeout: 10))
        end.tap()
        let toggle = app.switches["s2Toggle"]
        if toggle.value as? String == "1" { toggle.switches.firstMatch.tap() }
    }

    /// IV42: leftover `recording` with a dead heartbeat shows 語音中斷; the voice key starts a new session.
    func test5_LeftoverStateCleared() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(s2: false)
        let stale = app.buttons["writeStaleState"]
        // The Form loads rows lazily; the test section is below the screen.
        for _ in 0..<6 where !stale.waitForExistence(timeout: 2) || !stale.isHittable { app.swipeUp() }
        XCTAssertTrue(stale.exists, "writeStaleState missing")
        stale.tap()
        // Scroll back up: the stop button is the top row and the Form does not load rows off screen.
        for _ in 0..<3 { app.swipeDown() }
        let host = openHost()
        XCTAssertTrue(label(host, containing: "語音中斷").waitForExistence(timeout: 5), "stale recording not cleared")
        host.buttons["voiceKey"].tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "a new session did not start")
        let stop = app.buttons["stopButton"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        stop.tap()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 30))
        expectInsertedOnce(host, after: 0, "after leftover state")
    }

    /// IV53 (OD17): S1 recording, the user goes back without pressing stop; the voice key is 停, stops
    /// the background recording, nothing jumps, and the result is inserted once.
    func test6_KeyboardStopsLiveS1() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(s2: false)
        let host = openHost()
        host.buttons["voiceKey"].tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app did not open")
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 10), "not recording")
        host.activate()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 10))
        let stopKey = host.buttons["voiceKey"]
        XCTAssertTrue(stopKey.waitForExistence(timeout: 10))
        XCTAssertTrue(wait(stopKey, "label CONTAINS '停'", 10), "the voice key is not 停 while recording")
        stopKey.tap()
        expectInsertedOnce(host, after: 0, "keyboard stop")
        XCTAssertNotEqual(app.state, .runningForeground, "the app jumped")
        XCTAssertEqual(host.state, .runningForeground)
    }
}
