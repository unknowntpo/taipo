import CoreML
import Foundation
import Testing
import TaipoIME
import TaipoKey2Text
@testable import TaipoKey2TextCoreML

// Spec 046: CoreML-specific behavioral tests for KB5 (default .cpuOnly on CoreMLKey2TextNetwork &
// Key2TextConverter.load) and KB18 (gatherLanes, topKBatch, validatedBatchSize, and real B4 model).

private let default5FileModelDir = Key2TextModelFiles.defaultDirectory()

/// One model as an app ships it: its files, its platform token and its Beam.
struct ShippedKey2TextModel: Sendable, CustomTestStringConvertible {
    let name: String
    let directory: URL
    let domain: Key2TextDomainPrefix
    let beam: Int
    var testDescription: String { name }
}

/// TN4 runs on these. private/release/shell-slim-1p1p1-tests.sh names all three folders after it checked their files.
/// Without the variables: the installed model with the Mac setting.
private let shippedModels: [ShippedKey2TextModel] = {
    func named(_ name: String, _ variable: String, _ domain: Key2TextDomainPrefix, beam: Int) -> [ShippedKey2TextModel] {
        guard let path = ProcessInfo.processInfo.environment[variable], !path.isEmpty else { return [] }
        return [ShippedKey2TextModel(name: name, directory: URL(fileURLWithPath: path, isDirectory: true), domain: domain, beam: beam)]
    }
    let models = named("Mac", "TAIPO_KEY2TEXT_MAC_DIR", .mac, beam: 4) + named("iPhone", "TAIPO_KEY2TEXT_IOS_DIR", .ios, beam: 2)
        + named("iPhone fallback", "TAIPO_KEY2TEXT_IOS_FALLBACK_DIR", .ios, beam: 2)
    if !models.isEmpty || !Key2TextModelFiles.missing(in: default5FileModelDir).isEmpty { return models }
    return [ShippedKey2TextModel(name: "installed", directory: default5FileModelDir, domain: .mac, beam: 4)]
}()

/// TN4: the controls that a shipped model still gets wrong, with its answer. No rule hides them; a new model has to learn them.
/// `HTTP 404` and `v4 test` on Mac (v2p7) and iPhone (v2p9a) were wrong before 1.1.1 too. `v4 test` on the fallback (v4.2)
/// was right until 1.1.1 removed the ranking by typed English words (Spec 046 Behavior 4).
private let knownWrongControls: [String: [String: String]] = [
    "Mac": ["HTTP 404": "HTTP 站", "v4 test": "拉 test"],
    "iPhone": ["HTTP 404": "HTTP 站", "v4 test": "開 test"],
    "iPhone fallback": ["v4 test": "ve test"],
]

private let localB4ModelDir: URL = {
    if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_B4_DIR"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
    }
    return default5FileModelDir
}()

