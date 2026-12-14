import Foundation

// Spec 037 Behavior 11 (auto return) and OD16: which app the main app opens after S1 stop or
// after an S2 session starts. The state machine sees only `ReturnTargetResolver`; how the
// target is chosen (fixed choices today, maybe detection later) is the implementation's business.

public enum ReturnTarget: Equatable, Sendable {
    case url(URL)
    /// The user chose not to return automatically; the app asks for a manual return.
    case none
}

public protocol ReturnTargetResolver: AnyObject {
    func target() -> ReturnTarget
}

/// The choices offered in the main app (Behavior 11). Off is the default so voice never hijacks another app into Notes.
public enum ReturnChoice: String, CaseIterable, Sendable {
    case notes, line, off

    public var target: ReturnTarget {
        switch self {
        case .notes: .url(URL(string: "mobilenotes://")!)
        case .line: .url(URL(string: "line://")!)
        case .off: .none
        }
    }

    public var title: String {
        switch self {
        case .notes: "備忘錄"
        case .line: "LINE"
        case .off: "不自動返回"
        }
    }
}

/// Settings shared by the main app and the keyboard. `defaults` is the App Group suite on iOS
/// (the keyboard can read it without Full Access, Stage 0 E5) and a throwaway suite in tests.
public final class VoiceSettings {
    static let returnChoiceKey = "voice.returnChoice"
    static let s2EnabledKey = "voice.s2Enabled"
    static let pipEnabledKey = "voice.pipEnabled"
    static let s2DefaultRestoredKey = "voice.s2DefaultRestored.v1"
    private let defaults: UserDefaults
    public init(defaults: UserDefaults) { self.defaults = defaults }

    /// IV34: never set means off (no forced jump to Notes).
    public var returnChoice: ReturnChoice {
        get { defaults.string(forKey: Self.returnChoiceKey).flatMap(ReturnChoice.init(rawValue:)) ?? .off }
        set { defaults.set(newValue.rawValue, forKey: Self.returnChoiceKey) }
    }

    /// OD3 / IV35: the S2 switch. Never set means on for zero-jump background dictation.
    public var s2Enabled: Bool {
        get { defaults.object(forKey: Self.s2EnabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Self.s2EnabledKey) }
    }

    /// Item #170: iOS builds 65aca42 / 4b172c9 force-wrote `s2Enabled = false` with no toggle, so
    /// that stored value was never the user's choice. Clears it exactly once so S2 is back on by
    /// default; a later explicit OFF from the restored toggle is kept.
    public func restoreS2DefaultOnce() {
        guard !defaults.bool(forKey: Self.s2DefaultRestoredKey) else { return }
        defaults.removeObject(forKey: Self.s2EnabledKey)
        defaults.set(true, forKey: Self.s2DefaultRestoredKey)
    }

    /// Item #145: Picture-in-Picture skip-app-switching standby preference. Defaults to false (opt-in).
    public var pipEnabled: Bool {
        get { defaults.object(forKey: Self.pipEnabledKey) as? Bool ?? false }
        set { defaults.set(newValue, forKey: Self.pipEnabledKey) }
    }
}

/// The first `ReturnTargetResolver`: the user's choice in the main app (OD16).
public final class ChosenReturnTargetResolver: ReturnTargetResolver {
    private let settings: VoiceSettings
    public init(settings: VoiceSettings) { self.settings = settings }
    public func target() -> ReturnTarget { settings.returnChoice.target }
}
