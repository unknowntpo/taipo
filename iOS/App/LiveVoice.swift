import AVFoundation
import Foundation
import os
import SherpaOnnxC
import TaipoIOSShared
import TaipoVoiceIPC

// Spec 037 Behavior 5: the real recorder and recognizer behind the TaipoVoiceIPC interfaces.

private let voiceAudioLog = Logger(subsystem: "com.unknowntpo.taipo.ios", category: "voice")

/// Injectable audio-session & capture driver backing `MicRecorder` so unit tests can directly
/// verify immediate `AVAudioSession` deactivation on `MicRecorder.stop()` / `cancel()` (F1-a / M1a).
protocol MicAudioSessionDriver: AnyObject {
    func activateForRecording() throws
    func deactivate()
    func startCapturing(
        targetFormat: AVAudioFormat,
        onBuffer: @escaping (AVAudioPCMBuffer, AVAudioConverter) -> Void
    ) throws
    func stopCapturing()
}

protocol RecordingAudioSession: AnyObject {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     options: AVAudioSession.CategoryOptions) throws
    func setAllowHapticsAndSystemSoundsDuringRecording(_ allowed: Bool) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: RecordingAudioSession {}

final class LiveMicAudioSessionDriver: MicAudioSessionDriver {
    private let engine = AVAudioEngine()
    private let session: RecordingAudioSession

    init(session: RecordingAudioSession = AVAudioSession.sharedInstance()) {
        self.session = session
    }

    func activateForRecording() throws {
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
        )
        do {
            try session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        } catch {
            voiceAudioLog.notice("Could not enable haptics during recording (\((error as NSError).code, privacy: .public))")
        }
        try session.setActive(true, options: [])
    }

    func deactivate() {
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    func startCapturing(
        targetFormat: AVAudioFormat,
        onBuffer: @escaping (AVAudioPCMBuffer, AVAudioConverter) -> Void
    ) throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CocoaError(.featureUnsupported)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            onBuffer(buffer, converter)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Leave nothing behind: a second start would install a second tap.
            input.removeTap(onBus: 0)
            throw error
        }
    }

    func stopCapturing() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }
}

/// Microphone capture with AVAudioEngine, 16 kHz mono. Audio stays in memory only; nothing is written.
final class MicRecorder: VoiceAudioRecorder {
    private let driver: MicAudioSessionDriver
    private let lock = NSLock()
    private var samples: [Float] = []
    private var smoothedLevel: Double = 0
    private var capturing = false
    private var running = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceTiming.sampleRate,
                                       channels: 1, interleaved: false)!

    /// Pure S2 standby: true while an S2 session is live, so `stop()` keeps the engine and audio
    /// session warm (zero samples buffered) for the next zero-jump segment. Fails closed: `false`
    /// releases on every stop (S1 single-shot, Fable M1a). `VoiceSessionController.endS2Session()`
    /// releases via `endSession()` on manual end, 120 s idle, 600 s max and interruption.
    var holdsSessionAfterStop: () -> Bool = { false }

    init(driver: MicAudioSessionDriver = LiveMicAudioSessionDriver()) {
        self.driver = driver
    }

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
    }

    func start() throws {
        lock.withLock { samples = []; smoothedLevel = 0; capturing = true }
        do {
            try startEngineIfNeeded()
        } catch {
            lock.withLock { capturing = false }
            throw error
        }
    }

    private func startEngineIfNeeded() throws {
        if lock.withLock({ running }) { return }
        try driver.activateForRecording()
        do {
            try driver.startCapturing(targetFormat: format) { [weak self] buffer, converter in
                self?.append(buffer, converter: converter)
            }
        } catch {
            driver.deactivate()
            throw error
        }
        lock.withLock { running = true }
    }

    func stop() -> [Float] {
        let captured: [Float] = lock.withLock {
            capturing = false
            smoothedLevel = 0
            defer { samples = [] }
            return samples
        }
        // S1 (Guideline 2.5.4): release AVAudioEngine & AVAudioSession immediately on stop/cancel;
        // BackgroundTask keeps the app alive for the 1-2 s CPU transcription that follows.
        // S2 standby: keep the engine running with `capturing = false` until the session ends.
        if !holdsSessionAfterStop() { endSession() }
        return captured
    }

    func snapshotSamples() -> [Float] {
        lock.withLock { capturing ? samples : [] }
    }

    func currentLevel() -> Double {
        lock.withLock { capturing ? smoothedLevel : 0 }
    }

    func endSession() {
        let shouldStop = lock.withLock { () -> Bool in
            guard running else { return false }
            running = false
            return true
        }
        guard shouldStop else { return }
        driver.stopCapturing()
        driver.deactivate()
    }

    private func append(_ buffer: AVAudioPCMBuffer, converter: AVAudioConverter) {
        guard lock.withLock({ capturing }) else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var fed = false
        converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard let data = out.floatChannelData?[0] else { return }
        let chunk = Array(UnsafeBufferPointer(start: data, count: Int(out.frameLength)))
        var sumSquares: Float = 0
        for sample in chunk { sumSquares += sample * sample }
        let rms = chunk.isEmpty ? 0.0 : sqrt(Double(sumSquares) / Double(chunk.count))
        let normalized = min(max((rms - 0.004) / 0.16, 0.0), 1.0)
        lock.withLock {
            if capturing {
                samples.append(contentsOf: chunk)
                let alpha = normalized > smoothedLevel ? 0.45 : 0.25
                smoothedLevel = smoothedLevel * (1 - alpha) + normalized * alpha
            }
        }
    }
}

