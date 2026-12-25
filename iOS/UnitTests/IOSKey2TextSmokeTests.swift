import Foundation
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import XCTest

/// Skips a test that needs the real default Key2Text CoreML model when it is not bundled: the public ios-sim CI job
/// (Spec 019 G42) builds without iOS/Vendor/. Every other build fails without the default model (Spec 054 Behavior 19).
/// The name is from when v4 was the default; about 200 tests and scripts/test_ci_matrix.py use it.
func requireBundledKey2TextV4() throws -> URL {
    guard let directory = IOSKey2TextEngine.bundledModelDirectory else {
        throw XCTSkip("needs iOS/Vendor/key2text-v2p9a-30k bundled (scripts/ios/prepare-assets.sh)")
    }
    return directory
}

/// Real CoreML Smoke Benchmark & Integration Tests running on iOS Simulator.
/// Verifies the bundled 5-file Key2Text subset (26.6–28.8 MiB), measures real latency (ms)
/// and `phys_footprint` (MiB) for Beam=1 (Greedy) and Beam=2, and tests memory-warning unload.
final class IOSKey2TextSmokeTests: XCTestCase {
    private final class MockTarget: TextTarget {
        var text = ""
        var marked = ""
        func insert(_ string: String) { marked = ""; text += string }
        func setMarked(_ string: String) { marked = string }
        func unmark() { text += marked; marked = "" }
        func deleteBackward() { if !text.isEmpty { text.removeLast() } }
        func moveCursor(by offset: Int) {}
    }

