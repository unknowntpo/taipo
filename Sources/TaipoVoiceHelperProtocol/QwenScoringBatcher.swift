/// Spec 050 (RR3, RR17): pure-Swift token preparation, truncation, right-padding, and micro-batch
/// planning shared between `TaipoQwenHelper` and unit tests. Zero MLX / Foundation / logging deps.
public enum QwenScoringBatcher {
    /// Maximum encoded tokens per candidate (excluding the prepended `<|endoftext|>` token).
    public static let maxScoreTokens = 128
    /// When the longest sequence in a request exceeds this token count, split into micro-batches
    /// of at most `longSequenceMicroBatchSize` so logits stay well within `memoryLimitMarginBytes`.
    public static let longSequenceThreshold = 48
    public static let longSequenceMicroBatchSize = 2
    /// Fallback `<|endoftext|>` token ID for Qwen3-ASR when the tokenizer metadata omits `eosTokenId`.
    public static let defaultEosTokenID = 151_643
    /// Safe finite floor score for a candidate that becomes empty after special-token sanitization.
    public static let emptyCandidateFloorScore: Float = -10_000.0

    public struct PreparedItem: Equatable, Sendable {
        /// Causal model inputs `[eosID, t_0, ..., t_{n-2}]` (length `n`, empty if unsortable).
        public let inputIDs: [Int]
        /// Causal target tokens `[t_0, t_1, ..., t_{n-1}]` (length `n`, empty if unsortable).
        public let targetIDs: [Int]

        public init(inputIDs: [Int], targetIDs: [Int]) {
            self.inputIDs = inputIDs
            self.targetIDs = targetIDs
        }
    }

    public struct MicroBatch: Equatable, Sendable {
        /// Original candidate indices included in this micro-batch.
        public let indices: [Int]
        /// Right-padded flat `[B * maxLen]` Int32 input IDs (`pad = eosID`).
        public let paddedInputs: [Int32]
        /// Right-padded flat `[B * maxLen]` Int32 target IDs (`pad = 0`).
        public let paddedTargets: [Int32]
        /// Right-padded flat `[B * maxLen]` Float validity mask (`1.0` valid, `0.0` pad).
        public let mask: [Float]
        public let batchSize: Int
        public let sequenceLength: Int
    }

    public struct Plan: Equatable, Sendable {
        public let items: [PreparedItem]
        public let batches: [MicroBatch]
    }

    public static func plan(
        candidates: [String],
        eosID: Int,
        encode: (String) -> [Int]
    ) -> Plan {
        var items: [PreparedItem] = []
        items.reserveCapacity(candidates.count)
        var nonEmptyIndices: [Int] = []
        var maxLen = 0

        for (index, raw) in candidates.enumerated() {
            let sanitized = VoiceHelperFrame.sanitizeQwenContext(raw)
            let tokens = sanitized.isEmpty ? [] : Array(encode(sanitized).prefix(maxScoreTokens))
            if tokens.isEmpty {
                items.append(PreparedItem(inputIDs: [], targetIDs: []))
                continue
            }
            // Prepend eosID: input = [eosID, t_0, ..., t_{n-2}], target = [t_0, ..., t_{n-1}].
            var inputs: [Int] = []
            inputs.reserveCapacity(tokens.count)
            inputs.append(eosID)
            if tokens.count > 1 {
                inputs.append(contentsOf: tokens[0 ..< (tokens.count - 1)])
            }
            items.append(PreparedItem(inputIDs: inputs, targetIDs: tokens))
            nonEmptyIndices.append(index)
            if tokens.count > maxLen { maxLen = tokens.count }
        }

        let batchLimit = maxLen > longSequenceThreshold ? longSequenceMicroBatchSize : max(1, nonEmptyIndices.count)
        var batches: [MicroBatch] = []
        var start = 0
        while start < nonEmptyIndices.count {
            let end = min(start + batchLimit, nonEmptyIndices.count)
            let slice = Array(nonEmptyIndices[start ..< end])
            let seqLen = slice.map { items[$0].targetIDs.count }.max() ?? 0
            let b = slice.count
            var paddedInputs = [Int32](repeating: Int32(eosID), count: b * seqLen)
            var paddedTargets = [Int32](repeating: 0, count: b * seqLen)
            var mask = [Float](repeating: 0, count: b * seqLen)

            for (row, itemIndex) in slice.enumerated() {
                let item = items[itemIndex]
                let base = row * seqLen
                for col in 0 ..< item.targetIDs.count {
                    paddedInputs[base + col] = Int32(item.inputIDs[col])
                    paddedTargets[base + col] = Int32(item.targetIDs[col])
                    mask[base + col] = 1.0
                }
            }
            batches.append(MicroBatch(
                indices: slice,
                paddedInputs: paddedInputs,
                paddedTargets: paddedTargets,
                mask: mask,
                batchSize: b,
                sequenceLength: seqLen
            ))
            start = end
        }
        return Plan(items: items, batches: batches)
    }

    /// Spec 050 (RR3, FC7): executes a `Plan` across micro-batches with an injectable batch scorer
    /// and `clearCache` hook, guaranteeing `clearCache()` runs before returning on every path
    /// (empty plan, single batch, multi-batch, or batch failure) and between micro-batches.
    public static func execute(
        plan: Plan,
        candidateCount: Int,
        scoreBatch: (MicroBatch) -> [Float]?,
        clearCache: () -> Void
    ) -> [Float]? {
        defer { clearCache() }
        guard !plan.batches.isEmpty else { return nil }

        var scores = [Float](repeating: emptyCandidateFloorScore, count: candidateCount)
        for (batchOffset, batch) in plan.batches.enumerated() {
            guard let values = scoreBatch(batch),
                  values.count == batch.indices.count,
                  values.allSatisfy(\.isFinite) else {
                return nil
            }
            for (row, candidateIndex) in batch.indices.enumerated() {
                scores[candidateIndex] = values[row]
            }
            if batchOffset + 1 < plan.batches.count {
                clearCache()
            }
        }
        return scores.allSatisfy(\.isFinite) ? scores : nil
    }
}
