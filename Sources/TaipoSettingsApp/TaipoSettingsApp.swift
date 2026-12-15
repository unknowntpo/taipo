import AppKit
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoKey2Text

/// "Taipo" (/Applications): desktop settings. One window, the same in Developer Mode (v0.1.1-beta
/// retired the Spec 007 live-inspector tab).
@main
struct TaipoSettingsApp: App {
    /// MB35: closing the last window quits the app, so a later drag-replace upgrade never meets a
    /// Taipo.app that Finder reports as in use.
    @NSApplicationDelegateAdaptor(SettingsAppDelegate.self) private var appDelegate
    /// Owned here, not by `SettingsView`, so switching Developer Mode (which swaps the root view)
    /// never drops an install, download or hotword edit in progress.
    @StateObject private var settings = SettingsModel()
    @StateObject private var voice = VoiceModel()
    @StateObject private var install = InstallModel()
    @StateObject private var developer = DeveloperModeModel()
    /// Spec 050 Behavior 14: Sparkle 2, started once for the app's lifetime.
    @StateObject private var updater = UpdaterModel()

    var body: some Scene {
        WindowGroup("Taipo") {
            SettingsView(model: settings, voice: voice, install: install, updater: updater, developer: developer)
                .frame(minWidth: 760, minHeight: 600)
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("檢查更新…") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
            }
        }
    }

}

/// MB35: the settings app quits when its last window closes. Sparkle's update and progress
/// windows are ordinary windows, so closing the main window while one is open does not quit.
/// The input method (~/Library/Input Methods/Taipo.app) is a separate process and keeps running.
/// A quit that arrives while an input method install is copying files waits for that install.
final class SettingsAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        InstallModel.TerminationGate.shouldTerminateNow() ? .terminateNow : .terminateLater
    }
}

/// Spec 050 Behavior 9: default-off Developer Mode, switched by one visible Toggle at the bottom of Settings.
@MainActor
final class DeveloperModeModel: ObservableObject {
    @Published var enabled = DeveloperModeSettings.isEnabled() {
        didSet { DeveloperModeSettings.setEnabled(enabled) }
    }

    var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}

