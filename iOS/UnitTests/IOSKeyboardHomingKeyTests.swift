import Foundation
import TaipoIOSShared
import XCTest

/// Virtual homing bumps on F (ㄑ) / J (ㄨ): pure classification, haptic selection & settings.
final class IOSKeyboardHomingKeyTests: XCTestCase {
    func testHomingKeysAreOnlyAsciiFAndJ() {
        for ch: Character in ["f", "F", "j", "J"] {
            XCTAssertTrue(IOSKeyboardHomingKey.isHomingKey(ch), "\(ch)")
            XCTAssertTrue(IOSKeyboardHomingKey.isHomingKey(String(ch)), "\(ch)")
        }
    }

    func testAdjacentAndNonLetterKeysAreNotHoming() {
        let others: [Character] = ["d", "g", "h", "k", "r", "v", "u", "m", "D", "G", "H", "K",
                                   "1", "4", " ", ",", ".", ";", "ㄑ", "ㄨ", "中", "ｆ", "Ｊ"]
        for ch in others {
            XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey(ch), "\(ch)")
            XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey(String(ch)), "\(ch)")
        }
    }

    func testStringOverloadRequiresExactlyOneCharacter() {
        XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey(""))
        XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey("fj"))
        XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey("ff"))
        XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey("f "))
        XCTAssertFalse(IOSKeyboardHomingKey.isHomingKey("\n"))
    }

    func testHapticKindMatrixForCharacters() {
        let homing: [Character?] = ["f", "F", "j", "J"]
        let regular: [Character?] = ["d", "k", "1", " ", "ㄑ", nil]
        for key in homing {
            XCTAssertEqual(kind(key, haptics: true, homing: true), .homingRigid)
            XCTAssertEqual(kind(key, haptics: true, homing: false), .standardLight)
            XCTAssertEqual(kind(key, haptics: false, homing: true), IOSKeyHapticKind.none)
            XCTAssertEqual(kind(key, haptics: false, homing: false), IOSKeyHapticKind.none)
        }
        for key in regular {
            XCTAssertEqual(kind(key, haptics: true, homing: true), .standardLight)
            XCTAssertEqual(kind(key, haptics: true, homing: false), .standardLight)
            XCTAssertEqual(kind(key, haptics: false, homing: true), IOSKeyHapticKind.none)
            XCTAssertEqual(kind(key, haptics: false, homing: false), IOSKeyHapticKind.none)
        }
    }

    func testHapticKindForStrings() {
        func k(_ text: String) -> IOSKeyHapticKind {
            IOSKeyboardHomingKey.hapticKind(for: text, hapticsEnabled: true, homingHapticsEnabled: true)
        }
        XCTAssertEqual(k("F"), .homingRigid)
        XCTAssertEqual(k("j"), .homingRigid)
        XCTAssertEqual(k("fj"), .standardLight)
        XCTAssertEqual(k(""), .standardLight)
        XCTAssertEqual(k("g"), .standardLight)
        XCTAssertEqual(
            IOSKeyboardHomingKey.hapticKind(for: "F", hapticsEnabled: false, homingHapticsEnabled: true),
            IOSKeyHapticKind.none
        )
    }

    func testIntensitiesAreDistinct() {
        XCTAssertEqual(IOSKeyboardHomingKey.standardIntensity, 0.55)
        XCTAssertEqual(IOSKeyboardHomingKey.homingIntensity, 0.95)
    }

    func testHomingHapticsSettingDefaultAndPersistence() throws {
        let suiteName = "IOSKeyboardHomingKeyTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertTrue(settings.homingHapticsEnabled)
        XCTAssertEqual(IOSKey2TextSettings.Keys.homingHapticsEnabled, "ios.keyboard.homingHapticsEnabled")

        settings.homingHapticsEnabled = false
        XCTAssertFalse(IOSKey2TextSettings(defaults: defaults).homingHapticsEnabled)
        XCTAssertEqual(defaults.object(forKey: IOSKey2TextSettings.Keys.homingHapticsEnabled) as? Bool, false)

        settings.homingHapticsEnabled = true
        XCTAssertTrue(IOSKey2TextSettings(defaults: defaults).homingHapticsEnabled)

        // Independent of the master haptics switch.
        settings.hapticsEnabled = false
        XCTAssertTrue(settings.homingHapticsEnabled)
    }

    private func kind(_ key: Character?, haptics: Bool, homing: Bool) -> IOSKeyHapticKind {
        IOSKeyboardHomingKey.hapticKind(for: key, hapticsEnabled: haptics, homingHapticsEnabled: homing)
    }

    /// Spec 050 MB11: Developer Mode defaults off, persists, and leaves every other default unchanged.
    func testSoftKeyMixDefaultsOnAndPersists() throws {
        let suiteName = "IOSSoftKeyMixTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(IOSKey2TextSettings.Keys.softKeyMixEnabled, "ios.key2text.softKeyMixEnabled")
        XCTAssertTrue(settings.softKeyMixEnabled)
        defaults.set("no", forKey: IOSKey2TextSettings.Keys.softKeyMixEnabled)
        XCTAssertTrue(settings.softKeyMixEnabled)
        settings.softKeyMixEnabled = false
        XCTAssertFalse(IOSKey2TextSettings(defaults: defaults).softKeyMixEnabled)
        settings.softKeyMixEnabled = true
        XCTAssertTrue(IOSKey2TextSettings(defaults: defaults).softKeyMixEnabled)
    }

    func testDeveloperModeDefaultsOffAndPersists() throws {
        let suiteName = "IOSDeveloperModeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(IOSKey2TextSettings.Keys.developerModeEnabled, "ios.developerModeEnabled")
        XCTAssertFalse(settings.developerModeEnabled)
        defaults.set("yes", forKey: IOSKey2TextSettings.Keys.developerModeEnabled)
        XCTAssertFalse(settings.developerModeEnabled)
        settings.developerModeEnabled = true
        XCTAssertTrue(IOSKey2TextSettings(defaults: defaults).developerModeEnabled)
        settings.developerModeEnabled = false
        XCTAssertFalse(IOSKey2TextSettings(defaults: defaults).developerModeEnabled)

        XCTAssertTrue(settings.key2textEnabled)
        XCTAssertEqual(settings.key2textBeamSize, 2, "Spec 057: pause-time Beam=2 by default")
        XCTAssertEqual(IOSKey2TextSettings.defaultBeamSize, 2)
        XCTAssertTrue(settings.hapticsEnabled)
        XCTAssertTrue(settings.homingHapticsEnabled)
        XCTAssertEqual(settings.keycapLegendMode, .staticDualColor)
        XCTAssertTrue(settings.gripCalibrationEnabled)
    }
}
