import CoreGraphics
import Foundation
import TaipoIME
@testable import TaipoIOSShared
import TaipoKey2Text
import UIKit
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

    private static let fieldID = "f1"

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
        // The test field of the recording that runs; IOSTouchProfilingFieldTests covers the others and the delay.
        let lock = bridge.readLock()
        let testField = field(lock?.fieldID ?? Self.fieldID, hasFullAccess: hasFullAccess, isSecureInput: isSecureInput)
        let tap = TouchProfilingKeyboardTap(
            sessionID: lock?.sessionID ?? "",
            time: now,
            mode: mode,
            key: key,
            x: TouchProfilingAppGroupBridge.round2(frame.midX + dx),
            y: TouchProfilingAppGroupBridge.round2(frame.midY + dy),
            keyCenterX: TouchProfilingAppGroupBridge.round2(frame.midX),
            keyCenterY: TouchProfilingAppGroupBridge.round2(frame.midY),
            keyboardWidth: width,
            calibrationMode: calibrationMode
        )
        return bridge.confirm(tap, tappedIn: testField, now: testField, at: now)
    }

    /// The file with the taps of the recording that runs.
    private func eventsFile(_ bridge: TouchProfilingAppGroupBridge) -> URL {
        let files = (try? FileManager.default.contentsOfDirectory(at: bridge.directory, includingPropertiesForKeys: nil)) ?? []
        return files.first { $0.lastPathComponent.hasPrefix("events") } ?? bridge.directory.appendingPathComponent("events.jsonl")
    }

    private static let document = UUID()

    private func field(_ id: String = IOSTouchProfilingTests.fieldID, hasFullAccess: Bool = true, isSecureInput: Bool = false) -> TouchProfilingField {
        TouchProfilingField(hasFullAccess: hasFullAccess, isSecureInput: isSecureInput,
                            contentType: TouchProfilingField.contentType(id: id), document: Self.document)
    }

    // MARK: - TP1 Recording gate

    func testTP1RecordingGateAllowsOnlyActiveLockWithFullAccessOutsideSecureInput() throws {
        let lock = TouchProfilingRecordingLock(sessionID: "s1", startedAt: 100, heartbeatAt: 100, expiresAt: 103, fieldID: Self.fieldID)
        XCTAssertTrue(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: false), lock: lock, now: 102.9))
        XCTAssertTrue(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: false), lock: lock, now: 103.0))
        XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: false), lock: lock, now: 103.01), "expired")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: false), lock: nil, now: 101), "no lock")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: false, isSecureInput: false), lock: lock, now: 101), "no Full Access")
        XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: true), lock: lock, now: 101), "secure input")
        let emptyID = TouchProfilingRecordingLock(sessionID: "", startedAt: 100, heartbeatAt: 100, expiresAt: 103, fieldID: Self.fieldID)
        XCTAssertFalse(TouchProfilingRecordingGate.allows(field: field(hasFullAccess: true, isSecureInput: false), lock: emptyID, now: 101))

        // Through the keyboard entry point: no lock → nothing written (e.g. typing in LINE).
        let bridge = self.bridge
        XCTAssertFalse(try keyboardTap(bridge, now: 50))
        let started = try bridge.startSession(now: 100, sessionID: "s1", fieldID: Self.fieldID)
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
        try bridge.startSession(now: 100, sessionID: "s1", fieldID: Self.fieldID)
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
        let handle = try FileHandle(forWritingTo: eventsFile(bridge))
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
        try bridge.startSession(now: 200, sessionID: "s2", fieldID: Self.fieldID)
        XCTAssertTrue(bridge.readTaps(sessionID: "s1").isEmpty)
        var written = 0
        var t: TimeInterval = 200
        while try keyboardTap(bridge, now: t) {
            written += 1
            t += 0.0005
            XCTAssertLessThan(written, 10_000)
        }
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(
            atPath: eventsFile(bridge).path)[.size] as? NSNumber)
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

    // MARK: - TP25 Touch counts and why the recording ended

    func testTP25CountsAreSummedAndTheFileIsNeverBroughtBack() throws {
        try bridge.startSession(now: 100, sessionID: "s1", fieldID: Self.fieldID)
        XCTAssertEqual(bridge.readTouchCounts(sessionID: "s1"), ["down": 0, "sent": 0, "cancelled": 0, "not_recorded": 0, "slid_out": 0])
        XCTAssertTrue(bridge.appendTouchCounts(["down": 2, "sent": 1], sessionID: "s1"))
        XCTAssertTrue(bridge.appendTouchCounts(["down": 1, "not_recorded": 1], sessionID: "s1"))
        let url = bridge.countsURL("s1")
        let broken = Data("{\"down\":-5,\"sent\":9223372036854775807,\"j\":3}\nnull\n{\"down\":".utf8)
        try (Data(contentsOf: url) + broken).write(to: url)
        XCTAssertEqual(bridge.readTouchCounts(sessionID: "s1"), ["down": 3, "sent": 1, "cancelled": 0, "not_recorded": 1, "slid_out": 0])

        bridge.deleteEvents()
        XCTAssertFalse(bridge.appendTouchCounts(["down": 1], sessionID: "s1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(bridge.readTouchCounts(sessionID: "s1"))
    }

    @MainActor
    func testTP25TheReportSaysWhyTheRecordingEnded() throws {
        func permissions(_ value: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: value], ofItemAtPath: groupBridge.directory.path)
        }
        let lockURL = groupBridge.lockURL
        let endings: [(TouchProfilingStopReason, String, (TouchProfilingSessionModel) throws -> Void)] = [
            (.user, "使用者按停止 (user_stop)", { $0.toggleRecording() }),
            (.appInactive, "App 離開前景 (app_inactive)", { $0.handleScenePhase(isActive: false) }),
            (.appBackground, "App 離開前景 (app_background)", {
                $0.handleScenePhase(isActive: false)
                $0.handleScenePhase(isActive: false, isBackground: true)
            }),
            (.appInactive, "App 離開前景 (app_inactive)", { // back in front before it left for good
                $0.handleScenePhase(isActive: false)
                $0.handleScenePhase(isActive: true)
                $0.handleScenePhase(isActive: false)
                $0.handleScenePhase(isActive: false, isBackground: true)
            }),
            (.lockMissing, "錄製鎖檔不見或不能用 (lock_missing)", {
                try FileManager.default.removeItem(at: lockURL)
                $0.heartbeatTick()
            }),
            (.lockUnreadable, "錄製鎖檔不見或不能用 (lock_unreadable)", {
                try Data("{".utf8).write(to: lockURL)
                $0.heartbeatTick()
            }),
            (.lockReplaced, "錄製鎖檔不見或不能用 (lock_replaced)", {
                try self.groupBridge.startSession(now: 1000, sessionID: "another", fieldID: "f2")
                $0.heartbeatTick()
            }),
            (.lockWriteFailed, "錄製鎖檔不見或不能用 (lock_write_failed)", {
                try permissions(0o500)
                $0.heartbeatTick()
                try permissions(0o700)
            }),
            (.pageClosed, "其他 (page_closed)", { $0.teardown() }),
        ]
        for (reason, text, end) in endings {
            let model = try makeModel()
            model.startRecording()
            model.heartbeatTick()
            XCTAssertTrue(model.isRecording, "control: a heartbeat alone does not end it")
            XCTAssertNil(model.stopReason)
            try end(model)
            XCTAssertFalse(model.isRecording, text)
            XCTAssertEqual(model.stopReason, reason, "TP25-STOP-REASON: \(reason.rawValue)")
            let export = try model.makeExport()
            XCTAssertEqual(try TouchProfilingSession.decode(from: export.jsonData).stopReason, reason)
            XCTAssertTrue(export.report.body.contains("\n停止原因：\(text)\n"), export.report.body)
            model.clearResult()
            XCTAssertNil(model.stopReason)
            XCTAssertNil(model.touchCounts)
        }
    }

    /// Another page records now. This one ends, whether it has noticed or not, clears its result and closes: the lock and the
    /// files of the other recording stay, and it goes on.
    @MainActor
    func testTP25AnotherRecordingKeepsItsLockAndFiles() throws {
        let ends: [(String, (TouchProfilingSessionModel) -> Void)] = [
            ("lock_replaced", { $0.heartbeatTick() }),
            ("Stop", { $0.stopRecording() }),
            ("background", { $0.handleScenePhase(isActive: false, isBackground: true) }),
            ("closed", { $0.teardown() }),
        ]
        for (what, end) in ends {
            let old = try makeModel(), new = try makeModel()
            old.startRecording()
            XCTAssertTrue(try keyboardTap(groupBridge, now: 1000.5), "TP25 control")
            new.startRecording()
            let lock = try XCTUnwrap(new.lock)
            XCTAssertTrue(try keyboardTap(groupBridge, now: 1001), "TP25 control")
            XCTAssertTrue(groupBridge.appendTouchCounts(["down": 1], sessionID: lock.sessionID), "TP25 control")
            let crashed = groupBridge.eventsURL("crashed")
            try Data().write(to: crashed)
            func check(_ step: String) {
                XCTAssertEqual(groupBridge.readLock(), lock, "TP25-DELETED-ANOTHER-RECORDING: lock, \(what), \(step)")
                XCTAssertEqual(groupBridge.readTaps(sessionID: lock.sessionID).count, 1, "TP25-DELETED-ANOTHER-RECORDING: taps, \(what), \(step)")
                XCTAssertEqual(groupBridge.readTouchCounts(sessionID: lock.sessionID)?["down"], 1, "TP25-DELETED-ANOTHER-RECORDING: counts, \(what), \(step)")
            }
            end(old)
            XCTAssertFalse(old.isRecording)
            check("ended")
            old.clearResult()
            XCTAssertNil(old.clearError, what)
            XCTAssertFalse(old.canClear, "the files of the other recording are no leftovers")
            XCTAssertFalse(exists(crashed), "what belongs to nobody goes")
            check("cleared")
            old.teardown()
            check("closed")

            new.heartbeatTick()
            XCTAssertTrue(new.isRecording, what)
            new.stopRecording()
            XCTAssertEqual(new.stats.tapCount, 1, what)
            new.teardown()
            XCTAssertFalse(exists(groupBridge.directory), "TP25 control: its own files go")
        }
    }

    /// Another page records now, but its lock cannot be read: it may be that of this page or not, so it stays.
    @MainActor
    func testTP25ALockThatCannotBeReadStays() throws {
        let old = try makeModel(), new = try makeModel()
        old.startRecording()
        new.startRecording()
        let lock = try XCTUnwrap(new.lock), lockURL = groupBridge.lockURL
        func permissions(_ value: Int) { try? FileManager.default.setAttributes([.posixPermissions: value], ofItemAtPath: lockURL.path) }
        permissions(0)
        defer { permissions(0o600) }
        XCTAssertNil(groupBridge.readLock(), "TP25 control")
        let steps: [(String, () -> Void)] = [("Stop", { old.stopRecording() }), ("clear", { old.clearResult() }), ("close", { old.teardown() })]
        for (what, act) in steps {
            act()
            XCTAssertTrue(exists(lockURL), "TP25-DELETED-UNREADABLE-LOCK: \(what)")
            XCTAssertTrue(exists(groupBridge.eventsURL(lock.sessionID)), "TP25-DELETED-UNREADABLE-LOCK: taps, \(what)")
        }
        XCTAssertNotNil(old.clearError, "it was not cleared")
        XCTAssertTrue(old.canClear, "the button stays")
        permissions(0o600)
        XCTAssertEqual(groupBridge.readLock(), lock)
        new.heartbeatTick()
        XCTAssertTrue(new.isRecording)
        new.teardown()
        XCTAssertFalse(exists(groupBridge.directory))
    }

    /// The timer of the other page is late, so its lock has expired, but the next tick extends it. This page leaves it alone.
    /// After a minute nobody can go on with a lock: then it is a leftover.
    @MainActor
    func testTP25ARecordingThatCanGoOnKeepsItsFiles() throws {
        var clock: TimeInterval = 1000
        let old = try makeModel(now: { clock }), new = try makeModel(now: { clock })
        new.startRecording()
        let id = try XCTUnwrap(new.lock?.sessionID), limit = TouchProfilingAppGroupBridge.lockLifetime + TouchProfilingAppGroupBridge.renewalLimit
        clock = 1010
        XCTAssertNil(groupBridge.activeLock(now: clock), "TP25 control: it has expired")
        let steps: [(String, () -> Void)] = [("clear", { old.clearResult() }), ("close", { old.teardown() })]
        for (what, act) in steps {
            act()
            XCTAssertEqual(groupBridge.readLock()?.sessionID, id, "TP25-DELETED-RENEWABLE-RECORDING: \(what)")
            XCTAssertTrue(exists(groupBridge.eventsURL(id)), "TP25-DELETED-RENEWABLE-RECORDING: taps, \(what)")
        }
        XCTAssertNil(old.clearError)
        new.heartbeatTick()
        XCTAssertTrue(new.isRecording)

        clock = 1010 + limit
        XCTAssertNoThrow(try groupBridge.deleteAllFiles(own: nil, now: clock))
        XCTAssertTrue(exists(groupBridge.eventsURL(id)), "the last moment")
        clock += 1
        new.heartbeatTick()
        XCTAssertFalse(new.isRecording, "too late to go on")
        XCTAssertEqual(new.stopReason, .other)
        try groupBridge.startSession(now: 1000, sessionID: "crashed", fieldID: Self.fieldID)
        old.teardown()
        XCTAssertFalse(exists(groupBridge.directory), "a leftover goes")
    }

    /// A file of an older version has neither; the report does not make them up.
    func testTP25AnOldReportHasNoCounts() throws {
        let old = TouchProfilingAnalysis(events: []).buildSession(metadata: sampleMetadata(), gripMode: .twoThumb, intendedText: nil, userNote: nil)
        let data = try old.encodedJSONData()
        XCTAssertTrue(Self.keys(try JSONSerialization.jsonObject(with: data)).isDisjoint(with: ["touch_counts", "stop_reason"]))
        let session = try TouchProfilingSession.decode(from: data)
        XCTAssertEqual(session, old)
        let body = TouchProfilingReport(session: session, stats: .empty, attachmentFileName: "a.json").body
        for words in ["觸控次數", "停止原因"] { XCTAssertFalse(body.contains(words), words) }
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

        let fileName = TouchProfilingReportFiles.fileName(for: session)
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

    // MARK: - TP18 Calibration mode

    @MainActor
    func testTP18CalibrationModeOffOverridesHierarchicalSetting() throws {
        try assertCalibrationReport(
            appliedVariants: [nil], expectedEventModes: ["off"],
            subjectMode: "off", label: "關閉（未啟用握姿校準）"
        )
    }

    @MainActor
    func testTP18CalibrationModeTwoZoneSurvivesSettingsChangeAfterRecording() throws {
        try assertCalibrationReport(
            appliedVariants: [.twoZone, .twoZone], expectedEventModes: ["two_zone", "two_zone"],
            subjectMode: "two_zone", label: "標準（2 區）"
        )
    }

    @MainActor
    func testTP18CalibrationModeHierarchical() throws {
        try assertCalibrationReport(
            appliedVariants: [.hierarchical], expectedEventModes: ["hierarchical"],
            subjectMode: "hierarchical", label: "進階分層（3 層，試用）"
        )
    }

    @MainActor
    func testTP18CalibrationModeMixed() throws {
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
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: export.jsonData) as? [String: Any])
        XCTAssertEqual(json["calibration_mode"] as? String, subjectMode)
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.compactMap { $0["calibration_mode"] as? String }, expectedEventModes)
        XCTAssertEqual(try TouchProfilingSession.decode(from: export.jsonData), export.session)
        XCTAssertEqual(export.report.subject, "[Taipo Touch Profile] 420pt / two_thumb / \(subjectMode) / \(appliedVariants.count) taps")
        XCTAssertTrue(export.report.body.contains("\n校準方式：\(label)\n排列：對齊 (grid)\n"))
    }

    @MainActor
    func testTP18LegacyTapAndReportDecodeWithoutCalibrationMode() throws {
        let suite = "tp-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = calibrationReportModel(settings: IOSKey2TextSettings(defaults: defaults))
        model.startRecording()
        defer { model.teardown() }
        let lock = try XCTUnwrap(model.lock)
        let legacyLine = #"{"sid":"\#(lock.sessionID)","t":101,"mode":"zh","key":"j","x":1,"y":1,"cx":1,"cy":1,"kw":420}"#
        try Data((legacyLine + "\n").utf8).write(to: eventsFile(bridge))
        model.stopRecording()
        let export = try model.makeExport()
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

    // MARK: - TP12 to TP14 Deleting files

    private var reportFiles: TouchProfilingReportFiles {
        TouchProfilingReportFiles(temporaryDirectory: tempDir.appendingPathComponent("tmp", isDirectory: true),
                                  documentsDirectory: tempDir.appendingPathComponent("Documents", isDirectory: true))
    }

    private var groupBridge: TouchProfilingAppGroupBridge {
        TouchProfilingAppGroupBridge(directory: tempDir.appendingPathComponent("group/touch-profiling", isDirectory: true))
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Files as a crash, an interrupted atomic write and an older version leave them, and one of somebody else.
    private func leaveFilesBehind() throws -> (ours: [URL], oldPreview: URL, other: URL) {
        try groupBridge.startSession(now: 1, sessionID: "crashed", fieldID: Self.fieldID)
        XCTAssertTrue(try keyboardTap(groupBridge, now: 2))
        let shared = try reportFiles.writeShared(Data("{}".utf8), fileName: "taipo-touch-profile-20261201T010203.json")
        let old = reportFiles.temporaryDirectory.appendingPathComponent("taipo-touch-profile-20261130T010203.json")
        let partGroup = groupBridge.directory.appendingPathComponent(".dat.nosync0001")
        let partShared = reportFiles.sharedFolder.appendingPathComponent(".dat.nosync0002")
        let other = reportFiles.temporaryDirectory.appendingPathComponent("other.json")
        for url in [old, partGroup, partShared, other] { try Data("{}".utf8).write(to: url) }
        let ours = [groupBridge.directory.appendingPathComponent("lock.json"),
                    eventsFile(groupBridge), shared, old, partGroup, partShared]
        for url in ours + [other] { XCTAssertTrue(exists(url), "setup: \(url.lastPathComponent)") }
        return (ours, old, other)
    }

    /// The temporary folder exists, as on a device.
    @MainActor
    private func makeModel(now: @escaping () -> TimeInterval = { 1000 }) throws -> TouchProfilingSessionModel {
        try FileManager.default.createDirectory(at: reportFiles.temporaryDirectory, withIntermediateDirectories: true)
        return TouchProfilingSessionModel(
            bridge: groupBridge,
            reportFiles: reportFiles,
            settings: IOSKey2TextSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: "tp-\(UUID().uuidString)"))),
            now: { Date(timeIntervalSince1970: now()) },
            makeMetadata: { _, _ in self.sampleMetadata() }
        )
    }

    /// A model with one recorded tap on screen.
    @MainActor
    private func modelWithResult() throws -> TouchProfilingSessionModel {
        let model = try makeModel()
        model.startRecording()
        XCTAssertTrue(try keyboardTap(groupBridge, now: 1001))
        model.stopRecording()
        XCTAssertTrue(model.hasResult)
        model.testText = "我"
        model.userNote = "走路中"
        return model
    }

    @MainActor
    func testTP12ClearDeletesEveryFileAndNothingElse() throws {
        let model = try modelWithResult()
        _ = try model.makeExport()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: reportFiles.temporaryDirectory.path), [],
                       "the preview writes no file")
        let files = try leaveFilesBehind()
        model.clearResult()
        for url in files.ours { XCTAssertFalse(exists(url), url.lastPathComponent) }
        XCTAssertTrue(exists(files.other), "a file of somebody else")
        XCTAssertFalse(model.hasResult)
        XCTAssertNil(model.clearError)
        XCTAssertEqual(model.testText, "")
        XCTAssertEqual(model.userNote, "")
        model.startRecording()
        XCTAssertTrue(model.isRecording, "recording works again without the folder")
        model.teardown()
    }

    /// After a crash there is no result: the page offers 「清除結果」 and deletes nothing by itself. Closing it deletes
    /// the files of this version only.
    @MainActor
    func testTP12OpeningOnlyLooksAndClosingKeepsOldVersionFiles() throws {
        let files = try leaveFilesBehind()
        let model = try makeModel()
        XCTAssertFalse(model.canClear)
        model.findLeftoverFiles()
        XCTAssertTrue(model.canClear)
        XCTAssertFalse(model.hasResult)
        for url in files.ours { XCTAssertTrue(exists(url), "opening deleted \(url.lastPathComponent)") }

        model.teardown()
        XCTAssertFalse(exists(groupBridge.directory))
        XCTAssertFalse(exists(reportFiles.sharedFolder))
        XCTAssertTrue(exists(files.oldPreview), "an older version's file waits for 「清除結果」")
        model.findLeftoverFiles()
        model.clearResult()
        XCTAssertFalse(exists(files.oldPreview))
        XCTAssertFalse(model.canClear)
    }

    // MARK: - TP17 The samples of 1.0.0 and 1.0.1

    /// One line as 1.0.0 wrote it, and a file of somebody else next to it.
    private func leaveOldSamples() throws -> URL {
        let line = #"{"dxRel":0.1,"dyRel":-0.2,"intendedKey":"j","normX":0.5,"normY":0.4,"thumbZone":"right"}"# + "\n"
        let documents = reportFiles.documentsDirectory
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try Data(line.utf8).write(to: documents.appendingPathComponent("other.jsonl"))
        let url = documents.appendingPathComponent("touch_cov_samples.jsonl")
        try Data(line.utf8).write(to: url)
        return url
    }

    @MainActor
    func testTP17OldSamplesAloneCanBeCleared() throws {
        let old = try leaveOldSamples()
        let model = try makeModel()
        model.findLeftoverFiles()
        XCTAssertTrue(model.canClear)
        XCTAssertEqual(model.clearMessage, "會清除之前留下的觸控測試檔案、這一頁填的文字和「打字習慣」，無法復原。握法和選好的內建例句會保留")
        model.teardown()
        XCTAssertTrue(exists(old), "only 「清除結果」 deletes it")
        model.clearResult()
        XCTAssertFalse(exists(old))
        XCTAssertTrue(exists(reportFiles.documentsDirectory.appendingPathComponent("other.jsonl")), "the rest of Documents stays")
        XCTAssertFalse(model.canClear)
        XCTAssertNil(model.clearError)
    }

    @MainActor
    func testTP17OldSamplesGoWithANewResult() throws {
        let old = try leaveOldSamples()
        let model = try modelWithResult()
        XCTAssertEqual(model.clearMessage, "會清除這次的落點、之前留下的觸控測試檔案、這一頁填的文字和「打字習慣」，無法復原。握法和選好的內建例句會保留")
        model.clearResult()
        XCTAssertFalse(exists(old))
        XCTAssertFalse(model.canClear)
    }

    @MainActor
    func testTP17NothingToClear() throws {
        let model = try makeModel()
        model.findLeftoverFiles()
        XCTAssertFalse(model.canClear)
        model.clearResult()
        XCTAssertNil(model.clearError, "missing files are not an error")
        XCTAssertEqual(try modelWithResult().clearMessage, "會清除這次的落點、這一頁填的文字和「打字習慣」，無法復原。握法和選好的內建例句會保留", "a result without old files")
    }

    @MainActor
    func testTP17FailedDeleteOfOldSamplesSaysSo() throws {
        let old = try leaveOldSamples()
        let documents = reportFiles.documentsDirectory.path
        for model in [try makeModel(), try modelWithResult()] {
            model.findLeftoverFiles()
            let hadResult = model.hasResult
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: documents)
            model.clearResult()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: documents)
            XCTAssertTrue(exists(old), "setup: Documents was writable")
            XCTAssertEqual(model.clearError, "檔案還沒刪完，再按一次「清除結果」")
            XCTAssertTrue(model.canClear, "the button stays")
            XCTAssertEqual(model.hasResult, hadResult, "looks cleared")
        }
    }

    @MainActor
    func testTP13RunningShareKeepsItsFile() throws {
        let model = try modelWithResult()
        let export = try model.makeExport()
        try model.startSharing(export)
        let share = try XCTUnwrap(model.share)
        XCTAssertEqual(share.fileURL.lastPathComponent, export.fileName)
        XCTAssertEqual(try Data(contentsOf: share.fileURL), export.jsonData)

        model.clearResult()
        XCTAssertTrue(exists(share.fileURL), "cleared under a running share")
        XCTAssertTrue(model.hasResult, "nothing looks cleared")
        XCTAssertEqual(model.clearError, "報告還在分享，分享完再清除")
        model.teardown()
        XCTAssertTrue(exists(share.fileURL), "the page closed under a running share")

        model.shareFinished(UUID())
        XCTAssertTrue(exists(share.fileURL), "another share ended")
        model.shareFinished(share.id)
        XCTAssertNil(model.share)
        XCTAssertFalse(exists(reportFiles.sharedFolder))
        model.clearResult()
        XCTAssertFalse(model.hasResult)
        XCTAssertNil(model.clearError)

        XCTAssertTrue(TouchProfilingSharePresenter.isOver(activity: nil, completed: false), "closed without a choice")
        XCTAssertTrue(TouchProfilingSharePresenter.isOver(activity: .airDrop, completed: true))
        XCTAssertFalse(TouchProfilingSharePresenter.isOver(activity: .message, completed: false), "back on the share sheet")
    }

    /// A folder without write permission keeps its files: the taps, the shared report, or an old preview.
    @MainActor
    func testTP14FailedDeleteKeepsTheResultAndSaysSo() throws {
        for folder in [groupBridge.directory, reportFiles.sharedFolder, reportFiles.temporaryDirectory] {
            let name = folder.lastPathComponent
            let model = try modelWithResult()
            model.setTextMode(.custom)
            model.intendedText = "原意"
            model.typingHabit = .custom
            model.customTypingHabit = "習慣"
            let files = try leaveFilesBehind()
            let inside = files.ours.filter { $0.deletingLastPathComponent().path == folder.path }
            XCTAssertFalse(inside.isEmpty, name)
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            model.clearResult()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            for url in inside { XCTAssertTrue(exists(url), "setup: \(name) was writable") }
            XCTAssertTrue(model.hasResult, "\(name): looks cleared")
            XCTAssertEqual(model.testText, "我")
            XCTAssertEqual(model.userNote, "走路中")
            XCTAssertEqual([model.intendedText, model.customTypingHabit], ["原意", "習慣"], "TP22")
            XCTAssertEqual(model.typingHabit, .custom)
            XCTAssertEqual(model.clearError, "檔案還沒刪完，再按一次「清除結果」")

            model.clearResult()
            for url in files.ours { XCTAssertFalse(exists(url), "\(name): \(url.lastPathComponent)") }
            XCTAssertFalse(model.hasResult)
            XCTAssertNil(model.clearError)
        }
    }

    // MARK: - TP15 The notes name what the files hold

    /// Every key of `value`, at any depth.
    private static func keys(_ value: Any) -> Set<String> {
        if let object = value as? [String: Any] { return object.reduce(into: Set(object.keys)) { $0.formUnion(keys($1.value)) } }
        return (value as? [Any])?.reduce(into: Set<String>()) { $0.formUnion(keys($1)) } ?? []
    }

    /// A new field fails here: add it to both tables of Spec 055 and to the note on screen first.
    @MainActor
    func testTP15NotesNameTheRecordedFields() throws {
        try groupBridge.startSession(now: 100, sessionID: "s1", fieldID: Self.fieldID)
        XCTAssertTrue(try keyboardTap(groupBridge, now: 101))
        func fileKeys(_ name: String) throws -> Set<String> {
            Self.keys(try JSONSerialization.jsonObject(with: Data(contentsOf: groupBridge.directory.appendingPathComponent(name))))
        }
        XCTAssertEqual(try fileKeys(eventsFile(groupBridge).lastPathComponent), ["sid", "t", "mode", "key", "x", "y", "cx", "cy", "kw", "calibration_mode"])
        XCTAssertEqual(try fileKeys("lock.json"), ["session_id", "started_at", "heartbeat_at", "expires_at", "field_id"])
        let codes: Set<String> = ["down", "sent", "cancelled", "not_recorded", "slid_out"]
        XCTAssertEqual(Set(TouchProfilingTouchCode.allCases.map(\.rawValue)), codes)
        XCTAssertTrue(groupBridge.appendTouchCounts(["down": 1], sessionID: "s1"))
        XCTAssertEqual(try fileKeys("counts-s1.jsonl"), ["down"])
        for words in ["按了哪個鍵", "按的位置", "時間", "注音或英文鍵盤", "鍵盤寬度", "觸控校準方式", "觸控次數"] {
            XCTAssertTrue(TouchProfilingSandboxSheet.recordingNote.contains(words), words)
        }

        let session = TouchProfilingAnalysis(taps: groupBridge.readTaps(sessionID: "s1"), startedAt: 100).buildSession(
            metadata: sampleMetadata(), gripMode: .twoThumb, typingHabit: .custom, typingHabitCustom: "看鍵",
            layoutAlignment: .standard, touchCounts: groupBridge.readTouchCounts(sessionID: "s1"), stopReason: .user,
            intendedText: "我", userNote: "走路中")
        XCTAssertEqual(Self.keys(try JSONSerialization.jsonObject(with: session.encodedJSONData())), [
            "schema_version", "source", "recorded_at_iso", "app_version", "build_number", "device_model", "screen_size_pt",
            "screen_scale", "orientation", "keyboard_size_pt", "active_model", "grip_mode", "typing_habit",
            "typing_habit_custom", "layout_alignment", "calibration_mode", "intended_text", "user_note", "events",
            "seq", "t_ms", "dt_ms", "event_type", "keyboard_mode", "touch_pt", "touch_norm", "primary_key", "key_center_pt",
            "offset_pt", "distance_pt", "keyboard_width_pt", "width", "height", "x", "y", "dx", "dy",
            "touch_counts", "down", "sent", "cancelled", "not_recorded", "slid_out", "stop_reason",
        ])
        for words in ["按了哪個鍵", "按的位置", "時間", "觸控校準方式", "開始時間", "裝置與螢幕", "版本", "握法", "打字習慣", "注音鍵排列", "觸控次數", "錄製停止原因", "原意", "備註"] {
            XCTAssertTrue(TouchProfilingReportPreviewSheet.attachmentNote.contains(words), words)
        }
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
        XCTAssertTrue(page.contains("設計是只記錄測試欄"))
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
        XCTAssertNotNil(special["ios"], "the default model declares the ios domain token")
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

    func testFreshInstallDefaultsToDeveloperModeOffAndV2p9aModel() throws {
        let suite = "com.unknowntpo.taipo.ios.test.defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertFalse(settings.developerModeEnabled, "Fresh install must default Developer Mode OFF")
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(settings.modelVariant(bundled: [.v2p9a, .v4]), .v2p9a)

        settings.developerModeEnabled = true
        defaults.set("v3.1", forKey: IOSKey2TextSettings.Keys.modelVariant)
        let reloaded = IOSKey2TextSettings(defaults: defaults)
        XCTAssertTrue(reloaded.developerModeEnabled)
        XCTAssertNil(reloaded.storedModelVariant)
        XCTAssertEqual(reloaded.modelVariant(bundled: [.v2p9a, .v4]), .v2p9a)
    }

    // MARK: - TP6 Keyboard source guard

    func testTP6PrivacyGuardKeyboardWritesOnlyThroughGatedBridge() throws {
        let iosDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let keyboardDir = iosDir.appendingPathComponent("Keyboard", isDirectory: true)
        guard FileManager.default.fileExists(atPath: keyboardDir.path) else {
            throw XCTSkip("Source directory not reachable at \(keyboardDir.path)")
        }
        let forbidden = ["FileHandle", "write(to:", "touch_pt", "top3_probs", "touch_cov_samples", "taipo-touch-profile",
                         "TouchProfilingRecordingLock", "events.jsonl", "events-", "startSession", "readTaps"]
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
        let body = String(controller[start.lowerBound...].prefix(1900))
        XCTAssertTrue(body.contains("guard !isSecureInput"), "secure input is checked first")
        for part in ["hasFullAccess: Self.fullAccessForTesting ?? controller.hasFullAccess,", "isSecureInput: isSecureInput || secure != false", "contentType: ", "document: hostDocument"] {
            XCTAssertTrue(body.contains(part), part)
        }

        // The gate itself checks every condition.
        let shared = try String(contentsOf: iosDir.appendingPathComponent("Shared/TouchProfilingAppGroupBridge.swift"), encoding: .utf8)
        XCTAssertTrue(shared.contains("hasFullAccess && !isSecureInput && document != nil && contentType?.hasPrefix(Self.mark) == true"))
        XCTAssertTrue(shared.contains("return now <= lock.expiresAt"))

        // The hidden 5-tap version Easter egg stays removed.
        let appContent = try Self.appSources()
        XCTAssertFalse(appContent.contains("DeveloperModeTapCounter"))
        XCTAssertFalse(appContent.contains("tapVersion"))
    }
}
