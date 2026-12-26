import AVFoundation
import Combine
import MessageUI
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoOpenCC
import TaipoVoiceIPC
import UIKit

// Spec 037 + Item #136: the containing app: the app model, the voice recording & return flow, and
// the root view. The settings pages are in `Settings/` (Spec 066).

enum AppGroup {
    static let id = IOSAppGroup.id
    static var defaults: UserDefaults { IOSAppGroup.defaults }
    static var store: VoiceStore? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            .map { VoiceStore(container: DirectoryContainer(url: $0.appendingPathComponent("voice"))) }
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var code: VoiceStateCode = .idle
    @Published private(set) var returnStatus: ReturnStatus = .none
    @Published private(set) var isRecording = false
    /// Item #170 Pure S2: the microphone is warm in background standby (zero PiP).
    @Published private(set) var s2Active = false
    @Published private(set) var previewText = ""
    @Published private(set) var audioLevel: Double = 0
    @Published private(set) var voiceElapsedSeconds = 0
    @Published private(set) var isVoiceModelReady = false
    /// IV29: the last 10 status lines (codes, session IDs, numbers), never text.
    @Published private(set) var debugLines: [String] = []
    @Published private(set) var footprint: Double = 0

    // Key2Text v2.0 & keyboard feel controls (stored in App Group UserDefaults, shared with TaipoKeyboard).
    @Published var key2TextEnabled: Bool { didSet { key2TextSettings.key2textEnabled = key2TextEnabled } }
    @Published var softKeyMixEnabled: Bool { didSet { key2TextSettings.softKeyMixEnabled = softKeyMixEnabled } }
    @Published var key2TextBeamSize: Int { didSet { key2TextSettings.key2textBeamSize = key2TextBeamSize } }
    /// EN 26-key Key2Text slip rescue toggle (iOS 1.0.0 ships sole Key2Text v4 model).
    @Published var enKey2TextEnabled: Bool { didSet { key2TextSettings.enKey2TextEnabled = enKey2TextEnabled } }
    @Published var hapticsEnabled: Bool { didSet { key2TextSettings.hapticsEnabled = hapticsEnabled } }
    @Published var homingHapticsEnabled: Bool { didSet { key2TextSettings.homingHapticsEnabled = homingHapticsEnabled } }
    @Published var keycapLegendMode: IOSKeycapLegendMode { didSet { key2TextSettings.keycapLegendMode = keycapLegendMode } }
    /// Temporary TestFlight experiments.
    @Published var englishLegendStyle: IOSEnglishLegendStyle { didSet { key2TextSettings.englishLegendStyle = englishLegendStyle } }
    @Published var zhuyinLayoutAlignment: IOSZhuyinLayoutAlignment { didSet { key2TextSettings.zhuyinLayoutAlignment = zhuyinLayoutAlignment } }
    /// Key2Text variant for the next composition; the keyboard applies it between compositions.
    @Published var modelVariant: IOSKey2TextModelVariant { didSet { key2TextSettings.storedModelVariant = modelVariant } }
    /// Models in this build, in picker order.
    let bundledModelVariants: [IOSKey2TextModelVariant] = IOSKey2TextModelVariant.allCases
        .filter { IOSKey2TextEngine.bundledVariants.contains($0) }
    @Published var gripCalibrationEnabled: Bool { didSet { key2TextSettings.gripCalibrationEnabled = gripCalibrationEnabled } }
    @Published private(set) var gripCalibrationSnapshot: TouchOffsetCalibrator.Snapshot = .zero
    /// Spec 058 SB27: trial switch between the two-zone and the hierarchical touch-offset calibrator.
    @Published var spatialCalibrationVariant: SpatialCalibrationVariant {
        didSet { key2TextSettings.spatialCalibrationVariant = spatialCalibrationVariant }
    }
    /// Spec 058 SB28 / Spec 059 TC1: numeric-only trial telemetry of both variants, written by the keyboard.
    @Published private(set) var spatialCalibrationTelemetry = SpatialCalibrationTelemetryPair()
    @Published private(set) var hasHierarchicalCalibrationData = false
    @Published private(set) var key2TextTelemetry: IOSKey2TextTelemetry = IOSKey2TextTelemetry()
    let bundledModelSizesMiB = IOSKey2TextEngine.bundledModelDirectories.compactMapValues {
        IOSKey2TextEngine.bundledModelSizeMiB(directory: $0)
    }
    @Published private(set) var bundledSupportsSoftKeyMix: Bool = false

