import CoreFoundation
import Foundation

func readsEnabledBoolean(_ key: String, in defaults: UserDefaults?) -> Bool {
    guard let value = defaults?.object(forKey: key) as? NSNumber,
          CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
    return value.boolValue
}

func writeEnabledBoolean(_ enabled: Bool, forKey key: String, in defaults: UserDefaults?) {
    guard let defaults else { return }
    // UserDefaults may treat a stored numeric 1 as equal to true and keep the numeric type.
    if let stored = defaults.object(forKey: key), CFGetTypeID(stored as AnyObject) != CFBooleanGetTypeID() {
        defaults.removeObject(forKey: key)
    }
    defaults.set(enabled, forKey: key)
}

/// Spec 050 Behavior 9: the default-off Developer Mode that reveals engineering sections in the
/// macOS Settings app (the iOS host app keeps its flag in `IOSKey2TextSettings`).
public enum DeveloperModeSettings {
    public static let enabledKey = "taipoDeveloperModeEnabled"

    // The setting already lives in this domain. The IME reads it there too, even before
    // the settings app has run after an update.
    public static var defaults: UserDefaults? {
        let suiteName = "com.unknowntpo.TaipoSettings"
        return Bundle.main.bundleIdentifier == suiteName ? .standard : UserDefaults(suiteName: suiteName)
    }

    /// Off unless the user explicitly turned it on; a non-Bool value counts as off.
    public static func isEnabled(in defaults: UserDefaults? = DeveloperModeSettings.defaults) -> Bool {
        readsEnabledBoolean(enabledKey, in: defaults)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults?) {
        writeEnabledBoolean(enabled, forKey: enabledKey, in: defaults)
    }
}

/// Spec 050 Behavior 9: counts taps on the footer version label. Five taps, each within
/// `maxGap` seconds of the previous one, toggle Developer Mode; a slower tap starts a new count.
public struct DeveloperModeTapCounter: Sendable {
    public static let requiredTaps = 5
    public static let defaultMaxGap: TimeInterval = 1.5

    public let maxGap: TimeInterval
    public private(set) var count = 0
    private var lastTap: TimeInterval?

    public init(maxGap: TimeInterval = DeveloperModeTapCounter.defaultMaxGap) {
        self.maxGap = maxGap
    }

    /// Records one tap at `now` (seconds, monotonic). Returns `true` on the tap that completes a
    /// run of five; the count then starts again from zero.
    public mutating func registerTap(now: TimeInterval) -> Bool {
        if let lastTap, now - lastTap <= maxGap, now >= lastTap {
            count += 1
        } else {
            count = 1
        }
        lastTap = now
        guard count >= Self.requiredTaps else { return false }
        count = 0
        self.lastTap = nil
        return true
    }
}
