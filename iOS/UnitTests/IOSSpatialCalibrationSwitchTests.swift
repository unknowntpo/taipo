import Foundation
@testable import Taipo
import TaipoCore
import TaipoIME
import TaipoIOSShared
import UIKit
import XCTest

/// Spec 058 SB27/SB28: the trial switch settings (numbers only, two-zone default, `persistedData()` only).
final class IOSSpatialCalibrationSettingsTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "SpatialCalibrationSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    func testSB27_variantDefaultsToTwoZoneAndUnknownValuesFallBack() {
        let defaults = freshDefaults()
        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(settings.spatialCalibrationVariant, .twoZone)
        settings.spatialCalibrationVariant = .hierarchical
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).spatialCalibrationVariant, .hierarchical)
        defaults.set("fourTier", forKey: IOSKey2TextSettings.Keys.spatialCalibrationVariant)
        XCTAssertEqual(settings.spatialCalibrationVariant, .twoZone)
    }

    func testSB27_hierarchicalStateRoundTripsThroughPersistedDataAndResetClearsBoth() throws {
        let defaults = freshDefaults()
        let settings = IOSKey2TextSettings(defaults: defaults)
        let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402)
        let layout = HSBKeyLayout(keys: keys, gridWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: 402))
        var hsb = HierarchicalSpatialCalibrator()
        for _ in 0..<12 {
            let obs = hsb.observation(rawX: keys[13].frame.midX + 3, rawY: keys[13].frame.midY + 8, keyIndex: 13,
                                      layout: layout, isSecureInput: false)!
            hsb.observe(obs, isSecureInput: false)
        }
        settings.writeHierarchicalCalibration(hsb)
        let stored = try XCTUnwrap(settings.storedHierarchicalCalibrationData)
        XCTAssertEqual(stored, try hsb.persistedData())
        XCTAssertEqual(settings.readHierarchicalCalibrationSnapshot(), hsb.snapshot.persistable())
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("keys"))

        var telemetry = SpatialCalibrationTelemetryPair()
        telemetry.recordTap(variant: .hierarchical, diverged: true, isSecureInput: false)
        telemetry.recordTap(variant: .twoZone, diverged: false, isSecureInput: false)
        settings.writeSpatialCalibrationTelemetry(telemetry)
        XCTAssertEqual(settings.readSpatialCalibrationTelemetry(), telemetry)
        settings.writeGripCalibrationSnapshot(.init(leftDx: 0.1, leftCount: 9))

        let generation = settings.gripCalibrationResetGeneration
        settings.resetGripCalibration()
        XCTAssertNil(defaults.data(forKey: IOSKey2TextSettings.Keys.hierarchicalCalibrationRecord))
        XCTAssertFalse(settings.hasHierarchicalCalibrationData)
        XCTAssertEqual(settings.readHierarchicalCalibrationSnapshot(), .empty)
        XCTAssertEqual(settings.readGripCalibrationSnapshot(), .zero)
        XCTAssertTrue(settings.readSpatialCalibrationTelemetry().isEmpty, "a reset clears both slots")
        XCTAssertEqual(settings.gripCalibrationResetGeneration, generation + 1)
    }

    private func sampleHSB() -> HierarchicalSpatialCalibrator {
        let keys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402)
        let layout = HSBKeyLayout(keys: keys, gridWidth: GboardZhuyinGeometry.usableWidth(forKeyboardWidth: 402))
        var hsb = HierarchicalSpatialCalibrator()
        for _ in 0..<12 {
            hsb.observe(hsb.observation(rawX: keys[13].frame.midX + 3, rawY: keys[13].frame.midY + 8, keyIndex: 13,
                                        layout: layout, isSecureInput: false)!, isSecureInput: false)
        }
        return hsb
    }

    func testSB32_staleGenerationWritesNothing_legacySplitTwoZoneStaysValidUntilARecordExists() throws {
        let defaults = freshDefaults()
        let settings = IOSKey2TextSettings(defaults: defaults)
        // Split two-zone keys from before Spec 058 have no stamp: they stay valid (shipped users keep them).
        defaults.set(0.1, forKey: IOSKey2TextSettings.Keys.gripCalibrationLeftDx)
        defaults.set(7, forKey: IOSKey2TextSettings.Keys.gripCalibrationLeftCount)
        XCTAssertEqual(settings.readGripCalibrationSnapshot().leftCount, 7)
        // A split stamp of another generation reads as zero.
        defaults.set(settings.gripCalibrationResetGeneration + 5, forKey: IOSKey2TextSettings.Keys.gripCalibrationDataGeneration)
        XCTAssertEqual(settings.readGripCalibrationSnapshot(), .zero)
        defaults.removeObject(forKey: IOSKey2TextSettings.Keys.gripCalibrationDataGeneration)
        // Once a record exists, the split keys are never read again.
        XCTAssertTrue(settings.writeGripCalibrationSnapshot(.init(leftDx: 0.2, leftCount: 9)))
        XCTAssertEqual(settings.readGripCalibrationSnapshot().leftCount, 9)

        let hsb = sampleHSB()
        var telemetry = SpatialCalibrationTelemetryPair()
        telemetry.recordBackspace(variant: .hierarchical, isSecureInput: false)
        let oldGen = settings.gripCalibrationResetGeneration
        settings.resetGripCalibration()   // the App resets while a keyboard still holds `oldGen`
        XCTAssertNil(defaults.object(forKey: IOSKey2TextSettings.Keys.gripCalibrationLeftDx), "a reset clears split keys")

        // A keyboard that checked the old generation writes nothing.
        let before = IOSKey2TextSettings.calibrationWriteCountForTesting
        XCTAssertFalse(settings.writeGripCalibrationSnapshot(.init(leftDx: 0.2, leftCount: 9), generation: oldGen))
        XCTAssertFalse(settings.writeHierarchicalCalibration(hsb, generation: oldGen))
        XCTAssertFalse(settings.writeSpatialCalibrationTelemetry(telemetry, generation: oldGen))
        XCTAssertEqual(IOSKey2TextSettings.calibrationWriteCountForTesting, before)
        XCTAssertEqual(settings.readGripCalibrationSnapshot(), .zero)
        XCTAssertFalse(settings.hasHierarchicalCalibrationData)
        XCTAssertFalse(settings.hasSpatialCalibrationTelemetry)

        // The current generation reads back.
        XCTAssertTrue(settings.writeSpatialCalibrationTelemetry(telemetry, generation: oldGen + 1))
        XCTAssertEqual(settings.readSpatialCalibrationTelemetry(), telemetry)
        XCTAssertTrue(settings.writeHierarchicalCalibration(hsb, generation: oldGen + 1))
        XCTAssertEqual(settings.readHierarchicalCalibrationSnapshot(), hsb.snapshot.persistable())

        // Unshipped split HSB and telemetry keys are never read.
        settings.resetGripCalibration()
        defaults.set(try hsb.persistedData(), forKey: IOSKey2TextSettings.Keys.hierarchicalCalibrationData)
        defaults.set(settings.gripCalibrationResetGeneration, forKey: IOSKey2TextSettings.Keys.hierarchicalCalibrationGeneration)
        defaults.set(3, forKey: IOSKey2TextSettings.Keys.spatialTelemetryBackspaces)
        defaults.set(settings.gripCalibrationResetGeneration, forKey: IOSKey2TextSettings.Keys.spatialTelemetryGeneration)
        XCTAssertFalse(settings.hasHierarchicalCalibrationData)
        XCTAssertFalse(settings.hasSpatialCalibrationTelemetry)
    }

    /// A keyboard write passes its generation check, then the App resets (bump, zero record, removals) before
    /// the keyboard's single `set` lands. The late value carries the old generation: every read is empty.
    func testSB32_resetLandingBetweenCheckAndStore_readsEmptyForAllThreeRecords() throws {
        let defaults = freshDefaults()
        let keyboard = IOSKey2TextSettings(defaults: defaults)
        let app = IOSKey2TextSettings(defaults: defaults)
        defer { IOSKey2TextSettings.beforeCalibrationStoreForTesting = nil }
        let hsb = sampleHSB()
        var telemetry = SpatialCalibrationTelemetryPair()
        for _ in 0..<17 { telemetry.recordTap(variant: .hierarchical, diverged: false, isSecureInput: false) }
        telemetry.recordBackspace(variant: .hierarchical, isSecureInput: false)
        let stale = TouchOffsetCalibrator.Snapshot(leftDx: 0.15, leftCount: 17)
        let gen = keyboard.gripCalibrationResetGeneration

        func raceReset(_ write: () -> Bool) {
            var resets = 0
            IOSKey2TextSettings.beforeCalibrationStoreForTesting = {
                IOSKey2TextSettings.beforeCalibrationStoreForTesting = nil   // the reset's own zero write passes
                app.resetGripCalibration()
                resets += 1
            }
            XCTAssertTrue(write(), "the check passed before the reset")
            XCTAssertEqual(resets, 1)
        }
        raceReset { keyboard.writeGripCalibrationSnapshot(stale, generation: gen) }
        XCTAssertEqual(app.readGripCalibrationSnapshot(), .zero, "never the stale leftDx 0.15 / leftCount 17")
        raceReset { keyboard.writeHierarchicalCalibration(hsb, generation: gen + 1) }
        XCTAssertEqual(app.readHierarchicalCalibrationSnapshot(), .empty)
        XCTAssertFalse(app.hasHierarchicalCalibrationData)
        raceReset { keyboard.writeSpatialCalibrationTelemetry(telemetry, generation: gen + 2) }
        XCTAssertFalse(app.hasSpatialCalibrationTelemetry)
        XCTAssertTrue(app.readSpatialCalibrationTelemetry().isEmpty)
        XCTAssertEqual(app.gripCalibrationResetGeneration, gen + 3)
        XCTAssertEqual(app.readGripCalibrationSnapshot(), .zero)

        // A writer of the new generation reads back.
        XCTAssertTrue(keyboard.writeGripCalibrationSnapshot(stale, generation: gen + 3))
        XCTAssertEqual(app.readGripCalibrationSnapshot(), stale.sanitized())
        XCTAssertTrue(keyboard.writeHierarchicalCalibration(hsb, generation: gen + 3))
        XCTAssertEqual(app.readHierarchicalCalibrationSnapshot(), hsb.snapshot.persistable())
    }

    /// The reset button stays enabled while ANY trial count is stored, including Backspaces alone.
    @MainActor
    func testSB27_resetButtonCountsBackspaceOnlyTelemetry() {
        var backspaceOnly = SpatialCalibrationTelemetryPair()
        backspaceOnly.recordBackspace(variant: .twoZone, isSecureInput: false)
        XCTAssertFalse(AppModel.hasNoGripCalibration(.zero, hasHierarchicalData: false, telemetry: backspaceOnly))
        XCTAssertTrue(AppModel.hasNoGripCalibration(.zero, hasHierarchicalData: false,
                                                    telemetry: SpatialCalibrationTelemetryPair()))
        XCTAssertFalse(AppModel.hasNoGripCalibration(.zero, hasHierarchicalData: true,
                                                     telemetry: SpatialCalibrationTelemetryPair()))
    }

    /// Spec 059 TC2: a Spec 058 single-slot record (shipped in 202612161424) reads into its own slot.
    func testTC2_legacySingleSlotRecordReadsIntoItsOwnSlot_newRecordHoldsBoth() throws {
        let defaults = freshDefaults()
        let settings = IOSKey2TextSettings(defaults: defaults)
        let gen = settings.gripCalibrationResetGeneration
        defaults.set(Data(#"{"generation":\#(gen),"variant":"hierarchical","taps":12,"backspaces":2,"divergences":1}"#.utf8),
                     forKey: IOSKey2TextSettings.Keys.spatialTelemetryRecord)
        var t = settings.readSpatialCalibrationTelemetry()
        XCTAssertEqual([t.hierarchical.taps, t.hierarchical.backspaces, t.hierarchical.divergences], [12, 2, 1])
        XCTAssertEqual(t.twoZone.taps, 0)
        t.recordTap(variant: .twoZone, diverged: false, isSecureInput: false)
        XCTAssertTrue(settings.writeSpatialCalibrationTelemetry(t))
        let json = String(decoding: try XCTUnwrap(defaults.data(forKey: IOSKey2TextSettings.Keys.spatialTelemetryRecord)), as: UTF8.self)
        XCTAssertTrue(json.contains("\"twoZone\"") && json.contains("\"hierarchical\"") && !json.contains("variant"), json)
        XCTAssertEqual(settings.readSpatialCalibrationTelemetry(), t)
        settings.resetGripCalibration()
        XCTAssertTrue(settings.readSpatialCalibrationTelemetry().isEmpty)
    }

    /// Spec 059 TC3: the comparison rows show numbers only.
    @MainActor
    func testTC3_comparisonRowFormat() {
        var pair = SpatialCalibrationTelemetryPair()
        for n in 0..<40 { pair.recordTap(variant: .hierarchical, diverged: n < 3, isSecureInput: false) }
        pair.recordBackspace(variant: .hierarchical, isSecureInput: false)
        XCTAssertEqual(CalibrationStatsPage.format(pair.hierarchical), "40 擊 · 退格率 2.5% · 分歧率 7.5%")
        XCTAssertEqual(CalibrationStatsPage.format(pair.twoZone), "0 擊 · 退格率 0.0% · 分歧率 0.0%")
        XCTAssertEqual(CalibrationStatsPage.title(.twoZone), "標準（2 區）")
        XCTAssertEqual(CalibrationStatsPage.title(.hierarchical), "進階分層")
    }
}

