import Foundation
import SwiftUI
@testable import Taipo
import TaipoCore
import TaipoIME
@testable import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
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
                              sampler: @escaping () -> IOSMemorySnapshot? = { fixed },
                              now: @escaping () -> Int = { 1_765_545_304 },
                              uptime: @escaping () -> TimeInterval = { 0 }) throws -> (IOSMemoryFlightRecorder, URL) {
        if folder { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { enabled }, sampler: sampler,
                                               pid: pid, now: now, uptime: uptime)
        recorder.activate { (true, 2) }
        recorder.setSecureInputActive(false)   // Spec 058 SB27: the keyboard confirms a normal field first
        return (recorder, url)
    }

    func testMF21DraftRowsHoldCodesAndWholeSecondsOnly() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.record(.appear)
        recorder.record(.disappear, lifecycle: IOSKeyboardLifecycle(vcID: 3, mountID: 4))
        let drafts = IOSDraftOutcome.allCases.map { IOSDraftRecord(hasDraft: $0 != .noDraft, outcome: $0, secondsSinceInput: 12) }
            + [IOSDraftRecord(hasDraft: true, outcome: .restoreCalled, secondsSinceClose: 7)]
        for draft in drafts { recorder.record(.draftClosed, lifecycle: IOSKeyboardLifecycle(mountID: 4), draft: draft) }
        let entries = recorder.entries()
        XCTAssertEqual(entries.map(\.draft), [nil, nil] + drafts)
        XCTAssertEqual(entries.map(\.lifecycle?.mountID), [nil, 4] + drafts.map { _ in 4 })
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        for row in rows { XCTAssertNoThrow(try JSONDecoder().decode([Int].self, from: Data(row.utf8)), "integers only: \(row)") }
        let report = recorder.report(build: "1")
        XCTAssertTrue(report.contains("draft=1 restoreCalled sinceInput=? sinceClose=7s"), report)
        XCTAssertTrue(report.contains("draft=0 noDraft sinceInput=12s sinceClose=?"), report)
    }

    func testMF17InputPipelineAccumulatesAndAppendsAnonymousSnapshot() throws {
        let (recorder, _) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let mount = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 7, mountID: mount, opaque: false, hasFullAccess: true,
                              bridgeReady: false, rustMemoryEnabled: true)
        recorder.inputCaptureLayout(width: 393, height: 226, keyLayoutCount: 40, mountID: mount)
        recorder.countInput(.touchesBeganCount, count: 2, mountID: mount)
        recorder.countInput(.touchesBeganCount)
        recorder.countInput(.controlButtonTapCount)
        recorder.countInput(.hapticCallCount, elapsedMs: 12)
        recorder.countInput(.hapticCallCount, elapsedMs: 3)
        recorder.countInput(.bridgePressCount, elapsedMs: 17)
        let epoch = try XCTUnwrap(recorder.inputPreloadStarted())
        recorder.inputPreloadFinished(.loaded, epoch: epoch)
        recorder.record(.shown)
        recorder.drainInputWritesForTesting()

        let memory = IOSMemoryFlightSummary.report(recorder.entries(), build: "25")
        let report = recorder.report(build: "25")
        XCTAssertTrue(report.hasPrefix(memory + "\n--- Input Pipeline Diagnostics"))
        XCTAssertEqual(report.split(separator: "\n").first { $0.hasPrefix("snapshotVersion=") },
                       "snapshotVersion=4 mountSeq=1 mountCount=1 captureBounds=393x226 keyLayoutCount=40")
        XCTAssertTrue(report.contains("本次掛載 lastMountHitTest="))
        XCTAssertTrue(report.contains("程序累計 hitTestCount="))
        XCTAssertTrue(report.contains("hasFullAccess=true bridgeReady=false rustMemoryEnabled=true"))
        XCTAssertTrue(report.contains("touchesBeganCount=3"))
        XCTAssertTrue(report.contains("lastMountBegan=2"))
        XCTAssertTrue(report.contains("controlButtonTapCount=1"))
        XCTAssertTrue(report.contains("hapticCallCount=2"))
        XCTAssertTrue(report.contains("hapticMaxMs=12 bridgePressMaxMs=17 preloadLastOutcome=loaded"))
        XCTAssertTrue(report.contains("preloadAttemptCount=1 preloadSuccessCount=1"))
        XCTAssertTrue(report.contains("hostInsertCount=0"))

        let secondMount = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 8, mountID: secondMount, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.countInput(.touchesBeganCount, mountID: mount)
        recorder.countInput(.commitCharCount, mountID: secondMount)
        recorder.record(.shown)
        recorder.drainInputWritesForTesting()
        let nextReport = recorder.report(build: "26")
        XCTAssertTrue(nextReport.contains("snapshotVersion=4 mountSeq=2 mountCount=2"))
        XCTAssertTrue(nextReport.contains("lastMountBegan=0 lastMountCommit=1"))
        XCTAssertTrue(nextReport.contains("touchesBeganCount=4"))
        XCTAssertTrue(report.contains("pid=4242 vcID=7 mountID=1 snapshotTimestamp="))
        XCTAssertTrue(report.contains("state=mounted background=transparent-d"))
        XCTAssertTrue(nextReport.contains("state=mounted background=opaque-e"))
    }

    func testMF17SB27SecureInputDoesNotAccumulateOrFlushInputDiagnostics() throws {
        let (recorder, fileURL) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let mountID = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 7, mountID: mountID, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.countInput(.captureHit, mountID: mountID)
        recorder.record(.shown)
        recorder.drainInputWritesForTesting()
        let path = fileURL.appendingPathExtension("input.json")
        let data = try Data(contentsOf: path)
        let writes = recorder.writeCount
        let epoch = try XCTUnwrap(recorder.inputPreloadStarted())
        let ordinary = recorder.inputSnapshotForTesting
        recorder.setSecureInputActive(true)
        recorder.configureInputPipeline(enabled: false)
        XCTAssertNil(recorder.nextMountID())
        recorder.inputMounted(vcID: 9, mountID: 2, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.inputCaptureLayout(width: 393, height: 226, keyLayoutCount: 40, mountID: mountID)
        recorder.inputHeartbeat(mountID: mountID, lagMs: 1500)
        recorder.inputUnmounted(mountID: mountID)
        let secure = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        recorder.inputMountValidity(secure, mountID: mountID)
        for event in IOSInputPipelineEvent.allCases {
            recorder.countInput(event, mountID: mountID, vcID: 7, validity: secure)
        }
        XCTAssertNil(recorder.inputPreloadStarted())
        recorder.inputPreloadFinished(.loaded, epoch: epoch)
        recorder.flushInputPipeline()
        recorder.record(.shown)
        recorder.record(.disappear)
        recorder.record(.vcDeinit)
        recorder.drainInputWritesForTesting()

        XCTAssertEqual(recorder.inputSnapshotForTesting, ordinary)
        XCTAssertEqual(try Data(contentsOf: path), data)
        XCTAssertEqual(recorder.writeCount, writes)
        recorder.setSecureInputActive(false)
        recorder.inputPreloadFinished(.loaded, epoch: epoch)
        XCTAssertEqual(recorder.inputSnapshotForTesting, ordinary)
    }

    func testMF17LifecycleRowsPreserveOldFormatAndCorrelateTheActiveMount() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.record(.appear) // Previous 16-field format.
        recorder.configureInputPipeline(enabled: true)
        let vcID = recorder.viewControllerDidInit(record: false)
        let mountID = try XCTUnwrap(recorder.nextMountID())
        let lifecycle = IOSKeyboardLifecycle(vcID: vcID, mountID: mountID, hadModel: true, inPool: true)
        recorder.inputMounted(vcID: vcID, mountID: mountID, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: false)
        for event in [IOSMemoryEvent.vcInit, .appear, .shown, .disappear] {
            recorder.record(event, lifecycle: lifecycle)
        }

        // Simulate non-main teardown using only flags previously captured by the controller.
        let teardown = expectation(description: "background teardown")
        DispatchQueue.global().async {
            XCTAssertFalse(Thread.isMainThread)
            recorder.viewControllerDidDeinit(lifecycle: lifecycle)
            teardown.fulfill()
        }
        wait(for: [teardown], timeout: 2)
        recorder.drainInputWritesForTesting()
        let entries = recorder.entries()
        XCTAssertNil(entries.first?.lifecycle)
        XCTAssertEqual(entries.dropFirst().compactMap(\.lifecycle), Array(repeating: lifecycle, count: 5))
        let snapshot = try JSONDecoder().decode(IOSInputPipelineSnapshot.self,
                                                from: Data(contentsOf: url.appendingPathExtension("input.json")))
        XCTAssertEqual(snapshot.vcID, vcID)
        XCTAssertEqual(snapshot.mountSeq, mountID)
        XCTAssertEqual(snapshot.mountID, mountID)
        XCTAssertEqual(snapshot.pid, 4242)
        XCTAssertEqual(snapshot.snapshotTimestamp, 1_765_545_304)
        XCTAssertEqual(snapshot.mountState, .unmounted)
        let report = recorder.report(build: "27")
        XCTAssertTrue(report.contains("hadModel=true inPool=true closePath=unexpectedNoDisappear"))
        XCTAssertTrue(report.contains(ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 1_765_545_304))))

        for (path, tag) in [(IOSKeyboardClosePath.afterDisappear, "afterDisappear"), (.evicted, "evicted")] {
            let id = recorder.viewControllerDidInit(record: false)
            recorder.viewControllerDidDeinit(lifecycle: IOSKeyboardLifecycle(vcID: id, mountID: mountID, closePath: path))
            let entry = try XCTUnwrap(recorder.entries().last)
            XCTAssertEqual(entry.lifecycle?.closePath, path)
            XCTAssertTrue(IOSMemoryFlightSummary.row(entry).contains("hadModel=false inPool=false closePath=\(tag)"))
        }
    }

    func testMF17EightOneSecondBucketsAndHeartbeat() throws {
        var clock: TimeInterval = 100
        let (recorder, _) = try makeRecorder(enabled: true, uptime: { clock })
        recorder.configureInputPipeline(enabled: true)
        let mountID = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 11, mountID: mountID, opaque: false, hasFullAccess: false,
                              bridgeReady: true, rustMemoryEnabled: false)
        for second in 0..<9 {
            clock = 100 + Double(second)
            recorder.inputHeartbeat(mountID: mountID, lagMs: second * 10)
            recorder.countInput(.captureHit, count: second + 1, mountID: mountID)
        }
        clock = 108.99
        for event in [IOSInputPipelineEvent.touchesBeganCount, .touchesEndedCount, .touchesCancelledCount,
                      .commitCharCount, .controlButtonTapCount, .bridgeEnter, .bridgeExit,
                      .hostInsertCount, .insertExit, .setMarkedEnter, .setMarkedExit] {
            recorder.countInput(event, mountID: mountID)
        }
        clock = 109
        recorder.inputHeartbeat(mountID: mountID, lagMs: 90)
        recorder.countInput(.captureHit, count: 10, mountID: mountID)
        let snapshot = recorder.inputSnapshotForTesting
        XCTAssertEqual(snapshot.recentBuckets.map(\.second), Array(2...9))
        XCTAssertEqual(snapshot.recentBuckets.first?.counts["captureHit"], 3)
        XCTAssertEqual(snapshot.recentBuckets.last?.counts["captureHit"], 10)
        XCTAssertEqual(Set(snapshot.recentBuckets[6].counts.keys), [
            "captureHit", "began", "ended", "cancel", "commit", "controlTap", "bridgeEnter", "bridgeExit",
            "insertEnter", "insertExit", "setMarkedEnter", "setMarkedExit",
        ])
        XCTAssertEqual(snapshot.mainThreadHeartbeatLastSec, 1_765_545_304)
        XCTAssertEqual(snapshot.mainThreadMaxLagMs, 90)
        clock = 120
        recorder.inputHeartbeat(mountID: mountID, lagMs: 0)
        XCTAssertEqual(recorder.inputSnapshotForTesting.recentBuckets.map(\.second), Array(13...20))
        XCTAssertEqual(recorder.inputSnapshotForTesting.buckets?.compactMap { $0 }.count, 1)
    }

    func testMF17ReadsLegacyInputSnapshot() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        let legacy = """
        {"snapshotVersion":1,"mountSeq":2,"mountCount":2,"width":414,"height":173,"keyLayoutCount":41,
        "hasFullAccess":true,"bridgeReady":true,"rustMemoryEnabled":false,"counts":{"hitTestCount":3},
        "hapticMaxMs":0,"bridgePressMaxMs":0,"preloadLastOutcome":"none"}
        """
        try Data(legacy.utf8).write(to: url.appendingPathExtension("input.json"))
        let report = recorder.report(build: "27")
        XCTAssertTrue(report.contains("snapshotVersion=1 mountSeq=2"))
        XCTAssertTrue(report.contains("hitTestCount=3"))
        XCTAssertTrue(report.contains("snapshotTimestamp=unavailable"))
    }

    func testBuild27SnapshotDecodesBucketsWithoutSendBoundaries() throws {
        let legacy = """
        {"snapshotVersion":2,"mountSeq":4,"mountID":4,"mountCount":1,"vcID":3,"pid":42,
        "snapshotTimestamp":1765545304,"mountState":"mounted","background":"transparent-d",
        "width":414,"height":173,"keyLayoutCount":41,"hasFullAccess":true,"bridgeReady":true,
        "rustMemoryEnabled":false,"counts":{"hostInsertCount":1},"hapticMaxMs":0,
        "bridgePressMaxMs":0,"preloadLastOutcome":"none","buckets":[{"second":0,"counts":{"insertEnter":1}}]}
        """
        let snapshot = try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: Data(legacy.utf8))
        XCTAssertNil(snapshot.mountValidity)
        XCTAssertNil(snapshot.recentBuckets.first?.boundaries)
        XCTAssertEqual(snapshot.recentBuckets.first?.counts["insertEnter"], 1)
        XCTAssertTrue(snapshot.report.contains("mountValidity unavailable"))
        XCTAssertTrue(snapshot.report.contains("snapshotVersion=2 mountSeq=4"))
    }

    func testSendBoundariesCountAndKeepMountValidityWithEachEvent() throws {
        var clock: TimeInterval = 10
        let (recorder, url) = try makeRecorder(enabled: true, uptime: { clock })
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let stale = IOSInputMountValidity(isActiveMount: false, controllerAlive: false, inPool: false)
        let staleMountID = try XCTUnwrap(recorder.nextMountID())
        let mountID = try XCTUnwrap(recorder.nextMountID())
        let aggregateKeyEvents: [IOSInputPipelineEvent] = [
            .confirmKeyEnter, .confirmChipTap, .directPunctTap, .commitEmptyDraft,
        ]
        let boundaryEvents: [IOSInputPipelineEvent] = [
            .proxyMissing,
            .dropFocusMismatch, .dropFocusTimeout, .dropDocChanged, .dropOther,
            .rejectOutletNotOrdinary, .rejectOutletEpoch, .rejectOutletDocMismatch,
            .hostInsertCount, .insertExit, .setMarkedEnter, .setMarkedExit, .bridgeEnter, .bridgeExit,
            .proxyMutationAttempt,
        ]
        let events = aggregateKeyEvents + boundaryEvents
        recorder.countInput(.confirmKeyEnter, mountID: mountID, vcID: 7, validity: active)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertTrue(recorder.inputSnapshotForTesting.counts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("input.json").path))

        recorder.configureInputPipeline(enabled: true)
        recorder.inputMounted(vcID: 7, mountID: mountID, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.inputMountValidity(active, mountID: mountID)
        clock = 11
        for event in events {
            recorder.countInput(event, mountID: mountID, vcID: 7, validity: active)
        }
        recorder.countInput(.proxyMissing, mountID: staleMountID, vcID: 6, validity: stale)
        recorder.countInput(.confirmKeyEnter, mountID: mountID, vcID: 7, validity: active)

        let snapshot = recorder.inputSnapshotForTesting
        let bucket = try XCTUnwrap(snapshot.recentBuckets.last)
        XCTAssertEqual(bucket.second, 1)
        for event in aggregateKeyEvents {
            let expected = event == .confirmKeyEnter ? 2 : 1
            XCTAssertEqual(snapshot.mountCounts?[event.rawValue], expected)
            XCTAssertEqual(snapshot.counts[event.rawValue], expected)
            XCTAssertNil(event.bucketEvent, "key-identifying \(event.rawValue) must not enter 1-second buckets")
            XCTAssertFalse(event.recordsSendBoundary, "key-identifying \(event.rawValue) must not enter boundary rows")
            XCTAssertNil(bucket.boundaries?.first { $0.event == event })
        }
        for event in boundaryEvents {
            let expected = 1
            XCTAssertEqual(snapshot.mountCounts?[event.rawValue], expected)
            XCTAssertEqual(snapshot.counts[event.rawValue], event == .proxyMissing ? 2 : expected)
            let bucketEvent = try XCTUnwrap(event.bucketEvent)
            XCTAssertEqual(bucket.counts[bucketEvent.rawValue], expected)
            let sample = try XCTUnwrap(bucket.boundaries?.first { $0.event == event && $0.mountID == mountID })
            XCTAssertEqual(sample.vcID, 7)
            XCTAssertEqual(sample.validity, active)
            XCTAssertEqual(sample.count, expected)
        }
        XCTAssertEqual(snapshot.mountValidity, active)
        XCTAssertNil(snapshot.counts["dropSecureSwitch"])
        XCTAssertNil(bucket.counts["dropSecureSwitch"])
        XCTAssertEqual(bucket.boundaries?.last?.validity, stale)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        let report = recorder.report(build: "28")
        XCTAssertTrue(report.contains("mountValidity isActiveMount=true controllerAlive=true inPool=true"))
        XCTAssertTrue(report.contains("event=insertEnter vcID=7 mountID=2 isActiveMount=true"))
        XCTAssertTrue(report.contains("event=proxyMissing vcID=6 mountID=1 isActiveMount=false controllerAlive=false inPool=false"))
        XCTAssertTrue(report.contains("dropSecureSwitch=0"))

        clock = 19
        recorder.inputHeartbeat(mountID: mountID, lagMs: 0)
        XCTAssertEqual(recorder.inputSnapshotForTesting.recentBuckets.map(\.second), Array(2...9))
        XCTAssertTrue(recorder.inputSnapshotForTesting.recentBuckets.allSatisfy { $0.boundaries == nil })
    }

    @MainActor
    func testMissingProxyObservesEachAttemptWithoutCallingWrite() {
        let proxy = ProxyTarget(proxy: { nil }, onWrite: { _ in XCTFail("Unexpected write") })
        var events: [IOSInputPipelineEvent] = []
        proxy.onInputEvent = { events.append($0) }
        proxy.insert("sample")
        proxy.setMarked("sample")
        proxy.unmark()
        XCTAssertEqual(events, [
            .proxyMutationAttempt, .proxyMissing, .proxyMutationAttempt, .proxyMissing,
            .proxyMutationAttempt, .proxyMissing,
        ])
    }

    @MainActor
    func testOutletRefusalObserverKeepsEachExistingWriteBoundary() {
        let host = FakeHostField()
        let proxy = ProxyTarget(proxy: { host })
        var epoch: Int? = nil
        var document = UUID()
        let outlet = HostOutlet(host: proxy, ordinaryField: { epoch }, document: { document })
        var reasons: [HostOutlet.Refusal] = []
        outlet.onRefusal = { reasons.append($0) }

        XCTAssertFalse(outlet.writeDraft([.insert("sample")]))
        XCTAssertEqual(host.sends, 0)
        XCTAssertEqual(reasons.last, .notOrdinary)

        epoch = 1
        host.didWrite = { epoch = 2 }
        XCTAssertFalse(outlet.writeDraft([.insert("sample"), .unmark]))
        XCTAssertEqual(host.sends, 1)
        XCTAssertEqual(reasons.last, .epochChanged)

        host.didWrite = { document = UUID() }
        XCTAssertFalse(outlet.writeDraft([.insert("sample"), .unmark]))
        XCTAssertEqual(host.sends, 2)
        XCTAssertEqual(reasons, [.notOrdinary, .epochChanged, .documentMismatch])
    }

    @MainActor
    private final class GateOwner: DraftFocusOwner {
        var hostField = HostFieldSnapshot(before: "anchor")
        var hostDocument: UUID? { hostField.document }
        var isFieldSecure = false
        var isDraftOpen = false
        var shownDrafts = ["draft"]
        var railEpoch = 0
        var drops = 0

        func dropDraft() { drops += 1; isDraftOpen = false }
        func fieldBecameSecure() {}
        func fieldBecameOrdinary() {}
        func resumeDraft(rewrite: Bool) {}
    }

    @MainActor
    func testFocusDropObserverDistinguishesDocumentMismatchAndCloseAfterTimeout() {
        let owner = GateOwner()
        var timer: (@MainActor () -> Void)?
        let gate = DraftFocusGate(owner: owner) { _, act in timer = act }
        var reasons: [DraftFocusGate.DraftDrop] = []
        gate.onDraftDrop = { reasons.append($0) }
        gate.match()
        owner.isDraftOpen = true
        gate.hostReported()
        gate.match()
        owner.hostField.before = "unrelated"
        XCTAssertEqual(gate.match(), .moved)
        XCTAssertEqual(reasons, [.focusMismatch])

        owner.hostField.document = UUID()
        gate.match()
        owner.isDraftOpen = true
        owner.hostField.document = UUID()
        XCTAssertEqual(gate.match(), .moved)
        XCTAssertEqual(reasons, [.focusMismatch, .documentChanged])

        owner.isDraftOpen = true
        owner.hostField.document = nil
        gate.hostReported()
        timer?()
        XCTAssertEqual(owner.drops, 2)
        XCTAssertFalse(gate.mayWriteOnClose())
        XCTAssertEqual(reasons, [.focusMismatch, .documentChanged, .focusTimeout])
        XCTAssertEqual(owner.drops, 2)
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

    /// The report still has the lost keyboard long after the 60 s of the timeline and after later interruptions of the app.
    func testMF22_lostKeyboardStaysInTheReport() throws {
        var wall = 1_765_545_304
        let (recorder, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { TimeInterval(wall - 1_765_545_000) })
        recorder.configureInputPipeline(enabled: true)
        recorder.inputMounted(vcID: 1, mountID: 1, opaque: false, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: false)
        recorder.keyboardState(.hostInactive)
        recorder.keyboardState(.windowLeft, vcID: 1, mountID: 1, isVisible: false)
        recorder.keyboardState(.hostActive, keep: .hostInterrupted)
        XCTAssertEqual(recorder.inputSnapshotForTesting.frozenKeyboardLoss?.reason, .hostInterrupted)
        recorder.keyboardState(.rebuiltAfterDisappear, vcID: 1, mountID: 2, isVisible: true, keep: .blankAfterDisappear)
        for _ in 0..<3 {
            wall += 600
            recorder.keyboardState(.hostActive, keep: .hostInterrupted)
        }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        // The Taipo app reads the file in another process.
        let app = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed })
        let report = app.report(build: "1")
        let loss = try XCTUnwrap(report.range(of: "frozenKeyboardLoss: ")).lowerBound
        for part in ["reason=blankAfterDisappear", "kind=hostInactive", "kind=windowLeft", "kind=hostActive", "kind=rebuiltAfterDisappear"] {
            XCTAssertTrue(report[loss...].contains(part), part)
        }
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
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 .:/()-_,·=\n")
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

    // MARK: - 1.1 (29) Cross-Mount 60s Timeline, Two-Tier Frozen Blackbox, Context Probe & Voice Diagnostics

    @MainActor
    private final class ProbeCountingHostField: FakeHostField {
        var beforeContextReadCount = 0
        var dropInserts = false
        var alwaysNilBeforeContext = false

        override var documentContextBeforeInput: String? {
            beforeContextReadCount += 1
            if alwaysNilBeforeContext { return nil }
            return super.documentContextBeforeInput
        }

        override func insertText(_ text: String) {
            if dropInserts {
                didWrite?()
                return
            }
            super.insertText(text)
        }
    }

    func testBuild28SnapshotDecodesCleanlyWithEmptyBlackboxAndTimeline() throws {
        let build28 = """
        {"snapshotVersion":3,"mountSeq":13,"mountID":13,"mountCount":13,"vcID":15,"pid":56464,
        "snapshotTimestamp":1797867359,"mountState":"unmounted","background":"transparent-d",
        "mountValidity":{"isActiveMount":false,"controllerAlive":false,"inPool":false},
        "width":414,"height":173,"keyLayoutCount":41,"hasFullAccess":true,"bridgeReady":true,
        "rustMemoryEnabled":true,"counts":{"proxyMutationAttempt":67,"setMarkedEnter":59,"hostInsertCount":5},
        "hapticMaxMs":4,"bridgePressMaxMs":12,"preloadLastOutcome":"loaded",
        "buckets":[{"second":18,"counts":{"insertEnter":1,"insertExit":1}}]}
        """
        let snapshot = try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: Data(build28.utf8))
        XCTAssertEqual(snapshot.snapshotVersion, 3)
        XCTAssertNil(snapshot.crossMountTimeline)
        XCTAssertNil(snapshot.frozenHardAnomaly)
        XCTAssertNil(snapshot.frozenSuspectedInsert)
        let report = snapshot.report
        XCTAssertTrue(report.contains("--- Cross-Mount Timeline (60s / 5 mounts / max 80)\nnone"))
        XCTAssertTrue(report.contains("frozenHardAnomaly: none"))
        XCTAssertTrue(report.contains("frozenSuspectedInsert: none"))
    }

    @MainActor
    func testProxyMutationBreakdownReconcilesAllFiveOperations() {
        let host = FakeHostField("前文")
        let proxy = ProxyTarget(proxy: { host })
        var events: [IOSInputPipelineEvent] = []
        proxy.onInputEvent = { events.append($0) }
        proxy.setMarked("組")
        proxy.insert("字")
        proxy.unmark()
        proxy.deleteBackward()
        proxy.moveCursor(by: -1)

        let counts = Dictionary(grouping: events, by: { $0 }).mapValues(\.count)
        let attempts = counts[.proxyMutationAttempt, default: 0]
        let breakdown = counts[.proxyMissing, default: 0]
            + counts[.hostInsertCount, default: 0]
            + counts[.setMarkedEnter, default: 0]
            + counts[.unmarkText, default: 0]
            + counts[.deleteBackward, default: 0]
            + counts[.adjustTextPosition, default: 0]
        XCTAssertEqual(attempts, 5)
        XCTAssertEqual(breakdown, attempts)
        XCTAssertEqual(counts[.unmarkText], 1)
        XCTAssertEqual(counts[.deleteBackward], 1)
        XCTAssertEqual(counts[.adjustTextPosition], 1)
    }

    func testCrossMountTimelineRetainsLast5Mounts60SecondsAndMax80Events() throws {
        var wall = 1_800_000_000
        var up: TimeInterval = 100
        let (recorder, _) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)

        // 6 consecutive mounts within 60 seconds: new mount must NEVER wipe previous mount events,
        // and only the last 5 distinct mounts (2...6) remain.
        var mountIDs: [Int] = []
        for idx in 1...6 {
            let m = try XCTUnwrap(recorder.nextMountID())
            mountIDs.append(m)
            wall += 1
            up += 1
            recorder.inputMounted(vcID: 10 + idx, mountID: m, opaque: false, hasFullAccess: true,
                                  bridgeReady: true, rustMemoryEnabled: true)
            recorder.recordSendSucceeded(mountID: m, vcID: 10 + idx, validity: active)
        }
        let after6Mounts = try XCTUnwrap(recorder.inputSnapshotForTesting.crossMountTimeline)
        let keptMounts = Set(after6Mounts.map(\.mountID))
        XCTAssertEqual(keptMounts, Set(mountIDs.dropFirst()), "must keep last 5 mounts and drop oldest mount #1")
        XCTAssertEqual(after6Mounts.count, 10, "5 mounts x (mounted + sendSucceeded)")

        // Push >80 events inside mount #6 within 60s -> strictly capped at 80.
        let latestMount = try XCTUnwrap(mountIDs.last)
        for _ in 0..<85 {
            up += 0.1
            recorder.recordSendSucceeded(mountID: latestMount, vcID: 16, validity: active)
        }
        let capped = try XCTUnwrap(recorder.inputSnapshotForTesting.crossMountTimeline)
        XCTAssertEqual(capped.count, 80)

        // Advance past 60s window -> all old events expire, only fresh event stays.
        wall += 61
        up += 61
        recorder.recordSendSucceeded(mountID: latestMount, vcID: 16, validity: active)
        let prunedByWindow = try XCTUnwrap(recorder.inputSnapshotForTesting.crossMountTimeline)
        XCTAssertEqual(prunedByWindow.count, 1)
        XCTAssertEqual(prunedByWindow.first?.kind, .sendSucceeded)
    }

    func testHardAnomalyFreezesAndSurvives100NormalEventsAnd3NewMounts() throws {
        var wall = 1_800_000_100
        var up: TimeInterval = 200
        let (recorder, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)

        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 14, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.recordSendSucceeded(mountID: m1, vcID: 14, validity: active)

        // Trigger hard anomaly #1: proxyMissing.
        wall += 1
        up += 1
        recorder.countInput(.proxyMissing, mountID: m1, vcID: 14, validity: active)
        recorder.drainInputWritesForTesting()
        let frozenAfterMissing = try XCTUnwrap(recorder.inputSnapshotForTesting.frozenHardAnomaly)
        XCTAssertEqual(frozenAfterMissing.reason, .proxyMissing)
        XCTAssertEqual(frozenAfterMissing.vcID, 14)
        XCTAssertEqual(frozenAfterMissing.mountID, m1)
        XCTAssertTrue(frozenAfterMissing.events.contains { $0.kind == .proxyMissing })

        // Now run 100 normal events and 3 new mounts -> frozenHardAnomaly MUST remain bit-for-bit identical!
        for extra in 1...3 {
            let m = try XCTUnwrap(recorder.nextMountID())
            wall += 1
            up += 1
            recorder.inputMounted(vcID: 20 + extra, mountID: m, opaque: false, hasFullAccess: true,
                                  bridgeReady: true, rustMemoryEnabled: true)
            for _ in 0..<34 {
                up += 0.05
                recorder.recordSendSucceeded(mountID: m, vcID: 20 + extra, validity: active)
            }
        }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(recorder.inputSnapshotForTesting.frozenHardAnomaly, frozenAfterMissing)

        // A new keyboard process hydrating from disk must also keep frozenHardAnomaly intact.
        let respawned = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                                pid: 9999, now: { wall + 2 }, uptime: { up + 2 })
        respawned.activate { (true, 2) }
        respawned.setSecureInputActive(false)
        respawned.configureInputPipeline(enabled: true)
        XCTAssertEqual(respawned.inputSnapshotForTesting.frozenHardAnomaly, frozenAfterMissing)

        // Same-tier hard anomaly (unexpectedNoDisappear) replaces frozenHardAnomaly, even from an older mount.
        let staleLifecycle = IOSKeyboardLifecycle(vcID: 14, mountID: m1, hadModel: true, inPool: true,
                                                  closePath: .unexpectedNoDisappear)
        respawned.viewControllerDidDeinit(lifecycle: staleLifecycle, recordRow: true)
        respawned.drainInputWritesForTesting()
        XCTAssertEqual(respawned.inputSnapshotForTesting.frozenHardAnomaly?.reason, .unexpectedNoDisappear)
        XCTAssertEqual(respawned.inputSnapshotForTesting.frozenHardAnomaly?.mountID, m1)
    }

    @MainActor
    func testRepeatedBackspaceAtStartFreezesWithoutOverwritingHardAnomalyAndRequiresSameMount() throws {
        var wall = 1_800_000_500
        var up: TimeInterval = 500
        let (recorder, _) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 31, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)

        // Lock a hard anomaly first to prove suspected slot NEVER overwrites frozenHardAnomaly.
        recorder.countInput(.dropFocusTimeout, mountID: m1, vcID: 31, validity: active)
        let originalHard = try XCTUnwrap(recorder.inputSnapshotForTesting.frozenHardAnomaly)
        XCTAssertEqual(originalHard.reason, .dropFocusTimeout)

        // 2x in mount 1 + 2x in mount 2 -> MUST NOT trigger freeze (must be 3x in the same mount).
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 31, validity: active)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 31, validity: active)
        XCTAssertNil(recorder.inputSnapshotForTesting.frozenSuspectedInsert)

        wall += 1
        up += 1
        let m2 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 32, mountID: m2, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 32, validity: active)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 32, validity: active)
        XCTAssertNil(recorder.inputSnapshotForTesting.frozenSuspectedInsert)

        // 3rd time in mount 2 -> freezes anonymous counts into frozenSuspectedInsert without touching frozenHardAnomaly.
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 32, validity: active)
        recorder.drainInputWritesForTesting()
        let suspected = try XCTUnwrap(recorder.inputSnapshotForTesting.frozenSuspectedInsert)
        XCTAssertEqual(suspected.reason, .repeatedBackspaceAtStart)
        XCTAssertTrue(suspected.events.isEmpty, "frozen data must not contain per-keystroke events")
        XCTAssertEqual(suspected.mountCaretKeyOutcomeCounts?["backspaceAtStart"], 3)
        XCTAssertEqual(suspected.totalCaretKeyOutcomeCounts?["backspaceAtStart"], 5)
        XCTAssertEqual(recorder.inputSnapshotForTesting.frozenHardAnomaly, originalHard,
                       "repeatedBackspaceAtStart must never overwrite frozenHardAnomaly")
    }

    @MainActor
    func testSB27SecureFieldZeroContextReadsZeroWritesAndPreservesExistingFrozenSlot() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 40, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.countInput(.proxyMissing, mountID: m1, vcID: 40, validity: active)
        recorder.drainInputWritesForTesting()

        let inputPath = url.appendingPathExtension("input.json")
        let frozenBeforeSecure = try XCTUnwrap(recorder.inputSnapshotForTesting.frozenHardAnomaly)
        let timelineBeforeSecure = recorder.inputSnapshotForTesting.crossMountTimeline
        let diskBeforeSecure = try Data(contentsOf: inputPath)
        let writesBeforeSecure = recorder.writeCount
        let inputWritesBeforeSecure = recorder.inputWriteCount

        // Enter password field: zero documentContextBeforeInput reads, zero events, zero freezes, zero disk writes.
        let host = ProbeCountingHostField("secretPrefix")
        host.isSecureTextEntry = true
        host.dropInserts = true
        recorder.setSecureInputActive(true)
        let proxy = ProxyTarget(proxy: { host })
        proxy.onDidInsert = {
            recorder.recordSendSucceeded(mountID: m1, vcID: 40, validity: active)
        }
        proxy.insert("P@ssw0rd!")
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        XCTAssertEqual(host.beforeContextReadCount, 0, "SB27: documentContextBeforeInput must never be read in secure field")
        XCTAssertEqual(recorder.inputSnapshotForTesting.crossMountTimeline, timelineBeforeSecure)
        XCTAssertEqual(recorder.inputSnapshotForTesting.frozenHardAnomaly, frozenBeforeSecure,
                       "earlier ordinary-field frozenHardAnomaly must survive entering a password field")
        XCTAssertNil(recorder.inputSnapshotForTesting.frozenSuspectedInsert)
        XCTAssertEqual(try Data(contentsOf: inputPath), diskBeforeSecure)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("voice_app.json").path))
        XCTAssertEqual(recorder.writeCount, writesBeforeSecure)
        XCTAssertEqual(recorder.inputWriteCount, inputWritesBeforeSecure)
    }

    @MainActor
    func testZeroPlaintextAndZeroHashLeakCanary() throws {
        let canary = "SECRET_CANARY_99182"
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 50, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.record(.shown)

        let host = ProbeCountingHostField("BEFORE_\(canary)")
        let proxy = ProxyTarget(proxy: { host })
        proxy.onDidInsert = {
            recorder.recordSendSucceeded(mountID: m1, vcID: 50, validity: active)
        }

        // Normal insert + 3x backspaceAtStart freezing suspected slot + hard anomaly.
        proxy.insert(canary)
        for _ in 0..<3 {
            recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 50, validity: active)
        }
        recorder.countInput(.dropDocChanged, mountID: m1, vcID: 50, validity: active)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        let report = recorder.report(build: "29")
        XCTAssertTrue(report.contains("--- Cross-Mount Timeline (60s / 5 mounts / max 80)"))
        XCTAssertTrue(report.contains("frozenHardAnomaly: reason=dropDocChanged"))
        XCTAssertTrue(report.contains("frozenSuspectedInsert: reason=repeatedBackspaceAtStart"))

        let inputPath = url.appendingPathExtension("input.json")
        let inputData = try Data(contentsOf: inputPath)
        // Verify JSON key whitelist: no text, hash, or raw identifier keys exist anywhere.
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: inputData) as? [String: Any])
        let forbiddenKeys = Set(["text", "hash", "before", "after", "document" + "Identifier", "sessionID", "caretOutcome"])
        func checkKeys(_ value: Any) {
            if let dict = value as? [String: Any] {
                for (k, v) in dict {
                    XCTAssertFalse(forbiddenKeys.contains(k), "forbidden JSON key \(k)")
                    checkKeys(v)
                }
            } else if let arr = value as? [Any] {
                for item in arr { checkKeys(item) }
            }
        }
        checkKeys(jsonObject)

        var payloads = [report]
        for path in [url, inputPath] {
            if let data = try? Data(contentsOf: path), let text = String(data: data, encoding: .utf8) {
                payloads.append(text)
            }
        }
        for fragment in [canary, "SECRET", "CANARY", "99182", "BEFORE_"] {
            for payload in payloads {
                XCTAssertFalse(payload.contains(fragment), "leaked fragment \(fragment)")
            }
        }
    }

    func testVoiceAnonymousLifecycleEventsAndRestoreFailureFreezesHardAnomaly() throws {
        var wall = 1_800_001_000
        var up: TimeInterval = 1_000
        let (kbRecorder, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        kbRecorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)

        wall += 1
        up += 1
        let m1 = try XCTUnwrap(kbRecorder.nextMountID())
        kbRecorder.inputMounted(vcID: 60, mountID: m1, opaque: false, hasFullAccess: true,
                                bridgeReady: true, rustMemoryEnabled: true)
        kbRecorder.recordVoiceEvent(.voiceNotifyReceived, mountID: m1, vcID: 60, validity: active, isVisible: true)
        kbRecorder.recordVoiceEvent(.voiceCheckResult, mountID: m1, vcID: 60, validity: active,
                                    voiceReason: .autoClaiming, voiceAgeSec: 1)
        kbRecorder.recordVoiceEvent(.voiceResultRemoved, mountID: m1, vcID: 60, validity: active,
                                    voiceClaimMode: .auto)
        kbRecorder.recordVoiceEvent(.voiceInsertAttempt, mountID: m1, vcID: 60, validity: active,
                                    voiceClaimMode: .auto)
        kbRecorder.recordVoiceEvent(.voiceInsertReturned, mountID: m1, vcID: 60, validity: active,
                                    voiceClaimMode: .auto)

        // Rejection + restoreFailed must automatically freeze frozenHardAnomaly (and no voice_app.json is created).
        wall += 1
        up += 1
        kbRecorder.recordVoiceEvent(.voiceInsertRejected, mountID: m1, vcID: 60, validity: active,
                                    voiceClaimMode: .manual)
        kbRecorder.recordVoiceEvent(.voiceRestoreFailed, mountID: m1, vcID: 60, validity: active,
                                    voiceClaimMode: .manual)
        kbRecorder.drainInputWritesForTesting()

        let hard = try XCTUnwrap(kbRecorder.inputSnapshotForTesting.frozenHardAnomaly)
        XCTAssertEqual(hard.reason, .voiceRestoreFailed)
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceNotifyReceived && $0.isVisible == true })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceCheckResult && $0.voiceReason == .autoClaiming && $0.voiceAgeSec == 1 })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceResultRemoved && $0.voiceClaimMode == .auto })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceInsertAttempt && $0.voiceClaimMode == .auto })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceInsertReturned && $0.voiceClaimMode == .auto })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceInsertRejected })
        XCTAssertTrue(hard.events.contains { $0.kind == .voiceRestoreFailed })
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("voice_app.json").path))

        let report = kbRecorder.report(build: "29")
        XCTAssertTrue(report.contains("frozenHardAnomaly: reason=voiceRestoreFailed"))
        XCTAssertFalse(report.contains("len="))

        // voiceDeletedWithoutInsert also triggers frozenHardAnomaly.
        kbRecorder.recordVoiceEvent(.voiceDeletedWithoutInsert, mountID: m1, vcID: 60, validity: active)
        kbRecorder.drainInputWritesForTesting()
        XCTAssertEqual(kbRecorder.inputSnapshotForTesting.frozenHardAnomaly?.reason, .voiceDeletedWithoutInsert)
    }

    func testCaretKeyOutcomeAndGridBackspaceShiftCountsAndSB27Silence() throws {
        var wall = 1_800_002_000
        var up: TimeInterval = 2_000
        let (recorder, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)

        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 70, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.countInput(.gridBackspace, count: 3, mountID: m1, vcID: 70, validity: active)
        recorder.countInput(.gridShift, count: 2, mountID: m1, vcID: 70, validity: active)
        for outcome in [IOSCaretKeyOutcome.backspaceAtStart, .backspaceAtStart, .deleteRefusedInvalid,
                        .deleteRefusedStale, .reopenPrefixRefused, .deleted, .retypeKey, .retypeBlocked,
                        .mayEditFalse, .reopenedPrefix, .closed] {
            recorder.recordCaretKeyOutcome(outcome, mountID: m1, vcID: 70, validity: active)
        }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        let report1 = recorder.report(build: "29")
        XCTAssertTrue(report1.contains("lastMountGridBackspace=3 lastMountGridShift=2"))
        XCTAssertTrue(report1.contains("gridBackspace=3"))
        XCTAssertTrue(report1.contains("gridShift=2"))
        XCTAssertTrue(report1.contains("本次掛載 caretKeyOutcome backspaceAtStart=2 deleteRefusedInvalid=1 deleteRefusedStale=1 reopenPrefixRefused=1 mayEditFalse=1 reopenedPrefix=1 deleted=1 retypeKey=1 retypeBlocked=1 closed=1"))
        XCTAssertTrue(report1.contains("程序累計 caretKeyOutcome backspaceAtStart=2 deleteRefusedInvalid=1 deleteRefusedStale=1 reopenPrefixRefused=1 mayEditFalse=1 reopenedPrefix=1 deleted=1 retypeKey=1 retypeBlocked=1 closed=1"))
        XCTAssertFalse(report1.contains("closedBySpace"))
        XCTAssertFalse(report1.contains("kind=caretKeyOutcome"))

        // Second mount resets mount-local counters but preserves cumulative counts and cross-mount timeline.
        wall += 2
        up += 2
        let m2 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 71, mountID: m2, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 71, validity: active)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        let snap2 = recorder.inputSnapshotForTesting
        XCTAssertEqual(snap2.mountCaretKeyOutcomeCounts?["backspaceAtStart"], 1)
        XCTAssertEqual(snap2.caretKeyOutcomeCounts?["backspaceAtStart"], 3)

        // SB27: password field records zero caret outcomes, zero gridBackspace/gridShift, zero disk writes.
        let inputPath = url.appendingPathExtension("input.json")
        let diskBefore = try Data(contentsOf: inputPath)
        recorder.setSecureInputActive(true)
        recorder.countInput(.gridBackspace, count: 5, mountID: m2, vcID: 71, validity: active)
        recorder.countInput(.gridShift, count: 4, mountID: m2, vcID: 71, validity: active)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 71, validity: active)
        recorder.recordCaretKeyOutcome(.deleted, mountID: m2, vcID: 71, validity: active)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        XCTAssertEqual(recorder.inputSnapshotForTesting, snap2)
        XCTAssertEqual(try Data(contentsOf: inputPath), diskBefore)
    }

    @MainActor
    func testDraftCaretKeyRecordsAnonymousOutcomesDirectlyAndStopsInSecureInput() throws {
        var devEnabled = true
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { devEnabled }, sampler: { Self.fixed },
                                               pid: 4242, now: { 1_800_007_000 }, uptime: { 10 })
        recorder.activate { (true, 2) }
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.configureInputPipeline(enabled: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        let validity = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        recorder.inputMounted(vcID: 1, mountID: m1, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: false)

        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 1, validity: validity)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 1, validity: validity)
        recorder.recordCaretKeyOutcome(.deleted, mountID: m1, vcID: 1, validity: validity)
        recorder.recordCaretKeyOutcome(.retypeKey, mountID: m1, vcID: 1, validity: validity)

        let snap = recorder.inputSnapshotForTesting
        XCTAssertEqual(snap.caretKeyOutcomeCounts?["backspaceAtStart"], 2)
        XCTAssertEqual(snap.caretKeyOutcomeCounts?["deleted"], 1)
        XCTAssertEqual(snap.caretKeyOutcomeCounts?["retypeKey"], 1)

        // Switch to password field -> counts must not increase.
        recorder.setDiagnosticEligibility(isSecure: true, focusConfirmed: false)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 1, validity: validity)
        XCTAssertEqual(recorder.inputSnapshotForTesting.caretKeyOutcomeCounts, snap.caretKeyOutcomeCounts)
        devEnabled = false
    }

    // MARK: - 1.1 (29) R2 Astra Blind-Audit Regression Tests (Formal Wiring)

    private final class R2MemoryVoiceContainer: VoiceContainer {
        var files: [String: Data] = [:]
        func read(_ name: String) -> Data? { files[name] }
        func write(_ name: String, _ data: Data) throws { files[name] = data }
        func remove(_ name: String) { files[name] = nil }
        func names() -> [String] { Array(files.keys) }
    }

    private final class R2DummyVoiceRecorder: VoiceAudioRecorder {
        func start() throws {}
        func stop() -> [Float] { [Float](repeating: 0.1, count: 16_000) }
        func endSession() {}
    }

    private final class R2DummyTranscriber: UnloadableVoiceTranscriber {
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
            completion(.success("測試語音"))
        }
        func unload() {}
    }

    private final class R2DummyNotifier: VoiceNotifier {
        var posted: [VoiceSignal] = []
        func post(_ signal: VoiceSignal) { posted.append(signal) }
    }

    private final class R2FixedResolver: ReturnTargetResolver {
        func target() -> ReturnTarget { .none }
    }

    @MainActor
    func testR2Item1_insertDoesNotReadBeforeContextOrReenterHostOrExtendGuardWindow() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.developerModeEnabled = true
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        final class ReenterAndCountHostField: FakeHostField {
            var beforeContextReadCount = 0
            var beforeReadsAfterInsertEntered = 0
            var insertEntered = false
            var slowAndReentrantAfterReadCount: Int?
            var reentrantTriggered = false
            var beforeReadDelaySec: TimeInterval = 0
            override var documentContextBeforeInput: String? {
                beforeContextReadCount += 1
                if insertEntered { beforeReadsAfterInsertEntered += 1 }
                if let threshold = slowAndReentrantAfterReadCount, beforeContextReadCount > threshold {
                    reentrantTriggered = true
                    isSecureTextEntry = true
                    if beforeReadDelaySec > 0 {
                        Thread.sleep(forTimeInterval: beforeReadDelaySec)
                    }
                }
                return super.documentContextBeforeInput
            }
            override func insertText(_ text: String) {
                insertEntered = true
                super.insertText(text)
            }
        }

        let field = ReenterAndCountHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }

        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(.zhuyin)

        // Baseline with Developer Mode OFF: count how many times the original flow reads documentContextBeforeInput.
        settings.developerModeEnabled = false
        model.refreshStatus()
        field.beforeContextReadCount = 0
        field.beforeReadsAfterInsertEntered = 0
        field.insertEntered = false
        model.insertDirect("基")
        let baselineReads = field.beforeContextReadCount
        XCTAssertEqual(field.beforeReadsAfterInsertEntered, 0, "baseline original flow reads 0 times after insertText")

        // Now enable Developer Mode: must perform ZERO additional documentContextBeforeInput reads
        // (matching baselineReads exactly), NEVER invoke a slow/re-entrant getter between HostOutlet check
        // and insertText or after insertText, and NEVER schedule an 80ms deferred read.
        settings.developerModeEnabled = true
        model.refreshStatus()
        field.beforeContextReadCount = 0
        field.beforeReadsAfterInsertEntered = 0
        field.insertEntered = false
        field.slowAndReentrantAfterReadCount = baselineReads
        field.beforeReadDelaySec = 0.04

        let start = ProcessInfo.processInfo.systemUptime
        model.insertDirect("測")
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))

        XCTAssertEqual(field.beforeContextReadCount, baselineReads,
                       "Item 1: diagnostics must add 0 documentContextBeforeInput reads beyond baseline (\(baselineReads))")
        XCTAssertEqual(field.beforeReadsAfterInsertEntered, 0,
                       "Item 1: zero documentContextBeforeInput reads during/after insertText or deferred 80ms")
        XCTAssertFalse(field.reentrantTriggered, "Item 1: re-entrant getter must never be triggered by diagnostics")
        XCTAssertFalse(field.isSecureTextEntry)
        XCTAssertLessThan(elapsed, 0.035, "Item 1: slow getter must never delay insertText or extend HostTextChangeGuard")

        let sends = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.filter { $0.kind == .sendSucceeded } ?? []
        let lastSend = try XCTUnwrap(sends.last)
        XCTAssertEqual(lastSend.kind, .sendSucceeded)

        // Direct ProxyTarget boundary check: 0 documentContextBeforeInput reads even with slow/re-entrant getter.
        let directHost = ReenterAndCountHostField("前文")
        directHost.slowAndReentrantAfterReadCount = 0
        directHost.beforeReadDelaySec = 0.04
        let proxy = ProxyTarget(proxy: { directHost })
        var mutationOrder: [String] = []
        proxy.onWillMutate = { mutationOrder.append("willMutate") }
        proxy.onDidMutate = { mutationOrder.append("didMutate") }
        proxy.onEdited = { mutationOrder.append("edited") }
        proxy.onDidInsert = { mutationOrder.append("didInsert") }
        let directStart = ProcessInfo.processInfo.systemUptime
        proxy.insert("字")
        let directElapsed = ProcessInfo.processInfo.systemUptime - directStart
        XCTAssertEqual(directHost.beforeContextReadCount, 0)
        XCTAssertFalse(directHost.reentrantTriggered)
        XCTAssertLessThan(directElapsed, 0.02)
        XCTAssertEqual(mutationOrder, ["willMutate", "didMutate", "edited", "didInsert"],
                       "Item 1: insert diagnostics must run strictly AFTER didMutate (HostTextChangeGuard) and onEdited")
    }

    @MainActor
    func testR2Item2_singleDiagnosticEligibilityBlocksUnknownSecurityUnconfirmedFocusAndLiveDevModeOff() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.developerModeEnabled = true
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        // Part A: Unknown isSecureTextEntry (nil) must be treated as ineligible (0 records, 0 freezes, 0 writes).
        do {
            let unknownProxy = UnknownSecurityHostProxy()
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            let vc = KeyboardViewController()
            vc.hostProxyForTesting = unknownProxy
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.appeared()
            model.insertDirect("a")
            IOSMemoryFlightRecorder.shared.flushInputPipeline()
            IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()
            XCTAssertNil(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline,
                         "Item 2: unknown isSecureTextEntry (nil) must never record timeline events")
            XCTAssertFalse(IOSMemoryFlightRecorder.shared.hasInputDiagnostics,
                           "Item 2: unknown isSecureTextEntry (nil) must never write input.json")
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
            KeyboardViewController.resetAttachedControllersForTesting()
            IOSMemoryFlightRecorder.shared.clear()
        }

        // Part B & C & D: Confirmed ordinary field -> (B) id becomes nil without host notification,
        // (C) overdue focus + close (dropFocusTimeout), (D) live developerModeEnabled turned off before 350ms throttle.
        let field = FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }

        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(.zhuyin)
        model.insertDirect("好")
        let timelineAfterOrdinary = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline ?? []
        XCTAssertTrue(timelineAfterOrdinary.contains { $0.kind == .sendSucceeded }, "positive control: confirmed ordinary field records")

        // Part B: lose field.id WITHOUT hostChanged() notification -> must stop recording immediately.
        let savedID = field.id
        field.id = nil
        let countBeforeLostID = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0
        model.insertDirect("無")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0,
                       countBeforeLostID,
                       "Item 2: lost field id (even without host notification) must revoke diagnostic recording")

        // Restore ID and confirm ordinary field again; open draft then move -> overdue -> close must NOT freeze dropFocusTimeout.
        field.id = savedID
        model.hostChanged()
        for key in "ji3" { model.press(.char(key)) }
        KeyboardModel.key2TextEngine.cancelPending()
        XCTAssertTrue(model.isDraftOpen)
        field.id = nil
        model.hostChanged() // enters .moving
        let countWhileMoving = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0
        model.traceInput(.gridBackspace)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[IOSInputPipelineEvent.gridBackspace.rawValue] ?? 0,
                       0, "Item 2: moving focus must block traceInput")
        RunLoop.main.run(until: Date().addingTimeInterval(DraftFocusGate.limit + 0.08)) // enters .overdue
        vc.beginAppearanceTransition(false, animated: false)
        vc.endAppearanceTransition()
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()
        XCTAssertNil(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.frozenHardAnomaly,
                     "Item 2: overdue unconfirmed focus on close must NOT freeze dropFocusTimeout")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0,
                       countWhileMoving)

        // Part D: Reopen in confirmed ordinary field, then turn Developer Mode OFF without waiting 350ms.
        field.id = savedID
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model2 = try XCTUnwrap(vc.modelForLeakTest)
        model2.appeared()
        model2.insertDirect("開")
        let countBeforeDevOff = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0
        settings.developerModeEnabled = false
        model2.insertDirect("關")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.crossMountTimeline?.count ?? 0,
                       countBeforeDevOff,
                       "Item 2: turning Developer Mode off must stop diagnostic recording immediately without waiting 350ms")
    }

    /// Another process that holds the lock of the files.
    private func holdLock(of url: URL) throws -> Int32 {
        let other = open(url.appendingPathExtension("lock").path, O_RDWR)
        XCTAssertGreaterThanOrEqual(other, 0, "MF19 control: the lock file is there")
        XCTAssertEqual(flock(other, LOCK_EX | LOCK_NB), 0, "MF19 control: nobody else holds it")
        return other
    }

    /// MF19: with Developer Mode on, a key does not wait for the files of the recorder, even while another process holds
    /// their lock. The lock is let go after a second, so that a key that waits fails here and does not hang. The recorder and
    /// the settings are those of this test: an unsigned build has no App Group folder.
    @MainActor
    func testMF19AKeyDoesNotWaitForTheFilesOfTheRecorder() throws {
        KeyboardViewController.resetAttachedControllersForTesting()  // makes the shared engine, with its own settings
        let suite = "taipo-mf19-\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let (recorder, url) = try makeRecorder(enabled: true)
        IOSAppGroup.defaultsForTesting = defaults
        IOSMemoryFlightRecorder.sharedForTesting = recorder
        let settings = IOSKey2TextSettings()
        settings.developerModeEnabled = true
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
            KeyboardViewController.resetAttachedControllersForTesting()
            recorder.drainInputWritesForTesting()
            IOSMemoryFlightRecorder.sharedForTesting = nil
            IOSAppGroup.defaultsForTesting = nil
            defaults.removePersistentDomain(forName: suite)
        }
        vc.hostProxyForTesting = FakeHostField("前文")
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        XCTAssertNotNil(model.inputMountID, "MF19 control: the recorder runs")
        XCTAssertTrue(recorder.hasActiveMount, "MF19 control: it is the one of this test")
        recorder.drainInputWritesForTesting()
        let other = try holdLock(of: url)
        // Longer than the 0.35 s between two looks at the settings: the next key looks at them. The timer of the keyboard
        // does not run here.
        Thread.sleep(forTimeInterval: 0.4)
        let released = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
            flock(other, LOCK_UN)
            close(other)
            released.signal()
        }
        let start = ProcessInfo.processInfo.systemUptime
        _ = model.beginKeyTouch(landed: model.fingersLand())
        model.press(.char("s"))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 0.7, "MF19-KEY-WAITED-FOR-FILES")
        released.wait()
        recorder.drainInputWritesForTesting()
    }

    /// MF19: another process clears the files and a key comes before the keyboard knows. The look for the clear runs on another
    /// queue and takes away what was counted before the clear, not that key and not the mount.
    func testMF19AClearByAnotherProcessKeepsTheKeyThatComesNext() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let mount = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 1, mountID: mount, opaque: false, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        recorder.countInput(.touchesBeganCount, count: 5, mountID: mount)
        recorder.recordDelay(.touchToKeyboard, ms: 400)
        XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())

        let other = try holdLock(of: url)  // the look waits until the key is counted
        recorder.refreshInputPipeline(onKey: true)
        recorder.countInput(.touchesBeganCount, mountID: mount)
        recorder.recordDelay(.touchToKeyboard, ms: 40)
        recorder.refreshInputPipeline(onKey: true)  // it is still on its way
        recorder.countInput(.commitCharCount, mountID: mount)
        flock(other, LOCK_UN)
        close(other)
        recorder.drainInputWritesForTesting()
        let key = [IOSInputPipelineEvent.touchesBeganCount.rawValue: 1, IOSInputPipelineEvent.commitCharCount.rawValue: 1]
        func check(_ snapshot: IOSInputPipelineSnapshot, _ step: String) {
            XCTAssertEqual(snapshot.counts, key, "MF19-CLEAR-TOOK-THE-KEY: \(step)")
            XCTAssertEqual(snapshot.mountCounts, key, "MF19-CLEAR-TOOK-THE-KEY: \(step), mount")
            XCTAssertEqual(snapshot.delays[IOSInputDelay.touchToKeyboard.rawValue]?.maxMs, 40, "MF19-CLEAR-TOOK-THE-KEY: \(step), delay")
            XCTAssertEqual(snapshot.mountID, mount, "MF19-CLEAR-TOOK-THE-KEY: \(step), no mount")
        }
        check(recorder.inputSnapshotForTesting, "in memory")
        XCTAssertTrue(recorder.hasActiveMount, "the next key would register it, and wait for the files")

        recorder.refreshInputPipeline(onKey: true)
        recorder.drainInputWritesForTesting()
        check(recorder.inputSnapshotForTesting, "after one more look")
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        check(try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: Data(contentsOf: url.appendingPathExtension("input.json"))), "in the file")

        // The last look is over when the next clear comes. The key after it stays, whether a look finds the clear or a write.
        for isLook in [true, false] {
            XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())
            recorder.countInput(.touchesBeganCount, mountID: mount)
            recorder.recordDelay(.touchToKeyboard, ms: 40)
            recorder.countInput(.commitCharCount, mountID: mount)
            if isLook { recorder.refreshInputPipeline(onKey: true) } else { recorder.flushInputPipeline() }
            recorder.drainInputWritesForTesting()
            check(recorder.inputSnapshotForTesting, "between two looks, found by a look: \(isLook)")
            XCTAssertTrue(recorder.hasActiveMount)
            recorder.flushInputPipeline()  // after a write that found the clear, the next one is on its way already
            recorder.drainInputWritesForTesting()
            check(try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: Data(contentsOf: url.appendingPathExtension("input.json"))),
                  "between two looks, in the file")
        }
    }

    /// MF19: what went wrong before the clear stays away, also when it was counted while a look was on its way.
    func testMF19AClearByAnotherProcessTakesWhatCameBefore() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        let mount = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 1, mountID: mount, opaque: false, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        recorder.refreshInputPipeline(onKey: true)
        recorder.drainInputWritesForTesting()
        let goOn = DispatchSemaphore(value: 0)
        recorder.beforeInputDiskWriteForTesting = { _ = goOn.wait(timeout: .now() + 5) }
        recorder.flushInputPipeline()  // the queue stands still, without the lock of the files
        recorder.refreshInputPipeline(onKey: true)
        recorder.countInput(.dropFocusTimeout, mountID: mount)
        XCTAssertNotNil(recorder.inputSnapshotForTesting.frozenHardAnomaly, "MF19 control")
        XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())
        recorder.countInput(.touchesBeganCount, mountID: mount)
        for _ in 0 ..< 10 { goOn.signal() }
        for _ in 0 ..< 3 { recorder.drainInputWritesForTesting() }
        XCTAssertNil(recorder.inputSnapshotForTesting.frozenHardAnomaly, "MF19-CLEAR-BROUGHT-BACK")
        XCTAssertFalse(recorder.inputSnapshotForTesting.crossMountTimeline?.contains { $0.kind == .dropFocusTimeout } ?? false, "MF19-CLEAR-BROUGHT-BACK")
        XCTAssertEqual(recorder.inputSnapshotForTesting.counts, [IOSInputPipelineEvent.touchesBeganCount.rawValue: 1])
        XCTAssertTrue(recorder.hasActiveMount)
        recorder.beforeInputDiskWriteForTesting = nil
    }

    /// MF19: an older version wrote no time of the clear, so nobody knows what came after it. A time after now is from before the
    /// phone started again: all of it came after it.
    func testMF19AClearWithoutATimeOrFromBeforeTheRestart() throws {
        for (text, stays) in [("7\n", false), ("8 \(UInt64.max)\n", true)] {
            let (recorder, url) = try makeRecorder(enabled: true)
            recorder.configureInputPipeline(enabled: true)
            let mount = try XCTUnwrap(recorder.nextMountID())
            recorder.inputMounted(vcID: 1, mountID: mount, opaque: false, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
            recorder.refreshInputPipeline(onKey: true)
            recorder.drainInputWritesForTesting()
            recorder.countInput(.touchesBeganCount, mountID: mount)
            let clear = url.appendingPathExtension("clear_gen")
            try Data(text.utf8).write(to: clear)
            recorder.refreshInputPipeline(onKey: true)
            recorder.drainInputWritesForTesting()
            XCTAssertEqual(recorder.inputSnapshotForTesting.counts, stays ? [IOSInputPipelineEvent.touchesBeganCount.rawValue: 1] : [:], text)
            XCTAssertEqual(recorder.inputSnapshotForTesting.mountID, mount, text)
            XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())
            let words = try String(contentsOf: clear, encoding: .utf8).split(whereSeparator: \.isWhitespace).map(String.init)
            XCTAssertEqual(words.count, 2, text)
            XCTAssertEqual(words.first, stays ? "9" : "8", "the next number")
            try FileManager.default.removeItem(at: clear)
        }
    }

    /// MF17, SB27: the host made the field a password field and told nobody. The touch layer must count nothing of the
    /// first touch there: it knows the field only after the key went through `enter(.user)`.
    @MainActor
    func testMF17FirstTouchInAPasswordFieldNobodyAnnouncedCountsNothing() throws {
        final class Touch: UITouch {
            var point = CGPoint.zero
            override func location(in view: UIView?) -> CGPoint { point }
        }
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        settings.developerModeEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        let field = FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
        }
        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        let pageWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 270))
        defer {
            pageWindow.rootViewController = nil
            pageWindow.isHidden = true
        }

        func layers(in view: UIView) -> [MultiTouchCaptureUIView] {
            (view as? MultiTouchCaptureUIView).map { [$0] } ?? view.subviews.flatMap { layers(in: $0) }
        }
        /// The touch layer of `page` in an ordinary field that the keyboard knows.
        func open(_ page: KeyboardPage) throws -> MultiTouchCaptureUIView {
            field.isSecureTextEntry = false
            model.hostChanged()
            model.switchPage(page)
            XCTAssertEqual(model.activePage, page)
            // SwiftUI does not replace the page of a view that is on screen already in a test window, so every page gets
            // a new view of the same model. Only the English page has a Shift key.
            let host = UIHostingController(rootView: KeyboardView(model: model, controller: vc))
            host.safeAreaRegions = []
            pageWindow.rootViewController = host
            pageWindow.isHidden = false
            pageWindow.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            pageWindow.layoutIfNeeded()
            let shown = layers(in: host.view)
            XCTAssertEqual(shown.map { $0.shiftFrame != nil }, [page == .english], "the touch layer of \(page) is the only one")
            XCTAssertTrue(model.canTraceInput, "positive control: an ordinary field is recorded")
            let capture = try XCTUnwrap(shown.first)
            XCTAssertGreaterThan(capture.backspaceFrame.width, 0)
            return capture
        }
        func center(_ frame: PanelRect) -> CGPoint { CGPoint(x: frame.minX + frame.width / 2, y: frame.minY + frame.height / 2) }
        func tap(_ point: CGPoint, on capture: MultiTouchCaptureUIView) {
            _ = capture.hitTest(point, with: nil)
            let touch = Touch()
            touch.point = point
            capture.touchesBegan([touch], with: nil)
            capture.touchesEnded([touch], with: nil)
        }
        func counts() -> [String: Int] { IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts }

        let cases: [(name: String, page: KeyboardPage, event: IOSInputPipelineEvent, at: (MultiTouchCaptureUIView) throws -> CGPoint)] = [
            ("Zhuyin backspace", .zhuyin, .gridBackspace, { center($0.backspaceFrame) }),
            ("Zhuyin key", .zhuyin, .commitCharCount, { CGPoint(x: $0.bounds.width * 0.05, y: $0.bounds.height * 0.125) }),
            ("English backspace", .english, .gridBackspace, { center($0.backspaceFrame) }),
            ("English key", .english, .commitCharCount, { CGPoint(x: $0.bounds.width * 0.05, y: $0.bounds.height / 6) }),
            ("Shift", .english, .gridShift, { center(try XCTUnwrap($0.shiftFrame)) }),
        ]
        for c in cases {
            let ordinary = try open(c.page)
            let before = counts()[c.event.rawValue, default: 0]
            tap(try c.at(ordinary), on: ordinary)
            XCTAssertEqual(counts()[c.event.rawValue, default: 0], before + 1, "\(c.name): positive control, an ordinary field")

            let capture = try open(c.page)
            let known = counts()
            field.isSecureTextEntry = true
            XCTAssertFalse(model.isSecureInput, "\(c.name): the keyboard was not told")
            tap(try c.at(capture), on: capture)
            XCTAssertTrue(model.isSecureInput, "\(c.name): the key found out")
            XCTAssertEqual(counts(), known, "\(c.name): a touch in a password field was counted")
        }
    }

    @MainActor
    func testR2Item3_appModelDoesNotWriteVoiceSidecarWithoutCrossProcessAuth() throws {
        let suite = "com.unknowntpo.taipo.ios.test.r2.item3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let k2tSettings = IOSKey2TextSettings(defaults: defaults)
        k2tSettings.developerModeEnabled = true
        let voiceSettings = TaipoVoiceIPC.VoiceSettings(defaults: defaults)
        voiceSettings.s2Enabled = false

        let voiceSidecar = IOSMemoryFlightRecorder.defaultFileURL?.appendingPathExtension("voice_app.json")
        if let voiceSidecar { try? FileManager.default.removeItem(at: voiceSidecar) }
        defer { if let voiceSidecar { try? FileManager.default.removeItem(at: voiceSidecar) } }

        let store = VoiceStore(container: R2MemoryVoiceContainer())
        let notifier = R2DummyNotifier()
        let appModel = AppModel(
            settings: voiceSettings,
            key2TextSettings: k2tSettings,
            store: store,
            recorder: R2DummyVoiceRecorder(),
            transcriber: R2DummyTranscriber(),
            now: { 1_800_000_000 },
            notifier: notifier,
            resolver: R2FixedResolver(),
            requestMicrophone: { $0(true) },
            isForeground: { true },
            beginBackgroundTask: { {} },
            isModelReady: { true },
            startTimers: false
        )

        appModel.open(VoiceURL.start(session: "S-R2-ITEM3"), inForeground: true)
        appModel.stop()

        XCTAssertEqual(store.result?.text, "測試語音")
        XCTAssertTrue(notifier.posted.contains(.resultReady))
        if let voiceSidecar {
            XCTAssertFalse(FileManager.default.fileExists(atPath: voiceSidecar.path),
                           "Item 3: App must NOT write voice_app.json without cross-process keyboard authorization")
        }
    }

    func testR2Item4_corruptSnapshotNegativeBucketIntMinAndOversizedFileDoNotCrash() throws {
        let (recorder, url) = try makeRecorder(enabled: true, now: { 1_800_000_000 }, uptime: { 1_000 })
        let inputPath = url.appendingPathExtension("input.json")
        let badJSON = """
        {
          "snapshotVersion": 4,
          "mountSeq": 1,
          "mountID": 1,
          "mountCount": 1,
          "vcID": 1,
          "pid": 42,
          "snapshotTimestamp": 1800000000,
          "width": 393,
          "height": 226,
          "keyLayoutCount": 40,
          "hasFullAccess": true,
          "bridgeReady": true,
          "rustMemoryEnabled": false,
          "counts": {},
          "hapticMaxMs": 0,
          "bridgePressMaxMs": 0,
          "preloadLastOutcome": "none",
          "buckets": [{"second": -1, "counts": {"began": 1}}],
          "crossMountTimeline": [{
            "wallClockSec": -9223372036854775808,
            "uptimeMs": -9223372036854775808,
            "vcID": 1,
            "mountID": 1,
            "kind": "mounted",
            "isActiveMount": true
          }]
        }
        """
        try Data(badJSON.utf8).write(to: inputPath)
        recorder.configureInputPipeline(enabled: true)
        let report = recorder.report(build: "29")
        XCTAssertTrue(report.contains("--- Input Pipeline Diagnostics"))

        // Oversized files (> 128 KB) must be rejected by bounded reader without decoding.
        let hugePadding = String(repeating: " ", count: 200 * 1024)
        try Data((hugePadding + badJSON).utf8).write(to: inputPath)
        XCTAssertFalse(recorder.report(build: "29").contains("--- Input Pipeline Diagnostics"),
                       "Item 4: oversized input.json must be rejected by file size cap")
    }

    func testR2Item5_clearFromAnotherInstancePreventsAliveKeyboardWritingBackOldFrozenSlot() throws {
        var wall = 1_800_005_000
        var up: TimeInterval = 500
        let (keyboard, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        keyboard.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(keyboard.nextMountID())
        keyboard.inputMounted(vcID: 80, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)
        keyboard.countInput(.proxyMissing, mountID: m1, vcID: 80, validity: active)
        keyboard.drainInputWritesForTesting()
        XCTAssertEqual(keyboard.frozenBlackboxStatus.hard, .proxyMissing)

        // Separate host-app recorder instance clears the files (simulating Settings page clear).
        let settingsPage = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false })
        settingsPage.clear()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.appendingPathExtension("input.json").path))

        // Alive keyboard instance gets a heartbeat and flushes -> MUST NOT resurrect old frozenHardAnomaly!
        wall += 1
        up += 1
        keyboard.inputHeartbeat(mountID: m1, lagMs: 5)
        keyboard.flushInputPipeline()
        keyboard.drainInputWritesForTesting()

        XCTAssertNil(settingsPage.frozenBlackboxStatus.hard,
                     "Item 5: alive keyboard must NEVER write back an old frozenHardAnomaly after another instance cleared")
        XCTAssertNil(keyboard.inputSnapshotForTesting.frozenHardAnomaly,
                     "Item 5: stale pre-clear frozenHardAnomaly must be discarded in memory")
    }

    func testR2Item5_transientReadFailureDoesNotOverwriteExistingFrozenFile() throws {
        var wall = 1_800_006_000
        var up: TimeInterval = 600
        let (first, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        first.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(first.nextMountID())
        first.inputMounted(vcID: 90, mountID: m1, opaque: false, hasFullAccess: true,
                           bridgeReady: true, rustMemoryEnabled: true)
        first.countInput(.proxyMissing, mountID: m1, vcID: 90, validity: active)
        first.drainInputWritesForTesting()
        let originalHard = try XCTUnwrap(first.inputSnapshotForTesting.frozenHardAnomaly)

        // Simulate transient read failure on input.json (unreadable permission).
        let inputPath = url.appendingPathExtension("input.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: inputPath.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: inputPath.path) }

        // Respawned process starts while input.json is temporarily unreadable, records normal events, flushes.
        wall += 5
        up += 5
        let respawned = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                                pid: 7777, now: { wall }, uptime: { up })
        respawned.activate { (true, 2) }
        respawned.setSecureInputActive(false)
        respawned.configureInputPipeline(enabled: true)
        let m2 = try XCTUnwrap(respawned.nextMountID())
        respawned.inputMounted(vcID: 91, mountID: m2, opaque: false, hasFullAccess: true,
                               bridgeReady: true, rustMemoryEnabled: true)
        respawned.countInput(.captureHit, mountID: m2, vcID: 91, validity: active)
        respawned.flushInputPipeline()
        respawned.drainInputWritesForTesting()

        // Restore readability: existing frozen file MUST NOT have been overwritten with empty slot!
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: inputPath.path)
        let reader = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false })
        XCTAssertEqual(reader.frozenBlackboxStatus.hard, originalHard.reason,
                       "Item 5: transient read failure must NOT overwrite existing frozen snapshot on disk")

        // Next flush retries hydration, merges the existing frozen slot, and preserves it.
        respawned.countInput(.captureHit, mountID: m2, vcID: 91, validity: active)
        respawned.flushInputPipeline()
        respawned.drainInputWritesForTesting()
        XCTAssertEqual(reader.frozenBlackboxStatus.hard, originalHard.reason)
    }

    @MainActor
    func testR2Item6_caretKeyOutcomeNeverEntersTimelineAndSpacebarCloseIsNotDistinguished() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                               pid: 4242, now: { 1_800_008_000 }, uptime: { 20 })
        recorder.activate { (true, 2) }
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.configureInputPipeline(enabled: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        let validity = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        recorder.inputMounted(vcID: 2, mountID: m1, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: false)

        recorder.recordCaretKeyOutcome(.closed, mountID: m1, vcID: 2, validity: validity)
        recorder.recordCaretKeyOutcome(.deleted, mountID: m1, vcID: 2, validity: validity)
        recorder.countInput(.proxyMissing, mountID: m1, vcID: 2, validity: validity)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        let snap = recorder.inputSnapshotForTesting
        XCTAssertNil(snap.caretKeyOutcomeCounts?["closedBySpace"], "Item 6: closedBySpace must be merged into general closed")
        XCTAssertGreaterThanOrEqual(snap.caretKeyOutcomeCounts?["closed"] ?? 0, 1)
        XCTAssertFalse((snap.crossMountTimeline ?? []).contains { $0.kind.rawValue == "caretKeyOutcome" },
                       "Item 6: caretKeyOutcome must NOT appear in crossMountTimeline")
        XCTAssertFalse((snap.frozenHardAnomaly?.events ?? []).contains { $0.kind.rawValue == "caretKeyOutcome" },
                       "Item 6: caretKeyOutcome must NOT appear in frozen blackbox events")
        let report = recorder.report(build: "29")
        XCTAssertFalse(report.contains("closedBySpace"))
        XCTAssertFalse(report.contains("kind=caretKeyOutcome"))
    }

    @MainActor
    func testR2Item7_threeBackspaceAtStartInSameMountAutoFreezesAnonymousCountsWithoutPerKeyEvents() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                               pid: 4242, now: { 1_800_008_500 }, uptime: { 30 })
        recorder.activate { (true, 2) }
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.configureInputPipeline(enabled: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        let validity = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        recorder.inputMounted(vcID: 3, mountID: m1, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: false)

        // 2 presses must NOT freeze yet.
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 3, validity: validity)
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 3, validity: validity)
        XCTAssertNil(recorder.inputSnapshotForTesting.frozenSuspectedInsert,
                     "Item 7: 2 backspaceAtStart presses must not freeze yet")

        // 3rd press in the same mount -> MUST auto-freeze anonymous counts with zero per-keystroke events!
        recorder.recordCaretKeyOutcome(.backspaceAtStart, mountID: m1, vcID: 3, validity: validity)
        recorder.drainInputWritesForTesting()
        let frozen = try XCTUnwrap(recorder.inputSnapshotForTesting.frozenSuspectedInsert,
                                   "Item 7: 3rd backspaceAtStart in same mount must auto-freeze")
        XCTAssertEqual(frozen.reason.rawValue, "repeatedBackspaceAtStart")
        XCTAssertTrue(frozen.events.isEmpty, "Item 7: frozen data must contain zero per-keystroke events")

        // Reopen in a second mount (resets mount-local counters) -> frozen anonymous counts MUST survive!
        let m2 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 3, mountID: m2, opaque: true, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: false)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()

        XCTAssertEqual(recorder.inputSnapshotForTesting.frozenSuspectedInsert, frozen)
        let report = recorder.report(build: "29")
        XCTAssertTrue(report.contains("reason=repeatedBackspaceAtStart"))
        XCTAssertTrue(report.contains("backspaceAtStart=3"))
    }

    func testR2Item2_inFlightDiskWriteAbortedWhenRevokedOrClearedOrDevModeDisabled() throws {
        var devEnabled = true
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let inputPath = url.appendingPathExtension("input.json")
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { devEnabled }, sampler: { Self.fixed },
                                               pid: 4242, now: { 1_800_009_000 }, uptime: { 100 })
        recorder.activate { (true, 2) }
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.configureInputPipeline(enabled: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 100, mountID: m1, opaque: false, hasFullAccess: true,
                              bridgeReady: true, rustMemoryEnabled: true)

        // Race 1: field becomes secure right before commitLock -> 0 disk writes!
        recorder.beforeInputDiskWriteForTesting = {
            recorder.setDiagnosticEligibility(isSecure: true, focusConfirmed: false)
        }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(recorder.inputWriteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath.path))

        // Race 2: focus becomes unconfirmed right before commitLock -> 0 disk writes!
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.countInput(.captureHit, mountID: m1)
        recorder.beforeInputDiskWriteForTesting = {
            recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: false)
        }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(recorder.inputWriteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath.path))

        // Race 3: live developer mode disabled right before commitLock -> 0 disk writes!
        recorder.setDiagnosticEligibility(isSecure: false, focusConfirmed: true)
        recorder.countInput(.captureHit, mountID: m1)
        recorder.beforeInputDiskWriteForTesting = { devEnabled = false }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(recorder.inputWriteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath.path))

        // Race 4: clear() called right before commitLock -> 0 disk writes (cannot recreate cleared file)!
        devEnabled = true
        recorder.countInput(.captureHit, mountID: m1)
        recorder.beforeInputDiskWriteForTesting = { recorder.clear() }
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(recorder.inputWriteCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath.path))
    }

    // MARK: - 1.1 (29) R3 Astra Blind-Audit Regression Tests (Fail-First, Formal Wiring)

    @MainActor
    func testR3Item1_diagnosticsMakeZeroHostCallsAndVoiceRetainsResultOnMidWriteSwitch() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardModel.voiceStoreForTesting = nil
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        final class FullHostCallCounterField: FakeHostField {
            struct Counts: Equatable {
                var secureReads = 0
                var idReads = 0
                var beforeReads = 0
                var afterReads = 0
                var selectedReads = 0
            }
            var counts = Counts()
            var flipSecureOnNextIDRead = false

            override var isSecureTextEntry: Bool {
                get {
                    counts.secureReads += 1
                    return super.isSecureTextEntry
                }
                set { super.isSecureTextEntry = newValue }
            }

            override func responds(to selector: Selector!) -> Bool {
                if selector == FakeHostField.identifierSelector {
                    counts.idReads += 1
                    if flipSecureOnNextIDRead {
                        flipSecureOnNextIDRead = false
                        super.isSecureTextEntry = true
                    }
                }
                return super.responds(to: selector)
            }

            override var documentContextBeforeInput: String? {
                counts.beforeReads += 1
                return super.documentContextBeforeInput
            }

            override var documentContextAfterInput: String? {
                counts.afterReads += 1
                return super.documentContextAfterInput
            }

            override var selectedText: String? {
                counts.selectedReads += 1
                return super.selectedText
            }

            override func insertText(_ text: String) {
                // If insertText runs directly after HostOutlet without any intervening host ID read, disarm.
                flipSecureOnNextIDRead = false
                super.insertText(text)
            }
        }

        // Part A: Host call counts MUST be strictly identical with Developer Mode OFF vs ON!
        func runTypingAndVoiceFlow(devMode: Bool) throws -> FullHostCallCounterField.Counts {
            KeyboardViewController.resetAttachedControllersForTesting()
            IOSMemoryFlightRecorder.shared.clear()
            settings.developerModeEnabled = devMode
            let store = VoiceStore(container: R2MemoryVoiceContainer())
            try store.write(VoiceResult(session: "S-CNT-\(devMode)", text: "語音", createdAt: Date().timeIntervalSince1970))
            KeyboardModel.voiceStoreForTesting = store

            let field = FullHostCallCounterField("前文")
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            let vc = KeyboardViewController()
            vc.hostProxyForTesting = field
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.appeared()
            model.switchPage(.zhuyin)

            field.counts = .init()
            model.insertDirect("測")
            model.press(.char("j"))
            KeyboardModel.key2TextEngine.cancelPending()
            model.press(.enter, isControlTap: true, confirming: true)
            model.insertResult()
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
            return field.counts
        }

        let offCounts = try runTypingAndVoiceFlow(devMode: false)
        let onCounts = try runTypingAndVoiceFlow(devMode: true)
        XCTAssertEqual(onCounts, offCounts,
                       "R3 Item 1: diagnostics ON must make strictly 0 additional host proxy calls compared to OFF")

        // Part B: Astra's exact voice re-entrancy counterexample (both Dev Mode OFF and ON).
        for devMode in [false, true] {
            KeyboardViewController.resetAttachedControllersForTesting()
            IOSMemoryFlightRecorder.shared.clear()
            settings.developerModeEnabled = devMode
            let store = VoiceStore(container: R2MemoryVoiceContainer())
            let result = VoiceResult(session: "S-VOICE-\(devMode)", text: "TEST_VOICE",
                                     createdAt: Date().timeIntervalSince1970)
            try store.write(result)
            KeyboardModel.voiceStoreForTesting = store

            let field = FullHostCallCounterField("前文")
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            let vc = KeyboardViewController()
            vc.hostProxyForTesting = field
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.appeared()

            // Arm after HostOutlet's final check (when ProxyTarget enters insertText):
            // if diagnostics read host ID before proxy.insertText, field flips to secure!
            vc.hostWriteObserverForTesting = { name in
                if name == "insertText" { field.flipSecureOnNextIDRead = true }
            }
            model.insertResult()
            XCTAssertFalse(field.isSecureTextEntry,
                           "R3 Item 1 (devMode=\(devMode)): diagnostics must not read host between HostOutlet check and insertText")
            XCTAssertEqual(field.writes, ["TEST_VOICE"])

            // Also verify refusal retains voice result for both devMode OFF and ON.
            // A session of its own: one that went in already is deleted before the field is asked (Spec 037 OD20).
            let refused = VoiceResult(session: "S-REFUSED-\(devMode)", text: "TEST_VOICE",
                                      createdAt: Date().timeIntervalSince1970)
            try store.write(refused)
            field.isSecureTextEntry = true
            model.insertResult()
            XCTAssertEqual(store.result, refused, "R3 Item 1 (devMode=\(devMode)): refused voice result must be retained")

            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }
    }

    func testR3Item2_clearFailurePreservesFilesNextMountAfterClearSurvivesAndTwoWritersMerge() throws {
        var wall = 1_800_010_000
        var up: TimeInterval = 1_000
        let (kb1, url) = try makeRecorder(enabled: true, pid: 1001, now: { wall }, uptime: { up })
        kb1.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(kb1.nextMountID())
        kb1.inputMounted(vcID: 1, mountID: m1, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        kb1.countInput(.proxyMissing, mountID: m1, vcID: 1, validity: active)
        kb1.drainInputWritesForTesting()
        let inputPath = url.appendingPathExtension("input.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputPath.path))

        // Part A: If `.clear_gen` or `.lock` cannot be acquired/written, clear MUST return false
        // and MUST NOT delete `input.json` (pretending success would let alive writer resurrect data).
        let clearGenPath = url.appendingPathExtension("clear_gen")
        try? FileManager.default.removeItem(at: clearGenPath)
        try FileManager.default.createDirectory(at: clearGenPath, withIntermediateDirectories: true)
        try Data("block".utf8).write(to: clearGenPath.appendingPathComponent("sentinel"))
        let settingsPage = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false })
        XCTAssertFalse(settingsPage.clear(), "R3 Item 2A: clear must return false when clear_gen persistence fails")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputPath.path),
                      "R3 Item 2A: when clear_gen persistence fails, clear must fail and not delete input.json")
        try FileManager.default.removeItem(at: clearGenPath)

        let lockPath = url.appendingPathExtension("lock")
        try? FileManager.default.removeItem(at: lockPath)
        try FileManager.default.createDirectory(at: lockPath, withIntermediateDirectories: true)
        XCTAssertFalse(settingsPage.clear(), "R3 Item 2A: clear must return false when file lock cannot be acquired")
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputPath.path),
                      "R3 Item 2A: when lock fails, clear must not delete input.json")
        try FileManager.default.removeItem(at: lockPath)

        // Part B: After a real clear(), the FIRST new mount on an alive keyboard MUST NOT be lost!
        XCTAssertTrue(settingsPage.clear(), "R3 Item 2B: valid clear must return true")
        XCTAssertFalse(FileManager.default.fileExists(atPath: inputPath.path))
        wall += 2
        up += 2
        let m2 = try XCTUnwrap(kb1.nextMountID())
        kb1.inputMounted(vcID: 2, mountID: m2, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        kb1.countInput(.rejectOutletEpoch, mountID: m2, vcID: 2, validity: active)
        for _ in 0..<3 {
            kb1.recordCaretKeyOutcome(.backspaceAtStart, mountID: m2, vcID: 2, validity: active)
        }
        kb1.drainInputWritesForTesting()

        let reader = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false })
        XCTAssertEqual(reader.frozenBlackboxStatus.hard, .rejectOutletEpoch,
                       "R3 Item 2B: first new mount after clear must record its new hard anomaly (not wipe it)")
        XCTAssertEqual(reader.frozenBlackboxStatus.suspected, .repeatedBackspaceAtStart,
                       "R3 Item 2B: first new mount after clear must record its 3x backspaceAtStart freeze")
        XCTAssertEqual(kb1.inputSnapshotForTesting.mountID, m2)

        // Part C: Two already-hydrated writers sharing the same file MUST NOT overwrite each other's frozen anomaly.
        _ = settingsPage.clear()
        wall += 2
        up += 2
        let writerA = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                              pid: 2001, now: { wall }, uptime: { up })
        let writerB = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                              pid: 2002, now: { wall + 1 }, uptime: { up + 1 })
        for w in [writerA, writerB] {
            w.activate { (true, 2) }
            w.setSecureInputActive(false)
            w.configureInputPipeline(enabled: true)
        }
        let mA = try XCTUnwrap(writerA.nextMountID())
        let mB = try XCTUnwrap(writerB.nextMountID())
        writerA.inputMounted(vcID: 10, mountID: mA, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        writerB.inputMounted(vcID: 20, mountID: mB, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)

        writerA.countInput(.proxyMissing, mountID: mA, vcID: 10, validity: active)
        writerA.drainInputWritesForTesting()
        XCTAssertEqual(reader.frozenBlackboxStatus.hard, .proxyMissing)

        // Writer B flushes a normal heartbeat -> MUST merge and preserve Writer A's frozenHardAnomaly!
        writerB.inputHeartbeat(mountID: mB, lagMs: 5)
        writerB.flushInputPipeline()
        writerB.drainInputWritesForTesting()
        XCTAssertEqual(reader.frozenBlackboxStatus.hard, .proxyMissing,
                       "R3 Item 2C: second writer's normal heartbeat must NEVER wipe first writer's frozenHardAnomaly")
    }

    @MainActor
    func testR3Item3_normalDisappearRecordsCloseRowAndDevModeToggleReRegistersMount() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.developerModeEnabled = true
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        let field = FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }

        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        XCTAssertNotNil(model.inputMountID)

        // Part B: Toggle Developer Mode OFF -> ON on the same live keyboard MUST re-register mount & counts.
        settings.developerModeEnabled = false
        model.refreshStatus()
        settings.developerModeEnabled = true
        model.refreshStatus()
        XCTAssertNotNil(model.inputMountID, "R3 Item 3B: re-enabling dev mode must register a fresh mountID")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.mountID, model.inputMountID,
                       "R3 Item 3B: recorder snapshot must be re-mounted after dev mode OFF -> ON")

        // Verify 3x backspaceAtStart works on the re-registered mount.
        // No key of the keyboard reports this outcome since Spec 072 was withdrawn: the recorder is asked directly.
        let liveMountID = try XCTUnwrap(model.inputMountID)
        for _ in 0..<3 {
            IOSMemoryFlightRecorder.shared.recordCaretKeyOutcome(
                .backspaceAtStart, mountID: liveMountID, vcID: model.inputVCID, validity: vc.inputValidity(for: model))
        }
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.frozenSuspectedInsert?.reason,
                       .repeatedBackspaceAtStart,
                       "R3 Item 3B: 3x backspaceAtStart must still freeze after dev mode OFF -> ON")

        // Part A: Normal viewDidDisappear MUST record `.disappear` as the last visibility row so a next process sees closed normally.
        vc.beginAppearanceTransition(false, animated: false)
        vc.endAppearanceTransition()
        let entries = IOSMemoryFlightRecorder.shared.entries()
        let events = entries.map(\.event)
        XCTAssertEqual(events.last, .disappear,
                       "R3 Item 3A: normal viewDidDisappear must end with .disappear (got \(events))")
        let nextProcessEntry = IOSMemoryFlightEntry(
            time: (entries.last?.time ?? 0) + 1, pid: (entries.last?.pid ?? 0) + 1, event: .vcInit,
            snapshot: Self.fixed, liveVC: 1, totalVCInits: 1, liveModels: 0, totalDecodes: 0,
            modelLoaded: false, beamSize: 1
        )
        let nextSummary = IOSMemoryFlightSummary(entries + [nextProcessEntry])
        XCTAssertFalse(nextSummary.previousHasNoCloseRow,
                       "R3 Item 3A: next-process summary must recognize normal close")
    }

    @MainActor
    func testR3Item4_timelineDoesNotIdentifyKeysAndCrossProcessMountsKeepAtMostFive() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.developerModeEnabled = true
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        // Part A: Per-event timeline and frozen copies must NOT identify confirmKeyEnter or which key sent text.
        let field = FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }

        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        model.switchPage(.zhuyin)
        model.press(.char("j"))
        KeyboardModel.key2TextEngine.cancelPending()
        model.press(.enter, isControlTap: true, confirming: true)
        model.insertDirect("測")
        IOSMemoryFlightRecorder.shared.countInput(.proxyMissing, mountID: model.inputMountID, vcID: model.inputVCID,
                                                  validity: vc.inputValidity(for: model))
        IOSMemoryFlightRecorder.shared.flushInputPipeline()
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()

        let snap = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting
        XCTAssertGreaterThanOrEqual(snap.counts[IOSInputPipelineEvent.confirmKeyEnter.rawValue] ?? 0, 1,
                                    "aggregate confirmKeyEnter count must be kept")
        let forbiddenKinds = Set([
            "confirmKeyEnter", "confirmChipTap", "directPunctTap", "commitEmptyDraft",
            "unmarkText", "deleteBackward", "adjustTextPosition", "caretKeyOutcome",
        ])
        for event in (snap.crossMountTimeline ?? []) + (snap.frozenHardAnomaly?.events ?? []) {
            XCTAssertFalse(forbiddenKinds.contains(event.kind.rawValue),
                           "R3 Item 4: timeline/frozen must not expose key-identifying event \(event.kind.rawValue)")
        }
        let report = IOSMemoryFlightRecorder.shared.report(build: "29")
        XCTAssertFalse(report.contains("kind=confirmKeyEnter"))
        XCTAssertFalse(report.contains("src=confirmKey"))
        XCTAssertFalse(report.contains("src=directPunct"))
        XCTAssertFalse(report.contains("src=candidateChip"))
        XCTAssertTrue(report.contains("kind=sendSucceeded"), "R3 Item 4: timeline should record key-agnostic sendSucceeded")

        // Part B (Adopted suggestion): 6 different processes each mounting with mountID=1 must still cap at 5 mounts!
        var wall = 1_800_020_000
        var up: TimeInterval = 2_000
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        for procIdx in 1...6 {
            wall += 1
            up += 1
            let proc = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed },
                                               pid: 3000 + procIdx, now: { wall }, uptime: { up })
            proc.activate { (true, 2) }
            proc.setSecureInputActive(false)
            proc.configureInputPipeline(enabled: true)
            let m = try XCTUnwrap(proc.nextMountID())
            XCTAssertEqual(m, 1)
            proc.inputMounted(vcID: 1, mountID: m, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
            proc.flushInputPipeline()
            proc.drainInputWritesForTesting()
        }
        let finalReader = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }, now: { wall }, uptime: { up })
        let finalReport = finalReader.report(build: "29")
        let mountedLines = finalReport.split(separator: "\n").filter { $0.contains("kind=mounted") }
        XCTAssertEqual(mountedLines.count, 5,
                       "R3 Suggestion: 6 distinct processes mounting with mountID=1 must keep only the last 5 mounts (got \(mountedLines.count))")
    }

    // MARK: - 1.1 (29) R4 Astra Blind-Audit Regression Tests (Fail-First)

    @MainActor
    func testR4Item1_voiceDocumentReentrancyAndEngineDiagnosticsZeroHostCalls() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardModel.voiceStoreForTesting = nil
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        final class ReentrantSecureField: FakeHostField {
            var secureReads = 0
            var idReads = 0
            var flipSecureOnNextIDRead = false
            var secureAtInsert: [Bool] = []

            override var isSecureTextEntry: Bool {
                get {
                    secureReads += 1
                    return super.isSecureTextEntry
                }
                set { super.isSecureTextEntry = newValue }
            }

            override func responds(to selector: Selector!) -> Bool {
                if selector == FakeHostField.identifierSelector {
                    idReads += 1
                    if flipSecureOnNextIDRead {
                        flipSecureOnNextIDRead = false
                        super.isSecureTextEntry = true
                    }
                }
                return super.responds(to: selector)
            }

            override func insertText(_ text: String) {
                secureAtInsert.append(super.isSecureTextEntry)
                super.insertText(text)
            }
        }

        for devMode in [false, true] {
            KeyboardViewController.resetAttachedControllersForTesting()
            IOSMemoryFlightRecorder.shared.clear()
            settings.developerModeEnabled = devMode
            let store = VoiceStore(container: R2MemoryVoiceContainer())
            let result = VoiceResult(session: "S-R4-\(devMode)", text: "VOICE_AUDIT",
                                     createdAt: Date().timeIntervalSince1970)
            try store.write(result)
            KeyboardModel.voiceStoreForTesting = store

            let field = ReentrantSecureField("前文")
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            let vc = KeyboardViewController()
            vc.hostProxyForTesting = field
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            let model = try XCTUnwrap(vc.modelForLeakTest)
            model.appeared()

            // Part 1B: Engine's wired `mayRecordDiagnostics` must read cached state with 0 host proxy calls.
            field.secureReads = 0
            field.idReads = 0
            let mayRecord = try XCTUnwrap(KeyboardModel.key2TextEngine.mayRecordDiagnostics)
            XCTAssertTrue(mayRecord(), "R4 Item 1B (devMode=\(devMode)): ordinary field may record")
            XCTAssertEqual(field.secureReads, 0, "R4 Item 1B (devMode=\(devMode)): mayRecordDiagnostics must make 0 isSecureTextEntry reads")
            XCTAssertEqual(field.idReads, 0, "R4 Item 1B (devMode=\(devMode)): mayRecordDiagnostics must make 0 document identifier reads")

            // Part 1A: If the document identifier read re-entrantly switches to password field before insertText,
            // HostOutlet must reject the write and KeyboardVoice must restore result.json!
            field.flipSecureOnNextIDRead = true
            model.insertResult()
            XCTAssertEqual(field.writes, [], "R4 Item 1A (devMode=\(devMode)): voice text must not enter password field")
            XCTAssertEqual(field.secureAtInsert, [], "R4 Item 1A (devMode=\(devMode)): insertText must not run when secure")
            XCTAssertEqual(store.result, result, "R4 Item 1A (devMode=\(devMode)): rejected voice result must be restored")
            // After normal entrance observed secure field, mayRecordDiagnostics returns false with 0 host calls.
            field.secureReads = 0
            XCTAssertFalse(mayRecord(), "R4 Item 1B (devMode=\(devMode)): secure field must block diagnostics")
            XCTAssertEqual(field.secureReads, 0, "R4 Item 1B (devMode=\(devMode)): secure check in mayRecordDiagnostics must read cache only")

            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }

        // Part 1C: Unannounced switch to password field before ReturnActionKey tap must NOT increment
        // controlButtonTapCount or confirmKeyEnter in memory (counts are deferred past enter(.user)).
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        settings.developerModeEnabled = true
        let unannouncedField = ReentrantSecureField("前文")
        let unannouncedWin = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let unannouncedVC = KeyboardViewController()
        unannouncedVC.hostProxyForTesting = unannouncedField
        unannouncedWin.rootViewController = unannouncedVC
        unannouncedWin.isHidden = false
        unannouncedVC.loadViewIfNeeded()
        unannouncedVC.beginAppearanceTransition(true, animated: false)
        unannouncedVC.endAppearanceTransition()
        let unannouncedModel = try XCTUnwrap(unannouncedVC.modelForLeakTest)
        unannouncedModel.appeared()
        unannouncedModel.switchPage(.zhuyin)
        unannouncedModel.press(.char("j"))
        KeyboardModel.key2TextEngine.cancelPending()
        XCTAssertTrue(unannouncedModel.isComposing)
        let beforeControl = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[IOSInputPipelineEvent.controlButtonTapCount.rawValue, default: 0]
        let beforeConfirm = IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[IOSInputPipelineEvent.confirmKeyEnter.rawValue, default: 0]
        // Silently flip host field to password field without notifying keyboard, then tap formal Return path.
        unannouncedField.isSecureTextEntry = true
        unannouncedModel.press(.enter, isControlTap: true, confirming: true)
        XCTAssertTrue(unannouncedModel.isSecureInput)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[IOSInputPipelineEvent.controlButtonTapCount.rawValue, default: 0],
                       beforeControl, "R4 Item 1C: unannounced secure Return tap must not increment controlButtonTapCount")
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.counts[IOSInputPipelineEvent.confirmKeyEnter.rawValue, default: 0],
                       beforeConfirm, "R4 Item 1C: unannounced secure Return tap must not increment confirmKeyEnter")
        unannouncedVC.beginAppearanceTransition(false, animated: false)
        unannouncedVC.endAppearanceTransition()
        unannouncedWin.rootViewController = nil
        unannouncedWin.isHidden = true
    }

    func testR4Item2A_atomicClearRollsBackOnPartialDeleteFailure() throws {
        let (recorder, url) = try makeRecorder(enabled: true, now: { 1_800_030_000 }, uptime: { 1_000 })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 1, mountID: m1, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
        recorder.record(.shown)
        recorder.countInput(.proxyMissing, mountID: m1, vcID: 1, validity: active)
        recorder.drainInputWritesForTesting()

        let inputPath = url.appendingPathExtension("input.json")
        let clearGenPath = url.appendingPathExtension("clear_gen")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: inputPath.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: clearGenPath.path))
        let originalMem = try Data(contentsOf: url)
        let originalInput = try Data(contentsOf: inputPath)

        // Make only `input.json` undeletable (immutable flag).
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: inputPath.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: inputPath.path) }

        let settingsPage = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false })
        XCTAssertFalse(settingsPage.clear(), "R4 Item 2A: partial delete failure must return false")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path),
                      "R4 Item 2A: failed clear must roll back and keep memory flight log intact")
        XCTAssertEqual(try Data(contentsOf: url), originalMem)
        XCTAssertEqual(try Data(contentsOf: inputPath), originalInput)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clearGenPath.path),
                       "R4 Item 2A: failed clear must not advance .clear_gen")
    }

    /// The delete itself fails after the first file is already gone: that file comes back too.
    func testR4Item2A_clearRestoresAFileThatWasAlreadyDeleted() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.record(.shown)
        let originalMem = try Data(contentsOf: url)
        let blocked = url.appendingPathExtension("input.json")
        let child = blocked.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: child)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: child.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: child.path) }
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasSuffix(".lock") }.sorted()

        XCTAssertFalse(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())
        XCTAssertEqual(try Data(contentsOf: url), originalMem)
        XCTAssertEqual(try Data(contentsOf: child), Data("x".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasSuffix(".lock") }.sorted(), before,
                       "no temp name and no .clear_gen may be left")

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: child.path)
        XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: url, isEnabled: { false }).clear())
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: blocked.path))
    }

    /// MF18: the App Group folder cannot be reached. The record in memory goes, and nobody is told that it worked.
    func testMF18ClearWithoutTheFolderForgetsTheRecordAndSaysNo() {
        let recorder = IOSMemoryFlightRecorder(fileURL: nil, isEnabled: { true }, sampler: { Self.fixed })
        recorder.activate { (true, 2) }
        recorder.setSecureInputActive(false)
        recorder.configureInputPipeline(enabled: true)
        recorder.recordSendSucceeded(mountID: 1, vcID: 1, validity: nil)
        recorder.countInput(.proxyMissing, mountID: 1, vcID: 1)
        XCTAssertEqual(recorder.inputSnapshotForTesting.crossMountTimeline?.contains { $0.kind == .sendSucceeded }, true, "positive control: an event is in memory")

        XCTAssertFalse(recorder.clear(), "without the folder nobody knows whether a file is left")
        XCTAssertEqual(recorder.inputSnapshotForTesting, IOSInputPipelineSnapshot(), "the record is still in memory")
    }

    /// MF18: a file that cannot be deleted stays and the answer is no, but the record in memory goes. A folder that was
    /// never made has no file: the answer is yes.
    func testMF18ClearForgetsTheRecordAlsoWhenAFileStays() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        recorder.recordSendSucceeded(mountID: 1, vcID: 1, validity: nil)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        let input = url.appendingPathExtension("input.json"), kept = try Data(contentsOf: input)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: input.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: input.path) }

        XCTAssertFalse(recorder.clear())
        XCTAssertEqual(try Data(contentsOf: input), kept)
        XCTAssertEqual(recorder.inputSnapshotForTesting, IOSInputPipelineSnapshot(), "the record is still in memory")

        let nowhere = dir.appendingPathComponent("never-made").appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        XCTAssertTrue(IOSMemoryFlightRecorder(fileURL: nowhere, isEnabled: { false }).clear())
    }

    /// MF18: the folder is there, but the folder above it does not let anybody look inside. That is not "no folder".
    func testMF18ClearSaysNoWhenItMayNotLookForTheFolder() throws {
        let files = FileManager.default, inner = dir.appendingPathComponent("inner")
        try files.createDirectory(at: inner, withIntermediateDirectories: true)
        let url = inner.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        try Data("old\n".utf8).write(to: url)
        let recorder = IOSMemoryFlightRecorder(fileURL: url, isEnabled: { true }, sampler: { Self.fixed })
        recorder.activate { (true, 2) }
        recorder.setSecureInputActive(false)
        recorder.configureInputPipeline(enabled: true)
        recorder.recordSendSucceeded(mountID: 1, vcID: 1, validity: nil)
        XCTAssertNotEqual(recorder.inputSnapshotForTesting, IOSInputPipelineSnapshot(), "positive control: an event is in memory")
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        XCTAssertFalse(recorder.clear(), "the old file is still there")
        XCTAssertEqual(recorder.inputSnapshotForTesting, IOSInputPipelineSnapshot(), "the record is still in memory")
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        XCTAssertEqual(try Data(contentsOf: url), Data("old\n".utf8), "positive control: the file stayed")
    }

    /// MF18: a write that was queued before a clear that fails does not bring the old timeline back into memory.
    func testMF18AWriteQueuedBeforeAFailedClearBringsNothingBack() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        recorder.configureInputPipeline(enabled: true)
        recorder.recordSendSucceeded(mountID: 1, vcID: 1, validity: nil)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        let input = url.appendingPathExtension("input.json"), kept = try Data(contentsOf: input), writes = recorder.inputWriteCount
        XCTAssertEqual(try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: kept).crossMountTimeline?.isEmpty, false,
                       "positive control: an old timeline is in the file")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: input.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: input.path) }

        var cleared: Bool?
        recorder.beforeInputDiskWriteForTesting = { [weak recorder] in cleared = recorder?.clear() }
        recorder.recordSendSucceeded(mountID: 1, vcID: 1, validity: nil)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertEqual(cleared, false, "positive control: the clear ran before the write and failed")
        XCTAssertEqual(recorder.inputSnapshotForTesting, IOSInputPipelineSnapshot(), "the old timeline is in memory again")
        XCTAssertEqual(recorder.inputWriteCount, writes)
        XCTAssertEqual(try Data(contentsOf: input), kept)
    }

    /// Without a kept number a mount is not registered; once it can be kept, the next try registers it.
    func testR4Item3B_procSeqThatCannotBeKeptIsNotUsed() throws {
        let (recorder, url) = try makeRecorder(enabled: true)
        let seqPath = url.appendingPathExtension("proc_seq")
        try FileManager.default.createDirectory(at: seqPath, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: seqPath.appendingPathComponent("child"))
        func mount() throws {
            recorder.inputMounted(vcID: 1, mountID: try XCTUnwrap(recorder.nextMountID()), opaque: true, hasFullAccess: true,
                                  bridgeReady: true, rustMemoryEnabled: true)
        }
        recorder.configureInputPipeline(enabled: true)
        try mount()
        XCTAssertFalse(recorder.hasActiveMount)
        try FileManager.default.removeItem(at: seqPath)
        try mount()
        XCTAssertTrue(recorder.hasActiveMount)
        XCTAssertEqual(recorder.inputSnapshotForTesting.procSeq, 1)
        XCTAssertEqual(try String(contentsOf: seqPath, encoding: .utf8), "1\n")
    }

    @MainActor
    func testR4Item2B_sameMountClearReRegistersActiveMountForHeartbeatAndBackspaceFreeze() throws {
        _ = try requireBundledKey2TextV4()
        let settings = IOSKey2TextSettings()
        let savedDev = settings.developerModeEnabled
        let savedK2T = settings.key2textEnabled
        settings.developerModeEnabled = true
        settings.key2textEnabled = true
        KeyboardViewController.resetAttachedControllersForTesting()
        IOSMemoryFlightRecorder.shared.clear()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            settings.developerModeEnabled = savedDev
            settings.key2textEnabled = savedK2T
        }

        let field = FakeHostField("前文")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        vc.hostProxyForTesting = field
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()
        defer {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }

        let model = try XCTUnwrap(vc.modelForLeakTest)
        model.appeared()
        let firstMountID = try XCTUnwrap(model.inputMountID)
        IOSMemoryFlightRecorder.shared.countInput(.proxyMissing, mountID: firstMountID, vcID: model.inputVCID,
                                                  validity: vc.inputValidity(for: model))
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.frozenBlackboxStatus.hard, .proxyMissing)

        // Settings page clears while this exact keyboard mount stays alive.
        let settingsPage = IOSMemoryFlightRecorder(fileURL: IOSMemoryFlightRecorder.defaultFileURL, isEnabled: { false })
        XCTAssertTrue(settingsPage.clear())

        // Same live keyboard runs its 1-second timer update flow (refreshStatus + heartbeat + 3x backspaceAtStart).
        model.refreshStatus()
        let postClearMountID = try XCTUnwrap(model.inputMountID)
        XCTAssertEqual(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.mountID, postClearMountID,
                       "R4 Item 2B: live mount must re-register after cross-process clear")
        IOSMemoryFlightRecorder.shared.inputHeartbeat(mountID: postClearMountID, lagMs: 7)
        XCTAssertNotNil(IOSMemoryFlightRecorder.shared.inputSnapshotForTesting.mainThreadHeartbeatLastSec,
                        "R4 Item 2B: re-registered live mount must accept heartbeats")

        // No key of the keyboard reports this outcome since Spec 072 was withdrawn: the recorder is asked directly.
        let liveMountID = try XCTUnwrap(model.inputMountID)
        for _ in 0..<3 {
            IOSMemoryFlightRecorder.shared.recordCaretKeyOutcome(
                .backspaceAtStart, mountID: liveMountID, vcID: model.inputVCID, validity: vc.inputValidity(for: model))
        }
        IOSMemoryFlightRecorder.shared.drainInputWritesForTesting()

        XCTAssertNil(settingsPage.frozenBlackboxStatus.hard, "R4 Item 2B: old pre-clear hard anomaly must stay cleared")
        XCTAssertEqual(settingsPage.frozenBlackboxStatus.suspected, .repeatedBackspaceAtStart,
                       "R4 Item 2B: 3x backspaceAtStart on same live keyboard must still auto-freeze after clear")
    }

    func testR4Item3_noKeyTimingOrLengthConcurrentProcSeqIdleExpirySafeMaxSeqAndOldFormatTolerance() throws {
        // 3A: No confirmKeyEnter in buckets/boundaries, no len=, no millisecond up= in timeline/frozen.
        var wall = 1_800_040_000
        var up: TimeInterval = 1_000.0
        let (recorder, url) = try makeRecorder(enabled: true, now: { wall }, uptime: { up })
        recorder.configureInputPipeline(enabled: true)
        let active = IOSInputMountValidity(isActiveMount: true, controllerAlive: true, inPool: true)
        let m1 = try XCTUnwrap(recorder.nextMountID())
        recorder.inputMounted(vcID: 1, mountID: m1, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)

        wall += 1; up = 1_001.125
        recorder.countInput(.confirmKeyEnter, mountID: m1, vcID: 1, validity: active)
        recorder.recordSendSucceeded(mountID: m1, vcID: 1, validity: active)
        wall += 4; up = 1_005.250
        recorder.countInput(.confirmKeyEnter, mountID: m1, vcID: 1, validity: active)
        recorder.recordSendSucceeded(mountID: m1, vcID: 1, validity: active)
        recorder.countInput(.proxyMissing, mountID: m1, vcID: 1, validity: active)
        recorder.drainInputWritesForTesting()

        let timingReport = recorder.report(build: "29")
        XCTAssertTrue(timingReport.contains("confirmKeyEnter=2"), "aggregate confirmKeyEnter count must stay")
        XCTAssertFalse(timingReport.contains("event=confirmKeyEnter"), "R4 Item 3A: boundary must not expose confirmKeyEnter")
        for line in timingReport.split(separator: "\n") where line.hasPrefix("mountSec=") {
            XCTAssertFalse(line.contains("confirmKeyEnter="), "R4 Item 3A: 1-sec bucket must not expose confirmKeyEnter")
        }
        XCTAssertFalse(timingReport.contains("len="), "R4 Item 3A: report must not expose per-send UTF-16 len=")
        XCTAssertFalse(timingReport.contains("up=1001125ms"), "R4 Item 3A: report must not expose millisecond timing")
        XCTAssertFalse(timingReport.contains("up=1005250ms"), "R4 Item 3A: report must not expose millisecond timing")

        // 3C: Advancing both clocks 120s and flushing/reading must clear stale timeline to empty (not retain old array).
        wall += 120; up += 120
        recorder.configureInputPipeline(enabled: true)
        recorder.inputHeartbeat(mountID: m1, lagMs: 3)
        recorder.flushInputPipeline()
        recorder.drainInputWritesForTesting()
        XCTAssertTrue((recorder.inputSnapshotForTesting.crossMountTimeline ?? []).isEmpty,
                      "R4 Item 3C: expired timeline (>60s) must clear to empty on flush")
        let idleReport = recorder.report(build: "29")
        XCTAssertTrue(idleReport.contains("--- Cross-Mount Timeline (60s / 5 mounts / max 80)\nnone"),
                      "R4 Item 3C: report must show empty timeline after 120s idle")

        // 3B: 6 concurrent processes enabled BEFORE any mounts/writes must each get a unique persisted procSeq and cap at 5 mounts.
        let concDir = dir.appendingPathComponent("conc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: concDir, withIntermediateDirectories: true)
        let concURL = concDir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        var cWall = 1_800_050_000
        var cUp: TimeInterval = 2_000
        var procs: [IOSMemoryFlightRecorder] = []
        for idx in 1...6 {
            let p = IOSMemoryFlightRecorder(fileURL: concURL, isEnabled: { true }, sampler: { Self.fixed },
                                            pid: 5000 + idx, now: { cWall }, uptime: { cUp })
            p.activate { (true, 2) }
            p.setSecureInputActive(false)
            p.configureInputPipeline(enabled: true)
            procs.append(p)
        }
        XCTAssertEqual(procs.map(\.inputSnapshotForTesting.procSeq), [1, 2, 3, 4, 5, 6],
                       "R4 Item 3B: each process keeps its own number before anything else is written")
        for p in procs {
            cWall += 1; cUp += 1
            let m = try XCTUnwrap(p.nextMountID())
            XCTAssertEqual(m, 1)
            p.inputMounted(vcID: 1, mountID: m, opaque: true, hasFullAccess: true, bridgeReady: true, rustMemoryEnabled: true)
            p.flushInputPipeline()
            p.drainInputWritesForTesting()
        }
        let concReader = IOSMemoryFlightRecorder(fileURL: concURL, isEnabled: { false },
                                                 now: { cWall }, uptime: { cUp })
        let concReport = concReader.report(build: "29")
        let mountedLines = concReport.split(separator: "\n").filter { $0.contains("kind=mounted") }
        XCTAssertEqual(mountedLines.count, 5,
                       "R4 Item 3B: 6 concurrently enabled processes must get distinct procSeq and cap at 5 mounts (got \(mountedLines.count))")

        // 3D: Int.max procSeq in corrupt snapshot must be rejected by sanitized() so incrementing never overflows.
        var corruptSnap = IOSInputPipelineSnapshot()
        corruptSnap.procSeq = Int.max
        let encodedCorrupt = try JSONEncoder().encode(corruptSnap)
        let decodedCorrupt = try JSONDecoder().decode(IOSInputPipelineSnapshot.self, from: encodedCorrupt).sanitized()
        XCTAssertNil(decodedCorrupt.procSeq, "R4 Item 3D: sanitized() must reject out-of-range Int.max procSeq")
        let seqDir = dir.appendingPathComponent("maxseq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: seqDir, withIntermediateDirectories: true)
        let seqURL = seqDir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        try encodedCorrupt.write(to: seqURL.appendingPathExtension("input.json"))
        let safeProc = IOSMemoryFlightRecorder(fileURL: seqURL, isEnabled: { true }, sampler: { Self.fixed },
                                               pid: 6001, now: { cWall }, uptime: { cUp })
        safeProc.activate { (true, 2) }
        safeProc.setSecureInputActive(false)
        safeProc.configureInputPipeline(enabled: true)
        XCTAssertEqual(safeProc.inputSnapshotForTesting.procSeq, 1,
                       "R4 Item 3D: corrupt Int.max procSeq must safely rebuild to 1 without overflow")

        // 3E (Adopted suggestion): Old format-4 snapshot with removed event kind ("insert") must still decode
        // and preserve valid counts instead of failing the whole snapshot.
        let oldInputDir = dir.appendingPathComponent("oldfmt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: oldInputDir, withIntermediateDirectories: true)
        let oldURL = oldInputDir.appendingPathComponent(IOSMemoryFlightRecorder.fileName)
        let oldJSON = """
        {"snapshotVersion":4,"mountSeq":1,"mountID":1,"mountCount":1,"vcID":1,"pid":42,
        "snapshotTimestamp":\(cWall),"mountState":"mounted","background":"opaque-e",
        "width":402,"height":173,"keyLayoutCount":41,"hasFullAccess":true,"bridgeReady":true,
        "rustMemoryEnabled":true,"counts":{"hostInsertCount":1},"hapticMaxMs":0,
        "bridgePressMaxMs":0,"preloadLastOutcome":"none",
        "crossMountTimeline":[{"wallClockSec":\(cWall),"uptimeMs":1000,"vcID":1,"mountID":1,"kind":"insert","isActiveMount":true}]}
        """
        try Data(oldJSON.utf8).write(to: oldURL.appendingPathExtension("input.json"))
        let oldReader = IOSMemoryFlightRecorder(fileURL: oldURL, isEnabled: { false },
                                                now: { cWall }, uptime: { cUp })
        let oldReport = oldReader.report(build: "29")
        XCTAssertTrue(oldReport.contains("--- Input Pipeline Diagnostics"),
                      "R4 Item 3E: legacy snapshot with removed timeline kind must still decode")
        XCTAssertTrue(oldReport.contains("hostInsertCount=1"),
                      "R4 Item 3E: valid aggregate counts must be preserved when skipping removed event kinds")
    }
}
