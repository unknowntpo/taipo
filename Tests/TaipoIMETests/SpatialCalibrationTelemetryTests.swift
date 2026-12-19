import Foundation
import TaipoIME
import Testing

private let width = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: 402)
private let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402)
private let layout = HSBKeyLayout(keys: keys, gridWidth: width)
private let keyW = keys[0].frame.width, keyH = keys[0].frame.height

private func tap(_ ch: Character, dx: Double, dy: Double) -> TouchOffsetCalibrator.PendingTap {
    let f = keys.first { $0.char == ch }!.frame
    return .init(rawX: f.midX + dx, rawY: f.midY + dy, keyCenterX: f.midX, keyCenterY: f.midY,
                 keyboardWidth: width, unitKeyWidth: keyW, keyHeight: keyH)
}

@Test("SB27: with .twoZone the switch shifts touches exactly like the shipped two-zone path; Secure Input returns the raw point")
func sb27TwoZoneEquivalence() {
    var s = SwitchableSpatialCalibrator(variant: .twoZone, isSecureInput: false)
    // Left half: row 1 (`w`) biased down, row 3 (`x`) biased up, so two-zone averages them out and HSB does not.
    // Right half (`o`): one shared offset.
    for n in 0..<120 {
        let t = [tap("w", dx: 3, dy: 9), tap("x", dx: 3, dy: -9), tap("o", dx: -4, dy: 6)][n % 3]
        s.recordTap(t, layout: layout)
    }
    s.confirmPendingTap()
    #expect(s.twoZone.snapshot.leftCount > 10 && s.twoZone.snapshot.rightCount > 10)
    // The keyboard passed `keyboardWidth` as the two-zone midline; the switch uses `layout.gridWidth`. Same value.
    let legacy = s.twoZone
    for x in stride(from: 0.0, through: width, by: 7.3) {
        for y in stride(from: 0.0, through: 4 * keyH, by: 5.1) {
            let old = legacy.compensatedPoint(x: x, y: y, keyboardWidth: width, unitKeyWidth: keyW, keyHeight: keyH)
            let new = s.resolvePoint(x: x, y: y, keys: keys, layout: layout, unitKeyWidth: keyW, keyHeight: keyH).point
            #expect(old == new, "(\(x), \(y))")
        }
    }
    // Background divergence exists once the two calibrators disagree, and Secure Input never reports it.
    let f = keys.first { $0.char == "w" }!.frame
    var any = false
    for dy in stride(from: 0.0, through: 25.0, by: 0.5) {
        any = any || s.resolvePoint(x: f.midX, y: f.midY + dy, keys: keys, layout: layout, unitKeyWidth: keyW, keyHeight: keyH).diverged
    }
    #expect(any)
    s.setSecureInput(true)
    for dy in stride(from: 0.0, through: 25.0, by: 0.5) {
        let r = s.resolvePoint(x: f.midX, y: f.midY + dy, keys: keys, layout: layout, unitKeyWidth: keyW, keyHeight: keyH)
        #expect(r.point == (x: f.midX, y: f.midY + dy) && !r.diverged)
    }
}

@Test("SB28: trial telemetry holds numbers only, never counts Secure Input and saturates")
func sb28Telemetry() {
    var t = SpatialCalibrationTelemetry(variant: .twoZone)
    #expect(t.backspaceRate == 0 && t.divergenceRate == 0)
    for n in 0..<20 { t.recordTap(diverged: n < 5, isSecureInput: false) }
    for _ in 0..<4 { t.recordBackspace(isSecureInput: false) }
    #expect(t.taps == 20 && t.divergences == 5 && t.backspaces == 4)
    #expect(abs(t.backspaceRate - 0.2) < 1e-12 && abs(t.divergenceRate - 0.25) < 1e-12)
    let frozen = t
    let countedTap = t.recordTap(diverged: true, isSecureInput: true)
    let countedBackspace = t.recordBackspace(isSecureInput: true)
    #expect(!countedTap && !countedBackspace)
    #expect(t == frozen)
    var full = SpatialCalibrationTelemetry(variant: .hierarchical, taps: Int.max, backspaces: Int.max, divergences: Int.max)
    full.recordTap(diverged: true, isSecureInput: false)
    full.recordBackspace(isSecureInput: false)
    #expect(full.taps == Int.max && full.backspaces == Int.max && full.divergences == Int.max)
    let clean = SpatialCalibrationTelemetry(variant: .twoZone, taps: -3, backspaces: -1, divergences: 9)
    #expect(clean.taps == 0 && clean.backspaces == 0 && clean.divergences == 0)
}

