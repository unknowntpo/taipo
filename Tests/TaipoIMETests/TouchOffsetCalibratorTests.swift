import Foundation
import TaipoCore
import TaipoIME
import Testing

private let airKeyboardWidth: Double = 402.0
private let airGridWidth: Double = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: airKeyboardWidth)
private let airZhuyinKeys: [KeyGeometry] = GboardZhuyinGeometry.makeKeys(keyboardWidth: airKeyboardWidth)
private let airEnglishKeys: [KeyGeometry] = GboardEnglishGeometry.makeKeys(keyboardWidth: airKeyboardWidth)

private func zhuyinKey(_ ch: Character) -> PanelRect {
    airZhuyinKeys.first(where: { $0.char == ch })!.frame
}

private func englishKey(_ ch: Character) -> PanelRect {
    airEnglishKeys.first(where: { $0.char == ch })!.frame
}

@Test("TouchOffsetCalibrator: 60 biased right-thumb taps converge right offset accurately while leaving left at (0, 0)")
func rightThumbConvergenceLeavesLeftUntouched() {
    var calibrator = TouchOffsetCalibrator()
    let targetBiasX = 0.18
    let targetBiasY = 0.12

    // Right-half keys on the 41-key Gboard Taiwan Zhuyin grid (`x >= airGridWidth / 2`).
    let rightKeyChars: [Character] = ["i", "o", "p", "j", "k", "l", ";", "m", ",", "."]
    for i in 0..<60 {
        let frame = zhuyinKey(rightKeyChars[i % rightKeyChars.count])
        let rawX = frame.midX + targetBiasX * frame.width
        let rawY = frame.midY + targetBiasY * frame.height
        #expect(TouchOffsetCalibrator.zone(forX: rawX, keyboardWidth: airGridWidth) == .right)

        let updated = calibrator.observeConfirmedTap(
            rawX: rawX,
            rawY: rawY,
            keyCenterX: frame.midX,
            keyCenterY: frame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: frame.width,
            keyHeight: frame.height
        )
        #expect(updated)
    }

    // With alpha = 0.04 over 60 taps, EWMA reaches 1 - 0.96^60 ≈ 91.4% of true bias.
    let expectedFactor = 1.0 - pow(1.0 - 0.04, 60.0)
    #expect(abs(calibrator.snapshot.rightDx - targetBiasX * expectedFactor) < 1e-9)
    #expect(abs(calibrator.snapshot.rightDy - targetBiasY * expectedFactor) < 1e-9)
    #expect(calibrator.snapshot.rightDx > 0.16 && calibrator.snapshot.rightDx <= 0.18)
    #expect(calibrator.snapshot.rightDy > 0.105 && calibrator.snapshot.rightDy <= 0.12)
    #expect(calibrator.snapshot.rightCount == 60)

    // Left thumb remains strictly untouched at (0, 0).
    #expect(calibrator.snapshot.leftDx == 0.0)
    #expect(calibrator.snapshot.leftDy == 0.0)
    #expect(calibrator.snapshot.leftCount == 0)

    // Verify pre-resolution compensation shifts right-half taps left & up, and leaves left-half untouched.
    let rightSample = zhuyinKey("o")
    let rawRightX = rightSample.midX + targetBiasX * rightSample.width
    let rawRightY = rightSample.midY + targetBiasY * rightSample.height
    let compRight = calibrator.compensatedPoint(
        x: rawRightX,
        y: rawRightY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: rightSample.width,
        keyHeight: rightSample.height
    )
    #expect(abs(compRight.x - rightSample.midX) < 0.02 * rightSample.width)
    #expect(abs(compRight.y - rightSample.midY) < 0.02 * rightSample.height)

    let leftSample = zhuyinKey("e")
    let compLeft = calibrator.compensatedPoint(
        x: leftSample.midX + 3.0,
        y: leftSample.midY + 2.0,
        keyboardWidth: airGridWidth,
        unitKeyWidth: leftSample.width,
        keyHeight: leftSample.height
    )
    #expect(compLeft.x == leftSample.midX + 3.0)
    #expect(compLeft.y == leftSample.midY + 2.0)
}

