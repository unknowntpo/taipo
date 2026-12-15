import Foundation

/// Whole-sentence editing preferences, stored in the shared preferences domain (like Spec 008 / 040).
public enum ReviewSettings {
    public static let vimEditNavigationKey = "vimEditNavigation"
    public static let keepPunctuationInCompositionKey = "keepPunctuationInComposition"

    public static func isVimEditNavigationEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: vimEditNavigationKey) as? Bool ?? false
    }

    public static func setVimEditNavigation(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: vimEditNavigationKey)
    }

    /// TB23: candidate window footer hint. `-`/`=` page the open list in both modes;
    /// `←`/`→` (Vim also `h`/`l`) move to the previous/next character. `PageUp`/`PageDown` stay as aliases.
    public static func candidatePageHint(vim: Bool) -> String {
        vim ? "-/= 翻頁 · h/l 換字" : "-/= 翻頁 · ←/→ 換字"
    }

    public static func isKeepPunctuationInCompositionEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: keepPunctuationInCompositionKey) as? Bool ?? true
    }

    public static func setKeepPunctuationInComposition(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: keepPunctuationInCompositionKey)
    }
}
