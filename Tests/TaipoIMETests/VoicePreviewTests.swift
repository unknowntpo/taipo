import Foundation
import Testing
@testable import TaipoIME

// Spec 031: voice live preview. VoiceSession with a fake clock, a recorder whose samples are their
// own indices, and a preview recognizer whose inferences the test finishes by hand.

/// Samples are 0, 1, 2, …, so a snapshot shows exactly which part of the recording it holds.
final class ClockRecorder: VoiceRecorder {
    let clock: () -> Double
    /// When set, the recording holds exactly this many samples, whatever the clock says.
    var fixedCount: Int?
    private var startedAt: Double?
    private(set) var snapshots = 0

    init(clock: @escaping () -> Double) { self.clock = clock }

    var count: Int {
        guard let startedAt else { return 0 }
        return fixedCount ?? Int(((clock() - startedAt) * 16_000).rounded())
    }

    func start() throws { startedAt = clock() }
    func stop() -> [Float] {
        defer { startedAt = nil }
        return (0..<count).map(Float.init)
    }
    func cancel() { startedAt = nil }
    func snapshot(maxSamples: Int) -> [Float] {
        snapshots += 1
        let n = count
        return (max(0, n - maxSamples)..<n).map(Float.init)
    }
}

/// A preview recognizer whose preview and final inferences can be held and finished by the test.
final class FakePreviewer: VoicePreviewRecognizer, @unchecked Sendable {
    enum Mode { case text(String), hold, fail, inactive, skipped }

    private let lock = NSLock()
    private var mode: Mode
    private var inputs: [[Float]] = []
    private var finalInputList: [[Float]] = []
    private var held: [CheckedContinuation<VoicePreviewOutcome, Error>] = []
    private var finalText: String
    private var holdsFinal = false
    private var heldFinal: CheckedContinuation<String, Error>?

    init(_ mode: Mode, final: String = "乙") {
        self.mode = mode
        self.finalText = final
    }

    var previewInputs: [[Float]] { lock.withLock { inputs } }
    var previewCalls: Int { lock.withLock { inputs.count } }
    var finalInputs: [[Float]] { lock.withLock { finalInputList } }
    var heldCount: Int { lock.withLock { held.count } }

    func setMode(_ mode: Mode) { lock.withLock { self.mode = mode } }
    func holdFinal() { lock.withLock { holdsFinal = true } }

