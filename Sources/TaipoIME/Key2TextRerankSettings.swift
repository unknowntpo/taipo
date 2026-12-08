import Foundation
import TaipoKey2Text

/// Spec 050 (OD-2=A, RR8): independent user toggle for warm Qwen `log P` Beam=4 candidate reranking.
/// Default is `true` because strict zero-cold-boot guarantees 0 ms / 0 MB overhead unless Qwen 1.7B
/// is already warm from voice input. Pure Foundation (no AppKit/Carbon/InputMethodKit/CoreML/MLX).
public enum Key2TextRerankSettings {
    public static let enabledKey = "typingKey2TextQwenRerank"
    public static let changed = Notification.Name("com.unknowntpo.inputmethod.Taipo.key2textRerankSettingsChanged")

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? true
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: enabledKey)
        #if os(macOS)
        DistributedNotificationCenter.default().postNotificationName(changed, object: nil, deliverImmediately: true)
        #endif
    }
}

/// Spec 050 (RR5, RR6, RR8, RR11, RR12, RR23): pure-Swift pre-filter, post-arrival guard, and
/// non-content structured log formatter for two-stage Key2Text Beam=4 + Qwen `log P` reranking.
public enum Key2TextRerankGate {
    /// Returns `nil` iff all Spec 050 preconditions pass and an async warm rerank may be dispatched;
    /// otherwise returns the exact non-content skip reason (0 IPC bytes written).
    public static func preflight(
        session: CompositionSession,
        candidates: [Key2TextCandidate],
        isRerankEnabled: Bool,
        isVoiceAvailable: Bool,
        selectedEngine: VoiceEngine,
        isQwenWarm: Bool,
        isQwenStarting: Bool,
        isVoiceIdle: Bool,
        isSecureInputNow: Bool,
        options: Key2TextRerankOptions = .default
    ) -> QwenRerankSkipReason? {
        guard isRerankEnabled else { return .disabled }
        guard isVoiceAvailable, selectedEngine == .qwen3ASR1p7B else { return .engineInactive }
        guard !isQwenStarting else { return .starting }
        guard isQwenWarm else { return .notWarm }
        guard isVoiceIdle else { return .voiceBusy }
        guard !session.isSecureInputTainted, !isSecureInputNow else { return .secureInput }
        guard session.candidates.first?.source != .learned else { return .learnedTop }
        guard !session.isSelecting,
              session.segmentCursor == nil,
              !session.isRetyping,
              session.canConvertActiveTail else { return .editing }
        guard Key2TextRerankScorer.shouldRerank(candidates, options: options) else { return .notEligible }
        return nil
    }

    /// Evaluates a backend scoring outcome, applies the reranked order to `session` when promoted
    /// and still unedited on the same active clause, and returns a single-line zero-content log (RR23).
    public static func finishAndApply(
        session: CompositionSession,
        originalCandidates: [Key2TextCandidate],
        expectedBuffer: String,
        expectedFixedCount: Int,
        isVoiceIdle: Bool,
        isSecureInputNow: Bool,
        outcome: QwenRerankBackendOutcome,
        options: Key2TextRerankOptions = .default
    ) -> (applied: Bool, logLine: String) {
        switch outcome {
        case let .skipped(reason):
            return (
                false,
                VoicePrivacyLog.typingRerankEvent(
                    candidates: originalCandidates.count,
                    swapped: false,
                    delta: 0,
                    helperMs: 0,
                    roundTripMs: 0,
                    outcome: .skipped,
                    reason: reason.rawValue
                )
            )
        case let .failed(reason):
            return (
                false,
                VoicePrivacyLog.typingRerankEvent(
                    candidates: originalCandidates.count,
                    swapped: false,
                    delta: 0,
                    helperMs: 0,
                    roundTripMs: 0,
                    outcome: .failed,
                    reason: reason
                )
            )
        case let .scores(scores, helperMs, roundTripMs):
            if !isVoiceIdle {
                return (
                    false,
                    VoicePrivacyLog.typingRerankEvent(
                        candidates: originalCandidates.count,
                        swapped: false,
                        delta: 0,
                        helperMs: helperMs,
                        roundTripMs: roundTripMs,
                        outcome: .stale,
                        reason: QwenRerankSkipReason.voiceBusy.rawValue
                    )
                )
            }
            if session.isSecureInputTainted || isSecureInputNow {
                return (
                    false,
                    VoicePrivacyLog.typingRerankEvent(
                        candidates: originalCandidates.count,
                        swapped: false,
                        delta: 0,
                        helperMs: helperMs,
                        roundTripMs: roundTripMs,
                        outcome: .stale,
                        reason: QwenRerankSkipReason.secureInput.rawValue
                    )
                )
            }
            let reranked = Key2TextRerankScorer.rerank(
                originalCandidates,
                qwenSumLogProbs: scores,
                options: options
            )
            guard reranked.swapped else {
                return (
                    false,
                    VoicePrivacyLog.typingRerankEvent(
                        candidates: originalCandidates.count,
                        swapped: false,
                        delta: reranked.deltaFused,
                        helperMs: helperMs,
                        roundTripMs: roundTripMs,
                        outcome: .unchanged
                    )
                )
            }
            let applied = session.applyRerankedGenerated(
                reranked.candidates.map(\.text),
                ifBuffer: expectedBuffer,
                fixedCount: expectedFixedCount
            )
            return (
                applied,
                VoicePrivacyLog.typingRerankEvent(
                    candidates: originalCandidates.count,
                    swapped: true,
                    delta: reranked.deltaFused,
                    helperMs: helperMs,
                    roundTripMs: roundTripMs,
                    outcome: applied ? .applied : .stale
                )
            )
        }
    }
}
