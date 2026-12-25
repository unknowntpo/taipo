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
        // By identifier: in iOS 18 the title of this page is "Keyboards" too. iOS 18 has it on the text of the row, iOS 26 on the row.
        let keyboards = settings.descendants(matching: .any)["KEYBOARDS"].firstMatch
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

    /// The voice key by its VoiceOver label: SwiftUI gives the buttons on the candidate rail the rail's
    /// identifier, so `voiceKey` is only there while the voice panel shows.
    func voiceKey(_ app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == 'voiceKey' OR label IN {'語音輸入', '停止語音輸入'}")).firstMatch
    }

    /// Taps 🌐 until the Taipo voice key shows.
    func switchToTaipo(_ app: XCUIApplication) -> Bool {
        for _ in 0..<12 {
            if voiceKey(app).waitForExistence(timeout: 4) { return true }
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

    /// Every start sets 「跨 App 語音待命」, so a test that fails leaves nothing behind for the next one.
    /// `standby: false` is S1: one recording without a standby. `textSize` is a `UIContentSizeCategory` name.
    func launchApp(standby: Bool = true, noModel: Bool = false, modelFiles: Bool = false, waitingResult: Bool = false, staysInTheApp: Bool = false,
                   textSize: String? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        app.terminate()
        if staysInTheApp { app.launchEnvironment["TAIPO_UITEST_NO_RETURN"] = "1" }
        if !standby { app.launchEnvironment["TAIPO_UITEST_NO_STANDBY"] = "1" }
        if modelFiles { app.launchEnvironment["TAIPO_UITEST_MODEL_FILES"] = "1" }
        if waitingResult { app.launchEnvironment["TAIPO_UITEST_WAITING_RESULT"] = "1" }
        if noModel { app.launchEnvironment["TAIPO_UITEST_NO_MODEL"] = "1" }
        if let textSize { app.launchArguments += ["-UIPreferredContentSizeCategoryName", textSize] }
        app.launch()
        return app
    }

    private func setStandby(_ app: XCUIApplication, on: Bool) {
        openRow(app, "settings-voice", shows: "s2Toggle")
        let toggle = app.switches["s2Toggle"].firstMatch
        if (toggle.value as? String == "1") != on {
            let knob = toggle.switches.firstMatch
            if knob.exists { knob.tap() } else { toggle.tap() }
        }
        XCTAssertEqual(toggle.value as? String, on ? "1" : "0", "the standby switch did not change")
        app.navigationBars.buttons.firstMatch.tap()
    }

    /// Waits until the host shows more than `old` characters, then checks the count stays put (one insert).
    func expectInsertedOnce(_ host: XCUIApplication, after old: Int, _ what: String) {
        XCTAssertTrue(wait(host.staticTexts["hostLen"], "label != 'len \(old)'", 30), "\(what): nothing inserted")
        let length = hostLength(host)
        XCTAssertGreaterThan(length, old, "\(what): text got shorter")
        sleep(3)
        XCTAssertEqual(hostLength(host), length, "\(what): inserted more than once")
    }

    /// Spec 037 OD20: the recording did not end with 「完成」 on the keyboard, so the text waits: nothing goes in for 3 s, and
    /// the button, found by what VoiceOver says, can be tapped. Then the text goes in once and the button is gone.
    func expectOnlyByButton(_ host: XCUIApplication, _ what: String) {
        let button = host.buttons["插入語音結果"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 30), "\(what): no button")
        sleep(3)
        XCTAssertEqual(hostLength(host), 0, "\(what): inserted without a tap")
        XCTAssertTrue(button.isHittable, "\(what): the button is covered")
        button.tap()
        expectInsertedOnce(host, after: 0, what)
        XCTAssertFalse(button.exists, "\(what): the button stayed")
    }

    // MARK: - Tests

    /// IV36: j i 3, tap 我 (VoiceOver: 確認「我」), without Full Access (the 330 pt height keeps the candidate bar on screen).
    func test1_TypingWithoutFullAccess() throws {
        ensureKeyboard(fullAccess: false)
        let host = openHost()
        for key in ["j", "i", "3"] {
            let button = host.buttons["key-\(key)"]
            XCTAssertTrue(button.waitForExistence(timeout: 3), "key \(key) missing")
            button.tap()
        }
        let candidate = host.buttons["確認「我」"]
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
        voiceKey(host).tap()
        XCTAssertTrue(label(host, containing: "完整取用").waitForExistence(timeout: 5), "no Full Access explanation")
        sleep(2)
        XCTAssertNotEqual(app.state, .runningForeground, "the app opened without Full Access")
    }

    /// IV32: S1 — voice key opens the app, stop returns to the host, and the button there
    /// inserts the result once.
    func test3_S1RoundTrip() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp()
        setStandby(app, on: false)  // with the real switch
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app did not open")
        let stop = app.buttons["stopButton"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "not recording")
        stop.tap()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 30), "no auto return to the host")
        expectOnlyByButton(host, "S1")
    }

    /// IV42: leftover `recording` with a dead heartbeat shows 語音中斷; the voice key starts a new session.
    func test5_LeftoverStateCleared() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(standby: false)
        // Spec 066: the test section is on the developer page, the last row of the home page.
        let developer = app.descendants(matching: .any)["settings-developer"].firstMatch
        for _ in 0..<4 where !developer.waitForExistence(timeout: 2) || !developer.isHittable { app.swipeUp() }
        XCTAssertTrue(developer.exists, "developer row missing")
        developer.tap()
        let stale = app.buttons["writeStaleState"]
        // The Form loads rows lazily; the test section is below the screen.
        for _ in 0..<6 where !stale.waitForExistence(timeout: 2) || !stale.isHittable { app.swipeUp() }
        XCTAssertTrue(stale.exists, "writeStaleState missing")
        stale.tap()
        let host = openHost()
        XCTAssertTrue(label(host, containing: "語音中斷").waitForExistence(timeout: 5), "stale recording not cleared")
        voiceKey(host).tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "a new session did not start")
        let stop = app.buttons["stopButton"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        stop.tap()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 30))
        expectOnlyByButton(host, "after leftover state")
    }

    /// IV53 (OD17): S1 recording, the user goes back without pressing stop; the finish button stops
    /// the background recording, nothing jumps, and the result is inserted once.
    func test6_KeyboardStopsLiveS1() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(standby: false)
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app did not open")
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 10), "not recording")
        host.activate()
        XCTAssertTrue(host.wait(for: .runningForeground, timeout: 10))
        let stopKey = voiceKey(host)
        XCTAssertTrue(stopKey.waitForExistence(timeout: 10))
        XCTAssertTrue(wait(stopKey, "label == '完成語音並輸入'", 10), "the recording finish action is missing")
        stopKey.tap()
        expectInsertedOnce(host, after: 0, "keyboard stop")
        XCTAssertNotEqual(app.state, .runningForeground, "the app jumped")
        XCTAssertEqual(host.state, .runningForeground)
    }

    /// Opens the keyboard's voice link as the system does; `app.open(_:)` would start the app again and
    /// lose the page. A standby start may jump to the host first.
    private func startVoice(_ app: XCUIApplication, session: String) throws {
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: "taipo://voice/start?session=\(session)")))
        let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"].firstMatch
        if open.waitForExistence(timeout: 5) { open.tap() }
        _ = XCUIApplication(bundleIdentifier: Self.hostID).wait(for: .runningForeground, timeout: 5)
        app.activate()
    }

    /// 「結束語音待命」 leads to the settings by itself: there is no session to go back to (IV67).
    private func endStandby(_ app: XCUIApplication) {
        XCTAssertTrue(app.buttons["endSession"].waitForExistence(timeout: 10))
        app.buttons["endSession"].tap()
        XCTAssertTrue(app.buttons["endSession"].waitForNonExistence(timeout: 10), "the standby did not end")
        XCTAssertTrue(app.buttons["voiceShowSettings"].waitForNonExistence(timeout: 5), "the voice screen stayed")
        XCTAssertFalse(app.buttons["voiceBackToSession"].exists, "a way back to a session that ended")
    }

    /// The length of a field and whether it starts or ends with the typed text; never its text.
    private func describe(_ field: XCUIElement, _ step: String, typed: String) -> String {
        let text = field.value as? String ?? ""
        return "\(step): \(text.count)\(text.hasPrefix(typed) ? ", starts with it" : "")\(text.hasSuffix(typed) ? ", ends with it" : "")"
    }

    /// A tap into the first line, `x` points from the left edge of the text.
    private func tapText(_ field: XCUIElement, x: CGFloat) {
        field.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x + 5, dy: 18)).tap()
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)[id].firstMatch
    }

    private func openRow(_ app: XCUIApplication, _ id: String, shows inner: String) {
        XCTAssertTrue(element(app, id).waitForExistence(timeout: 10), "\(id) missing")
        element(app, id).tap()
        XCTAssertTrue(element(app, inner).waitForExistence(timeout: 10), "\(id) did not open")
    }

    private func openTouchTest(_ app: XCUIApplication) {
        openRow(app, "settings-slip", shows: "openTouchProfilingSandboxButton")
        element(app, "openTouchProfilingSandboxButton").tap()
        XCTAssertTrue(element(app, "profilingDoneButton").waitForExistence(timeout: 10), "no touch test")
    }

    /// 「停止」 and 「取消」 take a tap: they are on screen and nothing is over them.
    private func expectRecordingControls(_ app: XCUIApplication, _ what: String) {
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 10), "\(what): not recording")
        XCTAssertTrue(wait(app.buttons["stopButton"], "isHittable == true", 5), "\(what): 停止 is covered")
        XCTAssertTrue(app.buttons["cancelButton"].isHittable, "\(what): 取消 is covered")
        XCTAssertFalse(element(app, "profilingDoneButton").exists, "\(what): the touch test is still open")
    }

    /// Spec 066 HP3: the voice screen covers a pushed settings page, and the settings are home below it.
    func test7_VoiceScreenCoversAPushedPage() throws {
        let app = launchApp()
        let row = app.descendants(matching: .any)["settings-look"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let pushed = app.descendants(matching: .any)["homingHapticsToggle"].firstMatch
        XCTAssertTrue(pushed.waitForExistence(timeout: 10))
        try startVoice(app, session: "hp3-look")
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 10), "the voice screen is hidden by the pushed page")
        XCTAssertFalse(pushed.exists)
        for id in ["stopButton", "cancelButton"] {
            let size = app.buttons[id].frame.size
            XCTAssertGreaterThanOrEqual(size.height, 43.9, "\(id) \(size)")
            XCTAssertGreaterThanOrEqual(size.width, 43.9, "\(id) \(size)")
        }
        XCTAssertFalse(app.buttons["endSession"].exists)
        XCTAssertFalse(app.buttons["voiceShowSettings"].exists)
        let stop = app.buttons["stopButton"].frame, cancel = app.buttons["cancelButton"].frame
        XCTAssertEqual(cancel.width, 129, accuracy: 0.5)
        XCTAssertEqual(stop.width, 129, accuracy: 0.5)
        XCTAssertEqual(stop.minX - cancel.maxX, 10, accuracy: 0.5)
        app.buttons["cancelButton"].tap()
        XCTAssertTrue(app.buttons["endSession"].waitForExistence(timeout: 5))
        // HP19: standby capsules are apart and the hint stays below them.
        let end = app.buttons["endSession"].frame, show = app.buttons["voiceShowSettings"].frame
        XCTAssertGreaterThanOrEqual(show.minY - end.maxY, 8, "\(end) \(show)")
        XCTAssertGreaterThanOrEqual(element(app, "manualReturn").frame.minY - show.maxY, 40, "the hint is next to the button")
        app.buttons["voiceShowSettings"].tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the settings are not on the home page")
        app.buttons["voiceBackToSession"].tap()
        endStandby(app)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "no settings after the session")
    }

    /// Spec 066 HP3: 「試打」 and its text are still there after a voice session.
    func test8_TryOutKeepsItsPageAndText() throws {
        let app = launchApp()
        let row = app.descendants(matching: .any)["settings-tryOut"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let field = app.textViews["tryField"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("abc")
        let typed = field.value as? String
        XCTAssertFalse(typed?.isEmpty ?? true)
        try startVoice(app, session: "hp3-try")
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 10), "the voice screen is hidden by 「試打」")
        app.buttons["cancelButton"].tap()
        endStandby(app)
        XCTAssertTrue(field.waitForExistence(timeout: 10), "「試打」 was left")
        XCTAssertEqual(field.value as? String, typed)
    }

    /// Spec 066 HP13: the touch test is full screen; a recording started by the link closes it.
    func test9a_LinkClosesTheTouchTest() throws {
        let app = launchApp()
        openTouchTest(app)
        try startVoice(app, session: "hp13-link")
        expectRecordingControls(app, "link")
        app.buttons["cancelButton"].tap()
        endStandby(app)
        XCTAssertTrue(element(app, "settings-slip").waitForExistence(timeout: 10), "not on the home page")
    }

    /// Spec 066 HP13: in a standby the keyboard records in place, without a link and without a jump. Back
    /// in the app the controls are on top, also when the touch test was open.
    func test9b_InPlaceRecordingIsNotCovered() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp()
        try startVoice(app, session: "hp13-place")
        XCTAssertTrue(app.buttons["cancelButton"].waitForExistence(timeout: 10))
        app.buttons["cancelButton"].tap()
        app.buttons["voiceShowSettings"].tap()
        openTouchTest(app)
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(wait(voiceKey(host), "label == '完成語音並輸入'", 10), "not recording in place")
        XCTAssertNotEqual(app.state, .runningForeground, "the app jumped during a standby")
        app.activate()
        expectRecordingControls(app, "in place")
        app.buttons["cancelButton"].tap()
        endStandby(app)
        XCTAssertTrue(element(app, "openTouchProfilingSandboxButton").waitForExistence(timeout: 10), "the page below was left")
    }

    /// Spec 066: settings opened from a standby stay on their page when the app goes away and comes back.
    func test9c_StandbySettingsSurviveTheBackground() throws {
        let app = launchApp()
        try startVoice(app, session: "standby-page")
        XCTAssertTrue(app.buttons["cancelButton"].waitForExistence(timeout: 10))
        app.buttons["cancelButton"].tap()
        app.buttons["voiceShowSettings"].tap()
        openRow(app, "settings-look", shows: "homingHapticsToggle")
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10))
        app.activate()
        XCTAssertTrue(element(app, "homingHapticsToggle").waitForExistence(timeout: 10), "the page was left")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["voiceBackToSession"].waitForExistence(timeout: 10), "the standby ended in the background")
        app.buttons["voiceBackToSession"].tap()
        endStandby(app)
    }

    /// Spec 066 HP12 / IV66: without the voice model the keyboard's voice key leads to the download page
    /// with the reason. Nothing records, no standby starts; 「試打」 is one step back.
    func test9d_NoModelLeadsToTheDownload() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(noModel: true)
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "the app did not open")
        func expectDownloadPage(_ what: String) {
            XCTAssertTrue(app.navigationBars["語音輸入"].waitForExistence(timeout: 10), "\(what): not on 「語音輸入」")
            XCTAssertTrue(wait(element(app, "voiceNeedsModel"), "isHittable == true", 5), "\(what): no reason on screen")
            for id in ["stopButton", "endSession", "voiceShowSettings", "voiceBackToSession"] {
                XCTAssertFalse(app.buttons[id].exists, "\(what): \(id), so something recorded")
            }
        }
        expectDownloadPage("voice key")
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "the download page was left for the host")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["openVoicePageButton"].waitForExistence(timeout: 10), "home: no way to the download")
        app.buttons["openVoicePageButton"].tap()
        expectDownloadPage("home button")
        app.navigationBars.buttons.firstMatch.tap()
        openRow(app, "settings-tryOut", shows: "tryField")
        try startVoice(app, session: "hp12-try")
        expectDownloadPage("from 「試打」")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.textViews["tryField"].waitForExistence(timeout: 10), "「試打」 is not one step back")
    }

    /// Spec 066 HP3: 「試打」 with the Taipo keyboard up: the voice key records, the text typed before
    /// stays, and the button puts the result after it, once, also when the user taps into the middle. While a reading is not finished the keyboard shows
    /// candidates and no voice key, so nothing unfinished can be lost. Lengths only.
    func test9e_TryOutWithTheTaipoKeyboard() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp(staysInTheApp: true)
        openRow(app, "settings-tryOut", shows: "tryField")
        let field = app.textViews["tryField"].firstMatch
        field.tap()
        field.typeText("111 222 333 444 ")
        XCTAssertTrue(switchToTaipo(app), "no Taipo keyboard in 「試打」")
        for key in ["j", "i", "3"] { app.buttons["key-\(key)"].tap() }
        XCTAssertTrue(app.buttons["確認「我」"].waitForExistence(timeout: 5))
        XCTAssertFalse(voiceKey(app).exists, "a voice key during a composition: test what it keeps")
        app.buttons["確認「我」"].tap()
        XCTAssertTrue(wait(field, "value ENDSWITH '我'", 5))
        let typed = field.value as? String ?? ""
        XCTAssertTrue(typed.hasPrefix("111 222 333 444"))
        XCTAssertTrue(voiceKey(app).waitForExistence(timeout: 5), "no voice key after the composition")
        var lengths = [describe(field, "typed", typed: typed)]
        voiceKey(app).tap()
        expectRecordingControls(app, "from 「試打」")
        app.buttons["stopButton"].tap()
        XCTAssertTrue(wait(element(app, "voiceStatus"), "label != '聆聽中' AND label != '辨識中…'", 30), "the recognition did not end")
        app.buttons["voiceShowSettings"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10), "「試打」 was left")
        lengths.append(describe(field, "back", typed: typed))
        tapText(field, x: 60)
        XCTAssertTrue(switchToTaipo(app))
        lengths.append(describe(field, "keyboard up", typed: typed))
        // Stopped in the app: the text waits for the button (Spec 037 OD20).
        let button = app.buttons["插入語音結果"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 30), "no button: \(lengths)")
        sleep(3)
        XCTAssertEqual(field.value as? String, typed, "inserted without a tap")
        XCTAssertTrue(button.isHittable, "the button is covered")
        button.tap()
        let inserted = wait(field, "value != '\(typed)'", 30)
        lengths.append(describe(field, "end", typed: typed))
        XCTAssertTrue(inserted, "no result: \(lengths)")
        XCTAssertTrue((field.value as? String ?? "").hasPrefix(typed), "the result is not after the text: \(lengths)")
        let length = (field.value as? String ?? "").count
        sleep(3)
        XCTAssertEqual((field.value as? String ?? "").count, length, "inserted more than once")
    }

    /// Spec 066 HP13: 「停止」 in the app ends a recording that started in place; back in the host the
    /// button inserts the result once.
    func test9f_StopInTheAppDuringAStandby() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp()
        try startVoice(app, session: "hp13-stop")
        XCTAssertTrue(app.buttons["cancelButton"].waitForExistence(timeout: 10))
        app.buttons["cancelButton"].tap()
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(wait(voiceKey(host), "label == '完成語音並輸入'", 10), "not recording in place")
        app.activate()
        expectRecordingControls(app, "in place")
        app.buttons["stopButton"].tap()
        host.activate()
        expectOnlyByButton(host, "stopped in the app")
    }

    /// Spec 037 IV75: the keyboard starts and finishes in place, and never leaves: with the events iOS really sends, the
    /// result goes in by itself, once.
    func test9k_StartAndFinishInPlace() throws {
        ensureKeyboard(fullAccess: true)
        let app = launchApp()
        try startVoice(app, session: "iv75-in-place")
        XCTAssertTrue(app.buttons["cancelButton"].waitForExistence(timeout: 10))
        app.buttons["cancelButton"].tap()
        let host = openHost()
        voiceKey(host).tap()
        XCTAssertTrue(wait(voiceKey(host), "label == '完成語音並輸入'", 10), "not recording in place")
        voiceKey(host).tap()
        expectInsertedOnce(host, after: 0, "in place")
        XCTAssertFalse(host.buttons["插入語音結果"].exists, "the button is there too")
        XCTAssertEqual(host.state, .runningForeground, "the host was left")
    }

    /// Spec 066 HP17: without a voice result a tap into 「試打」 puts the cursor where the finger is: at the
    /// start and in the middle, also as the first tap after the page was left.
    func test9g_TapKeepsTheCursorWithoutVoice() throws {
        let app = launchApp()
        openRow(app, "settings-tryOut", shows: "tryField")
        let field = app.textViews["tryField"].firstMatch
        field.tap()
        field.typeText("111 222 333 444")
        for (x, digit, place) in [(CGFloat(1), "5", "start"), (60, "6", "middle")] {
            app.navigationBars.buttons.firstMatch.tap()
            openRow(app, "settings-tryOut", shows: "tryField")
            tapText(field, x: x)
            XCTAssertTrue(wait(field, "hasKeyboardFocus == true", 5), "\(place): no editing")
            field.typeText(digit)
            XCTAssertTrue(wait(field, "value CONTAINS '\(digit)'", 5), "\(place): nothing typed")
            let text = field.value as? String ?? ""
            XCTAssertFalse(text.hasSuffix(digit), "\(place): the cursor jumped to the end: \(text)")
            XCTAssertEqual(text.hasPrefix(digit), place == "start", "\(place): \(text)")
        }
    }

    /// Spec 066 HP17: a result the keyboard did not take moves the cursor once. After 「試打」 was left, the
    /// user's tap decides again.
    func test9i_WaitingResultMovesTheCursorOnce() throws {
        let app = launchApp(waitingResult: true)
        openRow(app, "settings-tryOut", shows: "tryField")
        let field = app.textViews["tryField"].firstMatch
        field.tap()
        field.typeText("111 222 333 444")
        app.navigationBars.buttons.firstMatch.tap()
        openRow(app, "settings-tryOut", shows: "tryField")
        tapText(field, x: 1)
        XCTAssertTrue(wait(field, "hasKeyboardFocus == true", 5), "no editing")
        field.typeText("5")
        XCTAssertTrue(wait(field, "value CONTAINS '5'", 5), "nothing typed")
        let text = field.value as? String ?? ""
        XCTAssertTrue(text.hasPrefix("5"), "the cursor moved a second time: \(text)")
    }

    /// Spec 066 HP18: deleting the model from standby settings asks first and names what is lost.
    func test9h_DeletingTheModelAsksFirst() throws {
        let app = launchApp(modelFiles: true)
        try startVoice(app, session: "hp18")
        expectRecordingControls(app, "before")
        app.buttons["cancelButton"].tap()
        let delete = element(app, "qwen3DeleteButton")
        func ask() {
            app.buttons["voiceShowSettings"].tap()
            openRow(app, "settings-voice", shows: "qwen3DeleteButton")
            delete.tap()
            XCTAssertTrue(app.buttons["刪除"].waitForExistence(timeout: 5), "deleted without a question")
            XCTAssertTrue(label(app, containing: "語音待命會結束").exists)
            XCTAssertFalse(label(app, containing: "錄音會捨棄").exists)
        }
        ask()
        let cancel = app.buttons["取消"].firstMatch
        if cancel.exists { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap() }
        XCTAssertTrue(app.buttons["刪除"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(delete.exists, "cancel deleted the model")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["voiceBackToSession"].waitForExistence(timeout: 5), "cancel ended the session")
        app.buttons["voiceBackToSession"].tap()
        XCTAssertTrue(app.buttons["endSession"].waitForExistence(timeout: 5), "cancel ended the standby")
        ask()
        app.buttons["刪除"].tap()
        XCTAssertTrue(element(app, "qwen3DownloadButton").waitForExistence(timeout: 10), "no download button after the deletion")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(element(app, "settings-voice").waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["voiceBackToSession"].exists, "the recording or the standby goes on without a model")
    }

    /// Spec 066 HP20: at about 200 % text size and at the largest one, recording controls fit on screen
    /// and 「查看設定」 can be reached from standby. Run it on the
    /// smallest supported iPhone too.
    func test9j_LargeTextKeepsStopInReach() throws {
        for size in ["UICTContentSizeCategoryAccessibilityL", "UICTContentSizeCategoryAccessibilityXXXL"] {
            let app = launchApp(textSize: size)
            XCTAssertTrue(element(app, "settings-tryOut").waitForExistence(timeout: 10))
            try startVoice(app, session: "hp20-\(size.count)")
            func expectControls(_ what: String) {
                expectRecordingControls(app, "\(size) \(what)")
                for id in ["stopButton", "cancelButton"] {
                    XCTAssertTrue(app.windows.firstMatch.frame.contains(app.buttons[id].frame), "\(size) \(what): \(id) is cut")
                }
            }
            expectControls("at the top")
            let show = app.buttons["voiceShowSettings"]
            XCTAssertFalse(show.exists)
            app.buttons["cancelButton"].tap()
            for _ in 0 ..< 5 where !show.isHittable { app.swipeUp() }
            XCTAssertTrue(show.isHittable, "\(size): 「查看設定」 cannot be reached")
            XCTAssertLessThanOrEqual(show.frame.width, app.windows.firstMatch.frame.width - 31, "\(size): cut at the sides")
            show.tap()
            XCTAssertTrue(app.buttons["voiceBackToSession"].waitForExistence(timeout: 10), "\(size): no settings")
            app.buttons["voiceBackToSession"].tap()
            for _ in 0 ..< 5 where !app.buttons["endSession"].isHittable { app.swipeUp() }
            endStandby(app)
        }
    }
}
