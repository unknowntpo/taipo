import AppKit
import SwiftUI
import TaipoCore
import TaipoIME
import TaipoKey2Text
#if TAIPO_RUST_CORE
import TaipoRustCore
#endif

/// "Taipo" (/Applications): desktop settings. One window, the same in Developer Mode (v0.1.1-beta
/// retired the Spec 007 live-inspector tab).
@main
struct TaipoSettingsApp: App {
    /// MB35: closing the last window quits the app, so a later drag-replace upgrade never meets a
    /// Taipo.app that Finder reports as in use.
    @NSApplicationDelegateAdaptor(SettingsAppDelegate.self) private var appDelegate
    /// Keep installation, downloads and hotword drafts alive across page changes.
    @StateObject private var settings = SettingsModel()
    @StateObject private var voice = VoiceModel()
    @StateObject private var install = InstallModel()
    @StateObject private var developer = DeveloperModeModel()
    /// Spec 050 Behavior 14: Sparkle 2, started once for the app's lifetime.
    @StateObject private var updater = UpdaterModel()

    var body: some Scene {
        Window("Taipo", id: "settings") {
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
    @Published private(set) var enabled = DeveloperModeSettings.isEnabled()
    @Published private(set) var typingTrace = TypingTraceSettings.isEnabled()
    @Published private(set) var typingTraceStop: TypingTraceSettings.StopResult = .unchanged

    func setDeveloperMode(_ enabled: Bool) {
        let result = TypingTraceSettings.setDeveloperMode(enabled)
        self.enabled = DeveloperModeSettings.isEnabled()
        typingTrace = TypingTraceSettings.isEnabled()
        typingTraceStop = result
    }

    func setTypingTrace(_ enabled: Bool) {
        let result = TypingTraceSettings.setEnabled(enabled)
        self.enabled = DeveloperModeSettings.isEnabled()
        typingTrace = TypingTraceSettings.isEnabled()
        if result == .unconfirmed { typingTraceStop = result }
    }

    func consumeTypingTraceStop() -> TypingTraceSettings.StopResult {
        defer { typingTraceStop = .unchanged }
        return typingTraceStop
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
    @Published var key2textModelSelection: Key2TextModelSelection {
        didSet { Key2TextSettings.selectModel(key2textModelSelection, in: preferences) }
    }
    struct Key2TextModelOption: Equatable, Identifiable, Sendable {
        let name: String
        let label: String
        let selection: Key2TextModelSelection
        var id: String { name }

        init(name: String, label: String) {
            self.name = name
            self.label = label
            self.selection = .folder(name)
        }
    }

    @Published private(set) var key2textModels: [Key2TextModelOption] = []
    /// Optional two-layer Vim navigation: Normal h/l segment; popup j/k candidate, h/l page.
    @Published var vimEditNavigation: Bool {
        didSet { ReviewSettings.setVimEditNavigation(vimEditNavigation, in: preferences) }
    }
    /// Spec 050 Behavior 1: the folder the input method will load (user folder, then the copy in the
    /// installed input method, then the copy in the input method this app carries).
    private var key2textResolution: (directory: URL, fellBack: Bool) {
        let installed = IMEBundleInstaller.installedBundle()
        let embedded = IMEBundleInstaller.embeddedBundle(resourceURL: Bundle.main.resourceURL)
        let appBundles: [URL]
        if key2textModelSelection == .bundled, !FileManager.default.fileExists(atPath: installed.path) {
            appBundles = [embedded ?? installed]
        } else {
            appBundles = [installed] + [embedded].compactMap { $0 }
        }
        return key2textModelSelection.resolve(appBundles: appBundles)
    }
    var key2textDirectory: URL { key2textResolution.directory }
    /// Spec 043 Behavior 12: the model files missing from the model folder.
    var key2textMissing: [String] { Key2TextModelFiles.missing(in: key2textDirectory) }
    /// Spec 062: same switch as the input method. This app never records, so its secure-input answer is `true`.
    private let memoryProvider: PersonalMemoryProvider = {
        #if TAIPO_RUST_CORE
        .rust(isEnabled: { RustPersonalMemorySettings.isEnabled() }, isSecureInput: { true })
        #else
        .swift
        #endif
    }()
    @Published var rustPersonalMemory = RustPersonalMemorySettings.isEnabled() {
        didSet { RustPersonalMemorySettings.setEnabled(rustPersonalMemory) }
    }
    @Published var learning: Bool {
        didSet { LearningSettings.setEnabled(learning, in: preferences) }
    }
    /// Spec 040 Behavior 5–7.
    @Published var punctuationHalfWidth: Bool {
        didSet { PunctuationSettings.setHalfWidth(punctuationHalfWidth, in: preferences) }
    }
    @Published var punctuationHalfWidthAfterASCII: Bool {
        didSet { PunctuationSettings.setHalfWidthAfterASCII(punctuationHalfWidthAfterASCII, in: preferences) }
    }

    var canSetASCIIWidth: Bool { !punctuationHalfWidth }

    private let preferences: UserDefaults?
    @Published private(set) var personalMemory: Result<UserDictionary.Snapshot, Error>?
    @Published private(set) var undo: UserDictionary.Undo?
    @Published private(set) var undoFailed = false
    @Published private(set) var clearMessage = ""
    @Published private(set) var oldCopies: Result<UserDictionary.OldCopies, Error> = .success(.init())
    @Published var confirmingClear = false
    @Published var confirmingReset = false
    /// What the open confirmation tells the user. A refresh behind the dialog does not change it.
    private struct ClearQuestion {
        var copies = UserDictionary.OldCopies()
        var onlyOldCopies = false
        var autoCount = 0
    }
    private var asked = ClearQuestion()
    private let dictionaryURL: URL
    private let readMemory: (URL) throws -> UserDictionary.Snapshot
    private let notifyMemory: (PersonalMemorySyncEvent) -> Void
    private let removeFile: (URL) throws -> Void
    private let notifyClear: () -> Void
    private nonisolated(unsafe) var observers: [(NotificationCenter, NSObjectProtocol)] = []

    init(dictionaryURL: URL = UserDictionaryStore.defaultURL,
         readMemory: @escaping (URL) throws -> UserDictionary.Snapshot = UserDictionaryStore.snapshot,
         notifyMemory: @escaping (PersonalMemorySyncEvent) -> Void = UserDictionaryStore.postSync,
         removeFile: @escaping (URL) throws -> Void = UserDictionaryStore.moveToTrash,
         notifyClear: @escaping () -> Void = UserDictionaryStore.postCleared,
         observeChanges: Bool = true,
         preferences: UserDefaults? = DecisionSettings.sharedDefaults) {
        self.preferences = preferences
        key2textModelSelection = Key2TextSettings.modelSelection(in: preferences)
        let punctuation = PunctuationSettings.current(in: preferences)
        punctuationHalfWidth = punctuation.halfWidth
        punctuationHalfWidthAfterASCII = punctuation.halfWidthAfterASCII
        vimEditNavigation = ReviewSettings.isVimEditNavigationEnabled(in: preferences)
        learning = LearningSettings.isEnabled(in: preferences)
        self.dictionaryURL = dictionaryURL
        self.readMemory = readMemory
        self.notifyMemory = notifyMemory
        self.removeFile = removeFile
        self.notifyClear = notifyClear
        guard observeChanges else { return }
        if Key2TextSettings.restoreDefaultOutsideDeveloperMode(developerMode: DeveloperModeSettings.isEnabled()) {
            key2text = true
        }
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
        let resolution = key2textResolution
        let missing = Key2TextModelFiles.missing(in: resolution.directory)
        let status = missing.isEmpty ? "已就緒" : "缺少 \(missing.joined(separator: "、"))"
        return resolution.fellBack ? "原選模型無法使用，已改用自動偵測。\(status)" : status
    }

    func refreshKey2TextModels() {
        key2textModels = Self.loadKey2TextModels()
        Key2TextSettings.refreshModel()
    }

    nonisolated static let maxKey2TextDisplayNameLength = 64

    nonisolated static func loadKey2TextModels(
        home: URL? = nil,
        timeZone: TimeZone = .current
    ) -> [Key2TextModelOption] {
        Key2TextModelSelection.availableFolders(home: home).map { directory in
            let name = directory.lastPathComponent
            let config = try? Key2TextConfig.load(directory.appendingPathComponent(Key2TextModelFiles.config))
            let modifiedAt = Key2TextModelSelection.modificationDate(for: directory)
            return Key2TextModelOption(
                name: name,
                label: formatKey2TextModelLabel(
                    folderName: name,
                    config: config,
                    modifiedAt: modifiedAt,
                    timeZone: timeZone
                )
            )
        }
    }

    nonisolated static func sanitizedDisplayName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.count <= maxKey2TextDisplayNameLength,
              !trimmed.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
              }) else {
            return nil
        }
        return trimmed
    }

