import Foundation

/// Pure-Swift configuration for Spec 050 Key2Text Beam=4 + Qwen `log P` fusion reranking (OD-1=A).
/// Zero AppKit / Carbon / InputMethodKit / CoreML / MLX dependencies (FC8, RR9).
public struct Key2TextRerankOptions: Equatable, Sendable {
    /// Weight `λ` applied to `qwen_eot_sum_logp` in `Fused(i) = k2t_score(i) + λ * qwen_sum_logp(i)`.
    public var qwenWeight: Double
    /// Strict promotion threshold `τ`: candidate `i > 0` promotes to `#0` iff `Δfused > swapMargin`.
    public var swapMargin: Double
    /// Minimum character count of candidate `#0` to trigger reranking (skips short phrases).
    public var minCharacters: Int
    /// Blocks promotions where candidate `i` differs from `#0` only by CJK-adjacent whitespace.
    public var guardCJKWhitespaceOnly: Bool

    /// Spec 050 OD-1=A (Balanced Fusion): `λ = 0.10, τ = 0.10, minChars = 4, cjkSpaceGuard = true`.
    public static let `default` = Key2TextRerankOptions(
        qwenWeight: 0.10,
        swapMargin: 0.10,
        minCharacters: 4,
        guardCJKWhitespaceOnly: true
    )

    public init(
        qwenWeight: Double = 0.10,
        swapMargin: Double = 0.10,
        minCharacters: Int = 4,
        guardCJKWhitespaceOnly: Bool = true
    ) {
        self.qwenWeight = qwenWeight
        self.swapMargin = swapMargin
        self.minCharacters = minCharacters
        self.guardCJKWhitespaceOnly = guardCJKWhitespaceOnly
    }
}

/// Result of `Key2TextRerankScorer.rerank(_:qwenSumLogProbs:options:)`.
public struct Key2TextRerankResult: Equatable, Sendable {
    /// Final ordered candidates (unchanged when `swapped == false`).
    public let candidates: [Key2TextCandidate]
    /// True iff a challenger `i > 0` beat `#0` by strictly more than `swapMargin`.
    public let swapped: Bool
    /// `fused(best) - fused(0)` for the best eligible challenger (0 when none evaluated).
    public let deltaFused: Double
    /// Original index in the input candidate list that ended up at `#0`.
    public let selectedOriginalIndex: Int

    public init(
        candidates: [Key2TextCandidate],
        swapped: Bool,
        deltaFused: Double,
        selectedOriginalIndex: Int
    ) {
        self.candidates = candidates
        self.swapped = swapped
        self.deltaFused = deltaFused
        self.selectedOriginalIndex = selectedOriginalIndex
    }
}

/// Spec 050 (RR1, RR17, RR18): zero-hallucination pure-Swift fusion scorer for Key2Text Beam=4
/// candidates using Qwen3-ASR 1.7B causal `sum log P` scores.
public enum Key2TextRerankScorer {
    /// Pre-filter run before sending any IPC request: requires at least 2 candidates, at least 2
    /// distinct non-empty texts, `#0` length `>= minCharacters`, and all Key2Text scores finite.
    public static func shouldRerank(
        _ candidates: [Key2TextCandidate],
        options: Key2TextRerankOptions = .default
    ) -> Bool {
        guard candidates.count >= 2 else { return false }
        guard candidates[0].text.count >= options.minCharacters else { return false }
        guard candidates.allSatisfy({ $0.score.isFinite }) else { return false }
        var distinct = Set<String>()
        for candidate in candidates where !candidate.text.isEmpty {
            distinct.insert(candidate.text)
            if distinct.count >= 2 { return true }
        }
        return false
    }

    /// Reranks `candidates` using `Fused(i) = k2t_score(i) + λ * qwen_sum_logp(i)`.
    /// Non-finite scores fail safe without ever promoting an invalid candidate (RR18).
    /// When promoted, the winning challenger moves to `#0` and original `#0` shifts to `#1`.
    public static func rerank(
        _ candidates: [Key2TextCandidate],
        qwenSumLogProbs: [Float],
        options: Key2TextRerankOptions = .default
    ) -> Key2TextRerankResult {
        func unchanged(delta: Double = 0) -> Key2TextRerankResult {
            Key2TextRerankResult(
                candidates: candidates,
                swapped: false,
                deltaFused: delta.isFinite ? delta : 0,
                selectedOriginalIndex: 0
            )
        }

        guard candidates.count >= 2,
              qwenSumLogProbs.count == candidates.count,
              options.qwenWeight.isFinite,
              options.swapMargin.isFinite,
              candidates[0].text.count >= options.minCharacters else {
            return unchanged()
        }

        let baseK2T = Double(candidates[0].score)
        let baseQwen = Double(qwenSumLogProbs[0])
        guard baseK2T.isFinite, baseQwen.isFinite else {
            return unchanged()
        }
        let baseFused = baseK2T + options.qwenWeight * baseQwen
        guard baseFused.isFinite else {
            return unchanged()
        }

        let baseStrict = options.guardCJKWhitespaceOnly
            ? Key2TextScoring.strictNormalize(candidates[0].text, caseSensitive: true)
            : ""

        var bestIndex: Int?
        var bestDelta: Double = -.infinity

        for i in 1 ..< candidates.count {
            let text = candidates[i].text
            guard !text.isEmpty, text != candidates[0].text else { continue }
            let k2t = Double(candidates[i].score)
            let qwen = Double(qwenSumLogProbs[i])
            guard k2t.isFinite, qwen.isFinite else { continue }

            if options.guardCJKWhitespaceOnly,
               Key2TextScoring.strictNormalize(text, caseSensitive: true) == baseStrict {
                continue
            }

            // Compute Δfused directly as (k2t_i - k2t_0) + λ * (qwen_i - qwen_0) to avoid
            // catastrophic cancellation against large negative log-likelihoods.
            let delta = (k2t - baseK2T) + options.qwenWeight * (qwen - baseQwen)
            guard delta.isFinite else { continue }

            if delta > bestDelta {
                bestDelta = delta
                bestIndex = i
            }
        }

        guard let winner = bestIndex else {
            return unchanged()
        }
        guard bestDelta > options.swapMargin else {
            return unchanged(delta: bestDelta)
        }

        var reordered: [Key2TextCandidate] = []
        reordered.reserveCapacity(candidates.count)
        reordered.append(candidates[winner])
        for (index, candidate) in candidates.enumerated() where index != winner {
            reordered.append(candidate)
        }
        return Key2TextRerankResult(
            candidates: reordered,
            swapped: true,
            deltaFused: bestDelta,
            selectedOriginalIndex: winner
        )
    }
}