/// Transcriber that supports explicit memory unload on idle backgrounding.
protocol UnloadableVoiceTranscriber: VoiceTranscriber {
    func unload()
}

/// Official Apache-2.0 Qwen3-ASR 0.6B int8 through the sherpa-onnx C API (pure CPU, 4 threads).
final class Qwen3ASRTranscriber: UnloadableVoiceTranscriber {
    private let queue = DispatchQueue(label: "taipo.qwen3asr", qos: .userInitiated)
    private let modelDirectoryProvider: () -> URL
    private let requireVerifiedMarker: Bool
    private var recognizer: OpaquePointer?
    private var strings: [UnsafeMutablePointer<CChar>] = []
    private let settings = RecognizerSettings.mvp

    /// Numeric-only telemetry callback: `(loadMsOrNil, decodeMs, footprintMB)`. Never receives text.
    var onMetrics: ((Double?, Double, Double) -> Void)?

    init(
        modelDirectory: URL = IOSQwen3ASRModelManifest.defaultModelDirectory(),
        requireVerifiedMarker: Bool = true
    ) {
        self.modelDirectoryProvider = { modelDirectory }
        self.requireVerifiedMarker = requireVerifiedMarker
    }

    init(
        modelDirectoryProvider: @escaping () -> URL,
        requireVerifiedMarker: Bool = true
    ) {
        self.modelDirectoryProvider = modelDirectoryProvider
        self.requireVerifiedMarker = requireVerifiedMarker
    }

    deinit {
        if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
        strings.forEach { free($0) }
    }

    func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
        queue.async { [self] in
            let wasLoaded = recognizer != nil
            let loadStart = CFAbsoluteTimeGetCurrent()
            guard loadLocked() else {
                DispatchQueue.main.async { completion(.failure(.modelUnavailable)) }
                return
            }
            let loadMs: Double? = wasLoaded ? nil : (CFAbsoluteTimeGetCurrent() - loadStart) * 1000.0
            let decodeStart = CFAbsoluteTimeGetCurrent()
            let text = decodeLocked(samples)
            let decodeMs = (CFAbsoluteTimeGetCurrent() - decodeStart) * 1000.0
            let footprint = physFootprintMB()
            let metricsCallback = onMetrics
            DispatchQueue.main.async {
                metricsCallback?(loadMs, decodeMs, footprint)
                completion(.success(text))
            }
        }
    }

    /// OD7: unload when the app goes to the background without an S2 session, or before model deletion.
    func unload() {
        queue.async { [self] in
            unloadLocked()
        }
    }

    /// Synchronous helper used by `IOSQwen3ASRSmokeTests` to measure exact load time.
    func loadSyncForTesting() -> (loaded: Bool, loadMs: Double) {
        queue.sync {
            let start = CFAbsoluteTimeGetCurrent()
            let ok = loadLocked()
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return (ok, ms)
        }
    }

    /// Synchronous helper used by `IOSQwen3ASRSmokeTests` to measure exact decode latency.
    func decodeSyncForTesting(_ samples: [Float]) -> (text: String, decodeMs: Double) {
        queue.sync {
            let start = CFAbsoluteTimeGetCurrent()
            let text = decodeLocked(samples)
            let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return (text, ms)
        }
    }

    /// Synchronous unload helper used by `IOSQwen3ASRSmokeTests` to verify memory release.
    func unloadSyncForTesting() {
        queue.sync {
            unloadLocked()
        }
    }

    private func unloadLocked() {
        if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
        recognizer = nil
        strings.forEach { free($0) }
        strings = []
        malloc_zone_pressure_relief(nil, 0)
    }

    private func loadLocked() -> Bool {
        if recognizer != nil { return true }
        let dir = modelDirectoryProvider()
        let ready = requireVerifiedMarker
            ? IOSQwen3ASRModelManifest.isVerifiedReady(in: dir)
            : IOSQwen3ASRModelManifest.hasAllFilesPresent(in: dir)
        guard ready else { return false }

        let convFrontend = dir.appendingPathComponent("conv_frontend.onnx").path
        let encoder = dir.appendingPathComponent("encoder.int8.onnx").path
        let decoder = dir.appendingPathComponent("decoder.int8.onnx").path
        let tokenizerDir = dir.appendingPathComponent("tokenizer").path

        func c(_ s: String) -> UnsafePointer<CChar> {
            let p = strdup(s)!
            strings.append(p)
            return UnsafePointer(p)
        }

        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(VoiceTiming.sampleRate)
        config.feat_config.feature_dim = 80
        config.model_config.qwen3_asr.conv_frontend = c(convFrontend)
        config.model_config.qwen3_asr.encoder = c(encoder)
        config.model_config.qwen3_asr.decoder = c(decoder)
        config.model_config.qwen3_asr.tokenizer = c(tokenizerDir)
        config.model_config.qwen3_asr.max_total_len = 512
        config.model_config.qwen3_asr.max_new_tokens = 128
        config.model_config.qwen3_asr.temperature = 0.0
        config.model_config.qwen3_asr.top_p = 1.0
        config.model_config.qwen3_asr.seed = 42
        config.model_config.qwen3_asr.hotwords = c("")
        config.model_config.num_threads = Int32(settings.threads)
        config.model_config.provider = c(settings.provider)
        config.model_config.debug = 0
        config.model_config.tokens = c("")
        config.model_config.model_type = c("")
        config.model_config.modeling_unit = c("")
        config.model_config.bpe_vocab = c("")
        config.decoding_method = c("greedy_search")

        recognizer = SherpaOnnxCreateOfflineRecognizer(&config)
        if recognizer == nil {
            strings.forEach { free($0) }
            strings = []
        }
        return recognizer != nil
    }

    private func decodeLocked(_ samples: [Float]) -> String {
        guard let recognizer, !samples.isEmpty, let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return "" }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer {
            SherpaOnnxAcceptWaveformOffline(stream, Int32(VoiceTiming.sampleRate), $0.baseAddress, Int32($0.count))
        }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        return result.pointee.text.map { String(cString: $0) } ?? ""
    }
}