    nonisolated static func formatKey2TextModelLabel(
        folderName: String,
        config: Key2TextConfig?,
        modifiedAt: Date?,
        timeZone: TimeZone = .current
    ) -> String {
        let title = sanitizedDisplayName(config?.displayName) ?? folderName
        let datePrefix = modifiedAt.map { "\(formatShortDate($0, timeZone: timeZone)) · " } ?? ""
        guard let config else { return "\(datePrefix)\(title)" }
        let vocabulary = config.outVocabSize.formatted()
        let softKeys = config.softKeyInput == true ? "，支援軟鍵" : ""
        return "\(datePrefix)\(title)（詞表 \(vocabulary)\(softKeys)）"
    }

    nonisolated static func formatShortDate(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    var activeTypingSummary: String {
        Key2TextSettings.activeTypingSummary(enabled: key2text, missing: key2textMissing)
    }

    var snapshot: UserDictionary.Snapshot? {
        guard case let .success(snapshot) = personalMemory else { return nil }
        return snapshot
    }

    func refreshPersonalMemory() {
        personalMemory = Result { try readMemory(dictionaryURL) }
        oldCopies = Result { try UserDictionary.oldCopies(of: dictionaryURL) }
    }

    func discardUndo() {
        undo = nil
        undoFailed = false
    }

    /// Also true when the folder could not be checked: the button then shows that error.
    var mayHaveOldCopies: Bool { (try? oldCopies.get())?.files.isEmpty != true }

    /// Shown next to the two buttons, so a failed check or a leftover item is never silent.
    var oldCopyNotice: String? {
        switch oldCopies {
        case .failure: "無法檢查有沒有舊備份或損壞的舊檔。"
        case let .success(copies): copies.skipped.isEmpty ? nil : Self.skippedNote(copies)
        }
    }

    private static func skippedNote(_ copies: UserDictionary.OldCopies) -> String {
        "有 \(copies.skipped.count) 個項目和舊檔同名，但不是一般檔案，Taipo 不會移動，請自行檢查 Taipo 的資料夾。"
    }

    /// Checks for old copies and opens the confirmation, which names what this check found.
    func askToClear(reset: Bool) {
        refreshPersonalMemory()
        guard let snapshot else { return }
        guard case let .success(copies) = oldCopies else {
            clearMessage = "無法檢查有沒有舊備份或損壞的舊檔，還沒有清除任何東西。請再試一次。"
            return
        }
        let nothingElse = reset ? snapshot.entryCount == 0 && snapshot.tombstones.isEmpty : snapshot.autoCount == 0
        asked = ClearQuestion(copies: copies, onlyOldCopies: nothingElse && !copies.files.isEmpty, autoCount: snapshot.autoCount)
        if reset { confirmingReset = true } else { confirmingClear = true }
    }

    func clearTitle(reset: Bool) -> String {
        if asked.onlyOldCopies { return "將 \(asked.copies.files.count) 個舊檔移到垃圾桶？" }
        return reset ? "全部重置（含手動詞條與不再學習清單）？" : "清除 \(asked.autoCount) 筆自動記住的詞彙？"
    }

    /// Spec 010 Behavior 6: the old-copy sentence appears only when there is one.
    func clearConfirmation(reset: Bool) -> String {
        let scope = reset ? "自動記住的詞彙、手動詞條與「不再學習」清單都會清空。" : "手動加入的詞與「不再學習」清單會保留。"
        let contents = "，裡面可能有手動加入的詞和「不再學習」清單，清空垃圾桶前，可以試著從垃圾桶放回。"
        let skipped = asked.copies.skipped.isEmpty ? "" : Self.skippedNote(asked.copies)
        if asked.onlyOldCopies { return "舊備份與損壞的舊檔會移到垃圾桶" + contents + skipped }
        return scope + (asked.copies.files.isEmpty ? "" : "舊備份與損壞的舊檔也會移到垃圾桶" + contents) + skipped
    }

    func clearLearning() { clearMemory(reset: false) }
    func resetAllLearning() { clearMemory(reset: true) }

    private func clearMemory(reset: Bool) {
        guard let snapshot else { return }
        discardUndo()
        let question = asked
        do {
            let copies = try UserDictionaryStore.clearForSettings(
                reset: reset, confirmed: question.copies, onlyOldCopies: question.onlyOldCopies,
                at: dictionaryURL, remove: removeFile
            ) {
                if reset { notifyMemory(.init(opcode: .resetAll)) }
                else { notifyClear() }
            }
            let preserved = !snapshot.tombstones.isEmpty || snapshot.entries.contains { $0.origin == .manual }
            clearMessage = question.onlyOldCopies ? "已將 \(copies.files.count) 個舊檔移到垃圾桶" : reset ? "已全部重置" : preserved
                ? "已清除自動記住的詞彙（保留手動詞條與不再學習清單）"
                : "已清除自動記住的詞彙"
            if !copies.skipped.isEmpty { clearMessage += "。" + Self.skippedNote(copies) }
        } catch UserDictionary.EditError.unlistedOldCopies {
            clearMessage = "剛剛出現新的舊檔，還沒有清除任何東西，請再確認一次。"
            // After the closing dialog has set its own flag back to false.
            Task { @MainActor in askToClear(reset: reset) }
        } catch {
            clearMessage = reset ? "重置失敗，請再試一次。" : "清除失敗，請再試一次。"
        }
        refreshPersonalMemory()
    }

    func forget(_ entry: PersonalEntry, addTombstone: Bool) {
        discardUndo()
        guard snapshot != nil else { return }
        do {
            undo = try UserDictionaryStore.forget(entry, addTombstone: addTombstone,
                                                  at: dictionaryURL, memory: memoryProvider, notify: notifyMemory)
            clearMessage = ""
        } catch UserDictionary.EditError.conflict {
            clearMessage = "操作失敗，這筆紀錄已變更。"
        } catch {
            clearMessage = "操作失敗，請再試一次。"
        }
        refreshPersonalMemory()
    }

    func restoreLastEntry() {
        guard let undo else { return }
        do {
            try UserDictionaryStore.restore(undo, at: dictionaryURL, memory: memoryProvider, notify: notifyMemory)
            discardUndo()
            clearMessage = "已復原詞條"
        } catch UserDictionary.EditError.conflict {
            discardUndo()
            clearMessage = "無法復原，這筆紀錄已變更。"
        } catch {
            undoFailed = true
            clearMessage = "復原失敗，請重試。"
        }
        refreshPersonalMemory()
    }

    func removeTombstone(_ tombstone: PersonalTombstone) {
        discardUndo()
        guard snapshot != nil else { return }
        do {
            try UserDictionaryStore.removeTombstoneForSettings(id: tombstone.id, at: dictionaryURL, memory: memoryProvider, notify: notifyMemory)
            clearMessage = "已移除不再學習項目"
        } catch {
            clearMessage = "無法移除不再學習項目，請再試一次。"
        }
        refreshPersonalMemory()
    }
}

enum SettingsColors {
    static let supportingText = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSColor(srgbRed: dark ? 0.78 : 0.29, green: dark ? 0.78 : 0.29,
                       blue: dark ? 0.78 : 0.29, alpha: 1)
    }
}