@MainActor
final class SettingsModel: ObservableObject {
    /// Spec 043 Behavior 12: CoreML Key2Text whole-sentence mode vs rule-engine fallback.
    /// v0.1.1-beta: only the Developer Mode engine picker changes it; the default view has no switch.
    @Published var key2text = Key2TextSettings.isEnabled() {
        didSet { Key2TextSettings.setEnabled(key2text) }
    }
    /// Optional two-layer Vim navigation: Normal h/l segment; popup j/k candidate, h/l page.
    @Published var vimEditNavigation = ReviewSettings.isVimEditNavigationEnabled() {
        didSet { ReviewSettings.setVimEditNavigation(vimEditNavigation) }
    }
    /// Spec 044 Behavior 1.
    @Published var typingTrace = TypingTraceSettings.isEnabled() {
        didSet { TypingTraceSettings.setEnabled(typingTrace) }
    }
    /// Spec 050 Behavior 1: the folder the input method will load (user folder, then the copy in the
    /// installed input method, then the copy in the input method this app carries).
    var key2textDirectory: URL {
        Key2TextModelFiles.resolveDirectory(appBundles: [IMEBundleInstaller.installedBundle()]
            + [IMEBundleInstaller.embeddedBundle(resourceURL: Bundle.main.resourceURL)].compactMap { $0 })
    }
    /// Spec 043 Behavior 12: the model files missing from the model folder.
    var key2textMissing: [String] { Key2TextModelFiles.missing(in: key2textDirectory) }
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
        if Key2TextSettings.restoreDefaultOutsideDeveloperMode(developerMode: DeveloperModeSettings.isEnabled()) {
            key2text = true
        }
        // v0.1.1-beta retired the inspector tab; stop the input method from publishing its feed.
        InspectorFeed.setEnabled(false)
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
                ? "已清除自動記住的詞彙（保留手動詞條與不再學習清單）"
                : "已清除自動記住的詞彙"
        } catch {
            clearMessage = "清除失敗：\(error.localizedDescription)"
        }
        refreshPersonalMemory()
    }

    /// Spec 048 OD-3 secondary action: reset everything including manual entries and tombstones.
    func resetAllLearning() {
        do {
            try UserDictionaryStore.resetAll()
            clearMessage = "已全部重置"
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
    @ObservedObject var model: SettingsModel
    @ObservedObject var voice: VoiceModel
    @ObservedObject var install: InstallModel
    @ObservedObject var updater: UpdaterModel
    @ObservedObject var developer: DeveloperModeModel
    @State private var confirmingClear = false
    @State private var confirmingResetAll = false

    var body: some View {
        VStack(spacing: 0) {
            form
            footer
        }
    }

    private var form: some View {
        Form {
            InstallSection(model: install, updater: updater, developerMode: developer.enabled)
            QuickStartSection()
            Section("打字與標點") {
                Toggle("中文模式標點用半形", isOn: $model.punctuationHalfWidth)
                Toggle("英文或數字後的標點用半形", isOn: $model.punctuationHalfWidthAfterASCII)
                    .disabled(model.punctuationHalfWidth)
                Text("中文模式下 Shift+, 打出「，」、Shift+. 打出「。」。開啟第二項時，緊接英文或數字的標點用半形（例：all,）。")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("改字模式啟用 Vim 鍵位（Normal h/l 切詞、選單 j/k 選字、h/l 換字、-/= 翻頁）", isOn: $model.vimEditNavigation)
                Text("按 Tab 或 ← 改字時可用；平時打字不受影響。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            personalWordsSection
            VoiceSection(model: voice, developerMode: developer.enabled)
            if developer.enabled {
                developerSection
                VoiceDeveloperSection(model: voice)
                Section("打字紀錄（實驗，只存在這台電腦）") {
                    Toggle("記錄按鍵位置、時間、候選與送出的文字", isOn: $model.typingTrace)
                    Text("紀錄可以還原你打的每一個字，所以預設關閉。檔案在 ~/Library/Application Support/Taipo/traces/，不會上傳。密碼欄位不記錄，語音不記錄。打到有問題的句子時按 Control+Option+F 標記它。要刪除紀錄，請刪除這個資料夾。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            // Spec 050 Behavior 9: one visible, default-off switch at the bottom, above the version.
            Section {
                Toggle("開發者／實驗功能", isOn: $developer.enabled)
                    .accessibilityIdentifier("developerModeToggle")
            }
        }
        .confirmationDialog("清除 \(model.autoCount) 筆自動記住的詞彙？", isPresented: $confirmingClear) {
            Button("清除自動記住的詞彙", role: .destructive) { model.clearLearning() }
        } message: {
            Text("手動加入的詞與「不再學習」清單會保留。")
        }
        .confirmationDialog("全部重置（含手動詞條與不再學習清單）？", isPresented: $confirmingResetAll) {
            Button("全部重置", role: .destructive) { model.resetAllLearning() }
        } message: {
            Text("自動記住的詞彙、手動詞條與「不再學習」清單都會清空。")
        }
        .onAppear {
            model.refreshPersonalMemory()
            voice.refreshAvailability()
            install.refresh()
        }
        // Coming back from System Settings: show whether Taipo was added to the input menu.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            install.refresh()
        }
        // Leaving Developer Mode: the rule-engine choice is not reachable from the default view.
        .onChange(of: developer.enabled) { _, on in
            if !on {
                model.key2text = true
                voice.migrateDefaultViewEngine(developerMode: false)
            }
        }
        .formStyle(.grouped)
        .padding([.horizontal, .top])
    }

    /// Spec 050 Behavior 9: the version, with a label while Developer Mode is on.
    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            Text("Taipo v\(developer.version)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("versionFooter")
            if developer.enabled {
                Text("開發者模式")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.2))
                    .clipShape(Capsule())
            }
            Spacer()
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var developerSection: some View {
        Section("目前生效引擎") {
            LabeledContent("打字", value: model.activeTypingSummary)
            LabeledContent("語音", value: voice.activeSummary)
        }
        Section("開發者：打字引擎") {
            Picker("打字引擎", selection: $model.key2text) {
                Text("Key2Text 整句模式（CoreML）").tag(true)
                Text("規則引擎（詞庫解碼）").tag(false)
            }
            if model.key2text {
                LabeledContent("Key2Text 模型狀態", value: model.key2textStatus)
                Text("模型路徑：\((model.key2textDirectory.path as NSString).abbreviatingWithTildeInPath)/。放一份完整模型到 ~/Library/Application Support/Taipo/models/key2text-int4/ 會優先使用。空白保留在組字區內，停頓 150 ms 或按 Enter／標點時由獨立子程序整句轉換；失敗或逾時自動退回規則引擎。換權重後切回規則引擎再切回即生效。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("使用本機詞庫與大千注音規則解碼，不啟動 Key2Text 模型子程序。切換立即生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("個人常用詞存在 ~/Library/Application Support/Taipo/user.json，自動紀錄依 14 天半衰期淡出。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var personalWordsSection: some View {
        Section("個人常用詞") {
            Toggle("自動記住常用選字", isOn: $model.learning)
            Text("記住你常選的詞彙，密碼欄絕不記錄。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                LabeledContent("目前紀錄", value: "\(model.entries.count) 筆（自動 \(model.autoCount)／手動 \(model.manualCount)），不再學習 \(model.tombstones.count) 筆")
                Button("重新整理") { model.refreshPersonalMemory() }
                Button("清除自動記住的詞…", role: .destructive) { confirmingClear = true }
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
    }
}

/// v0.1.1-beta (v0.1.3: + Tab / ↓): the five things a new user should know, near the top of Settings.
struct QuickStartSection: View {
    private static let items: [(icon: String, title: String, detail: String)] = [
        ("character.bubble", "中文盤直接打英文", "不用切換鍵盤，直接輸入英文單字或整句即可"),
        ("shift", "單按左 Shift", "快速切換純英文直出模式（適合密碼、終端機與程式編輯）"),
        ("mic", "按住右 Shift", "離線語音輸入，放開後自動轉文字"),
        ("hand.point.up.left", "不打聲調・手滑照打", "漏打聲調或按歪相鄰鍵，直接繼續打即可"),
        ("arrow.right.to.line", "Tab / ↓ 選字與改字", "按 Tab 直接跳到最可能打錯的字；展開候選後 ← / → 換字、- / = 翻頁"),
    ]

    var body: some View {
        Section("快速上手") {
            ForEach(Self.items, id: \.title) { item in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fontWeight(.semibold)
                        Text(item.detail).font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: item.icon).foregroundStyle(Color.accentColor)
                }
            }
        }
    }
}
