import AppKit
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
    /// Spec 050 (OD-2=A): warm-only Qwen3-ASR 1.7B `log P` Beam=4 candidate reranking (default ON).
    @Published var key2textQwenRerank = Key2TextRerankSettings.isEnabled() {
        didSet { Key2TextRerankSettings.setEnabled(key2textQwenRerank) }
    }
    /// Optional Vim navigation while editing a segment (`cursor != nil`): h/l segment, j/k candidate.
    @Published var vimEditNavigation = ReviewSettings.isVimEditNavigationEnabled() {
        didSet { ReviewSettings.setVimEditNavigation(vimEditNavigation) }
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
    @Published var autoCount = UserDictionaryStore.autoEntryCount()
    @Published var entries: [PersonalEntry] = UserDictionaryStore.listEntries()
    @Published var tombstones: [PersonalTombstone] = UserDictionaryStore.listTombstones()
    @Published var clearMessage = ""
    private nonisolated(unsafe) var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init() {
        let distributed = DistributedNotificationCenter.default()
        for name in [
            UserDictionaryStore.updatedNotification,
            UserDictionaryStore.synced,
            UserDictionaryStore.cleared,
        ] {
            let token = distributed.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshPersonalMemory()
                }
            }
            observers.append((distributed, token))
        }
        let appCenter = NotificationCenter.default
        let activeToken = appCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPersonalMemory()
            }
        }
        observers.append((appCenter, activeToken))
    }

    deinit {
        for (center, token) in observers {
            center.removeObserver(token)
        }
    }

    var key2textStatus: String {
        key2textMissing.isEmpty ? "已就緒" : "缺少 \(key2textMissing.joined(separator: "、"))"
    }

    var activeTypingSummary: String {
        Key2TextSettings.activeTypingSummary(enabled: key2text, missing: key2textMissing)
    }

    var manualCount: Int {
        entries.filter { $0.origin == .manual }.count
    }

    func refreshPersonalMemory() {
        entries = UserDictionaryStore.listEntries()
        tombstones = UserDictionaryStore.listTombstones()
        learnedCount = UserDictionaryStore.entryCount()
        autoCount = UserDictionaryStore.autoEntryCount()
    }

    /// Spec 010 / Spec 048 OD-3: clear all auto-learned entries while preserving manual entries and tombstones.
    func clearLearning() {
        do {
            let hadPreserved = !tombstones.isEmpty || manualCount > 0
            try UserDictionaryStore.clear()
            clearMessage = hadPreserved
                ? "已清除自動學習紀錄（已保留手動詞條與不再學習清單）"
                : "已清除（檔案已移到垃圾桶）"
        } catch {
            clearMessage = "清除失敗：\(error.localizedDescription)"
        }
        refreshPersonalMemory()
    }

    /// Spec 048 OD-3 secondary action: reset everything including manual entries and tombstones.
    func resetAllLearning() {
        do {
            try UserDictionaryStore.resetAll()
            clearMessage = "已全部重置（檔案已移到垃圾桶）"
        } catch {
            clearMessage = "重置失敗：\(error.localizedDescription)"
        }
        refreshPersonalMemory()
    }

    /// Spec 048 SL5: forget one entry, optionally adding a "never learn" tombstone.
    func forget(_ entry: PersonalEntry, addTombstone: Bool) {
        do {
            let removed = try UserDictionaryStore.forget(entryID: entry.id, addTombstone: addTombstone)
            if removed {
                clearMessage = addTombstone ? "已遺忘並加入不再學習清單" : "已遺忘單筆紀錄"
            } else {
                clearMessage = "操作失敗：找不到該筆紀錄，已重新整理清單"
            }
        } catch {
            clearMessage = "操作失敗：\(error.localizedDescription)"
        }
        refreshPersonalMemory()
    }

    /// Spec 048 SL5: remove one "never learn" tombstone so automatic learning resumes for that pair.
    func removeTombstone(_ tombstone: PersonalTombstone) {
        do {
            let removed = try UserDictionaryStore.removeTombstone(id: tombstone.id)
            if removed {
                clearMessage = "已移除不再學習項目"
            } else {
                clearMessage = "操作失敗：找不到該筆不再學習項目，已重新整理清單"
            }
        } catch {
            clearMessage = "操作失敗：\(error.localizedDescription)"
        }
        refreshPersonalMemory()
    }
}

