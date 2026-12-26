import AVFoundation
import CryptoKit
import Foundation
@testable import Taipo
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoVoiceIPC
import UIKit
import XCTest

/// Permanent unit tests covering the iOS 1.0.0 hardening & Solution B cross-App voice deliverables:
/// 1. Read-only `mmap` binary `Lexicon` equivalence and SHA-256 freshness guard on iOS.
/// 2. Idle CoreML unload timer (25 s default, injectable) and decode race safety.
/// 3. Per-decode telemetry throttling in normal mode vs live updates in Developer Mode.
/// 4. Memory warning release of `Lexicon.sharedCharacterReadings()`.
/// 5. `UIBackgroundModes == ["audio"]` ONLY, zero PiP, `1.0.0` version,
///    and valid `PrivacyInfo.xcprivacy` in both `Taipo.app` and `TaipoKeyboard.appex`.
/// 6. S2-off single-shot cross-App voice flow (App A start -> background heartbeat alive ->
///    App B stop -> immediate release + transcribe + auto-insert into App B; plus cancel).
/// 10. Item #170 Pure S2 standby through the real `AppModel` + `MicRecorder`: 1st 「說」 jumps once,
///     later taps in other Apps record with zero jump; manual end, 120 s idle and 600 s max release.
final class IOSMemoryHardeningTests: XCTestCase {
    private static func sha256Hex(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 1. Mmap Lexicon & Freshness Guard

    func testMmapLexiconBundledFreshnessAndEquivalence() throws {
        let mmapLex = try Lexicon.bundled()
        XCTAssertTrue(mmapLex.isMemoryMapped, "iOS TaipoCore.framework must load mmap zh.tlex + en.tlex")

        let urls = try XCTUnwrap(Lexicon.bundledTSVURLs)
        XCTAssertEqual(mmapLex.zhSourceSHA256Hex, try Self.sha256Hex(of: urls.zh))
        XCTAssertEqual(mmapLex.enSourceSHA256Hex, try Self.sha256Hex(of: urls.en))

        let tsvLex = try Lexicon.bundledFromTSV()
        XCTAssertFalse(tsvLex.isMemoryMapped)

        let mEn = mmapLex.makeEnglishPrefixIndex()
        let tEn = tsvLex.makeEnglishPrefixIndex()
        XCTAssertEqual(mEn.minWordLogp, tEn.minWordLogp, accuracy: 1e-6)
        XCTAssertEqual(mEn.maxWordLogp, tEn.maxWordLogp, accuracy: 1e-6)
        for prefix in ["a", "th", "hel", "hello", "pract", "consumer", "zzzz"] {
            if let expected = tEn.maxLogp(forPrefix: prefix) {
                XCTAssertEqual(try XCTUnwrap(mEn.maxLogp(forPrefix: prefix)), expected, accuracy: 1e-6)
            } else {
                XCTAssertNil(mEn.maxLogp(forPrefix: prefix))
            }
        }

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-ios-mmap-eq-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let mDec = try Decoder(lexicon: mmapLex, userDictionaryURL: tmp.appendingPathComponent("m.json"))
        let tDec = try Decoder(lexicon: tsvLex, userDictionaryURL: tmp.appendingPathComponent("t.json"))
        for input in ["ji3", "su3cl3", "hello", "helo", "5k4ek7 is", "rup wu0 wu0 fu4"] {
            XCTAssertEqual(
                mDec.decode(input, previousLanguage: .zh, deep: true).candidates.map(\.text),
                tDec.decode(input, previousLanguage: .zh, deep: true).candidates.map(\.text),
                "mmap vs TSV decoder mismatch for \(input)"
            )
        }
    }

    // MARK: - 2. Idle CoreML Unload & Race Safety

    @MainActor
    func testIdleCoreMLUnloadTimerCancelsOnAttachAndFiresWhenEmpty() throws {
        _ = try requireBundledKey2TextV4()
        KeyboardViewController.resetAttachedControllersForTesting()
        defer { KeyboardViewController.resetAttachedControllersForTesting() }

        KeyboardViewController.idleUnloadTimeout = 0.25
        let engine = KeyboardModel.key2TextEngine
        engine.clearMemoryWarningHoldForNextComposition()
        let warmup = try XCTUnwrap(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        XCTAssertFalse(warmup.text.isEmpty)
        XCTAssertTrue(engine.isLoaded)

        func pump(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }

        func makeShownVC() -> (UIWindow, KeyboardViewController) {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
            let vc = KeyboardViewController()
            window.rootViewController = vc
            window.isHidden = false
            vc.loadViewIfNeeded()
            vc.beginAppearanceTransition(true, animated: false)
            vc.endAppearanceTransition()
            vc.view.layoutIfNeeded()
            return (window, vc)
        }

        func disappear(_ vc: KeyboardViewController) {
            vc.beginAppearanceTransition(false, animated: false)
            vc.endAppearanceTransition()
        }

        var pairA: (UIWindow, KeyboardViewController)? = makeShownVC()
        var pairB: (UIWindow, KeyboardViewController)? = makeShownVC()
        pump(0.05)

        // Detaching A while B is still attached must NOT schedule idle unload.
        disappear(pairA!.1)
        pump(0.45)
        XCTAssertTrue(engine.isLoaded, "CoreML must stay loaded while another controller is attached")

        // Detaching B empties attachedControllers; re-attaching A before 0.25 s cancels the timer.
        disappear(pairB!.1)
        pump(0.08)
        pairA!.1.beginAppearanceTransition(true, animated: false)
        pairA!.1.endAppearanceTransition()
        pump(0.45)
        XCTAssertTrue(engine.isLoaded, "Re-attaching a controller must cancel the pending idle unload")

        // Detaching A leaves attachedControllers empty; after 0.25 s CoreML must unload cleanly.
        disappear(pairA!.1)
        pump(0.65)
        XCTAssertFalse(engine.isLoaded, "Idle CoreML unload did not fire after attachedControllers became empty")
        XCTAssertNil(engine.loadedModelVariant)
        XCTAssertFalse(engine.isHeldByMemoryWarning, "Idle unload must not enter memoryWarning hold")
        XCTAssertEqual(engine.currentState, .unloaded)

        // Subsequent decode lazily reloads without error.
        let reloaded = try XCTUnwrap(engine.convertSync(keys: "u b06d83y94", beamSize: 1, timeout: 15.0))
        XCTAssertFalse(reloaded.text.isEmpty)
        XCTAssertTrue(engine.isLoaded)

        pairA?.0.rootViewController = nil
        pairB?.0.rootViewController = nil
        pairA = nil
        pairB = nil
        pump(0.1)
    }

    func testIdleUnloadHasZeroRaceWithConcurrentDecode() throws {
        _ = try requireBundledKey2TextV4()
        let engine = IOSKey2TextEngine(settings: nil, idleUnloadTimeout: 0.03)
        XCTAssertNotNil(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        XCTAssertTrue(engine.isLoaded)

        // Repeatedly schedule an imminent idle unload and immediately kick off decodes:
        // generation & idleGeneration guards must ensure every decode succeeds cleanly.
        let inputs = ["u b06d83y94", "w961o3wu0 fu4cp3cl3", "ru8 g;4 rate limit", "ji3su3"]
        for i in 0 ..< 8 {
            engine.scheduleIdleUnload(after: 0.01)
            let res = engine.convertSync(keys: inputs[i % inputs.count], beamSize: 1, timeout: 10.0)
            XCTAssertNotNil(res, "concurrent idle unload raced with decode #\(i)")
            XCTAssertFalse(res?.text.isEmpty ?? true)
        }

        // Now let the idle timer expire with no activity.
        engine.scheduleIdleUnload(after: 0.05)
        let deadline = Date().addingTimeInterval(2.0)
        while engine.isLoaded && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertFalse(engine.isLoaded, "idle unload must still fire once activity stops")
    }

    // MARK: - 3. Decode Telemetry Throttling

    func testDecodeTelemetryThrottledInNormalModeAndLiveInDeveloperMode() throws {
        _ = try requireBundledKey2TextV4()
        let suiteName = "com.unknowntpo.taipo.ios.test.telemetry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = IOSKey2TextSettings(defaults: defaults)
        settings.developerModeEnabled = false

        let engine = IOSKey2TextEngine(settings: settings)
        XCTAssertEqual(engine.telemetryWriteCountForTesting, 0, "silent until a normal field is confirmed")
        engine.setSecureInputActive(false)
        engine.drainWorkerForTesting()  // Spec 053 MF19: another queue writes
        let writesAfterInit = engine.telemetryWriteCountForTesting
        XCTAssertEqual(writesAfterInit, 1, "initial state transition writes once")

        // First decode transitions unloaded -> loading -> ready.
        XCTAssertNotNil(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        engine.drainWorkerForTesting()
        let writesAfterReady = engine.telemetryWriteCountForTesting
        XCTAssertGreaterThan(writesAfterReady, writesAfterInit)
        XCTAssertEqual(settings.readTelemetry().state, .ready)

        // Subsequent decodes in normal user mode must NOT write UserDefaults.
        let sampleInputs = ["u b06d83y94", "su3cl3", "w961o3wu0", "ru8 g;4 rate limit", "hello world"]
        for keys in sampleInputs {
            XCTAssertNotNil(engine.convertSync(keys: keys, beamSize: 1, timeout: 10.0))
        }
        engine.drainWorkerForTesting()
        XCTAssertEqual(
            engine.telemetryWriteCountForTesting,
            writesAfterReady,
            "normal mode must not write UserDefaults on per-decode updates"
        )

        // Meaningful state transition (unload) MUST still persist in normal mode.
        engine.unload(dueToMemoryWarning: false)
        let waitUnload = expectation(description: "unload telemetry")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { waitUnload.fulfill() }
        wait(for: [waitUnload], timeout: 3.0)
        engine.drainWorkerForTesting()
        XCTAssertGreaterThan(engine.telemetryWriteCountForTesting, writesAfterReady)
        XCTAssertEqual(settings.readTelemetry().state, .unloaded)

        // Developer mode re-enables per-decode telemetry updates.
        settings.developerModeEnabled = true
        XCTAssertNotNil(engine.convertSync(keys: "ji3", beamSize: 1, timeout: 15.0))
        engine.drainWorkerForTesting()
        let writesInDevAfterFirst = engine.telemetryWriteCountForTesting
        XCTAssertNotNil(engine.convertSync(keys: "su3cl3", beamSize: 1, timeout: 10.0))
        XCTAssertNotNil(engine.convertSync(keys: "u b06d83y94", beamSize: 1, timeout: 10.0))
        engine.drainWorkerForTesting()
        XCTAssertEqual(
            engine.telemetryWriteCountForTesting,
            writesInDevAfterFirst + 2,
            "developer mode must persist per-decode telemetry"
        )
    }

    // MARK: - 4. Memory Warning Releases Shared Character Readings Cache

    @MainActor
    func testMemoryWarningReleasesCharacterReadingsCacheAndRebuildsLazily() throws {
        KeyboardViewController.resetAttachedControllersForTesting()
        defer {
            KeyboardViewController.resetAttachedControllersForTesting()
            // The engine is one for the whole process: the warning would hold the model back in the next test too.
            KeyboardModel.key2TextEngine.clearMemoryWarningHoldForNextComposition()
        }

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 400))
        let vc = KeyboardViewController()
        window.rootViewController = vc
        window.isHidden = false
        vc.loadViewIfNeeded()
        vc.beginAppearanceTransition(true, animated: false)
        vc.endAppearanceTransition()

        let lexicon = try XCTUnwrap(KeyboardModel.cachedLexiconForTesting)
        XCTAssertTrue(lexicon.isMemoryMapped)

        let beforeReadings = lexicon.sharedCharacterReadings()
        XCTAssertFalse(beforeReadings["我"]?.isEmpty ?? true)

        vc.didReceiveMemoryWarning()

        // Re-querying lazily rebuilds and returns identical readings.
        let afterReadings = lexicon.sharedCharacterReadings()
        XCTAssertEqual(afterReadings["我"], beforeReadings["我"])

        vc.beginAppearanceTransition(false, animated: false)
        vc.endAppearanceTransition()
        window.rootViewController = nil
        window.isHidden = true
    }

    // MARK: - 5. Solution B Info.plist, Version 1.0.0, Zero PiP/S2 & PrivacyInfo.xcprivacy

    func testHostAppInfoPlistSolutionBAudioOnlyAndVersion1p0() {
        let info = Bundle.main.infoDictionary ?? [:]
        XCTAssertEqual(info["CFBundleShortVersionString"] as? String, "1.1")
        let modes = info["UIBackgroundModes"] as? [String] ?? []
        XCTAssertEqual(modes, ["audio"], "Solution B requires UIBackgroundModes = [audio] ONLY, found: \(modes)")
        // Zero PiP code shipped in Taipo.app (Item #170 Pure S2 standby needs only `audio`).
        XCTAssertNil(NSClassFromString("Taipo.VoicePiPManager"), "VoicePiPManager must not exist in shipping Taipo.app")
    }

    /// The app and the keyboard inside it carry the same version and build number.
    func testKeyboardExtensionVersionMatchesHostApp() throws {
        let app = Bundle.main.infoDictionary ?? [:]
        let url = try XCTUnwrap(Bundle.main.builtInPlugInsURL).appendingPathComponent("TaipoKeyboard.appex")
        let keyboard = try XCTUnwrap(Bundle(url: url)?.infoDictionary)
        for key in ["CFBundleShortVersionString", "CFBundleVersion"] {
            XCTAssertEqual(try XCTUnwrap(app[key] as? String), keyboard[key] as? String, key)
        }
    }

    func testVersionText() {
        var info: [String: Any] = ["CFBundleShortVersionString": "1.1", "CFBundleVersion": "2", "TaipoGitCommit": "3e502ec"]
        XCTAssertEqual(AppModel.versionText(info: info, developerMode: false), "1.1 (2)")
        XCTAssertEqual(AppModel.versionText(info: info, developerMode: true), "1.1 (2) · 3e502ec")
        for missing in ["", "$(TAIPO_GIT_COMMIT)", "/Users/x"] {
            info["TaipoGitCommit"] = missing
            XCTAssertEqual(AppModel.versionText(info: info, developerMode: true), "1.1 (2)")
        }
    }

    func testPrivacyManifestsPresentAndValidInHostAppAndKeyboardExtension() throws {
        let appManifestURL = try XCTUnwrap(
            Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"),
            "Taipo.app/PrivacyInfo.xcprivacy is missing"
        )
        let keyboardPlugInURL = Bundle.main.bundleURL
            .appendingPathComponent("PlugIns/TaipoKeyboard.appex/PrivacyInfo.xcprivacy")
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: keyboardPlugInURL.path),
            "TaipoKeyboard.appex/PrivacyInfo.xcprivacy is missing at \(keyboardPlugInURL.path)"
        )

        for (label, url) in [("Taipo.app", appManifestURL), ("TaipoKeyboard.appex", keyboardPlugInURL)] {
            let data = try Data(contentsOf: url)
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                "\(label) PrivacyInfo.xcprivacy is not a valid plist dictionary"
            )
            XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false, "\(label) must declare NSPrivacyTracking = false")
            let collected = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
            XCTAssertTrue(collected.isEmpty, "\(label) must declare zero collected data types")
            let accessed = try XCTUnwrap(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
            let byType = Dictionary(uniqueKeysWithValues: accessed.compactMap { entry -> (String, [String])? in
                guard let key = entry["NSPrivacyAccessedAPIType"] as? String,
                      let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String] else { return nil }
                return (key, reasons)
            })
            XCTAssertTrue(Set(byType["NSPrivacyAccessedAPICategoryUserDefaults"] ?? []).isSuperset(of: ["CA92.1", "1C8F.1"]),
                          "\(label) missing UserDefaults CA92.1 / 1C8F.1")
            XCTAssertTrue((byType["NSPrivacyAccessedAPICategorySystemBootTime"] ?? []).contains("35F9.1"),
                          "\(label) missing SystemBootTime 35F9.1")
            XCTAssertTrue((byType["NSPrivacyAccessedAPICategoryFileTimestamp"] ?? []).contains("C617.1"),
                          "\(label) missing FileTimestamp C617.1")
        }
    }

    // MARK: - 6. Solution B Cross-App Continuous Voice Flow

    private final class InMemoryContainer: VoiceContainer {
        private var files: [String: Data] = [:]
        func read(_ name: String) -> Data? { files[name] }
        func write(_ name: String, _ data: Data) throws { files[name] = data }
        func remove(_ name: String) { files.removeValue(forKey: name) }
        func names() -> [String] { Array(files.keys) }
    }

    private final class MockNotifier: VoiceNotifier {
        private var handlers: [VoiceSignal: [() -> Void]] = [:]
        func post(_ signal: VoiceSignal) { handlers[signal]?.forEach { $0() } }
        func observe(_ signal: VoiceSignal, _ handler: @escaping () -> Void) {
            handlers[signal, default: []].append(handler)
        }
    }

    private final class SpyRecorder: VoiceAudioRecorder {
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private(set) var endSessionCount = 0
        private(set) var audioSessionActive = false
        private(set) var events: [String] = []

        func start() throws {
            startCount += 1
            audioSessionActive = true
            events.append("start")
        }

        func stop() -> [Float] {
            stopCount += 1
            // Mirrors Solution B MicRecorder.stop(): immediately stops capture and releases AVAudioSession.
            endSession()
            events.append("stop")
            return Array(repeating: 0.1, count: Int(VoiceTiming.sampleRate))
        }

        func endSession() {
            guard audioSessionActive else { return }
            audioSessionActive = false
            endSessionCount += 1
            events.append("endSession")
        }

        func currentLevel() -> Double { audioSessionActive ? 0.5 : 0.0 }
    }

    private final class StubTranscriber: VoiceTranscriber {
        var resultText: String
        private(set) var calls = 0
        private var pending: ((Result<String, VoiceRecognitionError>) -> Void)?
        var deferCompletion = false

        init(resultText: String) { self.resultText = resultText }

        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
            calls += 1
            if deferCompletion {
                pending = completion
            } else {
                completion(.success(resultText))
            }
        }

        func finish() {
            let cb = pending
            pending = nil
            cb?(.success(resultText))
        }
    }

    func testSolutionB_crossAppContinuousVoiceStartInAppAContinueInBackgroundStopAndInsertInAppB() throws {
        let container = InMemoryContainer()
        let store = VoiceStore(container: container)
        let notifier = MockNotifier()
        let recorder = SpyRecorder()
        let transcriber = StubTranscriber(resultText: "跨 App 連續語音成功")
        transcriber.deferCompletion = true

        var now = 1_000.0
        var isForeground = true
        var unloadCount = 0
        var activeBackgroundTasks = 0
        var openedURLs: [URL] = []

        let appController = VoiceSessionController(environment: VoiceAppEnvironment(
            store: store,
            recorder: recorder,
            transcriber: transcriber,
            postProcess: { $0 },
            now: { now },
            notifier: notifier,
            resolver: FixedReturnTargetResolver(.none),
            open: { _, done in done(false) },
            s2Enabled: { false },
            requestMicrophone: { $0(true) },
            unloadModel: { unloadCount += 1 },
            isForeground: { isForeground },
            beginBackgroundTask: {
                activeBackgroundTasks += 1
                return { activeBackgroundTasks -= 1 }
            },
            isPiPActive: { false }
        ))
        notifier.observe(.commandReady) {
            appController.commandSignal(inForeground: isForeground)
        }

        // App A starts recording via TaipoKeyboard
        let sharedMemory = KeyboardVoiceMemory()
        var insertedInAppA: [String] = []
        let fieldA = UUID()
        let keyboardA = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { true },
            store: { store },
            s2Enabled: { false },
            now: { now },
            newSessionID: { "S-CROSS-1" },
            responders: { [.application] },
            open: { _, url in openedURLs.append(url) },
            notifier: notifier,
            document: { fieldA },
            insert: { text, into in
                guard into == nil || into == fieldA else { return false }
                insertedInAppA.append(text)
                return true
            },
            commitComposition: {}
        ), memory: sharedMemory)
        notifier.observe(.resultReady) { keyboardA.resultReadySignal() }

        keyboardA.viewWillAppear()
        keyboardA.voiceKeyTapped()
        XCTAssertEqual(openedURLs.count, 1)
        let startURL = try XCTUnwrap(openedURLs.first)
        keyboardA.viewDidDisappear()

        // Taipo main app comes to foreground and starts recording
        appController.handle(url: startURL, inForeground: true)
        XCTAssertEqual(appController.recordingSession, "S-CROSS-1")
        XCTAssertFalse(appController.s2Active, "S2 off must stay single-shot (no 10-min standby)")
        XCTAssertTrue(recorder.audioSessionActive)

        // User switches away from Taipo app (background) and speaks across apps for 12 seconds (> 5 s heartbeatTimeout)
        isForeground = false
        for second in 1 ... 12 {
            now += 1.0
            appController.tick()
            if second == 6 {
                // Verify heartbeat stays alive past the 5 s VoiceTiming.heartbeatTimeout!
                let state = try XCTUnwrap(store.state)
                XCTAssertEqual(state.code, .recording)
                XCTAssertEqual(state.heartbeat, now)
            }
        }
        XCTAssertTrue(recorder.audioSessionActive)
        XCTAssertEqual(unloadCount, 0)

        // User switches to App B; new KeyboardVoiceController appears while recording is still active
        var insertedInAppB: [String] = []
        let fieldB = UUID()
        let keyboardB = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { true },
            store: { store },
            s2Enabled: { false },
            now: { now },
            newSessionID: { "S-UNUSED" },
            responders: { [.application] },
            open: { _, url in openedURLs.append(url) },
            notifier: notifier,
            document: { fieldB },
            insert: { text, into in
                guard into == nil || into == fieldB else { return false }
                insertedInAppB.append(text)
                return true
            },
            commitComposition: {}
        ), memory: KeyboardVoiceMemory()) // even a fresh process memory works!
        notifier.observe(.resultReady) { keyboardB.resultReadySignal() }

        keyboardB.viewWillAppear()
        XCTAssertTrue(keyboardB.isRecordingLive, "App B keyboard must see active recording without 語音中斷")
        XCTAssertEqual(keyboardB.banner, .recording)

        // User taps 「停」 in App B
        keyboardB.voiceKeyTapped()
        XCTAssertEqual(openedURLs.count, 1, "Stopping live recording must NOT re-open Taipo main app")
        XCTAssertNil(appController.recordingSession)
        XCTAssertFalse(recorder.audioSessionActive, "AVAudioSession must be released immediately on stop")
        XCTAssertEqual(recorder.endSessionCount, 1)
        XCTAssertEqual(activeBackgroundTasks, 1, "BackgroundTask must stay alive while CPU ASR finishes")
        XCTAssertEqual(transcriber.calls, 1)

        // Finish async transcription in background -> auto-inserts into App B and unloads ASR model
        transcriber.finish()
        XCTAssertEqual(insertedInAppB, ["跨 App 連續語音成功"])
        XCTAssertTrue(insertedInAppA.isEmpty)
        XCTAssertEqual(keyboardB.banner, .none)
        XCTAssertFalse(keyboardB.isRecordingLive)
        XCTAssertEqual(activeBackgroundTasks, 0)
        XCTAssertEqual(unloadCount, 1, "Background idle after recognition must unload ASR model")
        XCTAssertFalse(appController.s2Active)
        XCTAssertNil(store.s2)

        // Verify cancel also releases AVAudioSession immediately with zero transcription
        isForeground = true
        appController.handle(url: VoiceURL.start(session: "S-CANCEL-2"), inForeground: true)
        XCTAssertTrue(recorder.audioSessionActive)
        isForeground = false
        appController.cancelTapped()
        XCTAssertNil(appController.recordingSession)
        XCTAssertFalse(recorder.audioSessionActive, "AVAudioSession must release immediately on cancel")
        XCTAssertEqual(recorder.endSessionCount, 2)
        XCTAssertEqual(transcriber.calls, 1, "Cancel must not transcribe")
        XCTAssertEqual(store.state?.code, .idle)
        XCTAssertEqual(unloadCount, 2)
    }

    private final class FixedReturnTargetResolver: ReturnTargetResolver {
        let value: ReturnTarget
        init(_ value: ReturnTarget) { self.value = value }
        func target() -> ReturnTarget { value }
    }

    // MARK: - 7. Bundled THIRD_PARTY_NOTICES.md (B1)

    func testBundledThirdPartyNoticesIncludesSherpaOnnxOnnxRuntimeTatoebaAndQwen3ASR() throws {
        let noticesURL = try XCTUnwrap(
            Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md"),
            "THIRD_PARTY_NOTICES.md must be bundled inside Taipo.app"
        )
        let text = try String(contentsOf: noticesURL, encoding: .utf8)
        for required in [
            "sherpa-onnx",
            "ONNX Runtime",
            "Copyright (c) Microsoft Corporation",
            "Sentences from Tatoeba, https://tatoeba.org (CC BY 2.0 FR)",
            "sherpa-onnx-qwen3-asr-0.6B-int8",
        ] {
            XCTAssertTrue(text.contains(required), "Bundled THIRD_PARTY_NOTICES.md missing: \(required)")
        }
    }

    // MARK: - 8. Real MicRecorder Immediate AVAudioSession Release (F1-a / Kills M1a)

    private final class SpyRecordingAudioSession: RecordingAudioSession {
        enum Call: Equatable {
            case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
            case allowHaptics(Bool)
            case active(Bool, AVAudioSession.SetActiveOptions)
        }

        private(set) var calls: [Call] = []
        var failsToAllowHaptics = false

        func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                         options: AVAudioSession.CategoryOptions) throws {
            calls.append(.category(category, mode, options))
        }

        func setAllowHapticsAndSystemSoundsDuringRecording(_ allowed: Bool) throws {
            calls.append(.allowHaptics(allowed))
            if failsToAllowHaptics { throw CocoaError(.featureUnsupported) }
        }

        func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            calls.append(.active(active, options))
        }
    }

    private static let recordingAudioActivation: [SpyRecordingAudioSession.Call] = [
        .category(.playAndRecord, .default, [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP]),
        .allowHaptics(true),
        .active(true, []),
    ]

    func testIV72ConfiguresHapticsBeforeAudioActivationOnEveryStart() throws {
        let session = SpyRecordingAudioSession()
        let driver = LiveMicAudioSessionDriver(session: session)
        try driver.activateForRecording()
        driver.deactivate()
        try driver.activateForRecording()
        XCTAssertEqual(session.calls, Self.recordingAudioActivation + [.active(false, .notifyOthersOnDeactivation)]
                       + Self.recordingAudioActivation)
    }

    func testIV72HapticsPreferenceFailureStillActivatesRecordingAudio() throws {
        let session = SpyRecordingAudioSession()
        session.failsToAllowHaptics = true
        try LiveMicAudioSessionDriver(session: session).activateForRecording()
        XCTAssertEqual(session.calls, Self.recordingAudioActivation)
    }

    private final class SpyMicAudioSessionDriver: MicAudioSessionDriver {
        private(set) var activateCount = 0
        private(set) var deactivateCount = 0
        private(set) var startCaptureCount = 0
        private(set) var stopCaptureCount = 0
        private(set) var isActive = false
        private(set) var isCapturing = false
        private(set) var events: [String] = []

        func activateForRecording() throws {
            activateCount += 1
            isActive = true
            events.append("activate")
        }

        func deactivate() {
            deactivateCount += 1
            isActive = false
            events.append("deactivate")
        }

        func startCapturing(
            targetFormat: AVAudioFormat,
            onBuffer: @escaping (AVAudioPCMBuffer, AVAudioConverter) -> Void
        ) throws {
            startCaptureCount += 1
            isCapturing = true
            events.append("startCapture")
        }

        func stopCapturing() {
            stopCaptureCount += 1
            isCapturing = false
            events.append("stopCapture")
        }
    }

    func testMicRecorderReleasesAudioSessionImmediatelyOnStopAndCancel() throws {
        let driver = SpyMicAudioSessionDriver()
        let realRecorder = MicRecorder(driver: driver)
        let container = InMemoryContainer()
        let store = VoiceStore(container: container)
        let notifier = MockNotifier()
        let transcriber = StubTranscriber(resultText: "即時釋放測試")
        transcriber.deferCompletion = true

        var now = 2_000.0
        var isForeground = true
        let controller = VoiceSessionController(environment: VoiceAppEnvironment(
            store: store,
            recorder: realRecorder,
            transcriber: transcriber,
            postProcess: { $0 },
            now: { now },
            notifier: notifier,
            resolver: FixedReturnTargetResolver(.none),
            open: { _, done in done(false) },
            s2Enabled: { false },
            requestMicrophone: { $0(true) },
            unloadModel: {},
            isForeground: { isForeground },
            beginBackgroundTask: { {} },
            isPiPActive: { false }
        ))

        // Start real MicRecorder via VoiceSessionController
        controller.handle(url: VoiceURL.start(session: "S-REAL-MIC-1"), inForeground: true)
        XCTAssertEqual(driver.activateCount, 1)
        XCTAssertEqual(driver.startCaptureCount, 1)
        XCTAssertTrue(driver.isActive)
        XCTAssertTrue(driver.isCapturing)

        // Stop while transcription is STILL pending (deferred): AVAudioSession MUST deactivate immediately!
        isForeground = false
        controller.stopTapped()
        XCTAssertEqual(
            driver.deactivateCount, 1,
            "MicRecorder.stop() must call AVAudioSession deactivate IMMEDIATELY before transcription finishes"
        )
        XCTAssertFalse(driver.isActive, "AVAudioSession must already be inactive while CPU ASR runs")
        XCTAssertFalse(driver.isCapturing, "AVAudioEngine tap/engine must already be stopped")
        XCTAssertEqual(driver.stopCaptureCount, 1)

        // Finishing transcription triggers releaseThenEnd -> endSession() must be idempotent (no duplicate deactivate).
        transcriber.finish()
        XCTAssertEqual(driver.deactivateCount, 1, "Idempotent endSession must not deactivate twice")
        XCTAssertEqual(store.result?.text, "即時釋放測試")

        // Cancel path also deactivates immediately with zero transcription.
        isForeground = true
        now += 5.0
        controller.handle(url: VoiceURL.start(session: "S-REAL-MIC-2"), inForeground: true)
        XCTAssertEqual(driver.activateCount, 2)
        XCTAssertTrue(driver.isActive)

        isForeground = false
        controller.cancelTapped()
        XCTAssertEqual(driver.deactivateCount, 2, "MicRecorder must deactivate immediately on cancel")
        XCTAssertFalse(driver.isActive)
        XCTAssertFalse(driver.isCapturing)
        XCTAssertEqual(transcriber.calls, 1, "Cancel must not invoke transcription")
    }

    // MARK: - 9. Real AppModel.enteredBackground() Active vs Idle (F1-b / Kills M1c)

    private final class SpyUnloadableTranscriber: UnloadableVoiceTranscriber {
        private(set) var unloadCount = 0
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
            completion(.success("背景測試"))
        }
        func unload() {
            unloadCount += 1
        }
    }

    @MainActor
    func testAppModelEnteredBackgroundKeepsActiveRecordingAliveAndUnloadsWhenIdle() throws {
        let suite = "com.unknowntpo.taipo.ios.test.appmodel.bg.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // S2-off single-shot regression: the user switched 「跨 App 免跳轉語音待命」 OFF.
        let voiceSettings = TaipoVoiceIPC.VoiceSettings(defaults: defaults)
        voiceSettings.restoreS2DefaultOnce()
        voiceSettings.s2Enabled = false

        let container = InMemoryContainer()
        let store = VoiceStore(container: container)
        let notifier = MockNotifier()
        let driver = SpyMicAudioSessionDriver()
        let recorder = MicRecorder(driver: driver)
        let transcriber = SpyUnloadableTranscriber()
        var now = 5_000.0
        var isForeground = true

        let appModel = AppModel(
            settings: voiceSettings,
            key2TextSettings: IOSKey2TextSettings(defaults: defaults),
            store: store,
            recorder: recorder,
            transcriber: transcriber,
            now: { now },
            notifier: notifier,
            resolver: FixedReturnTargetResolver(.none),
            requestMicrophone: { $0(true) },
            isForeground: { isForeground },
            beginBackgroundTask: { {} },
            startTimers: false
        )

        // Start active recording in foreground
        appModel.open(VoiceURL.start(session: "S-APPMODEL-BG"), inForeground: true)
        XCTAssertTrue(appModel.isRecording)
        XCTAssertFalse(appModel.s2Active, "S2 OFF must not arm standby")
        XCTAssertNil(store.s2)
        XCTAssertTrue(driver.isActive)
        XCTAssertEqual(store.state?.code, .recording)
        XCTAssertEqual(store.state?.heartbeat, 5_000.0)
        XCTAssertEqual(transcriber.unloadCount, 0)

        // Enter background WHILE recording: must keep session alive, refresh heartbeat, NOT cancel, NOT unload!
        isForeground = false
        now += 3.0
        appModel.enteredBackground()
        XCTAssertTrue(appModel.isRecording, "AppModel.enteredBackground() must NOT cancel an active recording")
        XCTAssertTrue(driver.isActive, "AVAudioSession must remain active while recording in background")
        XCTAssertEqual(store.state?.code, .recording)
        XCTAssertEqual(store.state?.heartbeat, 5_003.0, "enteredBackground() must refresh heartbeat immediately")
        XCTAssertEqual(transcriber.unloadCount, 0, "enteredBackground() must NOT unload transcriber while recording")

        // Cancel ends recording and immediately releases AVAudioSession
        appModel.cancel()
        XCTAssertFalse(appModel.isRecording)
        XCTAssertFalse(driver.isActive)
        let unloadsAfterCancel = transcriber.unloadCount

        // Enter background WHILE idle (`recordingSession == nil`): must clear transient preview & unload transcriber
        try store.write(VoicePreview(session: "stale", text: "stale", level: 0.2, updatedAt: now))
        appModel.enteredBackground()
        XCTAssertNil(store.preview, "Idle enteredBackground() must clear transient preview")
        XCTAssertEqual(transcriber.unloadCount, unloadsAfterCancel + 1, "Idle enteredBackground() must unload transcriber")
    }

    // MARK: - 10. Item #170 Pure S2 Background Standby (Zero PiP, Zero Jump After 1st Wake)

    private final class ScriptedUnloadableTranscriber: UnloadableVoiceTranscriber {
        var texts: [String]
        private(set) var calls = 0
        private(set) var unloadCount = 0
        init(_ texts: [String]) { self.texts = texts }
        func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
            calls += 1
            completion(.success(texts.isEmpty ? "" : texts.removeFirst()))
        }
        func unload() { unloadCount += 1 }
    }

    /// Real `AppModel` + real `MicRecorder` (spy driver) + real keyboard S2 switch reader.
    @MainActor
    private final class PureS2Harness {
        let defaults: UserDefaults
        let suite: String
        let store = VoiceStore(container: InMemoryContainer())
        let notifier = MockNotifier()
        let driver = SpyMicAudioSessionDriver()
        let recorder: MicRecorder
        let transcriber: ScriptedUnloadableTranscriber
        var now = 10_000.0
        var isForeground = true
        var openedURLs: [URL] = []
        private(set) var appModel: AppModel!

        init(texts: [String] = [], seed: (UserDefaults) -> Void = { _ in }) throws {
            suite = "com.unknowntpo.taipo.ios.test.pures2.\(UUID().uuidString)"
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            seed(defaults)
            recorder = MicRecorder(driver: driver)
            transcriber = ScriptedUnloadableTranscriber(texts)
            appModel = AppModel(
                settings: TaipoVoiceIPC.VoiceSettings(defaults: defaults),
                key2TextSettings: IOSKey2TextSettings(defaults: defaults),
                store: store,
                recorder: recorder,
                transcriber: transcriber,
                now: { [unowned self] in self.now },
                notifier: notifier,
                resolver: FixedReturnTargetResolver(.none),
                requestMicrophone: { $0(true) },
                isForeground: { [unowned self] in self.isForeground },
                beginBackgroundTask: { {} },
                startTimers: false
            )
            notifier.observe(.commandReady) { [unowned self] in
                self.appModel.commandReady(inForeground: self.isForeground)
            }
        }

        deinit { defaults.removePersistentDomain(forName: suite) }

        /// A keyboard in another App process, wired like `KeyboardModel` (reads the shared S2 switch).
        func keyboard(_ sessionID: String, inserted: @escaping (String) -> Void) -> KeyboardVoiceController {
            let defaults = self.defaults, field = UUID()
            let keyboard = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
                hasFullAccess: { true },
                store: { [unowned self] in self.store },
                s2Enabled: { KeyboardModel.voiceS2Enabled(defaults: defaults) },
                now: { [unowned self] in self.now },
                newSessionID: { sessionID },
                responders: { [.application] },
                open: { [unowned self] _, url in self.openedURLs.append(url) },
                notifier: notifier,
                document: { field },
                insert: { text, into in
                    guard into == nil || into == field else { return false }
                    inserted(text)
                    return true
                },
                commitComposition: {}
            ), memory: KeyboardVoiceMemory())
            notifier.observe(.resultReady) { keyboard.resultReadySignal() }
            keyboard.viewWillAppear()
            return keyboard
        }

        func tick(seconds: Int) {
            for _ in 0 ..< seconds {
                now += 1
                appModel.tick()
            }
        }

        /// 1st 「說」 in App A: jumps to Taipo once, records, arms S2, then the user returns to App A.
        func wakeOnceFromAppA(inserted: @escaping (String) -> Void) throws -> KeyboardVoiceController {
            let keyboardA = keyboard("S2-A-1", inserted: inserted)
            keyboardA.voiceKeyTapped()
            XCTAssertEqual(openedURLs.count, 1, "1st 「說」 must open Taipo exactly once")
            appModel.open(try XCTUnwrap(openedURLs.first), inForeground: true)
            XCTAssertTrue(appModel.s2Active, "S2 standby must be ON by default")
            XCTAssertNotNil(store.s2)
            isForeground = false
            appModel.enteredBackground()
            tick(seconds: 2)
            return keyboardA
        }
    }

    @MainActor
    func testPureS2ZeroJumpEndToEndAcrossAppAAndAppB() throws {
        let h = try PureS2Harness(texts: ["第一段在 App A", "第二段在 App B", "第三段在 App C"])
        var insertedA: [String] = []
        var insertedB: [String] = []
        var insertedC: [String] = []

        let keyboardA = try h.wakeOnceFromAppA { insertedA.append($0) }
        XCTAssertTrue(h.appModel.isRecording)
        XCTAssertEqual(h.transcriber.unloadCount, 0, "Background S2 standby must not unload the model")

        // 1st segment stops in App A and auto-inserts there; the mic stays warm with zero buffered audio.
        keyboardA.voiceKeyTapped()
        XCTAssertFalse(h.appModel.isRecording)
        XCTAssertEqual(insertedA, ["第一段在 App A"])
        XCTAssertTrue(h.appModel.s2Active)
        XCTAssertTrue(h.driver.isActive, "S2 standby keeps AVAudioSession active between segments")
        XCTAssertTrue(h.driver.isCapturing, "S2 standby keeps AVAudioEngine running between segments")
        XCTAssertEqual(h.driver.deactivateCount, 0)
        XCTAssertTrue(h.recorder.snapshotSamples().isEmpty, "Standby must buffer zero audio")

        // 2nd 「說」 in App B: zero jump, `.start` command, records in place, stops, inserts into App B.
        h.tick(seconds: 30)
        let keyboardB = h.keyboard("S2-B-2") { insertedB.append($0) }
        keyboardB.voiceKeyTapped()
        XCTAssertEqual(h.openedURLs.count, 1, "2nd 「說」 in App B must NOT open Taipo (zero jump)")
        XCTAssertEqual(h.store.command?.action, .start)
        XCTAssertTrue(h.appModel.isRecording, "Background Taipo must start recording on `.start`")
        XCTAssertEqual(h.driver.activateCount, 1, "Warm engine: no re-activation for the next segment")
        h.tick(seconds: 3)
        keyboardB.voiceKeyTapped()
        XCTAssertFalse(h.appModel.isRecording)
        XCTAssertEqual(insertedB, ["第二段在 App B"])
        XCTAssertEqual(insertedA, ["第一段在 App A"], "App B text must never go to App A")

        // 3rd 「說」 in App C: still zero jump.
        h.tick(seconds: 10)
        let keyboardC = h.keyboard("S2-C-3") { insertedC.append($0) }
        keyboardC.voiceKeyTapped()
        XCTAssertEqual(h.openedURLs.count, 1, "3rd 「說」 in App C must NOT open Taipo (zero jump)")
        XCTAssertTrue(h.appModel.isRecording)
        keyboardC.voiceKeyTapped()
        XCTAssertEqual(insertedC, ["第三段在 App C"])
        XCTAssertEqual(h.driver.deactivateCount, 0)
        XCTAssertTrue(h.appModel.s2Active)
    }

    @MainActor
    func testPureS2ManualEndReleasesMicRemovesS2AndUnloads() throws {
        let h = try PureS2Harness(texts: ["一"])
        let keyboardA = try h.wakeOnceFromAppA { _ in }
        keyboardA.voiceKeyTapped()  // end the 1st segment; standby stays warm
        XCTAssertTrue(h.driver.isActive)
        let unloads = h.transcriber.unloadCount

        h.appModel.endSession()  // 「結束語音待命」
        XCTAssertFalse(h.appModel.s2Active)
        XCTAssertFalse(h.driver.isActive, "endSession must deactivate AVAudioSession")
        XCTAssertFalse(h.driver.isCapturing, "endSession must stop AVAudioEngine and remove the tap")
        XCTAssertEqual(h.driver.deactivateCount, 1)
        XCTAssertNil(h.store.s2, "endSession must remove s2.json")
        XCTAssertEqual(h.transcriber.unloadCount, unloads + 1, "endSession must unload the ASR model")

        // Next 「說」 jumps again (the session is over).
        h.keyboard("S2-AFTER-END") { _ in }.voiceKeyTapped()
        XCTAssertEqual(h.openedURLs.count, 2)
    }

    @MainActor
    func testPureS2EndsAfter120SecondsIdleInBackground() throws {
        let h = try PureS2Harness(texts: ["一"])
        let keyboardA = try h.wakeOnceFromAppA { _ in }
        keyboardA.voiceKeyTapped()
        let unloads = h.transcriber.unloadCount
        h.tick(seconds: Int(VoiceTiming.s2IdleSeconds) - 1)
        XCTAssertTrue(h.appModel.s2Active, "S2 must survive below the 120 s idle limit")
        XCTAssertTrue(h.driver.isActive)
        h.tick(seconds: 2)
        XCTAssertFalse(h.appModel.s2Active, "S2 must end after 120 s idle")
        XCTAssertFalse(h.driver.isActive)
        XCTAssertFalse(h.driver.isCapturing)
        XCTAssertEqual(h.driver.deactivateCount, 1)
        XCTAssertNil(h.store.s2)
        XCTAssertEqual(h.transcriber.unloadCount, unloads + 1)
        XCTAssertEqual(h.store.state?.code, .idle)
    }

    @MainActor
    func testPureS2EndsAt600SecondMaximumEvenWhileActive() throws {
        let h = try PureS2Harness(texts: Array(repeating: "段", count: 20))
        let keyboardA = try h.wakeOnceFromAppA { _ in }
        keyboardA.voiceKeyTapped()
        // A segment every 60 s keeps the idle limit away, so only the 600 s maximum can end S2.
        var segment = 0
        while h.appModel.s2Active && segment < 15 {
            h.tick(seconds: 55)
            guard h.appModel.s2Active else { break }
            segment += 1
            let keyboard = h.keyboard("S2-MAX-\(segment)") { _ in }
            keyboard.voiceKeyTapped()
            h.tick(seconds: 5)
            if h.appModel.isRecording { keyboard.voiceKeyTapped() }
        }
        XCTAssertFalse(h.appModel.s2Active, "S2 must end at the 600 s hard maximum")
        XCTAssertGreaterThanOrEqual(segment, 9, "segments kept S2 non-idle until the maximum")
        XCTAssertEqual(h.openedURLs.count, 1, "every in-session segment was zero jump")
        XCTAssertFalse(h.driver.isActive)
        XCTAssertFalse(h.driver.isCapturing)
        XCTAssertEqual(h.driver.deactivateCount, 1)
        XCTAssertNil(h.store.s2)
        XCTAssertGreaterThanOrEqual(h.transcriber.unloadCount, 1)
    }

    @MainActor
    func testPureS2ToggleOffMidSessionReleasesAndFallsBackToSingleShot() throws {
        let h = try PureS2Harness(texts: ["一", "二"])
        let keyboardA = try h.wakeOnceFromAppA { _ in }
        XCTAssertTrue(h.appModel.isRecording)
        h.appModel.s2Enabled = false  // toggle OFF while recording
        XCTAssertFalse(h.appModel.s2Active)
        XCTAssertFalse(h.appModel.isRecording)
        XCTAssertFalse(h.driver.isActive, "Toggle OFF must release the mic immediately")
        XCTAssertEqual(h.driver.deactivateCount, 1)
        XCTAssertNil(h.store.s2)
        XCTAssertFalse(KeyboardModel.voiceS2Enabled(defaults: h.defaults))
        _ = keyboardA

        // S2 off: every 「說」 jumps and `stop()` releases immediately (Fable M1a).
        h.isForeground = true
        let keyboardB = h.keyboard("S1-B") { _ in }
        keyboardB.voiceKeyTapped()
        XCTAssertEqual(h.openedURLs.count, 2, "S2 off: 「說」 jumps to Taipo")
        h.appModel.open(try XCTUnwrap(h.openedURLs.last), inForeground: true)
        XCTAssertFalse(h.appModel.s2Active)
        h.appModel.stop()
        XCTAssertFalse(h.driver.isActive, "S2 off: stop() must deactivate AVAudioSession at once")
        XCTAssertEqual(h.driver.deactivateCount, 2)
    }

    @MainActor
    func testS2DefaultIsOnForFreshInstallAndUpgradeButKeepsExplicitOff() throws {
        // Fresh install: unset key -> ON in both the app and the keyboard.
        let fresh = try PureS2Harness()
        XCTAssertTrue(fresh.appModel.s2Enabled)
        XCTAssertTrue(KeyboardModel.voiceS2Enabled(defaults: fresh.defaults))

        // Upgrade from 65aca42 / 4b172c9, which force-wrote `false` with no toggle -> restored to ON once.
        let upgraded = try PureS2Harness(seed: { $0.set(false, forKey: "voice.s2Enabled") })
        XCTAssertTrue(upgraded.appModel.s2Enabled, "Forced OFF from builds without a toggle must be cleared")
        XCTAssertTrue(KeyboardModel.voiceS2Enabled(defaults: upgraded.defaults))

        // Explicit OFF after the restore survives the next launch.
        upgraded.appModel.s2Enabled = false
        let relaunched = AppModel(
            settings: TaipoVoiceIPC.VoiceSettings(defaults: upgraded.defaults),
            key2TextSettings: IOSKey2TextSettings(defaults: upgraded.defaults),
            store: upgraded.store,
            recorder: MicRecorder(driver: SpyMicAudioSessionDriver()),
            transcriber: ScriptedUnloadableTranscriber([]),
            notifier: MockNotifier(),
            resolver: FixedReturnTargetResolver(.none)
        )
        XCTAssertFalse(relaunched.s2Enabled, "A user's explicit OFF must be kept")
        XCTAssertFalse(KeyboardModel.voiceS2Enabled(defaults: upgraded.defaults))
    }
}
