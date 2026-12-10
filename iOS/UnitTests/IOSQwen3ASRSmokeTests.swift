import Foundation
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import TaipoOpenCC
import XCTest

/// Real Qwen3-ASR 0.6B int8 CPU smoke test running on iOS Simulator via `SherpaOnnxC` v2.0.3.
/// Uses the host Mac's local model copy (`SIMULATOR_HOST_HOME` or `TAIPO_QWEN3_ASR_MODEL_DIR`)
/// and skips gracefully via `XCTSkipUnless` when absent (e.g. CI runners without local weights).
final class IOSQwen3ASRSmokeTests: XCTestCase {
    func testShippingAppBundleExcludesSenseVoiceWeights() {
        let modelURL = Bundle.main.resourceURL?
            .appendingPathComponent("model")
            .appendingPathComponent("model.int8.onnx")
        if let modelURL {
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: modelURL.path),
                "Shipping Taipo.app must NOT bundle SenseVoice model.int8.onnx"
            )
        }
    }

    func testQwen3ASRRealLoadAndDecodeSmoke() throws {
        guard let modelDir = Self.resolveLocalHostModelDirectory() else {
            throw XCTSkip("Host Qwen3-ASR 0.6B int8 directory unavailable; skipping simulator smoke test.")
        }
        try XCTSkipUnless(
            IOSQwen3ASRModelManifest.hasAllFilesPresent(in: modelDir),
            "Local Qwen3-ASR 0.6B int8 model files not present at host path; skipping simulator smoke test."
        )

        let baselineFootprintMB = physFootprintMB()
        let transcriber = Qwen3ASRTranscriber(modelDirectory: modelDir, requireVerifiedMarker: false)
        defer { transcriber.unloadSyncForTesting() }

        let (loaded, loadMs) = transcriber.loadSyncForTesting()
        XCTAssertTrue(loaded, "SherpaOnnxCreateOfflineRecognizer failed for Qwen3-ASR 0.6B int8")
        let afterLoadFootprintMB = physFootprintMB()

        let clip = Self.loadPublicCorpusClip()
        let samples: [Float]
        let clipLabel: String
        let usedRealClip: Bool
        if let clip, !clip.samples.isEmpty {
            samples = clip.samples
            clipLabel = clip.name
            usedRealClip = true
        } else {
            // Fallback 1.5 s gentle tone if Tier 1 public corpus is not staged locally.
            samples = (0 ..< 24_000).map { i in Float(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0)) * 0.1 }
            clipLabel = "synthetic_1.5s"
            usedRealClip = false
        }

        let audioSec = Double(samples.count) / 16_000.0
        let (rawText, decodeMs) = transcriber.decodeSyncForTesting(samples)
        let afterDecodeFootprintMB = physFootprintMB()

        let converter = try OpenCCConverter.bundled()
        let twText = FillerFilter.clean(converter.convert(rawText, script: .traditionalTW))

        if usedRealClip {
            XCTAssertFalse(
                twText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                "Expected non-empty Qwen3-ASR output for public clip \(clipLabel)"
            )
        }

        transcriber.unloadSyncForTesting()
        let afterUnloadFootprintMB = physFootprintMB()
        let rtf = audioSec > 0 ? (decodeMs / 1000.0) / audioSec : 0

        print(String(
            format: "[QWEN3_SMOKE] clip=%@ audio_sec=%.2f load_ms=%.1f decode_ms=%.1f rtf=%.3f footprint_baseline_mb=%.1f footprint_after_load_mb=%.1f footprint_after_decode_mb=%.1f footprint_after_unload_mb=%.1f raw_chars=%d tw_chars=%d tw_text=%@",
            clipLabel,
            audioSec,
            loadMs,
            decodeMs,
            rtf,
            baselineFootprintMB,
            afterLoadFootprintMB,
            afterDecodeFootprintMB,
            afterUnloadFootprintMB,
            rawText.count,
            twText.count,
            twText
        ))
    }

    // MARK: - Helpers

    private static func resolveLocalHostModelDirectory() -> URL? {
        let env = ProcessInfo.processInfo.environment
        if let override = env["TAIPO_QWEN3_ASR_MODEL_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        guard let hostHome = env["SIMULATOR_HOST_HOME"], !hostHome.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: hostHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/Taipo/models/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25", isDirectory: true)
    }

    private static func loadPublicCorpusClip() -> (name: String, samples: [Float])? {
        // Resolve `iOS/Vendor/corpus/cv_0001.wav` relative to this source file without hardcoding home paths.
        let iosDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // UnitTests
            .deletingLastPathComponent()  // iOS
        let corpusDir = iosDir.appendingPathComponent("Vendor/corpus", isDirectory: true)
        let preferred = corpusDir.appendingPathComponent("cv_0001.wav")
        if FileManager.default.fileExists(atPath: preferred.path) {
            let samples = readPCM16Wav(preferred)
            if !samples.isEmpty {
                return ("cv_0001.wav", samples)
            }
        }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: corpusDir.path) else {
            return nil
        }
        for name in names.filter({ $0.hasSuffix(".wav") }).sorted() {
            let samples = readPCM16Wav(corpusDir.appendingPathComponent(name))
            if !samples.isEmpty {
                return (name, samples)
            }
        }
        return nil
    }

    private static func readPCM16Wav(_ url: URL) -> [Float] {
        guard let bytes = try? [UInt8](Data(contentsOf: url)), bytes.count > 44 else { return [] }
        var i = 12
        while i + 8 <= bytes.count {
            let id = String(bytes: bytes[i ..< i + 4], encoding: .ascii)
            let size = Int(bytes[i + 4]) | Int(bytes[i + 5]) << 8 | Int(bytes[i + 6]) << 16 | Int(bytes[i + 7]) << 24
            if id == "data" {
                let end = min(bytes.count, i + 8 + size)
                return stride(from: i + 8, to: end - 1, by: 2).map {
                    Float(Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)) / 32_768.0
                }
            }
            i += 8 + size + (size & 1)
        }
        return []
    }
}
