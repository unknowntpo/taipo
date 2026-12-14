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

    /// Item #179: candidate window footer paging hint. `←`/`→` page the open list in both modes;
    /// Vim mode advertises `h`/`l`. `-`/`=`/`PageUp`/`PageDown` stay as aliases.
    public static func candidatePageHint(vim: Bool) -> String {
        vim ? "h / l 翻頁" : "← / → 翻頁"
    }

    public static func isKeepPunctuationInCompositionEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: keepPunctuationInCompositionKey) as? Bool ?? true
    }

    public static func setKeepPunctuationInComposition(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(enabled, forKey: keepPunctuationInCompositionKey)
    }
}
