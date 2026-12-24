import CoreML
import Foundation
import TaipoKey2Text

/// Spec 043 Behavior 6 & Spec 046 Behavior 2: the only compute units a Key2Text model may use.
/// `.all` is not a case: it turns on the GPU, which measured 78.96 MB peak and 2.85× slower.
/// Spec 046 switches the default to `.cpuOnly` (21× faster load, 3× smaller peak RAM, faster
/// clause latency, identical accuracy on Stage 2 `coreml_v2/int4_mixed`).
public enum Key2TextComputeUnits: String, Sendable, CaseIterable {
    case cpuAndNeuralEngine
    case cpuOnly

    /// Spec 046 Behavior 2 (OD3=A): default compute unit for Key2Text CoreML loading.
    public static let `default`: Key2TextComputeUnits = .cpuOnly

    var coreML: MLComputeUnits {
        switch self {
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        case .cpuOnly: return .cpuOnly
        }
    }
}

/// Spec 043 Behavior 6 & Spec 046 Behavior 2, 4: CoreML `KeyEncoder` + `SharedDecoderStep`
/// (plus optional auto-detected static `batch=4` `SharedDecoderStepB4` for fast Beam=4).
/// Every load and every `prediction(from:)` runs inside `autoreleasepool`; without it, CoreML's
/// Objective-C feature providers piled up 180–498 MB (Colab line measurement).
public final class CoreMLKey2TextNetwork: Key2TextNetwork {
    public let config: Key2TextConfig
    public let computeUnits: Key2TextComputeUnits
    /// True when an optional static batched decoder (`SharedDecoderStepB4.mlmodelc`) was detected
    /// and validated at load time; false falls back seamlessly to sequential `batch=1` steps.
    public var supportsBatchedBeam: Bool { decoderB4 != nil }
    public let batchedBeamSize: Int
    /// True when `KeyEncoder` declares validated `[1, encLen, 3]` `soft_key_ids` and `soft_key_probs` inputs.
    public let supportsSoftKeyMix: Bool

    let encoder: MLModel
    let decoder: MLModel
    let decoderB4: MLModel?
    let softKeyProbsDataType: MLMultiArrayDataType?
    let encoderAcceptsKeyIDs: Bool
    let writeMasks: [MLMultiArray]
    let selfBiases: [MLMultiArray]

    public init(
        directory: URL,
        config: Key2TextConfig,
        computeUnits: Key2TextComputeUnits = .default
    ) throws {
        self.config = config
        self.computeUnits = computeUnits
        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = computeUnits.coreML
        let (loadedEncoder, loadedDecoder, loadedB4, detectedBatch, detectedSoftKeyType, acceptsKeyIDs): (MLModel, MLModel, MLModel?, Int, MLMultiArrayDataType?, Bool) = try autoreleasepool {
            let enc: MLModel
            let dec: MLModel
            do {
                enc = try MLModel(contentsOf: directory.appendingPathComponent(Key2TextModelFiles.encoder), configuration: mlConfig)
                dec = try MLModel(contentsOf: directory.appendingPathComponent(Key2TextModelFiles.decoder), configuration: mlConfig)
            } catch {
                throw Key2TextError.badModelFiles
            }

            // Optional batch=4 decoder auto-detection: absent or incompatible falls back cleanly to b1.
            let b4Name = config.decoderB4File ?? Key2TextModelFiles.decoderB4
            let b4URL = directory.appendingPathComponent(b4Name)
            var b4Model: MLModel?
            var b4Batch = 0
            if FileManager.default.fileExists(atPath: b4URL.path),
               let candidate = try? MLModel(contentsOf: b4URL, configuration: mlConfig),
               let detected = Self.validatedBatchSize(for: candidate, config: config) {
                b4Model = candidate
                b4Batch = detected
            }

            let softKeyType = Self.validatedSoftKeyMixProbsDataType(for: enc, config: config)
            let hasKeyIDs = enc.modelDescription.inputDescriptionsByName["key_ids"] != nil
            return (enc, dec, b4Model, b4Batch, softKeyType, hasKeyIDs)
        }
        encoder = loadedEncoder
        decoder = loadedDecoder
        decoderB4 = loadedB4
        batchedBeamSize = detectedBatch
        softKeyProbsDataType = detectedSoftKeyType
        encoderAcceptsKeyIDs = acceptsKeyIDs
        supportsSoftKeyMix = detectedSoftKeyType != nil

        var masks: [MLMultiArray] = []
        var biases: [MLMultiArray] = []
        let n = config.cacheLen
        for position in 0 ..< n {
            let mask = try Self.array([1, 1, n, 1], .float16, fill: 0)
            mask.dataPointer.assumingMemoryBound(to: Float16.self)[position] = 1
            masks.append(mask)
            let bias = try Self.array([1, 1, 1, n], .float16, fill: 0)
            let p = bias.dataPointer.assumingMemoryBound(to: Float16.self)
            for j in (position + 1) ..< max(position + 1, n) { p[j] = -10000 }
            biases.append(bias)
        }
        writeMasks = masks
        selfBiases = biases
    }