/// Spec 058 SB27/SB30/SB31: `KeyboardModel` wiring of `SwitchableSpatialCalibrator`.
@MainActor
final class IOSKeyboardSpatialCalibrationTests: XCTestCase {
    private let settings = IOSKey2TextSettings()
    private var saved: [String: Any?] = [:]
    private var window: UIWindow!
    private var vc: KeyboardViewController!
    private static let keys = [
        IOSKey2TextSettings.Keys.spatialCalibrationVariant, IOSKey2TextSettings.Keys.hierarchicalCalibrationData,
        IOSKey2TextSettings.Keys.gripCalibrationRecord, IOSKey2TextSettings.Keys.hierarchicalCalibrationRecord,
        IOSKey2TextSettings.Keys.spatialTelemetryRecord,
        IOSKey2TextSettings.Keys.spatialTelemetryVariant, IOSKey2TextSettings.Keys.spatialTelemetryTaps,
        IOSKey2TextSettings.Keys.spatialTelemetryBackspaces, IOSKey2TextSettings.Keys.spatialTelemetryDivergences,
        IOSKey2TextSettings.Keys.gripCalibrationEnabled, IOSKey2TextSettings.Keys.key2textEnabled,
        IOSKey2TextSettings.Keys.gripCalibrationLeftDx, IOSKey2TextSettings.Keys.gripCalibrationLeftDy,
        IOSKey2TextSettings.Keys.gripCalibrationRightDx, IOSKey2TextSettings.Keys.gripCalibrationRightDy,
        IOSKey2TextSettings.Keys.gripCalibrationLeftCount, IOSKey2TextSettings.Keys.gripCalibrationRightCount,
        IOSKey2TextSettings.Keys.gripCalibrationDataGeneration, IOSKey2TextSettings.Keys.hierarchicalCalibrationGeneration,
        IOSKey2TextSettings.Keys.spatialTelemetryGeneration, IOSKey2TextSettings.Keys.invisibleTouchRescueCount,
    ]
    private let zhKeys = GboardZhuyinGeometry.makeKeys(keyboardWidth: 402)
    private let zhWidth = GboardZhuyinGeometry.usableWidth(forKeyboardWidth: 402)
    private var signature: String { HSBKeyLayout(keys: zhKeys, gridWidth: zhWidth).signature }

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        let d = IOSAppGroup.defaults
        saved = Dictionary(uniqueKeysWithValues: Self.keys.map { ($0, d.object(forKey: $0)) })
        settings.resetGripCalibration()
        settings.spatialCalibrationVariant = .twoZone
        settings.gripCalibrationEnabled = true
        settings.key2textEnabled = false
    }

    override func tearDown() async throws {
        if vc != nil { hide() }
        window?.rootViewController = nil
        window?.isHidden = true
        KeyboardViewController.resetAttachedControllersForTesting()
        let d = IOSAppGroup.defaults
        for (key, value) in saved {
            if let value { d.set(value, forKey: key) } else { d.removeObject(forKey: key) }
        }
    }

    /// Shows the keyboard (a new `KeyboardModel` after `hide()`), in a normal field.
    private func show() throws -> KeyboardModel {
        if vc == nil {
            // Created on first show, so the model reads the settings each test writes first.
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            vc = KeyboardViewController()
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
        }
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.secureInputOverrideForTesting = false
        model.appeared()
        return model
    }

    /// Closes the keyboard: `disappeared` runs and the model is freed (Spec 053 MF11).
    private func hide() {
        vc.beginAppearanceTransition(false, animated: false)
        vc.endAppearanceTransition()
    }

    private func type(_ model: KeyboardModel, _ ch: Character, dy: Double) {
        let f = zhKeys.first { $0.char == ch }!.frame
        guard let r = model.resolveZhuyinTouch(x: f.midX, y: f.midY + dy, keys: zhKeys, keyboardWidth: zhWidth) else {
            return XCTFail("no key at \(ch)")
        }
        model.commitResolvedZhuyinTouch(r)
    }

    /// Stored trial state on disk: two-zone counts, hierarchical bytes, telemetry counts.
    private func disk() -> (TouchOffsetCalibrator.Snapshot, Data?, SpatialCalibrationTelemetryPair) {
        (settings.readGripCalibrationSnapshot(),
         settings.storedHierarchicalCalibrationData,
         settings.readSpatialCalibrationTelemetry())
    }

    private var writes: Int { IOSKey2TextSettings.calibrationWriteCountForTesting }

    func testSB27_TC1_defaultTwoZoneWritesNoHierarchicalData_countsOnlyItsOwnTelemetrySlot() throws {
        let model = try show()
        XCTAssertEqual(model.spatialCalibrator.variant, .twoZone)
        for n in 0..<40 { type(model, n.isMultiple(of: 2) ? "w" : "x", dy: n.isMultiple(of: 2) ? 8 : -3) }
        model.pressDirectBackspace()
        type(model, "w", dy: 8)
        model.disappeared(commitToHost: false)   // keyboard closes: confirms the staged tap, force-persists two-zone
        model.appeared()
        XCTAssertGreaterThan(model.spatialCalibrator.twoZone.snapshot.leftCount, 30)
        // HSB still learns in memory (warm for a later opt-in) but nothing of it reaches disk.
        XCTAssertNotNil(model.spatialCalibrator.hierarchical.snapshot.tables[signature])
        // Spec 059 TC1: the two-zone slot counts its own taps and Backspace; the hierarchical slot stays zero.
        XCTAssertEqual(model.spatialTelemetry.twoZone.taps, 41)
        XCTAssertEqual(model.spatialTelemetry.twoZone.backspaces, 1)
        XCTAssertEqual(model.spatialTelemetry.hierarchical, SpatialCalibrationTelemetry(variant: .hierarchical))
        let (twoZoneDisk, hsbDisk, telemetryDisk) = disk()
        XCTAssertEqual(twoZoneDisk, model.spatialCalibrator.twoZone.snapshot.sanitized())
        XCTAssertNil(hsbDisk)
        XCTAssertFalse(settings.hasHierarchicalCalibrationData)
        XCTAssertEqual(telemetryDisk, model.spatialTelemetry, "closing the keyboard force-writes both slots")
    }

    func testSB27_secureInputWritesNothing_fieldChangeBeforeCommit_variantSwitchDeferred_closeInSecureField() throws {
        settings.key2textEnabled = true   // the engine's own telemetry must stay silent too
        let model = try show()
        for n in 0..<12 { type(model, n.isMultiple(of: 2) ? "w" : "k", dy: 8) }
        XCTAssertNotNil(model.spatialCalibrator.twoZone.pendingTap)
        let before = (model.spatialCalibrator, model.spatialTelemetry, disk())
        let baseline = writes
        KeyboardModel.key2TextEngine.drainWorkerForTesting()  // a write from the ordinary field before
        let engineBaseline = KeyboardModel.key2TextEngine.telemetryWriteCountForTesting

        // 1. Resolved in a normal field, committed after the host switched to a secure field.
        let f = zhKeys.first { $0.char == "w" }!.frame
        let r = try XCTUnwrap(model.resolveZhuyinTouch(x: f.midX, y: f.midY + 8, keys: zhKeys, keyboardWidth: zhWidth))
        model.secureInputOverrideForTesting = true
        model.commitResolvedZhuyinTouch(r)
        XCTAssertTrue(model.spatialCalibrator.isSecureInput)
        XCTAssertNil(model.spatialCalibrator.twoZone.pendingTap)
        XCTAssertNil(model.spatialCalibrator.hierarchical.pendingTap)
        XCTAssertEqual(writes, baseline, "commit after a field change writes nothing")

        // 2. Variant switched in the App while the secure field is shown: not applied, nothing written.
        settings.spatialCalibrationVariant = .hierarchical
        model.refreshStatus()
        model.appeared()
        XCTAssertEqual(model.spatialCalibrator.variant, .twoZone)
        XCTAssertEqual(writes, baseline, "a variant switch in a secure field writes nothing")
        settings.key2textEnabled = false
        model.refreshStatus()
        settings.key2textEnabled = true
        model.refreshStatus()

        // 3. Typing, Backspace and Return in the secure field (English page), then closing the keyboard
        //    while the proxy no longer reports the field (override false = upgrade-only sync keeps it secure).
        let englishKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: 402)
        let englishWidth = GboardEnglishGeometry.usableWidth(forKeyboardWidth: 402)
        for ch in Array("asdfgh") {
            let e = try XCTUnwrap(englishKeys.first { $0.char == ch }).frame
            let er = try XCTUnwrap(model.resolveEnglishTouch(x: e.midX, y: e.midY + 8, keys: englishKeys,
                                                             keyboardWidth: englishWidth))
            model.commitResolvedEnglishTouch(er)
        }
        model.pressDirectBackspace()
        model.pressDirectReturn()
        model.secureInputOverrideForTesting = false
        model.disappeared(commitToHost: false)
        XCTAssertEqual(writes, baseline, "closing from a secure field writes nothing")
        XCTAssertEqual(KeyboardModel.key2TextEngine.telemetryWriteCountForTesting, engineBaseline,
                       "the Key2Text engine telemetry stays silent in a secure field")
        XCTAssertEqual(model.spatialCalibrator.twoZone.snapshot, before.0.twoZone.snapshot)
        XCTAssertEqual(model.spatialCalibrator.hierarchical.snapshot, before.0.hierarchical.snapshot)
        XCTAssertEqual(model.spatialTelemetry, before.1)
        let (tz, hsb, tel) = disk()
        XCTAssertEqual(tz, before.2.0)
        XCTAssertEqual(hsb, before.2.1)
        XCTAssertEqual(tel, before.2.2)

        // 4. Leaving the secure field applies the deferred switch; the old staged tap never returns.
        model.hostChanged()
        XCTAssertFalse(model.spatialCalibrator.isSecureInput)
        XCTAssertEqual(model.spatialCalibrator.variant, .hierarchical)
        XCTAssertNil(model.spatialCalibrator.twoZone.pendingTap)
        XCTAssertEqual(settings.readSpatialCalibrationTelemetry().twoZone, model.spatialTelemetry.twoZone,
                       "the switch keeps the two-zone counts")
        XCTAssertGreaterThan(writes, baseline)
    }

    func testTP12KeyboardCapturesTheAppliedVariantOnBothGrids() throws {
        let model = try show()
        let zhFrame = try XCTUnwrap(zhKeys.first { $0.char == "w" }).frame
        let englishKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: 402)
        let englishWidth = GboardEnglishGeometry.usableWidth(forKeyboardWidth: 402)
        let enFrame = try XCTUnwrap(englishKeys.first { $0.char == "e" }).frame

        let zh = try XCTUnwrap(model.resolveZhuyinTouch(
            x: zhFrame.midX, y: zhFrame.midY, keys: zhKeys, keyboardWidth: zhWidth
        ))
        settings.spatialCalibrationVariant = .hierarchical
        model.refreshStatus()
        let en = try XCTUnwrap(model.resolveEnglishTouch(
            x: enFrame.midX, y: enFrame.midY, keys: englishKeys, keyboardWidth: englishWidth
        ))
        XCTAssertEqual(zh.appliedCalibrationVariant, .twoZone)
        XCTAssertEqual(en.appliedCalibrationVariant, .hierarchical)

        settings.gripCalibrationEnabled = false
        model.refreshStatus()
        let off = try XCTUnwrap(model.resolveZhuyinTouch(
            x: zhFrame.midX, y: zhFrame.midY, keys: zhKeys, keyboardWidth: zhWidth
        ))
        XCTAssertNil(off.appliedCalibrationVariant)
        XCTAssertNotNil(off.tapObservation)
    }

    func testSB30_SB31_hierarchicalMigratesOnFirstTouch_writesEvery20Confirmations_keepsSparseCellsAcrossRebuild() throws {
        let legacy = TouchOffsetCalibrator.Snapshot(leftDx: 0.05, leftDy: 0.2, rightDx: -0.1, rightDy: 0.1,
                                                    leftCount: 30, rightCount: 30)
        settings.writeGripCalibrationSnapshot(legacy)
        settings.spatialCalibrationVariant = .hierarchical
        let model = try show()
        XCTAssertEqual(model.spatialCalibrator.hierarchical.snapshot, .empty)

        // First touch on the real grid: seeded from the two-zone offsets (each zone 10 weights, rows empty).
        type(model, "w", dy: 8)
        let seeded = try XCTUnwrap(model.spatialCalibrator.hierarchical.snapshot.tables[signature])
        XCTAssertEqual(seeded.zones["l"]?.weight, 10)
        XCTAssertEqual(seeded.zones["r"]?.weight, 10)
        XCTAssertTrue(seeded.rows.isEmpty)

        // 20 taps = 19 confirmations: no HSB write yet; the 21st tap confirms the 20th and writes once.
        for _ in 1..<20 { type(model, "w", dy: 8) }
        XCTAssertNil(disk().1)
        type(model, "w", dy: 8)
        XCTAssertEqual(disk().1, try model.spatialCalibrator.hierarchical.persistedData())
        XCTAssertEqual(KeyboardModel.hsbSessionCache.confirmationsSinceWrite, 0)

        // A sparse row cell (2 taps on row 4 right) then closing: no forced HSB write on close.
        IOSAppGroup.defaults.removeObject(forKey: IOSKey2TextSettings.Keys.hierarchicalCalibrationRecord)
        type(model, "/", dy: 2)
        type(model, "/", dy: 2)
        hide()
        XCTAssertNil(disk().1, "closing the keyboard never forces an HSB write")
        let closed = model.spatialCalibrator.hierarchical.snapshot
        let sparse = try XCTUnwrap(closed.tables[signature]?.rows.first { $0.value.weight < 5 })

        // Rebuilt keyboard in the same process: same confirmed state, sparse cell included, no staged tap.
        let rebuilt = try show()
        XCTAssertFalse(rebuilt === model)
        XCTAssertEqual(rebuilt.spatialCalibrator.hierarchical.snapshot, closed)
        XCTAssertEqual(rebuilt.spatialCalibrator.hierarchical.snapshot.tables[signature]?.rows[sparse.key], sparse.value)
        XCTAssertNil(rebuilt.spatialCalibrator.hierarchical.pendingTap)

        // Back to two-zone: the HSB file and the hierarchical telemetry slot stop changing at once; the
        // two-zone slot keeps counting (Spec 059 TC1), and neither slot is cleared by the switch.
        settings.spatialCalibrationVariant = .twoZone
        rebuilt.appeared()
        XCTAssertEqual(rebuilt.spatialCalibrator.variant, .twoZone)
        let frozen = disk()
        XCTAssertGreaterThan(frozen.2.hierarchical.taps, 20, "the hierarchical counts survive the switch")
        for _ in 0..<30 { type(rebuilt, "k", dy: 8) }
        rebuilt.disappeared(commitToHost: false)
        XCTAssertNil(disk().1)
        XCTAssertEqual(disk().2.hierarchical, frozen.2.hierarchical)
        XCTAssertEqual(disk().2.twoZone.taps, frozen.2.twoZone.taps + 30)
        XCTAssertNotEqual(disk().0, frozen.0, "two-zone keeps learning and writing")

        // 「重設個人握姿」: both states, the process cache and telemetry are cleared at once.
        settings.resetGripCalibration()
        rebuilt.appeared()
        XCTAssertEqual(rebuilt.spatialCalibrator.twoZone.snapshot, .zero)
        XCTAssertEqual(rebuilt.spatialCalibrator.hierarchical.snapshot, .empty)
        XCTAssertTrue(KeyboardModel.hsbSessionCache.tables.isEmpty)
        XCTAssertEqual(KeyboardModel.hsbSessionCache.confirmationsSinceWrite, 0)
        XCTAssertTrue(rebuilt.spatialTelemetry.isEmpty)
        hide()
        XCTAssertEqual(try show().spatialCalibrator.hierarchical.snapshot, .empty, "a reset cache is never restored")
    }
}