@Test("TouchOffsetCalibrator + InvisibleTouchResolver: rescues biased border taps that otherwise hit wrong key")
func combinedPipelineRescuesBiasedBorderTaps() throws {
    let resolver = try InvisibleTouchResolver(lexicon: Lexicon.bundled())
    var calibrator = TouchOffsetCalibrator()

    // Simulate a user whose right thumb consistently hits +0.22w right and +0.12h below key centers.
    let rightKeys: [Character] = ["i", "o", "p", "k", "l", "m", ","]
    for i in 0..<80 {
        let frame = zhuyinKey(rightKeys[i % rightKeys.count])
        calibrator.observeConfirmedTap(
            rawX: frame.midX + 0.22 * frame.width,
            rawY: frame.midY + 0.12 * frame.height,
            keyCenterX: frame.midX,
            keyCenterY: frame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: frame.width,
            keyHeight: frame.height
        )
    }

    // Now the user aims near the right edge of 'k' (ㄜ) at a fresh syllable boundary (""):
    // combined with their +0.22w right-thumb grip bias, the raw touch lands literally INSIDE 'l' (ㄠ)'s hitbox!
    let kFrame = zhuyinKey("k")
    let lFrame = zhuyinKey("l")
    let biasedRawX = lFrame.minX + 1.5
    let biasedRawY = kFrame.midY + 0.12 * kFrame.height
    #expect(lFrame.contains(x: biasedRawX, y: biasedRawY))

    // Without Tier 1 grip compensation, raw touch resolves to the wrong key 'l'.
    let uncompensated = try #require(resolver.resolve(
        x: biasedRawX,
        y: biasedRawY,
        keys: airZhuyinKeys,
        rawBuffer: "",
        isSecureInput: false
    ))
    #expect(uncompensated.key == "l")

    // With Tier 1 grip compensation placed in front of InvisibleTouchResolver, raw touch shifts
    // back onto 'k' and resolves accurately!
    let comp = calibrator.compensatedPoint(
        x: biasedRawX,
        y: biasedRawY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: kFrame.width,
        keyHeight: kFrame.height
    )
    let compensated = try #require(resolver.resolve(
        x: comp.x,
        y: comp.y,
        keys: airZhuyinKeys,
        rawBuffer: "",
        isSecureInput: false
    ))
    #expect(compensated.key == "k")

    // Dimensionless relative offset also transfers cleanly to the 26-key English board (wider keys).
    let enGridWidth = GboardEnglishGeometry.usableWidth(forKeyboardWidth: airKeyboardWidth)
    let enK = englishKey("k")
    let enL = englishKey("l")
    let enBiasedX = enL.minX + 1.5
    let enBiasedY = enK.midY + 0.12 * enK.height
    #expect(enL.contains(x: enBiasedX, y: enBiasedY))

    let enRaw = try #require(resolver.resolve(
        x: enBiasedX,
        y: enBiasedY,
        keys: airEnglishKeys,
        rawBuffer: "",
        isSecureInput: false,
        mode: .englishOnly
    ))
    #expect(enRaw.key == "l")

    let enComp = calibrator.compensatedPoint(
        x: enBiasedX,
        y: enBiasedY,
        keyboardWidth: enGridWidth,
        unitKeyWidth: enK.width,
        keyHeight: enK.height
    )
    let enFixed = try #require(resolver.resolve(
        x: enComp.x,
        y: enComp.y,
        keys: airEnglishKeys,
        rawBuffer: "",
        isSecureInput: false,
        mode: .englishOnly
    ))
    #expect(enFixed.key == "k")
}

@Test("TouchOffsetCalibrator: extreme outliers (+2.0w) are ignored and offsets NEVER exceed ±0.25")
func antiDriftOutlierRejectionAndHardClamp() {
    var calibrator = TouchOffsetCalibrator()
    let oFrame = zhuyinKey("o")
    let eFrame = zhuyinKey("e")

    // 1. Wild outliers (> 0.65 key sizes) are completely ignored.
    let outlierDeltas: [(Double, Double)] = [
        (2.0, 0.0),
        (-2.0, 0.0),
        (0.0, 2.0),
        (0.66, 0.0),
        (0.0, -0.66),
        (.nan, 0.1),
        (0.1, .infinity),
    ]
    for (dx, dy) in outlierDeltas {
        let accepted = calibrator.observeConfirmedTap(
            rawX: oFrame.midX + dx * oFrame.width,
            rawY: oFrame.midY + dy * oFrame.height,
            keyCenterX: oFrame.midX,
            keyCenterY: oFrame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: oFrame.width,
            keyHeight: oFrame.height
        )
        #expect(!accepted)
    }
    #expect(calibrator.snapshot == .zero)

    // 2. Even 250 consecutive taps at +0.60w / -0.60h (inside acceptance gate) MUST clamp at ±0.25.
    for _ in 0..<250 {
        let acceptedRight = calibrator.observeConfirmedTap(
            rawX: oFrame.midX + 0.60 * oFrame.width,
            rawY: oFrame.midY - 0.60 * oFrame.height,
            keyCenterX: oFrame.midX,
            keyCenterY: oFrame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: oFrame.width,
            keyHeight: oFrame.height
        )
        #expect(acceptedRight)

        let acceptedLeft = calibrator.observeConfirmedTap(
            rawX: eFrame.midX - 0.60 * eFrame.width,
            rawY: eFrame.midY + 0.60 * eFrame.height,
            keyCenterX: eFrame.midX,
            keyCenterY: eFrame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: eFrame.width,
            keyHeight: eFrame.height
        )
        #expect(acceptedLeft)
    }

    #expect(calibrator.snapshot.rightDx == 0.25)
    #expect(calibrator.snapshot.rightDy == -0.25)
    #expect(calibrator.snapshot.leftDx == -0.25)
    #expect(calibrator.snapshot.leftDy == 0.25)
    #expect(abs(calibrator.snapshot.rightDx) <= 0.25)
    #expect(abs(calibrator.snapshot.rightDy) <= 0.25)
    #expect(abs(calibrator.snapshot.leftDx) <= 0.25)
    #expect(abs(calibrator.snapshot.leftDy) <= 0.25)

    // 3. Sanitizing corrupt persisted snapshots enforces [-0.25, +0.25] & non-negative counts.
    let corrupt = TouchOffsetCalibrator.Snapshot(
        leftDx: 9.5,
        leftDy: .nan,
        rightDx: -3.2,
        rightDy: .infinity,
        leftCount: -4,
        rightCount: 12
    )
    let safeCalibrator = TouchOffsetCalibrator(snapshot: corrupt)
    #expect(safeCalibrator.snapshot.leftDx == 0.25)
    #expect(safeCalibrator.snapshot.leftDy == 0.0)
    #expect(safeCalibrator.snapshot.rightDx == -0.25)
    #expect(safeCalibrator.snapshot.rightDy == 0.0)
    #expect(safeCalibrator.snapshot.leftCount == 0)
    #expect(safeCalibrator.snapshot.rightCount == 12)
}