    func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        let mode = lock.withLock { self.mode }
        if case .hold = mode {
            return try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    inputs.append(samples)
                    held.append(continuation)
                }
            }
        }
        lock.withLock { inputs.append(samples) }
        switch mode {
        case let .text(text): return .text(text)
        case .fail: throw FakeError()
        case .inactive: return .inactive
        case .skipped: return .skipped
        case .hold: fatalError("handled above")
        }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        let hold = lock.withLock {
            finalInputList.append(samples)
            return holdsFinal
        }
        guard hold else { return lock.withLock { finalText } }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { heldFinal = continuation }
        }
    }

    /// Finishes the oldest held preview.
    func finish(_ outcome: VoicePreviewOutcome) {
        let c = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        c?.resume(returning: outcome)
    }

    func failHeld() {
        let c = lock.withLock { held.isEmpty ? nil : held.removeFirst() }
        c?.resume(throwing: FakeError())
    }

    /// Finishes the held final; waits (at most `timeout` s of real time) until the final has reached
    /// the recognizer, so a broken session fails the test instead of hanging it.
    func finishFinal(timeout: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = Date().addingTimeInterval(timeout)
        while lock.withLock({ heldFinal == nil }) {
            guard Date() < deadline else {
                Issue.record("finishFinal: the final never reached the recognizer within \(timeout) s", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let (c, text) = lock.withLock { () -> (CheckedContinuation<String, Error>?, String) in
            defer { heldFinal = nil }
            return (heldFinal, finalText)
        }
        c?.resume(returning: text)
    }

    /// Returns true once `count` preview calls have reached the recognizer. After `timeout` s of real
    /// time it records an issue naming the shortfall and returns false, so a hang becomes a failure.
    @discardableResult
    func waitForCalls(_ count: Int, timeout: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let seen = lock.withLock { inputs.count }
            if seen >= count { return true }
            guard Date() < deadline else {
                Issue.record("waitForCalls(\(count)): only \(seen) preview calls reached the recognizer within \(timeout) s", sourceLocation: sourceLocation)
                return false
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

@MainActor
struct PreviewRig {
    let scheduler = FakeScheduler()
    let recorder: ClockRecorder
    let previewer: FakePreviewer
    let host = FakeHost()
    let session: VoiceSession
    let summaries = Box<[VoicePreviewSummary]>([])
    let reports = Box<[VoiceReport]>([])

    final class Box<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    init(_ mode: FakePreviewer.Mode = .text("甲"), final: String = "乙") {
        let scheduler = scheduler
        recorder = ClockRecorder(clock: { MainActor.assumeIsolated { scheduler.now } })
        previewer = FakePreviewer(mode, final: final)
        session = VoiceSession(recorder: recorder, recognizer: previewer, isAvailable: { true },
                               schedule: { scheduler.schedule($0, $1) }, now: { scheduler.now })
        session.host = host
        let summaries = summaries, reports = reports
        session.onPreviewSummary = { summaries.value.append($0) }
        session.onReport = { reports.value.append($0) }
    }

    /// Waits (at most 5 s of real time) until the session has applied the finished preview, so a broken
    /// skip rule fails the test instead of hanging it.
    func waitWhilePreviewInFlight() async {
        let deadline = Date().addingTimeInterval(5)
        while session.isPreviewInFlight, Date() < deadline { await Task.yield() }
    }

    /// A lone tap: hands-free recording starts now (W20).
    func startHandsFree() {
        session.handle(.triggerDown)
        session.handle(.triggerUp)
    }

    /// The second tap: stops and recognizes (W21).
    func stopHandsFree() {
        session.handle(.triggerDown)
        session.handle(.triggerUp)
    }

    /// Advances in 1 ms steps. Each preview the session launches is awaited until it reaches the
    /// recognizer; with `settle`, also until its result is applied (for recognizers that answer at once).
    func run(_ seconds: Double, settle: Bool = true) async {
        // 1 µs past the end, so a tick due at k × I (k × 0.4 is not exact in binary) falls inside.
        let end = scheduler.now + seconds + 1e-6
        var seen = session.previewLaunches
        while scheduler.now < end - 1e-9 {
            scheduler.advance(min(0.001, end - scheduler.now))
            if session.previewLaunches > seen {
                seen = session.previewLaunches
                // Stop at the first preview that never arrives instead of waiting at every later tick.
                guard await previewer.waitForCalls(seen) else { return }
                if settle { await session.settlePreview() }
            }
        }
    }
}

func previewCase(_ name: String) throws -> [[String: Any]] {
    let url = try #require(Bundle.module.url(forResource: "voice-preview-cases", withExtension: "json", subdirectory: "Cases"))
    let rows = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]] ?? []
    return rows.filter { $0["kind"] as? String == name }
}

struct PreviewCase: Sendable, CustomTestStringConvertible {
    let id: String, name: String
    let numbers: [String: Double]
    let strings: [String: String]
    let flags: [String: Bool]
    var testDescription: String { "\(id) \(name)" }

    static func load(_ kind: String) -> [PreviewCase] {
        ((try? previewCase(kind)) ?? []).map { row in
            PreviewCase(id: row["id"] as? String ?? "?", name: row["name"] as? String ?? "?",
                        numbers: row.compactMapValues { ($0 as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue } },
                        strings: row.compactMapValues { $0 as? String },
                        flags: row.compactMapValues { ($0 as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil } })
        }
    }
}

@Test("Spec 031 case file: every row kind has rows", .timeLimit(.minutes(1)))
func previewCaseFileLoads() {
    for kind in ["tick", "delay", "window", "display"] { #expect(!PreviewCase.load(kind).isEmpty, "\(kind)") }
}

// MARK: - J2 schedule

@Test("J2: the first preview tick fires I after recording starts, not 1 ms before", .timeLimit(.minutes(1)), arguments: PreviewCase.load("tick"))
@MainActor func previewFirstTick(_ row: PreviewCase) async {
    let rig = PreviewRig()
    rig.startHandsFree()
    #expect(rig.session.state == .recording)
    await rig.run(row.numbers["advance"]!)
    #expect(rig.previewer.previewCalls == Int(row.numbers["expectPreviews"]!))
}

@Test("J2: holding right Shift: ticks start I after recording begins (0.3 s), every I", .timeLimit(.minutes(1)))
@MainActor func previewTicksWhileHolding() async {
    let rig = PreviewRig()
    rig.session.handle(.triggerDown)
    await rig.run(0.3 + 0.399)
    #expect(rig.previewer.previewCalls == 0)
    await rig.run(0.002)
    #expect(rig.previewer.previewCalls == 1)
    await rig.run(0.4)
    #expect(rig.previewer.previewCalls == 2)
}

enum Stop: String, CaseIterable, Sendable { case release, escape, cancelButton, otherKey, focusLost, cap }

@Test("J2: no tick after release, Esc, ✕, another key, focus loss or the 60 s cap", .timeLimit(.minutes(1)), arguments: Stop.allCases)
@MainActor func noTickAfterStop(_ stop: Stop) async {
    let rig = PreviewRig()
    rig.startHandsFree()
    await rig.run(1.0)
    #expect(rig.previewer.previewCalls == 2, "positive control: ticks run while recording")
    switch stop {
    case .release: rig.stopHandsFree()
    case .escape: rig.session.handle(.escape)
    case .cancelButton, .focusLost: rig.session.cancel()
    case .otherKey: rig.session.handle(.otherKey)
    case .cap: await rig.run(59.0)
    }
    await rig.session.settle()
    let calls = rig.previewer.previewCalls
    #expect(rig.session.state != .recording)
    await rig.run(3.0)
    #expect(rig.previewer.previewCalls == calls)
}

// MARK: - J3 at most one in flight

@Test("J3: a preview slower than I skips the ticks it overlaps, without catching up; a faster one runs every tick",
      .timeLimit(.minutes(1)), arguments: PreviewCase.load("delay"))
@MainActor func atMostOneInFlight(_ row: PreviewCase) async {
    let rig = PreviewRig(.hold)
    let delay = row.numbers["delay"]!
    rig.startHandsFree()
    var due: [Double] = []
    var callTimes: [Double] = []
    var seen = 0
    let end = row.numbers["duration"]! + 1e-6
    while rig.scheduler.now < end {
        rig.scheduler.advance(0.001)
        if rig.session.previewLaunches > seen {
            seen = rig.session.previewLaunches
            guard await rig.previewer.waitForCalls(seen) else { break }
            callTimes.append(rig.scheduler.now)
            due.append(rig.scheduler.now + delay)
        }
        if let first = due.first, rig.scheduler.now >= first - 1e-9 {
            due.removeFirst()
            rig.previewer.finish(.text("甲"))
            await rig.waitWhilePreviewInFlight()
        }
    }
    #expect(rig.previewer.previewCalls == Int(row.numbers["expectPreviews"]!), "calls at \(callTimes)")
    while rig.previewer.heldCount > 0 { rig.previewer.finish(.text("甲")) }
    await rig.waitWhilePreviewInFlight()
    rig.stopHandsFree()
    await rig.session.settle()
    #expect(rig.summaries.value.last?.skips == Int(row.numbers["expectSkips"]!))
    if delay > VoiceSession.previewInterval {
        // No catch-up: each later call lands on a tick (k × I), not when the slow one finished.
        for t in callTimes { #expect(abs(t / 0.4 - (t / 0.4).rounded()) < 0.01, "call at \(t)") }
    }
}

// MARK: - J4 tail window

@Test("J4: the preview takes the whole snapshot up to W seconds and only the last W seconds beyond", .timeLimit(.minutes(1)),
      arguments: PreviewCase.load("window"))
@MainActor func tailWindow(_ row: PreviewCase) async throws {
    let rig = PreviewRig(.text("這個"))
    rig.recorder.fixedCount = Int(row.numbers["snapshotSamples"]!)
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4)
    let input = try #require(rig.previewer.previewInputs.last)
    #expect(input.count == Int(row.numbers["expectInputSamples"]!))
    #expect(input.first == Float(row.numbers["expectFirstSample"]!))
    #expect(input.last == Float(Int(row.numbers["snapshotSamples"]!) - 1))
    let shown = rig.host.texts.last ?? ""
    #expect(shown.hasPrefix("…") == row.flags["expectEllipsis"]!, "shown \(shown)")
    rig.stopHandsFree()
    await rig.session.settle()
    #expect(rig.previewer.finalInputs.last?.count == Int(row.numbers["snapshotSamples"]!), "the final takes the whole recording")
}

// MARK: - J5 display

@Test("J5: preview text goes through FillerFilter.clean; empty text leaves the plain waveform", .timeLimit(.minutes(1)),
      arguments: PreviewCase.load("display"))
@MainActor func previewDisplay(_ row: PreviewCase) async {
    let rig = PreviewRig(.text(row.strings["previewText"]!))
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4)
    #expect(rig.previewer.previewCalls == 1)
    #expect(rig.host.bar.isListening(bands(0.15)))
    guard case let .listening(_, text) = rig.host.bar else { Issue.record("not listening"); return }
    #expect(text == row.strings["expectShown"]!)
}

@Test("J5: the waveform keeps updating while preview text is shown, and the text stays", .timeLimit(.minutes(1)))
@MainActor func waveformUpdatesWithText() async {
    let rig = PreviewRig(.text("這個 API"))
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4)
    let count = rig.host.levels.count
    rig.session.updateLevels(bands(1))
    #expect(rig.host.levels.count == count + 1)
    guard case let .listening(levels, text) = rig.host.bar else { Issue.record("not listening"); return }
    #expect(text == "這個 API")
    #expect(levels != rig.host.levels[count - 1], "the levels moved")
}

@Test("J5: a too-wide line keeps its end and starts with …; a line that fits is unchanged", .timeLimit(.minutes(1)))
func previewLineFit() {
    let measure: (String) -> Double = { Double($0.count) * 10 }
    #expect(VoicePreviewLine.fit("abc", maxWidth: 50, measure: measure) == "abc")
    #expect(VoicePreviewLine.fit("abcde", maxWidth: 50, measure: measure) == "abcde", "exactly the width fits")
    #expect(VoicePreviewLine.fit("abcdef", maxWidth: 50, measure: measure) == "…cdef")
    #expect(VoicePreviewLine.fit("…abcdefghij", maxWidth: 50, measure: measure) == "…ghij", "one ellipsis only")
    #expect(VoicePreviewLine.fit("", maxWidth: 50, measure: measure) == "")
}

@Test("J5: within one recording the bar never shrinks and never exceeds 560 pt; reset starts over", .timeLimit(.minutes(1)))
func barWidthNeverShrinks() {
    var width = VoiceBarWidth()
    #expect(width.width(needed: 200) == 200)
    #expect(width.width(needed: 150) == 200, "shorter text keeps the width")
    #expect(width.width(needed: 300) == 300)
    #expect(width.width(needed: 700) == 560)
    #expect(width.width(needed: 100) == 560)
    width.reset()
    #expect(width.width(needed: 150) == 150)
}

// MARK: - J6 display only

@Test("J6: preview 甲 is only shown; nothing is inserted while recording; the final 乙 is inserted", .timeLimit(.minutes(1)))
@MainActor func previewIsNeverInserted() async {
    let rig = PreviewRig(.text("甲"), final: "乙")
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(2.0)
    #expect(rig.previewer.previewCalls == 5)
    #expect(rig.host.texts.contains("甲"), "positive control: the preview was shown")
    #expect(rig.host.inserted.isEmpty)
    #expect(rig.host.log.allSatisfy { $0 == "commit" || $0.hasPrefix("bar:") }, "\(rig.host.log)")
    #expect(rig.host.log.filter { $0 == "commit" }.count == 1, "only the commit at recording start")
    rig.stopHandsFree()
    await rig.session.settle()
    #expect(rig.host.inserted == ["乙"])
}

// MARK: - J9 / J10 stale results

@Test("J9: a preview that returns after the release is dropped; the bar stays recognizing", .timeLimit(.minutes(1)))
@MainActor func latePreviewAfterRelease() async {
    let rig = PreviewRig(.hold)
    rig.previewer.holdFinal()
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4, settle: false)
    #expect(rig.previewer.heldCount == 1)
    rig.stopHandsFree()
    #expect(rig.host.bar == .recognizing)
    rig.previewer.finish(.text("甲"))
    await rig.session.settlePreview()
    #expect(rig.host.bar == .recognizing)
    #expect(!rig.host.texts.contains("甲"))
    await rig.previewer.finishFinal()
    await rig.session.settle()
    #expect(rig.host.inserted == ["乙"])
}

@Test("J9: positive control: a preview that returns while recording updates the bar", .timeLimit(.minutes(1)))
@MainActor func previewWhileRecordingUpdates() async {
    let rig = PreviewRig(.hold)
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4, settle: false)
    rig.previewer.finish(.text("甲"))
    await rig.session.settlePreview()
    #expect(rig.host.texts.last == "甲")
}

