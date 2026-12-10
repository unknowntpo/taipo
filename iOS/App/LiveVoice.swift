import AVFoundation
import Foundation
import SherpaOnnxC
import TaipoIOSShared
import TaipoVoiceIPC

// Spec 037 Behavior 5: the real recorder and recognizer behind the TaipoVoiceIPC interfaces.

/// Microphone capture with AVAudioEngine, 16 kHz mono. Audio stays in memory only; nothing is written.
final class MicRecorder: VoiceAudioRecorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var smoothedLevel: Double = 0
    private var capturing = false
    private var running = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceTiming.sampleRate,
                                       channels: 1, interleaved: false)!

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

    /// Item #145: activates AVAudioSession and starts AVAudioEngine with `capturing = false`
    /// so zero samples are buffered while idling in PiP standby.
    func prepareStandby() throws {
        lock.withLock { samples = []; smoothedLevel = 0; capturing = false }
        try startEngineIfNeeded()
    }

    private func startEngineIfNeeded() throws {
        if running { return }  // S2 / PiP standby: the engine keeps running between segments
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]
        )
        try session.setActive(true)
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let converter = AVAudioConverter(from: inputFormat, to: format) else {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw CocoaError(.featureUnsupported)
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.append(buffer, converter: converter)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            // Leave nothing behind: a second start would install a second tap.
            input.removeTap(onBus: 0)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw error
        }
        running = true
    }

    func stop() -> [Float] {
        lock.withLock {
            capturing = false
            smoothedLevel = 0
            defer { samples = [] }
            return samples
        }
    }

    func snapshotSamples() -> [Float] {
        lock.withLock { capturing ? samples : [] }
    }

    func currentLevel() -> Double {
        lock.withLock { capturing ? smoothedLevel : 0 }
    }

    func endSession() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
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

/// Official Apache-2.0 Qwen3-ASR 0.6B int8 through the sherpa-onnx C API (pure CPU, 4 threads).
/// Runs 100% on CPU so background PiP / S2 zero-jump sessions never trigger iOS Metal background crashes.
final class Qwen3ASRTranscriber: VoiceTranscriber {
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
final class SenseVoiceTranscriber: VoiceTranscriber {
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
