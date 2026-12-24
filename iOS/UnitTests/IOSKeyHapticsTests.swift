import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

@MainActor
final class IOSKeyHapticsTests: XCTestCase {
    private typealias Pulse = IOSKeyHapticPreset.Pulse

    @MainActor
    private final class Probe {
        let defaults: UserDefaults
        let suite = "IOSKeyHapticsTests-\(UUID().uuidString)"
        let settings: IOSKey2TextSettings
        var prepared: [Pulse] = []
        var played: [Pulse] = []

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            settings = IOSKey2TextSettings(defaults: defaults)
        }

        func dispose() { defaults.removePersistentDomain(forName: suite) }

        func makeKeyboardHaptics() -> KeyboardKeyHaptics {
            KeyboardKeyHaptics(settings: settings, prepare: { [weak self] in self?.prepared.append($0) },
                               play: { [weak self] in self?.played.append($0) })
        }
    }

    func testIV73AppearingAgainPreparesTheSameFeedbackPlayer() throws {
        let probe = try Probe()
        defer { probe.dispose() }
        let driver = probe.makeKeyboardHaptics()
        let controller = KeyboardViewController()
        let model = KeyboardModel(controller: controller, notifier: DarwinNotifier(), keyHaptics: driver)
        defer { model.disappeared(commitToHost: false) }

        model.appeared()
        let first = Array(probe.prepared.suffix(2))
        XCTAssertEqual(first.count, 2)
        probe.prepared.removeAll()
        model.appeared()
        XCTAssertEqual(probe.prepared, first)
        XCTAssertTrue(probe.played.isEmpty)
    }

    func testIV73EveryPresetPlaysOneExpectedRegularAndHomingPulse() throws {
        let probe = try Probe()
        defer { probe.dispose() }
        let driver = probe.makeKeyboardHaptics()
        let expected: [(IOSKeyHapticPreset, Pulse, Pulse)] = [
            (.c, .selection, .impact(.soft, 0.95)),
            (.a, .impact(.light, 0.80), .impact(.medium, 0.80)),
            (.b, .impact(.soft, 0.85), .impact(.medium, 0.85)),
            (.d, .impact(.soft, 1.00), .impact(.heavy, 0.75)),
        ]
        XCTAssertEqual(expected.map { $0.0 }, IOSKeyHapticPreset.allCases)
        for (preset, regular, homing) in expected {
            driver.apply(preset)
            probe.played.removeAll()
            XCTAssertFalse(driver.touchDown("k"))
            XCTAssertFalse(driver.touchDown("f"))
            XCTAssertFalse(driver.touchDown("J"))
            XCTAssertEqual(probe.played, [regular, homing, homing], preset.rawValue)

            probe.settings.homingHapticsEnabled = false
            XCTAssertFalse(driver.touchDown("F"))
            XCTAssertEqual(probe.played, [regular, homing, homing, regular], preset.rawValue)

            probe.settings.hapticsEnabled = false
            XCTAssertFalse(driver.touchDown("J"))
            XCTAssertFalse(driver.touchDown("k"))
            XCTAssertEqual(probe.played, [regular, homing, homing, regular], preset.rawValue)
            probe.settings.hapticsEnabled = true
            probe.settings.homingHapticsEnabled = true
        }
    }

    func testIV73TouchDownPlaysOnceEvenWhenThePresetChangesBeforeCommit() throws {
        let probe = try Probe()
        defer { probe.dispose() }
        let driver = probe.makeKeyboardHaptics()

        let firstNeedsHaptic = driver.touchDown("f")
        XCTAssertEqual(probe.played, [.impact(.soft, 0.95)])
        driver.apply(.a)
        let secondNeedsHaptic = driver.touchDown("k")
        XCTAssertFalse(firstNeedsHaptic)
        XCTAssertFalse(secondNeedsHaptic)
        XCTAssertEqual(probe.played, [.impact(.soft, 0.95), .impact(.light, 0.80)])

        driver.press("f", needsHaptic: firstNeedsHaptic)
        driver.press("k", needsHaptic: secondNeedsHaptic)
        XCTAssertEqual(probe.played, [.impact(.soft, 0.95), .impact(.light, 0.80)])
    }

    func testIV73SharedSettingsKeepOldPresetsAndIgnoreOldTiming() throws {
        let probe = try Probe()
        defer { probe.dispose() }
        let key = "ios.keyboard.keyHapticTrial"
        XCTAssertEqual(probe.settings.keyHapticPreset, .c)
        probe.defaults.set(["preset": "unknown", "timing": "commit"], forKey: key)
        XCTAssertEqual(probe.settings.keyHapticPreset, .c)
        let glideStyle = probe.settings.glideHapticStyle

        for preset in IOSKeyHapticPreset.allCases {
            probe.defaults.set(["preset": preset.rawValue, "timing": "commit"], forKey: key)
            XCTAssertEqual(probe.settings.keyHapticPreset, preset)
            let driver = probe.makeKeyboardHaptics()
            probe.played.removeAll()
            XCTAssertFalse(driver.touchDown("k"))
            XCTAssertEqual(probe.played, [preset.regular])
        }

        probe.settings.keyHapticPreset = .d
        let keyboard = IOSKey2TextSettings(defaults: probe.defaults)
        XCTAssertEqual(keyboard.keyHapticPreset, .d)
        XCTAssertNil(probe.defaults.dictionary(forKey: key)?["timing"])
        XCTAssertEqual(keyboard.glideHapticStyle, glideStyle)
    }
}