struct TypingTraceNotice {
    let title: String
    let message: String
    let folder: URL?

    init?(result: TypingTraceSettings.StopResult, directory: URL = TypingTraceSettings.defaultDirectory()) {
        switch result {
        case .unchanged:
            return nil
        case .unconfirmed:
            title = "無法確認打字紀錄已停止"
            message = "輸入法可能還在記錄。請重新登入 Mac，或重新啟動 Taipo 輸入法，然後確認打字紀錄已關閉。"
            folder = nil
        case .stopped:
            title = "已停止打字紀錄"
            folder = Self.isDirectory(directory) ? directory : nil
            message = folder == nil ? "找不到舊紀錄的資料夾。"
                : "舊紀錄留在這台 Mac。要刪除紀錄，請將這個資料夾移到垃圾桶。\n~/Library/Application Support/Taipo/traces/"
        }
    }

    static func isDirectory(_ folder: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case start = "開始使用"
    case typing = "打字與標點"
    case words = "個人常用詞"
    case voice = "語音輸入"
    case updates = "版本與更新"
    case developer = "開發者"

    var id: Self { self }

    var icon: String {
        switch self {
        case .start: "checkmark.circle"
        case .typing: "keyboard"
        case .words: "text.book.closed"
        case .voice: "mic"
        case .updates: "arrow.down.circle"
        case .developer: "hammer"
        }
    }

    static func visible(developer: Bool) -> [Self] {
        developer ? allCases : allCases.filter { $0 != .developer }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var voice: VoiceModel
    @ObservedObject var install: InstallModel
    @ObservedObject var updater: UpdaterModel
    @ObservedObject var developer: DeveloperModeModel
    @State private var typingTraceNotice: TypingTraceNotice?

    @State private var selection: SettingsPage = .start
    @FocusState private var developerToggleFocused: Bool
    @State private var showingResetActions = false
    @State private var focusVoiceOutput = false
    @State private var entryDetails: PersonalEntry?

    var body: some View {
        NavigationSplitView {
            List(SettingsPage.visible(developer: developer.enabled), selection: Binding<SettingsPage?>(
                get: { selection },
                set: { if let page = $0 { selection = page } }
            )) { page in
                Label(page.rawValue, systemImage: page.icon)
                    .tag(page)
                    .accessibilityIdentifier("settings.page.\(page)")
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 165, ideal: 180, max: 225)
        } detail: {
            let page: SettingsPage = selection == .developer && !developer.enabled ? .updates : selection
            Form {
                pageContent(page)
            }
            .formStyle(.grouped)
            .navigationTitle(page.rawValue)
        }
        .confirmationDialog(model.clearTitle(reset: false), isPresented: $model.confirmingClear) {
            Button("取消", role: .cancel) {}
            Button("清除自動記住的詞彙", role: .destructive) { model.clearLearning() }
        } message: {
            Text(model.clearConfirmation(reset: false))
        }
        .confirmationDialog(model.clearTitle(reset: true), isPresented: $model.confirmingReset) {
            Button("取消", role: .cancel) {}
            Button("全部重置", role: .destructive) { model.resetAllLearning() }
        } message: {
            Text(model.clearConfirmation(reset: true))
        }
        .alert(typingTraceNotice?.title ?? "", isPresented: Binding(
            get: { typingTraceNotice != nil },
            set: { if !$0 { typingTraceNotice = nil } }
        ), presenting: typingTraceNotice) { notice in
            if let folder = notice.folder {
                Button("在 Finder 中顯示") {
                    if TypingTraceNotice.isDirectory(folder) { NSWorkspace.shared.open(folder) }
                }
            }
            Button("好", role: .cancel) {}
        } message: { notice in
            Text(notice.message)
        }
        .onAppear {
            model.refreshPersonalMemory()
            voice.migrateDefaultViewEngine(developerMode: developer.enabled)
            install.refresh()
        }
        // Coming back from System Settings: show whether Taipo was added to the input menu.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            install.refresh()
            voice.refreshAvailability()
        }
        .onDisappear { model.discardUndo() }
        .onChange(of: selection) { _, page in
            model.discardUndo()
            if page != .voice { focusVoiceOutput = false }
        }
        // Leaving Developer Mode: the rule-engine choice is not reachable from the default view.
        .onChange(of: developer.enabled) { _, on in
            if !on {
                if selection == .developer {
                    selection = .updates
                    Task { @MainActor in developerToggleFocused = true }
                }
                model.key2text = true
                model.rustPersonalMemory = false
                voice.migrateDefaultViewEngine(developerMode: false)
            }
        }
        .onChange(of: developer.typingTraceStop) { _, _ in
            if let notice = TypingTraceNotice(result: developer.consumeTypingTraceStop()) {
                typingTraceNotice = notice
            }
        }
    }

    @ViewBuilder
    private func pageContent(_ page: SettingsPage) -> some View {
        switch page {
        case .start:
            InstallSection(model: install)
            QuickStartSection()
        case .typing:
            Section("標點") {
                Toggle("中文模式標點用半形", isOn: $model.punctuationHalfWidth)
                Toggle("英文或數字後的標點用半形", isOn: $model.punctuationHalfWidthAfterASCII)
                    .disabled(!model.canSetASCIIWidth)
                Text("中文模式下 Shift+, 打出「，」、Shift+. 打出「。」。開啟第二項時，緊接英文或數字的標點用半形（例：all,）。")
                    .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            }
            Section {
                FullRowDisclosureGroup("Vim 鍵位") {
                    Toggle("改字時使用 Vim 鍵位", isOn: $model.vimEditNavigation)
                    Text("按 Tab 或 ← 改字時可用。按 h／l 切詞，選單內按 j／k 選字、h／l 換字、-／= 翻頁。平時打字不受影響。")
                        .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                }
            }
        case .words:
            personalWordsSection
        case .voice:
            VoiceSection(model: voice, developerMode: developer.enabled, focusOutput: focusVoiceOutput) {
                selection = .developer
            }
        case .updates:
            UpdateSection(updater: updater, version: developer.version)
            Section {
                Toggle("開發者／實驗功能",
                       isOn: Binding(get: { developer.enabled }, set: { developer.setDeveloperMode($0) }))
                    .focused($developerToggleFocused)
                    .accessibilityIdentifier("developerModeToggle")
                if developer.enabled {
                    Text("開發者模式")
                }
            }
        case .developer:
            if developer.enabled {
                developerSection
                VoiceDeveloperSection(model: voice) {
                    focusVoiceOutput = true
                    selection = .voice
                }
                InstallDeveloperSection(model: install, developer: developer)
                Section("打字紀錄（實驗，只存在這台電腦）") {
                    Toggle("記錄按鍵位置、時間、候選與送出的文字",
                           isOn: Binding(get: { developer.typingTrace }, set: { developer.setTypingTrace($0) }))
                    Text("紀錄可以還原你打的每一個字，所以預設關閉。檔案在 ~/Library/Application Support/Taipo/traces/，不會上傳。密碼欄位不記錄，語音不記錄。打到有問題的句子時按 Control+Option+F 標記它。要刪除紀錄，請刪除這個資料夾。")
                        .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                }
            }
        }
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
                HStack {
                    Picker("模型版本", selection: $model.key2textModelSelection) {
                        Text("預設（自動偵測）").tag(Key2TextModelSelection.auto)
                        Text("內建正式版").tag(Key2TextModelSelection.bundled)
                        ForEach(model.key2textModels) { folder in
                            Text(folder.label).tag(folder.selection)
                        }
                        if case .folder = model.key2textModelSelection,
                           !model.key2textModels.contains(where: { $0.selection == model.key2textModelSelection }) {
                            Text("原選模型無法使用").tag(model.key2textModelSelection)
                        }
                    }
                    .pickerStyle(.menu)
                    Button("重新整理模型", action: model.refreshKey2TextModels)
                }
                .onAppear(perform: model.refreshKey2TextModels)
                LabeledContent("Key2Text 模型狀態", value: model.key2textStatus)
                Text("模型路徑：\((model.key2textDirectory.path as NSString).abbreviatingWithTildeInPath)/")
                    .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            } else {
                Text("使用本機詞庫與大千注音規則解碼，不啟動 Key2Text 模型子程序。切換立即生效。")
                    .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            }
            Text("個人常用詞存在 ~/Library/Application Support/Taipo/user.json，自動紀錄依 14 天半衰期淡出。")
                .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            #if TAIPO_RUST_CORE
            Toggle("Rust 個人詞庫底層（實驗）", isOn: $model.rustPersonalMemory)
                .accessibilityIdentifier("rustPersonalMemoryToggle")
            Text("預設關閉。第一次寫入前，會把 user.json 備份成 user.json.pre-rust.bak。")
                .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            #endif
        }
    }

    private var personalWordsSection: some View {
        Section("個人常用詞") {
            Toggle("自動記住常用選字", isOn: $model.learning)
            Text("記住你常選的詞彙，密碼欄絕不記錄。")
                .font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            if let undo = model.undo {
                HStack {
                    Text(undo.stoppedLearning ? "已將「\(undo.entry.text)」加入不再學習清單" : "已忘記「\(undo.entry.text)」")
                    Spacer()
                    Button(model.undoFailed ? "重試復原" : "復原") { model.restoreLastEntry() }
                }
            }
            if !model.clearMessage.isEmpty {
                Text(model.clearMessage).font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
            }
            if let snapshot = model.snapshot {
                let manual = snapshot.entries.filter { $0.origin == .manual }.count
                LabeledContent("目前紀錄", value: "\(snapshot.entryCount) 筆（自動 \(snapshot.autoCount)／手動 \(manual)）")
                if snapshot.entries.isEmpty {
                    Text("還沒有個人常用詞")
                }
                if !snapshot.entries.isEmpty {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(snapshot.entries) { entry in
                                HStack {
                                    Text(entry.text)
                                    Text(entry.origin == .manual ? "手動" : "自動").foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                                    Spacer()
                                    Menu {
                                        Button("詳細資料") { entryDetails = entry }
                                        Button("忘記") { model.forget(entry, addTombstone: false) }
                                        Button("不再學習") { model.forget(entry, addTombstone: true) }
                                    } label: {
                                        Image(systemName: "ellipsis.circle")
                                    }
                                    .accessibilityLabel("「\(entry.text)」的操作")
                                    .fixedSize()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 240)
                    .accessibilityLabel("詞條")
                }
                if !snapshot.tombstones.isEmpty {
                    FullRowDisclosureGroup("不再學習清單（\(snapshot.tombstones.count) 筆）") {
                        ForEach(snapshot.tombstones) { tombstone in
                            HStack {
                                Text(tombstone.text)
                                Text(tombstone.keys).font(.caption.monospaced())
                                Spacer()
                                Button("移除") { model.removeTombstone(tombstone) }
                                    .accessibilityLabel("從不再學習清單移除「\(tombstone.text)」")
                            }
                        }
                    }
                }
                FullRowDisclosureGroup("清除與重置…", isExpanded: $showingResetActions) {
                    Button("清除自動記住的詞…", role: .destructive) { model.askToClear(reset: false) }
                        .disabled(snapshot.autoCount == 0 && !model.mayHaveOldCopies)
                    Button("全部重置…", role: .destructive) { model.askToClear(reset: true) }
                        .disabled(snapshot.entryCount == 0 && snapshot.tombstones.isEmpty && !model.mayHaveOldCopies)
                    if let notice = model.oldCopyNotice {
                        Text(notice).font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                    }
                }
            } else if case .failure = model.personalMemory {
                Text("讀不到個人常用詞")
                Button("重試") { model.refreshPersonalMemory() }
            }
        }
        .sheet(item: $entryDetails) { entry in
            VStack(alignment: .leading, spacing: 12) {
                Text(entry.text).font(.headline)
                LabeledContent("按鍵", value: entry.keys)
                LabeledContent("前文", value: entry.contextPrefix.isEmpty ? "全域" : entry.contextPrefix)
                LabeledContent("最後使用", value: entry.lastUsedAt.formatted())
                Button("好") { entryDetails = nil }.keyboardShortcut(.defaultAction)
            }
            .padding()
            .frame(minWidth: 320, idealWidth: 400)
        }
    }

}

