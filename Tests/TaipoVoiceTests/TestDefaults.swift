import Foundation

/// A `UserDefaults` suite for one test, kept out of ~/Library/Preferences.
///
/// A named suite (`UserDefaults(suiteName: "taipo-tests-<UUID>")`) leaves a 42-byte empty plist in
/// ~/Library/Preferences even after `removePersistentDomain(forName:)`, so every test run leaked one
/// file per suite. An absolute path as the suite name makes CFPreferences use that plist file, here
/// in a new temporary directory that `remove` deletes.
enum TestDefaults {
    /// A fresh, empty suite. Pair it with `defer { TestDefaults.remove(suite) }`.
    static func make() throws -> (defaults: UserDefaults, suite: String) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-defaults-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = directory.appendingPathComponent("defaults").path
        guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileNoSuchFile) }
        return (defaults, suite)
    }

    /// Empties the suite and deletes its temporary directory.
    static func remove(_ suite: String) {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: suite).deletingLastPathComponent())
    }
}
