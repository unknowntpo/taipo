import CoreGraphics
import Foundation
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import XCTest
@testable import Taipo

/// Unit tests for Main-App Touch Profiling Sandbox, Developer Mode default-OFF & v4 default,
/// shared keyboard geometry parity, and strict zero-keylogging privacy guard in `iOS/Keyboard/`.
final class IOSTouchProfilingTests: XCTestCase {
    // MARK: - Deterministic Recorder & JSON Round-Trip

    private final class MutableClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval
        init(_ initial: TimeInterval = 100.0) { self.current = initial }
        func now() -> TimeInterval { lock.withLock { current } }
        func advance(by seconds: TimeInterval) { lock.withLock { current += seconds } }
    }

    private func sampleMetadata(width: Double = 402.0, model: String = "v4") -> TouchProfilingSessionMetadata {
        TouchProfilingSessionMetadata(
            recordedAtISO: "2026-12-14T04:45:00.000Z",
            appVersion: "0.1.0",
            buildNumber: "202612141245",
            deviceModel: "iPhone17,1",
            screenSizePt: TouchProfilingSize(width: 402, height: 874),
            screenScale: 3.0,
            orientation: "portrait",
            keyboardSizePt: TouchProfilingSize(width: width, height: 270),
            activeModel: model
        )
    }

    func testRecorderLifecycleTimingBackspaceRetypeAndSummary() throws {
        let clock = MutableClock(1000.0)
        var recorder = TouchProfilingRecorder(clock: { clock.now() })
        let keys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: 402)
        let usableWidth = Double(GboardKeyboardMetrics.usableWidth(forKeyboardWidth: 402))
        let gridHeight = Double(GboardKeyboardMetrics.fourRowGridHeight)
        let unitWidth = Double(GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: 402))
        let keyHeight = Double(GboardKeyboardMetrics.keyHeight)

        let jFrame = try XCTUnwrap(keys.first(where: { $0.char == "j" })?.frame)
        let iFrame = try XCTUnwrap(keys.first(where: { $0.char == "i" })?.frame)
        let threeFrame = try XCTUnwrap(keys.first(where: { $0.char == "3" })?.frame)

        // Ignored before start
        XCTAssertNil(recorder.recordKeyTap(
            mode: .zh, touchX: jFrame.midX, touchY: jFrame.midY,
            gridWidth: usableWidth, gridHeight: gridHeight,
            primaryKey: "j", keyCenterX: jFrame.midX, keyCenterY: jFrame.midY,
            softKey: .oneHot("j"), composingKeysAfter: "j", decodedTop1After: "ㄨ", decodedCandidatesAfter: ["ㄨ"]
        ))
        XCTAssertEqual(recorder.eventCount, 0)

        recorder.start(metadata: sampleMetadata())
        XCTAssertTrue(recorder.isRecording)

        // Tap 1: 'j' slightly off-center (+2, -1)
        clock.advance(by: 0.120)
        let sk1 = SpatialTouchNormalizer.computeTopKSoftKeys(
            x: jFrame.midX + 2.0, y: jFrame.midY - 1.0, keys: keys, unitKeyWidth: unitWidth, keyHeight: keyHeight
        )
        let ev1 = try XCTUnwrap(recorder.recordKeyTap(
            mode: .zh, touchX: jFrame.midX + 2.0, touchY: jFrame.midY - 1.0,
            gridWidth: usableWidth, gridHeight: gridHeight,
            primaryKey: "j", keyCenterX: jFrame.midX, keyCenterY: jFrame.midY,
            softKey: sk1, composingKeysAfter: "j", decodedTop1After: "ㄨ", decodedCandidatesAfter: ["ㄨ"]
        ))
        XCTAssertEqual(ev1.seq, 1)
        XCTAssertEqual(ev1.tMs, 120)
        XCTAssertEqual(ev1.dtMs, 0)
        XCTAssertEqual(ev1.offsetPt?.dx ?? 999, 2.0, accuracy: 0.01)
        XCTAssertEqual(ev1.offsetPt?.dy ?? 999, -1.0, accuracy: 0.01)
        XCTAssertEqual(ev1.distancePt ?? 999, hypot(2.0, -1.0), accuracy: 0.02)

        // Tap 2: mis-tap 'i' far off-center (+12, +4 -> dist ~12.65 >= 10)
        clock.advance(by: 0.250)
        let sk2 = SpatialTouchNormalizer.computeTopKSoftKeys(
            x: iFrame.midX + 12.0, y: iFrame.midY + 4.0, keys: keys, unitKeyWidth: unitWidth, keyHeight: keyHeight
        )
        let ev2 = try XCTUnwrap(recorder.recordKeyTap(
            mode: .zh, touchX: iFrame.midX + 12.0, touchY: iFrame.midY + 4.0,
            gridWidth: usableWidth, gridHeight: gridHeight,
            primaryKey: "i", keyCenterX: iFrame.midX, keyCenterY: iFrame.midY,
            softKey: sk2, composingKeysAfter: "ji", decodedTop1After: "窩", decodedCandidatesAfter: ["窩", "我"]
        ))
        XCTAssertEqual(ev2.seq, 2)
        XCTAssertEqual(ev2.tMs, 370)
        XCTAssertEqual(ev2.dtMs, 250)

        // Event 3: Backspace deleting 'i'
        clock.advance(by: 0.180)
        let ev3 = try XCTUnwrap(recorder.recordBackspace(
            mode: .zh, deletedKey: "i", beforeText: "窩", afterText: "ㄨ",
            composingKeysAfter: "j", decodedTop1After: "ㄨ", decodedCandidatesAfter: ["ㄨ"]
        ))
        XCTAssertEqual(ev3.seq, 3)
        XCTAssertEqual(ev3.dtMs, 180)
        XCTAssertEqual(ev3.deletedKey, "i")
        XCTAssertEqual(ev3.beforeText, "窩")
        XCTAssertEqual(ev3.afterText, "ㄨ")

        // Event 4: Retype 'i' closer to center (+1, 0), then '3'
        clock.advance(by: 0.150)
        _ = recorder.recordKeyTap(
            mode: .zh, touchX: iFrame.midX + 1.0, touchY: iFrame.midY,
            gridWidth: usableWidth, gridHeight: gridHeight,
            primaryKey: "i", keyCenterX: iFrame.midX, keyCenterY: iFrame.midY,
            softKey: .oneHot("i"), composingKeysAfter: "ji", decodedTop1After: "窩", decodedCandidatesAfter: ["窩"]
        )
        clock.advance(by: 0.100)
        _ = recorder.recordKeyTap(
            mode: .zh, touchX: threeFrame.midX - 3.0, touchY: threeFrame.midY + 2.0,
            gridWidth: usableWidth, gridHeight: gridHeight,
            primaryKey: "3", keyCenterX: threeFrame.midX, keyCenterY: threeFrame.midY,
            softKey: .oneHot("3"), composingKeysAfter: "ji3", decodedTop1After: "我", decodedCandidatesAfter: ["我", "握"]
        )

        // Annotate async neural decode onto latest matching composing event
        recorder.annotateLatestDecode(forComposingKeys: "ji3", top1: "我", candidates: ["我", "握", "臥"])
        XCTAssertEqual(recorder.events.last?.decodedCandidatesAfter, ["我", "握", "臥"])

        // Stop recording; subsequent events must be ignored
        recorder.stop()
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNil(recorder.recordEnter(mode: .zh, beforeText: "我", afterText: "我"))

        // Verify overlay dots mark seq 2 as both far-from-center AND followedByBackspace
        let dots = recorder.overlayDots(for: .zh)
        XCTAssertEqual(dots.count, 4)
        XCTAssertFalse(dots[0].followedByBackspace)
        XCTAssertFalse(dots[0].isFarFromCenter)
        XCTAssertTrue(dots[1].followedByBackspace)
        XCTAssertTrue(dots[1].isFarFromCenter)
        XCTAssertFalse(dots[2].followedByBackspace)
        XCTAssertFalse(dots[3].followedByBackspace)

        // Summary stats
        let summary = recorder.summary(for: .zh)
        XCTAssertEqual(summary.totalTaps, 4)
        XCTAssertEqual(summary.backspaceCount, 1)
        XCTAssertEqual(summary.retypedTapCount, 1)
        XCTAssertEqual(summary.farTapCount, 1)
        // Mean dx = (2 + 12 + 1 - 3) / 4 = 3.0; mean dy = (-1 + 4 + 0 + 2) / 4 = 1.25
        XCTAssertEqual(summary.meanDxPt, 3.0, accuracy: 0.02)
        XCTAssertEqual(summary.meanDyPt, 1.25, accuracy: 0.02)
        // Most off-center key should be 'i' (mean dist = (12.65 + 1.0)/2 = 6.82)
        XCTAssertEqual(summary.topOffCenterKeys.first?.key, "i")

        // JSON serialization round-trip & required snake_case keys
        let session = try XCTUnwrap(recorder.buildSession(intendedText: "我"))
        let data = try session.encodedJSONData(prettyPrinted: true)
        let decoded = try TouchProfilingSession.decode(from: data)
        XCTAssertEqual(decoded, session)

        let rawObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        for requiredHeader in [
            "schema_version", "recorded_at_iso", "app_version", "build_number",
            "device_model", "screen_size_pt", "screen_scale", "orientation",
            "keyboard_size_pt", "active_model", "intended_text", "events",
        ] {
            XCTAssertNotNil(rawObj[requiredHeader], "Missing header key \(requiredHeader)")
        }
        let rawEvents = try XCTUnwrap(rawObj["events"] as? [[String: Any]])
        XCTAssertEqual(rawEvents.count, 5)
        let firstTap = rawEvents[0]
        for requiredTapKey in [
            "seq", "t_ms", "dt_ms", "event_type", "keyboard_mode",
            "touch_pt", "touch_norm", "primary_key", "key_center_pt",
            "offset_pt", "distance_pt", "top3_probs",
            "composing_keys_after", "decoded_top1_after", "decoded_candidates_after",
        ] {
            XCTAssertNotNil(firstTap[requiredTapKey], "Missing key_tap key \(requiredTapKey)")
        }

        // Export file round-trip
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let exportedURL = try TouchProfilingFileExporter.writeSessionJSON(session, directory: tempDir)
        let reread = try TouchProfilingSession.decode(from: Data(contentsOf: exportedURL))
        XCTAssertEqual(reread, session)

        // Clear wipes everything
        recorder.clear()
        XCTAssertEqual(recorder.eventCount, 0)
        XCTAssertTrue(recorder.overlayDots().isEmpty)
        XCTAssertNil(recorder.buildSession(intendedText: nil))
    }

    // MARK: - Top-3 Soft-Key Parity with Key2Text Inference Logic

    func testTop3SoftKeyProbsParityWithSpatialTouchNormalizer() throws {
        let width: CGFloat = 402
        let zhKeys = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: width)
        let zhUnitW = Double(GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: width))
        let zhKeyH = Double(GboardKeyboardMetrics.keyHeight)

        let fFrame = try XCTUnwrap(zhKeys.first(where: { $0.char == "f" })?.frame)
        let slipX = fFrame.midX + 0.45 * zhUnitW
        let slipY = fFrame.midY - 0.15 * zhKeyH

        let inferenceSoftKey = try XCTUnwrap(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: slipX, y: slipY, keys: zhKeys, unitKeyWidth: zhUnitW, keyHeight: zhKeyH
        ))
        let recordedProbs = TouchProfilingRecorder.softKeyProbs(from: inferenceSoftKey)

        XCTAssertEqual(recordedProbs.count, inferenceSoftKey.candidates.count)
        XCTAssertEqual(recordedProbs.count, 3)
        for (rec, inf) in zip(recordedProbs, inferenceSoftKey.candidates) {
            XCTAssertEqual(rec.key, String(inf.key))
            XCTAssertEqual(rec.prob, Double(inf.probability), accuracy: 0.0002)
        }
        let probSum = recordedProbs.reduce(0.0) { $0 + $1.prob }
        XCTAssertEqual(probSum, 1.0, accuracy: 0.001)

        // Same check on English 26-key board
        let enKeys = TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: width)
        let enUnitW = Double(GboardKeyboardMetrics.englishUnitKeyWidth(forKeyboardWidth: width))
        let enKeyH = Double(GboardKeyboardMetrics.englishKeyHeight)
        let iFrame = try XCTUnwrap(enKeys.first(where: { $0.char == "i" })?.frame)
        let enSoftKey = try XCTUnwrap(SpatialTouchNormalizer.computeTopKSoftKeys(
            x: iFrame.midX + 0.48 * enUnitW, y: iFrame.midY,
            keys: enKeys, unitKeyWidth: enUnitW, keyHeight: enKeyH
        ))
        let enRecordedProbs = TouchProfilingRecorder.softKeyProbs(from: enSoftKey)
        XCTAssertEqual(enRecordedProbs.map(\.key), enSoftKey.keys.map(String.init))
        XCTAssertEqual(enRecordedProbs.reduce(0.0) { $0 + $1.prob }, 1.0, accuracy: 0.001)
    }

    // MARK: - Shared Keyboard Geometry Parity (0.0 pt drift)

    func testSharedKeyboardGeometryExactParityAcrossDeviceWidths() throws {
        for width: CGFloat in [320, 375, 390, 393, 402, 420, 430, 440] {
            // 41-key Zhuyin parity
            let sandboxZh = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: width)
            let realZh = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: width)
            let coreZh = GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width))
            XCTAssertEqual(sandboxZh.count, 41, "Zhuyin key count @\(width)")
            XCTAssertEqual(sandboxZh, realZh, "Sandbox Zhuyin keys diverged from GboardKeyboardMetrics @\(width)")
            XCTAssertEqual(sandboxZh, coreZh, "Sandbox Zhuyin keys diverged from GboardZhuyinGeometry @\(width)")
            XCTAssertEqual(
                TouchProfilingKeyboardGeometry.zhuyinBackspaceFrame(forKeyboardWidth: width),
                GboardKeyboardMetrics.backspaceFrame(forKeyboardWidth: width),
                "Zhuyin backspace frame diverged @\(width)"
            )

            // 26-key English parity
            let sandboxEn = TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: width)
            let realEn = GboardKeyboardMetrics.englishKeyGeometries(forKeyboardWidth: width)
            let coreEn = GboardEnglishGeometry.makeKeys(keyboardWidth: Double(width))
            XCTAssertEqual(sandboxEn.count, 26, "English key count @\(width)")
            XCTAssertEqual(sandboxEn, realEn, "Sandbox English keys diverged from GboardKeyboardMetrics @\(width)")
            XCTAssertEqual(sandboxEn, coreEn, "Sandbox English keys diverged from GboardEnglishGeometry @\(width)")
            XCTAssertEqual(
                TouchProfilingKeyboardGeometry.englishShiftFrame(forKeyboardWidth: width),
                GboardKeyboardMetrics.englishShiftFrame(forKeyboardWidth: width),
                "English shift frame diverged @\(width)"
            )
            XCTAssertEqual(
                TouchProfilingKeyboardGeometry.englishBackspaceFrame(forKeyboardWidth: width),
                GboardKeyboardMetrics.englishBackspaceFrame(forKeyboardWidth: width),
                "English backspace frame diverged @\(width)"
            )
        }
    }

    // MARK: - Settings Default-OFF Developer Mode & Default v4 Model

    func testFreshInstallDefaultsToDeveloperModeOffAndV4Model() throws {
        let suite = "com.unknowntpo.taipo.ios.test.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertFalse(settings.developerModeEnabled, "Fresh install must default Developer Mode OFF")
        XCTAssertNil(settings.storedModelVariant, "Fresh install should not pre-write a model override")
        XCTAssertEqual(IOSKey2TextModelVariant.defaultVariant, .v4)
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4, "Fresh install must default to v4 when bundled")

        // Explicit toggle persists; legacy stored "v3.1" safely resolves to v4 (single-model iOS 1.0.0)
        settings.developerModeEnabled = true
        defaults.set("v3.1", forKey: IOSKey2TextSettings.Keys.modelVariant)
        let reloaded = IOSKey2TextSettings(defaults: defaults)
        XCTAssertTrue(reloaded.developerModeEnabled)
        XCTAssertNil(reloaded.storedModelVariant)
        XCTAssertEqual(reloaded.modelVariant(bundled: [.v4]), .v4)
    }

    @MainActor
    func testSandboxSessionModelEndToEndRecordingOverlayAndExport() throws {
        let suite = "com.unknowntpo.taipo.ios.test.sandbox.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        // Use nil model directories to keep this unit test fast and deterministic (no CoreML disk load).
        let stubEngine = IOSKey2TextEngine(modelDirectories: [:], initialVariant: .v4, settings: nil)
        let clock = MutableClock(50.0)
        let sessionModel = TouchProfilingSessionModel(settings: settings, engine: stubEngine, clock: { clock.now() })
        sessionModel.updateMeasuredKeyboardWidth(402)

        XCTAssertEqual(sessionModel.activeModelVariant, .v4)
        XCTAssertFalse(sessionModel.isRecording)
        XCTAssertFalse(sessionModel.showRedDotOverlay)

        sessionModel.startRecording()
        XCTAssertTrue(sessionModel.isRecording)

        let zhKeys = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: 402)
        let usableWidth = Double(GboardKeyboardMetrics.usableWidth(forKeyboardWidth: 402))
        let gridHeight = Double(GboardKeyboardMetrics.fourRowGridHeight)
        let jFrame = try XCTUnwrap(zhKeys.first(where: { $0.char == "j" })?.frame)

        clock.advance(by: 0.1)
        let res = try XCTUnwrap(sessionModel.resolveZhuyinTouch(
            x: jFrame.midX + 3.5, y: jFrame.midY - 2.0, keys: zhKeys, keyboardWidth: usableWidth
        ))
        XCTAssertEqual(res.key, "j")
        XCTAssertNotNil(res.softKey)
        sessionModel.commitResolvedZhuyinTouch(res, gridWidth: usableWidth, gridHeight: gridHeight)
        XCTAssertEqual(sessionModel.composingRawKeys, "j")

        // Backspace & mode switch to EN
        clock.advance(by: 0.1)
        sessionModel.pressBackspace()
        XCTAssertEqual(sessionModel.composingRawKeys, "")

        clock.advance(by: 0.1)
        sessionModel.switchMode(to: .en)
        XCTAssertEqual(sessionModel.keyboardMode, .en)

        let enKeys = TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: 402)
        let enHeight = Double(GboardKeyboardMetrics.englishThreeRowGridHeight)
        let aFrame = try XCTUnwrap(enKeys.first(where: { $0.char == "a" })?.frame)
        clock.advance(by: 0.1)
        let enRes = try XCTUnwrap(sessionModel.resolveEnglishTouch(
            x: aFrame.midX - 2.0, y: aFrame.midY + 1.5, keys: enKeys, keyboardWidth: usableWidth
        ))
        XCTAssertEqual(enRes.key, "a")
        sessionModel.commitResolvedEnglishTouch(enRes, gridWidth: usableWidth, gridHeight: enHeight)

        // Stop recording -> auto-enables red-dot overlay & writes export JSON
        sessionModel.intendedText = "測試句子"
        sessionModel.stopRecording()
        XCTAssertFalse(sessionModel.isRecording)
        XCTAssertTrue(sessionModel.showRedDotOverlay)
        let exportURL = try XCTUnwrap(sessionModel.exportFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportURL.path))
        let exportedSession = try TouchProfilingSession.decode(from: Data(contentsOf: exportURL))
        XCTAssertEqual(exportedSession.intendedText, "測試句子")
        XCTAssertEqual(exportedSession.events.filter { $0.eventType == .keyTap }.count, 2)
        XCTAssertEqual(exportedSession.events.filter { $0.eventType == .modeSwitch }.count, 1)

        // Clear removes temporary export file
        sessionModel.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportURL.path))
        XCTAssertNil(sessionModel.exportFileURL)
        XCTAssertEqual(sessionModel.eventCount, 0)
    }

    /// Regression test for real-device JSON #51 -> #52 (`taipo-touch-profile-20261214T064031.json`):
    /// verifies decoded Key2Text `top1` is strictly placed at chip index 0 (ahead of raw-key fallback
    /// at index 1) and tapping a chip resolves via `CandidateTapResolver` snapshot text so async
    /// candidate insertion can never select a shifted wrong chip.
    @MainActor
    func testCandidateSelectOrderingAndSnapshotTextResolution_Issue52() throws {
        _ = try requireBundledKey2TextV4()
        let suite = "com.unknowntpo.taipo.ios.test.issue52.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        // Use the bundled model directory so `isKey2TextActiveForZhuyin` is true (whole-sentence Space
        // stays in buffer, matching real device behavior); we never call convertAsync/convertSync here
        // because `applyGeneratedForTesting` injects the decoded output deterministically.
        let engine = IOSKey2TextEngine(
            modelDirectories: IOSKey2TextEngine.bundledModelDirectories,
            initialVariant: .v4,
            settings: nil,
            converterLoader: { _, _ in throw Key2TextError.cancelled }
        )
        let clock = MutableClock(100.0)
        let sessionModel = TouchProfilingSessionModel(settings: settings, engine: engine, clock: { clock.now() })
        defer { sessionModel.teardown() }
        sessionModel.updateMeasuredKeyboardWidth(420)
        sessionModel.startRecording()

        let zhKeys = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: 420)
        let usableWidth = Double(GboardKeyboardMetrics.usableWidth(forKeyboardWidth: 420))
        let gridHeight = Double(GboardKeyboardMetrics.fourRowGridHeight)

        func typeRawZhuyin(_ raw: String) throws {
            for ch in raw {
                clock.advance(by: 0.08)
                if ch == " " {
                    sessionModel.pressSpace()
                } else {
                    let frame = try XCTUnwrap(zhKeys.first(where: { $0.char == ch })?.frame)
                    let res = TouchResolution(
                        key: ch,
                        geometricKey: ch,
                        wasAdapted: false,
                        tapObservation: TouchOffsetCalibrator.PendingTap(
                            rawX: frame.midX, rawY: frame.midY,
                            keyCenterX: frame.midX, keyCenterY: frame.midY,
                            keyboardWidth: usableWidth,
                            unitKeyWidth: frame.width, keyHeight: frame.height
                        ),
                        softKey: .oneHot(ch)
                    )
                    sessionModel.commitResolvedZhuyinTouch(res, gridWidth: usableWidth, gridHeight: gridHeight)
                }
            }
        }

        // Case 1: Reproduce #51 -> Key2Text decodes top1 "i feelmilm trying to" for raw keys "i fee;,i;m tryikg to "
        let rawInput = "i fee;,i;m tryikg to "
        try typeRawZhuyin(rawInput)
        XCTAssertEqual(sessionModel.composingRawKeys, rawInput)
        XCTAssertEqual(sessionModel.candidates.first, rawInput, "Before Key2Text completes, raw keys sit at index 0")

        XCTAssertTrue(sessionModel.applyGeneratedForTesting(["i feelmilm trying to"], ifBuffer: rawInput))
        XCTAssertEqual(sessionModel.candidates.first, "i feelmilm trying to", "Decoded top1 must always be chip #0")
        XCTAssertEqual(sessionModel.candidates.count, 2)
        XCTAssertEqual(sessionModel.candidates[1], rawInput, "Raw-key fallback must sit at chip #1")

        // Tapping chip #0 commits decoded top1
        sessionModel.selectCandidate(snapshotIndex: 0, text: "i feelmilm trying to")
        XCTAssertEqual(sessionModel.committedText, "i feelmilm trying to")

        // Case 2: Tapping chip #1 explicitly commits the raw-key fallback (exact #52 trace)
        sessionModel.clearTextOnly()
        try typeRawZhuyin(rawInput)
        XCTAssertTrue(sessionModel.applyGeneratedForTesting(["i feelmilm trying to"], ifBuffer: rawInput))
        sessionModel.selectCandidate(snapshotIndex: 1, text: rawInput)
        XCTAssertEqual(sessionModel.committedText, rawInput)

        // Case 3: Async shift guard — user saw rawInput at index 0, Key2Text then inserted top1 at index 0
        // shifting rawInput to index 1; tapping (snapshotIndex: 0, text: rawInput) resolves by text to index 1.
        sessionModel.clearTextOnly()
        try typeRawZhuyin(rawInput)
        XCTAssertTrue(sessionModel.applyGeneratedForTesting(["i feelmilm trying to"], ifBuffer: rawInput))
        sessionModel.selectCandidate(snapshotIndex: 0, text: rawInput)
        XCTAssertEqual(sessionModel.committedText, rawInput)
    }

    // MARK: - Hard Red Line Privacy Guard (Zero Profiling Code in iOS/Keyboard/)

    func testPrivacyGuardZeroProfilingCodeInKeyboardExtensionAndNoVersionTapEasterEgg() throws {
        // Resolve iOS/ directory relative to this test file (`iOS/UnitTests/IOSTouchProfilingTests.swift`)
        let testFileURL = URL(fileURLWithPath: #filePath)
        let iosDir = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
        let keyboardDir = iosDir.appendingPathComponent("Keyboard", isDirectory: true)
        let appSwiftURL = iosDir.appendingPathComponent("App/TaipoApp.swift")

        guard FileManager.default.fileExists(atPath: keyboardDir.path) else {
            throw XCTSkip("Source directory not reachable at \(keyboardDir.path)")
        }

        let forbiddenInKeyboard = [
            "TouchProfiling",
            "touch_cov_samples",
            "taipo-touch-profile",
            "FileHandle",
            "top3_probs",
            "touch_pt",
            "write(to:",
        ]

        let keyboardFiles = try FileManager.default.contentsOfDirectory(
            at: keyboardDir,
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(keyboardFiles.isEmpty)

        for fileURL in keyboardFiles {
            let content = try String(contentsOf: fileURL, encoding: .utf8)
            for token in forbiddenInKeyboard {
                XCTAssertFalse(
                    content.contains(token),
                    "PRIVACY RED LINE VIOLATION: \(fileURL.lastPathComponent) contains forbidden token '\(token)'"
                )
            }
        }

        // Verify the hidden 5-tap version Easter egg was removed from iOS/App/TaipoApp.swift
        let appContent = try String(contentsOf: appSwiftURL, encoding: .utf8)
        XCTAssertFalse(appContent.contains("DeveloperModeTapCounter"), "5-tap Easter egg must be removed from iOS TaipoApp.swift")
        XCTAssertFalse(appContent.contains("tapVersion"), "tapVersion() must be removed from iOS TaipoApp.swift")
    }
}
