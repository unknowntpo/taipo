// Spec 050 (RR3, RR17, RR21, RR22): zero-generation right-padded batched causal forward `log P`
// scorer reusing the already-loaded `Qwen3ASRModel` text decoder (`inputFeatures: nil, cache: nil`).
// No logging of any kind (RR23). Always calls `Memory.clearCache()` before returning (FC7).
import MLX
import MLXAudioSTT
import MLXNN
import TaipoVoiceHelperProtocol
import Tokenizers

enum QwenCandidateScorer {
    /// Scores 2..4 Key2Text candidates with `sum log P(w_t | <|endoftext|>, w_<t)`.
    /// Returns `nil` if all candidates are empty after sanitization or any score is non-finite.
    static func score(
        _ candidates: [String],
        model: Qwen3ASRModel,
        tokenizer: any Tokenizer
    ) -> [Float]? {
        let eosID = tokenizer.eosTokenId
            ?? tokenizer.convertTokenToId("<|endoftext|>")
            ?? QwenScoringBatcher.defaultEosTokenID

        let plan = QwenScoringBatcher.plan(candidates: candidates, eosID: eosID) { text in
            tokenizer.encode(text: text, addSpecialTokens: false)
        }

        return QwenScoringBatcher.execute(
            plan: plan,
            candidateCount: candidates.count,
            scoreBatch: { batch in
                let x = MLXArray(batch.paddedInputs, [batch.batchSize, batch.sequenceLength])
                let y = MLXArray(batch.paddedTargets, [batch.batchSize, batch.sequenceLength])
                let mask = MLXArray(batch.mask, [batch.batchSize, batch.sequenceLength])

                let logits = model(inputIds: x, inputFeatures: nil, cache: nil)
                let ce = MLXNN.crossEntropy(logits: logits, targets: y, weights: mask, axis: -1, reduction: .none)
                let sumLogP = (-ce.sum(axis: -1)).asType(.float32)
                eval(sumLogP)

                return sumLogP.asArray(Float.self)
            },
            clearCache: {
                Memory.clearCache()
            }
        )
    }
}
