import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest
@testable import Taipo

/// Spec 066: the settings pages of the main app.
@MainActor
final class IOSSettingsCategoriesTests: XCTestCase {
    private final class NoRecorder: VoiceAudioRecorder {
        func start() throws {}
        func prepareStandby() throws {}
        func stop() -> [Float] { [] }
        func endSession() {}
    }
    private final class NoTranscriber: UnloadableVoiceTranscriber {
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {}
        func unload() {}
    }
    private final class NoNotifier: VoiceNotifier {
        func post(_ signal: VoiceSignal) {}
    }

    private final class NoReturn: ReturnTargetResolver {
        func target() -> ReturnTarget { .none }
    }

    private func emptyDefaults() throws -> (UserDefaults, String) {
        let suite = "com.unknowntpo.taipo.ios.test.settings.\(UUID().uuidString)"
        return (try XCTUnwrap(UserDefaults(suiteName: suite)), suite)
    }

    private func model(_ defaults: UserDefaults) -> AppModel {
        AppModel(settings: TaipoVoiceIPC.VoiceSettings(defaults: defaults), key2TextSettings: IOSKey2TextSettings(defaults: defaults),
                 store: nil, recorder: NoRecorder(), transcriber: NoTranscriber(), notifier: NoNotifier(),
                 resolver: NoReturn())
    }

    /// HP2: an empty App Group gives the same values as before the split.
    func testHP2DefaultsAreUnchanged() throws {
        let (defaults, suite) = try emptyDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = model(defaults)
        XCTAssertEqual(m.keycapLegendMode, .staticDualColor)
        XCTAssertTrue(m.hapticsEnabled)
        XCTAssertTrue(m.homingHapticsEnabled)
        XCTAssertTrue(m.softKeyMixEnabled)
        XCTAssertTrue(m.gripCalibrationEnabled)
        XCTAssertEqual(m.spatialCalibrationVariant, .twoZone)
        XCTAssertTrue(m.s2Enabled)
        XCTAssertFalse(m.developerModeEnabled)
        XCTAssertFalse(m.keyboardUsageShown)
        XCTAssertEqual(m.englishLegendStyle, .systemBlue)
        XCTAssertEqual(m.zhuyinLayoutAlignment, .standard)
        XCTAssertTrue(m.key2TextEnabled)
        XCTAssertTrue(m.enKey2TextEnabled)
        XCTAssertEqual(m.key2TextBeamSize, 2)
        XCTAssertEqual(m.modelVariant, .defaultVariant)
        XCTAssertNil(IOSKey2TextSettings(defaults: defaults).storedModelVariant, "Spec 054 DM1: opening the app stores no choice")
        let feel = IOSKey2TextSettings(defaults: defaults)
        XCTAssertEqual(feel.glideSpeedMode, .accelerated)
        XCTAssertEqual(feel.glideHapticStyle, .mediumFirm)
        XCTAssertTrue(feel.glideHapticCooldownEnabled)
        // 「分段上字」 defaults on since 2026-12-22; 「打標點先不送出」 stays default off.
        let trialSettings = GboardTrialSettings(defaults: defaults)
        let trial = trialSettings.snapshot
        XCTAssertTrue(trial.contains(.segmentPrefixCommit))
        XCTAssertFalse(trial.contains(.punctuationStays))
        XCTAssertTrue(trial.isSuperset(of: [.idlePunctuationBar, .emojiPanel, .symbolsAutoReturn, .dynamicReturnKey, .backspaceSwipeDelete]))
        trialSettings.setEnabled(.segmentPrefixCommit, false)
        XCTAssertFalse(GboardTrialSettings(defaults: defaults).isEnabled(.segmentPrefixCommit))
    }

