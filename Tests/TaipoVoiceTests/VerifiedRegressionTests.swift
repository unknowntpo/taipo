import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice

// Spec 030 / 031 regression tests from the 2026-11-24 final verification. Each test kills a mutant
// that survived the earlier suite (named in the test comment).

private final class PBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
    func update(_ f: (inout T) -> Void) { lock.withLock { f(&value) } }
}

/// Every call suspends until the test releases it; tracks how many calls run at once.
private final class HoldEngine: ManagedSpeechRecognizer, @unchecked Sendable {
    let name: String
    let events: PBox<[String]>
    let running = PBox(0)
    let maxRunning = PBox(0)
    let entered = PBox(0)
    let loaded = PBox(false)
    var other: HoldEngine?
    private let held = PBox<[CheckedContinuation<Void, Never>]>([])
    let holds = PBox(true)

    init(_ name: String, events: PBox<[String]>) { self.name = name; self.events = events }

    func load() async throws { loaded.set(true); events.update { $0.append("\(name).load(other=\(other?.loaded.get() ?? false))") } }
    func unload() { if loaded.get() { events.update { $0.append("\(name).unload") } }; loaded.set(false) }
    func transcribe(_ samples: [Float]) async throws -> String { try await run("final", samples) }
    func previewTranscribe(_ samples: [Float]) async throws -> String { try await run("preview", samples) }

    private func run(_ kind: String, _ samples: [Float]) async throws -> String {
        loaded.set(true)
        events.update { $0.append("\(name).\(kind)(\(samples.count),other=\(other?.loaded.get() ?? false))") }
        running.update { $0 += 1 }
        maxRunning.update { $0 = max($0, running.get()) }
        entered.update { $0 += 1 }
        if holds.get() {
            await withCheckedContinuation { c in held.update { $0.append(c) } }
        }
        running.update { $0 -= 1 }
        return "\(name)-\(kind)"
    }

    func releaseAll() {
        var all: [CheckedContinuation<Void, Never>] = []
        held.update { all = $0; $0.removeAll() }
        for c in all { c.resume() }
    }

    func releaseOne() async {
        while held.get().isEmpty { await Task.yield() }
        var c: CheckedContinuation<Void, Never>?
        held.update { c = $0.removeFirst() }
        c?.resume()
    }
}

private func until(_ seconds: Double = 10, _ cond: @Sendable () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await cond() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await cond()
}

// Kills R01 (release() clears busy before handing the gate to a waiter).
@Test("J7: a waiter that was handed the gate still holds it (Z2): a preview is skipped and a new final queues", .timeLimit(.minutes(1)))
func handedOffWaiterHoldsGate() async throws {
    let events = PBox<[String]>([])
    let sv = HoldEngine("sv", events: events)
    let breeze = HoldEngine("breeze", events: events)
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { .senseVoice },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { false })
    let a = Task { try await router.transcribe([1]) }
    #expect(await until { sv.entered.get() == 1 })
    let b = Task { try await router.transcribe([1, 1]) }
    #expect(await until { await router.gateWaiterCount() == 1 })
    await sv.releaseOne()                       // A ends; the gate is handed to B
    #expect(await until { sv.entered.get() == 2 })
    // B now holds the gate.
    // The preview runs in its own task and is polled with a deadline, so a broken gate fails here
    // instead of hanging: a preview that is admitted would enter the engine and stay held.
    let outcome = PBox<VoicePreviewOutcome?>(nil)
    let p = Task { outcome.set(try? await router.preview([1, 1, 1])) }
    #expect(await until(3) { outcome.get() != nil }, "the preview must return at once")
    #expect(outcome.get() == .skipped, "\(events.get())")
    let c = Task { try await router.transcribe([1, 1, 1, 1]) }
    #expect(await until(3) { await router.gateWaiterCount() == 1 }, "C must queue behind B")
    #expect(sv.entered.get() == 2, "nothing else started while B runs: \(events.get())")
    #expect(sv.maxRunning.get() == 1, "\(events.get())")
    // Let everything finish whatever happened above, so a failure never leaves a task suspended.
    sv.holds.set(false)
    sv.releaseAll()
    _ = try await (b.value, c.value)
    await p.value
    #expect(try await a.value == "sv-final")
}

// Kills R07 (preview() skips prepareSenseVoiceLocked()).
@Test("J13: a preview with Breeze resident and no refresh unloads Breeze before SenseVoice runs (Z2)", .timeLimit(.minutes(1)))
func previewUnloadsResidentBreeze() async throws {
    let events = PBox<[String]>([])
    let sv = HoldEngine("sv", events: events)
    let breeze = HoldEngine("breeze", events: events)
    sv.other = breeze
    breeze.other = sv
    sv.holds.set(false)
    breeze.holds.set(false)
    let engine = PBox(VoiceEngine.breeze)
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { engine.get() },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { true })
    await router.refresh()
    #expect(breeze.loaded.get())
    engine.set(.senseVoice)                      // flag flips; no refresh has run yet
    #expect(try await router.preview([1]) == .text("sv-preview"))
    #expect(!breeze.loaded.get(), "\(events.get())")
    #expect(events.get().contains("sv.preview(1,other=false)"), "\(events.get())")
}

private final class CountingIdle: @unchecked Sendable {
    let live = PBox(0)
    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [live] _, _ in
            live.update { $0 += 1 }
            let cancelled = PBox(false)
            return { if !cancelled.get() { cancelled.set(true); live.update { $0 -= 1 } } }
        }
    }
}

private struct OtherError: Error {}

private final class FailingBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    let error: Error
    init(_ error: Error) { self.error = error }
    func transcribe(samples: [Float]) throws -> String { throw error }
    func unload() {}
}

// Kills S12 / S13 (no idle-timer re-arm after a SenseVoiceFailure / another error).
@Test("Z6: a warm recognizer keeps one live idle timer after a failed transcription (0 = SenseVoiceFailure, 1 = other error)", arguments: [0, 1])
func idleTimerSurvivesFailure(_ kind: Int) async throws {
    let idle = CountingIdle()
    let error: Error = kind == 0 ? SenseVoiceFailure.transcriptionFailed("x") : OtherError()
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
        makeBackend: { _, _, _ in FailingBackend(error) }, scheduleIdle: idle.scheduler)
    try await sv.load()
    #expect(idle.live.get() == 1)
    await #expect(throws: SenseVoiceFailure.self) { try await sv.transcribe([0.1]) }
    #expect(sv.isLoaded)
    #expect(idle.live.get() == 1, "the loaded model must still have an idle timer")
}

// Kills S06 / S07 / S08 (range misses Z, includes @, includes [).
@Test("Z14: lowercaseASCII changes exactly A...Z: the neighbours @ [ ` { are kept")
func lowercaseASCIIBoundaries() {
    #expect(SenseVoiceCasing.lowercaseASCII("AZ") == "az")
    #expect(SenseVoiceCasing.lowercaseASCII("@[`{") == "@[`{")
    #expect(SenseVoiceCasing.lowercaseASCII("ZOOM @HOME [X]") == "zoom @home [x]")
}

