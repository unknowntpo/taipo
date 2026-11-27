import AVFoundation
import SwiftUI
import TaipoIME
import TaipoOpenCC
import TaipoVoiceIPC
import UIKit

// Spec 037: the containing app. It records and recognizes (Behavior 5), returns to the target app
// (Behavior 11), keeps an S2 session when the switch is on (Behavior 7), and shows status codes only.

enum AppGroup {
    static let id = "group.com.unknowntpo.taipo.ios"
    static var defaults: UserDefaults { UserDefaults(suiteName: id) ?? .standard }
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
    /// IV29: the last 10 status lines (codes, session IDs, numbers), never text.
    @Published private(set) var debugLines: [String] = []
    @Published private(set) var footprint: Double = 0
    @Published var returnChoice: ReturnChoice { didSet { settings.returnChoice = returnChoice } }
    @Published var s2Enabled: Bool {
        didSet {
            settings.s2Enabled = s2Enabled
            controller.s2SwitchChanged(enabled: s2Enabled)  // OD19
            sync()
        }
    }

    let settings = VoiceSettings(defaults: AppGroup.defaults)
    private let notifier = DarwinNotifier()
    private let transcriber = SenseVoiceTranscriber()
    private var controller: VoiceSessionController!
    private var timer: Timer?

    init() {
        returnChoice = settings.returnChoice
        s2Enabled = settings.s2Enabled
        #if TAIPO_UITEST
        let recorder: VoiceAudioRecorder = CorpusRecorder()
        let resolver: ReturnTargetResolver = TestHostReturnTargetResolver()
        let requestMicrophone: (@escaping (Bool) -> Void) -> Void = { $0(true) }
        #else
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
        controller = VoiceSessionController(environment: VoiceAppEnvironment(
            store: AppGroup.store, recorder: recorder, transcriber: transcriber, postProcess: postProcess,
            now: { Date().timeIntervalSince1970 }, notifier: notifier, resolver: resolver,
            open: { url, done in UIApplication.shared.open(url, options: [:]) { done($0) } },
            s2Enabled: { settings.s2Enabled }, requestMicrophone: requestMicrophone,
            log: { [weak self] line in self?.record(line) },
            unloadModel: { [transcriber] in transcriber.unload() },
            isForeground: { UIApplication.shared.applicationState != .background },
            beginBackgroundTask: BackgroundTask.begin))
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
    func endSession() { controller.endS2Session(); sync() }

    func enteredBackground() {
        if !controller.s2Active && controller.recordingSession == nil { transcriber.unload() }
    }

    /// Re-reads the controller after any event; recognition completes asynchronously.
    func sync() {
        code = controller.lastCode
        returnStatus = controller.returnStatus
        isRecording = controller.recordingSession != nil
        s2Active = controller.s2Active
        footprint = physFootprintMB()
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
    @State private var draft = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("語音") {
                    Text(statusText).accessibilityIdentifier("voiceStatus")
                    if model.isRecording {
                        Button("停止") { model.stop() }
                            .font(.title2.bold())
                            .accessibilityIdentifier("stopButton")
                    }
                    if model.returnStatus == .manualReturn {
                        Text("請點左上角返回").foregroundStyle(.orange).accessibilityIdentifier("manualReturn")
                    }
                    if model.s2Active {
                        Button("結束錄音段落") { model.endSession() }.accessibilityIdentifier("endSession")
                    }
                }
                Section("說完後回到") {
                    Picker("目標 App", selection: $model.returnChoice) {
                        ForEach(ReturnChoice.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text("在其他 App 用語音時，選「不自動返回」，或按左上角「◀」返回。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("錄音段落（S2，測試中）") {
                    Toggle("返回後繼續錄音段落", isOn: $model.s2Enabled).accessibilityIdentifier("s2Toggle")
                    Text("預設關閉。打開後麥克風在背景保持最多 10 分鐘。").font(.footnote).foregroundStyle(.secondary)
                }
                Section("啟用 Taipo 鍵盤") {
                    Label("設定 → 一般 → 鍵盤 → 鍵盤 → 新增鍵盤… → Taipo", systemImage: "1.circle")
                    Label("語音要開「允許完整取用」。打字不需要。", systemImage: "2.circle")
                    Text("完整取用只用來開啟 Taipo 錄音，並把辨識結果交回鍵盤。不連網，不上傳。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("試打") {
                    TextField("例如 ji3、hrllo", text: $draft).accessibilityIdentifier("tryField")
                }
                #if TAIPO_UITEST
                TestSupportSection()
                #endif
                Section("除錯（只有狀態代碼與數字）") {
                    Text(String(format: "phys_footprint %.1f MB", model.footprint)).font(.caption.monospaced())
                    ForEach(Array(model.debugLines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced())
                    }
                }
            }
            .navigationTitle("Taipo")
        }
    }

    private var statusText: String {
        switch model.code {
        case .idle: "閒置"
        case .recording: "錄音中"
        case .recognizing: "辨識中"
        case .ready: "完成"
        case .micDenied: "麥克風權限被拒：設定 → Taipo → 麥克風"
        case .cannotStartInBackground: "請在鍵盤再按一次「說」"
        case .modelUnavailable: "語音模型無法載入"
        case .interrupted: "錄音被中斷"
        case .empty: "沒有辨識到文字"
        case .tooShort: "錄音太短"
        case .containerUnavailable: "共用容器無法使用"
        }
    }
}