private let localSoftKeyMixModelDir: URL = {
    if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_SOFTKEY_DIR"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
    }
    return FileManager.default.temporaryDirectory.appendingPathComponent("taipo-key2text-softkey", isDirectory: true)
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
          .enabled(if: !shippedModels.isEmpty), arguments: shippedModels)
    func realCoreMLNoToneDigitLeakBeforeEnglishOrNumbers(model: ShippedKey2TextModel) throws {
        let converter = try Key2TextConverter.load(directory: model.directory, computeUnits: .default, domainPrefix: model.domain)
        if model.name != "installed" { try #require(converter.domainTokenID != nil, "\(model.name) has no platform token") }

        // Owner's 4 real mixed-language sentences: none may leak the preceding Zhuyin tone digit.
        let r1 = try converter.convertTopK("ru8 g;4 rate limit", beamSize: model.beam)
        let t1 = try #require(r1.first?.text)
        #expect(!t1.contains("4"), "must not leak tone 4: \(t1)")
        #expect(t1.contains("rate limit"), "must keep English phrase: \(t1)")

        let r2 = try converter.convertTopK("2k7 memory leak", beamSize: model.beam)
        let t2 = try #require(r2.first?.text)
        #expect(!t2.contains("7"), "must not leak tone 7: \(t2)")
        #expect(t2.contains("memory leak"), "must keep English phrase: \(t2)")

        let r3 = try converter.convertTopK("ru,3rm,6j06 conflict", beamSize: model.beam)
        let t3 = try #require(r3.first?.text)
        #expect(!t3.contains("6"), "must not leak tone 6: \(t3)")
        #expect(t3.contains("conflict"), "must keep English word: \(t3)")

        let r3Typo = try converter.convertTopK("r,3r,6j06 conflict", beamSize: model.beam)
        let t3Typo = try #require(r3Typo.first?.text)
        #expect(!t3Typo.contains("6"), "must not leak tone 6 even with dropped medial: \(t3Typo)")
        #expect(t3Typo.contains("conflict"), "must keep English word: \(t3Typo)")

        let r4 = try converter.convertTopK("yj/3ej/4 100 m06", beamSize: model.beam)
        let t4 = try #require(r4.first?.text)
        #expect(!t4.contains("4 "), "must not leak tone 4 before 100: \(t4)")
        #expect(t4.contains("100"), "must preserve 100: \(t4)")

        // Controls: genuine English + numbers must stay intact.
        for control in ["HTTP 404", "mp3 player", "v4 test"] {
            let out = try #require(try converter.convertTopK(control, beamSize: model.beam).first?.text)
            let wrong = knownWrongControls[model.name]?[control]
            // Models before v4.2 have no platform token and rewrite "v4 test" (Known regression, 2026-12-14).
            let isBeforeV42 = converter.tokenizer.domainID(for: .mac) == nil && control == "v4 test"
            guard wrong != nil || isBeforeV42 else {
                #expect(out == control, "control '\(control)' must remain intact")
                continue
            }
            // Fails when the model is right again: then remove the entry.
            withKnownIssue("\(model.name): '\(control)' becomes '\(out)'; a new model has to learn it") { #expect(out == control) }
            if let wrong { #expect(out == wrong || out == control, "a new wrong answer for '\(control)'") }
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

    /// `phys_footprint` is process-wide, so this ~2-minute stress test runs only when
    /// `TAIPO_KEY2TEXT_SOFTKEY_DIR` is set (`swift test --filter CoreMLKey2TextTests`), never inside
    /// the parallel full `swift test` run where other suites move the number and starve timing tests.
    @Test("Item #157: 100 sustained raw decodes (greedy decodeIDs, Beam=2 decodeBeamIDs) on a serial GCD worker with no caller autoreleasepool keep phys_footprint flat (needs TAIPO_KEY2TEXT_SOFTKEY_DIR)",
          .enabled(if: ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_SOFTKEY_DIR"] != nil
              && Key2TextModelFiles.missing(in: localSoftKeyMixModelDir).isEmpty))
    func sustainedDecodeMemoryStability() throws {
        let baseline = macPhysFootprintMiB()
        let worker = DispatchQueue(label: "test.key2text.sustained", qos: .userInitiated)
        let converter: Key2TextConverter = try worker.sync {
            try autoreleasepool { try Key2TextConverter.load(directory: localSoftKeyMixModelDir) }
        }
        let afterLoad = macPhysFootprintMiB()
        // Longest sentence first, so decode #5 already covers the worst-case shape.
        let sentences = [
            "ji3u3ru/ ru4tj 5k4zp4gk4ru42;304xk7",
            "ji3ap7rup wu0 ul41j4gj3 api 2l4 prod",
            "consumer group u b06d83y94",
            "w961o3wu0 fu4cp3cl3",
            "ru8 g;4 rate limit",
            "u b06d83y94",
        ]
        // Deliberately no autoreleasepool around the calls: the converter must drain its own.
        let b1 = sustained(count: 100) { i in
            let keys = sentences[i % sentences.count]
            worker.sync {
                _ = try? converter.decodeIDs(keys, softKeys: i % 2 == 0 ? keys.map { Key2TextSoftKey.oneHot($0) } : nil)
            }
        }
        let b2 = sustained(count: 100) { i in
            let keys = sentences[i % sentences.count]
            var steps = 0
            let cancelAfter = i % 7 == 6 ? 3 : Int.max
            worker.sync {
                _ = try? converter.decodeBeamIDs(
                    keys,
                    options: Key2TextBeamOptions(beamSize: 2, maxCandidates: 2),
                    shouldCancel: { steps += 1; return steps > cancelAfter }
                )
            }
        }
        print(String(format: "[MAC_MEM_AUDIT] baseline_mb=%.2f after_load_mb=%.2f after_1_decode_mb=%.2f",
                     baseline, afterLoad, b1.after1))
        for (name, r) in [("B1", b1), ("B2", b2)] {
            print(String(format: "[MAC_MEM_AUDIT] %@ after_5_decodes_mb=%.2f after_50_decodes_mb=%.2f after_100_decodes_mb=%.2f peak_mb=%.2f delta_5_to_100_mb=%.2f median_6_15_mb=%.2f median_91_100_mb=%.2f",
                         name, r.after5, r.after50, r.after100, r.peak, r.after100 - r.after5,
                         r.median(r.window6to15), r.median(r.window91to100)))
        }
        for r in [b1, b2] {
            #expect(r.median(r.window91to100) - r.median(r.window6to15) < 5.0, "phys_footprint grew during sustained decoding")
        }
    }

    private struct SustainedReport {
        var after1 = 0.0, after5 = 0.0, after50 = 0.0, after100 = 0.0, peak = 0.0
        var window6to15: [Double] = [], window91to100: [Double] = []
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
    }

    private func sustained(count: Int, _ decode: (Int) -> Void) -> SustainedReport {
        var report = SustainedReport()
        for i in 0 ..< count {
            decode(i)
            let now = macPhysFootprintMiB()
            report.peak = max(report.peak, now)
            switch i + 1 {
            case 1: report.after1 = now
            case 5: report.after5 = now
            case 50: report.after50 = now
            case 100: report.after100 = now
            default: break
            }
            if (6 ... 15).contains(i + 1) { report.window6to15.append(now) }
            if (91 ... 100).contains(i + 1) { report.window91to100.append(now) }
        }
        return report
    }
}

/// Current process `phys_footprint` in MiB.
private func macPhysFootprintMiB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

// Spec 051 Behavior 12 (SE28): prefix-constrained re-decoding against the real v3.1 model.
private let v3p1ModelDir: URL = {
    if let env = ProcessInfo.processInfo.environment["TAIPO_KEY2TEXT_V3P1_DIR"], !env.isEmpty {
        return URL(fileURLWithPath: env, isDirectory: true)
    }
    return Key2TextModelFiles.defaultDirectory().deletingLastPathComponent()
        .appendingPathComponent("key2text-v3p1-softkey-int4", isDirectory: true)
}()

@Suite(.serialized) struct CoreMLPrefixRedecodeTests {
    @Test("SE28: real v3.1 — xuvu0mup greedy is 立顯語音; forcing 離 regenerates 線語音 (離線語音), forcing 離線 gives 語音, and a warm forced decode stays under 100 ms",
          .enabled(if: Key2TextModelFiles.missing(in: v3p1ModelDir).isEmpty))
    func realPrefixRedecode() throws {
        let k2t = try Key2TextConverter.load(directory: v3p1ModelDir)
        #expect(try k2t.convert("xuvu0mup") == "立顯語音")
        try k2t.prepareForcedPrefix(keys: "xuvu0mup")
        #expect(try k2t.convertWithForcedPrefix(keys: "xuvu0mup", forcedPrefixText: "離")?.suffix == "線語音")
        #expect(try k2t.convertWithForcedPrefix(keys: "xuvu0mup", forcedPrefixText: "離線")?.suffix == "語音")
        #expect(try k2t.convertWithForcedPrefix(keys: "xuvu0mup", forcedPrefixText: "立")?.suffix == "顯語音")
        // The spec-literal keys: greedy splits into single characters; 離線 still regenerates 語音.
        #expect(try k2t.convertWithForcedPrefix(keys: "xuv0mup", forcedPrefixText: "離線")?.suffix == "語音")
        // Mixed text: the shown prefix keeps no space before English; the model continues it.
        #expect(try k2t.convert("ji3ul4 meeting") == "我要meeting")
        #expect(try k2t.convertWithForcedPrefix(keys: "ji3ul4 meeting", forcedPrefixText: "我")?.suffix == "要meeting")

        // The cache holds one key string; warm it again for the measured keys.
        try k2t.prepareForcedPrefix(keys: "xuvu0mup")
        var samples: [Double] = []
        for _ in 0 ..< 10 {
            let t0 = DispatchTime.now().uptimeNanoseconds
            _ = try k2t.convertWithForcedPrefix(keys: "xuvu0mup", forcedPrefixText: "離")
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
        }
        let median = samples.sorted()[samples.count / 2]
        print(String(format: "Spec 051 SE29 warm forced-prefix decode median %.1f ms (max %.1f ms, Mac cpuOnly)",
                     median, samples.max() ?? 0))
        #expect(median < 100)
    }
}

// Spec 068 NR3 with the real soft-key model.
@Suite(.serialized) struct CoreMLNextCharactersTests {
    @Test("NR3: logits of another type, shape or stride are refused, float16 and float32 rows are read")
    func logitsFormat() throws {
        func row(_ shape: [NSNumber], _ type: MLMultiArrayDataType) throws -> MLMultiArray {
            let array = try MLMultiArray(shape: shape, dataType: type)
            for i in 0 ..< array.count { array[i] = NSNumber(value: i) }
            return array
        }
        let half = try CoreMLKey2TextNetwork.logSoftmax(row([1, 8], .float16), vocab: 8)
        let full = try CoreMLKey2TextNetwork.logSoftmax(row([1, 8], .float32), vocab: 8)
        #expect(half.count == 8 && half == full)
        #expect(full[7] > full[6])
        for (shape, type) in [([1, 8], .double), ([1, 8], .int32), ([1, 7], .float16), ([1, 9], .float16), ([2, 8], .float16), ([8, 1], .float32)]
            as [([NSNumber], MLMultiArrayDataType)] {
            let bad = try row(shape, type)
            #expect(throws: Key2TextError.self, "\(shape) \(type.rawValue)") { try CoreMLKey2TextNetwork.logSoftmax(bad, vocab: 8) }
            #expect(throws: Key2TextError.self, "prefix step \(shape) \(type.rawValue)") { try CoreMLKey2TextNetwork.checkRow(bad, vocab: 8) }
        }
        let gaps = UnsafeMutablePointer<Float>.allocate(capacity: 16)
        gaps.initialize(repeating: 0, count: 16)
        let strided = try MLMultiArray(dataPointer: gaps, shape: [1, 8], dataType: .float32, strides: [16, 2]) { $0.deallocate() }
        #expect(throws: Key2TextError.self) { try CoreMLKey2TextNetwork.logSoftmax(strided, vocab: 8) }
        #expect(throws: Key2TextError.self) { try CoreMLKey2TextNetwork.checkRow(strided, vocab: 8) }
    }

    @Test("NR3: real model — after 下 the next character of the owner's sentence is 班, and it agrees with the forced decode (skipped when absent)",
          .enabled(if: Key2TextModelFiles.missing(in: localSoftKeyMixModelDir).isEmpty))
    func realNextCharacters() throws {
        let k2t = try Key2TextConverter.load(directory: localSoftKeyMixModelDir)
        let keys = "vu8410 56ru, fm4ck4d8 zo "
        let next = try #require(try k2t.nextCharacters(keys: keys, forcedPrefixText: "下"))
        let ban = try #require(next.logProbability(of: "班"))
        #expect(ban <= 0)
        for other in ["般", "搬", "頒", "愛", "直", "下"] {
            #expect(ban > (next.logProbability(of: Character(other)) ?? -.infinity), "\(other)")
        }
        #expect(try k2t.convertWithForcedPrefix(keys: keys, forcedPrefixText: "下")?.suffix == "班直接去喝咖啡")
        let start = try #require(try k2t.nextCharacters(keys: keys, forcedPrefixText: ""))
        let down = try #require(start.logProbability(of: "下")), banFirst = try #require(start.logProbability(of: "班"))
        #expect(down > banFirst)
    }
}
