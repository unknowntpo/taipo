import CoreGraphics
import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import XCTest

/// Unit tests for Item #136 Gboard Taiwan Zhuyin proportions & Scheme A+B visual-lead detection.
final class IOSKeycapVisualLeadAndMetricsTests: XCTestCase {
    func testGboardMetricsExactCompactProportions() {
        XCTAssertEqual(GboardKeyboardMetrics.height, 270)
        XCTAssertEqual(GboardKeyboardMetrics.contentHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight, 40)
        XCTAssertEqual(GboardKeyboardMetrics.keyHeight, 38)
        XCTAssertEqual(GboardKeyboardMetrics.rowSpacing, 7)
        XCTAssertEqual(GboardKeyboardMetrics.keySpacing, 4.5)
        XCTAssertEqual(GboardKeyboardMetrics.englishContentHeight, GboardKeyboardMetrics.height)
        XCTAssertEqual(GboardKeyboardMetrics.englishFourRowGridHeight, GboardKeyboardMetrics.fourRowGridHeight)

        // Spec 037 KeyboardMetrics stays untouched so macOS IV36 tests stay 100% green.
        XCTAssertEqual(KeyboardMetrics.height, 330)
    }

    func testUniform11ColumnWidthAndRowStaggerMath() {
        let iPhoneAirWidth: CGFloat = 402
        let usable = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: iPhoneAirWidth)
        let unit = GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: iPhoneAirWidth)
        let pitch = GboardKeyboardMetrics.columnPitch(forKeyboardWidth: iPhoneAirWidth)

        // Row 1 (11 keys) & Row 4 (10 Zhuyin + Backspace = 11 keys) match usable width exactly.
        let row1Width = 11 * unit + 10 * GboardKeyboardMetrics.keySpacing
        XCTAssertEqual(row1Width, usable, accuracy: 0.001)

        // Row 2 (10 keys + 0.45× left + 0.55× right pitch insets) matches usable width exactly.
        let row2Width = pitch * GboardKeyboardMetrics.row2LeadingPitchFraction
            + (10 * unit + 9 * GboardKeyboardMetrics.keySpacing)
            + pitch * GboardKeyboardMetrics.row2TrailingPitchFraction
        XCTAssertEqual(row2Width, usable, accuracy: 0.001)

        // Row 3 (10 keys + 0.75× left + 0.25× right pitch insets) matches usable width exactly.
        let row3Width = pitch * GboardKeyboardMetrics.row3LeadingPitchFraction
            + (10 * unit + 9 * GboardKeyboardMetrics.keySpacing)
            + pitch * GboardKeyboardMetrics.row3TrailingPitchFraction
        XCTAssertEqual(row3Width, usable, accuracy: 0.001)

        // Row 3 is visibly staggered further right than Row 2 (QWERTY staircase).
        XCTAssertGreaterThan(
            GboardKeyboardMetrics.row3LeadingPitchFraction,
            GboardKeyboardMetrics.row2LeadingPitchFraction
        )
    }

    func testRow5SpacebarWidthAndTopRightLanguageSwitchTarget() {
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.topRightLanguageSwitchWidth, 44)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.topRightLanguageSwitchHeight, 32)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonMinWidth, 74)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonRecordingMinWidth, 90)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonHeight, 32)

        for screenWidth: CGFloat in [402, 393, 440, 375] {
            let noGlobe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: screenWidth, showGlobe: false)
            XCTAssertGreaterThanOrEqual(
                noGlobe.spacebarWidth / screenWidth,
                0.42,
                "Spacebar must stay >= 42% of \(screenWidth) pt width (no globe)"
            )
        }
        // iPhone Air / standard width even when Globe key is shown
        for screenWidth: CGFloat in [402, 393, 440] {
            let withGlobe = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: screenWidth, showGlobe: true)
            XCTAssertGreaterThanOrEqual(
                withGlobe.spacebarWidth / screenWidth,
                0.38,
                "Spacebar must stay >= 38% of \(screenWidth) pt width (with globe)"
            )
        }
    }

    func testZhuyinAndEnglishRow5ThumbAlignmentMatchesExactly() {
        for showGlobe in [false, true] {
            for screenWidth: CGFloat in [402, 393, 440, 375] {
                let zhRow5 = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: screenWidth, showGlobe: showGlobe)
                let enRow5 = GboardKeyboardMetrics.englishRow5Layout(forKeyboardWidth: screenWidth, showGlobe: showGlobe)

                // Exact same bottom-row geometry across Zhuyin & English boards
                XCTAssertEqual(GboardKeyboardMetrics.englishHorizontalPadding, GboardKeyboardMetrics.horizontalPadding)
                XCTAssertEqual(enRow5.spacing, zhRow5.spacing)
                XCTAssertEqual(enRow5.symbolsWidth, zhRow5.symbolsWidth)
                XCTAssertEqual(enRow5.commaWidth, zhRow5.commaWidth)
                XCTAssertEqual(enRow5.globeWidth, zhRow5.globeWidth)
                XCTAssertEqual(enRow5.periodWidth, zhRow5.periodWidth)
                XCTAssertEqual(enRow5.returnWidth, zhRow5.returnWidth)
                XCTAssertEqual(enRow5.spacebarWidth, zhRow5.spacebarWidth)
                XCTAssertGreaterThanOrEqual(enRow5.spacebarWidth / screenWidth, 0.38)
            }
        }
    }

    func testEnglishNumberRowProportionsZeroVerticalJumpAndRolloverTracker() throws {
        let iPhoneAirWidth: CGFloat = 402
        let keys = GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: iPhoneAirWidth)
        XCTAssertEqual(keys.count, 36)

        // Exact ΔY = 0 vertical parity with Zhuyin across all 4 rows
        let zhKeys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: iPhoneAirWidth)
        for ch in [Character("1"), Character("q"), Character("a"), Character("z")] {
            let enFrame = try XCTUnwrap(keys.first(where: { $0.char == ch })?.frame)
            let zhFrame = try XCTUnwrap(zhKeys.first(where: { $0.char == ch })?.frame)
            XCTAssertEqual(enFrame.minY, zhFrame.minY, accuracy: 0.001)
            XCTAssertEqual(enFrame.height, zhFrame.height, accuracy: 0.001)
        }

        let shift = GboardKeyboardMetrics.englishShiftFrame(forKeyboardWidth: iPhoneAirWidth)
        let backspace = GboardKeyboardMetrics.englishBackspaceFrame(forKeyboardWidth: iPhoneAirWidth)
        let zFrame = try XCTUnwrap(keys.first(where: { $0.char == "z" })?.frame)
        let mFrame = try XCTUnwrap(keys.first(where: { $0.char == "m" })?.frame)

        // Exact iPhone English QWERTY alignment: Shift -> Z..M -> Backspace with M right next to ⌫
        XCTAssertEqual(shift.maxX + Double(GboardKeyboardMetrics.englishModifierGap), zFrame.minX, accuracy: 0.001)
        XCTAssertEqual(mFrame.maxX + Double(GboardKeyboardMetrics.englishModifierGap), backspace.minX, accuracy: 0.001)
        XCTAssertEqual(mFrame.minY, backspace.minY, accuracy: 0.001)

        // Two-thumb rollover emits "test" with zero dropped keys
        var tracker = MultiTouchRolloverTracker()
        var typed = ""
        func drain(_ step: RolloverStepResult) {
            for event in step.events {
                if case let .commitChar(res) = event { typed.append(res.key) }
            }
        }
        let t = TouchResolution(key: "t", geometricKey: "t", wasAdapted: false)
        let e = TouchResolution(key: "e", geometricKey: "e", wasAdapted: false)
        let s = TouchResolution(key: "s", geometricKey: "s", wasAdapted: false)
        drain(tracker.touchBegan(id: 1, kind: .char(t)))
        drain(tracker.touchBegan(id: 2, kind: .char(e)))
        drain(tracker.touchEnded(id: 1, resolution: t))
        drain(tracker.touchBegan(id: 3, kind: .char(s)))
        drain(tracker.touchEnded(id: 2, resolution: e))
        drain(tracker.touchBegan(id: 4, kind: .char(t)))
        drain(tracker.touchEnded(id: 3, resolution: s))
        drain(tracker.touchEnded(id: 4, resolution: t))
        XCTAssertEqual(typed, "test")
    }

    func testSchemeBVisualLeadDetectorCoreCases() {
        // Valid Taiwan Daqian Zhuyin prefixes stay Zhuyin-Lead
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "ji"), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "su"), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "ap"), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "rup"), .zhuyin)

        // Impossible Daqian Zhuyin triggers English-Lead
        for sample in ["de", "pr", "tr", "st", "fl", "md", "gh", "gi", "va", "ht", "wo", "api"] {
            XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: sample), .english, "Failed on \(sample)")
        }

        // Delimiters & Backspace reset; manual override holds
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "prod "), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "de3"), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "p"), .zhuyin)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "ji", isManualEnglishLead: true), .english)
        XCTAssertEqual(KeycapVisualLeadDetector.visualLead(buffer: "", isManualEnglishLead: true), .english)
    }

    func testDeterministic41KeyGeometryAndIOSInvisibleTouchResolver() throws {
        let keys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: 402)
        XCTAssertEqual(keys.count, 41)
        let backspace = GboardKeyboardMetrics.backspaceFrame(forKeyboardWidth: 402)
        XCTAssertEqual(backspace.height, Double(GboardKeyboardMetrics.keyHeight), accuracy: 0.001)

        let resolver = try InvisibleTouchResolver(lexicon: Lexicon.bundled())
        func frame(_ ch: Character) -> PanelRect { keys.first(where: { $0.char == ch })!.frame }

        // Intentional center tap never overridden
        let centerX = frame("x")
        let centerRes = try XCTUnwrap(resolver.resolve(x: centerX.midX, y: centerX.midY, keys: keys, rawBuffer: "depl", isSecureInput: false))
        XCTAssertEqual(centerRes.key, "x")
        XCTAssertFalse(centerRes.wasAdapted)

        // English seam rescue: "depl" + slip on 'i' toward 'o' -> 'o'
        let iFrame = frame("i")
        let oSlipRes = try XCTUnwrap(resolver.resolve(x: iFrame.midX + 0.42 * iFrame.width, y: iFrame.midY, keys: keys, rawBuffer: "depl", isSecureInput: false))
        XCTAssertEqual(oSlipRes.key, "o")
        XCTAssertTrue(oSlipRes.wasAdapted)

        // Zhuyin seam rescue: "ji" + slip on '2' toward '3' -> '3' (我)
        let twoFrame = frame("2")
        let toneRes = try XCTUnwrap(resolver.resolve(x: twoFrame.midX + 0.42 * twoFrame.width, y: twoFrame.midY, keys: keys, rawBuffer: "ji", isSecureInput: false))
        XCTAssertEqual(toneRes.key, "3")
        XCTAssertTrue(toneRes.wasAdapted)

        // Secure Input red line
        let secureRes = try XCTUnwrap(resolver.resolve(x: iFrame.midX + 0.42 * iFrame.width, y: iFrame.midY, keys: keys, rawBuffer: "depl", isSecureInput: true))
        XCTAssertEqual(secureRes.key, "i")
        XCTAssertFalse(secureRes.wasAdapted)
    }

    func testSettingsABModeAndNumericOnlyRescueCounter() {
        let suiteName = "com.unknowntpo.taipo.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        // Defaults: static dual-color (zero flicker), invisible touch ON, rescue count 0
        XCTAssertEqual(settings.keycapLegendMode, .staticDualColor)
        XCTAssertTrue(settings.invisibleTouchEnabled)
        XCTAssertEqual(settings.invisibleTouchRescueCount, 0)

        // Switch A/B mode & toggle
        settings.keycapLegendMode = .dynamicAutoSwap
        settings.invisibleTouchEnabled = false
        XCTAssertEqual(settings.keycapLegendMode, .dynamicAutoSwap)
        XCTAssertFalse(settings.invisibleTouchEnabled)

        // Numeric-only counter increment & reset
        XCTAssertEqual(settings.incrementInvisibleTouchRescueCount(), 1)
        XCTAssertEqual(settings.incrementInvisibleTouchRescueCount(), 2)
        XCTAssertEqual(settings.invisibleTouchRescueCount, 2)
        settings.resetInvisibleTouchRescueCount()
        XCTAssertEqual(settings.invisibleTouchRescueCount, 0)
    }

    func testGripCalibrationSettingsPersistenceAndResetGeneration() {
        let suiteName = "com.unknowntpo.taipo.grip.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        // Defaults: enabled, zero snapshot, generation 0
        XCTAssertTrue(settings.gripCalibrationEnabled)
        XCTAssertEqual(settings.readGripCalibrationSnapshot(), .zero)
        XCTAssertEqual(settings.gripCalibrationResetGeneration, 0)

        // Persist numeric-only snapshot (clamping out-of-range values automatically)
        let saved = TouchOffsetCalibrator.Snapshot(
            leftDx: -0.11,
            leftDy: 0.05,
            rightDx: 0.40, // exceeds 0.25 clamp -> sanitized to 0.25
            rightDy: 0.14,
            leftCount: 12,
            rightCount: 28
        )
        settings.writeGripCalibrationSnapshot(saved)
        let loaded = settings.readGripCalibrationSnapshot()
        XCTAssertEqual(loaded.leftDx, -0.11, accuracy: 1e-9)
        XCTAssertEqual(loaded.leftDy, 0.05, accuracy: 1e-9)
        XCTAssertEqual(loaded.rightDx, 0.25, accuracy: 1e-9)
        XCTAssertEqual(loaded.rightDy, 0.14, accuracy: 1e-9)
        XCTAssertEqual(loaded.leftCount, 12)
        XCTAssertEqual(loaded.rightCount, 28)

        // Toggle off & reset bumps generation so live keyboard extension syncs cleanly
        settings.gripCalibrationEnabled = false
        XCTAssertFalse(settings.gripCalibrationEnabled)

        settings.resetGripCalibration()
        XCTAssertEqual(settings.readGripCalibrationSnapshot(), .zero)
        XCTAssertEqual(settings.gripCalibrationResetGeneration, 1)
    }
}
