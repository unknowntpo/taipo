import AVFoundation
import Foundation
import Testing
import TaipoIME
import TaipoVoice
import TaipoVoiceHelperProtocol

/// Spec 050 MB22 (opt-in, release checklist Layer 3): a built `TaipoQwenHelper` transcribes a 16 kHz
/// mono WAV with a freshly downloaded Qwen3-ASR 1.7B folder, through the production recognizer and
/// the Traditional Chinese (Taiwan) output path. Off unless all three variables are set:
///   TAIPO_QWEN_E2E_HELPER     path to `<app>/Contents/Helpers/TaipoQwenHelper`
///   TAIPO_QWEN_E2E_MODEL_DIR  path to the downloaded `moona3k-mlx-qwen3-asr-1.7b-4bit` folder
///   TAIPO_QWEN_E2E_WAV        16 kHz mono WAV (for example synthesized with `say`)
private let e2eEnv = ProcessInfo.processInfo.environment
private let e2eReady = ["TAIPO_QWEN_E2E_HELPER", "TAIPO_QWEN_E2E_MODEL_DIR", "TAIPO_QWEN_E2E_WAV"]
    .allSatisfy { e2eEnv[$0] != nil }

@Test("Live (MB22): built TaipoQwenHelper transcribes a WAV with a freshly downloaded 1.7B model into Traditional Chinese",
      .enabled(if: e2eReady), .timeLimit(.minutes(10)))
func qwenFreshUserTranscription() async throws {
    let helper = URL(fileURLWithPath: try #require(e2eEnv["TAIPO_QWEN_E2E_HELPER"]))
    let model = URL(fileURLWithPath: try #require(e2eEnv["TAIPO_QWEN_E2E_MODEL_DIR"]))
    let wav = URL(fileURLWithPath: try #require(e2eEnv["TAIPO_QWEN_E2E_WAV"]))
    #expect(VoiceSettings.qwenModelReadiness(directory: model) == .ready)

    let file = try AVAudioFile(forReading: wav)
    let format = file.processingFormat
    try #require(format.sampleRate == 16_000 && format.channelCount == 1, "need 16 kHz mono")
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
    try file.read(into: buffer)
    let channel = try #require(buffer.floatChannelData)
    let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))

    let recognizer = Qwen3ASRRecognizer(engine: .qwen3ASR1p7B, modelDirectory: model,
                                        helper: VoiceHelperConfiguration(executableURL: helper),
                                        outputScriptProvider: { .traditionalTW }, contextProvider: { "" })
    defer { recognizer.unload() }
    let started = Date()
    let text = try await recognizer.transcribe(samples)
    print("[qwen-e2e] transcription (\(String(format: "%.1f", Date().timeIntervalSince(started))) s, "
        + "audio \(String(format: "%.2f", Double(samples.count) / 16_000)) s): \(text)")
    #expect(!text.isEmpty)
    #expect(text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }, "expected Chinese characters: \(text)")
    // Simplified forms that this phrase would contain if the Taiwan conversion were skipped.
    #expect(!text.contains("气") && !text.contains("们"), "expected Traditional Chinese: \(text)")
}