    /// True when UI labels should reflect Key2Text v3 soft-key mode (confirmed load or bundled config).
    var isSoftKeyV3UI: Bool {
        key2TextTelemetry.supportsSoftKeyMix || bundledSupportsSoftKeyMix
    }

    /// Default-off Developer / Experimental Features mode, controlled by the explicit toggle
    /// at the bottom of the home page (`開發者／實驗功能`).
    @Published var developerModeEnabled: Bool { didSet { key2TextSettings.developerModeEnabled = developerModeEnabled } }
    /// Spec 063 US1: the keyboard shows it only while `developerModeEnabled` is on too.
    @Published var keyboardUsageShown: Bool { didSet { key2TextSettings.keyboardUsageShown = keyboardUsageShown } }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// 「1.1 (2)」; Developer Mode adds the short git commit when the build recorded one.
    nonisolated static func versionText(info: [String: Any], developerMode: Bool) -> String {
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        let commit = info["TaipoGitCommit"] as? String ?? ""
        let isCommit = (7...12).contains(commit.count) && commit.allSatisfy { $0.isASCII && $0.isHexDigit }
        return "\(version) (\(build))" + (developerMode && isCommit ? " · \(commit)" : "")
    }

    /// The voice state in words, for the voice screen and the settings.
    var statusText: String {
        switch code {
        case .idle: "閒置"
        case .recording: "錄音中"
        case .recognizing: "辨識中"
        case .ready: "完成"
        case .micDenied: "麥克風未開啟"
        case .cannotStartInBackground: "在鍵盤再按一次語音鍵"
        case .modelUnavailable: "先下載離線語音模型"
        case .interrupted: "錄音被中斷"
        case .empty: "沒有辨識到文字"
        case .tooShort: "錄音太短"
        case .containerUnavailable: "語音暫時無法使用，重新打開 Taipo 再試"
        }
    }

    @Published var returnChoice: ReturnChoice { didSet { settings.returnChoice = returnChoice } }

    /// Item #170 / OD19: 「跨 App 語音待命」 (default ON). OFF ends a live session and releases the mic.
    @Published var s2Enabled: Bool {
        didSet {
            settings.s2Enabled = s2Enabled
            controller.s2SwitchChanged(enabled: s2Enabled)
            sync()
        }
    }

    let settings: TaipoVoiceIPC.VoiceSettings
    let key2TextSettings: IOSKey2TextSettings
    let voiceModelManager: IOSQwen3ASRModelManager
    private let store: VoiceStore?
    private let now: () -> Double
    private let notifier: VoiceNotifier
    private let transcriber: any UnloadableVoiceTranscriber
    private var controller: VoiceSessionController!
    private var timer: Timer?
    private var livePreviewTimer: Timer?
    private var recordingClock: (session: String, start: Double)?
    private var modelStateCancellable: AnyCancellable?
    private var interruptionObserver: NSObjectProtocol?

    convenience init() {
        let defaults = AppGroup.defaults
        let voiceSettings = TaipoVoiceIPC.VoiceSettings(defaults: defaults)
        let k2tSettings = IOSKey2TextSettings(defaults: defaults)
        let notifier = DarwinNotifier()
        #if TAIPO_UITEST
        UITestStart.prepare()
        #endif
        let modelManager = IOSQwen3ASRModelManager()
        #if TAIPO_UITEST
        let transcriber: any UnloadableVoiceTranscriber = SenseVoiceTranscriber()
        let recorder: VoiceAudioRecorder = CorpusRecorder()
        let resolver: ReturnTargetResolver = TestHostReturnTargetResolver()
        let requestMicrophone: (@escaping (Bool) -> Void) -> Void = { $0(true) }
        #else
        let transcriber = Qwen3ASRTranscriber(modelDirectory: modelManager.modelDirectory, requireVerifiedMarker: true)
        let recorder: VoiceAudioRecorder = MicRecorder()
        let resolver: ReturnTargetResolver = ChosenReturnTargetResolver(settings: voiceSettings)
        let requestMicrophone: (@escaping (Bool) -> Void) -> Void = MicRecorder.requestPermission
        #endif
        let converter = try? OpenCCConverter.bundled()
        let postProcess = VoicePostProcess.compose(
            s2twp: { text in converter.map { $0.convert(text, script: .traditionalTW) } ?? "" },
            clean: FillerFilter.clean)
        #if TAIPO_UITEST
        let hasVoiceModel = ProcessInfo.processInfo.environment["TAIPO_UITEST_NO_MODEL"] == nil
        let isModelReady: () -> Bool = { hasVoiceModel }
        #else
        let isModelReady: () -> Bool = { [weak modelManager] in MainActor.assumeIsolated { modelManager?.isModelReady ?? false } }
        #endif
        self.init(
            settings: voiceSettings,
            key2TextSettings: k2tSettings,
            modelManager: modelManager,
            store: AppGroup.store,
            recorder: recorder,
            transcriber: transcriber,
            postProcess: postProcess,
            now: { Date().timeIntervalSince1970 },
            notifier: notifier,
            resolver: resolver,
            open: { url, done in UIApplication.shared.open(url, options: [:]) { done($0) } },
            requestMicrophone: requestMicrophone,
            isForeground: { UIApplication.shared.applicationState != .background },
            beginBackgroundTask: BackgroundTask.begin,
            isModelReady: isModelReady,
            startTimers: true
        )
        #if !TAIPO_UITEST
        transcriber.onMetrics = { [weak self] loadMs, decodeMs, footprintMB in
            if let loadMs {
                self?.record(String(format: "qwen3_asr load=%.0fms decode=%.0fms mem=%.1fMB", loadMs, decodeMs, footprintMB))
            } else {
                self?.record(String(format: "qwen3_asr decode=%.0fms mem=%.1fMB", decodeMs, footprintMB))
            }
        }
        #endif
    }

