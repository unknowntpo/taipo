import AVFoundation
import Foundation
import SherpaOnnxC
import TaipoVoiceIPC

// Spec 037 Behavior 5: the real recorder and recognizer behind the TaipoVoiceIPC interfaces.

/// Microphone capture with AVAudioEngine, 16 kHz mono. Audio stays in memory only; nothing is written.
final class MicRecorder: VoiceAudioRecorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private var capturing = false
    private var running = false
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceTiming.sampleRate,
                                       channels: 1, interleaved: false)!

    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        AVAudioApplication.requestRecordPermission { granted in DispatchQueue.main.async { done(granted) } }
    }

    func start() throws {
        lock.withLock { samples = []; capturing = true }
        if running { return }  // S2: the engine keeps running between segments
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker])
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
            defer { samples = [] }
            return samples
        }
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
        lock.withLock { if capturing { samples.append(contentsOf: chunk) } }
    }
}

/// SenseVoice int8 through the sherpa-onnx C API with `RecognizerSettings.mvp` (CPU, 4 threads).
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