@Test("TouchOffsetCalibrator: smooth warmup ramp scales from 0% to 100% over first 10 taps")
func warmupGateScalesSmoothly() {
    var calibrator = TouchOffsetCalibrator()
    let oFrame = zhuyinKey("o")

    #expect(calibrator.warmupScale(for: .right) == 0.0)

    for step in 1...15 {
        calibrator.observeConfirmedTap(
            rawX: oFrame.midX + 0.20 * oFrame.width,
            rawY: oFrame.midY,
            keyCenterX: oFrame.midX,
            keyCenterY: oFrame.midY,
            keyboardWidth: airGridWidth,
            unitKeyWidth: oFrame.width,
            keyHeight: oFrame.height
        )
        let expectedScale = min(1.0, Double(step) / 10.0)
        #expect(abs(calibrator.warmupScale(for: .right) - expectedScale) < 1e-12)
    }
    #expect(calibrator.warmupScale(for: .right) == 1.0)
    #expect(calibrator.warmupScale(for: .left) == 0.0)
}

@Test("TouchOffsetCalibrator: immediate Backspace cancels pending tap and NEVER poisons offsets")
func backspaceUndoPreventsPoisoning() {
    var calibrator = TouchOffsetCalibrator()
    let oFrame = zhuyinKey("o")
    let eFrame = zhuyinKey("e")

    // Tap 1: biased typo on right half, immediately undone by Backspace.
    let typoTap = TouchOffsetCalibrator.PendingTap(
        rawX: oFrame.midX + 0.55 * oFrame.width,
        rawY: oFrame.midY + 0.55 * oFrame.height,
        keyCenterX: oFrame.midX,
        keyCenterY: oFrame.midY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: oFrame.width,
        keyHeight: oFrame.height
    )
    let r1 = calibrator.recordTap(typoTap)
    #expect(!r1)
    #expect(calibrator.pendingTap == typoTap)
    #expect(calibrator.snapshot == .zero)

    // Immediate Backspace cancels pending tap; subsequent commit confirms nothing.
    calibrator.cancelPendingTap()
    #expect(calibrator.pendingTap == nil)
    let c0 = calibrator.confirmPendingTap()
    #expect(!c0)
    #expect(calibrator.snapshot == .zero)

    // Sequence: Good left tap -> Typo right tap -> Backspace -> Good left tap -> Commit.
    // Only the two good left taps should update; right zone MUST remain 0.
    let goodLeftTap = TouchOffsetCalibrator.PendingTap(
        rawX: eFrame.midX - 0.15 * eFrame.width,
        rawY: eFrame.midY + 0.10 * eFrame.height,
        keyCenterX: eFrame.midX,
        keyCenterY: eFrame.midY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: eFrame.width,
        keyHeight: eFrame.height
    )
    let r2 = calibrator.recordTap(goodLeftTap)
    #expect(!r2)                                      // stages goodLeft #1
    let r3 = calibrator.recordTap(typoTap)
    #expect(r3)                                       // confirms goodLeft #1, stages typo
    calibrator.cancelPendingTap()                     // Backspace discards typo!
    let r4 = calibrator.recordTap(goodLeftTap)
    #expect(!r4)                                      // stages goodLeft #2 (nothing prior to confirm)
    let c1 = calibrator.confirmPendingTap()
    #expect(c1)                                       // Commit confirms goodLeft #2

    #expect(calibrator.snapshot.leftCount == 2)
    #expect(calibrator.snapshot.leftDx < 0.0)
    #expect(calibrator.snapshot.leftDy > 0.0)
    #expect(calibrator.snapshot.rightCount == 0)
    #expect(calibrator.snapshot.rightDx == 0.0)
    #expect(calibrator.snapshot.rightDy == 0.0)
}