    init(
        settings: TaipoVoiceIPC.VoiceSettings,
        key2TextSettings: IOSKey2TextSettings,
        modelManager: IOSQwen3ASRModelManager? = nil,
        store: VoiceStore?,
        recorder: VoiceAudioRecorder,
        transcriber: any UnloadableVoiceTranscriber,
        postProcess: @escaping (String) -> String = { $0 },
        now: @escaping () -> Double = { Date().timeIntervalSince1970 },
        notifier: VoiceNotifier,
        resolver: ReturnTargetResolver,
        open: @escaping (URL, @escaping (Bool) -> Void) -> Void = { _, done in done(false) },
        requestMicrophone: @escaping (@escaping (Bool) -> Void) -> Void = { $0(true) },
        isForeground: @escaping () -> Bool = { true },
        beginBackgroundTask: @escaping () -> (() -> Void) = { {} },
        isModelReady: @escaping () -> Bool = { true },
        startTimers: Bool = false
    ) {
        self.settings = settings
        self.key2TextSettings = key2TextSettings
        self.voiceModelManager = modelManager ?? IOSQwen3ASRModelManager()
        self.store = store
        self.now = now
        self.notifier = notifier
        self.transcriber = transcriber
        // Item #170 Pure S2 background standby via UIBackgroundModes: [audio] (zero PiP): the 1st voice key tap
        // jumps here once; for 10 min (2 min idle) later taps in any App record in place.
        returnChoice = .off
        settings.returnChoice = .off
        settings.pipEnabled = false
        settings.restoreS2DefaultOnce()
        s2Enabled = settings.s2Enabled
        key2TextEnabled = key2TextSettings.key2textEnabled
        softKeyMixEnabled = key2TextSettings.softKeyMixEnabled
        key2TextBeamSize = key2TextSettings.key2textBeamSize
        enKey2TextEnabled = key2TextSettings.enKey2TextEnabled
        hapticsEnabled = key2TextSettings.hapticsEnabled
        homingHapticsEnabled = key2TextSettings.homingHapticsEnabled
        keycapLegendMode = key2TextSettings.keycapLegendMode
        englishLegendStyle = key2TextSettings.englishLegendStyle
        zhuyinLayoutAlignment = key2TextSettings.zhuyinLayoutAlignment
        modelVariant = key2TextSettings.modelVariant(bundled: IOSKey2TextEngine.bundledVariants) ?? .defaultVariant
        gripCalibrationEnabled = key2TextSettings.gripCalibrationEnabled
        gripCalibrationSnapshot = key2TextSettings.readGripCalibrationSnapshot()
        spatialCalibrationVariant = key2TextSettings.spatialCalibrationVariant
        spatialCalibrationTelemetry = key2TextSettings.readSpatialCalibrationTelemetry()
        hasHierarchicalCalibrationData = key2TextSettings.hasHierarchicalCalibrationData
        bundledSupportsSoftKeyMix = IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix(directory: IOSKey2TextEngine.bundledModelDirectory)
        key2TextTelemetry = key2TextSettings.readTelemetry()
        developerModeEnabled = key2TextSettings.developerModeEnabled
        keyboardUsageShown = key2TextSettings.keyboardUsageShown

        #if TAIPO_UITEST
        isVoiceModelReady = true
        #else
        isVoiceModelReady = voiceModelManager.isModelReady
        #endif

        let activeTranscriber = self.transcriber
        controller = VoiceSessionController(environment: VoiceAppEnvironment(
            store: store, recorder: recorder, transcriber: activeTranscriber, postProcess: postProcess,
            now: now, notifier: notifier, resolver: resolver,
            open: open,
            s2Enabled: { settings.s2Enabled }, requestMicrophone: requestMicrophone,
            log: { [weak self] line in self?.record(line) },
            unloadModel: { [activeTranscriber] in activeTranscriber.unload() },
            isForeground: isForeground,
            beginBackgroundTask: beginBackgroundTask,
            isPiPActive: { false },
            isModelReady: isModelReady))
        // S2 segments keep the mic warm; S1 (S2 off) releases AVAudioSession on every stop.
        if let micRecorder = recorder as? MicRecorder, let sessionController = controller {
            micRecorder.holdsSessionAfterStop = { [weak sessionController] in sessionController?.s2Active ?? false }
        }

        voiceModelManager.onLog = { [weak self] line in self?.record(line) }
        voiceModelManager.onBeforeDelete = { [weak self] in
            guard let self else { return }
            // Nothing can be recognized any more: the microphone does not stay on for it (IV66).
            self.controller.discardRecordings()
            self.endSession()
            self.transcriber.unload()
        }
        modelStateCancellable = voiceModelManager.$state.sink { [weak self] newState in
            guard let self else { return }
            #if TAIPO_UITEST
            self.isVoiceModelReady = true
            #else
            if case .ready = newState {
                self.isVoiceModelReady = true
                self.controller.modelBecameReady()
                self.sync()
            } else {
                self.isVoiceModelReady = false
            }
            #endif
        }
        if let darwinNotifier = notifier as? DarwinNotifier {
            darwinNotifier.observe(.commandReady) { [weak self] in
                self?.commandReady(inForeground: isForeground())
            }
        }
        if startTimers {
            interruptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
                MainActor.assumeIsolated { self?.controller.interrupted(); self?.sync() }
            }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
        }
        sync()
    }

    deinit {
        timer?.invalidate()
        livePreviewTimer?.invalidate()
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
    }

    func open(_ url: URL) {
        open(url, inForeground: UIApplication.shared.applicationState != .background)
    }

    func open(_ url: URL, inForeground: Bool) {
        controller.handle(url: url, inForeground: inForeground)
        sync()
    }

    func stop() { controller.stopTapped(); sync() }
    func cancel() { controller.cancelTapped(); sync() }
    /// 1 s heartbeat: recording/S2 heartbeats and the S2 120 s idle / 600 s maximum limits.
    func tick() { controller.tick(); sync() }

    /// 「結束語音待命」: ends the S2 session and releases the microphone now.
    func endSession() { controller.endS2Session(); sync() }

    /// HP17: the voice session whose text the keyboard will still insert: it is recognized now, or its
    /// result waits.
    var pendingVoiceSession: String? {
        if code == .recognizing { return store?.state?.session }
        guard let result = store?.result, now() - result.createdAt <= VoiceTiming.resultLifetime else { return nil }
        return result.session
    }

    /// What 「清除檢查與語音紀錄」 did (Spec 066 Behavior 17).
    enum ClearOutcome: Equatable { case cleared, voiceBusy, failed }

    /// Tests put a folder in place of the App Group.
    var deviceRecords = IOSDeviceRecords()

    /// Clears the keyboard check, the engine status and the voice text that waits. The keyboard's own copy goes later
    /// (`deviceRecords.isKeyboardCopyCleared`).
    func clearDeviceRecords() -> ClearOutcome {
        guard !controller.isBusy else { return .voiceBusy }
        let voice = [VoiceStore.File.result, VoiceStore.File.preview].map { name in
            guard let store else { return false }
            return (try? store.container.delete(name)) != nil
        }
        let cleared = deviceRecords.clear()
        sync()
        return cleared && !voice.contains(false) ? .cleared : .failed
    }

    /// The keyboard wrote `command.json` (S2 `.start`, `.stop`, `.cancel`).
    func commandReady(inForeground: Bool) {
        controller.commandSignal(inForeground: inForeground)
        sync()
    }

    /// Clears both calibrators' files and the trial telemetry; the keyboard then calls
    /// `SwitchableSpatialCalibrator.reset()` (reset generation).
    func resetGripCalibration() {
        key2TextSettings.resetGripCalibration()
        gripCalibrationSnapshot = .zero
        spatialCalibrationTelemetry = key2TextSettings.readSpatialCalibrationTelemetry()
        hasHierarchicalCalibrationData = false
    }

    /// Nothing to reset: no two-zone counts, no hierarchical state and no trial telemetry count (taps,
    /// Backspaces or divergences, each on its own) on disk.
    var hasNoGripCalibration: Bool {
        Self.hasNoGripCalibration(gripCalibrationSnapshot, hasHierarchicalData: hasHierarchicalCalibrationData,
                                  telemetry: spatialCalibrationTelemetry)
    }

    static func hasNoGripCalibration(
        _ twoZone: TouchOffsetCalibrator.Snapshot,
        hasHierarchicalData: Bool,
        telemetry t: SpatialCalibrationTelemetryPair
    ) -> Bool {
        twoZone.leftCount == 0 && twoZone.rightCount == 0 && !hasHierarchicalData && t.isEmpty
    }

    func enteredBackground() {
        if !controller.s2Active && controller.recordingSession == nil {
            controller.clearTransientPreview()
            transcriber.unload()
            sync()
        } else {
            // Keep the active recording or the S2 standby heartbeat alive across App switches.
            controller.tick()
            sync()
        }
    }

    /// Re-reads the controller and App Group numeric telemetry after any event.
    func sync() {
        code = controller.lastCode
        // HP16: the files are gone although the manager saw them before: the voice page offers the
        // download again. A running or failed download keeps its own state, and so does a model that
        // is there but did not load.
        if code == .modelUnavailable, case .ready = voiceModelManager.state, !voiceModelManager.isModelReady {
            voiceModelManager.refreshState()
        }
        returnStatus = controller.returnStatus
        updateRecordingClock()
        isRecording = controller.recordingSession != nil
        s2Active = controller.s2Active
        previewText = controller.latestPreviewText
        audioLevel = controller.latestAudioLevel
        updateLivePreviewTimer()
        footprint = physFootprintMB()
        key2TextTelemetry = key2TextSettings.readTelemetry()
        gripCalibrationSnapshot = key2TextSettings.readGripCalibrationSnapshot()
        spatialCalibrationTelemetry = key2TextSettings.readSpatialCalibrationTelemetry()
        hasHierarchicalCalibrationData = key2TextSettings.hasHierarchicalCalibrationData
    }

    private func updateRecordingClock() {
        guard let session = controller.recordingSession else {
            recordingClock = nil
            return
        }
        let time = now()
        if recordingClock?.session != session {
            recordingClock = (session, time)
        }
        guard let start = recordingClock?.start else { return }
        let seconds = Int(max(0, time - start))
        if voiceElapsedSeconds != seconds { voiceElapsedSeconds = seconds }
    }

    private func updateLivePreviewTimer() {
        if controller.recordingSession != nil {
            guard livePreviewTimer == nil else { return }
            livePreviewTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    guard self.controller.recordingSession != nil else {
                        self.stopLivePreviewTimer()
                        return
                    }
                    // Smooth 0.12 s waveform + elapsed timer heartbeat only; Qwen3-ASR 0.6B runs
                    // one full-accuracy CPU decode when the user taps finish (no 0.75 s polling).
                    self.controller.publishAudioLevel()
                    self.previewText = self.controller.latestPreviewText
                    self.audioLevel = self.controller.latestAudioLevel
                    self.updateRecordingClock()
                }
            }
        } else {
            stopLivePreviewTimer()
        }
    }

    private func stopLivePreviewTimer() {
        livePreviewTimer?.invalidate()
        livePreviewTimer = nil
    }

    private func record(_ line: String) {
        debugLines = Array((debugLines + [line]).suffix(10))
        sync()
    }
}

