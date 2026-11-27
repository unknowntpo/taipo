@preconcurrency import AVFoundation
import Foundation
import Testing
@testable import TaipoVoice

// Spec 012 W26: the microphone start never makes the caller (the IME main thread) wait for the
// capture device. In the IME, the first recording of a process waited 1.2–3.0 s in
// `AVAudioEngine` on the main thread (Spec 034 Stage 5 record), and the client app showed a
// spinning cursor. A fake input stands in for the device; nothing here opens a microphone.

/// A capture device whose start waits for the test's `release()` (at most 2 s), so the test can
/// tell whether `MicrophoneRecorder.start()` returned before the device start ended.
private final class GatedInput: MicrophoneInput, @unchecked Sendable {
    var format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    var gated = true
    /// The device stop also waits for `releaseStop()` (at most 2 s), so audio can arrive after
    /// `MicrophoneRecorder.stop()` returned and before the device stopped.
    var stopGated = false
    var failure: Error?
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private let stopGate = DispatchSemaphore(value: 0)
    private let ended = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)
    private var handler: ((AVAudioPCMBuffer) -> Void)?
    private var timedOut: Bool?
    private var starts = 0
    private var stops = 0
    private var running = false

    /// Whether the last device start waited the whole 2 s, i.e. nobody released it while it waited.
    var startTimedOut: Bool? { lock.withLock { timedOut } }
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }
    var isRunning: Bool { lock.withLock { running } }

    func inputFormat() -> AVAudioFormat { format }

    func start(format: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        entered.signal()
        let waited = gated ? gate.wait(timeout: .now() + 2) : .success
        let failure = self.failure
        lock.withLock {
            timedOut = waited == .timedOut
            starts += 1
            if failure == nil {
                handler = onBuffer
                running = true
            }
        }
        ended.signal()
        if let failure { throw failure }
    }

    func stop() {
        if stopGated { _ = stopGate.wait(timeout: .now() + 2) }
        lock.withLock {
            stops += 1
            handler = nil
            running = false
        }
    }

    func release() { gate.signal() }
    func releaseStop() { stopGate.signal() }

    /// Waits until a device start has begun (10 s at most).
    func waitForEntered() -> Bool { entered.wait(timeout: .now() + 10) == .success }

    /// Waits for the device start to end (10 s at most, for a loaded machine).
    func waitForStart() -> Bool { ended.wait(timeout: .now() + 10) == .success }

    /// One buffer of `frames` frames at `value`, as the tap would deliver it.
    func deliver(frames: Int, value: Float) {
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
        buffer.frameLength = AVAudioFrameCount(frames)
        for i in 0..<frames { buffer.floatChannelData![0][i] = value }
        let handler = lock.withLock { self.handler }
        handler?(buffer)
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    private let arrived = DispatchSemaphore(value: 0)
    var messages: [String] { lock.withLock { items } }
    func append(_ message: String) {
        lock.withLock { items.append(message) }
        arrived.signal()
    }
    func waitForOne() -> Bool { arrived.wait(timeout: .now() + 10) == .success }
}

private struct DeviceError: LocalizedError {
    var errorDescription: String? { "device start failed" }
}

@Test("W26: start returns while the device start is still running (it never waits for the capture device)")
@MainActor
func w26StartDoesNotWaitForDevice() throws {
    let input = GatedInput()
    let recorder = MicrophoneRecorder(input: input, authorization: { .authorized })
    try recorder.start()
    input.release()
    #expect(input.waitForStart())
    #expect(input.startTimedOut == false, "the device start was still waiting when start() returned")
    #expect(input.startCount == 1)
    recorder.drainForTests()
    _ = recorder.stop()
    recorder.drainForTests()
    #expect(!input.isRunning)
}

