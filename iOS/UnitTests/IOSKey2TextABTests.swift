import Foundation
import TaipoIME
import TaipoIOSShared
import TaipoKey2Text
import TaipoKey2TextCoreML
import UIKit
import XCTest

/// Single-model Key2Text v4 verification (iOS 1.0.0: v3.1 removed) and EN 26-key slip rescue.
final class IOSKey2TextABTests: XCTestCase {
    // MARK: - AB7 settings (Single v4 Lock)

    func testAB7_modelVariantSingleV4LockLegacyFallbackAndENTogglePersistence() throws {
        let suite = "com.unknowntpo.taipo.ios.test.ab.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = IOSKey2TextSettings(defaults: defaults)

        // v4 is the default and the only bundled model; v5 exists only as a TestFlight experiment
        // that a default build (TAIPO_BUNDLE_V5_EXP unset) never bundles.
        XCTAssertEqual(IOSKey2TextModelVariant.allCases, [.v4, .v5])
        XCTAssertEqual(IOSKey2TextModelVariant.defaultVariant, .v4)
        // The bundled set is checked in IOSKey2TextSmokeTests.testBundledModelSubsetExcludesDesktopB4.
        XCTAssertEqual(IOSKey2TextModelVariant.v5.bundledFolderName, "key2text-v5")
        XCTAssertEqual(IOSKey2TextModelVariant(telemetryCode: 5), .v5)
        settings.storedModelVariant = .v5
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4, "a stored v5 falls back to v4 when v5 is not bundled")
        XCTAssertEqual(settings.modelVariant(bundled: [.v4, .v5]), .v5)
        settings.storedModelVariant = nil
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4)
        XCTAssertNil(settings.modelVariant(bundled: []))

        // Stored v4 persists; legacy "v3.1" or unknown values safely resolve to v4.
        settings.storedModelVariant = .v4
        XCTAssertEqual(IOSKey2TextSettings(defaults: defaults).storedModelVariant, .v4)
        defaults.set("v3.1", forKey: IOSKey2TextSettings.Keys.modelVariant)
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4)
        defaults.set("v9", forKey: IOSKey2TextSettings.Keys.modelVariant)
        XCTAssertNil(settings.storedModelVariant)
        XCTAssertEqual(settings.modelVariant(bundled: [.v4]), .v4)

        // EN 26-key Key2Text defaults on and persists.
        XCTAssertTrue(settings.enKey2TextEnabled)
        settings.enKey2TextEnabled = false
        XCTAssertFalse(IOSKey2TextSettings(defaults: defaults).enKey2TextEnabled)

        // Telemetry carries only the variant code (IV29); legacy 31 and unknown codes read as 0.
        var telemetry = IOSKey2TextTelemetry(state: .ready, activeVariantCode: 4)
        settings.writeTelemetry(telemetry)
        XCTAssertEqual(settings.readTelemetry().activeVariantCode, 4)
        XCTAssertEqual(IOSKey2TextTelemetry(activeVariantCode: 31).activeVariantCode, 0)
        telemetry = IOSKey2TextTelemetry(activeVariantCode: 7)
        XCTAssertEqual(telemetry.activeVariantCode, 0)
        XCTAssertEqual(IOSKey2TextModelVariant.v4.bundledFolderName, "key2text-v4")
    }

    // MARK: - AB8 one resident model

    private final class LoadTracker: @unchecked Sendable {
        private final class WeakBox { weak var object: AnyObject?; init(_ o: AnyObject) { object = o } }
        private let lock = NSLock()
        private var networks: [WeakBox] = []
        private(set) var loads: [String] = []
        private(set) var maxLiveAtLoad = 0

        var liveCount: Int { lock.withLock { networks.filter { $0.object != nil }.count } }

        func load(_ directory: URL, _ units: Key2TextComputeUnits) throws -> Key2TextConverter {
            lock.withLock {
                maxLiveAtLoad = max(maxLiveAtLoad, networks.filter { $0.object != nil }.count)
            }
            let converter = try IOSKey2TextEngine.defaultConverterLoader(directory, units)
            lock.withLock {
                networks.append(WeakBox(converter.network as AnyObject))
                loads.append(directory.lastPathComponent)
            }
            return converter
        }
    }

    private func requireV4Model() throws -> [IOSKey2TextModelVariant: URL] {
        let dirs = IOSKey2TextEngine.bundledModelDirectories
        guard dirs[.v4] != nil else {
            throw XCTSkip("iOS 1.0.0 requires iOS/Vendor/key2text-v4 bundled")
        }
        return dirs
    }

    func testAB8_singleV4ResidentModelLoadsUnloadsAndReloadsCleanly() throws {
        let dirs = try requireV4Model()
        let tracker = LoadTracker()
        let engine = IOSKey2TextEngine(
            modelDirectories: dirs,
            initialVariant: .v4,
            settings: nil,
            converterLoader: { try tracker.load($0, $1) }
        )
        XCTAssertEqual(engine.selectedModelVariant, .v4)
        XCTAssertNil(engine.loadedModelVariant)

        let conversion = engine.convertSync(keys: "hello world", beamSize: 1, timeout: 60)
        XCTAssertNotNil(conversion, "decode on v4 failed")
        XCTAssertEqual(engine.loadedModelVariant, .v4)
        XCTAssertEqual(engine.currentTelemetry().activeVariantCode, IOSKey2TextModelVariant.v4.telemetryCode)
        XCTAssertEqual(tracker.liveCount, 1, "exactly one CoreML network resident")
        XCTAssertEqual(tracker.loads, ["key2text-v4"])
        XCTAssertEqual(tracker.maxLiveAtLoad, 0)
        XCTAssertFalse(engine.selectModelVariant(.v4), "re-selecting v4 is a no-op")

        engine.unload()
        let released = expectation(description: "unloaded")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { released.fulfill() }
        wait(for: [released], timeout: 5)
        XCTAssertEqual(tracker.liveCount, 0)
        XCTAssertEqual(engine.currentTelemetry().activeVariantCode, 0)

        // Lazy reload after unload keeps maxLiveAtLoad == 0.
        let reloaded = engine.convertSync(keys: "hello world", beamSize: 1, timeout: 60)
        XCTAssertNotNil(reloaded)
        XCTAssertEqual(tracker.liveCount, 1)
        XCTAssertEqual(tracker.maxLiveAtLoad, 0)
    }

    // MARK: - AB11 v4.2 <-> v5 switch keeps one model resident

    /// The v5 experiment never holds two 27 MB models: switching releases the old converter on
    /// the worker before the other variant loads. Both variants point at the bundled v4 folder
    /// here, so the test needs no v5 asset; the tracker counts live CoreML networks at each load.
    func testAB11_variantSwitchReleasesOldModelBeforeLoadingNew() throws {
        let dirs = try requireV4Model()
        let v4 = try XCTUnwrap(dirs[.v4])
        let tracker = LoadTracker()
        let engine = IOSKey2TextEngine(
            modelDirectories: [.v4: v4, .v5: v4],
            initialVariant: .v4,
            settings: nil,
            converterLoader: { try tracker.load($0, $1) }
        )
        XCTAssertNotNil(engine.convertSync(keys: "hello world", beamSize: 1, timeout: 60))
        XCTAssertEqual(engine.loadedModelVariant, .v4)
        XCTAssertEqual(tracker.liveCount, 1)

        for (step, variant) in [IOSKey2TextModelVariant.v5, .v4, .v5].enumerated() {
            XCTAssertTrue(engine.selectModelVariant(variant))
            XCTAssertNil(engine.loadedModelVariant, "selecting drops the loaded variant at once")
            XCTAssertNotNil(engine.convertSync(keys: "hello world", beamSize: 1, timeout: 60), "decode after switch \(step)")
            XCTAssertEqual(engine.loadedModelVariant, variant)
            XCTAssertEqual(engine.currentTelemetry().activeVariantCode, variant.telemetryCode)
            XCTAssertEqual(tracker.maxLiveAtLoad, 0, "the old model was released before the new one loaded (switch \(step))")
            XCTAssertEqual(tracker.liveCount, 1, "exactly one CoreML network resident after switch \(step)")
        }
        XCTAssertEqual(tracker.loads.count, 4)
    }

    // MARK: - AB10 real CoreML v4 English

    private static let width = 402.0

    private static func softKey(intended: Character, slipTo: Character? = nil) -> Key2TextSoftKey {
        let keys = GboardEnglishGeometry.makeKeys(keyboardWidth: width)
        let a = keys.first { $0.char == intended }!.frame
        var x = a.midX, y = a.midY
        if let slipTo, let b = keys.first(where: { $0.char == slipTo })?.frame {
            x += 0.58 * (b.midX - a.midX)
            y += 0.58 * (b.midY - a.midY)
        }
        return SpatialTouchNormalizer.computeTopKSoftKeys(
            x: x, y: y, keys: keys,
            unitKeyWidth: GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: width),
            keyHeight: GboardEnglishGeometry.keyHeight
        )!
    }

    /// Types `intended` like a finger would: `slips[index]` moves that touch 58% toward a neighbor.
    private static func compose(_ intended: String, slips: [Int: Character] = [:]) -> EnglishKey2TextComposition {
        var composition = EnglishKey2TextComposition()
        for (index, ch) in intended.enumerated() {
            if ch == " " { composition.appendSpace(); continue }
            let sk = softKey(intended: ch, slipTo: slips[index])
            composition.append(sk.primaryKey, softKey: sk)
        }
        return composition
    }

    func testAB10_realCoreMLv4FixesEnglishSlips() throws {
        let dirs = try requireV4Model()
        let engine = IOSKey2TextEngine(modelDirectories: dirs, initialVariant: .v4, settings: nil)
        let beam = KeyboardModel.englishPauseBeamSize
        let cases: [(name: String, composition: EnglishKey2TextComposition, mustContain: String)] = [
            ("hello_world", Self.compose("hello world"), "hello world"),
            // `practice`: its `i` (index 20) lands 58% toward `o`, so the keys read `practoce`.
            ("practoce", Self.compose("this is a good practice of using it", slips: [20: "o"]), "practice"),
            ("consumer_group", Self.compose("consumer group"), "consumer group"),
        ]
        var passed = 0
        for item in cases {
            var composition = item.composition
            let keys = composition.keys
            if item.name == "practoce" { XCTAssertTrue(keys.contains("practoce"), keys) }
            let beamResult = try XCTUnwrap(engine.convertSync(keys: keys, softKeys: composition.softKeys, beamSize: beam, timeout: 60))
            let greedy = engine.convertSync(keys: keys, softKeys: composition.softKeys, beamSize: 1, timeout: 60)
            composition.applyConversion(beamResult.text, forKeys: keys)
            print("[AB10] \(item.name) keys=\(keys) beam\(beam)=\(beamResult.text) beam1=\(greedy?.text ?? "nil") commit=\(composition.commitText) \(String(format: "%.0f ms", beamResult.latencyMs))")
            XCTAssertTrue(composition.commitText.contains(item.mustContain), "\(item.name): \(composition.commitText)")
            XCTAssertTrue(composition.commitText.unicodeScalars.allSatisfy(\.isASCII), "\(item.name) hallucinated non-ASCII")
            if composition.commitText.contains(item.mustContain) { passed += 1 }
        }
        XCTAssertEqual(engine.loadedModelVariant, .v4)
        XCTAssertTrue(engine.supportsSoftKeyMix)
        print("[AB10] passed \(passed)/\(cases.count)")
    }
}

