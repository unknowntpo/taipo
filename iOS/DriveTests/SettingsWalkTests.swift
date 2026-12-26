import XCTest

/// Spec 066 HP8: opens every settings row of the shipping app, takes screenshots and comes back.
/// `scripts/ios/settings-shots.sh` starts it once per appearance; without it the test is skipped.
/// The microphone is revoked by the script, so nothing is recorded. The app starts without the voice
/// model; for the microphone part the test puts a stand-in model into the app's container.
@MainActor
final class SettingsWalkTests: XCTestCase {
    private let app = XCUIApplication(bundleIdentifier: "com.unknowntpo.taipo.ios")
    private var dir = URL(fileURLWithPath: "/")
    private var opensLinks = false

    func testHP23LayoutScreenshots() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TAIPO_SHOTS_DIR"] else { throw XCTSkip("Screenshot output is unset") }
        dir = URL(fileURLWithPath: path)
        relaunch()
        shot("home")

        if env["TAIPO_LAYOUT_AX5"] == "1" {
            let version = element("versionFooter")
            try show(version)
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: end)
            XCTAssertTrue(app.frame.contains(version.frame))
            XCTAssertTrue(version.label.contains("1.1.0"))
            XCTAssertTrue(version.label.contains("更新"))
            shot("home-version")
            version.tap()
            XCTAssertTrue(app.alerts["建置編號"].waitForExistence(timeout: 5))
            let build = try XCTUnwrap(env["TAIPO_EXPECTED_BUILD"])
            XCTAssertTrue(app.alerts.staticTexts[build].exists)
            XCTAssertTrue(app.alerts.buttons["複製"].exists)
            shot("home-build")
            return
        }

        try visit("settings-tryOut", "試打", shot: nil) {
            shot("tryout")
            let editor = element("tryField")
            try tap(editor)
            shot("tryout-caret")
            editor.typeText("Taipo")
            shot("tryout-typed")
        }
        try visit("settings-trial", "試用功能", shot: nil) { shot("trial") }
        try visit("settings-setup", "啟用鍵盤", shot: nil) { shot("setup") }
        try visit("settings-voice", "語音輸入", shot: nil) { shot("voice") }
    }

    /// Every page, opened and closed.
    func testWalk() throws {
        try prepare()
        relaunch()
        try everyday()
        try developer()
        if opensLinks { try repeatedVisits() }
    }

    /// What the keyboard's voice link shows without the voice model and without the microphone.
    func testVoiceNotices() throws {
        try prepare()
        try noModel()
        try plantModel()
        defer { try? removeModel() }
        try microphoneDenied()
        if opensLinks { try microphoneAllowedInSettings() }
    }

    private func prepare() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["TAIPO_SHOTS_DIR"] else { throw XCTSkip("started by scripts/ios/settings-shots.sh only") }
        dir = URL(fileURLWithPath: path)
        opensLinks = env["TAIPO_SHOTS_LINKS"] == "1"
        continueAfterFailure = true
        try removeModel()
    }

    private func removeModel() throws {
        let folder = try modelFolder()
        app.terminate()
        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
    }

    /// Where the app has its voice model. An install moves the app to a new data folder and the old one
    /// is there a little longer, so the app is started first and only one folder may be left.
    private func modelFolder() throws -> URL {
        let containers = try XCTUnwrap(ProcessInfo.processInfo.environment["TAIPO_SHOTS_CONTAINERS"])
        // Files are written and deleted below this folder: only ever in a simulator.
        guard containers.contains("/CoreSimulator/Devices/") else { throw XCTSkip("not a simulator: \(containers)") }
        relaunch()
        func folders() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: containers), includingPropertiesForKeys: nil).filter {
                let info = NSDictionary(contentsOf: $0.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist"))
                return info?["MCMMetadataIdentifier"] as? String == "com.unknowntpo.taipo.ios"
            }
        }
        let end = Date().addingTimeInterval(60)
        while try folders().count != 1, Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.5)) }
        let found = try folders()
        XCTAssertEqual(found.count, 1, "which data folder is the app's?")
        return try XCTUnwrap(found.first).appendingPathComponent("Library/Application Support")
            .appendingPathComponent(IOSQwen3ASRModelManifest.defaultModelDirectory().pathComponents.suffix(3).joined(separator: "/"))
    }

    // MARK: - The walk

    private func everyday() throws {
        try set("developerModeToggle", on: false)
        XCTAssertFalse(element("settings-developer").exists, "the developer row needs the switch")
        scrollToTop()
        shots("home")

        try visit("settings-tryOut", "試打", shot: "tryout") {
            try self.tap(self.text("全部範例"))
            self.shots("tryout-expanded")
        }
        try visit("settings-setup", "啟用鍵盤", shot: "setup") {
            if self.opensLinks { try self.leave("openSystemSettingsButton", to: "com.apple.Preferences") }
        }
        try visit("settings-look", "外觀與手感", shot: "look") {
            try self.visit("keycapLegendModePicker", "鍵帽顯示", shot: "look-keycaps")
            try self.visit("keyHapticPresetPicker", "按鍵震感", shot: "look-key-haptics")
        }
        try visit("settings-slip", "手滑修正", shot: "slip") {
            try self.visit("spatialCalibrationVariantPicker", "校準方式", shot: "slip-calibration")
            try self.tap("openTouchProfilingSandboxButton")
            XCTAssertTrue(self.element("profilingDoneButton").waitForExistence(timeout: 10), "no touch test")
            self.shots("slip-touch-test")
            self.element("profilingDoneButton").tap()
            try self.resetDialog()
        }
        try visit("settings-voice", "語音輸入", shot: "voice") {
            // The real download. It goes on while the page is closed, and stops with 「取消下載」.
            try self.tap("qwen3DownloadButton")
            let cancel = self.element("qwen3CancelDownloadButton")
            if cancel.waitForExistence(timeout: 20) {
                self.shots("voice-downloading", pages: 1) // the progress never stands still
                self.app.navigationBars["語音輸入"].buttons.firstMatch.tap()
                let row = self.element("settings-voice")
                XCTAssertTrue(row.waitForExistence(timeout: 10))
                XCTAssertTrue(row.label.contains("下載中"), "the download ended with its page: \(row.label)")
                row.tap()
                XCTAssertTrue(cancel.waitForExistence(timeout: 10), "no running download after coming back")
                cancel.tap()
            } else {
                self.shots("voice-download-failed")
            }
            XCTAssertTrue(self.element("qwen3DownloadButton").waitForExistence(timeout: 20), "the download did not stop")
        }
        try visit("settings-trial", "試用功能", shot: "trial")
        // A simulator has no mail account, so 「回報問題」 opens the page to copy the letter.
        try tap("feedbackButton")
        XCTAssertTrue(element("feedbackCopyLetter").waitForExistence(timeout: 10), "「回報問題」 opened nothing")
        shot("feedback") // `shots` swipes down at the end, which would close the sheet
        try tap("feedbackCopyLetter")
        XCTAssertTrue(text("已複製信件內容").waitForExistence(timeout: 5), "nothing says that it was copied")
        element("feedbackClose").tap()
        XCTAssertTrue(element("feedbackCopyLetter").waitForNonExistence(timeout: 10))
        try visit("settings-privacy", "隱私與授權", shot: "privacy") {
            try self.visit("thirdPartyNoticesButton", "第三方開源授權", shot: "privacy-notices", pages: 2)
            if self.opensLinks { try self.leave("privacyPolicyLink", to: "com.apple.mobilesafari") }
        }
    }

    /// The script put touch counts in the App Group, so there is something to reset.
    private func resetDialog() throws {
        let button = element("resetGripCalibrationButton")
        try tap(button)
        let reset = app.buttons["重設"].firstMatch
        XCTAssertTrue(reset.waitForExistence(timeout: 5), "no confirmation")
        shot("slip-reset-dialog")
        let cancel = app.buttons["取消"].firstMatch
        if cancel.exists { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap() }
        XCTAssertTrue(reset.waitForNonExistence(timeout: 5))
        XCTAssertTrue(button.isEnabled, "cancel keeps the counts")
        try tap(button)
        XCTAssertTrue(reset.waitForExistence(timeout: 5))
        reset.tap()
        let done = XCTNSPredicateExpectation(predicate: NSPredicate(format: "isEnabled == false"), object: button)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 5), .completed, "nothing was reset")
    }

    private func developer() throws {
        try set("developerModeToggle", on: true)
        scrollToTop()
        shots("home-developer")
        try visit("settings-developer", "開發者選項", shot: "developer") {
            try self.visit("englishLegendStylePicker", "英文小字顏色", shot: "developer-legend")
            try self.visit("zhuyinLayoutAlignmentPicker", "注音鍵排列", shot: "developer-layout")
            try self.visit("beamSizePicker", "候選搜尋寬度", shot: "developer-beam")
            try self.visit(self.text("空白鍵手感"), "空白鍵手感", shot: "developer-space") {
                try self.visit("glideSpeedModePicker", "滑移速度", shot: "developer-space-speed") { try self.tap(self.text("原版固定")) }
                try self.visit("glideHapticStylePicker", "滑移震動", shot: "developer-space-haptic")
            }
            try self.visit(self.text("引擎狀態"), "引擎狀態", shot: "developer-engine")
            try self.visit(self.text("校準統計"), "校準統計", shot: "developer-calibration")
            try self.visit(self.text("記憶體取樣紀錄"), "記憶體取樣紀錄", shot: "developer-memory")
            try self.set("key2TextToggle", on: false)
        }
        try visit("settings-slip", "手滑修正", shot: "slip-rescue-off") {
            XCTAssertTrue(self.element("slipRescueNote").exists, "a disabled switch says why")
            XCTAssertFalse(self.element("tryoutSoftKeyMixToggle").isEnabled)
        }
        // A choice picked on a pushed page is stored: it is there after a restart.
        relaunch()
        try visit("settings-developer", "開發者選項", shot: nil) {
            try self.set("key2TextToggle", on: true)
            try self.visit(self.text("空白鍵手感"), "空白鍵手感", shot: nil) {
                let row = self.element("glideSpeedModePicker")
                XCTAssertTrue(row.label.contains("原版固定"), "the choice was not stored: \(row.label)")
                try self.visit("glideSpeedModePicker", "滑移速度", shot: nil) { try self.tap(self.text("智慧加速")) }
            }
        }
        try set("developerModeToggle", on: false)
    }

    /// Opening pages again and again keeps no page alive: the app's own memory stays flat.
    private func repeatedVisits() throws {
        try set("developerModeToggle", on: true)
        func megabytes() throws -> Double {
            var label = ""
            try visit("settings-developer", "開發者選項", shot: nil) {
                try self.visit(self.text("引擎狀態"), "引擎狀態", shot: nil) {
                    let row = self.text("主 App 記憶體")
                    try self.show(row)
                    label = row.label + (row.value as? String ?? "")
                }
            }
            let number = label.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).first { !$0.isEmpty }
            return try XCTUnwrap(number.flatMap(Double.init), label)
        }
        func round() throws {
            for (id, title) in [("settings-tryOut", "試打"), ("settings-look", "外觀與手感"), ("settings-slip", "手滑修正"),
                                ("settings-voice", "語音輸入"), ("settings-trial", "試用功能")] {
                try visit(id, title, shot: nil)
            }
        }
        try round()
        let before = try megabytes()
        for _ in 0 ..< 8 { try round() }
        let after = try megabytes()
        print("settings memory: \(before) -> \(after) MB after 40 pages")
        XCTAssertLessThan(after - before, 15, "the pages pile up")
        try set("developerModeToggle", on: false)
    }

    /// HP12: no voice model: the link leads to 「語音輸入」 with the reason and the download.
    private func noModel() throws {
        relaunch()
        func expectDownloadPage(_ what: String) {
            XCTAssertTrue(app.navigationBars["語音輸入"].waitForExistence(timeout: 10), "\(what): not on 「語音輸入」")
            XCTAssertTrue(element("voiceNeedsModel").waitForExistence(timeout: 5), "\(what): no reason")
            XCTAssertTrue(element("voiceNeedsModel").isHittable, "\(what): the reason is scrolled away")
            XCTAssertFalse(element("stopButton").exists || element("endSession").exists, "\(what): something recorded")
        }
        try tap("settings-look")
        XCTAssertTrue(element("homingHapticsToggle").waitForExistence(timeout: 5))
        openLink("walk-model-1")
        expectDownloadPage("from 「外觀與手感」")
        shots("no-model-voice")
        app.navigationBars["語音輸入"].buttons.firstMatch.tap()
        XCTAssertTrue(element("openVoicePageButton").waitForExistence(timeout: 10), "home: no way to the download")
        shots("no-model-home")
        try tap("openVoicePageButton")
        expectDownloadPage("「前往下載」")
        app.navigationBars["語音輸入"].buttons.firstMatch.tap()
        try visit("settings-tryOut", "試打", shot: nil) {
            self.openLink("walk-model-2")
            expectDownloadPage("from 「試打」")
            self.app.navigationBars["語音輸入"].buttons.firstMatch.tap()
            XCTAssertTrue(self.element("tryField").waitForExistence(timeout: 10), "「試打」 is not one step back")
            self.shots("no-model-tryout")
        }
    }

    /// HP3: the keyboard's link from a pushed page shows the notice on the home page; 「試打」 stays.
    /// 「前往設定」 really opens the settings on all three pages.
    private func microphoneDenied() throws {
        relaunch()
        try visit("settings-voice", "語音輸入", shot: "voice-downloaded")
        scrollToTop()
        try tap("settings-look")
        XCTAssertTrue(element("homingHapticsToggle").waitForExistence(timeout: 5))
        openLink("walk-1")
        XCTAssertTrue(element("openMicSettingsButton").waitForExistence(timeout: 10), "no microphone notice")
        XCTAssertTrue(element("openMicSettingsButton").isHittable, "the notice is scrolled away")
        XCTAssertFalse(element("homingHapticsToggle").exists, "still on the pushed page")
        shots("mic-denied-home")
        try leave("openMicSettingsButton", to: "com.apple.Preferences")
        try otherLinkDoesNotScroll()
        try visit("settings-voice", "語音輸入", shot: "mic-denied-voice") {
            try self.leave("openMicSettingsButton", to: "com.apple.Preferences")
        }
        try visit("settings-tryOut", "試打", shot: nil) {
            self.openLink("walk-2")
            XCTAssertTrue(self.element("openMicSettingsButton").waitForExistence(timeout: 10))
            XCTAssertTrue(self.element("tryField").exists, "「試打」 was left")
            self.shots("mic-denied-tryout")
            self.element("tryField").tap()
            XCTAssertTrue(self.app.keyboards.firstMatch.waitForExistence(timeout: 10), "no keyboard")
            self.openLink("walk-3")
            if !self.app.keyboards.firstMatch.waitForExistence(timeout: 5) { self.element("tryField").tap() }
            try self.show(self.element("openMicSettingsButton"))
            self.shot("mic-denied-tryout-keyboard")
            try self.leave("openMicSettingsButton", to: "com.apple.Preferences")
        }
    }

    /// HP3: a link that is not the voice link leaves a scrolled page where it is; the voice link scrolls.
    private func otherLinkDoesNotScroll() throws {
        let bottom = element("developerModeToggle"), notice = element("openMicSettingsButton")
        try show(bottom)
        app.swipeUp()
        let before = bottom.frame
        let hidden = !notice.isHittable
        openLink(URL(string: "taipo://settings")!)
        sleep(2)
        XCTAssertEqual(bottom.frame, before, "the page moved for another link")
        openLink("walk-scroll")
        XCTAssertTrue(notice.waitForExistence(timeout: 10))
        XCTAssertTrue(notice.isHittable, "the voice link did not scroll to the notice (hidden before: \(hidden))")
    }

    /// The notice is gone after the permission is given. The system may stop the app for this.
    private func microphoneAllowedInSettings() throws {
        relaunch()
        openLink("walk-4")
        // Settings that are already open can stay on the page they were on.
        let preferences = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        preferences.terminate()
        let microphone = preferences.switches["Microphone"].firstMatch
        // Seen on the iOS 26.4 simulator: when Settings starts from nothing, the system's link to the app's own
        // settings stops on the first page. Then the button is used again, and last the page is opened by hand.
        var route = "the button"
        try tap("openMicSettingsButton")
        XCTAssertTrue(preferences.wait(for: .runningForeground, timeout: 20), "「前往設定」 opened nothing")
        if !microphone.waitForExistence(timeout: 10) {
            route = "the button, with Settings already running"
            app.activate()
            try tap("openMicSettingsButton")
        }
        if !microphone.waitForExistence(timeout: 10) {
            route = "Settings > Apps"
            for name in ["Apps", "Taipo"] {
                let row = preferences.staticTexts[name].firstMatch
                for _ in 0 ..< 15 where !(row.exists && row.isHittable) { preferences.swipeUp() }
                XCTAssertTrue(row.waitForExistence(timeout: 5), "Settings: \(name) missing")
                row.tap()
            }
        }
        print("[SETTINGS_ROUTE] the page of Taipo was reached by: \(route)")
        XCTAssertTrue(microphone.waitForExistence(timeout: 10), "the page of Taipo has no microphone switch: \(preferences.navigationBars.firstMatch.identifier)")
        if microphone.value as? String != "1" {
            let knob = microphone.switches.firstMatch
            if knob.exists { knob.tap() } else { microphone.tap() }
        }
        XCTAssertEqual(microphone.value as? String, "1")
        app.activate()
        XCTAssertTrue(element("settings-tryOut").waitForExistence(timeout: 30), "no home page")
        XCTAssertTrue(element("openMicSettingsButton").waitForNonExistence(timeout: 10), "the notice stays after the permission")
    }

    /// Files the app takes for the downloaded model. No recording starts: the microphone is not allowed.
    private func plantModel() throws {
        let modelFolder = try modelFolder()
        app.terminate()
        for file in IOSQwen3ASRModelManifest.files {
            let url = modelFolder.appendingPathComponent(file.relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        try IOSQwen3ASRModelManifest.writeVerifiedMarker(in: modelFolder)
        XCTAssertTrue(IOSQwen3ASRModelManifest.isVerifiedReady(in: modelFolder), "the stand-in model is not complete")
    }

    // MARK: - Steps

    /// Opens the keyboard's link as the system does. `app.open(_:)` would start the app again.
    private func openLink(_ session: String) { openLink(URL(string: "taipo://voice/start?session=\(session)")!) }

    private func openLink(_ url: URL) {
        XCUIDevice.shared.system.open(url)
        let open = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"].firstMatch
        if open.waitForExistence(timeout: 5) { open.tap() }
    }

    private func relaunch() {
        app.terminate()
        app.launch()
        XCTAssertTrue(element("settings-tryOut").waitForExistence(timeout: 30), "no home page")
    }

    private func visit(_ id: String, _ title: String, shot name: String?, pages: Int = 10, _ body: () throws -> Void = {}) throws {
        try visit(element(id), title, shot: name, pages: pages, body)
    }

    /// Opens a row, checks the page, runs `body` and comes back to where the row is.
    private func visit(_ row: XCUIElement, _ title: String, shot name: String?, pages: Int = 10, _ body: () throws -> Void = {}) throws {
        try tap(row)
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 10), "\(title) did not open")
        if let name { shots(name, pages: pages) }
        try body()
        app.navigationBars[title].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars[title].waitForNonExistence(timeout: 10), "\(title) did not close")
    }

    /// Goes to another app and comes back to the same page.
    private func leave(_ id: String, to bundle: String) throws {
        try tap(id)
        XCTAssertTrue(XCUIApplication(bundleIdentifier: bundle).wait(for: .runningForeground, timeout: 20), "\(id) opened nothing")
        app.activate()
        XCTAssertTrue(element(id).waitForExistence(timeout: 10), "not back on the page of \(id)")
    }

    private func set(_ id: String, on: Bool) throws {
        let row = app.switches[id].firstMatch
        try show(row)
        guard (row.value as? String == "1") != on else { return }
        let knob = row.switches.firstMatch
        if knob.exists { knob.tap() } else { row.tap() }
        XCTAssertEqual(row.value as? String, on ? "1" : "0", id)
    }

    private func tap(_ id: String) throws { try tap(element(id)) }

    private func tap(_ element: XCUIElement) throws {
        try show(element)
        element.tap()
    }

    /// Scrolls until the element can be tapped: down the page first, then back up.
    private func show(_ element: XCUIElement) throws {
        if element.waitForExistence(timeout: 3), element.isHittable { return }
        for _ in 0 ..< 12 {
            app.swipeUp()
            if element.exists, element.isHittable { return }
        }
        for _ in 0 ..< 14 {
            app.swipeDown()
            if element.exists, element.isHittable { return }
        }
        throw NSError(domain: "SettingsWalk", code: 1, userInfo: [NSLocalizedDescriptionKey: "not on screen: \(element)"])
    }

    private func element(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// A row or an option by the start of its text.
    private func text(_ label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@ AND elementType IN %@", label,
            [XCUIElement.ElementType.button.rawValue, XCUIElement.ElementType.staticText.rawValue])).firstMatch
    }

    // MARK: - Screenshots

    private func scrollToTop() { for _ in 0 ..< 3 { app.swipeDown() } }

    /// The whole page, one screen at a time, then back to the top.
    private func shots(_ name: String, pages: Int = 10) {
        var last = Data()
        var count = 0
        while count < pages {
            let png = XCUIScreen.main.screenshot().pngRepresentation
            if png == last { break }
            count += 1
            save(png, "\(name)-\(count)")
            last = png
            app.swipeUp()
        }
        for _ in 0 ..< count { app.swipeDown() }
    }

    private func shot(_ name: String) { save(XCUIScreen.main.screenshot().pngRepresentation, name) }

    private func save(_ png: Data, _ name: String) {
        do { try png.write(to: dir.appendingPathComponent("\(name).png")) } catch { XCTFail("\(name): \(error)") }
    }
}
