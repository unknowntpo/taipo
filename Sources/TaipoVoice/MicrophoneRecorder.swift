@preconcurrency import AVFoundation
import os
import TaipoIME

private let log = Logger(subsystem: "com.unknowntpo.inputmethod.Taipo", category: "voice")

/// The capture device behind `MicrophoneRecorder`: `AVAudioEngine`'s input node in the IME, a fake
/// in tests (Spec 012 W26).
public protocol MicrophoneInput: AnyObject {
    /// The input format; a zero sample rate or channel count means no input device.
    func inputFormat() -> AVAudioFormat
    /// Installs the tap and starts capture. A throw leaves nothing installed.
    func start(format: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws
    /// Stops capture and removes the tap.
    func stop()
}

/// The default input through `AVAudioEngine`.
public final class EngineMicrophoneInput: MicrophoneInput {
    private let engine = AVAudioEngine()

    public init() {}

    public func inputFormat() -> AVAudioFormat { engine.inputNode.outputFormat(forBus: 0) }

    public func start(format: AVAudioFormat, onBuffer: @escaping (AVAudioPCMBuffer) -> Void) throws {
        let input = engine.inputNode
        // A smaller buffer gives the waveform more updates; the system may still deliver larger ones.
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in onBuffer(buffer) }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    public func stop() {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
    }
}

/// Spec 012 Behavior 2: records the default input as 16 kHz mono Float32 into memory.
/// Audio is never written to disk.
public final class MicrophoneRecorder: VoiceRecorder, @unchecked Sendable {
    public enum Failure: LocalizedError {
        case permissionDenied
        case permissionRequested
        case noInput
        case unsupportedFormat

        public var errorDescription: String? {
            switch self {
            case .permissionDenied: "麥克風權限被拒，請到系統設定 > 隱私權與安全性 > 麥克風開啟 Taipo"
            case .permissionRequested: "請允許麥克風權限後再試一次"
            case .noInput: "沒有可用的麥克風"
            case .unsupportedFormat: "麥克風格式無法轉換"
            }
        }
    }

    public static let sampleRate = 16_000.0
    /// A little above the 60 s cap so the state machine's own timer decides.
    static let maximumSamples = Int(sampleRate * 61)

    private let input: MicrophoneInput
    private let authorization: () -> AVAuthorizationStatus
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
    private let lock = NSLock()
    /// Spec 012 W26: every `input` call runs here, in order (a stop's halt always runs before the next
    /// start), and no public method waits for it. In the IME, the first `start()` of a process held the
    /// main thread 1.2–3.0 s (Spec 034 Stage 5 record; inferred to be the device start, since the
    /// permission check takes tens of ms), and the client app stopped responding. `start()` checks the
    /// permission, then returns; a device failure after that goes to `onStartFailure`.
    private let queue = DispatchQueue(label: "com.unknowntpo.inputmethod.Taipo.microphone", qos: .userInitiated)
    private var store = VoiceSampleBuffer(capacity: maximumSamples)
    /// Under `lock`: the recording that may write to the store and report a failure; 0 = none.
    private var current: UInt64 = 0
    private var recordings: UInt64 = 0
    /// On `queue` only: the device is started.
    private var running = false
    private var throttle = LevelThrottle()
    private var spectrum = VoiceSpectrum()
    private var levelHandler: (@Sendable ([Float]) -> Void)?
    private var failureHandler: (@Sendable (String) -> Void)?

    /// `input` and `authorization` exist for tests (Spec 012 W26); the IME uses the defaults.
    public init(input: MicrophoneInput = EngineMicrophoneInput(),
                authorization: @escaping () -> AVAuthorizationStatus = { AVCaptureDevice.authorizationStatus(for: .audio) }) {
        self.input = input
        self.authorization = authorization
    }

    /// Called on the audio thread with the band levels (0…1) of the latest 512-sample frame,
    /// at most 30 times a second (W13). The first call is also the first real microphone audio (W16).
    public var onLevels: (@Sendable ([Float]) -> Void)? {
        get { lock.withLock { levelHandler } }
        set { lock.withLock { levelHandler = newValue } }
    }

    /// W26: called on the audio queue when the device start fails after `start()` returned, with the
    /// error text, at most once per recording. Not called once the recording was stopped or cancelled.
    public var onStartFailure: (@Sendable (String) -> Void)? {
        get { lock.withLock { failureHandler } }
        set { lock.withLock { failureHandler = newValue } }
    }

    /// Waits until the audio queue has run everything submitted so far (tests).
    func drainForTests() { queue.sync {} }

    public func start() throws {
        switch authorization() {
        case .authorized: break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in }
            throw Failure.permissionRequested
        default:
            throw Failure.permissionDenied
        }
        let recording: UInt64 = lock.withLock {
            store.clear()
            throttle = LevelThrottle()
            spectrum = VoiceSpectrum()
            recordings &+= 1
            current = recordings
            return recordings
        }
        queue.async { self.startOnQueue(recording) }
    }

    /// W26: the device start, off the caller's thread. Same checks and errors as before, in the same order.
    private func startOnQueue(_ recording: UInt64) {
        guard lock.withLock({ current == recording }) else { return }  // stopped before the start ran
        let format = input.inputFormat()
        do {
            guard format.sampleRate > 0, format.channelCount > 0 else { throw Failure.noInput }
            guard let converter = AVAudioConverter(from: format, to: target) else { throw Failure.unsupportedFormat }
            let target = target
            try input.start(format: format) { [weak self] buffer in
                self?.append(buffer, converter: converter, target: target, recording: recording)
            }
        } catch {
            let handler: (@Sendable (String) -> Void)? = lock.withLock {
                guard current == recording else { return nil }
                current = 0
                return failureHandler
            }
            log.notice("recording failed to start")
            handler?(error.localizedDescription)
            return
        }
        running = true
        log.notice("recording started, input \(Int(format.sampleRate), privacy: .public) Hz \(format.channelCount, privacy: .public) ch")
    }

    public func stop() -> [Float] {
        let recorded = lock.withLock {
            current = 0
            return store.take()
        }
        queue.async { self.halt() }
        log.notice("recording stopped, \(recorded.count, privacy: .public) samples")
        return recorded
    }

    public func cancel() {
        lock.withLock {
            current = 0
            _ = store.take()
        }
        queue.async { self.halt() }
        log.notice("recording cancelled")
    }

    /// Spec 031 Behavior 9: a copy of the newest samples; recording continues and `stop()` is unchanged.
    public func snapshot(maxSamples: Int) -> [Float] {
        lock.withLock { store.snapshot(maxSamples: maxSamples) }
    }

    /// On `queue` only.
    private func halt() {
        guard running else { return }
        input.stop()
        running = false
    }

    private func append(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter, target: AVAudioFormat, recording: UInt64) {
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        // The input block runs synchronously inside convert(); it hands over this one buffer.
        nonisolated(unsafe) var consumed = false
        nonisolated(unsafe) let buffer = buffer
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.floatChannelData?[0] else { return }
        let frames = UnsafeBufferPointer(start: channel, count: Int(out.frameLength))
        let update: (handler: @Sendable ([Float]) -> Void, levels: [Float])? = lock.withLock {
            guard current == recording else { return nil }  // W26: audio after stop or cancel is dropped
            store.append(frames)
            guard let levels = spectrum.feed(Array(frames)), let levelHandler,
                  throttle.allow(at: ProcessInfo.processInfo.systemUptime) else { return nil }
            return (levelHandler, levels)
        }
        if let update { update.handler(update.levels) }
    }
}
