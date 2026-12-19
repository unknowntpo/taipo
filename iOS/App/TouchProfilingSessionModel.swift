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

    let activeModelVariant: IOSKey2TextModelVariant
    /// Zhuyin row alignment the keyboard used while recording (read when recording starts).
    @Published private(set) var layoutAlignment: IOSZhuyinLayoutAlignment

    private let settings: IOSKey2TextSettings

    private let bridge: TouchProfilingAppGroupBridge?
    private let now: () -> Date
    private let makeMetadata: @MainActor (IOSKey2TextModelVariant, Date) -> TouchProfilingSessionMetadata
    private(set) var lock: TouchProfilingRecordingLock?
    private var metadata: TouchProfilingSessionMetadata?
    private var heartbeatTimer: Timer?
    private var pollTimer: Timer?

    static let pollInterval: TimeInterval = 0.5

    init(
        bridge: TouchProfilingAppGroupBridge? = .appGroup(),
        settings: IOSKey2TextSettings = IOSKey2TextSettings(),
        now: @escaping () -> Date = Date.init,
        makeMetadata: @escaping @MainActor (IOSKey2TextModelVariant, Date) -> TouchProfilingSessionMetadata = {
            TouchProfilingSessionMetadata.current(activeModel: $0, now: $1)
        }
    ) {
        self.bridge = bridge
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

    // MARK: Recording

    func startRecording() {
        guard !isRecording else { return }
        guard let bridge else {
            errorMessage = "無法存取 App Group，請重新安裝 Taipo"
            return
        }
        let date = now()
        do {
            lock = try bridge.startSession(now: date.timeIntervalSince1970)
        } catch {
            errorMessage = "無法開始錄製：\(error.localizedDescription)"
            return
        }
        metadata = makeMetadata(activeModelVariant, date)
        layoutAlignment = settings.zhuyinLayoutAlignment
        errorMessage = nil
        analysis = TouchProfilingAnalysis(events: [])
        stats = .empty
        liveTapCount = 0
        isRecording = true
        startTimers()
    }

    /// Clears the lock first, so the keyboard stops at once, then reads and analyzes the taps.
    func stopRecording() {
        guard isRecording else { return }
        stopTimers()
        isRecording = false
        bridge?.clearLock()
        guard let bridge, let lock else { return }
        let taps = bridge.readTaps(sessionID: lock.sessionID)
        bridge.deleteEvents()
        analysis = TouchProfilingAnalysis(taps: taps, startedAt: lock.startedAt)
        stats = analysis.stats()
        liveTapCount = analysis.tapCount
        self.lock = nil
    }

    func toggleRecording() {
        isRecording ? stopRecording() : startRecording()
    }

    /// Refreshes the lock; stops when the lock vanished (another sandbox or a cleanup removed it).
    func heartbeatTick() {
        guard isRecording, let lock else { return }
        if let next = bridge?.heartbeat(sessionID: lock.sessionID, now: now().timeIntervalSince1970) {
            self.lock = next
        } else {
            stopRecording()
        }
    }

    func pollTick() {
        guard isRecording, let bridge, let lock else { return }
        let count = bridge.readTaps(sessionID: lock.sessionID).count
        if count != liveTapCount { liveTapCount = count }
    }

    /// Spec 055 Behavior 3: recording only while the sandbox is in the foreground.
    func handleScenePhase(isActive: Bool) {
        if !isActive { stopRecording() }
    }

    /// Sheet closed: stop and remove every App Group file.
    func teardown() {
        stopRecording()
        stopTimers()
        bridge?.clearLock()
        bridge?.deleteEvents()
    }

    func clearResult() {
        analysis = TouchProfilingAnalysis(events: [])
        stats = .empty
        liveTapCount = 0
        testText = ""
    }

    // MARK: Export

    struct Export {
        let session: TouchProfilingSession
        let report: TouchProfilingReport
        let fileName: String
        let fileURL: URL
        let jsonData: Data
    }

    /// Builds the JSON session, the fixed-template report, and its temporary file.
    func makeExport() throws -> Export {
        let meta = metadata ?? makeMetadata(activeModelVariant, now())
        let session = analysis.buildSession(
            metadata: meta,
            gripMode: gripMode,
            typingHabit: typingHabit,
            typingHabitCustom: customTypingHabit,
            layoutAlignment: layoutAlignment,
            intendedText: intendedText,
            userNote: userNote
        )
        let fileName = TouchProfilingFileExporter.fileName(for: session)
        let data = try session.encodedJSONData(prettyPrinted: true)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try data.write(to: url, options: .atomic)
        return Export(
            session: session,
            report: TouchProfilingReport(session: session, stats: stats, attachmentFileName: fileName),
            fileName: fileName,
            fileURL: url,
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
