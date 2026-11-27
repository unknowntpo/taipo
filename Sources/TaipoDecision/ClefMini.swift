import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import TaipoCore
import TaipoIME
import Tokenizers

/// Clef-style decision model, small enough for the IME (Spec 004 Behavior 2): a Qwen3-0.6B
/// backbone scores how natural "context + candidate" reads (prefill only, no generation);
/// that language score replaces the engine's coarse frequencies, while the engine keeps the
/// keyboard-typo cost. total = −edit penalty + λ · log P(candidate | context).
public actor ClefMini: CandidateDecider {
    public static let defaultDirectory = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Taipo/models/Qwen3-0.6B-MLX-4bit")

    public enum LoadError: Error, CustomStringConvertible {
        case missingModel(URL)
        public var description: String {
            switch self { case let .missingModel(url): "model not found at \(url.path)" }
        }
    }

    /// Best of 0.25–4 on the Spec 004 eval corpus (zh-typo 66.8% → 87.5%, 2026-10-19).
    public static let defaultLambda = 2.0

    /// Spec 004 D17: MLX keeps freed GPU buffers in a cache with no size limit, so the IME
    /// grew to 1.85 GB of `IOAccelerator (graphics)` over days. 32 MB measured on M1 Pro with
    /// `taipo-bench decision` (1058 calls, 2026-11-06): peak 803 → 468 MB, p50 128 → 127 ms,
    /// p95 147 → 131 ms, same accuracy.
    public static let mlxCacheLimitBytes = 32 * 1024 * 1024

    public enum PrefixCacheMode: String, Sendable, CaseIterable {
        case none
        case perCall
        case persistent
    }

    private final class PrefixCacheBox: @unchecked Sendable {
        var prefixIds: [Int] = []
        var kv: [KVCache] = []
        var lastLogP: MLXArray?
        var step: Int = 64

        func reset() {
            prefixIds = []
            kv = []
            lastLogP = nil
        }
    }

    private let container: ModelContainer
    private let prefixCache = PrefixCacheBox()
    public let lambda: Double

    private init(container: ModelContainer, lambda: Double) {
        self.container = container
        self.lambda = lambda
    }

    /// Current MLX allocator memory counters in bytes.
    public static func mlxMemoryStats() -> (active: Int, cache: Int, peak: Int) {
        (Memory.activeMemory, Memory.cacheMemory, Memory.peakMemory)
    }

    /// Clears any retained prefix KV cache buffers.
    public func resetPrefixCache() async {
        let box = prefixCache
        await container.perform { _ in
            box.reset()
        }
    }

    /// Spec 004 D8: a missing directory is reported, never a crash.
    public static func load(directory: URL = defaultDirectory, lambda: Double = defaultLambda) async throws -> ClefMini {
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent("config.json").path) else {
            throw LoadError.missingModel(directory)
        }
        Memory.cacheLimit = mlxCacheLimitBytes
        let container = try await loadModelContainer(from: directory, using: TransformersTokenizerLoader())
        return ClefMini(container: container, lambda: lambda)
    }

    public func choose(context: String, keys: String, candidates: [Candidate]) async throws -> Int? {
        try await decide(context: context, keys: keys, candidates: candidates).index
    }

    /// The choice plus each candidate's language score (Spec 007 inspector shows them).
    public func decide(context: String, keys: String, candidates: [Candidate]) async throws -> Decision {
        let considered = Array(candidates.prefix(DecisionPolicy.maxCandidates))
        guard considered.count > 1 else { return Decision(index: nil, scores: nil) }
        let lm = try await languageScores(context: context, texts: considered.map(\.text))
        let totals = zip(considered, lm).map { candidate, score in -Decoder.penalty(candidate.edits) + lambda * score }
        let best = totals.indices.max(by: { totals[$0] < totals[$1] || (totals[$0] == totals[$1] && $0 > $1) })
        return Decision(index: best, scores: lm)
    }

    /// Sum of token log-probabilities of each text after the context.
    public func languageScores(context: String, texts: [String]) async throws -> [Double] {
        try await languageScores(context: context, texts: texts, cacheMode: .none)
    }

    /// Sum of token log-probabilities of each text after the context, with optional prefix KV cache reuse.
    public func languageScores(
        context: String,
        texts: [String],
        cacheMode: PrefixCacheMode,
        kvStep: Int = 64
    ) async throws -> [Double] {
        let prefix = "以下是使用者正在輸入的一段文字：\n" + context
        let box = prefixCache
        return try await container.perform { (model: ModelContext) -> [Double] in
            let prefixIds = model.tokenizer.encode(text: prefix, addSpecialTokens: false)
            guard !prefixIds.isEmpty else { return Array(repeating: -.infinity, count: texts.count) }

            if cacheMode == .none {
                return texts.map { text in
                    let textIds = model.tokenizer.encode(text: text, addSpecialTokens: false)
                    guard !textIds.isEmpty else { return -.infinity }
                    let ids = prefixIds + textIds
                    let logits = model.model(MLXArray(ids.map(Int32.init)).reshaped(1, ids.count), cache: nil)
                    // Position i predicts token i+1; score the text tokens only.
                    let predicted = logits[0, (prefixIds.count - 1)..<(ids.count - 1)]
                    let logp = predicted - logSumExp(predicted, axis: -1, keepDims: true)
                    let picked = takeAlong(logp, MLXArray(textIds.map(Int32.init)).reshaped(textIds.count, 1), axis: -1)
                    return Double(picked.sum().item(Float.self))
                }
            }

            let cache: [KVCache]
            let lastLogP: MLXArray

            switch cacheMode {
            case .none:
                fatalError("unreachable")
            case .perCall:
                let fresh = try makePromptCache(model: model.model, parameters: nil)
                for entry in fresh {
                    (entry as? KVCacheSimple)?.step = kvStep
                }
                let prefixLogits = model.model(MLXArray(prefixIds.map(Int32.init)).reshaped(1, prefixIds.count), cache: fresh)
                let lastLogit = prefixLogits[0, (prefixIds.count - 1)..<prefixIds.count]
                let logP = lastLogit - logSumExp(lastLogit, axis: -1, keepDims: true)
                MLX.eval(fresh.flatMap { $0.innerState() } + [logP])
                cache = fresh
                lastLogP = logP
            case .persistent:
                let allocatedCap = (box.kv.first as? KVCacheSimple)?.innerState().first?.dim(2) ?? 0
                if box.kv.isEmpty || !canTrimPromptCache(box.kv) || box.step != kvStep || (allocatedCap > 256 && prefixIds.count <= 256) {
                    box.reset()
                }
                var lcp = 0
                let limit = min(box.prefixIds.count, prefixIds.count)
                while lcp < limit && box.prefixIds[lcp] == prefixIds[lcp] {
                    lcp += 1
                }
                if !box.kv.isEmpty, lcp == prefixIds.count, lcp == box.prefixIds.count, let cachedLogP = box.lastLogP {
                    cache = box.kv
                    lastLogP = cachedLogP
                } else if !box.kv.isEmpty, lcp > 0 {
                    // Always evaluate at least the final prefix token to obtain next-token log-probabilities.
                    let keep = min(lcp, prefixIds.count - 1)
                    let toTrim = box.prefixIds.count - keep
                    if toTrim > 0 {
                        trimPromptCache(box.kv, numTokens: toTrim)
                    }
                    let tail = Array(prefixIds[keep...])
                    let tailLogits = model.model(MLXArray(tail.map(Int32.init)).reshaped(1, tail.count), cache: box.kv)
                    let lastLogit = tailLogits[0, (tail.count - 1)..<tail.count]
                    let logP = lastLogit - logSumExp(lastLogit, axis: -1, keepDims: true)
                    MLX.eval(box.kv.flatMap { $0.innerState() } + [logP])
                    box.prefixIds = prefixIds
                    box.lastLogP = logP
                    cache = box.kv
                    lastLogP = logP
                } else {
                    let fresh = try makePromptCache(model: model.model, parameters: nil)
                    for entry in fresh {
                        (entry as? KVCacheSimple)?.step = kvStep
                    }
                    let prefixLogits = model.model(MLXArray(prefixIds.map(Int32.init)).reshaped(1, prefixIds.count), cache: fresh)
                    let lastLogit = prefixLogits[0, (prefixIds.count - 1)..<prefixIds.count]
                    let logP = lastLogit - logSumExp(lastLogit, axis: -1, keepDims: true)
                    MLX.eval(fresh.flatMap { $0.innerState() } + [logP])
                    box.prefixIds = prefixIds
                    box.kv = fresh
                    box.lastLogP = logP
                    box.step = kvStep
                    cache = fresh
                    lastLogP = logP
                }
            }

            return texts.map { text in
                let textIds = model.tokenizer.encode(text: text, addSpecialTokens: false)
                guard !textIds.isEmpty else { return -.infinity }
                let firstLogP = lastLogP[0, textIds[0]]
                if textIds.count == 1 {
                    return Double(firstLogP.item(Float.self))
                }
                let candPrefix = Array(textIds.dropLast())
                let candLogits = model.model(MLXArray(candPrefix.map(Int32.init)).reshaped(1, candPrefix.count), cache: cache)
                let candLogP = candLogits[0] - logSumExp(candLogits[0], axis: -1, keepDims: true)
                let restIds = Array(textIds.dropFirst())
                let picked = takeAlong(candLogP, MLXArray(restIds.map(Int32.init)).reshaped(restIds.count, 1), axis: -1)
                let score = Double((firstLogP + picked.sum()).item(Float.self))
                trimPromptCache(cache, numTokens: candPrefix.count)
                return score
            }
        }
    }
}

/// Bridges swift-transformers' tokenizer to MLXLMCommon (same mapping as mlx-swift-lm's macro).
struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(try await AutoTokenizer.from(modelFolder: directory))
    }
}

struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer
    init(_ upstream: any Tokenizers.Tokenizer) { self.upstream = upstream }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] { upstream.encode(text: text, addSpecialTokens: addSpecialTokens) }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }
    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
    }
}
