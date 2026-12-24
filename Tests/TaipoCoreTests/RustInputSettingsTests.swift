import Foundation
import Testing
import TaipoCore

@Suite struct RustInputSettingsTests {
    @Test("RZ4: each backend requires developer mode, its own preference and ordinary input")
    func RZ4IndependentDefaults() throws {
        let name = "RustInputSettingsTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }

        let keys = [RustInputSettings.spatialPipeline, RustInputSettings.zhuyinLexicon]
        for key in keys {
            var creations = 0
            func backend(developerMode: Bool = true, secure: Bool = false) -> Int? {
                RustInputSettings.backend(forKey: key, in: defaults,
                                          developerMode: developerMode, isSecureInput: secure) {
                    creations += 1
                    return 42
                }
            }

            #expect(backend() == nil)
            defaults.set(true, forKey: key)
            #expect(backend(developerMode: false) == nil)
            #expect(backend(secure: true) == nil)
            #expect(creations == 0)
            #expect(backend() == 42)
            #expect(creations == 1)

            let other = try #require(keys.first { $0 != key })
            #expect(RustInputSettings.backend(forKey: other, in: defaults, developerMode: true,
                                              isSecureInput: false) { 42 } == nil)
            defaults.removeObject(forKey: key)
        }
    }

    @Test("RZ2: an already constructed backend is bypassed after a secure field transition")
    func RZ2SecureTransition() {
        #expect(RustInputSettings.ordinaryInput(isSecureInput: false) { 42 } == 42)
        #expect(RustInputSettings.ordinaryInput(isSecureInput: true) { 42 } == nil)
    }
}