/// Owner decision G: keeps the app running from stop until the result is written and the recorder released.
final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    static func begin() -> () -> Void {
        let task = BackgroundTask()
        task.id = UIApplication.shared.beginBackgroundTask(withName: "taipo.voice.recognize") { task.end() }
        return { task.end() }
    }

    private func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

@main
struct TaipoApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            MainView(model: model)
        }
        .onChange(of: phase) { _, new in if new == .background { model.enteredBackground() } }
    }
}

/// The voice screen during a voice session, otherwise the settings (Spec 066). The voice screen is
/// outside the settings stack, so it also covers a pushed page.
struct MainView: View {
    @ObservedObject var model: AppModel
    @State private var screen = MainScreen()
    @State private var draft = ""
    /// Here with the text: 「試打」 is built anew each time it opens.
    @State private var cursor = VoiceResultCursor()
    @State private var trialFeatures = GboardTrialSettings().snapshot
    @State private var feedbackOutcome: TouchProfilingMailOutcome?
    @Environment(\.scenePhase) private var phase

    /// A voice session is live: recording, recognizing, waiting for a manual return, or S2 standby.
    private var isVoiceSessionActive: Bool {
        model.isRecording || model.code == .recognizing || model.returnStatus == .manualReturn || model.s2Active
    }

