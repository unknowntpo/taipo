import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice

// Spec 031: preview admission in VoiceRecognizerRouter, and the whole preview flow through
// VoiceSession + router with engines that only turn samples into text (no sherpa-onnx types).

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ item: String) { lock.withLock { items.append(item) } }
    var all: [String] { lock.withLock { items } }
    func clear() { lock.withLock { items.removeAll() } }
}

/// An engine that implements only load / unload / samples → text. Each call can be held until the
/// test releases it. `otherLoaded` lets the Z2 order check see the other backend.
private final class LatchEngine: ManagedSpeechRecognizer, @unchecked Sendable {
    let name: String
    let log: EventLog
    var otherLoaded: @Sendable () -> Bool = { false }
    private let lock = NSLock()
    private var loadedFlag = false
    private var holds = false
    private var failsPreview = false
    private var entered = 0
    private var previews = 0
    private var finals = 0
    private var held: [CheckedContinuation<Void, Never>] = []

    init(_ name: String, log: EventLog) {
        self.name = name
        self.log = log
    }

    var isLoaded: Bool { lock.withLock { loadedFlag } }
    var previewCalls: Int { lock.withLock { previews } }
    var finalCalls: Int { lock.withLock { finals } }
    func setHold(_ value: Bool) { lock.withLock { holds = value } }
    func setFailPreview(_ value: Bool) { lock.withLock { failsPreview = value } }

    func load() async throws {
        log.append("\(name).load(other=\(otherLoaded()))")
        lock.withLock { loadedFlag = true }
    }

    func unload() {
        let was = lock.withLock { () -> Bool in
            defer { loadedFlag = false }
            return loadedFlag
        }
        if was { log.append("\(name).unload") }
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        log.append("\(name).final(other=\(otherLoaded()))")
        lock.withLock { finals += 1 }
        try await enter()
        return "\(name)-final"
    }

    func previewTranscribe(_ samples: [Float]) async throws -> String {
        log.append("\(name).preview(other=\(otherLoaded()))")
        let fails = lock.withLock { () -> Bool in
            previews += 1
            return failsPreview
        }
        try await enter()
        if fails { throw SenseVoiceFailure.loadFailed("preview") }
        return "\(name)-preview"
    }

    private func enter() async throws {
        let hold = lock.withLock { () -> Bool in
            loadedFlag = true
            entered += 1
            return holds
        }
        if hold { await withCheckedContinuation { c in lock.withLock { held.append(c) } } }
    }

    /// Releases the oldest held call; waits (at most `timeout` s of real time) until one is held.
    func releaseHeld(timeout: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = Date().addingTimeInterval(timeout)
        while lock.withLock({ held.isEmpty }) {
            guard Date() < deadline else {
                Issue.record("releaseHeld: no call was held within \(timeout) s", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        let c = lock.withLock { held.removeFirst() }
        c.resume()
    }

    /// Releases every call held right now (a final that wrongly bypassed the gate, for example).
    func releaseAllHeld() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            defer { held.removeAll() }
            return held
        }
        for c in all { c.resume() }
    }

    /// True once `count` calls have entered the engine. After `timeout` s of real time it records an
    /// issue and returns false, so a missing call fails the test instead of hanging the run.
    @discardableResult
    func waitForEntered(_ count: Int, timeout: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let n = lock.withLock { entered }
            if n >= count { return true }
            guard Date() < deadline else {
                Issue.record("waitForEntered(\(count)): only \(n) calls entered within \(timeout) s", sourceLocation: sourceLocation)
                return false
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// The most engine-neutral recognizer possible: only `transcribe`; preview uses the protocol default.
private final class PlainEngine: ManagedSpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var callCount: Int { lock.withLock { calls } }
    func load() async throws {}
    func unload() {}
    func transcribe(_ samples: [Float]) async throws -> String {
        lock.withLock { calls += 1 }
        return "plain \(samples.count)"
    }
}

private final class Holder<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
    func swap(_ v: T) -> T { lock.withLock { defer { value = v }; return value } }
}

/// Runs `op`, but returns nil if it has not finished within `seconds` of real time, so a preview
/// that wrongly waits in the FIFO fails the test instead of hanging it.
private func within<T: Sendable>(_ seconds: Double, _ op: @escaping @Sendable () async throws -> T) async -> T? {
    let done = Holder(false)
    return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
        let finish: @Sendable (T?) -> Void = { value in
            let first = done.swap(true) == false
            if first { continuation.resume(returning: value) }
        }
        Task { finish(try? await op()) }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            finish(nil)
        }
    }
}

