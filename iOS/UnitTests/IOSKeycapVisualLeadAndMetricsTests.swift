import CoreGraphics
import Foundation
import SwiftUI
@testable import Taipo
import TaipoCore
import TaipoIME
import TaipoIOSShared
import XCTest

/// Unit tests for Item #136 Gboard Taiwan Zhuyin proportions & Scheme A+B visual-lead detection.
final class IOSKeycapVisualLeadAndMetricsTests: XCTestCase {
    func testGboardMetricsExactCompactProportions() {
        XCTAssertEqual(GboardKeyboardMetrics.height, 270)
        // Spec 057 DR8: one 40 pt top rail + the 230 pt key area; the whole keyboard is 270 pt in
        // every state. iOS 27.3 Spotlight on device (Build 202612160637) caps the keyboard container
        // near 270 pt at priority 1000, so 306 pt was clipped by 20 pt and squeezed the keys.
        XCTAssertLessThanOrEqual(GboardKeyboardMetrics.totalHeight, 270, "iOS 27.3 Spotlight cap")
        XCTAssertEqual(GboardKeyboardMetrics.totalHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.keyAreaHeight, 230)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight + GboardKeyboardMetrics.keyAreaHeight,
                       GboardKeyboardMetrics.totalHeight)
        XCTAssertEqual(CGFloat(GboardKeyboardMetrics.keyRows) * GboardKeyboardMetrics.keyHeight
                       + CGFloat(GboardKeyboardMetrics.keyRows - 1) * GboardKeyboardMetrics.rowSpacing
                       + GboardKeyboardMetrics.topPadding + GboardKeyboardMetrics.bottomPadding,
                       GboardKeyboardMetrics.keyAreaHeight, "5 rows of 38 pt keys fit the key area unsqueezed")
        XCTAssertEqual(GboardKeyboardMetrics.contentHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.candidateBarHeight, 40)
        XCTAssertEqual(GboardKeyboardMetrics.keyHeight, 38)
        XCTAssertEqual(GboardKeyboardMetrics.rowSpacing, 7)
        XCTAssertEqual(GboardKeyboardMetrics.keySpacing, 4)
        XCTAssertEqual(GboardKeyboardMetrics.horizontalPadding, 3)
        XCTAssertEqual(GboardKeyboardMetrics.englishContentHeight, GboardKeyboardMetrics.height)
        XCTAssertEqual(GboardKeyboardMetrics.englishContentHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.englishThreeRowGridHeight, 160.75, accuracy: 1e-9)