/// Spec 058 SB27: the diagnostic flight recorder writes nothing while a Secure Input field is shown.
final class IOSSecureInputDiagnosticsTests: XCTestCase {
    func testSB27_flightRecorderSkipsEveryWriteInSecureInput() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshot = IOSMemorySnapshot(physFootprintMB: 50, peakMB: 60, internalMB: 30, externalMB: 10,
                                         compressedMB: 2, reusableMB: 1, residentMB: 45)
        let recorder = IOSMemoryFlightRecorder(fileURL: dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName),
                                               isEnabled: { true }, sampler: { snapshot })
        recorder.activate { (true, 2) }
        recorder.setSecureInputActive(true)
        recorder.record(.appear)
        recorder.record(.disappear)
        for _ in 0..<10 { recorder.decodeDidFinish() }
        XCTAssertEqual(recorder.writeCount, 0)
        recorder.setSecureInputActive(false)
        recorder.record(.appear)
        XCTAssertEqual(recorder.writeCount, 1)
    }
}

/// Spec 058 SB27: silence from process start, and a field change racing a diagnostic or telemetry write.
final class IOSSecureInputSilenceRaceTests: XCTestCase {
    private let snapshot = IOSMemorySnapshot(physFootprintMB: 50, peakMB: 60, internalMB: 30, externalMB: 10,
                                             compressedMB: 2, reusableMB: 1, residentMB: 45)