enum CancelPath: String, CaseIterable, Sendable { case escape, cancelButton, otherKey, focusLost }

@Test("J10: after Esc, ✕, another key or focus loss, a returning preview never shows the bar", .timeLimit(.minutes(1)), arguments: CancelPath.allCases)
@MainActor func latePreviewAfterCancel(_ path: CancelPath) async {
    let rig = PreviewRig(.hold)
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4, settle: false)
    #expect(rig.previewer.heldCount == 1, "positive control: a preview is in flight")
    switch path {
    case .escape: rig.session.handle(.escape)
    case .otherKey: rig.session.handle(.otherKey)
    case .cancelButton, .focusLost: rig.session.cancel()
    }
    #expect(rig.host.bar == .hidden)
    let logged = rig.host.log.count
    rig.previewer.finish(.text("甲"))
    await rig.session.settlePreview()
    #expect(rig.host.log.count == logged, "no showVoiceBar after the cancel: \(rig.host.log)")
    #expect(rig.host.bar == .hidden)
    #expect(rig.host.inserted.isEmpty)
}

// MARK: - J11 preview failure

@Test("J11: a failing preview shows no error, keeps the last preview text, and the schedule continues", .timeLimit(.minutes(1)))
@MainActor func previewFailureKeepsText() async {
    let rig = PreviewRig(.text("甲"))
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4)
    #expect(rig.host.texts.last == "甲")
    rig.previewer.setMode(.fail)
    await rig.run(0.4)
    #expect(rig.previewer.previewCalls == 2)
    #expect(!rig.host.showsError)
    #expect(rig.host.texts.last == "甲")
    rig.session.updateLevels(bands(0.6))
    #expect(rig.host.texts.last == "甲", "the next level update still carries the old text")
    await rig.run(0.4)
    #expect(rig.previewer.previewCalls == 3, "the schedule continues after the error")
    rig.stopHandsFree()
    await rig.session.settle()
    #expect(rig.host.inserted == ["乙"])
    #expect(rig.summaries.value.last?.errors == 2)
}

