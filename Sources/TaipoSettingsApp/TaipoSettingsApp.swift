import SwiftUI
import TaipoCore
import TaipoIME
import TaipoKey2Text

/// "Taipo" (~/Applications): desktop settings and live inspector.
@main
struct TaipoSettingsApp: App {
    /// Owned by the app so the live inspector receives events even before its tab is opened.
    @StateObject private var inspector = InspectorModel()

    var body: some Scene {
        WindowGroup("Taipo") {
            TabView {
                SettingsView().tabItem { Label("設定", systemImage: "gearshape") }
                InspectorView(model: inspector).tabItem { Label("即時檢視", systemImage: "waveform.path.ecg") }
            }
            .frame(minWidth: 760, minHeight: 600)
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    /// Spec 043 Behavior 12: CoreML Key2Text whole-sentence mode vs rule-engine fallback.
    @Published var key2text = Key2TextSettings.isEnabled() {
        didSet { Key2TextSettings.setEnabled(key2text) }
    }
    /// Spec 044 Behavior 1.
    @Published var typingTrace = TypingTraceSettings.isEnabled() {
        didSet { TypingTraceSettings.setEnabled(typingTrace) }
    }
    /// Spec 043 Behavior 12: the model files missing from the model folder.
    var key2textMissing: [String] { Key2TextModelFiles.missing(in: Key2TextModelFiles.defaultDirectory()) }
    @Published var learning = LearningSettings.isEnabled() {
        didSet { LearningSettings.setEnabled(learning) }
    }
    /// Spec 040 Behavior 5–7.
    @Published var punctuationHalfWidth = PunctuationSettings.current().halfWidth {
        didSet { PunctuationSettings.setHalfWidth(punctuationHalfWidth) }
    }
    @Published var punctuationHalfWidthAfterASCII = PunctuationSettings.current().halfWidthAfterASCII {
        didSet { PunctuationSettings.setHalfWidthAfterASCII(punctuationHalfWidthAfterASCII) }
    }
    @Published var learnedCount = UserDictionaryStore.entryCount()
    @Published var clearMessage = ""

    var key2textStatus: String {
        key2textMissing.isEmpty ? "已就緒" : "缺少 \(key2textMissing.joined(separator: "、"))"
    }

    var activeTypingSummary: String {
        Key2TextSettings.activeTypingSummary(enabled: key2text, missing: key2textMissing)
    }

    /// Spec 010: move user.json to the Trash and tell the input method to forget it.
    func clearLearning() {
        do {
            try UserDictionaryStore.clear()
            clearMessage = "已清除（檔案已移到垃圾桶）"
        } catch {
            clearMessage = "清除失敗：\(error.localizedDescription)"
        }
        learnedCount = UserDictionaryStore.entryCount()
    }
}

struct SettingsView: View {
    @StateObject private var model = SettingsModel()
    @StateObject private var voice = VoiceModel()
    @State private var confirmingClear = false

    var body: some View {
        Form {
            Section("目前生效引擎") {
                LabeledContent("打字", value: model.activeTypingSummary)
                LabeledContent("語音", value: voice.activeSummary)
            }
            Section("打字輸入（本機執行）") {
                Picker("打字引擎", selection: $model.key2text) {
                    Text("Key2Text 整句模式（CoreML）").tag(true)
                    Text("規則引擎（詞庫解碼）").tag(false)
                }
                if model.key2text {
                    LabeledContent("模型狀態", value: model.key2textStatus)
                    Text("模型路徑：~/Library/Application Support/Taipo/models/key2text-int4/。空白保留在組字區內，停頓 150 ms 或按 Enter／標點時由獨立子程序整句轉換；失敗或逾時自動退回規則引擎。換權重後切回規則引擎再切回即生效。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("使用本機詞庫與大千注音規則解碼，不啟動 Key2Text 模型子程序。切換立即生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VoiceSection(model: voice)
            Section("打字紀錄（實驗，只存在這台電腦）") {
                Toggle("記錄按鍵位置、時間、候選與送出的文字", isOn: $model.typingTrace)
                Text("紀錄可以還原你打的每一個字，所以預設關閉。檔案在 ~/Library/Application Support/Taipo/traces/，不會上傳。密碼欄位不記錄，語音不記錄。打到有問題的句子時按 Control+Option+F 標記它。要刪除紀錄，請刪除這個資料夾。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("學習") {
                Toggle("記住我的選擇", isOn: $model.learning)
                Text("開啟時，選了不是第一名的字，下次同樣的按鍵會優先排它，並存到 ~/Library/Application Support/Taipo/user.json。關閉後完全不記錄、不寫檔。切換立即生效。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    LabeledContent("目前紀錄", value: "\(model.learnedCount) 筆")
                    Button("清除學習紀錄…", role: .destructive) { confirmingClear = true }
                        .disabled(model.learnedCount == 0)
                }
                if !model.clearMessage.isEmpty {
                    Text(model.clearMessage).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("標點") {
                Toggle("中文模式標點用半形", isOn: $model.punctuationHalfWidth)
                Toggle("英文或數字後的標點用半形", isOn: $model.punctuationHalfWidthAfterASCII)
                    .disabled(model.punctuationHalfWidth)
                Text("中文模式下 Shift+, 打出「，」、Shift+. 打出「。」，[ ] 打出「」。開啟英數後半形時，緊接在英文字母或數字後面的標點用半形（例：all,）；App 不提供游標前的文字時用全形。英文模式不受影響。切換立即生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .confirmationDialog("清除 \(model.learnedCount) 筆學習紀錄？", isPresented: $confirmingClear) {
            Button("清除", role: .destructive) { model.clearLearning() }
        } message: {
            Text("user.json 會移到垃圾桶，需要時可以從垃圾桶復原。輸入法立即回到沒學過的排序。")
        }
        .onAppear {
            model.learnedCount = UserDictionaryStore.entryCount()
            voice.refreshAvailability()
        }
        .formStyle(.grouped)
        .padding()
    }
}
