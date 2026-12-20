import CoreGraphics
import Foundation
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import XCTest
@testable import Taipo

/// Spec 055: Touch Profiling with the real Taipo system keyboard — heartbeat-locked App Group
/// recording gate, statistics, fixed-template report, `v4.2` label, and the keyboard source guard.
final class IOSTouchProfilingTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tp-tests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    private var bridge: TouchProfilingAppGroupBridge { TouchProfilingAppGroupBridge(directory: tempDir) }

    private func sampleMetadata(width: Double = 402.0) -> TouchProfilingSessionMetadata {
        TouchProfilingSessionMetadata(
            recordedAtISO: "2026-12-15T04:45:00.000Z",
            appVersion: "1.0.1",
            buildNumber: "202612151245",
            deviceModel: "iPhone17,1",
            screenSizePt: TouchProfilingSize(width: 402, height: 874),
            screenScale: 3.0,
            orientation: "portrait",
            keyboardSizePt: TouchProfilingSize(width: width, height: 270),
            activeModel: IOSKey2TextModelVariant.v4.displayTag
        )
    }

    @discardableResult
    private func keyboardTap(
        _ bridge: TouchProfilingAppGroupBridge,
        now: TimeInterval,
        hasFullAccess: Bool = true,
        isSecureInput: Bool = false,
        mode: String = "zh",
        key: String = "j",
        dx: Double = 0,
        dy: Double = 0,
        width: Double = 402,
        calibrationMode: TouchProfilingCalibrationMode = .twoZone
    ) throws -> Bool {
        let profilingMode = try XCTUnwrap(TouchProfilingKeyboardMode(rawValue: mode))
        let keys = TouchProfilingKeyboardGeometry.keys(for: profilingMode, keyboardWidth: CGFloat(width))
        let frame = try XCTUnwrap(keys.first { String($0.char) == key }?.frame)
        return bridge.recordKeyboardTap(
            hasFullAccess: hasFullAccess,
            isSecureInput: isSecureInput,
            now: now,
            mode: mode,
            key: key,
            x: frame.midX + dx,
            y: frame.midY + dy,
            keyCenterX: frame.midX,
            keyCenterY: frame.midY,
            keyboardWidth: width,
            calibrationMode: calibrationMode
        )
    }

    // MARK: - TP1 Recording gate

    func testTP1RecordingGateAllowsOnlyActiveLockWithFullAccessOutsideSecureInput() throws {
        let lock = TouchProfilingRecordingLock(sessionID: "s1", startedAt: 100, heartbeatAt: 100, expiresAt: 103)
        XCTAssertTrue(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: false, lock: lock, now: 102.9))
        XCTAssertTrue(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: false, lock: lock, now: 103.0))
        XCTAssertFalse(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: false, lock: lock, now: 103.01), "expired")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: false, lock: nil, now: 101), "no lock")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(hasFullAccess: false, isSecureInput: false, lock: lock, now: 101), "no Full Access")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: true, lock: lock, now: 101), "secure input")
        let emptyID = TouchProfilingRecordingLock(sessionID: "", startedAt: 100, heartbeatAt: 100, expiresAt: 103)
        XCTAssertFalse(TouchProfilingRecordingGate.allows(hasFullAccess: true, isSecureInput: false, lock: emptyID, now: 101))

        // Through the keyboard entry point: no lock → nothing written (e.g. typing in LINE).
        let bridge = self.bridge
        XCTAssertFalse(try keyboardTap(bridge, now: 50))
        let started = try bridge.startSession(now: 100, sessionID: "s1")
        XCTAssertEqual(started.expiresAt, 100 + TouchProfilingAppGroupBridge.lockLifetime)
        XCTAssertTrue(try keyboardTap(bridge, now: 101))
        XCTAssertFalse(try keyboardTap(bridge, now: 101.5, isSecureInput: true), "password field red line")
        XCTAssertFalse(try keyboardTap(bridge, now: 101.6, hasFullAccess: false))
        XCTAssertFalse(try keyboardTap(bridge, now: 103.5), "lock expired without heartbeat")
        XCTAssertEqual(bridge.readTaps(sessionID: "s1").count, 1)

        // Secure input and missing Full Access are rejected before the lock file is read.
        bridge.clearLock()
        XCTAssertNil(bridge.readLock())
        XCTAssertFalse(try keyboardTap(bridge, now: 101))
    }

    // MARK: - TP2 Heartbeat, clearing, partial lines, cap

    func testTP2BridgeHeartbeatClearSkipsPartialAndForeignLinesAndCapsFile() throws {
        let bridge = self.bridge
        try bridge.startSession(now: 100, sessionID: "s1")
        XCTAssertNotNil(bridge.activeLock(now: 102.9))
        XCTAssertNil(bridge.activeLock(now: 103.1))

        let beat = try XCTUnwrap(bridge.heartbeat(sessionID: "s1", now: 101.2))
        XCTAssertEqual(beat.startedAt, 100)
        XCTAssertEqual(beat.heartbeatAt, 101.2)
        XCTAssertEqual(beat.expiresAt, 101.2 + TouchProfilingAppGroupBridge.lockLifetime, accuracy: 1e-9)
        XCTAssertNotNil(bridge.activeLock(now: 104.0))
        XCTAssertNil(bridge.heartbeat(sessionID: "other", now: 102), "a stale session cannot extend the lock")

        XCTAssertTrue(try keyboardTap(bridge, now: 102, key: "j", dx: 2, dy: -1))
        // A foreign session line and a torn last line are skipped.
        let handle = try FileHandle(forWritingTo: bridge.directory.appendingPathComponent("events.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(Array(#"{"sid":"old","t":1,"mode":"zh","key":"j","x":1,"y":1,"cx":1,"cy":1,"kw":402}"#.utf8) + [0x0A]))
        try handle.write(contentsOf: Data(#"{"sid":"s1","t":2,"mo"#.utf8))
        try handle.close()
        let taps = bridge.readTaps(sessionID: "s1")
        XCTAssertEqual(taps.count, 1)
        XCTAssertEqual(taps.first?.key, "j")

        bridge.clearLock()
        XCTAssertNil(bridge.activeLock(now: 102))
        XCTAssertNil(bridge.heartbeat(sessionID: "s1", now: 102))

        // A new session clears old events; the file never grows past the cap.
        try bridge.startSession(now: 200, sessionID: "s2")
        XCTAssertTrue(bridge.readTaps(sessionID: "s1").isEmpty)
        var written = 0
        var t: TimeInterval = 200
        while try keyboardTap(bridge, now: t) {
            written += 1
            t += 0.0005
            XCTAssertLessThan(written, 10_000)
        }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: bridge.directory.appendingPathComponent("events.jsonl").path)[.size] as? NSNumber)
        XCTAssertLessThanOrEqual(size.uint64Value, TouchProfilingAppGroupBridge.maxEventsFileBytes)
        XCTAssertGreaterThan(written, 2_500)
        bridge.deleteEvents()
        XCTAssertTrue(bridge.readTaps(sessionID: "s2").isEmpty)
    }

    @MainActor
    func testTP2SessionModelHeartbeatLiveCountAndStopOnBackground() throws {
        let bridge = self.bridge
        var clock: TimeInterval = 1000
        let model = TouchProfilingSessionModel(
            bridge: bridge,
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp-\(UUID().uuidString)"))),
            now: { Date(timeIntervalSince1970: clock) },
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
        model.startRecording()
        XCTAssertTrue(model.isRecording)
        XCTAssertTrue(model.showsKeyboardGuidance)
        let sessionID = try XCTUnwrap(model.lock?.sessionID)
        XCTAssertEqual(bridge.readLock()?.sessionID, sessionID)

        clock = 1001.2
        model.heartbeatTick()
        XCTAssertEqual(bridge.readLock()?.expiresAt ?? 0, 1004.2, accuracy: 1e-6)

        XCTAssertTrue(try keyboardTap(bridge, now: 1001.5, key: "j", dx: 3, dy: 0))
        XCTAssertTrue(try keyboardTap(bridge, now: 1001.9, key: "k", dx: -1, dy: 2))
        model.pollTick()
        XCTAssertEqual(model.liveTapCount, 2)
        XCTAssertFalse(model.showsKeyboardGuidance)

        // Leaving the foreground clears the lock immediately and analyzes the taps.
        model.handleScenePhase(isActive: false)
        XCTAssertFalse(model.isRecording)
        XCTAssertNil(bridge.readLock())
        XCTAssertFalse(try keyboardTap(bridge, now: 1002.0), "keyboard stops once the lock is gone")
        XCTAssertEqual(model.stats.tapCount, 2)
        XCTAssertTrue(model.hasResult)
        XCTAssertTrue(bridge.readTaps(sessionID: sessionID).isEmpty, "events file deleted after reading")

        model.teardown()
        XCTAssertNil(bridge.readLock())
    }

    // MARK: - TP3 Statistics

    func testTP3AnalysisStatsMatchHandComputedValues() throws {
        // Offsets (dx, dy) → distances 3, 4, 5, 13 (pt); 1 s between taps.
        let width = 402.0
        let zhKeys = TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: CGFloat(width))
        func tap(_ t: TimeInterval, _ key: String, _ dx: Double, _ dy: Double, mode: String = "zh") throws -> TouchProfilingKeyboardTap {
            let keys = mode == "zh" ? zhKeys : TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: CGFloat(width))
            let f = try XCTUnwrap(keys.first { String($0.char) == key }?.frame)
            return TouchProfilingKeyboardTap(sessionID: "s", time: t, mode: mode, key: key, x: f.midX + dx, y: f.midY + dy,
                                             keyCenterX: f.midX, keyCenterY: f.midY, keyboardWidth: width)
        }
        let taps = [
            try tap(11, "1", 3, 0),     // zh row 1, left zone
            try tap(12, "u", 0, 4),     // zh row 2 (qwertyuiop)
            try tap(13, "a", -3, -4),   // zh row 3 (asdfghjkl;), left zone
            try tap(14, "p", 12, 5, mode: "en"), // en row 1, right
        ]
        let analysis = TouchProfilingAnalysis(taps: taps.reversed(), startedAt: 10)
        XCTAssertEqual(analysis.events.map(\.seq), [1, 2, 3, 4])
        XCTAssertEqual(analysis.events.map(\.tMs), [1000, 2000, 3000, 4000])
        XCTAssertEqual(analysis.events.map(\.dtMs), [0, 1000, 1000, 1000])
        XCTAssertEqual(analysis.modes, [.zh, .en])

        let stats = analysis.stats()
        XCTAssertEqual(stats.tapCount, 4)
        XCTAssertEqual(stats.durationSeconds, 3)
        XCTAssertEqual(stats.wpm, 16, accuracy: 0.01)           // (4 / 5) / (3 / 60)
        XCTAssertEqual(stats.medianDtMs, 1000)
        XCTAssertEqual(stats.meanDistancePt, 6.25, accuracy: 0.01) // (3 + 4 + 5 + 13) / 4
        XCTAssertEqual(stats.medianDistancePt, 4.5, accuracy: 0.01)
        XCTAssertEqual(stats.p90DistancePt, 13, accuracy: 0.01)
        XCTAssertEqual(stats.maxDistancePt, 13, accuracy: 0.01)
        XCTAssertEqual(stats.meanDxPt, 3, accuracy: 0.01)        // (3 + 0 - 3 + 12) / 4
        XCTAssertEqual(stats.meanDyPt, 1.25, accuracy: 0.01)     // (0 + 4 - 4 + 5) / 4
        XCTAssertEqual(stats.farTapCount, 1)
        XCTAssertEqual(stats.rows.map(\.label), ["注音第1列", "注音第2列", "注音第3列", "英文第1列"])
        XCTAssertEqual(stats.rows.last?.meanDxPt, 12)
        XCTAssertEqual(stats.zones.reduce(0) { $0 + $1.tapCount }, 4)
        XCTAssertEqual(stats.zones.first?.label, "左")
        XCTAssertEqual(stats.topOffCenterKeys.first?.displayLabel, "P")
        XCTAssertEqual(stats.topOffCenterKeys.first?.meanDistancePt ?? 0, 13, accuracy: 0.01)
        XCTAssertEqual(stats.topOffCenterKeys.count, 4)
        XCTAssertEqual(TouchProfilingAnalysis(events: []).stats(), .empty)
    }

    // MARK: - TP4 Fixed-template report and JSON

    func testTP4ReportTemplateGripMetadataAndJSONSchema() throws {
        let f = try XCTUnwrap(TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: 402).first { $0.char == "j" }?.frame)
        let taps = (0..<3).map { i in
            TouchProfilingKeyboardTap(sessionID: "s", time: 10 + Double(i) * 0.5, mode: "zh", key: "j",
                                      x: f.midX + 2, y: f.midY - 1, keyCenterX: f.midX, keyCenterY: f.midY, keyboardWidth: 402)
        }
        let analysis = TouchProfilingAnalysis(taps: taps, startedAt: 10)
        let session = analysis.buildSession(
            metadata: sampleMetadata(width: 390),
            gripMode: .oneHandRight,
            intendedText: "  我愛你 ",
            userNote: "走路中"
        )
        XCTAssertEqual(session.schemaVersion, 2)
        XCTAssertEqual(session.source, "system_keyboard")
        XCTAssertEqual(session.keyboardSizePt.width, 402, "keyboard width comes from the keyboard's taps")
        XCTAssertEqual(session.activeModel, "v4.2")
        XCTAssertEqual(session.intendedText, "我愛你")

        let json = try XCTUnwrap(String(data: session.encodedJSONData(), encoding: .utf8))
        XCTAssertTrue(json.contains(#""grip_mode" : "one_hand_right""#))
        XCTAssertTrue(json.contains(#""source" : "system_keyboard""#))
        XCTAssertTrue(json.contains(#""user_note" : "走路中""#))
        XCTAssertEqual(try TouchProfilingSession.decode(from: session.encodedJSONData()), session)

        let fileName = TouchProfilingFileExporter.fileName(for: session)
        XCTAssertEqual(fileName, "taipo-touch-profile-20261215T044500.json")
        let report = TouchProfilingReport(session: session, stats: analysis.stats(), attachmentFileName: fileName)
        XCTAssertEqual(report.subject, "[Taipo Touch Profile] 402pt / one_hand_right / 未記錄 / 3 taps")
        XCTAssertEqual(TouchProfilingReport.recipient, "support@taipo.dev")
        XCTAssertEqual(TouchProfilingReport.attachmentMimeType, "application/json")
        let lines = report.body.components(separatedBy: "\n")
        XCTAssertEqual(lines[0], "Taipo 觸控落點報告")
        XCTAssertEqual(lines[2], "裝置：iPhone17,1 · 螢幕 402×874 pt @3x · 鍵盤寬 402 pt")
        XCTAssertEqual(lines[3], "版本：App 1.0.1 (202612151245) · 模型 v4.2")
        XCTAssertEqual(lines[4], "握法：右手單手 (one_hand_right)")
        XCTAssertEqual(lines[5], "校準方式：未記錄（舊版）")
        XCTAssertEqual(lines[6], "打字習慣：（未填）")
        XCTAssertEqual(lines[7], "原意：我愛你")
        XCTAssertEqual(lines[8], "點擊：3 次 · 時長 1.0 秒 · 速度 36.0 WPM · dt 中位數 500 ms")
        XCTAssertEqual(lines[9], "偏移距離（pt）：平均 2.2 · 中位數 2.2 · p90 2.2 · 最大 2.2")
        XCTAssertEqual(lines[10], "平均偏移方向：dx +2.0, dy -1.0 pt")
        XCTAssertTrue(lines.contains("- 注音第3列：3 次 · dx +2.0, dy -1.0"))
        XCTAssertTrue(lines.contains("1. ㄨ：3 次 · 距離 2.2 · dx +2.0, dy -1.0"))
        XCTAssertTrue(lines.contains("使用者備註：走路中"))
        XCTAssertTrue(lines.contains("附檔：\(fileName)（完整點擊紀錄 JSON）"))

        let noNote = analysis.buildSession(metadata: sampleMetadata(), gripMode: .twoThumb, intendedText: nil, userNote: "  ")
        let noNoteBody = TouchProfilingReport(session: noNote, stats: analysis.stats(), attachmentFileName: fileName).body
        XCTAssertTrue(noNoteBody.contains("使用者備註：（無）"))
        XCTAssertTrue(noNoteBody.contains("原意：（未填）"))
        XCTAssertEqual(TouchProfilingGripMode.allCases.map(\.rawValue), ["two_thumb", "one_hand_right", "one_hand_left"])
    }

    // MARK: - TP12 Calibration mode

    @MainActor
    func testTP12CalibrationModeOffOverridesHierarchicalSetting() throws {
        try assertCalibrationReport(
            appliedVariants: [nil], expectedEventModes: ["off"],
            subjectMode: "off", label: "關閉（未啟用握姿校準）"
        )
    }

    @MainActor
    func testTP12CalibrationModeTwoZoneSurvivesSettingsChangeAfterRecording() throws {
        try assertCalibrationReport(
            appliedVariants: [.twoZone, .twoZone], expectedEventModes: ["two_zone", "two_zone"],
            subjectMode: "two_zone", label: "標準（2 區）"
        )
    }

    @MainActor
    func testTP12CalibrationModeHierarchical() throws {
        try assertCalibrationReport(
            appliedVariants: [.hierarchical], expectedEventModes: ["hierarchical"],
            subjectMode: "hierarchical", label: "進階分層（3 層，試用）"
        )
    }

    @MainActor
    func testTP12CalibrationModeMixed() throws {
        try assertCalibrationReport(
            appliedVariants: [.twoZone, .hierarchical], expectedEventModes: ["two_zone", "hierarchical"],
            subjectMode: "mixed", label: "混用（錄製途中曾切換）"
        )
    }

    @MainActor
    private func assertCalibrationReport(
        appliedVariants: [SpatialCalibrationVariant?],
        expectedEventModes: [String],
        subjectMode: String,
        label: String
    ) throws {
        let suite = "tp-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = IOSKey2TextSettings(defaults: defaults)
        settings.zhuyinLayoutAlignment = .grid
        let model = calibrationReportModel(settings: settings)
        model.startRecording()
        defer { model.teardown() }
        for (index, variant) in appliedVariants.enumerated() {
            settings.gripCalibrationEnabled = variant != nil
            settings.spatialCalibrationVariant = variant ?? .hierarchical
            let appliedVariant = settings.gripCalibrationEnabled ? settings.spatialCalibrationVariant : nil
            XCTAssertTrue(try keyboardTap(
                bridge, now: 101 + Double(index) * 0.1, width: 420,
                calibrationMode: TouchProfilingCalibrationMode(appliedVariant: appliedVariant)
            ))
        }
        model.stopRecording()
        settings.gripCalibrationEnabled = true
        settings.spatialCalibrationVariant = .hierarchical
        let export = try model.makeExport()
        defer { try? FileManager.default.removeItem(at: export.fileURL) }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: export.jsonData) as? [String: Any])
        XCTAssertEqual(json["calibration_mode"] as? String, subjectMode)
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.compactMap { $0["calibration_mode"] as? String }, expectedEventModes)
        XCTAssertEqual(try TouchProfilingSession.decode(from: export.jsonData), export.session)
        XCTAssertEqual(export.report.subject, "[Taipo Touch Profile] 420pt / two_thumb / \(subjectMode) / \(appliedVariants.count) taps")
        XCTAssertTrue(export.report.body.contains("\n校準方式：\(label)\n排列：對齊 (grid)\n"))
    }

    @MainActor
    func testTP12LegacyTapAndReportDecodeWithoutCalibrationMode() throws {
        let suite = "tp-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = calibrationReportModel(settings: IOSKey2TextSettings(defaults: defaults))
        model.startRecording()
        defer { model.teardown() }
        let lock = try XCTUnwrap(model.lock)
        let legacyLine = #"{"sid":"\#(lock.sessionID)","t":101,"mode":"zh","key":"j","x":1,"y":1,"cx":1,"cy":1,"kw":420}"#
        try Data((legacyLine + "\n").utf8).write(to: bridge.directory.appendingPathComponent("events.jsonl"))
        model.stopRecording()
        let export = try model.makeExport()
        defer { try? FileManager.default.removeItem(at: export.fileURL) }
        XCTAssertFalse(String(decoding: export.jsonData, as: UTF8.self).contains("calibration_mode"))
        let decoded = try TouchProfilingSession.decode(from: export.jsonData)
        XCTAssertNil(decoded.calibrationMode)
        XCTAssertEqual(decoded.events.count, 1)
        XCTAssertNil(decoded.events.first?.calibrationMode)
        let report = TouchProfilingReport(session: decoded, stats: model.stats, attachmentFileName: export.fileName)
        XCTAssertEqual(report.subject, "[Taipo Touch Profile] 420pt / two_thumb / 未記錄 / 1 taps")
        XCTAssertTrue(report.body.contains("\n校準方式：未記錄（舊版）\n排列：標準 (standard)\n"))
    }

    @MainActor
    private func calibrationReportModel(settings: IOSKey2TextSettings) -> TouchProfilingSessionModel {
        TouchProfilingSessionModel(
            bridge: bridge, settings: settings, now: { Date(timeIntervalSince1970: 100) },
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
    }

    // MARK: - TP9 Typing habit

    func testTP9TypingHabitEncodesInJSONAndReportAndOldJSONStillDecodes() throws {
        let f = try XCTUnwrap(TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: 402).first { $0.char == "j" }?.frame)
        let tap = TouchProfilingKeyboardTap(sessionID: "s", time: 10, mode: "zh", key: "j",
                                            x: f.midX, y: f.midY, keyCenterX: f.midX, keyCenterY: f.midY, keyboardWidth: 402)
        let analysis = TouchProfilingAnalysis(taps: [tap], startedAt: 10)
        XCTAssertEqual(TouchProfilingTypingHabit.allCases.map(\.rawValue), ["blind", "semi_blind", "look_at_keys", "custom"])
        XCTAssertEqual(TouchProfilingTypingHabit.allCases.map(\.displayName), ["幾乎盲打", "偶爾看鍵", "常看鍵找字", "自訂"])

        let semi = analysis.buildSession(metadata: sampleMetadata(), gripMode: .twoThumb, typingHabit: .semiBlind,
                                         typingHabitCustom: "ignored", intendedText: nil, userNote: nil)
        XCTAssertEqual(semi.typingHabit, .semiBlind)
        XCTAssertNil(semi.typingHabitCustom, "custom text is kept only for .custom")
        let semiJSON = try XCTUnwrap(String(data: semi.encodedJSONData(), encoding: .utf8))
        XCTAssertTrue(semiJSON.contains(#""typing_habit" : "semi_blind""#))
        XCTAssertFalse(semiJSON.contains("typing_habit_custom"))
        XCTAssertTrue(TouchProfilingReport(session: semi, stats: analysis.stats(), attachmentFileName: "a.json")
            .body.contains("打字習慣：偶爾看鍵 (semi_blind)"))

        let custom = analysis.buildSession(metadata: sampleMetadata(), gripMode: .twoThumb, typingHabit: .custom,
                                           typingHabitCustom: "  單手看鍵＋語音混用 ", intendedText: nil, userNote: nil)
        XCTAssertEqual(custom.typingHabitCustom, "單手看鍵＋語音混用")
        let customJSON = try XCTUnwrap(String(data: custom.encodedJSONData(), encoding: .utf8))
        XCTAssertTrue(customJSON.contains(#""typing_habit" : "custom""#))
        XCTAssertTrue(customJSON.contains(#""typing_habit_custom" : "單手看鍵＋語音混用""#))
        XCTAssertEqual(try TouchProfilingSession.decode(from: custom.encodedJSONData()), custom)
        XCTAssertTrue(TouchProfilingReport(session: custom, stats: analysis.stats(), attachmentFileName: "a.json")
            .body.contains("打字習慣：自訂：單手看鍵＋語音混用 (custom)"))

        // A file written before Behavior 7b has neither key and still decodes.
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: custom.encodedJSONData()) as? [String: Any])
        old.removeValue(forKey: "typing_habit")
        old.removeValue(forKey: "typing_habit_custom")
        let decoded = try TouchProfilingSession.decode(from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(decoded.typingHabit)
        XCTAssertNil(decoded.typingHabitCustom)
        XCTAssertEqual(decoded.events, custom.events)
    }

    @MainActor
    func testTP9SessionModelExportsTypingHabit() throws {
        let model = TouchProfilingSessionModel(
            bridge: bridge,
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp-\(UUID().uuidString)"))),
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
        XCTAssertNil(model.typingHabit, "Spec 057 TH1: unset until the user picks")
        model.typingHabit = .custom
        model.customTypingHabit = "看鍵"
        let export = try model.makeExport()
        XCTAssertEqual(export.session.typingHabit, .custom)
        XCTAssertEqual(export.session.typingHabitCustom, "看鍵")
    }

    /// Spec 057 TH1: nobody is labelled `blind` by default; an unset habit exports as nil and the
    /// report says it was not filled in.
    @MainActor
    func testTH1TypingHabitDefaultsToUnsetAndExportsNil() throws {
        let model = TouchProfilingSessionModel(
            bridge: bridge,
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp-\(UUID().uuidString)"))),
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
        XCTAssertNil(model.typingHabit)
        let export = try model.makeExport()
        XCTAssertNil(export.session.typingHabit)
        XCTAssertEqual(TouchProfilingReport.typingHabitText(export.session), "（未填）")
    }

    // MARK: - TP10 Preset quick-test pack

    @MainActor
    func testTP10PresetsFillIntendedTextAndCustomModeKeepsUserText() throws {
        let presets = TouchProfilingPresets.sentences
        XCTAssertEqual(presets.count, 3)
        XCTAssertEqual(presets[2], "這個 API 的 delay 有點高先幫我測一下吧")
        XCTAssertTrue(presets[2].contains { $0.isASCII && $0.isLetter }, "one sentence mixes English")
        XCTAssertEqual((0..<3).map(TouchProfilingPresets.label(at:)), ["第 1/3 句", "第 2/3 句", "第 3/3 句"])

        let model = TouchProfilingSessionModel(
            bridge: bridge,
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp-\(UUID().uuidString)"))),
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
        XCTAssertEqual(model.textMode, .preset, "the preset pack is the default")
        XCTAssertEqual(model.intendedText, presets[0])

        model.selectPreset(2)
        XCTAssertEqual(model.presetIndex, 2)
        XCTAssertEqual(model.intendedText, presets[2])
        model.selectPreset(7)
        XCTAssertEqual(model.presetIndex, 2, "an out-of-range index is ignored")

        model.setTextMode(.custom)
        XCTAssertEqual(model.textMode, .custom)
        XCTAssertEqual(model.intendedText, "", "custom mode starts empty")
        model.intendedText = "我自己的句子"
        model.selectPreset(1)
        XCTAssertEqual(model.textMode, .preset)
        XCTAssertEqual(model.intendedText, presets[1])
        model.setTextMode(.custom)
        XCTAssertEqual(model.intendedText, "我自己的句子", "custom text survives a trip to presets")
        model.setTextMode(.preset)
        XCTAssertEqual(model.intendedText, presets[1])
        XCTAssertEqual(try model.makeExport().session.intendedText, presets[1])
    }

    // MARK: - TP11 Main-page entry

    /// Spec 066 moved the entry to 「手滑修正」. One entry, for every tester, with its privacy note.
    func testTP11TouchProfilingEntryIsOnTheSlipCorrectionPageOutsideDeveloperMode() throws {
        let app = try Self.appSources()
        XCTAssertEqual(app.components(separatedBy: "openTouchProfilingSandboxButton").count - 1, 1)
        let page = try String(contentsOf: Self.appDirectory.appendingPathComponent("Settings/SlipCorrectionPage.swift"), encoding: .utf8)
        XCTAssertTrue(page.contains("accessibilityIdentifier(\"openTouchProfilingSandboxButton\")"))
        // The page reads Developer Mode only for a note above; nothing gates the entry's own section.
        let above = try XCTUnwrap(page.range(of: "SettingsCaption(\"平常打字不記錄文字"))
        let entry = try XCTUnwrap(page.range(of: "openTouchProfilingSandboxButton"))
        XCTAssertFalse(page[above.upperBound..<entry.lowerBound].contains("if "), "the entry is not gated behind Developer Mode")
        XCTAssertTrue(page.contains("平常打字不記錄文字"))
        XCTAssertTrue(page.contains("只在測試區記錄"))
    }

    private static let appDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("App")

    /// All Swift files of the main app.
    private static func appSources() throws -> String {
        let files = FileManager.default.enumerator(at: appDirectory, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    }

    // MARK: - TP5 Model label

    func testTP5ModelLabelIsV42() {
        XCTAssertEqual(IOSKey2TextModelVariant.v4.displayTag, "v4.2")
        XCTAssertEqual(IOSKey2TextModelVariant.v4.rawValue, "v4", "stored setting value is unchanged")
    }

    func testTP5BundledTokenizerDeclaresIOSToken() throws {
        let dir = try requireBundledKey2TextV4()
        let data = try Data(contentsOf: dir.appendingPathComponent("key_tokenizer.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let special = try XCTUnwrap(json["special_ids"] as? [String: Any])
        XCTAssertNotNil(special["ios"], "v4.2 declares the ios domain token")
    }

    // MARK: - Geometry parity & defaults

    func testSharedKeyboardGeometryExactParityAcrossDeviceWidths() throws {
        for width: CGFloat in [320, 375, 390, 393, 402, 420, 430, 440] {
            XCTAssertEqual(TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: width),
                           GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width)), "Zhuyin @\(width)")
            XCTAssertEqual(TouchProfilingKeyboardGeometry.zhuyinKeys(forKeyboardWidth: width).count, 41)
            XCTAssertEqual(TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: width),
                           GboardEnglishGeometry.makeKeys(keyboardWidth: Double(width)), "English @\(width)")
            XCTAssertEqual(TouchProfilingKeyboardGeometry.englishKeys(forKeyboardWidth: width).count, 26)
            XCTAssertEqual(TouchProfilingKeyboardGeometry.gridSize(for: .zh, keyboardWidth: width).width,
                           GboardKeyboardMetrics.usableWidth(forKeyboardWidth: width))
        }
    }

    func testFreshInstallDefaultsToDeveloperModeOffAndV4Model() throws {
        let suite = "com.unknowntpo.taipo.ios.test.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertFalse(settings.developerModeEnabled, "Fresh install must default Developer Mode OFF")
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(IOSKey2TextModelVariant.defaultVariant, .v4)
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4)

        settings.developerModeEnabled = true
        defaults.set("v3.1", forKey: IOSKey2TextSettings.Keys.modelVariant)
        let reloaded = IOSKey2TextSettings(defaults: defaults)
        XCTAssertTrue(reloaded.developerModeEnabled)
        XCTAssertNil(reloaded.storedModelVariant)
        XCTAssertEqual(reloaded.modelVariant(bundled: [.v4]), .v4)
    }

    // MARK: - TP6 Keyboard source guard

    func testTP6PrivacyGuardKeyboardWritesOnlyThroughGatedBridge() throws {
        let iosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let keyboardDir = iosDir.appendingPathComponent("Keyboard", isDirectory: true)
        guard FileManager.default.fileExists(atPath: keyboardDir.path) else {
            throw XCTSkip("Source directory not reachable at \(keyboardDir.path)")
        }
        let forbidden = ["FileHandle", "write(to:", "touch_pt", "top3_probs", "touch_cov_samples", "taipo-touch-profile",
                         "TouchProfilingRecordingLock", "events.jsonl", "startSession", "readTaps"]
        let files = try FileManager.default.contentsOfDirectory(at: keyboardDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        var bridgeCalls = 0
        for url in files {
            let content = try String(contentsOf: url, encoding: .utf8)
            for token in forbidden {
                XCTAssertFalse(content.contains(token), "PRIVACY RED LINE: \(url.lastPathComponent) contains '\(token)'")
            }
            bridgeCalls += content.components(separatedBy: ".recordKeyboardTap(").count - 1
        }
        XCTAssertEqual(bridgeCalls, 1, "the keyboard has exactly one Touch Profiling call site")

        let controller = try String(contentsOf: keyboardDir.appendingPathComponent("KeyboardViewController.swift"), encoding: .utf8)
        let start = try XCTUnwrap(controller.range(of: "private func recordProfilingTap("))
        let body = String(controller[start.lowerBound...].prefix(900))
        XCTAssertTrue(body.contains("guard hasFullAccess, !isSecureInput"), "Full Access and secure input are checked first")
        XCTAssertTrue(body.contains("hasFullAccess: hasFullAccess"))
        XCTAssertTrue(body.contains("isSecureInput: isSecureInput"))

        // The gate itself checks all three conditions.
        let shared = try String(contentsOf: iosDir.appendingPathComponent("Shared/TouchProfilingAppGroupBridge.swift"), encoding: .utf8)
        XCTAssertTrue(shared.contains("guard hasFullAccess, !isSecureInput, let lock, !lock.sessionID.isEmpty else { return false }"))
        XCTAssertTrue(shared.contains("return now <= lock.expiresAt"))

        // The hidden 5-tap version Easter egg stays removed.
        let appContent = try Self.appSources()
        XCTAssertFalse(appContent.contains("DeveloperModeTapCounter"))
        XCTAssertFalse(appContent.contains("tapVersion"))
    }
}
