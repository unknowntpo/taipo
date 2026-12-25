import Foundation
@testable import Taipo
import TaipoIME
import TaipoIOSShared
import XCTest

/// Spec 061 GL1–GL3: the spacebar glide trial flags and their pure math.
final class IOSGlideTuningTests: XCTestCase {
    private func isolatedSettings() throws -> (IOSKey2TextSettings, UserDefaults, String) {
        let suite = "com.unknowntpo.taipo.ios.test.glide.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (IOSKey2TextSettings(defaults: defaults), defaults, suite)
    }

    /// Feeds an even drag from 0 to `distance` pt over `duration` s in `samples` steps.
    private func steps(_ mode: SpacebarGlideSpeedMode, distance: Double, duration: Double, samples: Int = 60) -> Int {
        var stepper = SpacebarGlideStepper(mode: mode)
        var total = 0
        for i in 1...samples {
            let t = Double(i) / Double(samples)
            total += stepper.update(translation: distance * t, time: duration * t)
        }
        return total
    }

    /// GL1: thresholds and step sizes; a tap never glides; a fast 150 pt flick covers ≥ 25 steps
    /// with `accelerated`; a slow drag keeps 10 pt per step; turning back steps the other way.
    func testGL1SpeedModes() {
        XCTAssertEqual(SpacebarGlideSpeedMode.defaultMode, .accelerated)
        XCTAssertEqual(SpacebarGlideSpeedMode.fixed14.activationThreshold, 14)
        XCTAssertEqual(SpacebarGlideSpeedMode.fixed9.activationThreshold, 12)
        XCTAssertEqual(SpacebarGlideSpeedMode.accelerated.activationThreshold, 12)

        var tap = SpacebarGlideStepper(mode: .fixed9)
        XCTAssertEqual(tap.update(translation: 11, time: 0.05), 0)
        XCTAssertFalse(tap.isGliding, "below the threshold a touch stays a tap")

        XCTAssertEqual(steps(.fixed14, distance: 140, duration: 1), 10)
        XCTAssertEqual(steps(.fixed9, distance: 90, duration: 1), 10)
        XCTAssertEqual(steps(.accelerated, distance: 100, duration: 2), 10, "slow: 10 pt per step")
        let flick = steps(.accelerated, distance: 150, duration: 0.12)
        print("[GL1] accelerated 150 pt flick in 0.12 s: \(flick) steps")
        XCTAssertGreaterThanOrEqual(flick, 25)
        XCTAssertLessThanOrEqual(flick, 30)
        XCTAssertEqual(steps(.accelerated, distance: -100, duration: 2), -10, "left is negative")

        XCTAssertEqual(SpacebarGlideStepper.stepPoints(mode: .accelerated, speed: 100), 10)
        XCTAssertEqual(SpacebarGlideStepper.stepPoints(mode: .accelerated, speed: 2000), 5)
        let mid = SpacebarGlideStepper.stepPoints(mode: .accelerated, speed: 525)
        XCTAssertEqual(mid, 7.5, accuracy: 1e-9)

        var back = SpacebarGlideStepper(mode: .fixed14)
        XCTAssertEqual(back.update(translation: 28, time: 0.5), 2)
        XCTAssertEqual(back.update(translation: 14, time: 1.0), -1, "turning back steps left")
    }

    /// GL1: edge auto-scroll only for `accelerated`, only while gliding, within 20 pt of an edge.
    func testGL1EdgeAutoScroll() {
        var stepper = SpacebarGlideStepper(mode: .accelerated)
        XCTAssertEqual(stepper.edgeDirection(fingerX: 5, keyboardWidth: 402), 0, "not gliding yet")
        _ = stepper.update(translation: 20, time: 0.1)
        XCTAssertEqual(stepper.edgeDirection(fingerX: 20, keyboardWidth: 402), -1)
        XCTAssertEqual(stepper.edgeDirection(fingerX: 382, keyboardWidth: 402), 1)
        XCTAssertEqual(stepper.edgeDirection(fingerX: 200, keyboardWidth: 402), 0)
        XCTAssertEqual(SpacebarGlideStepper.edgeRepeatInterval, 0.1)

        var fixed = SpacebarGlideStepper(mode: .fixed9)
        _ = fixed.update(translation: 20, time: 0.1)
        XCTAssertEqual(fixed.edgeDirection(fingerX: 5, keyboardWidth: 402), 0)
    }

