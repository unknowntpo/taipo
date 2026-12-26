import Foundation

extension IOSDeviceRecords {
    /// Spec 065 Behavior 14: another text after every 「清除檢查與語音紀錄」 and every 「清除紀錄」 of the user. The keyboard compares
    /// it, so a draft kept before that never comes back.
    public static func clearMark(defaults: UserDefaults = IOSAppGroup.defaults,
                                 recorder: IOSMemoryFlightRecorder = .shared) -> String {
        // Unknown is never the same as before.
        let count = recorder.clearCount.map(String.init) ?? UUID().uuidString
        return "\(defaults.string(forKey: askedKey) ?? "-") \(count)"
    }
}
