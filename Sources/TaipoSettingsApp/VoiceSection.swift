import CryptoKit
import Foundation
import SwiftUI
import TaipoIME

/// Spec 012 / Spec 030 / Spec 034: unified voice settings model with a single engine selector.
/// Preserves the underlying `VoiceSettings` defaults so existing IME routing and Z*/QW* contracts stay intact.
@MainActor
final class VoiceModel: ObservableObject {
    @Published var enabled = VoiceSettings.isEnabled() {
        didSet { VoiceSettings.setEnabled(enabled) }
    }
    @Published var selectedEngine = VoiceSettings.selectedEngine() {
        didSet {
            VoiceSettings.selectEngine(selectedEngine)
            refreshAvailability()
        }
    }
    @Published var outputScript = VoiceSettings.outputScript() {
        didSet { VoiceSettings.setOutputScript(outputScript) }
    }
    /// Spec 045 (OD1=A, OD3=A): local personal hotwords for Qwen3-ASR `context`.
    @Published var hotwordsRaw: String
    @Published var hotwordsMessage = ""
    private var savedHotwordsRaw: String
    @Published var installed = VoiceSettings.isModelInstalled()
    @Published var senseVoiceMissing = VoiceSettings.missingSenseVoiceComponents()
    @Published var qwenReadiness = VoiceSettings.qwenModelReadiness()
    @Published var qwen1p7BReadiness = VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B)
    @Published var progress: Double?
    @Published var message = ""

    private var task: URLSessionDownloadTask?
    private var observation: NSKeyValueObservation?

    init() {
        let initial = VoiceHotwordsStore.loadRaw()
        self.hotwordsRaw = initial
        self.savedHotwordsRaw = initial
    }

    var hotwordsFormatted: VoiceHotwords.Formatted {
        VoiceHotwords.format(hotwordsRaw)
    }

    var hotwordsStatus: String {
        VoiceHotwordsStore.summaryText(for: hotwordsFormatted)
    }

    var hotwordsDirty: Bool {
        hotwordsRaw != savedHotwordsRaw
    }

    func saveHotwords() {
        do {
            try VoiceHotwordsStore.save(raw: hotwordsRaw)
            savedHotwordsRaw = hotwordsRaw
            let count = hotwordsFormatted.terms.count
            hotwordsMessage = count == 0 ? "已清除熱詞" : "已套用（\(count) 個詞）"
        } catch {
            hotwordsMessage = "儲存失敗：\(VoicePrivacyLog.redactHomePath(error.localizedDescription))"
        }
    }

    var status: String {
        if let progress { return String(format: "下載中 %.0f%%", progress * 100) }
        return installed ? "Breeze-ASR-25 q5_0（已安裝）" : "未安裝"
    }

    var senseVoiceStatus: String {
        if senseVoiceMissing.isEmpty {
            return "已就緒（按需載入、閒置 120 秒卸載）"
        }
        return "缺少：\(senseVoiceMissing.joined(separator: "、"))"
    }

    var qwenStatus: String { VoiceSettings.qwenStatusText(qwenReadiness) }
    var qwen1p7BStatus: String { VoiceSettings.qwenStatusText(qwen1p7BReadiness) }
    var activeQwenStatus: String {
        VoiceSettings.qwenStatusText(for: selectedEngine, readiness06B: qwenReadiness, readiness1p7B: qwen1p7BReadiness)
    }

    /// Spec 050 Behavior 9: the default view shows only the flagship Qwen3-ASR 1.7B. Turning voice on
    /// there moves a user still on the default Breeze engine (not downloaded) to 1.7B; an engine
    /// picked in Developer Mode is kept.
    func setEnabledFromDefaultView(_ on: Bool) {
        if on && selectedEngine == .breeze && !installed { selectedEngine = .qwen3ASR1p7B }
        enabled = on
    }

    /// Human status for the default view.
    var flagshipStatus: String {
        if selectedEngine == .breeze && !installed { return "尚未安裝本地語音模型" }
        guard selectedEngine == .qwen3ASR1p7B else { return "使用開發者模式選擇的引擎" }
        if case .ready = qwen1p7BReadiness { return "已就緒" }
        return "尚未安裝本地語音模型"
    }

    /// Concise one-line summary shown in the Developer Mode "目前生效引擎" overview.
    var activeSummary: String {
        VoiceSettings.activeEngineSummary(
            enabled: enabled,
            engine: selectedEngine,
            breezeInstalled: installed,
            senseVoiceMissing: senseVoiceMissing,
            qwenReadiness: qwenReadiness,
            qwen1p7BReadiness: qwen1p7BReadiness
        )
    }

    func refreshAvailability() {
        installed = VoiceSettings.isModelInstalled()
        senseVoiceMissing = VoiceSettings.missingSenseVoiceComponents()
        qwenReadiness = VoiceSettings.qwenModelReadiness()
        qwen1p7BReadiness = VoiceSettings.qwenModelReadiness(for: .qwen3ASR1p7B)
        if !hotwordsDirty {
            let reloaded = VoiceHotwordsStore.loadRaw()
            hotwordsRaw = reloaded
            savedHotwordsRaw = reloaded
        }
    }

    /// Downloads to a temporary name, checks size and SHA-256, then moves it into place.
    func download() {
        guard task == nil else { return }
        progress = 0
        message = ""
        let task = URLSession.shared.downloadTask(with: VoiceSettings.modelDownloadURL) { location, response, error in
            // The temporary file is deleted when this handler returns, so verify and move it here.
            let result = Result { try Self.install(location: location, response: response, error: error) }
            Task { @MainActor in self.finish(result) }
        }
        observation = task.progress.observe(\.fractionCompleted) { progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor in if self.task != nil { self.progress = fraction } }
        }
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
    }

    private func finish(_ result: Result<Void, Error>) {
        task = nil
        observation = nil
        progress = nil
        installed = VoiceSettings.isModelInstalled()
        switch result {
        case .success:
            message = "下載完成"
            VoiceSettings.setEnabled(enabled)  // tells the input method to load the model if the switch is on
        case let .failure(error):
            message = "下載失敗：\(error.localizedDescription)"
        }
    }

    struct DownloadError: LocalizedError {
        let errorDescription: String?
    }

    nonisolated static func install(location: URL?, response: URLResponse?, error: Error?) throws {
        if let error { throw error }
        guard let location, (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw DownloadError(errorDescription: "伺服器回應 \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        let size = (try FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value
        guard size == VoiceSettings.modelBytes else {
            throw DownloadError(errorDescription: "檔案大小不符（\(size ?? 0) bytes）")
        }
        guard try sha256(location) == VoiceSettings.modelSHA256 else {
            throw DownloadError(errorDescription: "SHA-256 不符")
        }
        let dir = VoiceSettings.modelDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let partial = dir.appendingPathComponent(VoiceSettings.modelFileName + ".part")
        try? FileManager.default.removeItem(at: partial)
        try FileManager.default.moveItem(at: location, to: partial)
        if FileManager.default.fileExists(atPath: VoiceSettings.modelURL.path) {
            _ = try FileManager.default.replaceItemAt(VoiceSettings.modelURL, withItemAt: partial)
        } else {
            try FileManager.default.moveItem(at: partial, to: VoiceSettings.modelURL)
        }
    }

    nonisolated static func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct VoiceSection: View {
    @ObservedObject var model: VoiceModel
    var developerMode = false

    var body: some View {
        Section("本地語音輸入（選配）") {
            Toggle("按住右 Shift 說話，放開後自動轉文字", isOn: Binding(
                get: { model.enabled },
                set: { model.setEnabledFromDefaultView($0) }))
            if model.enabled {
                LabeledContent("語音模型", value: model.flagshipStatus)
                Picker("輸出文字", selection: $model.outputScript) {
                    ForEach(VoiceOutputScript.allCases, id: \.self) { script in
                        Text(script == .traditionalTW ? "繁體中文（台灣）" : "簡體中文").tag(script)
                    }
                }
                if model.selectedEngine == .qwen3ASR1p7B {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("個人熱詞（專有名詞、人名、同音字）")
                            Spacer()
                            Button("套用熱詞") { model.saveHotwords() }
                                .disabled(!model.hotwordsDirty)
                        }
                        TextEditor(text: $model.hotwordsRaw)
                            .font(.body.monospaced())
                            .frame(minHeight: 72, maxHeight: 120)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
                        Text("每行一個詞（或用逗號分隔），讓辨識更準確；只存在這台 Mac，不寫入紀錄、不上傳。\(model.hotwordsStatus)。")
                            .font(.caption).foregroundStyle(.secondary)
                        if !model.hotwordsMessage.isEmpty {
                            Text(model.hotwordsMessage).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Text("完全在你的 Mac 執行，錄音只留在記憶體，不存檔也不上傳。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { model.refreshAvailability() }
    }
}

/// Spec 050 Behavior 9: every engine, status and model path, shown only in Developer Mode.
struct VoiceDeveloperSection: View {
    @ObservedObject var model: VoiceModel

    var body: some View {
        Section("開發者：語音引擎") {
            Picker("語音引擎", selection: $model.selectedEngine) {
                Text("Qwen3-ASR-1.7B（MLX 4-bit，支援個人熱詞）").tag(VoiceEngine.qwen3ASR1p7B)
                Text("Qwen3-ASR-0.6B（MLX 4-bit，輕量）").tag(VoiceEngine.qwen3ASR)
                Text("SenseVoice-Small int8").tag(VoiceEngine.senseVoice)
                Text("Breeze-ASR-25 q5_0").tag(VoiceEngine.breeze)
            }
            .disabled(!model.enabled)

            switch model.selectedEngine {
            case .qwen3ASR, .qwen3ASR1p7B:
                let is1p7B = model.selectedEngine == .qwen3ASR1p7B
                LabeledContent("模型狀態", value: model.activeQwenStatus)
                Picker("輸出字體", selection: $model.outputScript) {
                    ForEach(VoiceOutputScript.allCases, id: \.self) { script in
                        Text(script.displayName).tag(script)
                    }
                }
                .disabled(!model.enabled)
                Text(is1p7B
                    ? "熱詞提示詞：已啟用（Qwen3-ASR-1.7B 支援 context 熱詞注入）。"
                    : "熱詞提示詞：0.6B 已停用（避免小模型回吐整串提示詞；切換至 Qwen3-ASR-1.7B 即自動生效）。")
                    .font(.caption).foregroundStyle(is1p7B ? Color.secondary : Color.orange)
                Text("熱詞檔：~/Library/Application Support/Taipo/\(VoiceHotwords.fileName)")
                    .font(.caption).foregroundStyle(.secondary)
                if is1p7B {
                    Text("模型路徑：~/Library/Application Support/Taipo/models/\(VoiceSettings.qwen1p7BModelDirName)/（約 1.3 GB，獨立子程序按需啟動、閒置 120 秒自動結束以釋放記憶體；冷啟動期間會顯示「Qwen 載入中…」）。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("模型路徑：~/Library/Application Support/Taipo/models/\(VoiceSettings.qwenModelDirName)/（約 0.7 GB，獨立子程序按需啟動、閒置 120 秒自動結束以釋放記憶體；冷啟動期間會顯示「Qwen 載入中…」）。")
                        .font(.caption).foregroundStyle(.secondary)
                }

            case .senseVoice:
                LabeledContent("模型狀態", value: model.senseVoiceStatus)
                Picker("輸出字體", selection: $model.outputScript) {
                    ForEach(VoiceOutputScript.allCases, id: \.self) { script in
                        Text(script.displayName).tag(script)
                    }
                }
                .disabled(!model.enabled)
                Text("模型路徑：~/Library/Application Support/Taipo/models/\(VoiceSettings.senseVoiceModelDirName)/ 與 runtimes/\(VoiceSettings.sherpaRuntimeDirName)/（獨立子程序按需啟動、閒置 120 秒自動結束）。")
                    .font(.caption).foregroundStyle(.secondary)

            case .breeze:
                HStack {
                    LabeledContent("模型狀態", value: model.status)
                    if model.progress == nil {
                        Button(model.installed ? "重新下載模型" : "下載模型") { model.download() }
                    }
                }
                Text("模型約 1.1 GB，存到 ~/Library/Application Support/Taipo/models/。錄音只留在記憶體，不存檔。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let progress = model.progress {
                HStack {
                    ProgressView(value: progress)
                    Button("取消下載") { model.cancel() }
                }
            }
            if !model.message.isEmpty { Text(model.message).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