    private func encode(
        keyIDs: [Int32],
        softKeys: [Key2TextEncodedSoftKey]?
    ) throws -> (crossK: MLMultiArray, crossV: MLMultiArray, crossBias: MLMultiArray) {
        let n = config.encLen
        guard keyIDs.count <= n else { throw Key2TextError.tooManyKeys(keyIDs.count) }
        let valid = try Self.array([1, n], .float16, fill: 0)
        let bias = try Self.array([1, 1, 1, n], .float16, fill: -10000)
        let pValid = valid.dataPointer.assumingMemoryBound(to: Float16.self)
        let pBias = bias.dataPointer.assumingMemoryBound(to: Float16.self)
        for i in 0 ..< keyIDs.count {
            pValid[i] = 1
            pBias[i] = 0
        }
        let (crossK, crossV): (MLMultiArray, MLMultiArray) = try autoreleasepool {
            var inputs: [String: Any] = [
                "key_valid_mask": MLFeatureValue(multiArray: valid),
                "enc_attn_bias": MLFeatureValue(multiArray: bias),
            ]
            if let probsDataType = softKeyProbsDataType {
                let softIDs = try Self.array([1, n, Key2TextEncodedSoftKey.slots], .int32, fill: 0)
                let softProbs = try Self.array([1, n, Key2TextEncodedSoftKey.slots], probsDataType, fill: 0)
                try Self.fillSoftKeyInputs(
                    idsArray: softIDs,
                    probsArray: softProbs,
                    keyIDs: keyIDs,
                    softKeys: softKeys
                )
                inputs["soft_key_ids"] = MLFeatureValue(multiArray: softIDs)
                inputs["soft_key_probs"] = MLFeatureValue(multiArray: softProbs)
                if encoderAcceptsKeyIDs {
                    let ids = try Self.array([1, n], .int32, fill: 0)
                    let pIDs = ids.dataPointer.assumingMemoryBound(to: Int32.self)
                    for (i, id) in keyIDs.enumerated() { pIDs[i] = id }
                    inputs["key_ids"] = MLFeatureValue(multiArray: ids)
                }
            } else {
                let ids = try Self.array([1, n], .int32, fill: 0)
                let pIDs = ids.dataPointer.assumingMemoryBound(to: Int32.self)
                for (i, id) in keyIDs.enumerated() { pIDs[i] = id }
                inputs["key_ids"] = MLFeatureValue(multiArray: ids)
            }
            let input = try MLDictionaryFeatureProvider(dictionary: inputs)
            let out = try Self.predict(encoder, input)
            guard let k = out.featureValue(for: "cross_k")?.multiArrayValue,
                  let v = out.featureValue(for: "cross_v")?.multiArrayValue else { throw Key2TextError.inferenceFailed }
            return (k, v)
        }
        return (crossK, crossV, bias)
    }