struct SettingsView: View {
    @StateObject private var model = SettingsModel()
    @StateObject private var voice = VoiceModel()
    @State private var confirmingClear = false
    @State private var confirmingResetAll = false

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
                    Toggle("語音模型常駐時自動重排候選（Qwen log P）", isOn: $model.key2textQwenRerank)
                    Text("僅在 Qwen3-ASR 1.7B 語音子程序已暖機常駐、且語音閒置時複用其文字解碼器重排 Beam=4 候選（零額外權重記憶體、絕不為打字冷啟動，也不延長語音 120 秒閒置卸載計時）。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("使用本機詞庫與大千注音規則解碼，不啟動 Key2Text 模型子程序。切換立即生效。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Toggle("改字模式啟用 Vim 鍵位（h/l 切詞、j/k 選字）", isOn: $model.vimEditNavigation)
                Text("開啟後，按 Tab 或 ← 進入改字狀態時可用 h / l 左右切換詞段、j / k 上下選字；平時打字完全不受影響，免重開輸入法立即生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VoiceSection(model: voice)
            Section("打字紀錄（實驗，只存在這台電腦）") {
                Toggle("記錄按鍵位置、時間、候選與送出的文字", isOn: $model.typingTrace)
                Text("紀錄可以還原你打的每一個字，所以預設關閉。檔案在 ~/Library/Application Support/Taipo/traces/，不會上傳。密碼欄位不記錄，語音不記錄。打到有問題的句子時按 Control+Option+F 標記它。要刪除紀錄，請刪除這個資料夾。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("學習") {
                Toggle("記住我的選擇", isOn: $model.learning)
                Text("開啟時，選了不是第一名的字會依前文記錄至 ~/Library/Application Support/Taipo/user.json，自動紀錄會隨 14 天半衰期自然淡出；密碼欄與登入框單詞絕不自動記錄。關閉後完全不記錄、不寫檔。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    LabeledContent("目前紀錄", value: "\(model.entries.count) 筆（自動 \(model.autoCount)／手動 \(model.manualCount)），不再學習 \(model.tombstones.count) 筆")
                    Button("重新整理") { model.refreshPersonalMemory() }
                    Button("清除學習紀錄…", role: .destructive) { confirmingClear = true }
                        .disabled(model.autoCount == 0 && model.learnedCount == 0)
                    Button("全部重置…", role: .destructive) { confirmingResetAll = true }
                        .disabled(model.entries.isEmpty && model.tombstones.isEmpty && model.learnedCount == 0)
                }
                if !model.clearMessage.isEmpty {
                    Text(model.clearMessage).font(.caption).foregroundStyle(.secondary)
                }
                if !model.entries.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(model.entries) { entry in
                                HStack(spacing: 8) {
                                    Text(entry.text).fontWeight(.medium)
                                    Text(entry.origin == .manual ? "手動" : "自動")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(entry.origin == .manual ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.15))
                                        .clipShape(Capsule())
                                    Text(entry.keys)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    Text(entry.contextPrefix.isEmpty ? "全域" : "前文：\(entry.contextPrefix)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Text(entry.lastUsedAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                    Button("忘記") { model.forget(entry, addTombstone: false) }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                    Button("不再學習", role: .destructive) { model.forget(entry, addTombstone: true) }
                                        .buttonStyle(.borderless)
                                        .font(.caption)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(maxHeight: 220)
                }
                if !model.tombstones.isEmpty {
                    DisclosureGroup("不再學習清單（\(model.tombstones.count) 筆）") {
                        ForEach(model.tombstones) { tombstone in
                            HStack(spacing: 8) {
                                Text(tombstone.text).fontWeight(.medium)
                                Text(tombstone.keys)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("移除") { model.removeTombstone(tombstone) }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    }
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
        .confirmationDialog("清除 \(model.autoCount) 筆自動學習紀錄？", isPresented: $confirmingClear) {
            Button("清除自動紀錄", role: .destructive) { model.clearLearning() }
        } message: {
            Text("會清除所有自動學習紀錄並保留手動詞條與「不再學習」清單（若無手動詞條與不再學習項目，會將 user.json 移到垃圾桶）。")
        }
        .confirmationDialog("全部重置（含手動詞條與不再學習清單）？", isPresented: $confirmingResetAll) {
            Button("全部重置", role: .destructive) { model.resetAllLearning() }
        } message: {
            Text("user.json 會整個移到垃圾桶，自動紀錄、手動詞條與不再學習清單都會清空。")
        }
        .onAppear {
            model.refreshPersonalMemory()
            voice.refreshAvailability()
        }
        .formStyle(.grouped)
        .padding()
    }
}