    func testBundledModelSubsetExcludesDesktopB4() throws {
        let modelDir = try requireBundledKey2TextV4()
        XCTAssertEqual(modelDir.lastPathComponent, "key2text-v2p9a-30k")
        XCTAssertEqual(IOSKey2TextEngine.bundledVariants, [.v2p9a, .v4], "the default and the fallback, nothing else")

        // Legacy v3.1 (key2text-v2) MUST NOT be bundled in iOS 1.0.0 (~25 MB IPA reduction).
        let legacyDir = modelDir.deletingLastPathComponent().appendingPathComponent("key2text-v2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyDir.path), "Legacy v3.1 key2text-v2 must not be bundled in iOS 1.0.0")

        for (variant, directory) in IOSKey2TextEngine.bundledModelDirectories {
            XCTAssertTrue(Key2TextModelFiles.missing(in: directory).isEmpty)
            // Explicitly verify desktop-only SharedDecoderStepB4.mlmodelc is NOT shipped in iOS bundle.
            let b4Path = directory.appendingPathComponent(Key2TextModelFiles.decoderB4).path
            XCTAssertFalse(FileManager.default.fileExists(atPath: b4Path), "Desktop-only SharedDecoderStepB4.mlmodelc must not be bundled in iOS")

            let sizeMiB = try XCTUnwrap(IOSKey2TextEngine.bundledModelSizeMiB(directory: directory))
            XCTAssertGreaterThan(sizeMiB, 20.0)
            XCTAssertLessThan(sizeMiB, 32.0)
            print(String(format: "[IOS_BENCH] %@ bundled_model_size_mib=%.2f", variant.displayTag, sizeMiB))
        }
    }

    func testBuild27L2CSelectionFallsBackWithoutChangingAppGroupPreferences() throws {
        let suite = "taipo-l2c-upgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("l2c", forKey: IOSKey2TextSettings.Keys.modelVariant)
        defaults.set(true, forKey: IOSKey2TextSettings.Keys.opaqueKeyboardCompatibility)
        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(settings.modelVariant(bundled: [.v2p9a, .v4]), .v2p9a)
        XCTAssertEqual(defaults.string(forKey: IOSKey2TextSettings.Keys.modelVariant), "l2c")
        XCTAssertTrue(settings.opaqueKeyboardCompatibility)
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

        XCTAssertEqual(IOSKey2TextEngineState.ready.displayTitle(variant: .v4), "Key2Text v4.2 就緒")
        XCTAssertEqual(IOSKey2TextEngineState.ready.displayTitle, "Key2Text 就緒")
        XCTAssertEqual(IOSKey2TextEngineState.loading.displayTitle, "Key2Text 載入中…")
        XCTAssertEqual(IOSKey2TextEngineState.unloaded.displayTitle(variant: .v4), "Key2Text v4.2 待命（懶載入）")
        XCTAssertEqual(IOSKey2TextEngineState.unloaded.displayTitle, "Key2Text 待命（懶載入）")
    }

    func testCoreMLSmokeBenchmarkBeam1AndBeam2() throws {
        _ = try requireBundledKey2TextV4()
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
            wholeSentenceKey2Text: { true },
            keepsShownTextWhileEditing: true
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

    /// Item #157: sustained typing through `IOSKey2TextEngine` (the keyboard's real path) must keep
    /// `phys_footprint` flat after warmup. Each composition types a growing prefix with rapid
    /// `convertAsync` calls (latest-wins cancellation), then commits with `convertSync`.
    /// Named `test0…` so XCTest runs it first and `empty_baseline_mb` is measured before any test
    /// in this process has loaded a Key2Text model.
    func test0SustainedTypingMemoryStability() throws {
        _ = try requireBundledKey2TextV4()
        let emptyBaseline = iosPhysFootprintMiB()
        let engine = IOSKey2TextEngine(settings: nil)
        XCTAssertTrue(engine.isModelBundled)
        let first = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        XCTAssertFalse(first.text.isEmpty)
        let afterLoad = iosPhysFootprintMiB()
        let width = 402.0
        let gridKeys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
        let unitW = GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: width)
        let byChar = Dictionary(uniqueKeysWithValues: gridKeys.map { ($0.char, $0) })
        func softKeys(_ keys: String) -> [Key2TextSoftKey] {
            keys.map { ch in
                guard let key = byChar[ch],
                      let sk = SpatialTouchNormalizer.computeTopKSoftKeys(
                          x: key.frame.midX + 0.3 * key.frame.width, y: key.frame.midY, keys: gridKeys,
                          unitKeyWidth: unitW, keyHeight: GboardZhuyinGeometry.keyHeight) else { return .oneHot(ch) }
                return sk
            }
        }
        // Longest sentence first so decode #5 already covers the worst-case shape.
        let sentences = [
            "ji3u3ru/ ru4tj 5k4zp4gk4ru42;304xk7",
            "ji3ap7rup wu0 ul41j4gj3 api 2l4 prod",
            "consumer group u b06d83y94",
            "w961o3wu0 fu4cp3cl3",
            "ru8 g;4 rate limit",
            "u b06d83y94",
        ]
        func runComposition(_ sentence: String, beam: Int, index: Int) {
            let chars = Array(sentence)
            let soft = engine.supportsSoftKeyMix && index % 2 == 0
            // Rapid prefix conversions: earlier ones are cancelled by later ones (latest wins).
            for end in stride(from: 4, to: chars.count, by: 6) {
                let prefix = String(chars[0 ..< end])
                engine.convertAsync(keys: prefix, softKeys: soft ? softKeys(prefix) : nil, beamSize: beam) { _ in }
            }
            let full = String(chars)
            _ = engine.convertSync(keys: full, softKeys: soft ? softKeys(full) : nil, beamSize: beam, timeout: 10.0)
        }

        struct Phase { var after1 = 0.0, after5 = 0.0, after50 = 0.0, after100 = 0.0, peak = 0.0, window6to15: [Double] = [], window91to100: [Double] = [] }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
        func sustained(beam: Int) -> Phase {
            var phase = Phase()
            for i in 0 ..< 100 {
                autoreleasepool { runComposition(sentences[i % sentences.count], beam: beam, index: i) }
                let now = iosPhysFootprintMiB()
                phase.peak = max(phase.peak, now)
                switch i + 1 {
                case 1: phase.after1 = now
                case 5: phase.after5 = now
                case 50: phase.after50 = now
                case 100: phase.after100 = now
                default: break
                }
                if (6 ... 15).contains(i + 1) { phase.window6to15.append(now) }
                if (91 ... 100).contains(i + 1) { phase.window91to100.append(now) }
            }
            return phase
        }

        let b1 = sustained(beam: 1)
        let b2 = sustained(beam: 2)
        var reloadFootprints: [Double] = []
        for _ in 0 ..< 10 {
            engine.unload(dueToMemoryWarning: true)
            engine.clearMemoryWarningHoldForNextComposition()
            _ = engine.convertSync(keys: "u b06d83y94", beamSize: 1, timeout: 15.0)
            reloadFootprints.append(iosPhysFootprintMiB())
        }
        print(String(format: "[IOS_MEM_AUDIT] empty_baseline_mb=%.2f after_load_mb=%.2f after_1_decode_mb=%.2f soft_key=%@",
                     emptyBaseline, afterLoad, b1.after1, engine.supportsSoftKeyMix ? "true" : "false"))
        for (name, p) in [("B1", b1), ("B2", b2)] {
            print(String(format: "[IOS_MEM_AUDIT] %@ after_1_mb=%.2f after_5_mb=%.2f after_50_mb=%.2f after_100_mb=%.2f peak_mb=%.2f delta_5_to_100_mb=%.2f median_6_15_mb=%.2f median_91_100_mb=%.2f delta_median_mb=%.6f",
                         name, p.after1, p.after5, p.after50, p.after100, p.peak, p.after100 - p.after5,
                         median(p.window6to15), median(p.window91to100), median(p.window91to100) - median(p.window6to15)))
        }
        print("[IOS_MEM_AUDIT] reload_cycles_mb=" + reloadFootprints.map { String(format: "%.1f", $0) }.joined(separator: ","))

        for p in [b1, b2] {
            XCTAssertLessThan(median(p.window91to100) - median(p.window6to15), 5.0, "sustained typing grew phys_footprint")
            XCTAssertLessThan(p.peak, 80.0, "phys_footprint peak above 80 MiB")
        }
        XCTAssertLessThan((reloadFootprints.last ?? 0) - (reloadFootprints.first ?? 0), 5.0, "unload/reload cycles grew phys_footprint")
    }
}

/// Spec 051 Behavior 12 (SE28 on iOS): forced-prefix tail regeneration through the keyboard engine.
final class IOSKey2TextPrefixRedecodeTests: XCTestCase {
    func testForcedPrefixRegenerationLatencyAndMemory() throws {
        _ = try requireBundledKey2TextV4()
        let engine = IOSKey2TextEngine(settings: nil)
        XCTAssertTrue(engine.isModelBundled)
        XCTAssertNotNil(engine.convertSync(keys: "xuvu0mup", beamSize: 1, timeout: 15.0))
        let beforePrepare = iosPhysFootprintMiB()
        engine.prepareForcedPrefix(keys: "xuvu0mup", softKeys: nil, isSecureInput: false)

        func regenerate(_ prefix: String, secure: Bool = false) -> (Key2TextPrefixedSentence?, Double) {
            let done = expectation(description: "regenerate \(prefix)")
            final class Box: @unchecked Sendable { var value: (Key2TextPrefixedSentence?, Double) = (nil, 0) }
            let box = Box()
            engine.regenerateAfterPrefixAsync(keys: "xuvu0mup", softKeys: nil, forcedPrefix: prefix,
                                              isSecureInput: secure) { sentence, ms in
                box.value = (sentence, ms)
                done.fulfill()
            }
            wait(for: [done], timeout: 15)
            return box.value
        }

        XCTAssertEqual(regenerate("離").0?.suffix, "線語音")
        XCTAssertNil(regenerate("離", secure: true).0, "Secure Input never regenerates")
        let afterFirst = iosPhysFootprintMiB()
        var samples: [Double] = []
        var footprints: [Double] = []
        for i in 0 ..< 150 {
            let (sentence, ms) = regenerate(i % 2 == 0 ? "離" : "離線")
            XCTAssertNotNil(sentence)
            samples.append(ms)
            footprints.append(iosPhysFootprintMiB())
        }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]
        func mean(_ r: ArraySlice<Double>) -> Double { r.reduce(0, +) / Double(r.count) }
        let early = mean(footprints[..<10]), mid = mean(footprints[50 ..< 60]), late = mean(footprints[140...])
        print(String(format: "[IOS_PREFIX] median_ms=%.1f p90_ms=%.1f resident_after_first_mib=%.2f mean_1_10=%.2f mean_51_60=%.2f mean_141_150=%.2f",
                     median, sorted[sorted.count * 9 / 10], afterFirst - beforePrepare, early, mid, late))
        print("[IOS_PREFIX] trajectory=" + stride(from: 0, to: 150, by: 10).map { String(format: "%.1f", footprints[$0]) }.joined(separator: ","))
        XCTAssertLessThan(median, 100, "simulator median for a warm forced-prefix decode")
        XCTAssertLessThan(late - mid, 2.0, "regenerations 51–150 must not keep growing phys_footprint")

        engine.releaseForcedPrefixResources()
        XCTAssertEqual(regenerate("離").0?.suffix, "線語音", "resources reload after release")
    }
}
