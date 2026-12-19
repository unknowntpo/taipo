import Foundation
import TaipoIOSShared
import XCTest

/// Spec 053: the Developer Mode offline memory flight recorder (numbers and enum codes only).
final class IOSMemoryFlightRecorderTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        super.setUp()
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-053-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        super.tearDown()
    }

    private static let fixed = IOSMemorySnapshot(physFootprintMB: 50, peakMB: 60, internalMB: 30, externalMB: 10,
                                                 compressedMB: 2, reusableMB: 1, residentMB: 45)

    private func makeRecorder(enabled: Bool, pid: Int = 4242, folder: Bool = true,
                              sampler: @escaping () -> IOSMemorySnapshot? = { fixed }) throws -> (IOSMemoryFlightRecorder, URL) {
        if folder { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { enabled }, sampler: sampler,
                                               pid: pid, now: { 1_765_545_304 })
        recorder.activate { (true, 2) }
        recorder.setSecureInputActive(false)   // Spec 058 SB27: the keyboard confirms a normal field first
        return (recorder, url)
    }

    func testMF2_developerModeOffWritesNothingAndNeverSamples() throws {
        var sampled = 0
        let (recorder, url) = try makeRecorder(enabled: false, folder: false, sampler: {
            sampled += 1
            return Self.fixed
        })
        recorder.viewControllerDidInit()
        recorder.modelDidInit()
        for event in IOSMemoryEvent.allCases { recorder.record(event) }
        for _ in 0..<50 { recorder.decodeDidFinish() }
        recorder.viewControllerDidDeinit()
        XCTAssertEqual(recorder.writeCount, 0)
        XCTAssertEqual(sampled, 0, "task_info must not be read when Developer Mode is off")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
        // Counters stay balanced even while off, so toggling mid-process never goes negative.
        XCTAssertEqual(recorder.counters.liveVC, 0)
        XCTAssertEqual(recorder.counters.totalVCInits, 1)
        XCTAssertEqual(recorder.counters.totalDecodes, 50)
    }

    func testMF2_inactiveRecorderNeverWritesEvenWithDeveloperModeOn() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let hostApp = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed })
        hostApp.setSecureInputActive(false)   // only `activate` is missing
        hostApp.record(.appear)
        hostApp.decodeDidFinish()
        XCTAssertEqual(hostApp.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testMF3_ringBufferCapsAt200RowsAndStaysUnder24KB() throws {
        let huge = IOSMemorySnapshot(physFootprintMB: 9_999.9, peakMB: 9_999.9, internalMB: 9_999.9,
                                     externalMB: 9_999.9, compressedMB: 9_999.9, reusableMB: 9_999.9,
                                     residentMB: 9_999.9)
        let (recorder, url) = try makeRecorder(enabled: true, pid: 99_999, sampler: { huge })
        for i in 0..<500 { recorder.record(i % 2 == 0 ? .appear : .disappear) }
        let entries = recorder.entries()
        XCTAssertEqual(entries.count, IOSMemoryFlightRecorder.capacity)
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int)
        XCTAssertLessThan(size, 24 * 1024, "file is \(size) bytes")
        XCTAssertEqual(entries.last?.snapshot.physFootprintMB ?? 0, 9_999.9, accuracy: 0.01)
    }

    func testMF4_taskVMInfoSnapshotIsFiniteAndNonNegative() throws {
        let s = try XCTUnwrap(IOSMemorySnapshot.current())
        for value in [s.physFootprintMB, s.peakMB, s.internalMB, s.externalMB, s.compressedMB, s.reusableMB, s.residentMB] {
            XCTAssertTrue(value.isFinite)
            XCTAssertGreaterThanOrEqual(value, 0)
        }
        XCTAssertGreaterThan(s.physFootprintMB, 0)
    }

    func testMF5_decodesAreThrottledToEveryFifthUnlessMemoryJumps() throws {
        var phys = 50.0
        let (recorder, _) = try makeRecorder(enabled: true, sampler: {
            IOSMemorySnapshot(physFootprintMB: phys, peakMB: phys, internalMB: 0, externalMB: 0,
                              compressedMB: 0, reusableMB: 0, residentMB: 0)
        })
        recorder.record(.appear) // baseline 50 MB
        for _ in 0..<10 { recorder.decodeDidFinish() }
        XCTAssertEqual(recorder.entries().filter { $0.event == .decodeDone }.map(\.totalDecodes), [5, 10])
        phys = 55 // >= 4 MB jump and a new peak: recorded on the next decode, not the 15th
        recorder.decodeDidFinish()
        XCTAssertEqual(recorder.entries().last?.totalDecodes, 11)
    }

    func testMF6_rowsFromEarlierProcessesSurviveAndPidChangesAreCounted() throws {
        let (first, url) = try makeRecorder(enabled: true, pid: 100)
        first.viewControllerDidInit()
        first.record(.memoryWarning)
        // A respawned keyboard process (new PID, fresh counters) appends to the same file.
        let second = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                             pid: 200, now: { 1_765_545_400 })
        second.activate { (false, 1) }
        second.setSecureInputActive(false)
        second.viewControllerDidInit()
        let entries = second.entries()
        XCTAssertEqual(entries.map(\.pid), [100, 100, 200])
        XCTAssertEqual(entries.map(\.event), [.vcInit, .memoryWarning, .vcInit])
        XCTAssertEqual(IOSMemoryFlightSummary(entries).pidChanges, 1)
        XCTAssertEqual(entries.last?.totalVCInits, 1)
        second.clear()
        XCTAssertTrue(first.entries().isEmpty)
    }

    func testMF7_reportHasNumericFieldsAndNoUserText() throws {
        let (recorder, _) = try makeRecorder(enabled: true)
        recorder.viewControllerDidInit()
        recorder.modelDidInit()
        for _ in 0..<5 { recorder.decodeDidFinish() }
        recorder.record(.segmentEditOpen)
        let report = IOSMemoryFlightSummary.report(recorder.entries(), build: "202612121200")
        for field in ["phys 50.0 MB", "peak 60.0", "internal 30.0", "external 10.0", "compressed 2.0",
                      "liveVC 1 / totalVCInits 1", "liveModels 1", "totalDecodes 5", "pidChanges 0",
                      "modelLoaded 1", "beam 2", "segEdit", "decode"] {
            XCTAssertTrue(report.contains(field), "missing \(field)")
        }
        // Typed text would be Chinese or arbitrary words; the report is fixed ASCII tags and numbers.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .:/()-_,·\n")
        XCTAssertTrue(report.unicodeScalars.allSatisfy(allowed.contains), report)
        XCTAssertFalse(report.contains("com."), "no bundle IDs")
    }

    /// Spec 063 US4: the next keyboard process shows the last reading of the one before it, and
    /// whether that one recorded closing its keyboard.
    func testUS4_previousProcessEndedWhileOpenIsReported() throws {
        let (old, _) = try makeRecorder(enabled: true, pid: 100)
        old.record(.appear)
        old.record(.disappear)
        old.record(.appear)
        for _ in 0..<5 { old.decodeDidFinish() }
        old.record(.memoryWarning)
        var summary = IOSMemoryFlightSummary(old.entries())
        XCTAssertNil(summary.previousEnd, "the only process may still be alive")

        let (new, _) = try makeRecorder(enabled: true, pid: 200, folder: false)
        new.record(.appear)
        summary = IOSMemoryFlightSummary(new.entries())
        XCTAssertEqual(summary.previousEnd?.pid, 100)
        XCTAssertEqual(summary.previousEnd?.event, .memoryWarning)
        XCTAssertEqual(summary.previousEnd?.snapshot.physFootprintMB, 50)
        XCTAssertTrue(summary.previousHasNoCloseRow)
        let report = IOSMemoryFlightSummary.report(new.entries(), build: "2")
        XCTAssertTrue(report.contains("previous process: no close row (abnormal end, or closed in a password field)"), report)
        XCTAssertTrue(report.contains("previousLast: phys 50.0 MB"), report)
    }

    func testUS4_previousProcessClosedNormally() throws {
        let (old, _) = try makeRecorder(enabled: true, pid: 100)
        for event in [IOSMemoryEvent.appear, .decodeDone, .disappear, .modelUnload, .vcDeinit] { old.record(event) }
        let (new, _) = try makeRecorder(enabled: true, pid: 200, folder: false)
        new.record(.vcInit)
        let summary = IOSMemoryFlightSummary(new.entries())
        XCTAssertEqual(summary.previousEnd?.event, .vcDeinit)
        XCTAssertFalse(summary.previousHasNoCloseRow)
        XCTAssertTrue(IOSMemoryFlightSummary.report(new.entries(), build: "2").contains("previous process: closed normally"))
    }

    func testMF7_corruptLinesAreSkipped() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        try Data("not json\n[1,2]\n".utf8).write(to: url)
        recorder.record(.appear)
        XCTAssertEqual(recorder.entries().map(\.event), [.appear])
    }
}
