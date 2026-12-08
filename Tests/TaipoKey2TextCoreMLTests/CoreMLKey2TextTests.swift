import CoreML
import Foundation
import Testing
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
}
