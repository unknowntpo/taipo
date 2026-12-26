import Foundation
import SwiftUI
import TaipoIOSShared

/// Spec 055: drives the Touch Profiling sandbox. The real Taipo system keyboard records taps into
/// the App Group only while this model holds the heartbeat lock; this model owns that lock.
@MainActor
final class TouchProfilingSessionModel: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var liveTapCount = 0
    @Published private(set) var analysis = TouchProfilingAnalysis(events: [])
    @Published private(set) var stats: TouchProfilingStats = .empty
    @Published private(set) var errorMessage: String?
    /// Files of a crash or an older version, without a result to clear them with.
    @Published private(set) var hasLeftoverFiles = false
    /// Why 「清除結果」 did not clear; the result is still on screen.
    @Published private(set) var clearError: String?
    /// The running share, until the system reports its end. Its file must stay that long.
    @Published private(set) var share: Share?
    @Published var gripMode: TouchProfilingGripMode = .twoThumb
    /// Spec 057 Behavior 14: unset until the user picks, so nobody is labelled `blind` by default.
    @Published var typingHabit: TouchProfilingTypingHabit? = nil
    @Published var customTypingHabit = ""
    /// Spec 055 Behavior 7c: a preset sentence fills `intendedText`; `.custom` keeps free-form text.
    @Published private(set) var textMode: TextMode = .preset
    @Published private(set) var presetIndex = 0
    @Published var intendedText = TouchProfilingPresets.sentences[0]
    private var customIntendedText = ""
    @Published var testText = ""
    @Published var userNote = ""

    /// Spec 055 Behavior 15: marks the test field of this page; the lock names it, the keyboard compares.
    /// A new one when Stop could not delete the lock, so that lock fits no field.
    @Published private(set) var testFieldID = UUID().uuidString

    let activeModelVariant: IOSKey2TextModelVariant
    /// Zhuyin row alignment the keyboard used while recording (read when recording starts).
    @Published private(set) var layoutAlignment: IOSZhuyinLayoutAlignment

    /// Of the last recording (Spec 055 Behavior 17).
    private(set) var touchCounts: [String: Int]?
    private(set) var stopReason: TouchProfilingStopReason?
    /// `.inactive` ended the recording and the app is not back yet: `.background` may still follow.
    private var isLeavingFront = false

    private let settings: IOSKey2TextSettings

    private let bridge: TouchProfilingAppGroupBridge?
    private let reportFiles: TouchProfilingReportFiles
    private let now: () -> Date
    private let makeMetadata: @MainActor (IOSKey2TextModelVariant, Date) -> TouchProfilingSessionMetadata
    private(set) var lock: TouchProfilingRecordingLock?
    /// The last recording of this page. Whatever belongs to another one that runs now stays: a new page may already record when
    /// this one hears that its lock was replaced, or when it closes.
    private var ownSessionID: String?
    private var metadata: TouchProfilingSessionMetadata?
    private var heartbeatTimer: Timer?
    private var pollTimer: Timer?

    static let pollInterval: TimeInterval = 0.5

    init(
        bridge: TouchProfilingAppGroupBridge? = .appGroup(),
        reportFiles: TouchProfilingReportFiles = TouchProfilingReportFiles(),
        settings: IOSKey2TextSettings = IOSKey2TextSettings(),
        now: @escaping () -> Date = Date.init,
        makeMetadata: @escaping @MainActor (IOSKey2TextModelVariant, Date) -> TouchProfilingSessionMetadata = {
            TouchProfilingSessionMetadata.current(activeModel: $0, now: $1)
        }
    ) {
        self.bridge = bridge
        self.reportFiles = reportFiles
        self.now = now
        self.makeMetadata = makeMetadata
        self.settings = settings
        self.layoutAlignment = settings.zhuyinLayoutAlignment
        self.activeModelVariant = settings.modelVariant(bundled: IOSKey2TextEngine.bundledVariants)
            ?? IOSKey2TextModelVariant.defaultVariant
    }

    enum TextMode: String, CaseIterable, Identifiable {
        case preset
        case custom

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .preset: return "預設 3 句快測（推薦）"
            case .custom: return "自訂句子"
            }
        }
    }

    // MARK: Intended text

    /// Fills `intendedText` with preset `index` and switches to preset mode. A custom sentence the
    /// user typed is kept and comes back in custom mode.
    func selectPreset(_ index: Int) {
        guard !isRecording, TouchProfilingPresets.sentences.indices.contains(index) else { return }
        if textMode == .custom { customIntendedText = intendedText }
        presetIndex = index
        textMode = .preset
        intendedText = TouchProfilingPresets.sentences[index]
    }

    /// Switches mode: preset mode shows the selected preset; custom mode restores the user's text.
    func setTextMode(_ mode: TextMode) {
        guard !isRecording, mode != textMode else { return }
        switch mode {
        case .preset:
            selectPreset(presetIndex)
        case .custom:
            textMode = .custom
            intendedText = customIntendedText
        }
    }

    /// Recording with no tap yet: the keyboard is not Taipo, or Full Access is off.
    var showsKeyboardGuidance: Bool { isRecording && liveTapCount == 0 }
    var hasResult: Bool { !isRecording && stats.tapCount > 0 }
    /// Also after a clear that failed: the button stays for the next try.
    var canClear: Bool { hasResult || (!isRecording && (hasLeftoverFiles || clearError != nil)) }

    /// What the dialog of 「清除結果」 says it deletes.
    var clearMessage: String {
        let files = [hasResult ? "這次的落點" : nil, hasLeftoverFiles ? "之前留下的觸控測試檔案" : nil].compactMap { $0 }
        return "會清除" + (files + ["這一頁填的文字和「打字習慣」"]).joined(separator: "、") + "，無法復原。握法和選好的內建例句會保留"
    }

    // MARK: Recording

    func startRecording() {
        guard !isRecording else { return }
        guard let bridge else {
            errorMessage = "無法存取 App Group，請重新安裝 Taipo"
            return
        }
        let date = now()
        do {
            lock = try bridge.startSession(now: date.timeIntervalSince1970, fieldID: testFieldID)
        } catch {
            errorMessage = "無法開始錄製：\(error.localizedDescription)"
            return
        }
        ownSessionID = lock?.sessionID
        metadata = makeMetadata(activeModelVariant, date)
        layoutAlignment = settings.zhuyinLayoutAlignment
        errorMessage = nil
        clearError = nil
        touchCounts = nil
        stopReason = nil
        analysis = TouchProfilingAnalysis(events: [])
        stats = .empty
        liveTapCount = 0
        isRecording = true
        startTimers()
    }

    /// Clears the lock first, so the keyboard stops at once, then reads and analyzes the taps.
    func stopRecording(_ reason: TouchProfilingStopReason = .user) {
        guard isRecording else { return }
        stopReason = reason
        stopTimers()
        isRecording = false
        guard let bridge, let lock else { return }
        if !bridge.clearLock(of: lock.sessionID) {
            testFieldID = UUID().uuidString
            errorMessage = "錄製已停止，但還有檔案沒刪掉，按「清除結果」再試一次"
        }
        let taps = bridge.readTaps(sessionID: lock.sessionID)
        touchCounts = bridge.readTouchCounts(sessionID: lock.sessionID)
        bridge.deleteEvents(of: lock.sessionID)
        analysis = TouchProfilingAnalysis(taps: taps, startedAt: lock.startedAt)
        stats = analysis.stats()
        liveTapCount = analysis.tapCount
        self.lock = nil
        findLeftoverFiles()
    }

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    /// Refreshes the lock; stops when that fails, for example because another sandbox or a cleanup removed it.
    func heartbeatTick() {
        guard isRecording, let lock else { return }
        switch bridge?.refreshLock(sessionID: lock.sessionID, now: now().timeIntervalSince1970) {
        case let .success(next)?: self.lock = next
        case let .failure(reason)?: stopRecording(reason)
        case nil: stopRecording(.other)
        }
    }

    func pollTick() {
        guard isRecording, let bridge, let lock else { return }
        let count = bridge.readTaps(sessionID: lock.sessionID).count
        if count != liveTapCount { liveTapCount = count }
    }

    /// Spec 055 Behavior 3: recording only while the sandbox is in the foreground.
    /// On the way to the background `.inactive` comes first and ends the recording; the reason follows.
    func handleScenePhase(isActive: Bool, isBackground: Bool = false) {
        if isActive {
            isLeavingFront = false
        } else if isRecording {
            stopRecording(isBackground ? .appBackground : .appInactive)
            isLeavingFront = true
        } else if isBackground, isLeavingFront, stopReason == .appInactive {
            stopReason = .appBackground
        }
    }

    // MARK: Files (Spec 055 Behavior 12)

    /// Page opened, or a recording stopped. Only looks: 「清除結果」 deletes.
    func findLeftoverFiles() {
        hasLeftoverFiles = !isRecording && (bridge?.hasFiles(own: ownSessionID, now: now().timeIntervalSince1970) == true || reportFiles.hasFiles)
    }

    /// Page closed: stop and delete the files of this version. The file of a running share goes in
    /// `shareFinished(_:)`. Files of an older version wait for 「清除結果」.
    func teardown() {
        stopRecording(.pageClosed)
        stopTimers()
        try? bridge?.deleteAllFiles(own: ownSessionID, now: now().timeIntervalSince1970)
        if share == nil { try? reportFiles.deleteShared() }
    }

    /// Deletes every file first. The result and all text of the user leave the screen only when they are all gone.
    func clearResult() {
        guard !isRecording else { return }
        guard share == nil else {
            clearError = "報告還在分享，分享完再清除"
            return
        }
        defer { findLeftoverFiles() }
        do {
            try deleteFiles()
        } catch {
            clearError = bridge == nil ? "讀不到 Taipo 的共用資料，還沒清除。重新打開 Taipo，再按一次「清除結果」" : "檔案還沒刪完，再按一次「清除結果」"
            return
        }
        clearError = nil
        errorMessage = nil
        touchCounts = nil
        stopReason = nil
        analysis = TouchProfilingAnalysis(events: [])
        stats = .empty
        liveTapCount = 0
        testText = ""
        userNote = ""
        typingHabit = nil
        customTypingHabit = ""
        customIntendedText = "" // also when a built-in sentence is on screen
        if textMode == .custom { intendedText = "" }
    }

    /// Tries every place, also after one failed, then throws the first failure.
    private func deleteFiles() throws {
        var failure: Error?
        func attempt(_ delete: () throws -> Void) {
            do { try delete() } catch { failure = failure ?? error }
        }
        attempt {
            guard let bridge else { throw CocoaError(.fileReadUnknown) } // nobody knows what is in the folder
            try bridge.deleteAllFiles(own: ownSessionID, now: now().timeIntervalSince1970)
        }
        attempt { try reportFiles.deleteShared() }
        attempt { try reportFiles.deleteOldVersionFiles() }
        if let failure { throw failure }
    }

    // MARK: Share

    struct Share: Identifiable {
        let id = UUID()
        let fileURL: URL
        let report: TouchProfilingReport
    }

    /// Writes the JSON file for the system share sheet.
    func startSharing(_ export: Export) throws {
        guard share == nil else { return }
        share = Share(fileURL: try reportFiles.writeShared(export.jsonData, fileName: export.fileName), report: export.report)
    }

    /// The system is done with the file of share `id`.
    func shareFinished(_ id: UUID) {
        guard share?.id == id else { return }
        share = nil
        try? reportFiles.deleteShared()
    }

    // MARK: Export

    struct Export {
        let session: TouchProfilingSession
        let report: TouchProfilingReport
        let fileName: String
        let jsonData: Data
    }

    /// Builds the JSON session and the fixed-template report in memory.
    func makeExport() throws -> Export {
        let meta = metadata ?? makeMetadata(activeModelVariant, now())
        let session = analysis.buildSession(
            metadata: meta,
            gripMode: gripMode,
            typingHabit: typingHabit,
            typingHabitCustom: customTypingHabit,
            layoutAlignment: layoutAlignment,
            touchCounts: touchCounts,
            stopReason: stopReason,
            intendedText: intendedText,
            userNote: userNote
        )
        let fileName = TouchProfilingReportFiles.fileName(for: session)
        let data = try session.encodedJSONData(prettyPrinted: true)
        return Export(
            session: session,
            report: TouchProfilingReport(session: session, stats: stats, attachmentFileName: fileName),
            fileName: fileName,
            jsonData: data
        )
    }

    // MARK: Timers

    private func startTimers() {
        stopTimers()
        // `.common` keeps the heartbeat alive while the user scrolls the sandbox.
        let heartbeat = Timer(timeInterval: TouchProfilingAppGroupBridge.heartbeatInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.heartbeatTick() }
        }
        let poll = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollTick() }
        }
        RunLoop.main.add(heartbeat, forMode: .common)
        RunLoop.main.add(poll, forMode: .common)
        heartbeatTimer = heartbeat
        pollTimer = poll
    }

    private func stopTimers() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
        pollTimer?.invalidate()
        pollTimer = nil
    }
}
