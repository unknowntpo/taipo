// Spec 034 Stage 5 (Owner decisions D3, D4, 2026-11-25): the helper's own loader for Qwen3-ASR.
// It replaces `Qwen3ASRModel.fromModelDirectory` (mlx-audio-swift 0.2.1), which always loads and
// evaluates the whole model and never quantizes `audio_tower`. Public API only: `Qwen3ASRModel.init`,
// `sanitize`, MLXNN `quantize(model:filter:)`, `update(parameters:verify:)`, and the tokenizer of the
// same swift-transformers version. No logging and no file writes (QW27); the file list and the
// header sizes come from `QwenModelFiles`.
import Foundation
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXNN
import TaipoVoiceHelperProtocol
import Tokenizers

enum QwenWeightsError: Error {
    case keysDiffer
}

/// A loaded model whose audio encoder may still be pending (decision-only start, D4).
final class QwenWeights {
    let model: Qwen3ASRModel
    /// The encoder's lazy arrays (the file is not read yet) until the first voice request.
    private var pendingEncoder: [String: MLXArray]?
    /// Tensor bytes of the weights loaded so far; the base of `memoryLimit`.
    private(set) var residentBytes: Int
    private let encoderBytes: Int

    var hasAudioEncoder: Bool { pendingEncoder == nil }

    private init(model: Qwen3ASRModel, pendingEncoder: [String: MLXArray]?, residentBytes: Int, encoderBytes: Int) {
        self.model = model
        self.pendingEncoder = pendingEncoder
        self.residentBytes = residentBytes
        self.encoderBytes = encoderBytes
    }

    /// Before any weight is evaluated, `memoryLimit` is set from the tensor bytes that will be resident:
    /// everything for a voice start, the encoder excluded for a decision-only start.
    static func load(directory: URL, files: [URL], bytes: QwenModelFiles.WeightBytes,
                     audioEncoder: Bool) async throws -> QwenWeights {
        let resident = bytes.other + (audioEncoder ? bytes.audioEncoder : 0)
        Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: resident)

        let config = try JSONDecoder().decode(Qwen3ASRConfig.self,
                                              from: Data(contentsOf: directory.appendingPathComponent("config.json")))
        let model = Qwen3ASRModel(config)
        model.tokenizer = try await AutoTokenizer.from(modelFolder: directory)

        var weights: [String: MLXArray] = [:]
        for file in files {
            weights.merge(try MLX.loadArrays(url: file)) { _, new in new }  // lazy: nothing is read yet
        }
        let sanitized = Qwen3ASRModel.sanitize(weights: weights, skipLmHead: config.textConfig.tieWordEmbeddings)
        // A layer is quantized when the file has its scales; `config.json` gives its bits. Unlike the
        // library, `audio_tower` too (the 8-bit directory), so the 4-bit directory loads as before.
        if let perLayer = config.perLayerQuantization {
            quantize(model: model) { path, _ in
                guard sanitized["\(path).scales"] != nil else { return nil }
                return perLayer.quantization(layer: path)?.asTuple
            }
        }
        func isEncoder(_ key: String) -> Bool { key.hasPrefix("audio_tower.") }
        // `verify: .all` would demand the encoder too; check the key sets per part instead, and the
        // shapes and unused keys on each update.
        let expected = Set(model.parameters().flattened().map(\.0))
        guard expected == Set(sanitized.keys) else { throw QwenWeightsError.keysDiffer }
        let other = sanitized.filter { !isEncoder($0.key) }
        let encoder = sanitized.filter { isEncoder($0.key) }
        try model.update(parameters: ModuleParameters.unflattened(other), verify: [.noUnusedKeys, .shapeMismatch])
        // Never `eval(model)`: that would also evaluate the random initial encoder.
        eval(Array(other.values))
        let loaded = QwenWeights(model: model, pendingEncoder: encoder, residentBytes: bytes.other,
                                 encoderBytes: bytes.audioEncoder)
        if audioEncoder { try loaded.loadAudioEncoder() }
        return loaded
    }

    /// The library's loader, for a directory without `tokenizer.json`: only it writes that file
    /// (`generateTokenizerJSONIfMissing` is internal). It loads the encoder too, also for a decision.
    static func libraryLoad(directory: URL, bytes: QwenModelFiles.WeightBytes) async throws -> QwenWeights {
        let all = bytes.other + bytes.audioEncoder
        Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: all)
        let model = try await Qwen3ASRModel.fromModelDirectory(directory)
        return QwenWeights(model: model, pendingEncoder: nil, residentBytes: all, encoderBytes: bytes.audioEncoder)
    }

    /// D4: the first voice request after a decision-only start. Raise `memoryLimit` first, evaluate
    /// the encoder, then return the freed buffers, so the request starts from the same cache as a
    /// voice-started helper.
    func loadAudioEncoder() throws {
        guard let pending = pendingEncoder else { return }
        try model.update(parameters: ModuleParameters.unflattened(pending), verify: [.noUnusedKeys, .shapeMismatch])
        residentBytes += encoderBytes
        Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: residentBytes)
        eval(Array(pending.values))
        Memory.clearCache()
        pendingEncoder = nil
    }
}