    public func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        try start(keyIDs: keyIDs, softKeys: nil)
    }

    public func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        let (crossK, crossV, bias) = try encode(keyIDs: keyIDs, softKeys: softKeys)
        let kvShape = [config.decLayers, config.nHeads, config.cacheLen, config.headDim]
        return Pass(
            network: self, crossK: crossK, crossV: crossV, crossBias: bias,
            selfK: try Self.array(kvShape, .float16, fill: 0), selfV: try Self.array(kvShape, .float16, fill: 0),
            token: try Self.array([1, 1], .int32, fill: 0), position: try Self.array([1], .int32, fill: 0)
        )
    }

    public func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)? {
        try startBatched(keyIDs: keyIDs, softKeys: nil)
    }

    public func startBatched(
        keyIDs: [Int32],
        softKeys: [Key2TextEncodedSoftKey]?
    ) throws -> (any Key2TextBatchedDecoding)? {
        guard let decoderB4, batchedBeamSize >= 2 else { return nil }
        let (crossK, crossV, bias) = try encode(keyIDs: keyIDs, softKeys: softKeys)
        let kvShape = [batchedBeamSize, config.decLayers, config.nHeads, config.cacheLen, config.headDim]
        return BatchedPass(
            network: self,
            decoderB4: decoderB4,
            batchSize: batchedBeamSize,
            crossK: crossK,
            crossV: crossV,
            crossBias: bias,
            selfK: try Self.array(kvShape, .float16, fill: 0),
            selfV: try Self.array(kvShape, .float16, fill: 0),
            gatheredK: try Self.array(kvShape, .float16, fill: 0),
            gatheredV: try Self.array(kvShape, .float16, fill: 0),
            tokens: try Self.array([batchedBeamSize, 1], .int32, fill: 0),
            position: try Self.array([1], .int32, fill: 0)
        )
    }

    /// Value-type beam handle for sequential `batch=1` steps: `selfK`/`selfV` are replaced with
    /// CoreML's newly allocated `self_k_out`/`self_v_out` on each step, so branching a parent beam
    /// shares the parent's KV cache zero-copy without mutating sibling beams.
    struct Pass: Key2TextDecoding {
        let network: CoreMLKey2TextNetwork
        let crossK: MLMultiArray
        let crossV: MLMultiArray
        let crossBias: MLMultiArray
        var selfK: MLMultiArray
        var selfV: MLMultiArray
        let token: MLMultiArray
        let position: MLMultiArray

        mutating func next(token id: Int, position pos: Int) throws -> Int {
            try step(token: id, position: pos) { CoreMLKey2TextNetwork.argmax($0, vocab: $1) }
        }

        mutating func nextTopK(token id: Int, position pos: Int, topK: Int) throws -> [Key2TextTokenScore] {
            try step(token: id, position: pos) { CoreMLKey2TextNetwork.topK($0, vocab: $1, k: topK) }
        }

        mutating func feed(token id: Int, position pos: Int) throws {
            try step(token: id, position: pos) { try CoreMLKey2TextNetwork.checkRow($0, vocab: $1) }
        }

        mutating func nextLogProbabilities(token id: Int, position pos: Int) throws -> [Float] {
            try step(token: id, position: pos) { try CoreMLKey2TextNetwork.logSoftmax($0, vocab: $1) }
        }

        /// One decoder step; `read` takes what the caller needs from the logits before they are freed.
        private mutating func step<T>(token id: Int, position pos: Int, read: (MLMultiArray, Int) throws -> T) throws -> T {
            guard pos >= 0, pos < network.config.cacheLen else { throw Key2TextError.inferenceFailed }
            token.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(id)
            position.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(pos)
            let (result, k, v): (T, MLMultiArray, MLMultiArray) = try autoreleasepool {
                let input = try MLDictionaryFeatureProvider(dictionary: [
                    "token_id": MLFeatureValue(multiArray: token),
                    "pos_idx": MLFeatureValue(multiArray: position),
                    "self_k_in": MLFeatureValue(multiArray: selfK),
                    "self_v_in": MLFeatureValue(multiArray: selfV),
                    "write_mask": MLFeatureValue(multiArray: network.writeMasks[pos]),
                    "self_attn_bias": MLFeatureValue(multiArray: network.selfBiases[pos]),
                    "cross_k": MLFeatureValue(multiArray: crossK),
                    "cross_v": MLFeatureValue(multiArray: crossV),
                    "cross_attn_bias": MLFeatureValue(multiArray: crossBias),
                ])
                let out = try CoreMLKey2TextNetwork.predict(network.decoder, input)
                guard let logits = out.featureValue(for: "logits")?.multiArrayValue,
                      let k = out.featureValue(for: "self_k_out")?.multiArrayValue,
                      let v = out.featureValue(for: "self_v_out")?.multiArrayValue else { throw Key2TextError.inferenceFailed }
                return (try read(logits, network.config.outVocabSize), k, v)
            }
            selfK = k
            selfV = v
            return result
        }
    }

    /// Static `batch=4` decoder pass: steps all active beams in one CoreML prediction call per step,
    /// reordering KV-cache lanes only when `parentIndices` is not the identity mapping.
    struct BatchedPass: Key2TextBatchedDecoding {
        let network: CoreMLKey2TextNetwork
        let decoderB4: MLModel
        let batchSize: Int
        let crossK: MLMultiArray
        let crossV: MLMultiArray
        let crossBias: MLMultiArray
        var selfK: MLMultiArray
        var selfV: MLMultiArray
        let gatheredK: MLMultiArray
        let gatheredV: MLMultiArray
        let tokens: MLMultiArray
        let position: MLMultiArray

        mutating func stepBatch(
            tokens inputTokens: [Int],
            parentIndices: [Int],
            position pos: Int,
            topK: Int
        ) throws -> [[Key2TextTokenScore]] {
            guard pos >= 0, pos < network.config.cacheLen,
                  !inputTokens.isEmpty, inputTokens.count <= batchSize,
                  parentIndices.count == inputTokens.count else {
                throw Key2TextError.inferenceFailed
            }

            let tokPtr = tokens.dataPointer.assumingMemoryBound(to: Int32.self)
            let tokStride = tokens.strides.first?.intValue ?? 1
            for lane in 0 ..< batchSize {
                tokPtr[lane * tokStride] = lane < inputTokens.count ? Int32(inputTokens[lane]) : 0
            }
            position.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(pos)

            let kIn: MLMultiArray
            let vIn: MLMultiArray
            let isIdentity = pos == 0 || parentIndices.enumerated().allSatisfy { $0.offset == $0.element }
            if isIdentity {
                kIn = selfK
                vIn = selfV
            } else {
                try CoreMLKey2TextNetwork.gatherLanes(from: selfK, into: gatheredK, parentIndices: parentIndices)
                try CoreMLKey2TextNetwork.gatherLanes(from: selfV, into: gatheredV, parentIndices: parentIndices)
                kIn = gatheredK
                vIn = gatheredV
            }

            let (scores, kOut, vOut): ([[Key2TextTokenScore]], MLMultiArray, MLMultiArray) = try autoreleasepool {
                let input = try MLDictionaryFeatureProvider(dictionary: [
                    "token_id": MLFeatureValue(multiArray: tokens),
                    "pos_idx": MLFeatureValue(multiArray: position),
                    "self_k_in": MLFeatureValue(multiArray: kIn),
                    "self_v_in": MLFeatureValue(multiArray: vIn),
                    "write_mask": MLFeatureValue(multiArray: network.writeMasks[pos]),
                    "self_attn_bias": MLFeatureValue(multiArray: network.selfBiases[pos]),
                    "cross_k": MLFeatureValue(multiArray: crossK),
                    "cross_v": MLFeatureValue(multiArray: crossV),
                    "cross_attn_bias": MLFeatureValue(multiArray: crossBias),
                ])
                let out = try CoreMLKey2TextNetwork.predict(decoderB4, input)
                guard let logits = out.featureValue(for: "logits")?.multiArrayValue,
                      let k = out.featureValue(for: "self_k_out")?.multiArrayValue,
                      let v = out.featureValue(for: "self_v_out")?.multiArrayValue else {
                    throw Key2TextError.inferenceFailed
                }
                let laneScores = try CoreMLKey2TextNetwork.topKBatch(
                    logits,
                    activeCount: inputTokens.count,
                    vocab: network.config.outVocabSize,
                    k: topK
                )
                return (laneScores, k, v)
            }
            selfK = kOut
            selfV = vOut
            return scores
        }
    }

    static func validatedSoftKeyMixProbsDataType(
        for encoder: MLModel,
        config: Key2TextConfig
    ) -> MLMultiArrayDataType? {
        guard let idsDesc = encoder.modelDescription.inputDescriptionsByName["soft_key_ids"],
              idsDesc.type == .multiArray,
              let idsConstraint = idsDesc.multiArrayConstraint,
              idsConstraint.dataType == .int32,
              let probsDesc = encoder.modelDescription.inputDescriptionsByName["soft_key_probs"],
              probsDesc.type == .multiArray,
              let probsConstraint = probsDesc.multiArrayConstraint,
              probsConstraint.dataType == .float16 || probsConstraint.dataType == .float32 else {
            return nil
        }
        let expectedShape = [1, config.encLen, Key2TextEncodedSoftKey.slots]
        guard idsConstraint.shape.map(\.intValue) == expectedShape,
              probsConstraint.shape.map(\.intValue) == expectedShape else {
            return nil
        }
        return probsConstraint.dataType
    }

    static func fillSoftKeyInputs(
        idsArray: MLMultiArray,
        probsArray: MLMultiArray,
        keyIDs: [Int32],
        softKeys: [Key2TextEncodedSoftKey]?
    ) throws {
        let slots = Key2TextEncodedSoftKey.slots
        guard idsArray.shape.count == 3,
              probsArray.shape.count == 3,
              idsArray.shape[0].intValue == 1,
              probsArray.shape[0].intValue == 1,
              idsArray.shape[1].intValue == probsArray.shape[1].intValue,
              idsArray.shape[2].intValue == slots,
              probsArray.shape[2].intValue == slots,
              idsArray.dataType == .int32,
              probsArray.dataType == .float16 || probsArray.dataType == .float32 else {
            throw Key2TextError.inferenceFailed
        }

        let encLen = idsArray.shape[1].intValue
        guard keyIDs.count <= encLen else {
            throw Key2TextError.tooManyKeys(keyIDs.count)
        }

        let validSoftKeys: [Key2TextEncodedSoftKey]? =
            (softKeys != nil && softKeys!.count == keyIDs.count) ? softKeys : nil

        let idStrideT = idsArray.strides[1].intValue
        let idStrideK = idsArray.strides[2].intValue
        let probStrideT = probsArray.strides[1].intValue
        let probStrideK = probsArray.strides[2].intValue

        let idPtr = idsArray.dataPointer.assumingMemoryBound(to: Int32.self)
        switch probsArray.dataType {
        case .float16:
            let probPtr = probsArray.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0 ..< keyIDs.count {
                let idBase = i * idStrideT
                let probBase = i * probStrideT
                if let validSoftKeys {
                    let s = validSoftKeys[i]
                    idPtr[idBase] = s.id0
                    idPtr[idBase + idStrideK] = s.id1
                    idPtr[idBase + 2 * idStrideK] = s.id2
                    probPtr[probBase] = Float16(s.prob0)
                    probPtr[probBase + probStrideK] = Float16(s.prob1)
                    probPtr[probBase + 2 * probStrideK] = Float16(s.prob2)
                } else {
                    idPtr[idBase] = keyIDs[i]
                    idPtr[idBase + idStrideK] = 0
                    idPtr[idBase + 2 * idStrideK] = 0
                    probPtr[probBase] = 1
                    probPtr[probBase + probStrideK] = 0
                    probPtr[probBase + 2 * probStrideK] = 0
                }
            }
        case .float32:
            let probPtr = probsArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0 ..< keyIDs.count {
                let idBase = i * idStrideT
                let probBase = i * probStrideT
                if let validSoftKeys {
                    let s = validSoftKeys[i]
                    idPtr[idBase] = s.id0
                    idPtr[idBase + idStrideK] = s.id1
                    idPtr[idBase + 2 * idStrideK] = s.id2
                    probPtr[probBase] = s.prob0
                    probPtr[probBase + probStrideK] = s.prob1
                    probPtr[probBase + 2 * probStrideK] = s.prob2
                } else {
                    idPtr[idBase] = keyIDs[i]
                    idPtr[idBase + idStrideK] = 0
                    idPtr[idBase + 2 * idStrideK] = 0
                    probPtr[probBase] = 1.0
                    probPtr[probBase + probStrideK] = 0.0
                    probPtr[probBase + 2 * probStrideK] = 0.0
                }
            }
        default:
            throw Key2TextError.inferenceFailed
        }
    }

    static func validatedBatchSize(for model: MLModel, config: Key2TextConfig) -> Int? {
        guard let tokShape = model.modelDescription.inputDescriptionsByName["token_id"]?.multiArrayConstraint?.shape,
              tokShape.count == 2,
              let batch = tokShape.first?.intValue,
              batch >= 2, tokShape[1].intValue == 1,
              let kShape = model.modelDescription.inputDescriptionsByName["self_k_in"]?.multiArrayConstraint?.shape,
              kShape.map(\.intValue) == [batch, config.decLayers, config.nHeads, config.cacheLen, config.headDim],
              let logitsShape = model.modelDescription.outputDescriptionsByName["logits"]?.multiArrayConstraint?.shape,
              logitsShape.count >= 2,
              logitsShape[0].intValue == batch,
              logitsShape.last?.intValue == config.outVocabSize else {
            return nil
        }
        return batch
    }

    static func gatherLanes(from src: MLMultiArray, into dst: MLMultiArray, parentIndices: [Int]) throws {
        guard src.shape.count == 5, dst.shape == src.shape, src.dataType == .float16, dst.dataType == .float16 else {
            throw Key2TextError.inferenceFailed
        }
        let batch = src.shape[0].intValue
        let d1 = src.shape[1].intValue
        let d2 = src.shape[2].intValue
        let d3 = src.shape[3].intValue
        let d4 = src.shape[4].intValue
        let laneElements = d1 * d2 * d3 * d4

        let sStrides = src.strides.map(\.intValue)
        let dStrides = dst.strides.map(\.intValue)
        let srcContiguous = sStrides[4] == 1 && sStrides[3] == d4 && sStrides[2] == d3 * d4 && sStrides[1] == d2 * d3 * d4
        let dstContiguous = dStrides[4] == 1 && dStrides[3] == d4 && dStrides[2] == d3 * d4 && dStrides[1] == d2 * d3 * d4

        let srcPtr = src.dataPointer.assumingMemoryBound(to: Float16.self)
        let dstPtr = dst.dataPointer.assumingMemoryBound(to: Float16.self)

        for (dstLane, srcLane) in parentIndices.enumerated() {
            guard srcLane >= 0, srcLane < batch else { throw Key2TextError.inferenceFailed }
            if srcContiguous && dstContiguous {
                memcpy(
                    dstPtr.advanced(by: dstLane * dStrides[0]),
                    srcPtr.advanced(by: srcLane * sStrides[0]),
                    laneElements * MemoryLayout<Float16>.stride
                )
            } else {
                let sBase = srcLane * sStrides[0]
                let dBase = dstLane * dStrides[0]
                for i1 in 0 ..< d1 {
                    let s1 = sBase + i1 * sStrides[1]
                    let d1Off = dBase + i1 * dStrides[1]
                    for i2 in 0 ..< d2 {
                        let s2 = s1 + i2 * sStrides[2]
                        let d2Off = d1Off + i2 * dStrides[2]
                        for i3 in 0 ..< d3 {
                            let s3 = s2 + i3 * sStrides[3]
                            let d3Off = d2Off + i3 * dStrides[3]
                            for i4 in 0 ..< d4 {
                                dstPtr[d3Off + i4 * dStrides[4]] = srcPtr[s3 + i4 * sStrides[4]]
                            }
                        }
                    }
                }
            }
        }
    }

    static func predict(_ model: MLModel, _ input: MLFeatureProvider) throws -> MLFeatureProvider {
        do {
            return try model.prediction(from: input)
        } catch {
            throw Key2TextError.inferenceFailed
        }
    }

    /// Reads float16 or float32 logits (the export may produce either).
    static func argmax(_ logits: MLMultiArray, vocab: Int) -> Int {
        let count = min(vocab, logits.count)
        switch logits.dataType {
        case .float16:
            let p = logits.dataPointer.assumingMemoryBound(to: Float16.self)
            return Key2TextLogitScoring.best(UnsafeBufferPointer(start: p, count: count))
        default:
            let p = logits.dataPointer.assumingMemoryBound(to: Float.self)
            return Key2TextLogitScoring.best(UnsafeBufferPointer(start: p, count: count))
        }
    }

    /// Spec 068 NR3: throws unless `logits` is one row of exactly `vocab` float16 or float32 numbers without gaps.
    static func checkRow(_ logits: MLMultiArray, vocab: Int) throws {
        guard vocab > 0, logits.count == vocab, logits.shape.last?.intValue == vocab, logits.strides.last?.intValue == 1,
              logits.dataType == .float16 || logits.dataType == .float32 else { throw Key2TextError.inferenceFailed }
    }

    static func logSoftmax(_ logits: MLMultiArray, vocab: Int) throws -> [Float] {
        try checkRow(logits, vocab: vocab)
        switch logits.dataType {
        case .float16:
            let p = logits.dataPointer.assumingMemoryBound(to: Float16.self)
            return Key2TextArgmax.logSoftmax(UnsafeBufferPointer(start: p, count: vocab))
        case .float32:
            let p = logits.dataPointer.assumingMemoryBound(to: Float.self)
            return Key2TextArgmax.logSoftmax(UnsafeBufferPointer(start: p, count: vocab))
        default:
            throw Key2TextError.inferenceFailed
        }
    }

    static func topK(_ logits: MLMultiArray, vocab: Int, k: Int) -> [Key2TextTokenScore] {
        let count = min(vocab, logits.count)
        switch logits.dataType {
        case .float16:
            let p = logits.dataPointer.assumingMemoryBound(to: Float16.self)
            return Key2TextLogitScoring.topK(UnsafeBufferPointer(start: p, count: count), k: k)
        default:
            let p = logits.dataPointer.assumingMemoryBound(to: Float.self)
            return Key2TextLogitScoring.topK(UnsafeBufferPointer(start: p, count: count), k: k)
        }
    }

    static func topKBatch(_ logits: MLMultiArray, activeCount: Int, vocab: Int, k: Int) throws -> [[Key2TextTokenScore]] {
        guard logits.shape.count >= 2, logits.shape[0].intValue >= activeCount else {
            throw Key2TextError.inferenceFailed
        }
        let rowStride = logits.strides[0].intValue
        let elemStride = logits.strides.last?.intValue ?? 1
        let count = min(vocab, logits.shape.last?.intValue ?? vocab)
        var results: [[Key2TextTokenScore]] = []
        results.reserveCapacity(activeCount)

        switch logits.dataType {
        case .float16:
            let base = logits.dataPointer.assumingMemoryBound(to: Float16.self)
            if elemStride == 1 {
                for lane in 0 ..< activeCount {
                    results.append(Key2TextLogitScoring.topK(
                        UnsafeBufferPointer(start: base.advanced(by: lane * rowStride), count: count),
                        k: k
                    ))
                }
            } else {
                var scratch = [Float16](repeating: 0, count: count)
                for lane in 0 ..< activeCount {
                    let row = base.advanced(by: lane * rowStride)
                    for i in 0 ..< count { scratch[i] = row[i * elemStride] }
                    results.append(scratch.withUnsafeBufferPointer { Key2TextLogitScoring.topK($0, k: k) })
                }
            }
        default:
            let base = logits.dataPointer.assumingMemoryBound(to: Float.self)
            if elemStride == 1 {
                for lane in 0 ..< activeCount {
                    results.append(Key2TextLogitScoring.topK(
                        UnsafeBufferPointer(start: base.advanced(by: lane * rowStride), count: count),
                        k: k
                    ))
                }
            } else {
                var scratch = [Float](repeating: 0, count: count)
                for lane in 0 ..< activeCount {
                    let row = base.advanced(by: lane * rowStride)
                    for i in 0 ..< count { scratch[i] = row[i * elemStride] }
                    results.append(scratch.withUnsafeBufferPointer { Key2TextLogitScoring.topK($0, k: k) })
                }
            }
        }
        return results
    }

    static func array(_ shape: [Int], _ type: MLMultiArrayDataType, fill: Float) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        switch type {
        case .int32:
            let p = array.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0 ..< array.count { p[i] = Int32(fill) }
        case .float32:
            let p = array.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0 ..< array.count { p[i] = fill }
        default:
            let p = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0 ..< array.count { p[i] = Float16(fill) }
        }
        return array
    }
}

