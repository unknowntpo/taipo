// Spec 034 Stage 5 (Owner decisions D3, D4, 2026-11-25): the helper's own loader for Qwen3-ASR.
// It replaces `Qwen3ASRModel.fromModelDirectory` (mlx-audio-swift 0.2.1), which always loads and
// evaluates the whole model and never quantizes `audio_tower`. Public API only: `Qwen3ASRModel.init`,
// `sanitize`, MLXNN `quantize(model:filter:)`, `update(parameters:verify:)`, and the tokenizer of the
// same swift-transformers version. No logging and no file writes (QW27); the file list and the
// header sizes come from `QwenModelFiles`.
import Foundation
import Hub
import MLX
import MLXAudioCore
import MLXAudioSTT
import MLXNN
import TaipoVoiceHelperProtocol
import Tokenizers

enum QwenWeightsError: Error {
    case keysDiffer
    case invalidTokenizerFiles
}

private struct StandaloneQuantizationConfig: Decodable {
    let bits: Int
    let groupSize: Int
    let audioTowerBits: Int?
    let mode: String?

    enum CodingKeys: String, CodingKey {
        case bits
        case groupSize = "group_size"
        case audioTowerBits = "audio_tower_bits"
        case mode
    }

    func spec(for layerPath: String) -> (groupSize: Int, bits: Int, mode: QuantizationMode) {
        let resolvedBits = layerPath.hasPrefix("audio_tower") ? (audioTowerBits ?? bits) : bits
        let resolvedMode: QuantizationMode = (mode?.lowercased() == "mxfp4") ? .mxfp4 : .affine
        return (groupSize, resolvedBits, resolvedMode)
    }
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
        model.tokenizer = try await loadTokenizer(in: directory)

