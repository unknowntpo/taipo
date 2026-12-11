import Foundation

/// Spec 050 Behavior 9: the default-off Developer Mode that reveals engineering sections in the
/// macOS Settings app (the iOS host app keeps its flag in `IOSKey2TextSettings`).
public enum DeveloperModeSettings {
    public static let enabledKey = "taipoDeveloperModeEnabled"

    /// Off unless the user explicitly turned it on; a non-Bool value counts as off.
    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? false
    }

    public static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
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