private func counts(_ t: SpatialCalibrationTelemetry) -> [Int] { [t.taps, t.backspaces, t.divergences] }

@Test("TC1: each variant keeps its own counts; counting one never changes the other; Secure Input counts nothing")
func tc1TelemetryPair() {
    var pair = SpatialCalibrationTelemetryPair()
    #expect(pair.isEmpty)
    for n in 0..<10 { pair.recordTap(variant: .twoZone, diverged: n < 2, isSecureInput: false) }
    pair.recordBackspace(variant: .twoZone, isSecureInput: false)
    let twoZone = pair.twoZone
    for n in 0..<4 { pair.recordTap(variant: .hierarchical, diverged: n == 0, isSecureInput: false) }
    for _ in 0..<2 { pair.recordBackspace(variant: .hierarchical, isSecureInput: false) }
    #expect(pair.twoZone == twoZone, "the hierarchical side never touches the two-zone counts")
    #expect(counts(pair.twoZone) == [10, 1, 2])
    #expect(counts(pair.hierarchical) == [4, 2, 1])
    #expect(pair[.twoZone].variant == .twoZone && pair[.hierarchical].variant == .hierarchical)
    #expect(abs(pair.hierarchical.backspaceRate - 0.5) < 1e-12 && abs(pair.twoZone.divergenceRate - 0.2) < 1e-12)
    let frozen = pair
    let countedTap = pair.recordTap(variant: .twoZone, diverged: true, isSecureInput: true)
    let countedBackspace = pair.recordBackspace(variant: .hierarchical, isSecureInput: true)
    #expect(!countedTap && !countedBackspace)
    #expect(pair == frozen && !pair.isEmpty)
    let wrongVariant = SpatialCalibrationTelemetryPair(twoZone: SpatialCalibrationTelemetry(variant: .hierarchical, taps: 3))
    #expect(wrongVariant.twoZone.variant == .twoZone && wrongVariant.twoZone.taps == 3)
}

@Test("TC2: the record stores both slots in one JSON value with its generation; a Spec 058 single-slot record reads into its own slot; garbage reads as nil")
func tc2TelemetryRecord() throws {
    var pair = SpatialCalibrationTelemetryPair()
    for _ in 0..<7 { pair.recordTap(variant: .twoZone, diverged: true, isSecureInput: false) }
    pair.recordBackspace(variant: .hierarchical, isSecureInput: false)
    let data = try pair.encodedRecord(generation: 4)
    let json = String(decoding: data, as: UTF8.self)
    #expect(json == #"{"generation":4,"hierarchical":{"backspaces":1,"divergences":0,"taps":0},"twoZone":{"backspaces":0,"divergences":7,"taps":7}}"#, "\(json)")
    let back = try #require(SpatialCalibrationTelemetryPair.decodeRecord(data))
    #expect(back.generation == 4 && back.telemetry == pair)

    let legacy = Data(#"{"generation":2,"variant":"hierarchical","taps":9,"backspaces":3,"divergences":2}"#.utf8)
    let old = try #require(SpatialCalibrationTelemetryPair.decodeRecord(legacy))
    #expect(old.generation == 2)
    #expect(counts(old.telemetry.hierarchical) == [9, 3, 2])
    #expect(old.telemetry.twoZone == SpatialCalibrationTelemetry(variant: .twoZone))
    let legacyTwoZone = Data(#"{"generation":0,"variant":"twoZone","taps":5,"backspaces":1,"divergences":0}"#.utf8)
    #expect(SpatialCalibrationTelemetryPair.decodeRecord(legacyTwoZone)?.telemetry.twoZone.taps == 5)
    #expect(SpatialCalibrationTelemetryPair.decodeRecord(Data("nope".utf8)) == nil)
    let unknown = Data(#"{"generation":1,"variant":"fourTier","taps":5}"#.utf8)
    #expect(SpatialCalibrationTelemetryPair.decodeRecord(unknown)?.telemetry.isEmpty == true)
}