    private func freshDefaults() -> UserDefaults {
        let name = "SecureInputSilenceRaceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func tempRecorder(sampler: @escaping () -> IOSMemorySnapshot?) throws -> (IOSMemoryFlightRecorder, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        return (IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: sampler), url)
    }

    /// A cold keyboard process with no model, shown first in a Secure Input field: zero writes.
    func testSB27_coldStartWithoutModelInSecureField_writesNothing() throws {
        let defaults = freshDefaults()
        let engine = IOSKey2TextEngine(modelDirectories: [:], settings: IOSKey2TextSettings(defaults: defaults))
        XCTAssertEqual(engine.currentState, .missingModel)
        XCTAssertTrue(engine.isSecureInputActiveForTesting, "silent before the first field check")
        let (recorder, url) = try tempRecorder { self.snapshot }
        recorder.activate { (false, 1) }
        recorder.viewControllerDidInit()
        recorder.record(.appear)
        // The keyboard's first check reports a Secure Input field.
        engine.setSecureInputActive(true)
        recorder.setSecureInputActive(true)
        engine.setDisabledState(true)
        recorder.record(.appear)
        for _ in 0..<10 { recorder.decodeDidFinish() }
        XCTAssertEqual(engine.telemetryWriteCountForTesting, 0)
        XCTAssertNil(defaults.object(forKey: IOSKey2TextSettings.Keys.telemetryState))
        XCTAssertEqual(recorder.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        // Leaving the field writes the held state.
        engine.setSecureInputActive(false)
        engine.drainWorkerForTesting()  // Spec 053 MF19: another queue writes
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).readTelemetry().state, .disabled)
    }

    /// The field turns secure after a write passed its first check (while sampling memory, or between the
    /// engine's snapshot and its `UserDefaults` write): the write is dropped.
    func testSB27_fieldTurnsSecureMidSampleOrMidWrite_writesNothing() throws {
        var onSample: () -> Void = {}
        let (recorder, url) = try tempRecorder { onSample(); return self.snapshot }
        recorder.activate { (true, 1) }
        recorder.setSecureInputActive(false)
        onSample = { recorder.setSecureInputActive(true) }
        recorder.record(.appear)
        XCTAssertEqual(recorder.writeCount, 0)
        for _ in 0..<5 {
            recorder.setSecureInputActive(false)
            recorder.decodeDidFinish()   // the 5th is due; each one turns secure while sampling
        }
        XCTAssertEqual(recorder.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        onSample = {}
        recorder.setSecureInputActive(false)
        recorder.record(.appear)
        XCTAssertEqual(recorder.writeCount, 1)

        let defaults = freshDefaults()
        let settings = IOSKey2TextSettings(defaults: defaults)
        let engine = IOSKey2TextEngine(modelDirectories: [:], settings: settings)
        engine.setSecureInputActive(false)
        engine.drainWorkerForTesting()
        XCTAssertEqual(engine.telemetryWriteCountForTesting, 1)
        XCTAssertEqual(settings.readTelemetry().state, .missingModel)
        engine.beforeTelemetryWriteForTesting = { engine.setSecureInputActive(true) }
        let done = expectation(description: "background disable")
        DispatchQueue.global().async {
            engine.setDisabledState(true)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        engine.drainWorkerForTesting()
        engine.beforeTelemetryWriteForTesting = nil
        XCTAssertTrue(engine.isSecureInputActiveForTesting)
        XCTAssertEqual(engine.telemetryWriteCountForTesting, 1)
        XCTAssertEqual(settings.readTelemetry().state, .missingModel, "no write after the field turned secure")
        engine.setSecureInputActive(false)
        engine.drainWorkerForTesting()
        XCTAssertEqual(settings.readTelemetry().state, .disabled)
    }
}

/// Spec 058 SB27: only the keyboard in front lifts the process-wide diagnostic silence.
@MainActor
final class IOSSecureInputSilenceOwnerTests: XCTestCase {
    private var windows: [UIWindow] = []

    override func setUp() async throws {
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    override func tearDown() async throws {
        for window in windows {
            window.rootViewController = nil
            window.isHidden = true
        }
        windows.removeAll()
        KeyboardViewController.resetAttachedControllersForTesting()
    }

    private var silenced: (recorder: Bool, engine: Bool) {
        (IOSMemoryFlightRecorder.shared.isSecureInputActiveForTesting,
         KeyboardModel.key2TextEngine.isSecureInputActiveForTesting)
    }

    private func show(secure: Bool) -> KeyboardViewController {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.secureInputOverrideForTesting = secure
        window.rootViewController = vc
        window.isHidden = false
        windows.append(window)
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        return vc
    }

    func testSB27_coldControllerInSecureFieldStaysSilent() throws {
        XCTAssertTrue(silenced == (true, true), "a cold process is silent before any field check")
        let vc = show(secure: true)
        XCTAssertTrue(silenced == (true, true))
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.refreshStatus()
        model.appeared()
        XCTAssertTrue(silenced == (true, true))
        vc.secureInputOverrideForTesting = false
        model.hostChanged()
        XCTAssertTrue(silenced == (false, false), "leaving the field lifts the silence")
    }

    /// Keyboard A (normal field) is still alive when keyboard B appears in a Secure Input field. A's late timer
    /// tick, its heal after an eviction (host foreground broadcast, layout) and its late disappear must not lift
    /// B's silence; B leaving the field does.
    func testSB27_olderNormalFieldControllerNeverLiftsSilenceOfSecureFieldControllerInFront() async throws {
        let a = show(secure: false)
        XCTAssertTrue(silenced == (false, false))
        let b = show(secure: true)
        XCTAssertTrue(silenced == (true, true))
        let engineWrites = KeyboardModel.key2TextEngine.telemetryWriteCountForTesting
        let aModel = try XCTUnwrap(a.modelForLeakTest, "the two-slot pool keeps A attached")
        aModel.refreshStatus()
        XCTAssertTrue(silenced == (true, true), "A's timer tick is not A's event")
        aModel.appeared()
        XCTAssertTrue(silenced == (true, true), "A's appear-time refresh is not A's event")
        // B's memory warning evicts A while A is shown; A heals on the next foreground broadcast or layout.
        b.didReceiveMemoryWarning()
        XCTAssertNil(a.modelForLeakTest)
        try await Task.sleep(nanoseconds: 100_000_000)   // the eviction's main-queue turn ends; late appear callbacks arrive
        NotificationCenter.default.post(name: .NSExtensionHostWillEnterForeground, object: nil)
        a.view.setNeedsLayout()
        a.view.layoutIfNeeded()
        XCTAssertNotNil(a.modelForLeakTest, "A healed")
        XCTAssertTrue(silenced == (true, true), "A's heal is not A's event")
        XCTAssertEqual(KeyboardModel.key2TextEngine.telemetryWriteCountForTesting, engineWrites)
        a.beginAppearanceTransition(false, animated: false)
        a.endAppearanceTransition()
        XCTAssertTrue(silenced == (true, true), "A's late disappear cannot lift B's silence")
        b.secureInputOverrideForTesting = false
        try XCTUnwrap(b.modelForLeakTest).hostChanged()
        XCTAssertTrue(silenced == (false, false))
    }
}

final class IOSRustInputSettingsTests: XCTestCase {
    func testRZ4_backendRequiresDeveloperModeAndSwitchAndBypassesSecureFields() throws {
        let name = "IOSRustInputSettingsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        for key in [RustInputSettings.spatialPipeline, RustInputSettings.zhuyinLexicon] {
            func backend(_ developerMode: Bool, _ secure: Bool) -> Int? {
                RustInputSettings.backend(forKey: key, in: defaults,
                                          developerMode: developerMode, isSecureInput: secure) { 1 }
            }
            XCTAssertNil(backend(true, false))
            defaults.set(true, forKey: key)
            XCTAssertNil(backend(false, false))
            XCTAssertEqual(backend(true, false), 1)
            XCTAssertNil(backend(true, true))
            XCTAssertNil(RustInputSettings.ordinaryInput(isSecureInput: true) { 1 })
        }
    }
}
