import AVFoundation
import Combine
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoIOSShared
import TaipoOpenCC
import TaipoVoiceIPC
import UIKit

// Spec 037 + Item #136: the containing app. Provides a top-level Key2Text v2.0 tryout editor,
// Key2Text v2.0 controls & numeric-only telemetry, plus Spec 037 voice recording & return flow.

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
    @Published private(set) var s2Active = false
    @Published private(set) var previewText = ""
    @Published private(set) var audioLevel: Double = 0
    @Published private(set) var isPiPActive = false
    @Published private(set) var isPiPPossible = false
    @Published private(set) var isPiPArmed = false
    @Published private(set) var isVoiceModelReady = false
    /// IV29: the last 10 status lines (codes, session IDs, numbers), never text.
    @Published private(set) var debugLines: [String] = []
    @Published private(set) var footprint: Double = 0

    // Key2Text v2.0 & keyboard feel controls (stored in App Group UserDefaults, shared with TaipoKeyboard).
    @Published var key2TextEnabled: Bool { didSet { key2TextSettings.key2textEnabled = key2TextEnabled } }
    @Published var softKeyMixEnabled: Bool { didSet { key2TextSettings.softKeyMixEnabled = softKeyMixEnabled } }
    @Published var key2TextBeamSize: Int { didSet { key2TextSettings.key2textBeamSize = key2TextBeamSize } }
    @Published var hapticsEnabled: Bool { didSet { key2TextSettings.hapticsEnabled = hapticsEnabled } }
    @Published var homingHapticsEnabled: Bool { didSet { key2TextSettings.homingHapticsEnabled = homingHapticsEnabled } }
    @Published var keycapLegendMode: IOSKeycapLegendMode { didSet { key2TextSettings.keycapLegendMode = keycapLegendMode } }
    @Published var invisibleTouchEnabled: Bool { didSet { key2TextSettings.invisibleTouchEnabled = invisibleTouchEnabled } }
    @Published private(set) var invisibleTouchRescueCount: Int = 0
    @Published var gripCalibrationEnabled: Bool { didSet { key2TextSettings.gripCalibrationEnabled = gripCalibrationEnabled } }
    @Published private(set) var gripCalibrationSnapshot: TouchOffsetCalibrator.Snapshot = .zero
    @Published private(set) var key2TextTelemetry: IOSKey2TextTelemetry = IOSKey2TextTelemetry()
    @Published private(set) var bundledModelSizeMiB: Double?
    @Published private(set) var bundledSupportsSoftKeyMix: Bool = false

    /// True when UI labels should reflect Key2Text v3 soft-key mode (confirmed load or bundled config).
    var isSoftKeyV3UI: Bool {
        key2TextTelemetry.supportsSoftKeyMix || bundledSupportsSoftKeyMix
    }

    /// Spec 050 Behavior 10: default-off Developer Mode, toggled by five taps on the footer version.
    @Published var developerModeEnabled: Bool { didSet { key2TextSettings.developerModeEnabled = developerModeEnabled } }
    private var developerTapCounter = DeveloperModeTapCounter()

    func tapVersion() {
        if developerTapCounter.registerTap(now: ProcessInfo.processInfo.systemUptime) { developerModeEnabled.toggle() }
    }

    var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    @Published var returnChoice: ReturnChoice { didSet { settings.returnChoice = returnChoice } }
    @Published var s2Enabled: Bool {
        didSet {
            settings.s2Enabled = s2Enabled
            if !s2Enabled {
                pipManager.setArmed(false)
                pipManager.stopPictureInPicture()
            }
            controller.s2SwitchChanged(enabled: s2Enabled)  // OD19
            sync()
        }
    }
    @Published var pipEnabled: Bool {
        didSet {
            settings.pipEnabled = pipEnabled
            guard !suppressPiPToggleSideEffect else { return }
            if pipEnabled {
                armAndStartPiP(startImmediately: false)
            } else {
                stopPiPStandby()
            }
        }
    }

    let settings = VoiceSettings(defaults: AppGroup.defaults)
    let key2TextSettings = IOSKey2TextSettings(defaults: AppGroup.defaults)
    let pipManager = VoicePiPManager()
    let voiceModelManager = IOSQwen3ASRModelManager()
    private var suppressPiPToggleSideEffect = false
    private let notifier = DarwinNotifier()
    #if TAIPO_UITEST
    private let transcriber = SenseVoiceTranscriber()
    #else
    private let transcriber: Qwen3ASRTranscriber
    #endif
    private var controller: VoiceSessionController!
    private var timer: Timer?
    private var livePreviewTimer: Timer?
    private var modelStateCancellable: AnyCancellable?

    init() {
        // The return-target picker was removed from the host UI; pin the choice to
        // .off so an older persisted value (e.g. .notes) cannot stay stuck.
        returnChoice = .off
        settings.returnChoice = .off
        s2Enabled = settings.s2Enabled
        pipEnabled = settings.pipEnabled
        key2TextEnabled = key2TextSettings.key2textEnabled
        softKeyMixEnabled = key2TextSettings.softKeyMixEnabled
        key2TextBeamSize = key2TextSettings.key2textBeamSize
        hapticsEnabled = key2TextSettings.hapticsEnabled
        homingHapticsEnabled = key2TextSettings.homingHapticsEnabled
        keycapLegendMode = key2TextSettings.keycapLegendMode
        invisibleTouchEnabled = key2TextSettings.invisibleTouchEnabled
        invisibleTouchRescueCount = key2TextSettings.invisibleTouchRescueCount
        gripCalibrationEnabled = key2TextSettings.gripCalibrationEnabled
        gripCalibrationSnapshot = key2TextSettings.readGripCalibrationSnapshot()
        bundledModelSizeMiB = IOSKey2TextEngine.bundledModelSizeMiB()
        bundledSupportsSoftKeyMix = IOSKey2TextEngine.bundledModelDeclaresSoftKeyMix()
        key2TextTelemetry = key2TextSettings.readTelemetry()
        developerModeEnabled = key2TextSettings.developerModeEnabled

        #if TAIPO_UITEST
        isVoiceModelReady = true
        let recorder: VoiceAudioRecorder = CorpusRecorder()
        let resolver: ReturnTargetResolver = TestHostReturnTargetResolver()
        let requestMicrophone: (@escaping (Bool) -> Void) -> Void = { $0(true) }
        #else
        transcriber = Qwen3ASRTranscriber(modelDirectory: voiceModelManager.modelDirectory, requireVerifiedMarker: true)
        isVoiceModelReady = voiceModelManager.isModelReady
        let recorder: VoiceAudioRecorder = MicRecorder()
        let resolver: ReturnTargetResolver = ChosenReturnTargetResolver(settings: settings)
        let requestMicrophone: (@escaping (Bool) -> Void) -> Void = MicRecorder.requestPermission
        #endif
        // Spec 030 Z13: zh-TW output fails closed. Without OpenCC every result is `empty`, never simplified.
        let converter = try? OpenCCConverter.bundled()
        let postProcess = VoicePostProcess.compose(
            s2twp: { text in converter.map { $0.convert(text, script: .traditionalTW) } ?? "" },
            clean: FillerFilter.clean)
        let settings = self.settings
        let pipManager = self.pipManager
        let activeTranscriber = self.transcriber
        controller = VoiceSessionController(environment: VoiceAppEnvironment(
            store: AppGroup.store, recorder: recorder, transcriber: activeTranscriber, postProcess: postProcess,
            now: { Date().timeIntervalSince1970 }, notifier: notifier, resolver: resolver,
            open: { url, done in UIApplication.shared.open(url, options: [:]) { done($0) } },
            s2Enabled: { settings.s2Enabled }, requestMicrophone: requestMicrophone,
            log: { [weak self] line in self?.record(line) },
            unloadModel: { [activeTranscriber] in activeTranscriber.unload() },
            isForeground: { UIApplication.shared.applicationState != .background },
            beginBackgroundTask: BackgroundTask.begin,
            isPiPActive: { pipManager.isPiPActive || pipManager.isArmed }))
        #if !TAIPO_UITEST
        transcriber.onMetrics = { [weak self] loadMs, decodeMs, footprintMB in
            if let loadMs {
                self?.record(String(format: "qwen3_asr load=%.0fms decode=%.0fms mem=%.1fMB", loadMs, decodeMs, footprintMB))
            } else {
                self?.record(String(format: "qwen3_asr decode=%.0fms mem=%.1fMB", decodeMs, footprintMB))
            }
        }
        #endif
        voiceModelManager.onLog = { [weak self] line in self?.record(line) }
        voiceModelManager.onBeforeDelete = { [weak self] in
            guard let self else { return }
            self.stopPiPStandby()
            self.transcriber.unload()
        }
        modelStateCancellable = voiceModelManager.$state.sink { [weak self] newState in
            guard let self else { return }
            #if TAIPO_UITEST
            self.isVoiceModelReady = true
            #else
            if case .ready = newState {
                self.isVoiceModelReady = true
            } else {
                self.isVoiceModelReady = false
            }
            #endif
        }
        pipManager.onLog = { [weak self] line in self?.record(line) }
        pipManager.onStatusChanged = { [weak self] in self?.syncPiPState() }
        pipManager.onPiPStopped = { [weak self] in
            guard let self else { return }
            self.controller.endS2Session()
            self.sync()
        }
        pipManager.onToggleRecording = { [weak self] in
            guard let self else { return }
            if self.controller.recordingSession != nil {
                self.controller.stopTapped()
                self.sync()
            }
        }
        notifier.observe(.commandReady) { [weak self] in
            self?.controller.commandSignal(inForeground: UIApplication.shared.applicationState == .active)
            self?.sync()
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil,
                                               queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            MainActor.assumeIsolated { self?.controller.interrupted(); self?.sync() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.controller.tick(); self?.sync() }
        }
        sync()
    }

    func open(_ url: URL) {
        controller.handle(url: url, inForeground: UIApplication.shared.applicationState != .background)
        sync()
    }

    func stop() { controller.stopTapped(); sync() }
    func cancel() { controller.cancelTapped(); sync() }
    func endSession() {
        pipManager.setArmed(false)
        pipManager.stopPictureInPicture()
        controller.endS2Session()
        sync()
    }

    func armAndStartPiP(startImmediately: Bool = true) {
        guard isVoiceModelReady else {
            if pipEnabled {
                suppressPiPToggleSideEffect = true
                pipEnabled = false
                suppressPiPToggleSideEffect = false
            }
            return
        }
        if !pipEnabled {
            suppressPiPToggleSideEffect = true
            pipEnabled = true
            suppressPiPToggleSideEffect = false
        }
        if !s2Enabled {
            s2Enabled = true
        }
        controller.ensureStandbyS2ForPiP { [weak self] ready in
            guard let self else { return }
            guard ready else {
                self.pipManager.setArmed(false)
                self.sync()
                return
            }
            self.pipManager.setArmed(true)
            self.sync()
            if startImmediately {
                self.pipManager.startPictureInPicture()
            }
        }
    }

    func stopPiPStandby() {
        pipManager.setArmed(false)
        pipManager.stopPictureInPicture()
        controller.endS2Session()
        sync()
    }
    func resetInvisibleTouchRescueCount() {
        key2TextSettings.resetInvisibleTouchRescueCount()
        invisibleTouchRescueCount = 0
    }

    func resetGripCalibration() {
        key2TextSettings.resetGripCalibration()
        gripCalibrationSnapshot = .zero
    }

    func enteredBackground() {
        if !controller.s2Active && controller.recordingSession == nil {
            controller.clearTransientPreview()
            transcriber.unload()
            sync()
        }
    }

    /// Re-reads the controller and App Group numeric telemetry after any event.
    func sync() {
        code = controller.lastCode
        returnStatus = controller.returnStatus
        isRecording = controller.recordingSession != nil
        s2Active = controller.s2Active
        previewText = controller.latestPreviewText
        audioLevel = controller.latestAudioLevel
        if !controller.s2Active && pipManager.isArmed {
            pipManager.setArmed(false)
            pipManager.stopPictureInPicture()
        }
        syncPiPState()
        updateLivePreviewTimer()
        footprint = physFootprintMB()
        key2TextTelemetry = key2TextSettings.readTelemetry()
        invisibleTouchRescueCount = key2TextSettings.invisibleTouchRescueCount
        gripCalibrationSnapshot = key2TextSettings.readGripCalibrationSnapshot()
    }

    private func syncPiPState() {
        isPiPActive = pipManager.isPiPActive
        isPiPPossible = pipManager.isPiPPossible
        isPiPArmed = pipManager.isArmed
        updatePiPVisualState()
    }

    private func updatePiPVisualState() {
        if controller.recordingSession != nil {
            let elapsed = Int(controller.recordingElapsedSeconds)
            pipManager.updateVisualState(.recording(level: controller.latestAudioLevel, elapsedSeconds: elapsed))
        } else if controller.lastCode == .recognizing {
            pipManager.updateVisualState(.recognizing)
        } else if controller.s2Active && (pipManager.isArmed || pipManager.isPiPActive) {
            pipManager.updateVisualState(.standby)
        } else {
            pipManager.updateVisualState(.inactive)
        }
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
                    self.updatePiPVisualState()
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
                .onOpenURL { model.open($0) }
        }
        .onChange(of: phase) { _, new in if new == .background { model.enteredBackground() } }
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel
    @StateObject private var sandboxStore = TouchCovSandboxStore()
    @State private var draft = ""
    @State private var showCalibrationSandbox = false

    private static let tryoutPhrases: [(category: String, phrase: String, note: String)] = [
        ("脆上日常＆中英混打", "剛剛滑 Threads 看到這個笑死", "免切鍵盤直接出大寫 Threads"),
        ("脆上日常＆中英混打", "今天真的超 chill 下班直接去喝咖啡", "日常口語＋英文零切換"),
        ("脆上日常＆中英混打", "這個 weekend 終於可以好好放空了", "注音頁直接輸入英文單字"),
        ("脆上日常＆中英混打", "下班前要開個 meeting 好想直接回家", "職場中英夾雜連打免切換"),
        ("脆上日常＆中英混打", "我晚點傳 IG 連結給你", "社群常用英文縮寫自然夾雜"),
        ("脆上日常＆中英混打", "等一下傳 LINE 跟你說地點", "日常聯絡中英混打"),
        ("台灣口語＆懶人免聲調", "買完這杯珍奶我明天開始減肥", "試試整句少打或不打聲調"),
        ("台灣口語＆懶人免聲調", "昨天熬夜追劇今天整個大睡過頭", "口語長句整句自然斷詞"),
        ("台灣口語＆懶人免聲調", "今天天氣這麼好超想請假出去玩", "日常口語連打自動選字"),
        ("台灣口語＆懶人免聲調", "剛剛在路上遇到一個超可愛的柴犬", "長句同音字自動判斷"),
        ("41 鍵快打手滑挑戰", "謝謝你幫忙處理這件事真的幫大忙了", "故意壓鍵帽邊緣測軟鍵容錯"),
        ("41 鍵快打手滑挑戰", "下班要不要順路去吃那家新開的拉麵", "雙拇指快打連打測試"),
        ("工程師日常", "請幫我把 branch 合併到 main", "常用 git 術語免切換"),
        ("工程師日常", "在 iPhone 上跑 TestFlight 測試", "大小寫駝峰專有名詞保留"),
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if model.s2Active && model.returnChoice == .off {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: (model.isPiPArmed || model.isPiPActive) ? "pip.fill" : "arrow.up.left.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                        Text((model.isPiPArmed || model.isPiPActive)
                             ? "↖ 語音小窗已就緒！切回其他 App 會自動縮成邊緣小窗，隨時按「說」不用跳轉"
                             : "↖ 麥克風已就緒！點左上角 ◀ 返回原本 App，接下來 10 分鐘原地按「說」不用跳轉")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        LinearGradient(
                            colors: [Color.accentColor, Color.blue.opacity(0.85)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .accessibilityIdentifier("s2ManualReturnBanner")
                }

                Form {
                    if model.isRecording || model.returnStatus == .manualReturn || model.s2Active {
                        Section("語音進行中") {
                            Text(statusText).accessibilityIdentifier("voiceStatus")
                            if model.isRecording && !model.previewText.isEmpty {
                                Text(model.previewText)
                                    .font(.body)
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                                    .accessibilityIdentifier("appVoicePreview")
                            }
                            if model.isRecording {
                                HStack(spacing: 12) {
                                    Button("停止") { model.stop() }
                                        .font(.title2.bold())
                                        .accessibilityIdentifier("stopButton")
                                    Spacer()
                                    Button("取消", role: .destructive) { model.cancel() }
                                        .font(.subheadline.weight(.semibold))
                                        .accessibilityIdentifier("cancelButton")
                                }
                            }
                            if model.returnStatus == .manualReturn {
                                Text("請點左上角返回").foregroundStyle(.orange).accessibilityIdentifier("manualReturn")
                            }
                            if model.s2Active {
                                Button("結束錄音段落") { model.endSession() }.accessibilityIdentifier("endSession")
                            }
                        }
                    }

                    Section("啟用 Taipo 鍵盤（2 步驟）") {
                        Label("前往「設定 → 一般 → 鍵盤 → 新增鍵盤 → Taipo」", systemImage: "1.circle")
                        Button("前往系統設定") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .accessibilityIdentifier("openSystemSettingsButton")
                        Label("一般打字與本地 AI 整句選字不需完整取用；使用語音輸入時再開啟「允許完整取用」。", systemImage: "2.circle")
                        Text("本地 AI 完全在你的 iPhone 執行，零上傳保護隱私。")
                            .font(.footnote).foregroundStyle(.secondary)
                    }

                Section {
                    ZStack(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("點此切換到 Taipo 鍵盤直接試打中文、中英混打與標點…")
                                .font(.body)
                                .foregroundStyle(.tertiary)
                                .padding(.top, 8)
                                .padding(.leading, 5)
                                .allowsHitTesting(false)
                        }
                        TextEditor(text: $draft)
                            .frame(minHeight: 110)
                            .accessibilityIdentifier("tryField")
                    }
                    HStack {
                        Text("字數：\(draft.count)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("清除") { draft = "" }
                            .font(.caption.weight(.semibold))
                            .disabled(draft.isEmpty)
                    }
                    // Spec 050 Behavior 11: compare soft-key mixing ON vs OFF while trying phrases.
                    if model.isSoftKeyV3UI && model.key2TextEnabled {
                        VStack(alignment: .leading, spacing: 2) {
                            Toggle("AI 手滑容錯", isOn: $model.softKeyMixEnabled)
                                .accessibilityIdentifier("tryoutSoftKeyMixToggle")
                            Text("開啟＝手滑按歪隔壁鍵自動救回；關閉＝純單鍵模式（可立即比較手感）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("推薦試打範例（\(Self.tryoutPhrases.count) 句）")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("上下捲動瀏覽")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(Self.tryoutPhrases.enumerated()), id: \.offset) { _, item in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                                            Text(item.category)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                                .foregroundStyle(Color.accentColor)
                                                .fixedSize()
                                            Text(item.phrase)
                                                .font(.subheadline.weight(.medium))
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Text(item.note)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(.trailing, 4)
                        }
                        .frame(height: 220)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("試打體驗區")
                }

                Section("鍵盤手感與顯示") {
                    Picker("鍵帽顯示模式", selection: $model.keycapLegendMode) {
                        ForEach(IOSKeycapLegendMode.allCases, id: \.self) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    }
                    .accessibilityIdentifier("keycapLegendModePicker")

                    Toggle("按鍵觸覺回饋（震動）", isOn: $model.hapticsEnabled)
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle("定位鍵微震凸點（F ㄑ / J ㄨ）", isOn: $model.homingHapticsEnabled)
                            .accessibilityIdentifier("homingHapticsToggle")
                        Text("按 F（ㄑ）與 J（ㄨ）時多一下清脆震動，幫雙拇指盲打歸位。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .disabled(!model.hapticsEnabled)

                    Toggle("自動適應雙拇指握姿", isOn: $model.gripCalibrationEnabled)
                        .accessibilityIdentifier("gripCalibrationToggle")

                    if showsDeveloper {
                        HStack {
                            Text("左拇指偏移 (dx, dy)")
                                .font(.subheadline)
                            Spacer()
                            Text(Self.formatGripOffset(
                                dx: model.gripCalibrationSnapshot.leftDx,
                                dy: model.gripCalibrationSnapshot.leftDy,
                                count: model.gripCalibrationSnapshot.leftCount
                            ))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("leftGripOffsetLabel")
                        }

                        HStack {
                            Text("右拇指偏移 (dx, dy)")
                                .font(.subheadline)
                            Spacer()
                            Text(Self.formatGripOffset(
                                dx: model.gripCalibrationSnapshot.rightDx,
                                dy: model.gripCalibrationSnapshot.rightDy,
                                count: model.gripCalibrationSnapshot.rightCount
                            ))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("rightGripOffsetLabel")
                        }
                    }

                    Button("重設個人握姿", role: .destructive) {
                        model.resetGripCalibration()
                    }
                    .font(.subheadline)
                    .disabled(model.gripCalibrationSnapshot.leftCount == 0 && model.gripCalibrationSnapshot.rightCount == 0)
                    .accessibilityIdentifier("resetGripCalibrationButton")

                    Text("自動微調觸控落點以貼合你的握法，不記錄任何文字，密碼欄自動停用。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Qwen3ASRModelCardSection(manager: model.voiceModelManager, developerMode: showsDeveloper)

                    Section("語音小窗（畫中畫）") {
                        VoicePiPPreviewView(hostView: model.pipManager.hostView)
                            .frame(maxWidth: .infinity)
                            .frame(height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .stroke(Color.primary.opacity(0.08), lineWidth: 1)
                            )
                            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 8, trailing: 16))
                            .accessibilityIdentifier("pipPreviewCard")

                        if model.isPiPArmed || model.isPiPActive {
                            Button(role: .destructive) {
                                model.stopPiPStandby()
                            } label: {
                                Label("結束畫中畫常駐", systemImage: "pip.exit")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                            .accessibilityIdentifier("pipStandbyButton")
                        } else {
                            Button {
                                model.armAndStartPiP(startImmediately: true)
                            } label: {
                                Label("啟動畫中畫常駐", systemImage: "pip.enter")
                                    .font(.headline)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!model.isVoiceModelReady)
                            .accessibilityIdentifier("pipStandbyButton")
                        }

                        if !model.isVoiceModelReady {
                            Label("請先下載上方的離線語音模型，再啟動畫中畫常駐。", systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                                .accessibilityIdentifier("pipNeedsModelHint")
                        }

                        Toggle("切出 App 時自動進入畫中畫", isOn: $model.pipEnabled)
                            .disabled(!model.isVoiceModelReady)
                            .accessibilityIdentifier("pipToggle")

                        Text("切到其他 App 時縮成可藏在螢幕邊緣的小窗，隨時在鍵盤按「說」不用跳轉；滑掉小窗即關閉麥克風。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }


                if showsDeveloper || model.code != .idle,
                   !(model.isRecording || model.returnStatus == .manualReturn || model.s2Active) {
                    Section("語音狀態") {
                        Text(statusText).accessibilityIdentifier("voiceStatus")
                    }
                }

                if showsDeveloper {
                    Section("開發者模式") {
                        Toggle("開發者模式", isOn: $model.developerModeEnabled)
                            .tint(.orange)
                            .accessibilityIdentifier("developerModeToggle")
                        Toggle(model.isSoftKeyV3UI ? "啟用 Key2Text v3 整句模型" : "啟用 Key2Text v2.0 整句模型", isOn: $model.key2TextEnabled)
                            .accessibilityIdentifier("key2TextToggle")
                        // Spec 050 Behavior 11: the switch lives in 試打體驗區; this row is status only.
                        HStack {
                            Text("AI 手滑容錯（軟鍵混合）")
                            Spacer()
                            Text(model.softKeyMixEnabled ? "開（於試打體驗區切換）" : "關（於試打體驗區切換）")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("softKeyMixStatus")
                        Picker("候選搜尋寬度", selection: $model.key2TextBeamSize) {
                            Text("Beam=1 省記憶體（推薦）").tag(1)
                            Text("Beam=2").tag(2)
                        }
                        .disabled(!model.key2TextEnabled)

                        HStack {
                            Text("內建模型")
                            Spacer()
                            if let size = model.bundledModelSizeMiB {
                                Text(String(format: "已內建（%.2f MiB）", size))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("未內建（規則備援）")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }
                        HStack {
                            Text("鍵盤引擎狀態")
                            Spacer()
                            Text(model.key2TextEnabled
                                 ? model.key2TextTelemetry.state.displayTitle(supportsSoftKeyMix: model.isSoftKeyV3UI)
                                 : IOSKey2TextEngineState.disabled.displayTitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if model.isSoftKeyV3UI {
                            HStack {
                                Text("軟鍵混合輸入")
                                Spacer()
                                Text(model.key2TextTelemetry.supportsSoftKeyMix
                                     ? "軟鍵已啟用 · 最近 \(model.key2TextTelemetry.lastSoftKeyCount) 鍵"
                                     : "最近軟鍵送出：\(model.key2TextTelemetry.lastSoftKeyCount) 鍵")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .accessibilityIdentifier("softKeyCountLabel")
                            }
                        }
                        HStack {
                            Text("最近推論延遲")
                            Spacer()
                            Text(model.key2TextTelemetry.lastLatencyMs > 0
                                 ? String(format: "%.1f ms（Beam=%d）", model.key2TextTelemetry.lastLatencyMs, model.key2TextTelemetry.lastBeamSize)
                                 : "尚無紀錄")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        HStack {
                            Text("鍵盤記憶體（phys_footprint）")
                            Spacer()
                            Text(model.key2TextTelemetry.lastFootprintMB > 0
                                 ? String(format: "%.1f MiB", model.key2TextTelemetry.lastFootprintMB)
                                 : "尚無紀錄")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Toggle("隱形雙語觸控熱區補償", isOn: $model.invisibleTouchEnabled)
                            .accessibilityIdentifier("invisibleTouchToggle")
                        Text("鍵帽中心永遠不改判；僅在按鍵邊緣與間隙依注音／英文語言模型微調熱區，密碼欄自動關閉。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        HStack {
                            Text("隱形熱區校正次數：\(model.invisibleTouchRescueCount) 次")
                                .font(.subheadline.monospacedDigit())
                                .accessibilityIdentifier("invisibleTouchRescueCountLabel")
                            Spacer()
                            Button("重置") { model.resetInvisibleTouchRescueCount() }
                                .font(.caption.weight(.semibold))
                                .disabled(model.invisibleTouchRescueCount == 0)
                                .accessibilityIdentifier("resetInvisibleTouchRescueCountButton")
                        }
                    }

                    Section("錄音段落（S2，測試中）") {
                        Toggle("返回後繼續錄音段落", isOn: $model.s2Enabled).accessibilityIdentifier("s2Toggle")
                        Text("預設開啟。啟動一次後 10 分鐘內在任何 App 原地錄音免跳轉。").font(.footnote).foregroundStyle(.secondary)
                    }

                    Section {
                        HStack {
                            Text("已採樣筆數")
                            Spacer()
                            Text("\(sandboxStore.sampleCount) 筆")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("sandboxSampleCountLabel")
                        }

                        Button {
                            showCalibrationSandbox = true
                        } label: {
                            Label("開啟手滑座標採樣沙盒", systemImage: "hand.tap")
                        }
                        .accessibilityIdentifier("openCalibrationSandboxButton")

                        if sandboxStore.sampleCount > 0 {
                            ShareLink(item: sandboxStore.fileURL) {
                                Label("匯出 touch_cov_samples.jsonl", systemImage: "square.and.arrow.up")
                            }
                            .accessibilityIdentifier("exportSandboxSamplesButton")

                            Button(role: .destructive) {
                                sandboxStore.clear()
                            } label: {
                                Label("清除採樣資料", systemImage: "trash")
                            }
                            .accessibilityIdentifier("clearSandboxSamplesButton")
                        }
                    } header: {
                        Text("手滑座標採樣沙盒（Tier 2/3 校準用，零聊天隱私）")
                    } footer: {
                        Text("僅在本 App 沙盒內針對 15 句內建公開練習句記錄匿名座標數值（intendedKey、normX、normY、dxRel、dyRel、thumbZone），絕不在其他 App 記錄，也不存任何自由打字內容。")
                    }

                #if TAIPO_UITEST
                    TestSupportSection()
                #endif

                    Section("除錯（只有狀態代碼與數字）") {
                        Text(String(format: "Host phys_footprint %.1f MB", model.footprint)).font(.caption.monospaced())
                        ForEach(Array(model.debugLines.enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced())
                        }
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        Spacer()
                        Text("Taipo iOS v\(model.appVersion)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                            .onTapGesture { model.tapVersion() }
                            .accessibilityIdentifier("versionFooter")
                        if model.developerModeEnabled {
                            Text("開發者模式")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.2), in: Capsule())
                        }
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                }
                }
            }
            .navigationTitle("Taipo")
            .sheet(isPresented: $showCalibrationSandbox) {
                TouchCalibrationSandboxSheet(store: sandboxStore)
            }
        }
    }

    /// Spec 050 Behavior 10: engineering sections. The UI-test app always shows them so its tests
    /// keep reaching `s2Toggle` and `writeStaleState`.
    private var showsDeveloper: Bool {
        #if TAIPO_UITEST
        true
        #else
        model.developerModeEnabled
        #endif
    }

    private static func formatGripOffset(dx: Double, dy: Double, count: Int) -> String {
        guard count > 0 else { return "0%, 0%（尚未學習）" }
        let dxPct = Int((dx * 100.0).rounded())
        let dyPct = Int((dy * 100.0).rounded())
        func signed(_ v: Int) -> String { v > 0 ? "+\(v)%" : "\(v)%" }
        return "\(signed(dxPct)), \(signed(dyPct))（\(count) 次）"
    }

    private var statusText: String {
        switch model.code {
        case .idle: "閒置"
        case .recording: "錄音中"
        case .recognizing: "辨識中"
        case .ready: "完成"
        case .micDenied: "麥克風權限被拒：設定 → Taipo → 麥克風"
        case .cannotStartInBackground: "請在鍵盤再按一次「說」"
        case .modelUnavailable: "請先下載離線語音模型"
        case .interrupted: "錄音被中斷"
        case .empty: "沒有辨識到文字"
        case .tooShort: "錄音太短"
        case .containerUnavailable: "共用容器無法使用"
        }
    }
}

// MARK: - Qwen3-ASR 0.6B On-Demand Download Card

private struct Qwen3ASRModelCardSection: View {
    @ObservedObject var manager: IOSQwen3ASRModelManager
    var developerMode = false

    var body: some View {
        Section("本地語音輸入（選配）") {
            Text("離線語音模型").font(.subheadline.weight(.semibold))
            switch manager.state {
            case .notInstalled:
                Button {
                    manager.startDownload()
                } label: {
                    Label("下載離線語音模型（約 940 MB，一次性下載）", systemImage: "arrow.down.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("qwen3DownloadButton")

                Text("下載後不連網也能語音打字，不佔 iCloud 備份空間。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if developerMode {
                    Text("Qwen3-ASR 0.6B · Apache-2.0 · 純 CPU · 6 檔 SHA-256")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

            case let .downloading(progress, currentFile, completedBytes, totalBytes):
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("下載中 \(Int((progress * 100).rounded()))%")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Spacer()
                        Text(String(
                            format: "%.1f / %.1f MB",
                            Double(completedBytes) / 1_048_576.0,
                            Double(totalBytes) / 1_048_576.0
                        ))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    ProgressView(value: min(max(progress, 0), 1))
                        .progressViewStyle(.linear)
                    if developerMode {
                        Text("目前檔案：\(currentFile)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.vertical, 2)

                Button(role: .destructive) {
                    manager.cancelDownload()
                } label: {
                    Label("取消", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("qwen3CancelDownloadButton")

            case let .verifying(currentFile):
                HStack(spacing: 10) {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(developerMode ? "正在驗證檔案完整性（SHA-256）" : "正在檢查下載的檔案")
                            .font(.subheadline.weight(.semibold))
                        if developerMode {
                            Text(currentFile)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)

                Button(role: .destructive) {
                    manager.cancelDownload()
                } label: {
                    Label("取消", systemImage: "xmark.circle")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("qwen3CancelDownloadButton")

            case let .ready(totalBytes):
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.green)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(developerMode ? "Qwen3-ASR 0.6B 已就緒（Apache-2.0 · 離線）" : "離線語音模型已就緒")
                            .font(.subheadline.weight(.semibold))
                            .accessibilityIdentifier("qwen3ModelReadyLabel")
                        Text(developerMode
                             ? String(format: "已通過 6 檔 SHA-256 校驗 · 佔用 %.0f MB（不備份至 iCloud）", Double(totalBytes) / 1_048_576.0)
                             : String(format: "佔用 %.0f MB，不佔 iCloud 備份空間", Double(totalBytes) / 1_048_576.0))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)

                Button(role: .destructive) {
                    manager.deleteModel()
                } label: {
                    Label("刪除釋放空間", systemImage: "trash")
                }
                .accessibilityIdentifier("qwen3DeleteButton")

            case let .failed(message):
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Button {
                    manager.startDownload()
                } label: {
                    Label("重新下載離線語音模型（約 940 MB，自動續傳）", systemImage: "arrow.clockwise.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("qwen3DownloadButton")
            }
        }
    }
}

// MARK: - Opt-In Guided Sandbox Coordinate Collector (Strictly inside TaipoApp.swift, ZERO user free text)

/// Anonymous per-tap coordinate statistic exported to `Documents/touch_cov_samples.jsonl`.
/// Contains ONLY numeric coordinates + intended built-in prompt key + thumb zone; ZERO user text.
private struct TouchCovSample: Codable, Equatable, Sendable {
    let intendedKey: String
    let normX: Double
    let normY: Double
    let dxRel: Double
    let dyRel: Double
    let thumbZone: String
}

/// Manages local Documents `touch_cov_samples.jsonl` storage strictly inside the host app.
@MainActor
private final class TouchCovSandboxStore: ObservableObject {
    @Published private(set) var sampleCount: Int = 0
    let fileURL: URL

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        self.fileURL = docs.appendingPathComponent("touch_cov_samples.jsonl")
        self.sampleCount = Self.countLines(at: fileURL)
    }

    func append(_ sample: TouchCovSample) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard var data = try? encoder.encode(sample) else { return }
        data.append(0x0A) // newline

        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
        sampleCount += 1
    }

    func clear() {
        try? FileManager.default.removeItem(at: fileURL)
        sampleCount = 0
    }

    private static func countLines(at url: URL) -> Int {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return 0 }
        return content.split(whereSeparator: \.isNewline).count
    }
}

private struct SandboxKeyStep: Equatable {
    let charIndex: Int
    let displayChar: String
    let key: Character
    let zhuyinSymbol: String
}

private struct SandboxPrompt: Identifiable {
    let id: Int
    let sentence: String
    let syllables: [(char: String, daqian: String)]

    var steps: [SandboxKeyStep] {
        var result: [SandboxKeyStep] = []
        for (charIndex, pair) in syllables.enumerated() {
            for key in pair.daqian {
                let sym = Layout.zhuyinSymbol(for: key) ?? String(key)
                result.append(SandboxKeyStep(
                    charIndex: charIndex,
                    displayChar: pair.char,
                    key: key,
                    zhuyinSymbol: sym
                ))
            }
        }
        return result
    }

    /// 15 clean, neutral, public Taiwan Mandarin Zhuyin practice sentences (Daqian verified against zh.tsv).
    static let catalog: [SandboxPrompt] = [
        SandboxPrompt(id: 1, sentence: "今天天氣真好我們去吃飯", syllables: [
            ("今", "rup"), ("天", "wu0"), ("天", "wu0"), ("氣", "fu4"), ("真", "5p"),
            ("好", "cl3"), ("我", "ji3"), ("們", "ap7"), ("去", "fm4"), ("吃", "t"), ("飯", "z04"),
        ]),
        SandboxPrompt(id: 2, sentence: "請幫我確認這份設計檔案", syllables: [
            ("請", "fu/3"), ("幫", "1;"), ("我", "ji3"), ("確", "fm,4"), ("認", "bp4"),
            ("這", "5k4"), ("份", "zp4"), ("設", "gk4"), ("計", "ru4"), ("檔", "2;3"), ("案", "04"),
        ]),
        SandboxPrompt(id: 3, sentence: "明天早上九點開會討論", syllables: [
            ("明", "au/6"), ("天", "wu0"), ("早", "yl3"), ("上", "g;4"), ("九", "ru.3"),
            ("點", "2u03"), ("開", "d9"), ("會", "cjo4"), ("討", "wl3"), ("論", "xjp4"),
        ]),
        SandboxPrompt(id: 4, sentence: "下午一起去喝咖啡休息", syllables: [
            ("下", "vu84"), ("午", "j3"), ("一", "u"), ("起", "fu3"), ("去", "fm4"),
            ("喝", "ck"), ("咖", "d8"), ("啡", "zo"), ("休", "vu."), ("息", "vu6"),
        ]),
        SandboxPrompt(id: 5, sentence: "這個週末想去海邊走走", syllables: [
            ("這", "5k4"), ("個", "ek7"), ("週", "5."), ("末", "ai4"), ("想", "vu;3"),
            ("去", "fm4"), ("海", "c93"), ("邊", "1u0"), ("走", "y.3"), ("走", "y.3"),
        ]),
        SandboxPrompt(id: 6, sentence: "剛才已經把資料寄出去", syllables: [
            ("剛", "e;"), ("才", "h96"), ("已", "u3"), ("經", "ru/"), ("把", "183"),
            ("資", "y"), ("料", "xul4"), ("寄", "ru4"), ("出", "tj"), ("去", "fm4"),
        ]),
        SandboxPrompt(id: 7, sentence: "記得帶雨傘外面可能下雨", syllables: [
            ("記", "ru4"), ("得", "2k6"), ("帶", "294"), ("雨", "m3"), ("傘", "n03"),
            ("外", "j94"), ("面", "au04"), ("可", "dk3"), ("能", "s/6"), ("下", "vu84"), ("雨", "m3"),
        ]),
        SandboxPrompt(id: 8, sentence: "晚上回家順路買些水果", syllables: [
            ("晚", "j03"), ("上", "g;4"), ("回", "cjo6"), ("家", "ru8"), ("順", "gjp4"),
            ("路", "xj4"), ("買", "a93"), ("些", "vu,"), ("水", "gjo3"), ("果", "eji3"),
        ]),
        SandboxPrompt(id: 9, sentence: "謝謝你幫忙整理這份報告", syllables: [
            ("謝", "vu,4"), ("謝", "vu,4"), ("你", "su3"), ("幫", "1;"), ("忙", "a;6"),
            ("整", "5/3"), ("理", "xu3"), ("這", "5k4"), ("份", "zp4"), ("報", "1l4"), ("告", "el4"),
        ]),
        SandboxPrompt(id: 10, sentence: "手機電量快沒電需要充電", syllables: [
            ("手", "g.3"), ("機", "ru"), ("電", "2u04"), ("量", "xu;4"), ("快", "dj94"),
            ("沒", "ao6"), ("電", "2u04"), ("需", "vm"), ("要", "ul4"), ("充", "tj/"), ("電", "2u04"),
        ]),
        SandboxPrompt(id: 11, sentence: "先休息一下等等再繼續做", syllables: [
            ("先", "vu0"), ("休", "vu."), ("息", "vu6"), ("一", "u"), ("下", "vu84"),
            ("等", "2/3"), ("等", "2/3"), ("再", "y94"), ("繼", "ru4"), ("續", "vm4"), ("做", "yji4"),
        ]),
        SandboxPrompt(id: 12, sentence: "這次旅行拍了很多漂亮照片", syllables: [
            ("這", "5k4"), ("次", "h4"), ("旅", "xm3"), ("行", "vu/6"), ("拍", "q9"),
            ("了", "xk7"), ("很", "cp3"), ("多", "2ji"), ("漂", "qul4"), ("亮", "xu;4"), ("照", "5l4"), ("片", "qu04"),
        ]),
        SandboxPrompt(id: 13, sentence: "捷運站出口往右轉就到了", syllables: [
            ("捷", "ru,6"), ("運", "mp4"), ("站", "504"), ("出", "tj"), ("口", "d.3"),
            ("往", "j;3"), ("右", "u.4"), ("轉", "5j03"), ("就", "ru.4"), ("到", "2l4"), ("了", "xk7"),
        ]),
        SandboxPrompt(id: 14, sentence: "我們先吃午餐再討論細節", syllables: [
            ("我", "ji3"), ("們", "ap7"), ("先", "vu0"), ("吃", "t"), ("午", "j3"),
            ("餐", "h0"), ("再", "y94"), ("討", "wl3"), ("論", "xjp4"), ("細", "vu4"), ("節", "ru,6"),
        ]),
        SandboxPrompt(id: 15, sentence: "週末在家看電影輕鬆一下", syllables: [
            ("週", "5."), ("末", "ai4"), ("在", "y94"), ("家", "ru8"), ("看", "d04"),
            ("電", "2u04"), ("影", "u/3"), ("輕", "fu/"), ("鬆", "nj/"), ("一", "u"), ("下", "vu84"),
        ]),
    ]
}

private struct TouchCalibrationSandboxSheet: View {
    @ObservedObject var store: TouchCovSandboxStore
    @Environment(\.dismiss) private var dismiss

    @State private var isRecording = false
    @State private var promptIndex = 0
    @State private var stepIndex = 0
    @State private var completedSentences = 0
    @State private var lastPressedKey: Character?
    @State private var feedbackText = "點選「開始採樣」後，以平時雙拇指自然姿勢依序敲擊下方鍵盤。"

    private var currentPrompt: SandboxPrompt {
        SandboxPrompt.catalog[promptIndex]
    }

    private var currentSteps: [SandboxKeyStep] {
        currentPrompt.steps
    }

    private var currentStep: SandboxKeyStep? {
        guard stepIndex >= 0 && stepIndex < currentSteps.count else { return nil }
        return currentSteps[stepIndex]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                // Opt-in recording status & controls
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Button {
                            isRecording.toggle()
                            feedbackText = isRecording
                                ? "採樣進行中：請自然敲擊高亮的注音鍵。"
                                : "已暫停採樣（敲擊不會寫入資料）。"
                        } label: {
                            Label(
                                isRecording ? "暫停採樣" : "開始採樣",
                                systemImage: isRecording ? "pause.circle.fill" : "record.circle"
                            )
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(isRecording ? .orange : .accentColor)
                        .accessibilityIdentifier("sandboxRecordToggleButton")

                        if store.sampleCount > 0 {
                            ShareLink(item: store.fileURL) {
                                Label("匯出", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.bordered)

                            Button(role: .destructive) {
                                store.clear()
                                feedbackText = "已清除所有匿名座標樣本。"
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    HStack {
                        Text("已收集：\(store.sampleCount) 筆")
                            .font(.caption.monospacedDigit().weight(.medium))
                        Spacer()
                        Text("已完成句數：\(completedSentences)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Text("零聊天隱私：只寫入 (intendedKey, normX, normY, dxRel, dyRel, thumbZone)，不存任何打字文字。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                // Guided public Taiwan Zhuyin prompt card
                VStack(spacing: 10) {
                    HStack {
                        Button {
                            movePrompt(by: -1)
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Spacer()
                        Text("公開練習句 \(promptIndex + 1) / \(SandboxPrompt.catalog.count)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()

                        Button {
                            movePrompt(by: 1)
                        } label: {
                            Image(systemName: "chevron.right")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    // Sentence progress highlight
                    HStack(spacing: 2) {
                        let activeCharIndex = currentStep?.charIndex ?? currentPrompt.syllables.count
                        ForEach(Array(currentPrompt.syllables.enumerated()), id: \.offset) { idx, pair in
                            Text(pair.char)
                                .font(.title2.weight(idx == activeCharIndex ? .bold : .medium))
                                .foregroundStyle(
                                    idx < activeCharIndex ? Color.accentColor
                                        : (idx == activeCharIndex ? Color.primary : Color.secondary)
                                )
                                .underline(idx == activeCharIndex, color: .accentColor)
                        }
                    }

                    if let step = currentStep {
                        HStack(spacing: 8) {
                            Text("目標字「\(step.displayChar)」")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            Text(step.zhuyinSymbol)
                                .font(.title3.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                                .foregroundStyle(Color.accentColor)
                            Text("(\(String(step.key).uppercased()))")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(stepIndex + 1)/\(currentSteps.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(feedbackText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal)

                Spacer(minLength: 4)

                // Exact Gboard Taiwan Daqian 41-key touch-capture pad matching TaipoKeyboard proportions
                SandboxDaqianKeyboardPad(
                    targetKey: isRecording ? currentStep?.key : nil,
                    pressedKey: lastPressedKey,
                    onTapPoint: handleSandboxTap(x:y:gridWidth:gridHeight:keys:),
                    onBackspace: handleSandboxBackspace,
                    onSpace: {
                        // Polite no-op so natural Tone-1 Spacebar muscle memory never breaks rhythm.
                    }
                )
            }
            .padding(.top, 8)
            .navigationTitle("手滑座標採樣沙盒")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func movePrompt(by delta: Int) {
        let total = SandboxPrompt.catalog.count
        promptIndex = (promptIndex + delta + total) % total
        stepIndex = 0
    }

    private func handleSandboxBackspace() {
        if stepIndex > 0 {
            stepIndex -= 1
            feedbackText = "已退回上一鍵，請重新敲擊。"
        }
    }

    private func handleSandboxTap(
        x: Double,
        y: Double,
        gridWidth: Double,
        gridHeight: Double,
        keys: [KeyGeometry]
    ) {
        if let nearest = keys.first(where: { $0.frame.contains(x: x, y: y) })
            ?? keys.min(by: { $0.frame.squaredDistanceToEdge(x: x, y: y) < $1.frame.squaredDistanceToEdge(x: x, y: y) }) {
            lastPressedKey = nearest.char
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.09) {
                if lastPressedKey == nearest.char {
                    lastPressedKey = nil
                }
            }
        }

        guard isRecording else {
            feedbackText = "請先點「開始採樣」才開始記錄匿名座標。"
            return
        }
        guard let step = currentStep,
              let targetGeo = keys.first(where: { $0.char == step.key }),
              gridWidth > 0, gridHeight > 0 else {
            return
        }

        let dxRel = (x - targetGeo.frame.midX) / targetGeo.frame.width
        let dyRel = (y - targetGeo.frame.midY) / targetGeo.frame.height
        guard abs(dxRel) <= 1.5 && abs(dyRel) <= 1.5 else {
            feedbackText = "偏離目標鍵「\(step.zhuyinSymbol)」過遠，已略過，請再點一次。"
            return
        }

        func round4(_ v: Double) -> Double { (v * 10_000.0).rounded() / 10_000.0 }
        let zone = TouchOffsetCalibrator.zone(forX: x, keyboardWidth: gridWidth)
        let sample = TouchCovSample(
            intendedKey: String(step.key),
            normX: round4(x / gridWidth),
            normY: round4(y / gridHeight),
            dxRel: round4(dxRel),
            dyRel: round4(dyRel),
            thumbZone: zone.rawValue
        )
        store.append(sample)

        let dxPct = Int((dxRel * 100.0).rounded())
        let dyPct = Int((dyRel * 100.0).rounded())
        let dxStr = dxPct > 0 ? "+\(dxPct)%" : "\(dxPct)%"
        let dyStr = dyPct > 0 ? "+\(dyPct)%" : "\(dyPct)%"
        feedbackText = "已記錄（\(zone.rawValue)）：dx \(dxStr), dy \(dyStr)"

        if stepIndex + 1 < currentSteps.count {
            stepIndex += 1
        } else {
            completedSentences += 1
            promptIndex = (promptIndex + 1) % SandboxPrompt.catalog.count
            stepIndex = 0
            feedbackText = "完成一句！已自動切換到下一句（dx \(dxStr), dy \(dyStr)）。"
        }
    }
}

/// Embedded Gboard Taiwan Daqian 4-row touch-capture keyboard strictly for the opt-in sandbox sheet.
private struct SandboxDaqianKeyboardPad: View {
    let targetKey: Character?
    let pressedKey: Character?
    let onTapPoint: (Double, Double, Double, Double, [KeyGeometry]) -> Void
    let onBackspace: () -> Void
    let onSpace: () -> Void

    private let keySpacing = GboardKeyboardMetrics.keySpacing
    private let rowSpacing = GboardKeyboardMetrics.rowSpacing
    private let keyHeight = GboardKeyboardMetrics.keyHeight
    private let fourRowHeight = GboardKeyboardMetrics.fourRowGridHeight

    var body: some View {
        GeometryReader { geo in
            let usableWidth = GboardKeyboardMetrics.usableWidth(forKeyboardWidth: geo.size.width)
            let unitWidth = GboardKeyboardMetrics.unitKeyWidth(forKeyboardWidth: geo.size.width)
            let pitch = GboardKeyboardMetrics.columnPitch(forKeyboardWidth: geo.size.width)
            let keys = GboardKeyboardMetrics.zhuyinKeyGeometries(forKeyboardWidth: geo.size.width)
            let backspaceFrame = GboardKeyboardMetrics.backspaceFrame(forKeyboardWidth: geo.size.width)

            VStack(spacing: rowSpacing) {
                VStack(spacing: rowSpacing) {
                    keyRow(KeyboardLayout.rows[0], unitWidth: unitWidth)

                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row2LeadingPitchFraction)
                        keyRow(KeyboardLayout.rows[1], unitWidth: unitWidth)
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row2TrailingPitchFraction)
                    }

                    HStack(spacing: 0) {
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row3LeadingPitchFraction)
                        keyRow(KeyboardLayout.rows[2], unitWidth: unitWidth)
                        Spacer(minLength: 0).frame(width: pitch * GboardKeyboardMetrics.row3TrailingPitchFraction)
                    }

                    HStack(spacing: keySpacing) {
                        ForEach(KeyboardLayout.rows[3], id: \.self) { ch in
                            keyCap(ch, unitWidth: unitWidth)
                        }
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color(.systemGray4))
                            .frame(width: unitWidth, height: keyHeight)
                            .overlay {
                                Image(systemName: "delete.left")
                                    .font(.system(size: 14, weight: .medium))
                            }
                    }
                }
                .allowsHitTesting(false)
                .frame(width: usableWidth, height: fourRowHeight, alignment: .topLeading)
                .overlay {
                    SandboxMultiTouchCaptureView(
                        backspaceFrame: backspaceFrame,
                        onTapPoint: { x, y in
                            onTapPoint(x, y, Double(usableWidth), Double(fourRowHeight), keys)
                        },
                        onBackspace: onBackspace
                    )
                    .frame(width: usableWidth, height: fourRowHeight)
                }

                // Compact Row 5 spacebar for natural Tone-1 typing rhythm
                Button(action: onSpace) {
                    Text("空白（一聲可略過）")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: keyHeight)
                        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, GboardKeyboardMetrics.horizontalPadding)
            .padding(.top, GboardKeyboardMetrics.topPadding)
            .padding(.bottom, GboardKeyboardMetrics.bottomPadding)
        }
        .frame(height: GboardKeyboardMetrics.height - GboardKeyboardMetrics.candidateBarHeight)
        .background(Color(.secondarySystemBackground))
    }

    private func keyRow(_ chars: [Character], unitWidth: CGFloat) -> some View {
        HStack(spacing: keySpacing) {
            ForEach(chars, id: \.self) { ch in
                keyCap(ch, unitWidth: unitWidth)
            }
        }
    }

    private func keyCap(_ ch: Character, unitWidth: CGFloat) -> some View {
        let isTarget = targetKey == ch
        let isPressed = pressedKey == ch
        let zh = Layout.zhuyinSymbol(for: ch) ?? String(ch)
        return RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(
                isPressed ? Color(.systemGray3)
                    : (isTarget ? Color.accentColor.opacity(0.22) : Color(.systemBackground))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isTarget ? Color.accentColor : Color.clear, lineWidth: 1.5)
            }
            .overlay {
                Text(zh)
                    .font(.system(size: 16, weight: isTarget ? .bold : .medium))
                    .foregroundStyle(isTarget ? Color.accentColor : Color.primary)
            }
            .frame(width: unitWidth, height: keyHeight)
    }
}

private struct SandboxMultiTouchCaptureView: UIViewRepresentable {
    let backspaceFrame: PanelRect
    let onTapPoint: (Double, Double) -> Void
    let onBackspace: () -> Void

    func makeUIView(context: Context) -> SandboxTouchCaptureUIView {
        let view = SandboxTouchCaptureUIView()
        view.backspaceFrame = backspaceFrame
        view.onTapPoint = onTapPoint
        view.onBackspace = onBackspace
        return view
    }

    func updateUIView(_ uiView: SandboxTouchCaptureUIView, context: Context) {
        uiView.backspaceFrame = backspaceFrame
        uiView.onTapPoint = onTapPoint
        uiView.onBackspace = onBackspace
    }
}

private final class SandboxTouchCaptureUIView: UIView {
    var backspaceFrame = PanelRect(x: 0, y: 0, width: 0, height: 0)
    var onTapPoint: ((Double, Double) -> Void)?
    var onBackspace: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = true
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        let ordered = touches.sorted { $0.timestamp < $1.timestamp }
        for touch in ordered {
            let pt = touch.location(in: self)
            let x = Double(pt.x)
            let y = Double(pt.y)
            if backspaceFrame.width > 0 && x >= backspaceFrame.minX && y >= backspaceFrame.minY {
                onBackspace?()
            } else {
                onTapPoint?(x, y)
            }
        }
    }
}
