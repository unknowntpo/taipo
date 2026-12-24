import Foundation

/// Spec 043 Behavior 2: the tensor sizes of one exported Key2Text model, read from
/// `coreml_config.json` so a retrained model with other sizes needs no code change.
public struct Key2TextConfig: Equatable, Sendable, Decodable {
    public let encLen: Int
    public let cacheLen: Int
    public let decLayers: Int
    public let nHeads: Int
    public let dModel: Int
    public let outVocabSize: Int
    public let variant: String
    /// Optional Spec 046 batch=4 decoder metadata (omitted in 5-file v1/v2 folders).
    public let beamBatchSize: Int?
    public let decoderB4File: String?
    /// Optional layout-agnostic Top-K soft key embedding mixture metadata (omitted in v2 folders).
    public let softKeyInput: Bool?
    public let softKeyK: Int?
    /// Optional human-readable label for the macOS Developer model switcher (omitted in older exports).
    public let displayName: String?

    public var headDim: Int { dModel / nHeads }

    public init(
        encLen: Int,
        cacheLen: Int,
        decLayers: Int,
        nHeads: Int,
        dModel: Int,
        outVocabSize: Int,
        variant: String,
        beamBatchSize: Int? = nil,
        decoderB4File: String? = nil,
        softKeyInput: Bool? = nil,
        softKeyK: Int? = nil,
        displayName: String? = nil
    ) {
        self.encLen = encLen
        self.cacheLen = cacheLen
        self.decLayers = decLayers
        self.nHeads = nHeads
        self.dModel = dModel
        self.outVocabSize = outVocabSize
        self.variant = variant
        self.beamBatchSize = beamBatchSize
        self.decoderB4File = decoderB4File
        self.softKeyInput = softKeyInput
        self.softKeyK = softKeyK
        self.displayName = displayName
    }

    enum CodingKeys: String, CodingKey {
        case encLen = "enc_len"
        case cacheLen = "cache_len"
        case decLayers = "dec_layers"
        case nHeads = "n_heads"
        case dModel = "d_model"
        case outVocabSize = "out_vocab_size"
        case variant
        case beamBatchSize = "beam_batch_size"
        case decoderB4File = "decoder_b4_file"
        case softKeyInput = "soft_key_input"
        case softKeyK = "soft_key_k"
        case displayName = "display_name"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        encLen = try container.decode(Int.self, forKey: .encLen)
        cacheLen = try container.decode(Int.self, forKey: .cacheLen)
        decLayers = try container.decode(Int.self, forKey: .decLayers)
        nHeads = try container.decode(Int.self, forKey: .nHeads)
        dModel = try container.decode(Int.self, forKey: .dModel)
        outVocabSize = try container.decode(Int.self, forKey: .outVocabSize)
        variant = try container.decode(String.self, forKey: .variant)
        beamBatchSize = try container.decodeIfPresent(Int.self, forKey: .beamBatchSize)
        decoderB4File = try container.decodeIfPresent(String.self, forKey: .decoderB4File)
        softKeyInput = try container.decodeIfPresent(Bool.self, forKey: .softKeyInput)
        softKeyK = try container.decodeIfPresent(Int.self, forKey: .softKeyK)
        // Optional display metadata must never fail loading of an otherwise valid model config.
        displayName = (try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? nil
    }

    public static func load(_ url: URL) throws -> Key2TextConfig {
        let config = try JSONDecoder().decode(Key2TextConfig.self, from: Data(contentsOf: url))
        guard config.encLen > 2, config.cacheLen > 1, config.nHeads > 0, config.dModel % config.nHeads == 0,
              config.outVocabSize > Key2TextTokens.eos else {
            throw Key2TextError.badModelFiles
        }
        return config
    }
}

/// Special output token ids shared by training and export (`key2text_model.py` `OUT_SPECIAL_TOKENS`).
public enum Key2TextTokens {
    public static let pad = 0
    public static let bos = 1
    public static let eos = 2
    public static let ctx = 3
    public static let sep = 4
    /// Never chosen while decoding: `<pad>`, `<bos>`, `<ctx>`, `<sep>`.
    public static let banned: Set<Int> = [pad, bos, ctx, sep]
}

public enum Key2TextError: Error, Equatable, Sendable {
    /// A model file is missing.
    case missingModelFiles
    /// A file exists but cannot be read or does not match the expected shape.
    case badModelFiles
    /// The keys do not fit the encoder (Behavior 3); the IME keeps the rule engine's candidates.
    case tooManyKeys(Int)
    /// A key outside printable ASCII; the model never saw it.
    case unsupportedKey
    /// CoreML failed while loading or predicting.
    case inferenceFailed
    /// Spec 046 FB3: a stale Beam=4 decode was cooperatively cancelled by a newer request.
    case cancelled
}
