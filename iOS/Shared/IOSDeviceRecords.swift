import Foundation

/// Spec 066 Behavior 17: how the app asks the keyboard to delete the check result in the keyboard's own container,
/// which the app cannot reach. The app writes a request; the keyboard deletes, then writes the same request back.
struct IOSKeyboardClearRequest {
    static let requestName = "keyboard-check-clear-request"
    static let doneName = "keyboard-check-clear-done"
    let folder: URL

    var request: String? { read(Self.requestName) }
    /// The request the keyboard has dealt with last.
    var answer: String? { read(Self.doneName) }

    func ask(_ request: String) throws { try write(request, Self.requestName) }
    func finish(_ request: String) throws { try write(request, Self.doneName) }

    private func read(_ name: String) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }
    private func write(_ text: String, _ name: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name), options: .atomic)
    }
}

/// The app's side of 「清除檢查與語音紀錄」: the keyboard check and the engine status. The voice text is in
/// `VoiceStore`; `AppModel.clearDeviceRecords()` clears all three.
public struct IOSDeviceRecords {
    private let container: URL?
    private let defaults: UserDefaults

    public init(container: URL? = IOSRustKeyboardDiagnostics.appGroupContainer, defaults: UserDefaults = IOSAppGroup.defaults) {
        (self.container, self.defaults) = (container, defaults)
    }

    /// The last request of the app. Kept here, because the request file can get lost or unreadable.
    static let askedKey = "ios.deviceRecords.askedRequest"

    /// True when nothing was asked yet, or the keyboard has answered this very request.
    public var isKeyboardCopyCleared: Bool {
        guard let asked = defaults.string(forKey: Self.askedKey) else { return true }
        return container.flatMap { IOSKeyboardClearRequest(folder: $0).answer } == asked
    }

    /// Asks the keyboard first, so a check that is running now does not write its result back. Tries everything, then
    /// says whether all of it is gone from here.
    public func clear() -> Bool {
        let engine = IOSKey2TextSettings(defaults: defaults).clearTelemetry()
        let request = UUID().uuidString
        defaults.set(request, forKey: Self.askedKey)
        guard let container else { return false }
        let asked = (try? IOSKeyboardClearRequest(folder: container).ask(request)) != nil
        let file = container.appendingPathComponent(IOSRustKeyboardDiagnosticFile.name)
        let deleted = (try? FileManager.default.removeItemIfPresent(at: file)) != nil
        return engine && asked && deleted && !FileManager.default.fileExists(atPath: file.path)
    }
}
