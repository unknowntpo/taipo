import CoreML
import Foundation
import TaipoKey2Text

/// Spec 043 Behavior 6: the only compute units a Key2Text model may use. `.all` is not a case:
/// it turns on the GPU, which measured 78.96 MB peak and 2.85× slower (Colab line, M1 Pro).
public enum Key2TextComputeUnits: String, Sendable, CaseIterable {
    case cpuAndNeuralEngine
    case cpuOnly

    var coreML: MLComputeUnits {
        switch self {
        case .cpuAndNeuralEngine: return .cpuAndNeuralEngine
        case .cpuOnly: return .cpuOnly
        }
    }
}

/// Spec 043 Behavior 6: CoreML `KeyEncoder` + `SharedDecoderStep`. Every load and every
/// `prediction(from:)` runs inside `autoreleasepool`; without it, CoreML's Objective-C feature
/// providers piled up 180–498 MB (Colab line measurement).
public final class CoreMLKey2TextNetwork: Key2TextNetwork {
    public let config: Key2TextConfig
    let encoder: MLModel
    let decoder: MLModel
    let writeMasks: [MLMultiArray]
    let selfBiases: [MLMultiArray]

    public init(directory: URL, config: Key2TextConfig, computeUnits: Key2TextComputeUnits = .cpuAndNeuralEngine) throws {
        self.config = config
        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = computeUnits.coreML
        (encoder, decoder) = try autoreleasepool {
            do {
                return (
                    try MLModel(contentsOf: directory.appendingPathComponent(Key2TextModelFiles.encoder), configuration: mlConfig),
                    try MLModel(contentsOf: directory.appendingPathComponent(Key2TextModelFiles.decoder), configuration: mlConfig)
                )
            } catch {
                throw Key2TextError.badModelFiles
            }
        }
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

    public func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        let n = config.encLen
        guard keyIDs.count <= n else { throw Key2TextError.tooManyKeys(keyIDs.count) }
        let ids = try Self.array([1, n], .int32, fill: 0)
        let valid = try Self.array([1, n], .float16, fill: 0)
        let bias = try Self.array([1, 1, 1, n], .float16, fill: -10000)
        let pIDs = ids.dataPointer.assumingMemoryBound(to: Int32.self)
        let pValid = valid.dataPointer.assumingMemoryBound(to: Float16.self)
        let pBias = bias.dataPointer.assumingMemoryBound(to: Float16.self)
        for (i, id) in keyIDs.enumerated() {
            pIDs[i] = id
            pValid[i] = 1
            pBias[i] = 0
        }
        let (crossK, crossV): (MLMultiArray, MLMultiArray) = try autoreleasepool {
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "key_ids": MLFeatureValue(multiArray: ids),
                "key_valid_mask": MLFeatureValue(multiArray: valid),
                "enc_attn_bias": MLFeatureValue(multiArray: bias),
            ])
            let out = try Self.predict(encoder, input)
            guard let k = out.featureValue(for: "cross_k")?.multiArrayValue,
                  let v = out.featureValue(for: "cross_v")?.multiArrayValue else { throw Key2TextError.inferenceFailed }
            return (k, v)
        }
        let kvShape = [config.decLayers, config.nHeads, config.cacheLen, config.headDim]
        return Pass(
            network: self, crossK: crossK, crossV: crossV, crossBias: bias,
            selfK: try Self.array(kvShape, .float16, fill: 0), selfV: try Self.array(kvShape, .float16, fill: 0),
            token: try Self.array([1, 1], .int32, fill: 0), position: try Self.array([1], .int32, fill: 0)
        )
    }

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
            guard pos >= 0, pos < network.config.cacheLen else { throw Key2TextError.inferenceFailed }
            token.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(id)
            position.dataPointer.assumingMemoryBound(to: Int32.self)[0] = Int32(pos)
            let (best, k, v): (Int, MLMultiArray, MLMultiArray) = try autoreleasepool {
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
                return (CoreMLKey2TextNetwork.argmax(logits, vocab: network.config.outVocabSize), k, v)
            }
            selfK = k
            selfV = v
            return best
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
            return Key2TextArgmax.best(UnsafeBufferPointer(start: p, count: count))
        default:
            let p = logits.dataPointer.assumingMemoryBound(to: Float.self)
            return Key2TextArgmax.best(UnsafeBufferPointer(start: p, count: count))
        }
    }

    static func array(_ shape: [Int], _ type: MLMultiArrayDataType, fill: Float) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: type)
        switch type {
        case .int32:
            let p = array.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0 ..< array.count { p[i] = Int32(fill) }
        default:
            let p = array.dataPointer.assumingMemoryBound(to: Float16.self)
            for i in 0 ..< array.count { p[i] = Float16(fill) }
        }
        return array
    }
}

public extension Key2TextConverter {
    /// Loads the five files of a model folder (Spec 043 Behavior 5).
    static func load(directory: URL, computeUnits: Key2TextComputeUnits = .cpuAndNeuralEngine) throws -> Key2TextConverter {
        guard Key2TextModelFiles.missing(in: directory).isEmpty else { throw Key2TextError.missingModelFiles }
        let config = try Key2TextConfig.load(directory.appendingPathComponent(Key2TextModelFiles.config))
        let tokenizer = try KeyTokenizer.load(directory.appendingPathComponent(Key2TextModelFiles.keyTokenizer))
        let decoder = try ByteLevelDecoder.load(directory.appendingPathComponent(Key2TextModelFiles.outputTokenizer),
                                                vocabSize: config.outVocabSize)
        let network = try CoreMLKey2TextNetwork(directory: directory, config: config, computeUnits: computeUnits)
        return Key2TextConverter(network: network, tokenizer: tokenizer, decoder: decoder)
    }
}
