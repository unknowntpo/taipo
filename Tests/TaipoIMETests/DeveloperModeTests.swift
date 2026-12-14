import Foundation
import Testing
@testable import TaipoIME

@Suite struct DeveloperModeTests {
    private func tap(_ counter: inout DeveloperModeTapCounter, _ now: TimeInterval) -> Bool {
        counter.registerTap(now: now)
    }

    @Test("MB9: Developer Mode is off by default; a non-Bool value is off; an explicit true stays on")
    func defaultsOff() throws {
        let name = "DeveloperModeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(DeveloperModeSettings.enabledKey == "taipoDeveloperModeEnabled")
        #expect(!DeveloperModeSettings.isEnabled(in: defaults))
        defaults.set("yes", forKey: DeveloperModeSettings.enabledKey)
        #expect(!DeveloperModeSettings.isEnabled(in: defaults))
        DeveloperModeSettings.setEnabled(true, in: defaults)
        #expect(DeveloperModeSettings.isEnabled(in: defaults))
        DeveloperModeSettings.setEnabled(false, in: defaults)
        #expect(!DeveloperModeSettings.isEnabled(in: defaults))
    }

    @Test("MB10: five quick taps toggle Developer Mode; four taps or a slow tap do not")
    func fiveTaps() {
        var counter = DeveloperModeTapCounter(maxGap: 1.5)
        for t in 0..<4 { #expect(!tap(&counter, Double(t) * 0.3)) }
        #expect(tap(&counter, 1.2))
        // The run starts again after a toggle.
        #expect(!tap(&counter, 1.4))
        #expect(counter.count == 1)

        var slow = DeveloperModeTapCounter(maxGap: 1.5)
        for t in [0.0, 0.5, 1.0, 1.5] { #expect(!tap(&slow, t)) }
        #expect(!tap(&slow, 3.1))  // 1.6 s gap: starts a new run
        #expect(slow.count == 1)
        for t in [3.4, 3.7, 4.0] { #expect(!tap(&slow, t)) }
        #expect(tap(&slow, 4.3))
    }
}

@Suite struct Key2TextDefaultRestoreTests {
    @Test("MB20: outside Developer Mode a stored Key2Text \"off\" is turned back on; in Developer Mode it is kept")
    func restoresOutsideDeveloperMode() throws {
        let name = "Key2TextRestore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(!Key2TextSettings.restoreDefaultOutsideDeveloperMode(developerMode: false, in: defaults))  // default on
        defaults.set(false, forKey: Key2TextSettings.enabledKey)
        #expect(!Key2TextSettings.restoreDefaultOutsideDeveloperMode(developerMode: true, in: defaults))
        #expect(!Key2TextSettings.isEnabled(in: defaults))
        #expect(Key2TextSettings.restoreDefaultOutsideDeveloperMode(developerMode: false, in: defaults))
        #expect(Key2TextSettings.isEnabled(in: defaults))
    }
}