/// Polls `condition` until it holds or `seconds` of real time pass; false on timeout.
private func waitUntil(_ seconds: Double, _ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        await Task.yield()
    }
    return await condition()
}

@MainActor
private final class PreviewScheduler {
    private(set) var now = 0.0
    private var items: [(due: Double, seq: Int, work: @MainActor () -> Void)] = []
    private var seq = 0

    func schedule(_ delay: Double, _ work: @escaping @MainActor () -> Void) {
        seq += 1
        items.append((now + delay, seq, work))
    }

    func advance(_ seconds: Double) {
        let end = now + seconds
        while let next = items.filter({ $0.due <= end }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) {
            items.removeAll { $0.seq == next.seq }
            now = next.due
            next.work()
        }
        now = end
    }
}

private final class ConstantRecorder: VoiceRecorder {
    var samples: [Float] = Array(repeating: 0.1, count: 16_000)
    private var running = false
    func start() throws { running = true }
    func stop() -> [Float] { running = false; return samples }
    func cancel() { running = false }
    func snapshot(maxSamples: Int) -> [Float] { running ? Array(samples.suffix(maxSamples)) : [] }
}

@MainActor
private final class LogHost: VoiceHost {
    private(set) var log: [String] = []
    private(set) var bar = VoiceBar.hidden
    private(set) var texts: [String] = []
    var inserted: [String] { log.filter { $0.hasPrefix("insert:") }.map { String($0.dropFirst(7)) } }
    var errorText: String? { if case let .error(t) = bar { t } else { nil } }

    func commitComposition() { log.append("commit") }
    func showVoiceBar(_ bar: VoiceBar) {
        let name: String
        switch bar {
        case .hidden: name = "hidden"
        case .arming: name = "arming"
        case let .listening(_, text):
            texts.append(text)
            if case .listening = self.bar { self.bar = bar; return }
            name = "listening"
        case .recognizing: name = "recognizing"
        case .error: name = "error"
        }
        self.bar = bar
        log.append("bar:\(name)")
    }
    func insertVoiceText(_ text: String) { log.append("insert:\(text)") }
}

@MainActor
private struct RouterRig {
    let scheduler = PreviewScheduler()
    let recorder = ConstantRecorder()
    let host = LogHost()
    let router: VoiceRecognizerRouter
    let session: VoiceSession
    let summaries = Holder<[VoicePreviewSummary]>([])

    init(breeze: any ManagedSpeechRecognizer, senseVoice: any ManagedSpeechRecognizer,
         engine: Holder<VoiceEngine>, onLog: (@Sendable (String) -> Void)? = nil) {
        router = VoiceRecognizerRouter(breeze: breeze, senseVoice: senseVoice,
                                       selectedEngine: { engine.get() }, isVoiceEnabled: { true },
                                       isBreezeInstalled: { true }, onLog: onLog)
        let scheduler = scheduler
        session = VoiceSession(recorder: recorder, recognizer: router, isAvailable: { true },
                               schedule: { scheduler.schedule($0, $1) }, now: { scheduler.now })
        session.host = host
        let summaries = summaries
        session.onPreviewSummary = { s in summaries.set(summaries.get() + [s]) }
    }