    /// A recording while the app is in front, also one that started in place in another app.
    private var isRecordingInFront: Bool { model.isRecording && phase != .background }

    var body: some View {
        VStack(spacing: 0) {
            if isVoiceSessionActive && !screen.showsSettingsDuringVoice {
                VoiceSessionView(model: model, statusText: model.statusText) { screen.showsSettingsDuringVoice = true }
            } else {
                settings
            }
        }
        .onChange(of: isVoiceSessionActive) { _, active in if !active { screen.showsSettingsDuringVoice = false } }
        .onChange(of: isRecordingInFront) { _, recording in if recording { screen.showRecording() } }
        .onOpenURL { url in
            model.open(url)
            screen.opened(url, needsModel: model.code == .modelUnavailable)
        }
        .fullScreenCover(isPresented: $screen.showsTouchTest) {
            TouchProfilingSandboxSheet().tint(Color.settingsAccent)
        }
        .onChange(of: screen.path) { feedbackOutcome = nil }
        .onChange(of: model.code) { screen.voiceChanged() }
        .sheet(item: $screen.feedback, onDismiss: announceFeedback) { kind in
            FeedbackSheet(kind: kind, model: model, showsVoiceNotice: $screen.showsVoiceNoticeOnLetter) { outcome in
                feedbackOutcome = outcome
                screen.feedback = nil
            }
            .tint(Color.settingsAccent)
        }
        .tint(Color.settingsAccent)
    }