        var weights: [String: MLXArray] = [:]
        for file in files {
            weights.merge(try MLX.loadArrays(url: file)) { _, new in new }  // lazy: nothing is read yet
        }
        let sanitized = Qwen3ASRModel.sanitize(weights: weights, skipLmHead: config.textConfig.tieWordEmbeddings)
        // A layer is quantized when the file has its scales; quantization metadata comes from either
        // `config.json` (`mlx-community/*`, `make-audio8-model.py`) or standalone
        // `quantization_config.json` (`moona3k/mlx-qwen3-asr-*-4bit`, including 8-bit `audio_tower`).
        if let perLayer = config.perLayerQuantization {
            quantize(model: model) { path, _ in
                guard sanitized["\(path).scales"] != nil else { return nil }
                return perLayer.quantization(layer: path)?.asTuple
            }
        } else if QwenModelFiles.hasStandaloneQuantizationConfig(in: directory) {
            let quantURL = directory.appendingPathComponent(QwenModelFiles.quantizationConfigName)
            let standalone = try JSONDecoder().decode(StandaloneQuantizationConfig.self, from: Data(contentsOf: quantURL))
            quantize(model: model) { path, _ in
                guard sanitized["\(path).scales"] != nil else { return nil }
                return standalone.spec(for: path)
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
    /// (`generateTokenizerJSONIfMissing` is internal). Checkpoints with standalone
    /// `quantization_config.json` (such as `moona3k/mlx-qwen3-asr-1.7b-4bit`, which quantizes
    /// `audio_tower` to 8-bit) route through `load` with an in-memory tokenizer instead.
    static func libraryLoad(directory: URL, bytes: QwenModelFiles.WeightBytes) async throws -> QwenWeights {
        if QwenModelFiles.hasStandaloneQuantizationConfig(in: directory) {
            return try await load(directory: directory, files: QwenModelFiles.weightFiles(in: directory), bytes: bytes)
        }
        let all = bytes.other + bytes.audioEncoder
        Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(residentWeightBytes: all)
        let model = try await Qwen3ASRModel.fromModelDirectory(directory)
        return QwenWeights(model: model)
    }

    /// Loads `tokenizer.json` via `AutoTokenizer.from(modelFolder:)` when present, or builds the
    /// equivalent Qwen2 BPE tokenizer purely in memory from `vocab.json` + `merges.txt` +
    /// `tokenizer_config.json` (never writing to disk, preserving QW27).
    private static func loadTokenizer(in directory: URL) async throws -> any Tokenizer {
        if QwenModelFiles.hasTokenizerCache(in: directory) {
            return try await AutoTokenizer.from(modelFolder: directory)
        }
        let configData = try Data(contentsOf: directory.appendingPathComponent("tokenizer_config.json"))
        let vocabData = try Data(contentsOf: directory.appendingPathComponent("vocab.json"))
        let mergesText = try String(contentsOf: directory.appendingPathComponent("merges.txt"), encoding: .utf8)

        guard let configDict = try JSONSerialization.jsonObject(with: configData) as? [NSString: Any],
              let vocabDict = try JSONSerialization.jsonObject(with: vocabData) as? [NSString: Any] else {
            throw QwenWeightsError.invalidTokenizerFiles
        }

        let merges = mergesText.split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.hasPrefix("#") }
            .map(String.init)

        var addedTokens: [[NSString: Any]] = []
        if let decoder = configDict["added_tokens_decoder" as NSString] as? [NSString: Any] {
            var entries: [(Int, [NSString: Any])] = []
            for (idKey, rawValue) in decoder {
                guard let id = Int(idKey as String), let tokenDict = rawValue as? [NSString: Any] else { continue }
                let entry: [NSString: Any] = [
                    "id": id,
                    "content": tokenDict["content" as NSString] ?? "",
                    "single_word": tokenDict["single_word" as NSString] ?? false,
                    "lstrip": tokenDict["lstrip" as NSString] ?? false,
                    "rstrip": tokenDict["rstrip" as NSString] ?? false,
                    "normalized": tokenDict["normalized" as NSString] ?? false,
                    "special": tokenDict["special" as NSString] ?? false,
                ]
                entries.append((id, entry))
            }
            entries.sort { $0.0 < $1.0 }
            addedTokens = entries.map(\.1)
        }

        let preTokenizerPattern = "(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\\r\\n\\p{L}\\p{N}]?\\p{L}+|\\p{N}{1,3}| ?[^\\s\\p{L}\\p{N}]+[\\r\\n]*|\\s*[\\r\\n]+|\\s+(?!\\S)|\\s+"
        let tokenizerDict: [NSString: Any] = [
            "version": "1.0",
            "truncation": NSNull(),
            "padding": NSNull(),
            "added_tokens": addedTokens,
            "normalizer": ["type": "NFC"] as [NSString: Any],
            "pre_tokenizer": [
                "type": "Sequence",
                "pretokenizers": [
                    [
                        "type": "Split",
                        "pattern": ["Regex": preTokenizerPattern] as [NSString: Any],
                        "behavior": "Isolated",
                        "invert": false,
                    ] as [NSString: Any],
                    [
                        "type": "ByteLevel",
                        "add_prefix_space": false,
                        "trim_offsets": true,
                        "use_regex": false,
                    ] as [NSString: Any],
                ],
            ] as [NSString: Any],
            "post_processor": NSNull(),
            "decoder": [
                "type": "ByteLevel",
                "add_prefix_space": true,
                "trim_offsets": true,
                "use_regex": true,
            ] as [NSString: Any],
            "model": [
                "type": "BPE",
                "dropout": NSNull(),
                "unk_token": NSNull(),
                "continuing_subword_prefix": "",
                "end_of_word_suffix": "",
                "fuse_unk": false,
                "byte_fallback": false,
                "vocab": vocabDict,
                "merges": merges,
            ] as [NSString: Any],
        ]

        return try AutoTokenizer.from(tokenizerConfig: Config(configDict), tokenizerData: Config(tokenizerDict))
    }
}