/// SenseVoice int8 through the sherpa-onnx C API with `RecognizerSettings.mvp` (CPU, 4 threads).
/// Used only by `TaipoUITestApp` fixtures; shipping `Taipo.app` uses `Qwen3ASRTranscriber`.
final class SenseVoiceTranscriber: UnloadableVoiceTranscriber {
    private let queue = DispatchQueue(label: "taipo.sensevoice", qos: .userInitiated)
    private var recognizer: OpaquePointer?
    private var strings: [UnsafeMutablePointer<CChar>] = []
    private let settings = RecognizerSettings.mvp

    func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
        queue.async { [self] in
            let outcome: Result<String, VoiceRecognitionError> = load() ? .success(decode(samples)) : .failure(.modelUnavailable)
            DispatchQueue.main.async { completion(outcome) }
        }
    }

    /// OD7: unload when the app goes to the background without an S2 session.
    func unload() {
        queue.async { [self] in
            if let recognizer { SherpaOnnxDestroyOfflineRecognizer(recognizer) }
            recognizer = nil
            strings.forEach { free($0) }
            strings = []
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func load() -> Bool {
        if recognizer != nil { return true }
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("model"),
              FileManager.default.fileExists(atPath: base.appendingPathComponent("model.int8.onnx").path) else { return false }
        func c(_ s: String) -> UnsafePointer<CChar> {
            let p = strdup(s)!
            strings.append(p)
            return UnsafePointer(p)
        }
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(VoiceTiming.sampleRate)
        config.feat_config.feature_dim = 80
        config.model_config.sense_voice.model = c(base.appendingPathComponent("model.int8.onnx").path)
        config.model_config.sense_voice.language = c(settings.language)
        config.model_config.sense_voice.use_itn = settings.useITN ? 1 : 0
        config.model_config.tokens = c(base.appendingPathComponent("tokens.txt").path)
        config.model_config.num_threads = Int32(settings.threads)
        config.model_config.provider = c(settings.provider)
        config.model_config.debug = 0
        config.model_config.model_type = c("")
        config.model_config.modeling_unit = c("")
        config.model_config.bpe_vocab = c("")
        config.decoding_method = c("greedy_search")
        recognizer = SherpaOnnxCreateOfflineRecognizer(&config)
        return recognizer != nil
    }

    private func decode(_ samples: [Float]) -> String {
        guard let recognizer, !samples.isEmpty, let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return "" }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        samples.withUnsafeBufferPointer {
            SherpaOnnxAcceptWaveformOffline(stream, Int32(VoiceTiming.sampleRate), $0.baseAddress, Int32($0.count))
        }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        return result.pointee.text.map { String(cString: $0) } ?? ""
    }
}

/// `phys_footprint` in MB (10^6 B) for the debug section (IV29).
func physFootprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1e6 : -1
}