    private var settings: some View {
        NavigationStack(path: $screen.path) {
            SettingsHomePage(
                model: model, voiceModel: model.voiceModelManager, trialCount: trialFeatures.count,
                showsDeveloper: showsDeveloper, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: backToSession,
                feedbackOutcome: feedbackOutcome, onFeedback: openFeedback)
                .showsVoiceNotice(model: model, voiceLinks: screen.voiceLinks)
                .navigationTitle("Taipo")
                .navigationDestination(for: SettingsPage.self) { page($0) }
        }
        .settingsLargeTitleSpacing()
        .toggleStyle(SettingsToggleStyle())
        .environment(\.defaultMinListRowHeight, SettingsMetrics.minimumRowHeight)
    }

    @ViewBuilder private func page(_ page: SettingsPage) -> some View {
        switch page {
        case .tryOut:
            TryOutPage(model: model, draft: $draft, cursor: $cursor, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: backToSession)
                .showsVoiceNotice(model: model, voiceLinks: screen.voiceLinks)
        case .setup: KeyboardSetupPage()
        case .look: LookAndFeelPage(model: model)
        case .slip: SlipCorrectionPage(model: model) { screen.showsTouchTest = true }
        case .voice:
            VoiceInputPage(model: model, manager: model.voiceModelManager, isVoiceSessionActive: isVoiceSessionActive, onBackToSession: backToSession)
                .showsVoiceNotice(model: model, voiceLinks: screen.voiceLinks)
        case .trial: TrialFeaturesPage(enabled: $trialFeatures)
        case .privacy: PrivacyPage(model: model)
        case .developer: DeveloperPage(model: model)
        }
    }

    private func backToSession() { screen.showsSettingsDuringVoice = false }

    private func openFeedback() {
        feedbackOutcome = nil
        screen.openFeedback(canSendMail: MFMailComposeViewController.canSendMail())
    }

    /// After the sheet closed: VoiceOver drops what is announced while it closes.
    private func announceFeedback() {
        guard let feedbackOutcome else { return }
        UIAccessibility.post(notification: .announcement, argument: feedbackOutcome.letterNotice)
    }

    /// Spec 050 Behavior 10: the UI-test app always shows the developer page, so its tests keep
    /// reaching `writeStaleState`.
    private var showsDeveloper: Bool {
        #if TAIPO_UITEST
        true
        #else
        model.developerModeEnabled
        #endif
    }

    static func openSystemSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }
}