        // Spec 037 KeyboardMetrics stays untouched so macOS IV36 tests stay 100% green.
        XCTAssertEqual(KeyboardMetrics.height, 330)
    }

    /// Item #160: Apple-width keys at 420 pt (iPhone Air), centered Row 2 / Row 3, height unchanged.
    func testAppleWidthZhuyinKeysAt420Points() {
        XCTAssertEqual(GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: 420), 34.0, accuracy: 1e-9)
        XCTAssertEqual(GboardKeyboardMetrics.row2LeadingPitchFraction, 0.50)
        XCTAssertEqual(GboardKeyboardMetrics.row2TrailingPitchFraction, 0.50)
        XCTAssertEqual(GboardKeyboardMetrics.row3LeadingPitchFraction, 0.50)
        XCTAssertEqual(GboardKeyboardMetrics.row3TrailingPitchFraction, 0.50)
        XCTAssertEqual(GboardKeyboardMetrics.contentHeight, 270)
        XCTAssertEqual(GboardKeyboardMetrics.englishContentHeight, 270)
    }

    func testUniform11ColumnWidthAndRowStaggerMath() {
        let iPhoneAirWidth: CGFloat = 402
        let usable = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: iPhoneAirWidth)
        let unit = GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: iPhoneAirWidth)
        let pitch = GboardKeyboardMetrics.columnPitch(forKeyboardWidth: iPhoneAirWidth)

        // Row 1 (11 keys) & Row 4 (10 Zhuyin + Backspace = 11 keys) match usable width exactly.
        let row1Width = 11 * unit + 10 * GboardKeyboardMetrics.keySpacing
        XCTAssertEqual(row1Width, usable, accuracy: 0.001)

        // Row 2 (10 keys + 0.5× left + 0.5× right pitch insets) matches usable width exactly.
        let row2Width = pitch * GboardKeyboardMetrics.row2LeadingPitchFraction
            + (10 * unit + 9 * GboardKeyboardMetrics.keySpacing)
            + pitch * GboardKeyboardMetrics.row2TrailingPitchFraction
        XCTAssertEqual(row2Width, usable, accuracy: 0.001)

        // Row 3 (10 keys + 0.5× left + 0.5× right pitch insets) matches usable width exactly.
        let row3Width = pitch * GboardKeyboardMetrics.row3LeadingPitchFraction
            + (10 * unit + 9 * GboardKeyboardMetrics.keySpacing)
            + pitch * GboardKeyboardMetrics.row3TrailingPitchFraction
        XCTAssertEqual(row3Width, usable, accuracy: 0.001)

        // Item #160: Row 2 and Row 3 are both centered (Apple Zhuyin), so they line up vertically.
        XCTAssertEqual(GboardKeyboardMetrics.row3LeadingPitchFraction, GboardKeyboardMetrics.row2LeadingPitchFraction)
    }

    func testMeasured1To1GboardIOSZhuyinConstantsAndGeometryParity() throws {
        let m = GboardKeyboardMetrics.self
        XCTAssertEqual(m.horizontalPadding, 3.0)
        XCTAssertEqual(m.keySpacing, 4.0)
        XCTAssertEqual(m.keyHeight, 38.0)
        XCTAssertEqual(m.rowSpacing, 7.0)
        XCTAssertEqual(m.row2LeadingPitchFraction, 0.50, accuracy: 1e-9)
        XCTAssertEqual(m.row2TrailingPitchFraction, 0.50, accuracy: 1e-9)
        XCTAssertEqual(m.row3LeadingPitchFraction, 0.50, accuracy: 1e-9)
        XCTAssertEqual(m.row3TrailingPitchFraction, 0.50, accuracy: 1e-9)
        // Row 2 / Row 3 stagger is mirror-symmetric.
        XCTAssertEqual(m.row2LeadingPitchFraction, m.row3TrailingPitchFraction, accuracy: 1e-9)
        XCTAssertEqual(m.row2TrailingPitchFraction, m.row3LeadingPitchFraction, accuracy: 1e-9)

        // Single source of truth: UI metrics == touch hit-test geometry.
        XCTAssertEqual(Double(m.keySpacing), GboardZhuyinGeometry.keySpacing)
        XCTAssertEqual(Double(m.horizontalPadding), GboardZhuyinGeometry.horizontalPadding)
        XCTAssertEqual(Double(m.keyHeight), GboardZhuyinGeometry.keyHeight)
        XCTAssertEqual(Double(m.rowSpacing), GboardZhuyinGeometry.rowSpacing)
        XCTAssertEqual(Double(m.row2LeadingPitchFraction), GboardZhuyinGeometry.row2LeadingPitchFraction)
        XCTAssertEqual(Double(m.row3LeadingPitchFraction), GboardZhuyinGeometry.row3LeadingPitchFraction)
        XCTAssertEqual(m.contentHeight, 270)

        // English keeps its own gaps but shares padding and row metrics (Row 5 edge-to-edge, ΔY = 0).
        XCTAssertEqual(GboardEnglishGeometry.keySpacing, 6.0)
        XCTAssertEqual(GboardEnglishGeometry.modifierGap, 16.0)
        XCTAssertEqual(GboardEnglishGeometry.horizontalPadding, GboardZhuyinGeometry.horizontalPadding)
        XCTAssertEqual(GboardEnglishGeometry.keyHeight, 46.25)
        XCTAssertEqual(GboardEnglishGeometry.rowSpacing, 11.0)

        for width: CGFloat in [320, 375, 390, 393, 402, 420, 430, 440] {
            let usable = m.usableWidth(forKeyboardWidth: width)
            let unit = m.unitKeyWidth(forKeyboardWidth: width)
            let pitch = m.columnPitch(forKeyboardWidth: width)
            XCTAssertEqual(usable, width - 6, accuracy: 1e-9)

            // Exact usable-width sum across all 4 rows.
            let full = 11 * unit + 10 * m.keySpacing
            let inner = 10 * unit + 9 * m.keySpacing
            XCTAssertEqual(full, usable, accuracy: 1e-6, "Row 1/4 @\(width)")
            XCTAssertEqual(pitch * m.row2LeadingPitchFraction + inner + pitch * m.row2TrailingPitchFraction,
                           usable, accuracy: 1e-6, "Row 2 @\(width)")
            XCTAssertEqual(pitch * m.row3LeadingPitchFraction + inner + pitch * m.row3TrailingPitchFraction,
                           usable, accuracy: 1e-6, "Row 3 @\(width)")

            // Drawn frames == hit-test frames from GboardZhuyinGeometry.
            let keys = m.zhuyinKeyGeometries(forKeyboardWidth: width)
            XCTAssertEqual(keys.count, 41)
            let rowStarts: [Character: CGFloat] = [
                "1": 0, "q": pitch * m.row2LeadingPitchFraction, "a": pitch * m.row3LeadingPitchFraction, "z": 0,
            ]
            for (ch, x) in rowStarts {
                let frame = try XCTUnwrap(keys.first(where: { $0.char == ch })?.frame)
                XCTAssertEqual(frame.minX, Double(x), accuracy: 1e-9)
                XCTAssertEqual(frame.width, Double(unit), accuracy: 1e-9)
            }
            let lastRow2 = try XCTUnwrap(keys.first(where: { $0.char == "p" })?.frame)
            let lastRow3 = try XCTUnwrap(keys.first(where: { $0.char == ";" })?.frame)
            XCTAssertEqual(lastRow2.maxX + Double(pitch * m.row2TrailingPitchFraction), Double(usable), accuracy: 1e-6)
            XCTAssertEqual(lastRow3.maxX + Double(pitch * m.row3TrailingPitchFraction), Double(usable), accuracy: 1e-6)
            let backspace = m.backspaceFrame(forKeyboardWidth: width)
            XCTAssertEqual(backspace.maxX, Double(usable), accuracy: 1e-6)

            // Row 5 always fits inside the usable width, with a generous spacebar.
            for alignment in IOSZhuyinLayoutAlignment.allCases { for showGlobe in [false, true] {
                let r5 = m.row5Layout(forKeyboardWidth: width, showGlobe: showGlobe, alignment: alignment)
                let gaps = r5.spacing * (showGlobe ? 6 : 5)
                let total = r5.symbolsWidth + r5.languageWidth + r5.commaWidth + r5.globeWidth + r5.periodWidth
                    + r5.returnWidth + r5.spacebarWidth + gaps
                XCTAssertEqual(r5.spacing, 4, "Row 5 shares the Zhuyin 4 pt key gap (Item #160)")
                XCTAssertEqual(total, usable, accuracy: 1e-6, "Row 5 @\(width) globe=\(showGlobe)")
                XCTAssertGreaterThanOrEqual(r5.spacebarWidth, width >= 375 ? 125 : 80, "Row 5 @\(width) globe=\(showGlobe)")
                XCTAssertGreaterThanOrEqual(min(r5.symbolsWidth, r5.languageWidth, r5.commaWidth, r5.periodWidth), 24)
            } }
        }
    }

    func testRow5SpacebarStaysTheWidestKey() {
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonMinWidth, 74)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonRecordingMinWidth, 90)
        XCTAssertGreaterThanOrEqual(GboardKeyboardMetrics.voiceButtonHeight, 32)

        // Spec 080: `EN` in the bottom row takes 40 pt (38 pt with the globe) from the spacebar.
        for alignment in IOSZhuyinLayoutAlignment.allCases { for screenWidth: CGFloat in [375, 393, 402, 440] {
            for (globe, share) in [(false, 0.42), (true, 0.35)] as [(Bool, CGFloat)] {
                let row = GboardKeyboardMetrics.row5Layout(forKeyboardWidth: screenWidth, showGlobe: globe, alignment: alignment)
                XCTAssertGreaterThanOrEqual(row.spacebarWidth / screenWidth, share, "\(alignment) \(screenWidth) globe \(globe)")
                XCTAssertGreaterThan(row.spacebarWidth, row.returnWidth * 1.9)
            }
        } }
        // The English page uses the same layout with the same margin (`IOSEnglishKeyTests` EK3 reads the screen).
        XCTAssertEqual(GboardKeyboardMetrics.englishHorizontalPadding, GboardKeyboardMetrics.horizontalPadding)
    }

    /// Spec 080 EK10: two neighbors of the bottom row meet in the middle of their gap, and the middle has one owner.
    @MainActor
    func testEK10NeighborsMeetInTheMiddleOfTheGap() {
        for spacing: CGFloat in [4, 5] {
            let outsets = EdgeInsets.bottomRowHit(spacing: spacing, rowSpacing: GboardKeyboardMetrics.rowSpacing)
            for (left, right) in [(36, 32), (32, 185), (28.7, 68.7)] as [(CGFloat, CGFloat)] {
                let a = CGRect(x: 10, y: 0, width: left, height: 38), b = CGRect(x: a.maxX + spacing, y: 0, width: right, height: 38)
                let shape = KeyHitShape(outsets: outsets)
                XCTAssertEqual(shape.path(in: a).boundingRect.maxX, shape.path(in: b).boundingRect.minX, accuracy: 1e-9)
                for step in 0 ... 8 {
                    let x = a.maxX + spacing * CGFloat(step) / 8, point = CGPoint(x: x, y: 19)
                    let inLeft = shape.path(in: a).contains(point), inRight = shape.path(in: b).contains(point)
                    XCTAssertNotEqual(inLeft, inRight, "one owner at \(step) of 8")
                    XCTAssertEqual(inRight, step >= 4, "the nearest key at \(step) of 8")
                }
            }
        }
    }

    func testEnglishGiantKeycapProportionsZeroVerticalJumpAndRolloverTracker() throws {
        let m = GboardKeyboardMetrics.self
        XCTAssertEqual(m.englishKeyHeight, 46.25)
        XCTAssertEqual(m.englishRowSpacing, 11)
        XCTAssertEqual(m.englishKeySpacing, 6)
        XCTAssertEqual(m.englishModifierGap, 16)
        XCTAssertEqual(m.englishContentHeight, m.height)
        // 4 English rows (3 letter rows + utility row) == 5 Zhuyin rows: ΔY = 0 on 注 <-> EN.
        XCTAssertEqual(4 * m.englishKeyHeight + 3 * m.englishRowSpacing, 5 * m.keyHeight + 4 * m.rowSpacing, accuracy: 1e-9)

        for width: CGFloat in [320, 375, 390, 402, 420, 430] {
            let keys = m.englishKeyGeometries(forKeyboardWidth: width)
            XCTAssertEqual(keys.count, 26)
            XCTAssertFalse(keys.contains(where: { $0.char.isNumber }), "digits live on ?123 @\(width)")

            let shift = m.englishShiftFrame(forKeyboardWidth: width)
            let backspace = m.englishBackspaceFrame(forKeyboardWidth: width)
            let zFrame = try XCTUnwrap(keys.first(where: { $0.char == "z" })?.frame)
            let mFrame = try XCTUnwrap(keys.first(where: { $0.char == "m" })?.frame)
            let unit = Double(m.englishUnitKeyWidth(forKeyboardWidth: width))
            let modW = Double(m.englishModifierWidth(forKeyboardWidth: width))

            // Shift -> 16 pt gap -> Z..M -> 16 pt gap -> Backspace, all on the Z..M row; row fills usable width.
            XCTAssertEqual(shift.maxX + Double(m.englishModifierGap), zFrame.minX, accuracy: 0.001)
            XCTAssertEqual(mFrame.maxX + Double(m.englishModifierGap), backspace.minX, accuracy: 0.001)
            XCTAssertEqual(mFrame.minY, backspace.minY, accuracy: 0.001)
            XCTAssertEqual(shift.minY, 2 * Double(m.englishKeyHeight + m.englishRowSpacing), accuracy: 1e-9)
            XCTAssertEqual(backspace.maxX, Double(m.usableWidth(forKeyboardWidth: width)), accuracy: 1e-6)
            XCTAssertEqual(backspace.maxY, Double(m.englishThreeRowGridHeight), accuracy: 1e-9)
            XCTAssertGreaterThanOrEqual(modW, unit)
            XCTAssertGreaterThan(unit, 20)

            // Grid touches resolve to the key under the finger across widths (SpatialTouchNormalizer path).
            for ch in [Character("q"), Character("p"), Character("a"), Character("l"), Character("z"), Character("m")] {
                let frame = try XCTUnwrap(keys.first(where: { $0.char == ch })?.frame)
                let sk = try XCTUnwrap(SpatialTouchNormalizer.computeTopKSoftKeys(
                    x: frame.midX, y: frame.midY, keys: keys, unitKeyWidth: unit, keyHeight: GboardEnglishGeometry.keyHeight
                ))
                XCTAssertEqual(sk.keys.first, ch, "@\(width)")
            }
        }

        // Measured 420 pt Gboard reference: ⇧ / ⌫ 47 pt wide with 16 pt gaps, keys 36 pt wide.
        XCTAssertEqual(m.englishUnitKeyWidth(forKeyboardWidth: 420), 36, accuracy: 1e-9)
        XCTAssertEqual(m.englishModifierWidth(forKeyboardWidth: 420), 47, accuracy: 1e-9)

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

    func testSettingsReloadThrottleAllowsAtMostOneReloadPer350ms() {
        var throttle = IOSSettingsReloadThrottle()
        XCTAssertEqual(throttle.minInterval, 0.35)
        XCTAssertTrue(throttle.shouldReload(now: 100.0))      // first keystroke always reloads
        XCTAssertFalse(throttle.shouldReload(now: 100.10))
        XCTAssertFalse(throttle.shouldReload(now: 100.349))
        XCTAssertTrue(throttle.shouldReload(now: 100.36))
        XCTAssertFalse(throttle.shouldReload(now: 100.5))
        // An unconditional reload (appear / 1 s status timer) restarts the window.
        throttle.markReloaded(now: 101.0)
        XCTAssertFalse(throttle.shouldReload(now: 101.2))
        XCTAssertTrue(throttle.shouldReload(now: 101.4))
        // A clock that goes backwards never blocks reloads.
        XCTAssertTrue(throttle.shouldReload(now: 50.0))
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

    func testSettingsABMode_retiredInvisibleTouchKeysRemovedByReset() {
        let suiteName = "com.unknowntpo.taipo.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(settings.keycapLegendMode, .staticDualColor)
        settings.keycapLegendMode = .dynamicAutoSwap
        XCTAssertEqual(settings.keycapLegendMode, .dynamicAutoSwap)

        // Spec 059 PL1: the old border-rewrite switch and its counter are never read; a reset removes them.
        defaults.set(true, forKey: IOSKey2TextSettings.Keys.invisibleTouchEnabled)
        defaults.set(7, forKey: IOSKey2TextSettings.Keys.invisibleTouchRescueCount)
        settings.resetGripCalibration()
        XCTAssertNil(defaults.object(forKey: IOSKey2TextSettings.Keys.invisibleTouchEnabled))
        XCTAssertNil(defaults.object(forKey: IOSKey2TextSettings.Keys.invisibleTouchRescueCount))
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