    /// Legacy settings safety: stale Spec 072 / Spec 061 GL4 keys left on device cause no errors
    /// and leave idle cursor-glide and trial settings intact.
    func testLegacySpacebarCorrectionSettingsAreSafelyIgnored() throws {
        let (settings, defaults, suite) = try isolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "ios.trial1p1.spacebarCorrection")
        defaults.set(20, forKey: "ios.keyboard.spacebarFlickDistance")
        defaults.set("previewFocusOnly", forKey: "ios.keyboard.glide.composingBehavior")
        XCTAssertEqual(settings.glideSpeedMode, .accelerated)
        XCTAssertEqual(settings.glideHapticStyle, .mediumFirm)
        XCTAssertTrue(settings.glideHapticCooldownEnabled)
        let trials = GboardTrialSettings(defaults: defaults)
        XCTAssertTrue(trials.isEnabled(.segmentPrefixCommit))
        XCTAssertFalse(trials.isEnabled(.punctuationStays))
        XCTAssertEqual(trials.snapshot, Set(GboardTrialFeature.allCases).subtracting([.punctuationStays]))
        var cursor = SpacebarGlideStepper(mode: settings.glideSpeedMode)
        XCTAssertGreaterThan(cursor.update(translation: 60, time: 0.1), 0)
        XCTAssertEqual(cursor.edgeDirection(fingerX: 10, keyboardWidth: 390), -1)
    }

    /// Composing spacebar touch: flicks in all four directions and held slides suppress the release
    /// tap so no stray space or first tone is inserted; small tap wobbles still tap normally.
    func testComposingSpacebarTouchSuppressesFourWayFlicksAndSlides() {
        for (dx, dy) in [(0.0, -14.0), (0.0, 14.0), (-14.0, 0.0), (14.0, 0.0), (9.0, 9.0), (-12.0, 0.0), (0.0, 12.0)] {
            var touch = SpacebarComposingTouch()
            touch.update(dx: dx, dy: dy)
            XCTAssertFalse(touch.shouldTapOnRelease, "dx=\(dx) dy=\(dy) must not insert space on release")
        }
        // Sliding out past tap radius and returning to origin still suppresses release tap.
        var roundTrip = SpacebarComposingTouch()
        roundTrip.update(dx: -24, dy: 0)
        roundTrip.update(dx: 0, dy: 0)
        XCTAssertFalse(roundTrip.shouldTapOnRelease)

        // Small tap wobble stays within tap radius and inserts space / first tone on release.
        for (dx, dy) in [(0.0, 0.0), (5.0, -4.0), (-8.0, 8.0), (11.9, 0.0)] {
            var tap = SpacebarComposingTouch()
            tap.update(dx: dx, dy: dy)
            XCTAssertTrue(tap.shouldTapOnRelease, "dx=\(dx) dy=\(dy) should remain a normal tap")
        }
    }

    /// GL2: defaults, titles, persistence, unknown values fall back.
    func testGL2SettingsDefaultsAndPersistence() throws {
        let (settings, defaults, suite) = try isolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(settings.glideSpeedMode, .accelerated)
        XCTAssertEqual(settings.glideHapticStyle, .mediumFirm)
        XCTAssertTrue(settings.glideHapticCooldownEnabled)
        XCTAssertEqual(SpacebarGlideHapticStyle.allCases.map(\.intensity), [0.45, 0.85, 0.65, nil])

        settings.glideSpeedMode = .fixed9
        settings.glideHapticStyle = .selection
        settings.glideHapticCooldownEnabled = false
        let reread = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(reread.glideSpeedMode, .fixed9)
        XCTAssertEqual(reread.glideHapticStyle, .selection)
        XCTAssertFalse(reread.glideHapticCooldownEnabled)

        defaults.set("warp", forKey: IOSKey2TextSettings.Keys.glideSpeedMode)
        XCTAssertEqual(settings.glideSpeedMode, .accelerated)
    }

    /// GL2: a style picked by hand is kept when the default changes; only an unset or unknown value
    /// gets the new default, and reading never writes it.
    func testGL2PickedHapticStyleSurvivesTheNewDefault() throws {
        let (settings, defaults, suite) = try isolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = IOSKey2TextSettings.Keys.glideHapticStyle
        for (stored, style) in [("softFirm", SpacebarGlideHapticStyle.softFirm), ("rigidSoft", .rigidSoft),
                                ("mediumFirm", .mediumFirm), ("selection", .selection)] {
            defaults.set(stored, forKey: key)
            XCTAssertEqual(settings.glideHapticStyle, style)
            XCTAssertEqual(defaults.string(forKey: key), stored)
        }
        defaults.removeObject(forKey: key)
        XCTAssertEqual(settings.glideHapticStyle, .mediumFirm)
        XCTAssertNil(defaults.object(forKey: key))
    }

    /// HT1: one picker only; the try-out strip plays the picked style like the keyboard does.
    @MainActor
    func testHT1TryOutUsesThePickedStyle() throws {
        XCTAssertEqual(SpacebarFeelSection.hapticNote, "滑空白鍵移動游標時，每移一格震一下")
        let tryOut = SpacebarHapticTryOut()
        for style in [SpacebarGlideHapticStyle.mediumFirm, .rigidSoft, .softFirm] {
            tryOut.step(1, style: style)
            XCTAssertEqual(tryOut.impact?.style, style)
        }
        XCTAssertEqual(tryOut.steps, 3)
        for style in SpacebarGlideHapticStyle.allCases {
            XCTAssertEqual(SpacebarHapticTryOut.impactStyle(for: style), KeyboardModel.impactStyle(for: style))
        }
    }

    /// GL3: with the cooldown on, at most one tick per 30 ms; off, every step ticks.
    func testGL3HapticCooldown() {
        var on = GlideHapticThrottle(isEnabled: true)
        XCTAssertTrue(on.shouldFire(at: 1.000))
        XCTAssertFalse(on.shouldFire(at: 1.010))
        XCTAssertFalse(on.shouldFire(at: 1.029))
        XCTAssertTrue(on.shouldFire(at: 1.031))
        var off = GlideHapticThrottle(isEnabled: false)
        XCTAssertTrue(off.shouldFire(at: 1.000))
        XCTAssertTrue(off.shouldFire(at: 1.001))
    }
}