// MARK: - J14 60 s cap

@Test("J14: hands-free to the 60 s cap: the final gets all 60 s, the last preview only W seconds", .timeLimit(.minutes(1)))
@MainActor func sixtySecondCapUsesTailWindow() async throws {
    let rig = PreviewRig(.text("甲"))
    rig.startHandsFree()
    await rig.run(60.5)
    await rig.session.settle()
    let final = try #require(rig.previewer.finalInputs.last)
    #expect(final.count == 60 * 16_000)
    let last = try #require(rig.previewer.previewInputs.last)
    #expect(last.count == 8 * 16_000)
    #expect(last.last.map { Int($0) } ?? 0 >= 59 * 16_000, "the window is the tail, not the start")
    #expect(rig.host.inserted == ["乙"])
}

// MARK: - J15 next recording

@Test("J15: the second recording does not show the first recording's preview text", .timeLimit(.minutes(1)))
@MainActor func secondRecordingStartsClean() async {
    let rig = PreviewRig(.text("甲"))
    rig.startHandsFree()
    rig.session.updateLevels(bands(0.5))
    await rig.run(0.4)
    #expect(rig.host.texts.last == "甲")
    rig.stopHandsFree()
    await rig.session.settle()
    rig.previewer.setMode(.hold)
    rig.startHandsFree()
    #expect(rig.host.bar == .arming)
    rig.session.updateLevels(bands(0.5))
    #expect(rig.host.texts.last == "", "the first level update of recording 2 has no text")
    rig.session.cancel()
    rig.previewer.finish(.text("x"))
    await rig.session.settlePreview()
}

