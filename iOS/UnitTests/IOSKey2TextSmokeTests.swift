import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import XCTest

/// Real CoreML Smoke Benchmark & Integration Tests running on iOS Simulator.
/// Verifies the bundled 5-file Key2Text v2.0 subset (~26.57 MiB), measures real latency (ms)
/// and `phys_footprint` (MiB) for Beam=1 (Greedy) and Beam=2, and tests memory-warning unload.
final class IOSKey2TextSmokeTests: XCTestCase {
    private final class MockTarget: TextTarget {
        var text = ""
        var marked = ""
        func insert(_ string: String) { text += string }
        func setMarked(_ string: String) { marked = string }
        func unmark() { text += marked; marked = "" }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    func testBundledModelSubsetExcludesDesktopB4() throws {
        let modelDir = try XCTUnwrap(IOSKey2TextEngine.bundledModelDirectory, "Bundled key2text-v2 folder missing from TaipoKey2TextCoreML.framework")
        XCTAssertTrue(Key2TextModelFiles.missing(in: modelDir).isEmpty)

        // Explicitly verify desktop-only SharedDecoderStepB4.mlmodelc is NOT shipped in iOS bundle.
        let b4Path = modelDir.appendingPathComponent(Key2TextModelFiles.decoderB4).path
        XCTAssertFalse(FileManager.default.fileExists(atPath: b4Path), "Desktop-only SharedDecoderStepB4.mlmodelc must not be bundled in iOS")

        let sizeMiB = try XCTUnwrap(IOSKey2TextEngine.bundledModelSizeMiB(directory: modelDir))
        XCTAssertGreaterThan(sizeMiB, 20.0)
        XCTAssertLessThan(sizeMiB, 32.0)
        print(String(format: "[IOS_BENCH] bundled_model_size_mib=%.2f", sizeMiB))
    }

    func testCoreMLSmokeBenchmarkBeam1AndBeam2() throws {
        let baselineMiB = iosPhysFootprintMiB()
        let engine = IOSKey2TextEngine(settings: nil)
        XCTAssertTrue(engine.isModelBundled)

        let cases: [(name: String, keys: String, mustContain: String)] = [
            ("pure_zh_short", "u b06d83y94", "依然卡在"),
            ("pure_zh_sentence", "ji3u3ru/ ru4tj 5k4zp4gk4ru42;304xk7", "設計"),
            ("zh_en_deploy", "ji3ap7rup wu0 ul41j4gj3 api 2l4 prod", "api"),
            ("zh_en_mixed_md", "give me g4283 md file", "md file"),
            ("zh_en_consumer_group", "consumer group u b06d83y94", "consumer group"),
            ("zh_en_rate_limit", "ru8 g;4 rate limit", "rate limit"),
            ("same_slot_overwrite", "vu04y.94", "現在"),
        ]

        // Warm-up load on first conversion
        let warmup = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        XCTAssertFalse(warmup.text.isEmpty)
        let afterLoadMiB = iosPhysFootprintMiB()
        print(String(format: "[IOS_BENCH] footprint_baseline_mib=%.2f footprint_after_load_mib=%.2f warmup_ms=%.1f",
                     baselineMiB, afterLoadMiB, warmup.latencyMs))

        var peakBeam1MiB = afterLoadMiB
        var beam1Latencies: [Double] = []
        for item in cases {
            let conv = try XCTUnwrap(engine.convertSync(keys: item.keys, beamSize: 1, timeout: 10.0),
                                     "Beam=1 failed for \(item.name)")
            XCTAssertFalse(conv.text.isEmpty)
            XCTAssertTrue(conv.text.contains(item.mustContain),
                          "Beam=1 \(item.name): expected '\(item.mustContain)' in '\(conv.text)'")
            beam1Latencies.append(conv.latencyMs)
            peakBeam1MiB = max(peakBeam1MiB, conv.footprintMiB)
            print(String(format: "[IOS_BENCH] beam=1 case=%@ latency_ms=%.1f footprint_mib=%.2f out=%@",
                         item.name, conv.latencyMs, conv.footprintMiB, conv.text))
        }

        // Beam=2 comparison
        var peakBeam2MiB = peakBeam1MiB
        var beam2Latencies: [Double] = []
        for item in cases {
            let conv = try XCTUnwrap(engine.convertSync(keys: item.keys, beamSize: 2, timeout: 10.0),
                                     "Beam=2 failed for \(item.name)")
            XCTAssertFalse(conv.text.isEmpty)
            XCTAssertTrue(conv.text.contains(item.mustContain),
                          "Beam=2 \(item.name): expected '\(item.mustContain)' in '\(conv.text)'")
            beam2Latencies.append(conv.latencyMs)
            peakBeam2MiB = max(peakBeam2MiB, conv.footprintMiB)
            print(String(format: "[IOS_BENCH] beam=2 case=%@ latency_ms=%.1f footprint_mib=%.2f n_cand=%d out=%@",
                         item.name, conv.latencyMs, conv.footprintMiB, conv.candidates.count, conv.text))
        }

        let avgB1 = beam1Latencies.reduce(0, +) / Double(beam1Latencies.count)
        let avgB2 = beam2Latencies.reduce(0, +) / Double(beam2Latencies.count)
        print(String(format: "[IOS_BENCH] summary beam1_avg_ms=%.1f beam1_peak_mib=%.2f beam2_avg_ms=%.1f beam2_peak_mib=%.2f",
                     avgB1, peakBeam1MiB, avgB2, peakBeam2MiB))

        // Verify KeyboardBridge + CompositionSession whole-sentence integration with real Key2Text output.
        let target = MockTarget()
        let tempUserDict = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-ios-smoke-\(UUID().uuidString).json")
        let decoder = try Decoder(lexicon: Lexicon.bundled(), userDictionaryURL: tempUserDict)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { false },
            wholeSentenceKey2Text: { true }
        )
        let bridge = KeyboardBridge(session: session, target: target)
        for ch in "ji3ap7rup wu0 ul41j4gj3 api 2l4 prod" {
            let key: Key = ch == " " ? .space : .char(ch)
            bridge.press(key)
        }
        let input = session.key2TextInput
        let converted = try XCTUnwrap(engine.convertSync(keys: input, beamSize: 1, timeout: 10.0))
        XCTAssertTrue(bridge.insertGenerated(converted.candidateTexts, ifBuffer: input))
        XCTAssertTrue(target.marked.contains("api"))
        bridge.press(Key.enter)
        XCTAssertTrue(target.text.contains("api"))
        XCTAssertTrue(target.marked.isEmpty)

        // Verify didReceiveMemoryWarning unload + lazy reload on next composition.
        engine.unload(dueToMemoryWarning: true)
        XCTAssertEqual(engine.currentState, .memoryWarning)
        XCTAssertTrue(engine.isHeldByMemoryWarning)
        XCTAssertNil(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 1.0))

        engine.clearMemoryWarningHoldForNextComposition()
        XCTAssertFalse(engine.isHeldByMemoryWarning)
        let reloaded = try XCTUnwrap(engine.convertSync(keys: "u b06d83y94", beamSize: 1, timeout: 15.0))
        XCTAssertEqual(reloaded.text, "依然卡在")
    }
}
