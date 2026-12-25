import Foundation
import Testing
@testable import TaipoIME

/// The transcript of a session made as `KeyboardViewController` makes it. 4fdd37f2 always does what the parameter
/// `keepsShownTextWhileEditing` switches on, and has no such parameter: to compare with it, take the argument out of a copy of this file.
@Test("KX58: transcript of the iPhone session", .enabled(if: EditTranscript.folder != nil))
func transcriptPhone() throws {
    try EditTranscript.write("phone", session: { decoder in
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                         isSecureInput: { false }, keepPunctuationInComposition: { false },
                                         spacesMixedText: true, keepsShownTextWhileEditing: true)
        session.usesConfirmedDraftRail = true
        return session
    }, extra: { session, answer in
        // What the keyboard asks at a pause while Backspace deletes.
        var step = "suppressed \(session.suppressesUnconstrainedPauseDecode)"
        if let request = session.backspaceForcedDecodeRequest {
            let texts = answer.filter { $0 != " " }.map(String.init)
            step += " \(request.prefix) \(request.tailKeys) \(session.applyBackspaceForcedDecode(texts, for: request))"
        }
        return step
    })
}