/// Spec 054 AB9: `KeyboardModel` routes EN 26-key letters into Key2Text only when allowed.
@MainActor
final class IOSKeyboardEnglishRoutingTests: XCTestCase {
    private var saved: (en: Bool, k2t: Bool, variant: IOSKey2TextModelVariant?)!
    private let settings = IOSKey2TextSettings()

    override func setUp() async throws {
        // Spec 053 MF14: the attached-keyboard pool is process-wide; start empty.
        KeyboardViewController.resetAttachedControllersForTesting()
        saved = (settings.enKey2TextEnabled, settings.key2textEnabled, settings.storedModelVariant)
        guard IOSKey2TextEngine.bundledVariants.contains(.v4) else {
            throw XCTSkip("Spec 054 AB9 needs iOS/Vendor/key2text-v4 bundled")
        }
    }

    override func tearDown() async throws {
        settings.enKey2TextEnabled = saved.en
        settings.key2textEnabled = saved.k2t
        settings.storedModelVariant = saved.variant
        if let restored = settings.modelVariant(bundled: KeyboardModel.key2TextEngine.availableModelVariants) {
            KeyboardModel.key2TextEngine.selectModelVariant(restored)
        }
    }

    func testAB9_englishLettersRouteThroughKey2TextOnlyWhenAllowed() throws {
        weak var weakVC: KeyboardViewController?
        weak var weakModel: KeyboardModel?
        try autoreleasepool {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 420, height: 400))
            let vc = KeyboardViewController()
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            // Spec 053 MF12: the keyboard UI is built on appear, not in `viewDidLoad`.
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
            weakVC = vc
            vcForEcho = vc
            let model = try XCTUnwrap(vc.modelForLeakTest)
            weakModel = model
            try runRouting(model)
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
            window.rootViewController = nil
            window.isHidden = true
        }
        // Spec 053 MF10: the controller and model of this test are gone before the next test runs.
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        XCTAssertNil(weakVC)
        XCTAssertNil(weakModel)
    }

    private weak var vcForEcho: KeyboardViewController?
    private func runRouting(_ model: KeyboardModel) throws {

        settings.key2textEnabled = true
        settings.enKey2TextEnabled = true
        settings.storedModelVariant = .v4
        model.appeared()
        model.switchPage(.english)
        XCTAssertEqual(KeyboardModel.key2TextEngine.selectedModelVariant, .v4)
        XCTAssertTrue(model.isKey2TextActiveForEnglish)

        // Enabled, non-secure, v4: letters and Space compose; Return commits.
        model.typeEnglishCharacter("H")
        model.typeEnglishCharacter("i")
        model.pressDirectSpace()
        model.typeEnglishCharacter("u")
        XCTAssertEqual(model.englishComposition.keys, "Hi u")
        XCTAssertTrue(model.isComposing)
        XCTAssertEqual(model.candidates.last, "Hi u")
        model.pressDirectBackspace()
        XCTAssertEqual(model.englishComposition.keys, "Hi ")
        model.pressDirectReturn()
        XCTAssertTrue(model.englishComposition.isEmpty)
        XCTAssertFalse(model.isComposing)

        // A late host callback (outside the 0.15 s self-mutation window): when the text before the
        // caret still ends with our marked text it is an echo and the composition stays; when it
        // does not, it is a real host change and the typed text is kept as is.
        let context = try XCTUnwrap(vcForEcho?.textDocumentProxy.documentContextBeforeInput)
        let echo = String(context.suffix(3))
        try XCTSkipUnless(echo.first?.isLetter == true && echo.allSatisfy { $0.isLetter || $0 == " " }, "context \(context)")
        for ch in echo { ch == " " ? model.pressDirectSpace() : model.typeEnglishCharacter(String(ch)) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        model.hostChanged()
        XCTAssertEqual(model.englishComposition.keys, echo, "echo of own marked text keeps the composition")
        model.pressDirectReturn()
        model.typeEnglishCharacter("q")
        model.typeEnglishCharacter("z")
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        model.hostChanged()
        XCTAssertEqual(model.englishComposition.keys, "qz", "the field did not change: its text before the caret never counts the marked text")
        model.hostTextContextForTesting = { ("H", nil) }  // the caret went back into the text
        model.hostChanged()
        model.hostTextContextForTesting = nil
        XCTAssertTrue(model.englishComposition.isEmpty, "real host change ends the composition")

        // Switching EN -> 注 commits the composition.
        model.typeEnglishCharacter("a")
        model.switchPage(.zhuyin)
        XCTAssertTrue(model.englishComposition.isEmpty)
        model.switchPage(.english)

        // EN Key2Text off: direct insert.
        settings.enKey2TextEnabled = false
        model.appeared()
        XCTAssertFalse(model.isKey2TextActiveForEnglish)
        model.typeEnglishCharacter("h")
        XCTAssertTrue(model.englishComposition.isEmpty)
        XCTAssertFalse(model.isComposing)

        // Secure Input: direct insert even with EN Key2Text on.
        settings.enKey2TextEnabled = true
        model.appeared()
        model.secureInputOverrideForTesting = true
        model.typeEnglishCharacter("p")
        XCTAssertTrue(model.isSecureInput)
        XCTAssertFalse(model.isKey2TextActiveForEnglish)
        XCTAssertTrue(model.englishComposition.isEmpty)
        model.secureInputOverrideForTesting = false
        model.typeEnglishCharacter("q")
        XCTAssertFalse(model.isSecureInput)
        model.pressDirectReturn()

        // Entering Secure Input mid-composition discards it (nothing reaches Key2Text).
        model.switchPage(.english)
        model.typeEnglishCharacter("z")
        XCTAssertFalse(model.englishComposition.isEmpty)
        model.secureInputOverrideForTesting = true
        model.typeEnglishCharacter("x")
        XCTAssertTrue(model.englishComposition.isEmpty)
        model.secureInputOverrideForTesting = false
        model.typeEnglishCharacter("y")
        model.pressDirectReturn()
    }
}