@Test("TouchOffsetCalibrator: Secure Input red line NEVER updates offsets and NEVER shifts coordinates")
func secureInputRedLineNeverUpdatesOrShifts() {
    // Seed calibrator with strong non-zero learned offsets on both thumbs.
    let seeded = TouchOffsetCalibrator.Snapshot(
        leftDx: -0.20,
        leftDy: 0.15,
        rightDx: 0.22,
        rightDy: -0.14,
        leftCount: 40,
        rightCount: 40
    )
    var calibrator = TouchOffsetCalibrator(snapshot: seeded)

    let oFrame = zhuyinKey("o")
    let eFrame = zhuyinKey("e")

    // 1. compensatedPoint with isSecureInput == true MUST return exact raw (x, y).
    let rawRight = (x: oFrame.midX + 6.0, y: oFrame.midY - 4.0)
    let secureRight = calibrator.compensatedPoint(
        x: rawRight.x,
        y: rawRight.y,
        keyboardWidth: airGridWidth,
        unitKeyWidth: oFrame.width,
        keyHeight: oFrame.height,
        isSecureInput: true
    )
    #expect(secureRight.x == rawRight.x)
    #expect(secureRight.y == rawRight.y)

    let rawLeft = (x: eFrame.midX - 5.0, y: eFrame.midY + 3.0)
    let secureLeft = calibrator.compensatedPoint(
        x: rawLeft.x,
        y: rawLeft.y,
        keyboardWidth: airGridWidth,
        unitKeyWidth: eFrame.width,
        keyHeight: eFrame.height,
        isSecureInput: true
    )
    #expect(secureLeft.x == rawLeft.x)
    #expect(secureLeft.y == rawLeft.y)

    // 2. observeConfirmedTap / recordTap / confirmPendingTap with isSecureInput == true NEVER mutate snapshot.
    let secObserved = calibrator.observeConfirmedTap(
        rawX: oFrame.midX + 0.10 * oFrame.width,
        rawY: oFrame.midY + 0.10 * oFrame.height,
        keyCenterX: oFrame.midX,
        keyCenterY: oFrame.midY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: oFrame.width,
        keyHeight: oFrame.height,
        isSecureInput: true
    )
    #expect(!secObserved)

    let tap = TouchOffsetCalibrator.PendingTap(
        rawX: oFrame.midX + 0.10 * oFrame.width,
        rawY: oFrame.midY + 0.10 * oFrame.height,
        keyCenterX: oFrame.midX,
        keyCenterY: oFrame.midY,
        keyboardWidth: airGridWidth,
        unitKeyWidth: oFrame.width,
        keyHeight: oFrame.height
    )
    let secRecorded = calibrator.recordTap(tap, isSecureInput: true)
    #expect(!secRecorded)
    #expect(calibrator.pendingTap == nil)
    let secConfirmed = calibrator.confirmPendingTap(isSecureInput: true)
    #expect(!secConfirmed)
    #expect(calibrator.snapshot == seeded)
}

@Test("TouchOffsetCalibrator: Snapshot Codable round-trip persists ONLY numeric fields and reset() zeros state")
func snapshotCodableAndReset() throws {
    let original = TouchOffsetCalibrator.Snapshot(
        leftDx: -0.075,
        leftDy: 0.042,
        rightDx: 0.165,
        rightDy: 0.098,
        leftCount: 17,
        rightCount: 34
    )
    let data = try JSONEncoder().encode(original)
    let decoded = try JSONDecoder().decode(TouchOffsetCalibrator.Snapshot.self, from: data)
    #expect(decoded == original)

    // Verify JSON contains strictly the 6 numeric keys (zero user text).
    let jsonObject = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(Set(jsonObject.keys) == ["leftDx", "leftDy", "rightDx", "rightDy", "leftCount", "rightCount"])

    var calibrator = TouchOffsetCalibrator(snapshot: decoded)
    calibrator.reset()
    #expect(calibrator.snapshot == .zero)
    #expect(calibrator.pendingTap == nil)
}