    /// Advances in 1 ms steps and lets every launched preview finish (engines that answer at once).
    func run(_ seconds: Double, settle: Bool = true) async {
        // 1 µs past the end, so a tick due at k × I (k × 0.4 is not exact in binary) falls inside.
        let end = scheduler.now + seconds + 1e-6
        var seen = session.previewLaunches
        while scheduler.now < end - 1e-9 {
            scheduler.advance(min(0.001, end - scheduler.now))
            if settle, session.previewLaunches > seen {
                seen = session.previewLaunches
                await session.settlePreview()
            }
        }
    }

    func tap() {
        session.handle(.triggerDown)
        session.handle(.triggerUp)
    }
}

private func engines() -> (EventLog, LatchEngine, LatchEngine) {
    let log = EventLog()
    let breeze = LatchEngine("breeze", log: log)
    let sv = LatchEngine("sv", log: log)
    breeze.otherLoaded = { [weak sv] in sv?.isLoaded ?? false }
    sv.otherLoaded = { [weak breeze] in breeze?.isLoaded ?? false }
    return (log, breeze, sv)
}

// MARK: - J1 enabled only for SenseVoice

@Test("J1: SenseVoice previews on each tick; Breeze runs zero previews and the bar sequence is Spec 012 W11", .timeLimit(.minutes(1)))
@MainActor func previewOnlyForSenseVoice() async {
    // Positive control: SenseVoice, same recording.
    do {
        let (_, breeze, sv) = engines()
        let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: Holder(.senseVoice))
        rig.session.handle(.triggerDown)
        await rig.run(0.31)
        rig.session.updateLevels(Array(repeating: 0.5, count: VoiceSpectrum.bandCount))
        await rig.run(0.89)
        rig.session.handle(.triggerUp)
        await rig.session.settle()
        #expect(sv.previewCalls == 2)
        #expect(rig.host.texts.contains("sv-preview"))
        #expect(rig.host.inserted == ["sv-final"])
    }
    do {
        let (log, breeze, sv) = engines()
        let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: Holder(.breeze))
        rig.session.handle(.triggerDown)
        await rig.run(1.2)
        rig.session.handle(.triggerUp)
        await rig.session.settle()
        #expect(sv.previewCalls == 0 && breeze.previewCalls == 0)
        #expect(sv.finalCalls == 0)
        #expect(breeze.finalCalls == 1)
        #expect(!log.all.contains { $0.contains("preview") })
        #expect(rig.host.log == ["commit", "bar:arming", "bar:recognizing", "bar:hidden", "commit", "insert:breeze-final"])
    }
}

// MARK: - J7 router admission

@Test("J7: a free gate runs the preview; a busy gate skips it at once without queueing; a final waits for one preview only", .timeLimit(.minutes(1)))
func routerPreviewAdmission() async throws {
    let (log, breeze, sv) = engines()
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { .senseVoice },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { true })
    // Free gate.
    #expect(try await router.preview([1]) == .text("sv-preview"))

    // Gate held by a final: the preview returns .skipped while the final is still running.
    sv.setHold(true)
    let final1 = Task { try await router.transcribe([1]) }
    await sv.waitForEntered(2)
    #expect(await within(5) { try await router.preview([1]) } == .skipped, "returns at once while the final runs")
    #expect(await router.gateWaiterCount() == 0, "the skipped preview did not queue")
    #expect(sv.previewCalls == 1)
    sv.setHold(false)
    await sv.releaseHeld()
    sv.releaseAllHeld()
    #expect(try await final1.value == "sv-final")

    // Gate held by a preview: the final queues behind it, a further preview is skipped,
    // and the final runs right after the one preview.
    log.clear()
    sv.setHold(true)
    let preview = Task { try await router.preview([1]) }
    await sv.waitForEntered(3)
    let final2 = Task { try await router.transcribe([2]) }
    let reached = await waitUntil(5) { await router.gateWaiterCount() >= 1 }
    #expect(reached, "the final reached the gate")
    #expect(await within(5) { try await router.preview([1]) } == .skipped)
    #expect(await router.gateWaiterCount() == 1, "only the final waits")
    sv.setHold(false)
    await sv.releaseHeld()
    sv.releaseAllHeld()
    #expect(try await preview.value == .text("sv-preview"))
    #expect(try await final2.value == "sv-final")
    #expect(log.all == ["sv.preview(other=false)", "sv.final(other=false)"])
}