// MARK: - J16 recorder snapshot

@Test("J16: snapshots do not change what take() returns; after clear the snapshot is empty", .timeLimit(.minutes(1)))
func sampleBufferSnapshot() {
    var plain = VoiceSampleBuffer(capacity: 100)
    var probed = VoiceSampleBuffer(capacity: 100)
    for chunk in stride(from: 0, to: 120, by: 10) {
        let frames = (chunk..<chunk + 10).map(Float.init)
        plain.append(frames)
        probed.append(frames)
        let snap = probed.snapshot(maxSamples: 15)
        #expect(snap == Array(probed.samples.suffix(15)))
    }
    #expect(probed.snapshot(maxSamples: 1000).count == 100, "a large request returns everything")
    #expect(probed.snapshot(maxSamples: 3) == [97, 98, 99])
    #expect(probed.take() == plain.take())
    #expect(probed.snapshot(maxSamples: 10).isEmpty, "take() empties the store")
    probed.append([1, 2, 3])
    probed.clear()
    #expect(probed.snapshot(maxSamples: 10).isEmpty)
}

@Test("J16: MutingRecorder passes snapshots through from the microphone recorder", .timeLimit(.minutes(1)))
func mutingRecorderSnapshot() throws {
    let inner = ProbeRecorder()
    inner.samples = [0.1, 0.2, 0.3, 0.4]
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    let recorder = MutingRecorder(wrapping: inner, device: FakeOutputDevice(), defaults: defaults)
    try recorder.start()
    #expect(recorder.snapshot(maxSamples: 2) == [0.3, 0.4])
    #expect(recorder.snapshot(maxSamples: 10) == [0.1, 0.2, 0.3, 0.4])
    #expect(recorder.stop() == [0.1, 0.2, 0.3, 0.4])
}

