import Foundation
import TaipoCore
import TaipoIME

/// Spec 034 Stage 4 (OD11 plan C): candidate decisions by Qwen3-ASR's text decoder in
/// `TaipoQwenHelper`, the voice engine's own helper (same process, serial queue and idle timer).
/// A decision never waits: until the helper is ready and idle it keeps the original order
/// (Behavior 16, QW30), and only an absent helper is launched, once, in the background. Stage 5
/// (Owner decision D1): only the decision-model setting decides; the voice master switch and the
/// selected voice engine do not.
public final class SharedHelperDecider: CandidateDecider, @unchecked Sendable {
    /// Stage 4: one `score` request's limit. A timeout reaps the helper (Spec 033 Behavior 9).
    public static let requestTimeout: TimeInterval = 2

    private let recognizer: Qwen3ASRRecognizer
    private let lambda: Double
    private let timeout: TimeInterval

    public init(recognizer: Qwen3ASRRecognizer, lambda: Double = DecisionPolicy.defaultLambda,
                timeout: TimeInterval = SharedHelperDecider.requestTimeout) {
        self.recognizer = recognizer
        self.lambda = lambda
        self.timeout = timeout
    }

    public func choose(context: String, keys: String, candidates: [Candidate]) async throws -> Int? {
        try await decide(context: context, keys: keys, candidates: candidates).index
    }

    /// The same rule as `ClefMini.decide`: the first 5 candidates, total = −edit penalty + λ · score,
    /// ties go to the engine order. nil index and scores = keep the original order.
    public func decide(context: String, keys: String, candidates: [Candidate]) async throws -> Decision {
        let considered = Array(candidates.prefix(DecisionPolicy.maxCandidates))
        guard considered.count > 1 else { return Decision(index: nil, scores: nil) }
        switch SharedLLMDecisionAdmission.admit(recognizer.decisionHelperState) {
        case let .originalOrder(launchInBackground):
            if launchInBackground { requestLaunch() }
            return Decision(index: nil, scores: nil)
        case .askHelper:
            guard let lm = try await recognizer.scoreIfReady(prefix: DecisionPolicy.languagePrompt + context,
                                                             texts: considered.map(\.text), timeout: timeout) else {
                return Decision(index: nil, scores: nil)
            }
            let totals = zip(considered, lm).map { candidate, score in -Decoder.penalty(candidate.edits) + lambda * score }
            let best = totals.indices.max(by: { totals[$0] < totals[$1] || (totals[$0] == totals[$1] && $0 > $1) })
            return Decision(index: best, scores: lm)
        }
    }

    /// Behavior 16: launch an absent helper in the background; a decision never awaits it. A second
    /// request that races in before the first reaches the queue finds the helper loaded and spawns
    /// nothing (one helper at most), so no extra flag is needed.
    private func requestLaunch() {
        let recognizer = self.recognizer
        Task.detached {
            // A failed launch keeps decisions in the original order (Spec 033 Behavior 6); nothing is shown.
            try? await recognizer.loadForDecision()
        }
    }
}