@Test("J7: with Breeze selected the router reports inactive and touches neither backend", .timeLimit(.minutes(1)))
func routerPreviewInactiveForBreeze() async throws {
    let (log, breeze, sv) = engines()
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { .breeze },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { true })
    #expect(try await router.preview([1]) == .inactive)
    #expect(log.all.isEmpty)
    #expect(try await router.transcribe([1]) == "breeze-final", "positive control: the final still runs")
}

// MARK: - J8 engine neutral

@Test("J8: an engine with only samples → text drives the whole preview flow through the router", .timeLimit(.minutes(1)))
@MainActor func engineNeutralPreview() async {
    let plain = PlainEngine()
    let (_, breeze, _) = engines()
    let rig = RouterRig(breeze: breeze, senseVoice: plain, engine: Holder(.senseVoice))
    rig.tap()
    rig.session.updateLevels(Array(repeating: 0.5, count: VoiceSpectrum.bandCount))
    await rig.run(1.2)
    #expect(plain.callCount == 3, "three ticks, three previews")
    #expect(rig.host.texts.last == "plain 16000")
    #expect(rig.host.inserted.isEmpty)
    rig.tap()
    await rig.session.settle()
    #expect(rig.host.inserted == ["plain 16000"])
    #expect(plain.callCount == 4)
    #expect(breeze.finalCalls == 0 && breeze.previewCalls == 0)
}

// MARK: - J11 preview failure, fail closed

@Test("J11: a SenseVoice load failure during preview shows no error while recording, the final fails closed, Breeze is never used", .timeLimit(.minutes(1)))
@MainActor func previewLoadFailureFailsClosed() async {
    let log = EventLog()
    let breeze = LatchEngine("breeze", log: log)
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
        makeBackend: { _, _, _ in throw SenseVoiceFailure.missingRuntime("/tmp/none.dylib") })
    let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: Holder(.senseVoice))
    rig.tap()
    rig.session.updateLevels(Array(repeating: 0.5, count: VoiceSpectrum.bandCount))
    await rig.run(1.2)
    #expect(rig.session.previewLaunches == 3, "the schedule continues after each failure")
    #expect(rig.host.errorText == nil)
    #expect(rig.session.state == .recording)
    rig.tap()
    await rig.session.settle()
    #expect(rig.host.errorText?.contains("sherpa-onnx") == true, "Z7: the final shows the error")
    #expect(rig.host.inserted.isEmpty)
    #expect(log.all.isEmpty, "Breeze never loaded or recognized: \(log.all)")
    #expect(rig.summaries.get().last?.errors == 3)
}

// MARK: - J12 final waits for the in-flight preview

@Test("J12: a preview in flight at release: the final runs after it and its text is inserted", .timeLimit(.minutes(1)))
@MainActor func finalWaitsForInFlightPreview() async {
    let (log, breeze, sv) = engines()
    let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: Holder(.senseVoice))
    rig.tap()
    sv.setHold(true)
    await rig.run(0.4, settle: false)
    guard await sv.waitForEntered(1) else {
        sv.setHold(false)
        sv.releaseAllHeld()
        return
    }
    rig.tap()
    #expect(rig.host.bar == .recognizing)
    let reached = await waitUntil(5) { await rig.router.gateWaiterCount() >= 1 }
    #expect(reached, "the final reached the gate")
    #expect(sv.finalCalls == 0, "the final waits for the preview")
    sv.setHold(false)
    await sv.releaseHeld()
    sv.releaseAllHeld()
    await rig.session.settle()
    #expect(rig.host.inserted == ["sv-final"])
    #expect(log.all == ["sv.preview(other=false)", "sv.final(other=false)"])
}

