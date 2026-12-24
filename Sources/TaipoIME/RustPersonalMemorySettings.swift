import Foundation

/// Spec 062 Behavior 8: the developer switch 「Rust 個人詞庫底層（實驗）」. Off unless the user turned it on; a
/// non-Bool value counts as off. macOS keeps it in the domain shared with the input method, iOS in the App Group.
public enum RustPersonalMemorySettings {
    public static let enabledKey = "useRustPersonalMemory"

    public static func isEnabled(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> Bool {
        // `as? Bool` alone also accepts the numbers 0 and 1.
        guard let value = defaults?.object(forKey: enabledKey), CFGetTypeID(value as CFTypeRef) == CFBooleanGetTypeID() else { return false }
        return value as? Bool ?? false
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        // `set` does nothing when the new value equals the old one, and a stored number 1 equals `true`.
        defaults?.removeObject(forKey: enabledKey)
        defaults?.set(enabled, forKey: enabledKey)
    }
}