public extension Key2TextConverter {
    /// Loads the five required files (plus optional `SharedDecoderStepB4.mlmodelc` when present).
    /// Spec 043 Behavior 5 & Spec 046 Behavior 2: defaults to `.cpuOnly`.
    static func load(directory: URL, computeUnits: Key2TextComputeUnits = .default) throws -> Key2TextConverter {
        try load(directory: directory, computeUnits: computeUnits, domainPrefix: .none)
    }

    /// Key2Text v4.2: also sends `domainPrefix` after `<bos>` (a no-op for models without `mac` / `ios` ids).
    static func load(
        directory: URL,
        computeUnits: Key2TextComputeUnits,
        domainPrefix: Key2TextDomainPrefix
    ) throws -> Key2TextConverter {
        guard Key2TextModelFiles.missing(in: directory).isEmpty else { throw Key2TextError.missingModelFiles }
        let config = try Key2TextConfig.load(directory.appendingPathComponent(Key2TextModelFiles.config))
        let tokenizer = try KeyTokenizer.load(directory.appendingPathComponent(Key2TextModelFiles.keyTokenizer))
        let decoder = try ByteLevelDecoder.load(directory.appendingPathComponent(Key2TextModelFiles.outputTokenizer),
                                                vocabSize: config.outVocabSize)
        let network = try CoreMLKey2TextNetwork(directory: directory, config: config, computeUnits: computeUnits)
        return Key2TextConverter(network: network, tokenizer: tokenizer, decoder: decoder,
                                 outputTokenizerURL: directory.appendingPathComponent(Key2TextModelFiles.outputTokenizer),
                                 domainPrefix: domainPrefix)
    }
}
