import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import XCTest

/// Real CoreML Smoke Benchmark & Integration Tests running on iOS Simulator.
/// Verifies the bundled 5-file Key2Text subset (~26.58 MiB), measures real latency (ms)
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

    func testTelemetrySoftKeyPersistenceAndDynamicDisplayTitles() throws {
        let suiteName = "com.unknowntpo.taipo.ios.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        let written = IOSKey2TextTelemetry(
            state: .ready,
            lastLatencyMs: 84.5,
            lastFootprintMB: 62.3,
            lastBeamSize: 1,
            lastCandidateCount: 1,
            supportsSoftKeyMix: true,
            lastSoftKeyCount: 17,
            updatedAt: 12345.0
        )
        settings.writeTelemetry(written)
        let readBack = settings.readTelemetry()
        XCTAssertEqual(readBack, written)

        XCTAssertEqual(IOSKey2TextEngineState.ready.displayTitle(supportsSoftKeyMix: true), "Key2Text v3 軟鍵就緒")
        XCTAssertEqual(IOSKey2TextEngineState.ready.displayTitle(supportsSoftKeyMix: false), "Key2Text v2.0 就緒")
        XCTAssertEqual(IOSKey2TextEngineState.unloaded.displayTitle(supportsSoftKeyMix: true), "Key2Text v3 待命（懶載入）")
        XCTAssertEqual(IOSKey2TextEngineState.unloaded.displayTitle(supportsSoftKeyMix: false), "Key2Text v2.0 待命（懶載入）")
    }

    func testCoreMLSmokeBenchmarkBeam1AndBeam2() throws {
        let baselineMiB = iosPhysFootprintMiB()
        let engine = IOSKey2TextEngine(settings: nil)
        XCTAssertTrue(engine.isModelBundled)
        XCTAssertFalse(engine.supportsSoftKeyMix)

        struct SmokeCase {
            let name: String
            let keys: String
            let beam1MustContain: [String]
            let beam2MustContain: [String]
            let legacyOnly: Bool
        }

        // Warm-up load on first conversion
        let warmup = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        XCTAssertFalse(warmup.text.isEmpty)
        let modelDir = try XCTUnwrap(IOSKey2TextEngine.bundledModelDirectory)
        let bundledConfig = try Key2TextConfig.load(modelDir.appendingPathComponent(Key2TextModelFiles.config))
        let expectsSoftKey = (bundledConfig.softKeyInput == true)
        XCTAssertEqual(IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix(directory: modelDir), expectsSoftKey)
        XCTAssertEqual(engine.supportsSoftKeyMix, expectsSoftKey)
        let afterLoadMiB = iosPhysFootprintMiB()
        print(String(format: "[IOS_BENCH] supports_soft_key_mix=%@ footprint_baseline_mib=%.2f footprint_after_load_mib=%.2f warmup_ms=%.1f",
                     engine.supportsSoftKeyMix ? "true" : "false", baselineMiB, afterLoadMiB, warmup.latencyMs))

        let allCases: [SmokeCase] = [
            SmokeCase(name: "pure_zh_short", keys: "u b06d83y94", beam1MustContain: ["依然卡在"], beam2MustContain: ["依然卡在"], legacyOnly: false),
            SmokeCase(name: "pure_zh_sentence", keys: "ji3u3ru/ ru4tj 5k4zp4gk4ru42;304xk7", beam1MustContain: ["設計"], beam2MustContain: ["設計"], legacyOnly: false),
            SmokeCase(name: "zh_en_deploy", keys: "ji3ap7rup wu0 ul41j4gj3 api 2l4 prod", beam1MustContain: ["api"], beam2MustContain: ["api"], legacyOnly: false),
            SmokeCase(name: "zh_en_mixed_md", keys: "give me g4283 md file", beam1MustContain: ["md file"], beam2MustContain: ["md file"], legacyOnly: false),
            SmokeCase(
                name: "zh_en_consumer_group",
                keys: "consumer group u b06d83y94",
                beam1MustContain: engine.supportsSoftKeyMix ? ["group", "依然卡在"] : ["consumer group"],
                beam2MustContain: ["consumer group"],
                legacyOnly: false
            ),
            SmokeCase(name: "zh_en_rate_limit", keys: "ru8 g;4 rate limit", beam1MustContain: ["rate limit"], beam2MustContain: ["rate limit"], legacyOnly: false),
            SmokeCase(name: "same_slot_overwrite", keys: "vu04y.94", beam1MustContain: ["現在"], beam2MustContain: ["現在"], legacyOnly: true),
        ]
        let cases = allCases.filter { !($0.legacyOnly && engine.supportsSoftKeyMix) }

        if engine.supportsSoftKeyMix {
            // Live soft-key border-slip rescue on 41-key Zhuyin: w961o3wu0 fu4cp3cl3 -> e862o3wu0 fu4cp3cl3
            let width = 402.0
            let gridKeys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
            let unitW = GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: width)
            let keyH = GboardZhuyinGeometry.keyHeight
            let byChar = Dictionary(uniqueKeysWithValues: gridKeys.map { ($0.char, $0) })
            let intended = "w961o3wu0 fu4cp3cl3"
            let slips: [Int: Character] = [0: "e", 1: "8", 3: "2"]
            var obsChars: [Character] = []
            var softKeys: [Key2TextSoftKey] = []
            for (idx, ch) in intended.enumerated() {
                if ch == " " {
                    obsChars.append(" ")
                    softKeys.append(.oneHot(" "))
                    continue
                }
                let src = try XCTUnwrap(byChar[ch])
                let tx: Double
                let ty: Double
                if let nbrCh = slips[idx], let nbr = byChar[nbrCh] {
                    tx = src.frame.midX + 0.58 * (nbr.frame.midX - src.frame.midX)
                    ty = src.frame.midY + 0.58 * (nbr.frame.midY - src.frame.midY)
                } else {
                    tx = src.frame.midX
                    ty = src.frame.midY
                }
                let nearest = try XCTUnwrap(InvisibleTouchResolver.geometricKey(atX: tx, y: ty, keys: gridKeys))
                let sk = try XCTUnwrap(SpatialTouchNormalizer.computeTopKSoftKeys(
                    x: tx, y: ty, keys: gridKeys, unitKeyWidth: unitW, keyHeight: keyH
                ))
                obsChars.append(nearest.char)
                softKeys.append(sk)
            }
            let obsKeys = String(obsChars)
            XCTAssertEqual(obsKeys, "e862o3wu0 fu4cp3cl3")
            let nilConv = try XCTUnwrap(engine.convertSync(keys: obsKeys, softKeys: nil, beamSize: 1, timeout: 10.0))
            XCTAssertEqual(nilConv.softKeyCount, 0)
            XCTAssertEqual(engine.currentTelemetry().lastSoftKeyCount, 0)
            let softConv = try XCTUnwrap(engine.convertSync(keys: obsKeys, softKeys: softKeys, beamSize: 1, timeout: 10.0))
            print(String(format: "[IOS_BENCH] soft_key_rescue obs=%@ nil=%@ soft=%@ soft_keys=%d latency_ms=%.1f",
                         obsKeys, nilConv.text, softConv.text, softConv.softKeyCount, softConv.latencyMs))
            XCTAssertNotEqual(nilConv.text, "台北天氣很好")
            XCTAssertEqual(softConv.text, "台北天氣很好")
            let expectedSoftKeyCount = obsKeys.filter { $0 != " " }.count
            XCTAssertEqual(softConv.softKeyCount, expectedSoftKeyCount)
            XCTAssertTrue(engine.currentTelemetry().supportsSoftKeyMix)
            XCTAssertEqual(engine.currentTelemetry().lastSoftKeyCount, expectedSoftKeyCount)
        }

        var peakBeam1MiB = afterLoadMiB
        var beam1Latencies: [Double] = []
        for item in cases {
            let conv = try XCTUnwrap(engine.convertSync(keys: item.keys, beamSize: 1, timeout: 10.0),
                                     "Beam=1 failed for \(item.name)")
            XCTAssertFalse(conv.text.isEmpty)
            for expected in item.beam1MustContain {
                XCTAssertTrue(conv.text.contains(expected),
                              "Beam=1 \(item.name): expected '\(expected)' in '\(conv.text)'")
            }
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
            for expected in item.beam2MustContain {
                XCTAssertTrue(conv.text.contains(expected),
                              "Beam=2 \(item.name): expected '\(expected)' in '\(conv.text)'")
            }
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
