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

/// A loaded Qwen3-ASR model (always includes the audio encoder after OD11).
final class QwenWeights {
    let model: Qwen3ASRModel

    private init(model: Qwen3ASRModel) {
        self.model = model
    }

    /// Before any weight is evaluated, `memoryLimit` is set from the full resident tensor bytes.
    static func load(directory: URL, files: [URL], bytes: QwenModelFiles.WeightBytes) async throws -> QwenWeights {
        let resident = bytes.other + bytes.audioEncoder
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
        let expected = Set(model.parameters().flattened().map(\.0))
        guard expected == Set(sanitized.keys) else { throw QwenWeightsError.keysDiffer }
        try model.update(parameters: ModuleParameters.unflattened(sanitized), verify: [.noUnusedKeys, .shapeMismatch])
        eval(Array(sanitized.values))
        Memory.clearCache()
        return QwenWeights(model: model)
    }

    /// The library's loader, for a directory without `tokenizer.json`: only it writes that file
    /// (`generateTokenizerJSONIfMissing` is internal).
    static func libraryLoad(directory: URL, bytes: QwenModelFiles.WeightBytes) async throws -> QwenWeights {
        let all = bytes.other + bytes.audioEncoder
        Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: all)
        let model = try await Qwen3ASRModel.fromModelDirectory(directory)
        return QwenWeights(model: model)
    }
}