@Test("J12: in-flight preview plus final over 10 s: 辨識逾時, nothing inserted", .timeLimit(.minutes(1)))
@MainActor func inFlightPreviewCountsTowardTimeout() async {
    let (_, breeze, sv) = engines()
    let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: Holder(.senseVoice))
    rig.tap()
    sv.setHold(true)
    await rig.run(0.4, settle: false)
    guard await sv.waitForEntered(1) else {
        sv.setHold(false)
        sv.releaseAllHeld()
        return
    }
    rig.tap()
    let reached = await waitUntil(5) { await rig.router.gateWaiterCount() >= 1 }
    #expect(reached, "the final reached the gate")
    rig.scheduler.advance(9.9)
    #expect(rig.host.bar == .recognizing)
    rig.scheduler.advance(0.2)
    #expect(rig.host.errorText == "辨識逾時")
    sv.setHold(false)
    await sv.releaseHeld()
    sv.releaseAllHeld()
    await rig.session.settle()
    await rig.session.settlePreview()
    #expect(rig.host.inserted.isEmpty)
}

// MARK: - J13 flag switch while recording

@Test("J13: switching to Breeze mid-recording stops previews, switching back resumes them, never both engines resident", .timeLimit(.minutes(1)))
@MainActor func flagSwitchDuringRecording() async {
    let (log, breeze, sv) = engines()
    let engine = Holder(VoiceEngine.senseVoice)
    let rig = RouterRig(breeze: breeze, senseVoice: sv, engine: engine)
    await rig.router.refresh()
    rig.tap()
    await rig.run(0.8)
    #expect(sv.previewCalls == 2)

    engine.set(.breeze)
    await rig.router.refresh()
    await rig.run(0.8)
    #expect(sv.previewCalls == 2, "no previews while Breeze is selected")
    #expect(breeze.previewCalls == 0)

    engine.set(.senseVoice)
    await rig.router.refresh()
    await rig.run(0.8)
    #expect(sv.previewCalls == 4, "previews resume")
    rig.tap()
    await rig.session.settle()
    #expect(rig.host.inserted == ["sv-final"])

    let events = log.all
    #expect(events.contains("breeze.load(other=false)"), "positive control: Breeze was prewarmed in between: \(events)")
    #expect(!events.contains { $0.contains("other=true") }, "both engines resident: \(events)")
    #expect(!(sv.isLoaded && breeze.isLoaded))
}

// MARK: - J21 no per-call recognitionEvent for previews

private final class TextBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    func transcribe(samples: [Float]) throws -> String {
        if fails { throw SenseVoiceFailure.transcriptionFailed("x") }
        return "合成句子"
    }
    func unload() {}
}

@Test("J21: SenseVoice previews write no recognitionEvent; the final writes one (positive control); no text in any line", .timeLimit(.minutes(1)))
func previewWritesNoRecognitionEvent() async throws {
    let lines = Holder<[String]>([])
    let failing = Holder(false)
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
        makeBackend: { _, _, _ in TextBackend(fails: failing.get()) },
        scheduleIdle: { _, _ in {} },
        onLog: { line in lines.set(lines.get() + [line]) })
    let routerLines = Holder<[String]>([])
    let (_, breeze, _) = engines()
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { .senseVoice },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { true },
                                       onLog: { line in routerLines.set(routerLines.get() + [line]) })
    #expect(try await router.preview([0.1, 0.2]) == .text("合成句子"))
    #expect(try await router.preview([0.1, 0.2]) == .text("合成句子"))
    let recognition = { lines.get().filter { $0.contains("script=") } }
    #expect(recognition().isEmpty, "\(lines.get())")
    #expect(lines.get().contains { $0.contains("event=load") }, "lifecycle lines still appear")
    #expect(try await router.transcribe([0.1, 0.2]) == "合成句子")
    #expect(recognition().count == 1, "positive control: the final writes one recognitionEvent")

    await sv.unloadAndWait()
    failing.set(true)
    await #expect(throws: (any Error).self) { try await router.preview([0.1]) }
    #expect(recognition().count == 1, "a failing preview writes none either")
    let all = lines.get() + routerLines.get()
    #expect(!all.contains { $0.contains("合成句子") || $0.contains("/Users/") })
}
