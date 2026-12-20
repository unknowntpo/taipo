import Foundation

/// Spec 070: lets `PureDigitVerbatimGuard` ask the Rust `taipo-core` port instead of the Swift code. Off by default,
/// and no Taipo target links Rust, so the host must install a provider and turn the switch on.
public enum SharedRustDigitGuard {
    /// `nil` = Rust gave no answer; the Swift code decides.
    public typealias Provider = @Sendable (_ keys: String) -> Bool?

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var provider: Provider?
        var enabled = false
    }

    private static let state = State()

    public static func install(_ provider: Provider?) {
        state.lock.withLock { state.provider = provider }
    }

    /// Has no effect until a provider is installed.
    public static var isEnabled: Bool {
        get { state.lock.withLock { state.enabled } }
        set { state.lock.withLock { state.enabled = newValue } }
    }

    static var active: Provider? {
        state.lock.withLock { state.enabled ? state.provider : nil }
    }
}