/// v0.1.1-beta (v0.1.3: + Tab / ↓): the five things a new user should know, near the top of Settings.
struct QuickStartSection: View {
    private static let items: [(icon: String, title: String, detail: String)] = [
        ("character.bubble", "中文盤直接打英文", "不用切換鍵盤，直接輸入英文單字或整句即可"),
        ("shift", "單按左 Shift", "快速切換純英文直出模式（適合密碼、終端機與程式編輯）"),
        ("mic", "按住右 Shift", "離線語音輸入，放開後自動轉文字；也可輕按一下開始、再按一下結束"),
        ("hand.point.up.left", "不打聲調・手滑照打", "漏打聲調或按歪相鄰鍵，直接繼續打即可"),
        ("arrow.right.to.line", "Tab / ↓ 選字與改字", "按 Tab 直接跳到最可能打錯的字；展開候選後 ← / → 換字、- / = 翻頁"),
    ]

    var body: some View {
        Section("快速上手") {
            ForEach(Self.items, id: \.title) { item in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).fontWeight(.semibold)
                        Text(item.detail).font(.caption).foregroundStyle(Color(nsColor: SettingsColors.supportingText))
                    }
                } icon: {
                    Image(systemName: item.icon).foregroundStyle(Color.accentColor)
                }
            }
        }
    }
}
