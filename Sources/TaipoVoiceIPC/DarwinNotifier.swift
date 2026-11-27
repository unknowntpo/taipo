import CoreFoundation
import Foundation

/// Darwin notifications between the keyboard extension and the main app (Behavior 7). They carry
/// a name only, never data. Handlers run on the main queue.
public final class DarwinNotifier: VoiceNotifier, @unchecked Sendable {
    // `handlers` is touched on the main queue only: `observe` is called there and callbacks hop there.
    private var handlers: [VoiceSignal: () -> Void] = [:]

    public init() {}

    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                Unmanaged.passUnretained(self).toOpaque())
    }

    public func post(_ signal: VoiceSignal) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(signal.rawValue as CFString), nil, nil, true)
    }

    /// One handler per signal; a second call replaces the first.
    public func observe(_ signal: VoiceSignal, handler: @escaping () -> Void) {
        let first = handlers[signal] == nil
        handlers[signal] = handler
        guard first else { return }
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, name, _, _ in
                guard let observer, let raw = name?.rawValue as String?, let signal = VoiceSignal(rawValue: raw) else { return }
                let notifier = Unmanaged<DarwinNotifier>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { notifier.handlers[signal]?() }
            },
            signal.rawValue as CFString, nil, .deliverImmediately)
    }
}
