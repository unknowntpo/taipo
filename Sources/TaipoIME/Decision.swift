import Foundation

/// Shared preferences domain for the macOS IME and the Taipo settings app (`Voice.swift`,
/// `VoiceExperimentalSettings.swift`, `Punctuation.swift`, `Key2Text.swift`,
/// `LearningSettings`). Kept after Spec 004 Decision model removal (OD11); stored legacy
/// `decisionModelEnabled` / `decisionModelSource` values are ignored and left untouched.
public enum DecisionSettings {
    public static let suiteName = "com.unknowntpo.inputmethod.Taipo"

    /// The shared domain. Inside the IME (whose bundle id *is* the suite name) Apple returns nil
    /// for `UserDefaults(suiteName:)`, so the standard defaults are used there.
    public static var sharedDefaults: UserDefaults? {
        Bundle.main.bundleIdentifier == suiteName ? .standard : UserDefaults(suiteName: suiteName)
    }

    /// Spec 007: the retired live inspector has no switch or broadcast.
    public static func removeRetiredInspectorPreference(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.removeObject(forKey: "inspectorEnabled")
        _ = defaults?.synchronize()
    }
}

/// Spec 008: "記住我的選擇". When off, choosing a non-first candidate is neither remembered
/// nor written to the user dictionary. Default on (the behaviour before this switch existed).
public enum LearningSettings {
    public static let enabledKey = "learningEnabled"

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        defaults?.object(forKey: enabledKey) as? Bool ?? true
    }

    public static func setEnabled(_ value: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(value, forKey: enabledKey)
    }
}
