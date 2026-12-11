import CoreML
import Foundation
import Testing
import TaipoIME
import TaipoKey2Text
@testable import TaipoKey2TextCoreML

// Spec 046: CoreML-specific behavioral tests for KB5 (default .cpuOnly on CoreMLKey2TextNetwork &
// Key2TextConverter.load) and KB18 (gatherLanes, topKBatch, validatedBatchSize, and real B4 model).

private let default5FileModelDir = Key2TextModelFiles.defaultDirectory()
private let localB4ModelDir: URL = {
    if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_B4_DIR"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
    }
    let sibling = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("colab-ft/private/training/typing/runs/stage2_3m/coreml_v2/int4_mixed_b4", isDirectory: true)
    if FileManager.default.fileExists(atPath: sibling.appendingPathComponent(Key2TextModelFiles.decoderB4).path) {
        return sibling
    }
    return default5FileModelDir
}()

private let localSoftKeyMixModelDir: URL = {
    if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_SOFTKEY_DIR"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
    }
    return URL(fileURLWithPath: "/tmp/spatial-key2text-stage2b-coreml/soft_key_mix/int4_mixed", isDirectory: true)
}()

@Suite(.serialized) struct CoreMLKey2TextTests {
    @Test("KB5: Key2TextComputeUnits.default is .cpuOnly and Key2TextConverter.load defaults to .cpuOnly while honoring explicit .cpuAndNeuralEngine override")
    func coreMLComputeUnitsDefaultBehavior() throws {
        // Always runs (even without local models in CI):
        #expect(Key2TextComputeUnits.default == .cpuOnly)
        #expect(Key2TextComputeUnits.default.coreML == .cpuOnly)
        #expect(Key2TextComputeUnits.cpuAndNeuralEngine.coreML == .cpuAndNeuralEngine)
        #expect(Key2TextComputeUnits.allCases == [.cpuAndNeuralEngine, .cpuOnly])

        // Real-model behavioral verification when the 5-file model is present locally:
        guard Key2TextModelFiles.missing(in: default5FileModelDir).isEmpty else { return }
        let defaultConverter = try Key2TextConverter.load(directory: default5FileModelDir)
        let defaultNet = try #require(defaultConverter.network as? CoreMLKey2TextNetwork)
        #expect(defaultNet.computeUnits == .cpuOnly)

        let overrideConverter = try Key2TextConverter.load(directory: default5FileModelDir, computeUnits: .cpuAndNeuralEngine)
        let overrideNet = try #require(overrideConverter.network as? CoreMLKey2TextNetwork)
        #expect(overrideNet.computeUnits == .cpuAndNeuralEngine)
    }

    @Test("KB18: CoreML gatherLanes reorders 5D KV-cache lanes accurately and topKBatch extracts per-lane log-probs for Float16 and Float32")
    func coreMLBatchedTensorHelpers() throws {
        // 1. gatherLanes: 5D Float16 [4, 1, 1, 2, 2] with distinct values per lane.
        let shape: [NSNumber] = [4, 1, 1, 2, 2]
        let src = try MLMultiArray(shape: shape, dataType: .float16)
        let dst = try MLMultiArray(shape: shape, dataType: .float16)
        let srcPtr = src.dataPointer.assumingMemoryBound(to: Float16.self)
        let stride0 = src.strides[0].intValue
        for lane in 0 ..< 4 {
            for offset in 0 ..< 4 {
                srcPtr[lane * stride0 + offset] = Float16(Float(lane * 10 + offset + 1))
            }
        }
        try CoreMLKey2TextNetwork.gatherLanes(from: src, into: dst, parentIndices: [2, 0, 2, 1])
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float16.self)
        let dstStride0 = dst.strides[0].intValue
        let expectedParents = [2, 0, 2, 1]
        for (dstLane, parent) in expectedParents.enumerated() {
            for offset in 0 ..< 4 {
                #expect(dstPtr[dstLane * dstStride0 + offset] == Float16(Float(parent * 10 + offset + 1)))
            }
        }