@Test("W26: stop and cancel during a pending device start return at once and leave the device stopped")
@MainActor
func w26StopDuringPendingStart() throws {
    for cancels in [false, true] {
        let input = GatedInput()
        let recorder = MicrophoneRecorder(input: input, authorization: { .authorized })
        let failures = Failures()
        recorder.onStartFailure = { failures.append($0) }
        try recorder.start()
        #expect(input.waitForEntered(), "the device start is running")
        if cancels { recorder.cancel() } else { #expect(recorder.stop().isEmpty) }
        input.release()
        recorder.drainForTests()
        #expect(input.startTimedOut != true, "the caller waited for the device")
        #expect(!input.isRunning, "a start that ends after stop must not leave the device running")
        input.deliver(frames: 4_800, value: 0.5)
        #expect(recorder.snapshot(maxSamples: 100_000).isEmpty, "audio after stop is not recorded")
        #expect(failures.messages.isEmpty)
    }
}

@Test("W26: recorded audio still arrives through the tap; stop returns it at 16 kHz (positive control)")
@MainActor
func w26RecordsThroughTap() throws {
    let input = GatedInput()
    input.gated = false
    let recorder = MicrophoneRecorder(input: input, authorization: { .authorized })
    let levels = Failures()
    recorder.onLevels = { _ in levels.append("level") }
    try recorder.start()
    #expect(input.waitForStart())
    recorder.drainForTests()
    input.deliver(frames: 4_800, value: 0.5)  // 0.1 s at 48 kHz
    let snapshot = recorder.snapshot(maxSamples: 100_000)
    #expect((1_200...1_700).contains(snapshot.count), "0.1 s at 16 kHz less the resampler latency, got \(snapshot.count)")
    #expect(levels.waitForOne(), "the waveform gets levels")
    input.stopGated = true
    let samples = recorder.stop()
    #expect(samples.count == snapshot.count)
    input.deliver(frames: 4_800, value: 0.5)  // the device has not stopped yet
    #expect(recorder.snapshot(maxSamples: 100_000).isEmpty, "audio after stop() returned is not recorded")
    input.releaseStop()
    recorder.drainForTests()
    #expect(!input.isRunning)
    #expect(input.stopCount == 1)
}

@Test("W26: a device start that fails after start() returned reports its message once; a stale one is dropped")
@MainActor
func w26AsyncStartFailure() throws {
    // The device throws: reported once, with the error's own text.
    let input = GatedInput()
    input.gated = false
    input.failure = DeviceError()
    let recorder = MicrophoneRecorder(input: input, authorization: { .authorized })
    let failures = Failures()
    recorder.onStartFailure = { failures.append($0) }
    try recorder.start()
    #expect(failures.waitForOne())
    recorder.drainForTests()
    #expect(failures.messages == ["device start failed"])
    #expect(recorder.snapshot(maxSamples: 10).isEmpty)

    // No input device: the same text as before, now reported instead of thrown.
    let none = GatedInput()
    none.gated = false
    none.format = AVAudioFormat()  // 0 Hz, 0 channels: what a Mac with no input reports
    let silent = MicrophoneRecorder(input: none, authorization: { .authorized })
    let noInput = Failures()
    silent.onStartFailure = { noInput.append($0) }
    try silent.start()
    #expect(noInput.waitForOne())
    #expect(noInput.messages == [MicrophoneRecorder.Failure.noInput.localizedDescription])
    #expect(none.startCount == 0, "no device start without an input format")

    // A failure of a start that was already cancelled is not reported.
    let stale = GatedInput()
    stale.failure = DeviceError()
    let cancelled = MicrophoneRecorder(input: stale, authorization: { .authorized })
    let staleFailures = Failures()
    cancelled.onStartFailure = { staleFailures.append($0) }
    try cancelled.start()
    #expect(stale.waitForEntered(), "the device start is running when the recording is cancelled")
    cancelled.cancel()
    stale.release()
    cancelled.drainForTests()
    #expect(stale.startCount == 1)
    #expect(staleFailures.messages.isEmpty)
}

@Test("W26: a recording stopped before its device start ran never starts the device")
@MainActor
func w26StoppedBeforeStartRuns() throws {
    let input = GatedInput()
    let recorder = MicrophoneRecorder(input: input, authorization: { .authorized })
    try recorder.start()  // recording 1: its device start holds the audio queue
    #expect(input.waitForEntered())
    _ = recorder.stop()
    try recorder.start()  // recording 2: queued behind recording 1
    recorder.cancel()
    input.release()
    recorder.drainForTests()
    #expect(input.startCount == 1, "only recording 1 reached the device")
    #expect(!input.isRunning)
}

@Test("W26: permission is still checked before start() returns; a denied or new request throws and starts no device")
@MainActor
func w26PermissionStillSynchronous() throws {
    for status in [AVAuthorizationStatus.denied, .restricted] {
        let input = GatedInput()
        let recorder = MicrophoneRecorder(input: input, authorization: { status })
        #expect(throws: MicrophoneRecorder.Failure.self) { try recorder.start() }
        recorder.drainForTests()
        #expect(input.startCount == 0)
    }
}

@Test("W26 (static): the IME sends a device failure after start() to the recording session on the main actor")
func w26IMEWiresStartFailure() throws {
    // No test drives main.swift; without this line a device failure would leave the bar arming and
    // the output muted until the user stops or the 60 s cap.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let code = try String(contentsOf: root.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    let start = try #require(code.range(of: "VoiceState.microphone.onStartFailure = { message in"))
    let body = String(code[start.upperBound...].prefix(200))
    #expect(body.contains("DispatchQueue.main.async { MainActor.assumeIsolated { VoiceBarPanel.session?.microphoneFailed(message) } }"))
}