// MARK: - J21 summary

@Test("J21: one preview_summary per recording with counters only; VoiceReport keeps the final text, never the preview", .timeLimit(.minutes(1)))
@MainActor func previewSummaryPerRecording() async throws {
    let rig = PreviewRig(.text("甲"), final: "乙")
    rig.startHandsFree()
    await rig.run(1.0)
    rig.stopHandsFree()
    await rig.session.settle()
    #expect(rig.summaries.value.count == 1)
    let summary = try #require(rig.summaries.value.first)
    #expect(summary.runs == 2)
    #expect(summary.skips == 0)
    #expect(summary.errors == 0)
    #expect(abs(summary.maxWindowSeconds - 0.8) < 1e-6)
    #expect(rig.reports.value.map(\.text) == ["乙"], "positive control: VoiceReport.text is the final text")

    rig.startHandsFree()
    await rig.run(0.5)
    rig.session.cancel()
    #expect(rig.summaries.value.count == 2, "a cancelled recording also writes one summary")
    #expect(rig.reports.value.count == 1)

    let line = VoicePrivacyLog.previewSummary(backend: .senseVoice, summary)
    #expect(line == "voice backend=sensevoice-int8 event=preview_summary runs=2 skips=0 p50_ms=0.0 max_ms=0.0 max_window_s=0.80 errors=0")
    let keys = line.split(separator: " ").dropFirst().map { $0.split(separator: "=")[0] }
    #expect(keys == ["backend", "event", "runs", "skips", "p50_ms", "max_ms", "max_window_s", "errors"])
    #expect(!line.contains("甲") && !line.contains("乙") && !line.contains("/Users/"))
}

@Test("J21: summary p50 and max come from the preview elapsed times", .timeLimit(.minutes(1)))
func previewSummaryStatistics() {
    var summary = VoicePreviewSummary()
    summary.elapsedMs = [40, 10, 30, 20]
    #expect(summary.p50Ms == 20)
    #expect(summary.maxMs == 40)
    summary.elapsedMs = [5, 1, 9]
    #expect(summary.p50Ms == 5)
}