        // 2. topKBatch on Float16 [4, 8] and Float32 [4, 8] logits.
        for dataType: MLMultiArrayDataType in [.float16, .float32] {
            let logits = try MLMultiArray(shape: [4, 8], dataType: dataType)
            let rowStride = logits.strides[0].intValue
            for lane in 0 ..< 4 {
                let bestIdx = 5 + (lane % 3)  // 5, 6, 7, 5 (all non-banned)
                for v in 0 ..< 8 {
                    let val: Float = v == bestIdx ? 5.0 : (v <= 4 && v != 2 ? 99.0 : 0.0)
                    if dataType == .float16 {
                        logits.dataPointer.assumingMemoryBound(to: Float16.self)[lane * rowStride + v] = Float16(val)
                    } else {
                        logits.dataPointer.assumingMemoryBound(to: Float.self)[lane * rowStride + v] = val
                    }
                }
            }
            let batchTop = try CoreMLKey2TextNetwork.topKBatch(logits, activeCount: 3, vocab: 8, k: 2)
            #expect(batchTop.count == 3)
            #expect(batchTop[0].first?.id == 5)
            #expect(batchTop[1].first?.id == 6)
            #expect(batchTop[2].first?.id == 7)
            #expect(batchTop.allSatisfy { $0.allSatisfy { $0.logProb.isFinite && $0.logProb <= 0 } })
        }
    }

    @Test("KB18: real CoreML SharedDecoderStepB4.mlmodelc auto-detects batch=4, validates shapes, and matches sequential decoding (skipped when B4 absent)",
          .enabled(if: FileManager.default.fileExists(atPath: localB4ModelDir.appendingPathComponent(Key2TextModelFiles.decoderB4).path)))
    func realCoreMLB4EndToEnd() throws {
        let b4Converter = try Key2TextConverter.load(directory: localB4ModelDir)
        let b4Net = try #require(b4Converter.network as? CoreMLKey2TextNetwork)
        #expect(b4Net.computeUnits == .cpuOnly)
        #expect(b4Net.supportsBatchedBeam)
        #expect(b4Net.batchedBeamSize == 4)
        #expect(CoreMLKey2TextNetwork.validatedBatchSize(for: b4Net.decoder, config: b4Net.config) == nil)
        let b4Model = try #require(b4Net.decoderB4)
        #expect(CoreMLKey2TextNetwork.validatedBatchSize(for: b4Model, config: b4Net.config) == 4)

        let keys = "consumer group u b06d83y94"
        let b4Candidates = try b4Converter.convertTopK(keys, beamSize: 4)
        #expect((1 ... 4).contains(b4Candidates.count))
        #expect(b4Candidates.first?.text.contains("consumer group") == true)
        #expect(b4Candidates.allSatisfy { !$0.text.isEmpty && $0.score.isFinite })
        #expect(Set(b4Candidates.map(\.text)).count == b4Candidates.count)

        // Greedy still works identically via b1 decoder.
        let greedy = try b4Converter.convert("u b06d83y94")
        #expect(greedy == "依然卡在")

        // Stage an isolated 5-file directory (symlinking only the required base files from
        // localB4ModelDir, omitting SharedDecoderStepB4.mlmodelc) so sequential fallback is
        // verified even when defaultDirectory() also has SharedDecoderStepB4.mlmodelc installed.
        let fm = FileManager.default
        let staged5FileDir = fm.temporaryDirectory
            .appendingPathComponent("taipo-kb18-5file-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staged5FileDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staged5FileDir) }
        for name in Key2TextModelFiles.all {
            let src = localB4ModelDir.appendingPathComponent(name)
            let dst = staged5FileDir.appendingPathComponent(name)
            try fm.createSymbolicLink(at: dst, withDestinationURL: src)
        }
        let b1Converter = try Key2TextConverter.load(directory: staged5FileDir)
        let b1Net = try #require(b1Converter.network as? CoreMLKey2TextNetwork)
        #expect(!b1Net.supportsBatchedBeam)
        let b1Candidates = try b1Converter.convertTopK(keys, beamSize: 4)
        #expect(b4Candidates.first?.text == b1Candidates.first?.text)
    }

    @Test("TN4: real CoreML model does not leak Zhuyin tone digits (3/4/6/7) before English/numbers and preserves English/number controls",
          .enabled(if: Key2TextModelFiles.missing(in: default5FileModelDir).isEmpty))
    func realCoreMLNoToneDigitLeakBeforeEnglishOrNumbers() throws {
        let converter = try Key2TextConverter.load(directory: default5FileModelDir)

        // Owner's 4 real mixed-language sentences: none may leak the preceding Zhuyin tone digit.
        let r1 = try converter.convertTopK("ru8 g;4 rate limit", beamSize: 4)
        let t1 = try #require(r1.first?.text)
        #expect(!t1.contains("4"), "must not leak tone 4: \(t1)")
        #expect(t1.contains("rate limit"), "must keep English phrase: \(t1)")

        let r2 = try converter.convertTopK("2k7 memory leak", beamSize: 4)
        let t2 = try #require(r2.first?.text)
        #expect(!t2.contains("7"), "must not leak tone 7: \(t2)")
        #expect(t2.contains("memory leak"), "must keep English phrase: \(t2)")

        let r3 = try converter.convertTopK("ru,3rm,6j06 conflict", beamSize: 4)
        let t3 = try #require(r3.first?.text)
        #expect(!t3.contains("6"), "must not leak tone 6: \(t3)")
        #expect(t3.contains("conflict"), "must keep English word: \(t3)")

        let r3Typo = try converter.convertTopK("r,3r,6j06 conflict", beamSize: 4)
        let t3Typo = try #require(r3Typo.first?.text)
        #expect(!t3Typo.contains("6"), "must not leak tone 6 even with dropped medial: \(t3Typo)")
        #expect(t3Typo.contains("conflict"), "must keep English word: \(t3Typo)")

        let r4 = try converter.convertTopK("yj/3ej/4 100 m06", beamSize: 4)
        let t4 = try #require(r4.first?.text)
        #expect(!t4.contains("4 "), "must not leak tone 4 before 100: \(t4)")
        #expect(t4.contains("100"), "must preserve 100: \(t4)")

        // Controls: genuine English + numbers must stay intact.
        for control in ["v4 test", "HTTP 404", "mp3 player"] {
            let out = try converter.convertTopK(control, beamSize: 4).first?.text
            #expect(out == control, "control '\(control)' must remain intact, got \(out ?? "nil")")
        }
    }

    @Test("Soft-key tensor packing writes [1, encLen, 3] IDs/probs for Float16/Float32, one-hot falls back on nil or mismatch, and keeps padding zeroed")
    func coreMLSoftKeyPacking() throws {
        let keyIDs: [Int32] = [1, 73, 86, 2] // <bos>, 'e', 'r', <eos>
        let s1 = Key2TextEncodedSoftKey(id0: 73, id1: 86, id2: 72, prob0: 0.69, prob1: 0.30, prob2: 0.01)
        let s2 = Key2TextEncodedSoftKey(id0: 86, id1: 73, id2: 88, prob0: 0.55, prob1: 0.40, prob2: 0.05)
        let aligned: [Key2TextEncodedSoftKey] = [.oneHot(id: 1), s1, s2, .oneHot(id: 2)]

        for dtype: MLMultiArrayDataType in [.float16, .float32] {
            let idsArr = try CoreMLKey2TextNetwork.array([1, 8, 3], .int32, fill: 0)
            let probsArr = try CoreMLKey2TextNetwork.array([1, 8, 3], dtype, fill: 0)
            try CoreMLKey2TextNetwork.fillSoftKeyInputs(
                idsArray: idsArr,
                probsArray: probsArr,
                keyIDs: keyIDs,
                softKeys: aligned
            )

            func readID(_ arr: MLMultiArray, _ t: Int, _ k: Int) -> Int32 {
                let idx = t * arr.strides[1].intValue + k * arr.strides[2].intValue
                return arr.dataPointer.assumingMemoryBound(to: Int32.self)[idx]
            }
            func readProb(_ arr: MLMultiArray, _ t: Int, _ k: Int) -> Float {
                let idx = t * arr.strides[1].intValue + k * arr.strides[2].intValue
                if dtype == .float16 {
                    return Float(arr.dataPointer.assumingMemoryBound(to: Float16.self)[idx])
                }
                return arr.dataPointer.assumingMemoryBound(to: Float.self)[idx]
            }

            let tol: Float = dtype == .float16 ? 1e-3 : 1e-6
            // BOS (t=0) and EOS (t=3) are one-hot [bos/eos, 0, 0] with [1.0, 0.0, 0.0]
            #expect(readID(idsArr, 0, 0) == 1 && readID(idsArr, 0, 1) == 0 && readID(idsArr, 0, 2) == 0)
            #expect(readProb(probsArr, 0, 0) == 1.0 && readProb(probsArr, 0, 1) == 0.0 && readProb(probsArr, 0, 2) == 0.0)
            #expect(readID(idsArr, 3, 0) == 2 && readID(idsArr, 3, 1) == 0 && readID(idsArr, 3, 2) == 0)
            #expect(readProb(probsArr, 3, 0) == 1.0 && readProb(probsArr, 3, 1) == 0.0 && readProb(probsArr, 3, 2) == 0.0)

            // Valid inner positions t=1 and t=2 match s1 and s2
            #expect(readID(idsArr, 1, 0) == 73 && readID(idsArr, 1, 1) == 86 && readID(idsArr, 1, 2) == 72)
            #expect(abs(readProb(probsArr, 1, 0) - 0.69) < tol)
            #expect(abs(readProb(probsArr, 1, 1) - 0.30) < tol)
            #expect(abs(readProb(probsArr, 1, 2) - 0.01) < tol)

            #expect(readID(idsArr, 2, 0) == 86 && readID(idsArr, 2, 1) == 73 && readID(idsArr, 2, 2) == 88)
            #expect(abs(readProb(probsArr, 2, 0) - 0.55) < tol)
            #expect(abs(readProb(probsArr, 2, 1) - 0.40) < tol)
            #expect(abs(readProb(probsArr, 2, 2) - 0.05) < tol)

            // PAD positions (t=4..7) are strictly [0, 0, 0] and [0.0, 0.0, 0.0]
            for t in 4 ..< 8 {
                for k in 0 ..< 3 {
                    #expect(readID(idsArr, t, k) == 0)
                    #expect(readProb(probsArr, t, k) == 0.0)
                }
            }

            // Both nil and mismatched lengths fail closed to exact one-hot on keyIDs + zero padding
            let fallbackInputs: [[Key2TextEncodedSoftKey]?] = [nil, [s1, s2], [.oneHot(id: 1), s1, s2, .oneHot(id: 2), s1]]
            for candidateSoft in fallbackInputs {
                let fbIDs = try CoreMLKey2TextNetwork.array([1, 8, 3], .int32, fill: 0)
                let fbProbs = try CoreMLKey2TextNetwork.array([1, 8, 3], dtype, fill: 0)
                try CoreMLKey2TextNetwork.fillSoftKeyInputs(
                    idsArray: fbIDs,
                    probsArray: fbProbs,
                    keyIDs: keyIDs,
                    softKeys: candidateSoft
                )
                for (t, expectedID) in keyIDs.enumerated() {
                    #expect(readID(fbIDs, t, 0) == expectedID)
                    #expect(readID(fbIDs, t, 1) == 0 && readID(fbIDs, t, 2) == 0)
                    #expect(readProb(fbProbs, t, 0) == 1.0)
                    #expect(readProb(fbProbs, t, 1) == 0.0 && readProb(fbProbs, t, 2) == 0.0)
                }
                for t in keyIDs.count ..< 8 {
                    for k in 0 ..< 3 {
                        #expect(readID(fbIDs, t, k) == 0)
                        #expect(readProb(fbProbs, t, k) == 0.0)
                    }
                }
            }
        }
    }

    @Test("Real CoreML SoftKeyMix model auto-detects soft_key_ids/probs, preserves Mac clean parity, and rescues both 41-key Zhuyin and 26-key English border slips (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: localSoftKeyMixModelDir).isEmpty))
    func realCoreMLSoftKeyMixEndToEnd() throws {
        // Positive control: discrete v2.0 model (when installed locally) must report supportsSoftKeyMix == false.
        if Key2TextModelFiles.missing(in: default5FileModelDir).isEmpty {
            let v2Converter = try Key2TextConverter.load(directory: default5FileModelDir)
            let v2Net = try #require(v2Converter.network as? CoreMLKey2TextNetwork)
            #expect(!v2Net.supportsSoftKeyMix)
        }

        let converter = try Key2TextConverter.load(directory: localSoftKeyMixModelDir)
        let net = try #require(converter.network as? CoreMLKey2TextNetwork)
        #expect(net.computeUnits == .cpuOnly)
        #expect(net.supportsSoftKeyMix)
        #expect(converter.supportsSoftKeyMix)

        // 1. Mac clean parity: softKeys == nil must equal explicit all-.oneHot bit-for-bit.
        let cleanKeys = "u b06d83y94"
        let nilIDs = try converter.decodeIDs(cleanKeys, softKeys: nil)
        let oneHotSoft = cleanKeys.map { Key2TextSoftKey.oneHot($0) }
        let oneHotIDs = try converter.decodeIDs(cleanKeys, softKeys: oneHotSoft)
        #expect(nilIDs == oneHotIDs)
        let nilText = try converter.convert(cleanKeys, softKeys: nil)
        let oneHotText = try converter.convert(cleanKeys, softKeys: oneHotSoft)
        #expect(nilText == oneHotText)
        #expect(!nilText.isEmpty)

        // Helper to simulate exact border-slip taps on either 41-key Zhuyin or 26-key English geometry.
        let width = 402.0
        let zhKeys = GboardZhuyinGeometry.makeKeys(keyboardWidth: width)
        let zhUnitW = GboardZhuyinGeometry.unitKeyWidth(forKeyboardWidth: width)
        let zhKeyH = GboardZhuyinGeometry.keyHeight
        let zhByChar = Dictionary(uniqueKeysWithValues: zhKeys.map { ($0.char, $0) })

        let enKeys = GboardEnglishGeometry.makeKeys(keyboardWidth: width)
        let enUnitW = GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: width)
        let enKeyH = GboardEnglishGeometry.keyHeight
        let enByChar = Dictionary(uniqueKeysWithValues: enKeys.map { ($0.char, $0) })

        func simulateSequence(
            intended: String,
            englishIndices: Set<Int>,
            slips: [Int: Character]
        ) throws -> (obsKeys: String, softKeys: [Key2TextSoftKey]) {
            var obsChars: [Character] = []
            var softList: [Key2TextSoftKey] = []
            for (idx, ch) in intended.enumerated() {
                if ch == " " {
                    obsChars.append(" ")
                    softList.append(.oneHot(" "))
                    continue
                }
                let isEn = englishIndices.contains(idx)
                let grid = isEn ? enKeys : zhKeys
                let map = isEn ? enByChar : zhByChar
                let unitW = isEn ? enUnitW : zhUnitW
                let keyH = isEn ? enKeyH : zhKeyH
                let lower = Character(String(ch).lowercased())
                guard let src = map[lower] else {
                    obsChars.append(ch)
                    softList.append(.oneHot(ch))
                    continue
                }
                let tx: Double
                let ty: Double
                if let nbrChar = slips[idx], let nbr = map[nbrChar] {
                    tx = src.frame.midX + 0.58 * (nbr.frame.midX - src.frame.midX)
                    ty = src.frame.midY + 0.58 * (nbr.frame.midY - src.frame.midY)
                } else {
                    tx = src.frame.midX
                    ty = src.frame.midY
                }
                let nearest = try #require(InvisibleTouchResolver.geometricKey(atX: tx, y: ty, keys: grid))
                var sk = try #require(SpatialTouchNormalizer.computeTopKSoftKeys(
                    x: tx, y: ty, keys: grid, unitKeyWidth: unitW, keyHeight: keyH
                ))
                if ch.isUppercase && nearest.char.isLetter {
                    obsChars.append(Character(String(nearest.char).uppercased()))
                    sk = sk.uppercasedLetters()
                } else {
                    obsChars.append(nearest.char)
                }
                softList.append(sk)
            }
            return (String(obsChars), softList)
        }

        // 2a. 41-key Zhuyin border-slip rescue
        let zhProbes: [(name: String, intended: String, slips: [Int: Character])] = [
            ("zh_taipei_weather", "w961o3wu0 fu4cp3cl3", [0: "e", 1: "8", 3: "2"]),
            ("zh_gege_vs_keke", "ek ek ", [0: "d", 3: "d"]),
        ]
        var zhRescued = 0
        for probe in zhProbes {
            let sim = try simulateSequence(intended: probe.intended, englishIndices: [], slips: probe.slips)
            let cleanDecoded = try converter.convert(probe.intended, softKeys: nil)
            let nilDecoded = try converter.convert(sim.obsKeys, softKeys: nil)
            let softDecoded = try converter.convert(sim.obsKeys, softKeys: sim.softKeys)
            let softBeam = try converter.convertTopK(sim.obsKeys, softKeys: sim.softKeys, beamSize: 2)
            #expect(!softBeam.isEmpty)
            if softDecoded == cleanDecoded && softDecoded != nilDecoded {
                zhRescued += 1
            }
            print("[SOFTKEY_SMOKE] case=\(probe.name) clean=\(cleanDecoded) obs=\(sim.obsKeys) nil=\(nilDecoded) soft=\(softDecoded)")
        }
        #expect(zhRescued == zhProbes.count, "SoftKeyMix must rescue all 41-key Zhuyin border-slip probes vs nil")

        // 2b. 26-key English border-slip rescue in mixed Taiwan zh-TW + EN sentences
        let enSentence1 = "5k4ek7 bug u/ d9 g4 race condition"
        let enIndices1 = Set(enSentence1.enumerated().compactMap { idx, _ -> Int? in
            // "bug" (7..9), "race" (20..23), "condition" (25..33)
            ((7...9).contains(idx) || (20...23).contains(idx) || (25...33).contains(idx)) ? idx : nil
        })
        let simEn1 = try simulateSequence(
            intended: enSentence1,
            englishIndices: enIndices1,
            slips: [22: "f", 31: "u"] // race->rafe, condition->condituon
        )
        let en1Nil = try converter.convert(simEn1.obsKeys, softKeys: nil)
        let en1Soft = try converter.convert(simEn1.obsKeys, softKeys: simEn1.softKeys)
        print("[SOFTKEY_SMOKE] case=en_race_condition obs=\(simEn1.obsKeys) nil=\(en1Nil) soft=\(en1Soft)")

        let enSentence2 = "vu0 1j4gj3 staging"
        let enIndices2 = Set(11 ..< enSentence2.count) // "staging"
        let simEn2 = try simulateSequence(
            intended: enSentence2,
            englishIndices: enIndices2,
            slips: [13: "s", 16: "b"] // staging -> stsgibg (a->s, n->b)
        )
        let en2Nil = try converter.convert(simEn2.obsKeys, softKeys: nil)
        let en2Soft = try converter.convert(simEn2.obsKeys, softKeys: simEn2.softKeys)
        print("[SOFTKEY_SMOKE] case=en_staging obs=\(simEn2.obsKeys) nil=\(en2Nil) soft=\(en2Soft)")

        let en1Correct = en1Soft.contains("race condition")
        let en2Correct = en2Soft.contains("staging")
        #expect(en1Correct && en2Correct, "SoftKeyMix must decode 26-key English border-slip probes accurately (en1=\(en1Soft), en2=\(en2Soft))")
    }
}
