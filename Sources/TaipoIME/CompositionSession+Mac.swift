import Foundation
import TaipoCore

public extension CompositionSession {
    /// The session of the macOS input method, built in one place so that another caller cannot drift from the app.
    /// `settings`: where the user's switches are; nil gives the shipped defaults.
    static func macOS(decoder: Decoder,
                      settings: @escaping () -> UserDefaults? = { DecisionSettings.sharedDefaults },
                      isLearningEnabled: (() -> Bool)? = nil,
                      wholeSentenceKey2Text: @escaping () -> Bool,
                      isSecureInput: @escaping () -> Bool) -> CompositionSession {
        CompositionSession(
            decoder: decoder,
            isLearningEnabled: isLearningEnabled ?? { LearningSettings.isEnabled(in: settings()) },
            punctuationStyle: { PunctuationSettings.current(in: settings()) },
            wholeSentenceKey2Text: wholeSentenceKey2Text,
            isSecureInput: isSecureInput,
            vimEditNavigation: { ReviewSettings.isVimEditNavigationEnabled(in: settings()) },
            keepPunctuationInComposition: { ReviewSettings.isKeepPunctuationInCompositionEnabled(in: settings()) },
            // Item #179: physical-keyboard priors (Safeguards 2 & 3) are macOS-only; iOS keeps `false`.
            preferMacPhysicalKeyboardPriors: { true },
            // Spec 084: one space between Chinese and English words.
            spacesMixedText: true
        )
    }
}