    /// HP2: each control still writes the key the keyboard reads.
    func testHP2KeysAreUnchanged() throws {
        let (defaults, suite) = try emptyDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = model(defaults)
        m.keycapLegendMode = .dynamicAutoSwap
        m.hapticsEnabled = false
        m.homingHapticsEnabled = false
        m.softKeyMixEnabled = false
        m.gripCalibrationEnabled = false
        m.spatialCalibrationVariant = .hierarchical
        m.developerModeEnabled = true
        m.keyboardUsageShown = true
        m.englishLegendStyle = .neutralGray
        m.zhuyinLayoutAlignment = .grid
        m.key2TextEnabled = false
        m.enKey2TextEnabled = false
        m.key2TextBeamSize = 1
        XCTAssertEqual(defaults.string(forKey: "ios.keyboard.keycapLegendMode"), "dynamic_auto_swap")
        for key in ["ios.keyboard.hapticsEnabled", "ios.keyboard.homingHapticsEnabled", "ios.key2text.softKeyMixEnabled",
                    "ios.keyboard.gripCalibrationEnabled", "ios.key2text.enabled", "ios.key2text.enKey2TextEnabled"] {
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, false, key)
        }
        XCTAssertEqual(defaults.string(forKey: "ios.keyboard.spatialCalibration.variant"), SpatialCalibrationVariant.hierarchical.rawValue)
        XCTAssertEqual(defaults.object(forKey: "ios.developerModeEnabled") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "ios.keyboard.usageShown") as? Bool, true)
        XCTAssertTrue(model(defaults).keyboardUsageShown, "the switch shows the stored choice")
        XCTAssertEqual(defaults.string(forKey: "ios.keyboard.englishLegendStyle"), "neutral_gray")
        XCTAssertEqual(defaults.string(forKey: "ios.keyboard.zhuyinLayoutAlignment"), "grid")
        XCTAssertEqual(defaults.object(forKey: "ios.key2text.beamSize") as? Int, 1)
    }

    /// Spec 063 US1: pictures of 「開發者選項」 with the switch, for a person to look at.
    func testUS1DeveloperPagePictures() throws {
        let (defaults, suite) = try emptyDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let m = model(defaults)
        m.developerModeEnabled = true
        m.keyboardUsageShown = true
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for width in [402.0, 375.0] {
            for dark in [false, true] {
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(x: 0, y: 0, width: width, height: 874)
                window.overrideUserInterfaceStyle = dark ? .dark : .light
                window.rootViewController = UIHostingController(rootView: NavigationStack { DeveloperPage(model: m) })
                window.isHidden = false
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.4))
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                window.isHidden = true
                window.rootViewController = nil
                let png = try XCTUnwrap(image.pngData())
                if let dir = ProcessInfo.processInfo.environment["TAIPO_SHOT_DIR"] {
                    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("developer-page-\(dark ? "dark" : "light")-\(Int(width)).png"))
                }
            }
        }
    }

    /// HP12: the app model without the voice model: no microphone, no recording, no standby. The end of
    /// the download clears the reason; deleting the model ends a standby.
    func testHP12NoModelRecordsNothing() throws {
        let (defaults, suite) = try emptyDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: folder) }
        let models = folder.appendingPathComponent("model")
        let manager = IOSQwen3ASRModelManager(modelDirectory: models)
        var microphone = 0
        let m = AppModel(
            settings: TaipoVoiceIPC.VoiceSettings(defaults: defaults), key2TextSettings: IOSKey2TextSettings(defaults: defaults),
            modelManager: manager, store: VoiceStore(container: DirectoryContainer(url: folder.appendingPathComponent("voice"))),
            recorder: NoRecorder(), transcriber: NoTranscriber(), notifier: NoNotifier(), resolver: NoReturn(),
            requestMicrophone: { microphone += 1; $0(true) }, isModelReady: { manager.isModelReady })
        m.open(VoiceURL.start(session: "A"), inForeground: true)
        XCTAssertEqual(m.code, .modelUnavailable)
        XCTAssertEqual(microphone, 0)
        XCTAssertFalse(m.isRecording || m.s2Active || m.returnStatus == .manualReturn, "the voice screen would cover the download page")

        for file in IOSQwen3ASRModelManifest.files {
            let url = models.appendingPathComponent(file.relativePath)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: url)
        }
        try IOSQwen3ASRModelManifest.writeVerifiedMarker(in: models)
        manager.refreshState()
        XCTAssertEqual(m.code, .idle, "the reason is gone")
        m.open(VoiceURL.start(session: "B"), inForeground: true)
        XCTAssertTrue(m.isRecording && m.s2Active)

        manager.deleteModel()
        XCTAssertFalse(m.isRecording || m.s2Active, "nothing can be recognized, the microphone is released")
        XCTAssertNotEqual(m.returnStatus, .manualReturn)
    }

    /// The app model over `files`, installed in a folder of its own, with a standby recorder.
    private func voiceModel(
        _ files: [Qwen3ASRModelFile] = IOSQwen3ASRModelManifest.files, installed: Bool = true,
        clock: @escaping () -> Double = { Date().timeIntervalSince1970 }
    ) throws -> (AppModel, IOSQwen3ASRModelManager, VoiceStore) {
        let (defaults, suite) = try emptyDefaults()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let models = folder.appendingPathComponent("model")
        if installed {
            for file in files {
                let url = models.appendingPathComponent(file.relativePath)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data([1]).write(to: url)
            }
            try IOSQwen3ASRModelManifest.writeVerifiedMarker(in: models, files: files)
        }
        let manager = IOSQwen3ASRModelManager(modelDirectory: models, files: files)
        let store = VoiceStore(container: DirectoryContainer(url: folder.appendingPathComponent("voice")))
        let m = AppModel(
            settings: TaipoVoiceIPC.VoiceSettings(defaults: defaults), key2TextSettings: IOSKey2TextSettings(defaults: defaults),
            modelManager: manager, store: store, recorder: NoRecorder(), transcriber: NoTranscriber(), now: clock,
            notifier: NoNotifier(), resolver: NoReturn(), isModelReady: { manager.isModelReady })
        return (m, manager, store)
    }

    /// HP16: a file of the model is gone while the app runs. The next voice key, by the link or in place
    /// in a standby, brings the download button back.
    func testHP16MissingFileOffersTheDownload() throws {
        for gone in [IOSQwen3ASRModelManifest.files[0].relativePath, IOSQwen3ASRModelManifest.verifiedMarkerFileName] {
            for inPlace in [true, false] {
                let (m, manager, store) = try voiceModel()
                guard case .ready = manager.state else { return XCTFail("not installed") }
                if inPlace {
                    m.open(VoiceURL.start(session: "A"), inForeground: true)
                    m.cancel()
                    XCTAssertTrue(m.s2Active)
                }
                try FileManager.default.removeItem(at: manager.modelDirectory.appendingPathComponent(gone))
                if inPlace {
                    try store.write(VoiceCommand(action: .start, session: "B", createdAt: Date().timeIntervalSince1970))
                    m.commandReady(inForeground: false)
                } else {
                    m.open(VoiceURL.start(session: "B"), inForeground: true)
                }
                XCTAssertEqual(m.code, .modelUnavailable)
                XCTAssertEqual(manager.state, .notInstalled, "\(gone), in place \(inPlace): the page still says 「已下載」")
                XCTAssertEqual(VoiceInputPage.summary(manager.state), "未下載")
            }
        }
    }

    /// HP16: a voice key during a download or after a failed one does not change what the page shows.
    func testHP16DownloadingAndFailedStay() async throws {
        let file = Qwen3ASRModelFile(relativePath: "a.onnx", expectedSHA256: "0", approxBytes: 1,
                                     customURL: FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)"))
        let (m, manager, _) = try voiceModel([file], installed: false)
        manager.startDownload()
        let downloading = manager.state
        guard case .downloading = downloading else { return XCTFail("\(downloading)") }
        m.open(VoiceURL.start(session: "A"), inForeground: true)
        XCTAssertEqual(m.code, .modelUnavailable)
        XCTAssertEqual(manager.state, downloading)
        for _ in 0 ..< 200 where manager.isBusy { try await Task.sleep(nanoseconds: 50_000_000) }
        let failed = manager.state
        guard case .failed = failed else { return XCTFail("\(failed)") }
        m.open(VoiceURL.start(session: "B"), inForeground: true)
        XCTAssertEqual(manager.state, failed)
    }

    /// HP17: what the cursor of 「試打」 waits for: a recognition, or a result the keyboard has not inserted.
    func testHP17PendingVoiceSession() throws {
        var now = 1_000.0
        let (m, _, store) = try voiceModel(clock: { now })
        XCTAssertNil(m.pendingVoiceSession, "never used the voice input")
        m.open(VoiceURL.start(session: "A"), inForeground: true)
        XCTAssertNil(m.pendingVoiceSession, "recording: no text yet, the user may edit")
        m.stop()
        XCTAssertEqual(m.code, .recognizing)
        XCTAssertEqual(m.pendingVoiceSession, "A")
        let (waiting, _, results) = try voiceModel(clock: { now })
        try results.write(VoiceResult(session: "R", text: "字", createdAt: now))
        XCTAssertEqual(waiting.pendingVoiceSession, "R")
        now += VoiceTiming.resultLifetime + 1
        XCTAssertNil(waiting.pendingVoiceSession, "the keyboard drops it too")
        results.removeResult()
        XCTAssertNil(waiting.pendingVoiceSession, "inserted")
        XCTAssertNil(store.result)
    }

    /// HP4: the colours on the real system backgrounds, computed in both modes.
    func testHP4Contrast() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            func rgb(_ color: UIColor) -> WCAGContrast.RGB {
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                color.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
                XCTAssertEqual(a, 1, "opaque")
                return .init(r: r, g: g, b: b)
            }
            for (surface, background) in [("row", UIColor.secondarySystemGroupedBackground), ("page", .systemGroupedBackground)] {
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(rgb(.label), rgb(background)), 4.5, "primary on \(surface)")
                for (name, color) in [("accent", Color.settingsAccent), ("secondary", .settingsSecondaryText),
                                      ("destructive", .settingsDestructive), ("warning", .settingsWarning)] {
                    let ratio = WCAGContrast.ratio(rgb(UIColor(color)), rgb(background))
                    print("[HP4] \(style == .dark ? "dark" : "light") \(surface) \(name): \(String(format: "%.2f", ratio)):1")
                    XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(name) on \(surface)")
                }
            }
            for (name, fill) in [("primary", Color.settingsPrimaryButton), ("recording", .settingsRecordingButton)] {
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(rgb(UIColor(fill)), .init(hex: 0xFFFFFF)), 4.5, "white text on the \(name) button")
            }
            // The voice screen and the touch test also put secondary text on these.
            for (name, surface) in [("voice screen", UIColor.systemBackground), ("heatmap key", UIColor(Color.settingsKeycap))] {
                XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(rgb(UIColor(.settingsSecondaryText)), rgb(surface)), 4.5, "secondary on the \(name)")
            }
            let on = rgb(UIColor(.settingsSwitchOn))
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(on, rgb(.secondarySystemGroupedBackground)), 3)
            XCTAssertGreaterThanOrEqual(WCAGContrast.ratio(on, .init(hex: 0xFFFFFF)), 3, "the white knob")
        }
        XCTAssertGreaterThanOrEqual(SettingsMetrics.minimumRowHeight, 44)
    }

    /// HP19: both capsules are at least 44 pt high at every text size, and no wider than the narrowest
    /// iPhone (320 pt with Display Zoom) minus the margins: larger text wraps. The icons differ.
    func testHP19QuietCapsuleSize() {
        let room: CGFloat = 320 - 2 * 16
        XCTAssertNotNil(UIImage(systemName: "gearshape"))
        XCTAssertNotNil(UIImage(systemName: "mic.slash"))
        for (title, icon) in [("查看設定", "gearshape"), ("結束語音待命", "mic.slash")] {
            var last: CGFloat = 0
            for size in DynamicTypeSize.allCases {
                let button = Button(title, action: { XCTFail("not tapped") })
                    .buttonStyle(VoiceCapsuleButtonStyle(icon: icon, outlineInIncreasedContrast: true))
                    .environment(\.dynamicTypeSize, size)
                let fit = UIHostingController(rootView: button).sizeThatFits(in: CGSize(width: room, height: 2_000))
                XCTAssertGreaterThanOrEqual(fit.height, 44, "\(title) \(size)")
                XCTAssertGreaterThanOrEqual(fit.width, 44, "\(title) \(size)")
                XCTAssertLessThanOrEqual(fit.width, room + 0.5, "\(title) \(size): wider than the screen")
                XCTAssertGreaterThanOrEqual(fit.height, last, "\(title) \(size): the text does not grow")
                last = fit.height
            }
            XCTAssertGreaterThan(last, 60, "\(title): the largest text size is not used")
        }
        XCTAssertGreaterThanOrEqual(VoiceScreenMetrics.capsuleGap, 8)
        XCTAssertGreaterThanOrEqual(VoiceScreenMetrics.hintGap, 24)
    }

    /// HP23: the approved space above the first item.
    func testHP23LargeTitleSpacing() {
        XCTAssertEqual(SettingsMetrics.largeTitleScrollMargin, 12)
    }

    /// HP24: the built app has a version, a build number and the date its build script wrote, and the row shows the date.
    func testHP24BuiltAppHasVersionDetails() throws {
        let details = SettingsVersionDetails(info: try XCTUnwrap(Bundle.main.infoDictionary))
        XCTAssertNotEqual(details.version, "0")
        XCTAssertNotNil(details.build)
        let date = try XCTUnwrap(details.updateDate, "the build script wrote no date")
        XCTAssertNotNil(date.range(of: "^20[0-9]{2}/[0-9]{2}/[0-9]{2}$", options: .regularExpression), date)
        func height(_ info: [String: Any]) -> CGFloat {
            let row = SettingsVersionRow(details: SettingsVersionDetails(info: info)).environment(\.dynamicTypeSize, .accessibility3)
            return UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: 320, height: 2_000)).height
        }
        let version = ["CFBundleShortVersionString": "1.1", "CFBundleVersion": "29"]
        XCTAssertGreaterThan(height(version.merging(["TaipoBuildDate": date]) { $1 }), height(version) + 10, "the row does not show the date")
    }

    /// HP5: the approved rows, in order. 「回報問題」 and the version are not pages: they are the first and the last
    /// row of the group of 「隱私與授權」 (`testHP5FeedbackAndVersionRows`).
    func testHP5HomeRowsAndTrialOrder() {
        XCTAssertEqual(SettingsHomePage.groups.map { $0.map(\.title) },
                       [["試打", "啟用鍵盤"], ["外觀與手感", "手滑修正", "語音輸入", "試用功能"], ["隱私與授權"]])
        XCTAssertEqual(Set(SettingsHomePage.groups.joined()).union([.developer]), Set(SettingsPage.allCases), "every page has a row")
        XCTAssertEqual(TrialFeaturesPage.order.first, .segmentPrefixCommit)
        XCTAssertEqual(TrialFeaturesPage.order.count, GboardTrialFeature.allCases.count)
        XCTAssertEqual(Set(TrialFeaturesPage.order), Set(GboardTrialFeature.allCases), "each trial feature once")
        XCTAssertTrue(GboardTrialFeature.allCases.allSatisfy { !TrialFeaturesPage.title($0).isEmpty })
        XCTAssertEqual(TryOutPage.examples.count, 14)
        XCTAssertTrue(TryOutPage.featured.allSatisfy { phrase in TryOutPage.examples.contains { $0.phrase == phrase } })
    }
}
