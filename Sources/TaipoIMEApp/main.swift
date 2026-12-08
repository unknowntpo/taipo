import AppKit
import Carbon
import InputMethodKit
import os
import TaipoCore
import TaipoIME
import TaipoKey2Text
import TaipoVoice

let log = Logger(subsystem: "com.unknowntpo.inputmethod.Taipo", category: "app")
/// Spec 012 Behavior 9: non-content voice diagnostics only; never recognized text or audio.
let voiceLog = Logger(subsystem: "com.unknowntpo.inputmethod.Taipo", category: "voice")

/// Process-wide state shared by every client's controller.
enum AppState {
    static var candidates: IMKCandidates!
    static let shiftTap = ShiftTapDetector()
    /// Spec 013: one mode for the whole input method; each client's session follows it on activation.
    static var englishMode = false

    /// Loaded once at launch; a failure leaves every controller in pass-through mode (Spec 002 I13).
    static let decoder: Result<Decoder, Error> = {
        let start = Date()
        let result = Result<Decoder, Error> {
            guard let zh = Bundle.main.url(forResource: "zh", withExtension: "tsv"),
                  let en = Bundle.main.url(forResource: "en", withExtension: "tsv")
            else { throw LexiconError.unreadable(Bundle.main.bundleURL) }
            return try Decoder(lexicon: Lexicon(zhURL: zh, enURL: en), userDictionaryURL: UserDictionaryStore.defaultURL)
        }
        switch result {
        case let .success(decoder):
            log.notice("lexicon loaded in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            for line in decoder.diagnostics { log.error("\(line, privacy: .public)") }
        case let .failure(error):
            log.error("lexicon failed to load: \(String(describing: error), privacy: .public)")
        }
        return result
    }()
}

/// Spec 043 Behavior 8, 12: the Key2Text helper client exists while the switch is on; turning the
/// switch off ends the helper.
@MainActor
enum Key2TextState {
    static var client: Key2TextHelperClient?
    /// The last failure logged; a repeat is not logged again until a success (KX24: one line per change).
    static var lastFailure: String?

    static func logFailure(_ error: Key2TextClientError) {
        let line: String
        switch error {
        case .restartGate: line = "key2text skipped: restart gate closed (120 s after a helper failure)"
        case .helperFailed, .spawnFailed: line = "key2text failed: \(error); helper ended, restart gate closed for 120 s"
        default: line = "key2text failed: \(error)"
        }
        guard line != lastFailure else { return }
        lastFailure = line
        log.notice("\(line, privacy: .public)")
    }

    static func refresh() {
        if Key2TextSettings.isEnabled() {
            guard client == nil else { return }
            client = Key2TextHelperClient(configuration: .init(
                executableURL: Key2TextSettings.bundledExecutableURL(appBundle: Bundle.main.bundleURL),
                modelDirectory: Key2TextModelFiles.defaultDirectory()))
            log.notice("key2text on")
        } else if let current = client {
            current.shutdown()
            client = nil
            log.notice("key2text off")
        }
    }
}

/// Spec 044 Behavior 1, 6: the recorder exists only while the typing trace switch is on. It never
/// records while secure input (a password field) is on.
@MainActor
enum TypingTraceState {
    static var recorder: TypingTraceRecorder?

    static func refresh() {
        if TypingTraceSettings.isEnabled() {
            guard recorder == nil else { return }
            recorder = TypingTraceRecorder(directory: TypingTraceSettings.defaultDirectory(),
                                           isSecureInput: { IsSecureEventInputEnabled() })
            log.notice("typing trace on")
        } else if let current = recorder {
            current.close()
            recorder = nil
            log.notice("typing trace off")
        }
    }

    nonisolated static func modifiers(_ flags: NSEvent.ModifierFlags) -> Int {
        (flags.contains(.shift) ? TypingTraceModifiers.shift : 0) | (flags.contains(.control) ? TypingTraceModifiers.control : 0)
            | (flags.contains(.option) ? TypingTraceModifiers.option : 0) | (flags.contains(.command) ? TypingTraceModifiers.command : 0)
    }
}

/// Spec 012: the microphone and the whisper.cpp model are shared by every client's controller.
/// The model loads only while voice input is available (switch on, model installed) and is freed
/// when the switch goes off (W9).
@MainActor
enum VoiceState {
    static let microphone = MicrophoneRecorder()
    /// Spec 027: the output device is muted while the microphone records. The marker lives in the
    /// IME's standard defaults: only this process writes or reads it, and inside the IME
    /// `DecisionSettings.sharedDefaults` is that same domain anyway.
    static let outputMute = CoreAudioOutputMute()
    static let recorder = MutingRecorder(wrapping: microphone, device: outputMute, defaults: .standard,
                                         onEvent: logOutputMute)
    static let whisper = WhisperRecognizer()
    /// Spec 033 Stage 2: SenseVoice runs in `Contents/Helpers/TaipoVoiceHelper`, a process that is
    /// killed and reaped on idle, switch and master-switch off (Behavior 2, 12). Selection, the
    /// router gate and preview admission are unchanged. `helper_launch`/`helper_exit` go to the same
    /// voice log (Behavior 11).
    static let senseVoice = SenseVoiceRecognizer(
        makeBackend: SenseVoiceRecognizer.helperBackendFactory(
            VoiceHelperConfiguration(executableURL: VoiceHelperConfiguration.bundledExecutableURL(appBundle: Bundle.main.bundleURL)),
            onLog: { message in voiceLog.notice("\(message, privacy: .public)") }
        ),
        onLog: { message in
            voiceLog.notice("\(message, privacy: .public)")
        }
    )
    static let recognizer = VoiceRecognizerRouter(
        breeze: whisper,
        senseVoice: senseVoice,
        qwen: qwen,
        qwen1p7B: qwen1p7B,
        selectedEngine: { VoiceSettings.selectedEngine() },
        isVoiceEnabled: { VoiceSettings.isEnabled() },
        isBreezeInstalled: { VoiceSettings.isModelInstalled() },
        onLog: { message in
            voiceLog.notice("\(message, privacy: .public)")
        }
    )
    /// Spec 034 Stage 2: Qwen3-ASR 0.6B runs in `Contents/Helpers/TaipoQwenHelper` (protocol version 2),
    /// on the same helper lifecycle as SenseVoice. Selected only under the experimental flag with
    /// `voiceExperimentalEngine` = Qwen; the model is read from Application Support, never downloaded.
    static let qwen = Qwen3ASRRecognizer(
        engine: .qwen3ASR,
        helper: VoiceHelperConfiguration(executableURL: VoiceHelperConfiguration.bundledQwenExecutableURL(appBundle: Bundle.main.bundleURL)),
        onLog: { message in voiceLog.notice("\(message, privacy: .public)") }
    )
    /// Spec 045 (2026-12-04): macOS Qwen3-ASR 1.7B 4-bit option with prompt hotword context enabled.
    static let qwen1p7B = Qwen3ASRRecognizer(
        engine: .qwen3ASR1p7B,
        helper: VoiceHelperConfiguration(executableURL: VoiceHelperConfiguration.bundledQwenExecutableURL(appBundle: Bundle.main.bundleURL)),
        onLog: { message in voiceLog.notice("\(message, privacy: .public)") }
    )

    /// Spec 012 W3 + Spec 030 Behavior 6 / Z9: intercept right Shift whenever voice input is enabled
    /// and either experimental SenseVoice is selected (so missing runtime/model surfaces the 2 s error
    /// bar without silently falling back to Breeze) or the default Breeze model is installed.
    static var isSessionAvailable: Bool {
        VoiceSettings.isEnabled() && (VoiceSettings.isExperimentalSenseVoiceEnabled() || VoiceSettings.isModelInstalled())
    }

    /// Spec 027 Behavior 8: only the event name; never a device name or UID.
    static func logOutputMute(_ event: OutputMuteEvent) {
        voiceLog.notice("output \(String(describing: event), privacy: .public)")
    }

    static func refresh() {
        if VoiceSettings.isAvailable() {
            // Spec 027 H21: the first CoreAudio query in a process takes about 100 ms; pay it on a
            // background queue now, not on the first recording. Read-only: nothing is muted. A
            // separate instance, because the adapter holds no state and is not shared across threads.
            DispatchQueue.global(qos: .utility).async {
                let warmUp = CoreAudioOutputMute()
                _ = warmUp.defaultOutputUID().flatMap { warmUp.isMuted(uid: $0) }
            }
        }
        Task { @MainActor in
            await recognizer.refresh()
        }
    }
}

/// Lets a `VoiceSession` drive one controller's client without the controller conforming itself.
@MainActor
final class VoiceBridge: VoiceHost {
    weak var controller: TaipoInputController?
    weak var session: VoiceSession?
    func commitComposition() { controller?.commitForVoice() }
    func showVoiceBar(_ bar: VoiceBar) {
        if case let .error(message) = bar {
            let line = VoicePrivacyLog.errorShownEvent(message)
            voiceLog.notice("\(line, privacy: .public)")
        }
        VoiceBarPanel.show(bar, session: session, client: controller?.voiceClient)
    }
    func insertVoiceText(_ text: String) { controller?.insertForVoice(text) }
}

@objc(TaipoInputController)
final class TaipoInputController: IMKInputController {
    private lazy var router = KeyRouter { [unowned self] in
        let session = CompositionSession(
            decoder: try AppState.decoder.get(),
            wholeSentenceKey2Text: { MainActor.assumeIsolated { Key2TextState.client != nil } },
            isSecureInput: { IsSecureEventInputEnabled() },
            vimEditNavigation: { ReviewSettings.isVimEditNavigationEnabled() },
            keepPunctuationInComposition: { ReviewSettings.isKeepPunctuationInCompositionEnabled() }
        )
        // Spec 040 Behavior 6: the character before the cursor; nil when the client does not report text.
        session.precedingCharacter = { [weak self] in self?.client().flatMap { Self.textBeforeCursor($0).last } }
        // Spec 048 Behavior 2: preceding text for context-bound personal memory lookup; "" when unavailable.
        session.precedingText = { [weak self] in self?.client().map { Self.textBeforeCursor($0) } ?? "" }
        // Notify Settings app with zero-payload distributed notification so personal memory refreshes live (SL17).
        session.onPersonalMemoryUpdated = { UserDictionaryStore.postUpdated() }
        return session
    }
    /// Whether the client currently shows marked text; avoids redundant empty updates.
    private var showsMarkedText = false
    /// Monotonic generation incremented on every `apply` so deferred `IMKCandidates` highlight syncs
    /// never apply stale row indices after a newer keystroke.
    private var candidateApplyGeneration: UInt64 = 0
    /// Cached candidate window state so cycling within the same segment & page calls only
    /// `selectCandidate` instead of `update()`/`show()`, avoiding XPC row-0 blue-bar resets.
    private var isCandidateWindowShown = false
    private var lastCandidateWindowPage: [String] = []
    private var lastCandidateWindowCursor: Int?

    // MARK: Spec 012 voice input
    /// The client that sent the last right-Shift event; used when `client()` is nil at insert time.
    private(set) var voiceClient: IMKTextInput?
    private var voiceSession: VoiceSession?
    private var voiceBridge: VoiceBridge?

    @MainActor private var voice: VoiceSession {
        if let voiceSession { return voiceSession }
        let session = VoiceSession(
            recorder: VoiceState.recorder, recognizer: VoiceState.recognizer,
            isAvailable: { VoiceState.isSessionAvailable },
            schedule: { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { work() } }
            },
            now: { ProcessInfo.processInfo.systemUptime })
        let bridge = VoiceBridge()
        bridge.controller = self
        bridge.session = session
        session.host = bridge
        // Spec 031 Behavior 11: one non-content line per recording; never preview or final text.
        session.onPreviewSummary = { summary in
            let line = VoicePrivacyLog.previewSummary(backend: VoiceSettings.selectedEngine(), summary)
            voiceLog.notice("\(line, privacy: .public)")
        }
        session.onReport = { report in
            let backend = VoiceSettings.selectedEngine().rawValue
            voiceLog.notice("""
                backend=\(backend, privacy: .public) recognition done in \(report.recognitionSeconds, format: .fixed(precision: 2), privacy: .public) s, \
                audio \(report.audioSeconds, format: .fixed(precision: 1), privacy: .public) s, \
                \(report.text?.count ?? 0, privacy: .public) chars, error \(report.error != nil ? "failed" : "none", privacy: .public)
                """)
            guard InspectorFeed.isEnabled() else { return }
            let note = String(format: "音長 %.1f 秒，辨識 %.2f 秒：", report.audioSeconds, report.recognitionSeconds)
                + (report.error.map { "失敗（\($0)）" } ?? (report.text?.isEmpty == false ? report.text! : "（空）"))
            InspectorFeed.publish(InspectorEvent(kind: .voice, keys: "", rows: [], chosen: nil,
                                                 millis: report.recognitionSeconds * 1000, note: note))
        }
        voiceSession = session
        voiceBridge = bridge
        return session
    }

    /// Right Shift alone is the trigger (Behavior 1). `flagsChanged` is always passed on so the app
    /// keeps an accurate modifier state; voice input only watches it.
    private func handleVoiceFlags(_ event: NSEvent, client: IMKTextInput?) {
        let mapped = RightShift.event(keyCode: event.keyCode, flags: event.modifierFlags.rawValue)
        if mapped != .otherKey { voiceClient = client }
        MainActor.assumeIsolated {
            let voice = self.voice
            if mapped != .otherKey { self.cancelPendingRerank() }
            let handled = voice.handle(mapped)
            if voice.state != .idle { self.cancelPendingRerank() }
            guard mapped != .otherKey else { return }
            voiceLog.notice("""
                trigger \(mapped == .triggerDown ? "down" : "up", privacy: .public), handled \(handled, privacy: .public), \
                state \(String(describing: voice.state), privacy: .public), \
                client \(client?.bundleIdentifier() ?? "nil", privacy: .public)
                """)
        }
    }

    func commitForVoice() {
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        guard let client = client() else { return }
        apply(Response(consumed: true, commit: router.session?.commitComposition()), client: client)
    }

    /// Behavior 5. Voice input sets no marked text (Behavior 8); `commitForVoice` has already
    /// replaced any composition. The replacement range is {NSNotFound, 0}, "insert at the selection".
    func insertForVoice(_ text: String) {
        let current = client()
        let target = current ?? voiceClient
        voiceLog.notice("""
            insert called, client() nil \(current == nil, privacy: .public), \
            client \(target?.bundleIdentifier() ?? "nil", privacy: .public), \
            marked text shown \(self.showsMarkedText, privacy: .public), \(text.count, privacy: .public) chars
            """)
        guard let target else { return }
        target.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        showsMarkedText = false
    }

    override func recognizedEvents(_ sender: Any!) -> Int {
        Int(NSEvent.EventTypeMask.keyDown.rawValue | NSEvent.EventTypeMask.flagsChanged.rawValue)
    }

    override func handle(_ event: NSEvent!, client sender: Any!) -> Bool {
        guard let event else { return false }
        if event.type == .flagsChanged {
            handleVoiceFlags(event, client: sender as? IMKTextInput)
            if let client = sender as? IMKTextInput { handleShift(event, client: client) }
            return false
        }
        guard event.type == .keyDown, let client = sender as? IMKTextInput else { return false }
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        AppState.shiftTap.otherKey()
        if MainActor.assumeIsolated({ voice.handle(event.keyCode == 53 ? .escape : .otherKey) }) { return true }
        // Spec 044 Behavior 2–5: the trace sees the key and the state before it; the router decides after.
        let trace = MainActor.assumeIsolated { TypingTraceState.recorder }
        let traceKeys = router.session?.buffer ?? ""
        var traceRows = trace == nil ? [] : TypingTraceRecord.rows(router.session?.candidates ?? [])
        if let trace {
            let mods = TypingTraceState.modifiers(event.modifierFlags)
            if TypingTraceHotkey.isFlag(code: Int(event.keyCode), mods: mods) {
                // Behavior 5: the key is taken, and 「記」 shown, only when the flag was written.
                if trace.record(.flag(keys: traceKeys, marked: router.session?.markedText ?? "", rows: traceRows)) {
                    MainActor.assumeIsolated { ModeHUD.show("記", near: client) }
                    return true
                }
            }
            trace.record(.key(code: Int(event.keyCode), mods: mods, composing: !traceKeys.isEmpty))
        }
        let key = Self.key(for: event)
        if finishKey2TextBeforeCommitIfNeeded(for: key), trace != nil {
            // Spec 043 Behavior 10 + Spec 044 Behavior 3: refresh candidate rows after commit-wait
            // inserts a Key2Text answer so `rows` and `chosen` reflect what was actually committed.
            traceRows = TypingTraceRecord.rows(router.session?.candidates ?? [])
        }
        let started = Date()
        let response = router.handle(key)
        let millis = Date().timeIntervalSince(started) * 1000
        if let trace, let text = response.commit {
            trace.record(.commit(keys: traceKeys, text: text, rows: traceRows, how: "key", rest: router.session?.buffer ?? ""))
        }
        apply(response, client: client)
        Self.inspect(.decode, session: router.session, millis: millis)
        if let text = response.commit { Self.inspect(.commit, session: router.session, millis: 0, note: text) }
        schedulePause(client: client)
        return response.consumed
    }

    /// Spec 043 Behavior 10 (FK3 exception): only Enter and punctuation may wait up to 200 ms when
    /// Key2Text is on and there is no model result yet for the current buffer; on timeout or
    /// failure, commit what is already shown (fail-open). Regular typing keys never wait.
    @discardableResult
    private func finishKey2TextBeforeCommitIfNeeded(for key: Key) -> Bool {
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        guard let session = router.session,
              let helper = MainActor.assumeIsolated({ Key2TextState.client }) else { return false }
        let buffer = session.key2TextInput
        let prevFirst = session.candidates.first?.text
        // Spec 044 Behavior 6: decided now, when the keys are sent, not when the answer arrives.
        let traceClean = MainActor.assumeIsolated { TypingTraceState.recorder?.bufferIsClean ?? false }
        let outcome = Key2TextPolicy.finishBeforeCommit(
            for: key,
            session: session,
            cancelPause: { pauseWork?.cancel() },
            convertSync: {
                if key == .tab || (key == .enter && session.willEnterReviewOnEnter) {
                    return helper.convertSync($0, maxCandidates: Key2TextPolicy.pauseMaxCandidates, timeout: $1)
                }
                return helper.convertSync($0, timeout: $1)
            }
        )
        return MainActor.assumeIsolated {
            guard Key2TextState.client === helper else { return false }
            switch outcome {
            case .skipped:
                return false
            case let .inserted(answer):
                Key2TextState.lastFailure = nil
                let inserted = !answer.text.isEmpty && prevFirst != answer.text && session.candidates.first?.text == answer.text
                if traceClean {
                    TypingTraceState.recorder?.record(.key2text(keys: buffer, text: answer.text,
                                                                helperMs: answer.helperMs, inserted: inserted))
                }
                log.notice("key2text commit-wait inserted \(session.markedText, privacy: .private) helper \(answer.helperMs, format: .fixed(precision: 1)) ms round trip \(answer.roundTripMs, format: .fixed(precision: 1)) ms")
                return true
            case .failed(.displayTimeout):
                log.notice("key2text commit-wait timed out after 200 ms; failing open")
                return false
            case .failed(.superseded):
                return false
            case let .failed(error):
                Key2TextState.logFailure(error)
                return false
            }
        }
    }

    /// Spec 013: a lone left-Shift tap flips English mode (shared by every client, Behavior 4).
    /// Right Shift is left to Spec 012 voice input.
    private func handleShift(_ event: NSEvent, client: IMKTextInput) {
        guard let edge = ShiftTapDetector.leftShiftEdge(keyCode: event.keyCode, flags: event.modifierFlags.rawValue) else {
            AppState.shiftTap.otherKey()  // right Shift or another modifier: not a lone left-Shift tap
            return
        }
        guard let session = router.session else { return }
        guard AppState.shiftTap.shift(down: edge.down, at: event.timestamp, otherModifiers: edge.otherModifiers) else { return }
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        let trace = MainActor.assumeIsolated { TypingTraceState.recorder }
        let traceKeys = session.buffer
        let traceRows = trace == nil ? [] : TypingTraceRecord.rows(session.candidates)
        let text = session.toggleEnglishMode()
        if let text {
            trace?.record(.commit(keys: traceKeys, text: text, rows: traceRows, how: "shift", rest: session.buffer))
        }
        AppState.englishMode = session.isEnglishMode
        apply(Response(consumed: true, commit: text), client: client)
        let label = session.isEnglishMode ? "A" : "注"
        MainActor.assumeIsolated { ModeHUD.show(label, near: client) }
    }

    override func activateServer(_ sender: Any!) {
        super.activateServer(sender)
        if let session = router.session, session.isEnglishMode != AppState.englishMode { _ = session.toggleEnglishMode() }
    }

    override func commitComposition(_ sender: Any!) {
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        guard let client = sender as? IMKTextInput else { return }
        apply(Response(consumed: true, commit: router.session?.commitComposition()), client: client)
    }

    override func deactivateServer(_ sender: Any!) {
        MainActor.assumeIsolated {
            self.pauseWork?.cancel()
            self.cancelPendingRerank()
        }
        if let voiceSession {
            MainActor.assumeIsolated {
                if voiceSession.state != .idle {
                    voiceLog.notice("deactivateServer cancels voice input in state \(String(describing: voiceSession.state), privacy: .public)")
                }
                voiceSession.cancel()
            }
        }
        commitComposition(sender)
        AppState.candidates.hide()
        isCandidateWindowShown = false
        lastCandidateWindowPage = []
        lastCandidateWindowCursor = nil
    }

    override func candidates(_ sender: Any!) -> [Any]! {
        router.session?.visibleCandidates ?? []  // Spec 014: one page, so the window's 1–9 labels match digit keys
    }

    override func candidateSelected(_ candidateString: NSAttributedString!) {
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        guard let session = router.session, let client = self.client(),
              let index = selectedLine(matching: candidateString) else { return }
        let traceKeys = session.buffer
        let trace = MainActor.assumeIsolated { TypingTraceState.recorder }
        let traceRows = trace == nil ? [] : TypingTraceRecord.rows(session.candidates)
        let commit = session.select(index)
        if let text = commit {
            trace?.record(.commit(keys: traceKeys, text: text, rows: traceRows, how: "mouse", rest: session.buffer))
        }
        apply(Response(consumed: true, commit: commit), client: client)
    }

    override func candidateSelectionChanged(_ candidateString: NSAttributedString!) {
        // CompositionSession is the single source of truth for selection state: all keyboard
        // navigation is handled directly in `handle(_:client:)`, and mouse clicks arrive via
        // `candidateSelected(_:)`. macOS `IMKCandidates` runs out-of-process over XPC and
        // asynchronously delivers stale row-0 `candidateSelectionChanged` callbacks from `update()`
        // and `show()` on a later RunLoop turn (after `apply()` returns), which must never write
        // back into `session` and revert a user-selected segment (e.g. 已 -> 以).
    }

    @discardableResult
    private func syncCandidateHighlight(line: Int, text: String?) -> Bool {
        var identifier = AppState.candidates.candidateIdentifier(atLineNumber: line)
        if identifier == NSNotFound, let text {
            identifier = AppState.candidates.candidateStringIdentifier(text)
        }
        guard identifier != NSNotFound else { return false }
        let selected = AppState.candidates.selectCandidate(withIdentifier: identifier)
        let currentLine = AppState.candidates.lineNumberForCandidate(withIdentifier: AppState.candidates.selectedCandidate())
        return selected && currentLine == line
    }

    /// The session index of the window's selected line; text matching alone is ambiguous when two
    /// candidates display the same. The window shows one page (Spec 014), so lines are page-relative.
    private func selectedLine(matching candidate: NSAttributedString?) -> Int? {
        guard let session = router.session else { return nil }
        let line = AppState.candidates.lineNumberForCandidate(withIdentifier: AppState.candidates.selectedCandidate())
        let page = session.visibleCandidates
        if page.indices.contains(line), page[line] == candidate?.string {
            return session.pageStart + line
        }
        return page.firstIndex(of: candidate?.string ?? "").map { session.pageStart + $0 }
    }

    private func apply(_ response: Response, client: IMKTextInput) {
        candidateApplyGeneration &+= 1
        let generation = candidateApplyGeneration
        let none = NSRange(location: NSNotFound, length: NSNotFound)
        if let text = response.commit {
            client.insertText(text, replacementRange: none)
            showsMarkedText = false
        }
        updateMarkedText(client: client)
        for line in router.session?.takeDiagnostics() ?? [] { log.error("\(line, privacy: .public)") }

        // Stage 1 composing hides the candidate window; Stage 2 (review / segment edit) shows it.
        guard let session = router.session, session.showsCandidateWindow else {
            AppState.candidates.hide()
            isCandidateWindowShown = false
            lastCandidateWindowPage = []
            lastCandidateWindowCursor = nil
            return
        }
        let page = session.visibleCandidates
        let cursor = session.segmentCursor
        let line = session.currentIndex - session.pageStart
        let selectedText = page.indices.contains(line) ? page[line] : nil
        let needsReload = !isCandidateWindowShown || !AppState.candidates.isVisible() || page != lastCandidateWindowPage || cursor != lastCandidateWindowCursor
        if needsReload {
            AppState.candidates.update()
            AppState.candidates.show(kIMKLocateCandidatesBelowHint)
            isCandidateWindowShown = true
            lastCandidateWindowPage = page
            lastCandidateWindowCursor = cursor
            syncCandidateHighlight(line: line, text: selectedText)
            if line > 0 {
                for delay in [0.0, 0.03, 0.08] {
                    let work = { [weak self] in
                        guard let self, self.candidateApplyGeneration == generation,
                              let session = self.router.session, session.showsCandidateWindow,
                              session.currentIndex - session.pageStart == line else { return }
                        self.syncCandidateHighlight(line: line, text: selectedText)
                    }
                    if delay == 0.0 {
                        DispatchQueue.main.async(execute: work)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                    }
                }
            }
        } else {
            // Same segment & same page (e.g. 1–9 / Tab / ↓ / ↑ / j / k): skip update()/show() so
            // out-of-process IMKCandidates XPC never tears down or resets the blue highlight bar.
            syncCandidateHighlight(line: line, text: selectedText)
            for delay in [0.0, 0.03] {
                let work = { [weak self] in
                    guard let self, self.candidateApplyGeneration == generation,
                          let session = self.router.session, session.showsCandidateWindow,
                          session.currentIndex - session.pageStart == line else { return }
                    let currentLine = AppState.candidates.lineNumberForCandidate(withIdentifier: AppState.candidates.selectedCandidate())
                    if currentLine != line {
                        self.syncCandidateHighlight(line: line, text: selectedText)
                    }
                }
                if delay == 0.0 {
                    DispatchQueue.main.async(execute: work)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
                }
            }
        }
    }

    /// Spec 006 / Spec 043: after a 150 ms pause, run adaptive deepen search (rule engine) and,
    /// when Key2Text is on, ask the out-of-process CoreML helper for the whole sentence.
    /// A new key cancels the pending work; neither blocks a keystroke.
    private var pauseWork: DispatchWorkItem?
    /// Spec 050 (RR5, RR13): monotonic generation & handle for async warm Qwen `log P` reranking.
    /// Incremented and cancelled on any keystroke, voice trigger, commit, or deactivateServer.
    private var rerankGeneration: UInt64 = 0
    private var rerankTask: Task<Void, Never>?

    @MainActor
    private func cancelPendingRerank() {
        rerankGeneration &+= 1
        rerankTask?.cancel()
        rerankTask = nil
    }

    private func schedulePause(client: IMKTextInput) {
        pauseWork?.cancel()
        MainActor.assumeIsolated { self.cancelPendingRerank() }
        guard let session = router.session, !session.buffer.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated {
                let started = Date()
                let changed = session.deepen()
                if changed { self.apply(Response(consumed: true, commit: nil), client: client) }
                Self.inspect(.deepen, session: session, millis: Date().timeIntervalSince(started) * 1000,
                             note: changed ? "候選已更新" : "沒有變化")
                // Spec 043 Behavior 9–11 & Spec 046 Behavior 7: with Key2Text on, ask the
                // out-of-process CoreML helper for Beam=4 Top-4 candidates on pause.
                if let helper = Key2TextState.client {
                    guard !session.hasGeneratedForCurrentBuffer else { return }
                    guard Key2TextPolicy.shouldConvert(session) else { return }
                    let buffer = session.key2TextInput
                    // Spec 044 Behavior 6: decided now, when the keys are sent, not when the answer arrives.
                    let traceClean = TypingTraceState.recorder?.bufferIsClean ?? false
                    helper.convert(buffer, maxCandidates: Key2TextPolicy.pauseMaxCandidates) { [weak self] result in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                // Behavior 8: the switch went off (or on again) while the request ran.
                                guard let self, Key2TextState.client === helper else { return }
                                switch result {
                                case let .success(answer):
                                    Key2TextState.lastFailure = nil
                                    let inserted = session.insertGenerated(answer.candidateTexts, ifBuffer: buffer)
                                    if traceClean {
                                        TypingTraceState.recorder?.record(.key2text(keys: buffer, text: answer.text,
                                                                                    helperMs: answer.helperMs, inserted: inserted))
                                    }
                                    guard inserted else { return }
                                    log.notice("key2text inserted \(session.markedText, privacy: .private) (\(answer.candidates.count, privacy: .public) candidates) helper \(answer.helperMs, format: .fixed(precision: 1)) ms round trip \(answer.roundTripMs, format: .fixed(precision: 1)) ms")
                                    self.apply(Response(consumed: true, commit: nil), client: client)

                                    // Spec 050 (RR5, RR6, RR8, RR11, RR12, RR23): two-stage background
                                    // Qwen `log P` rerank only when Qwen 1.7B is already warm and voice is idle.
                                    let fixedCount = session.activeClauseFixedCount
                                    let skip = Key2TextRerankGate.preflight(
                                        session: session,
                                        candidates: answer.candidates,
                                        isRerankEnabled: Key2TextRerankSettings.isEnabled(),
                                        isVoiceAvailable: VoiceState.isSessionAvailable,
                                        selectedEngine: VoiceSettings.selectedEngine(),
                                        isQwenWarm: VoiceState.qwen1p7B.isLoaded,
                                        isQwenStarting: VoiceState.qwen1p7B.isStartingHelper,
                                        isVoiceIdle: (self.voiceSession?.state ?? .idle) == .idle,
                                        isSecureInputNow: IsSecureEventInputEnabled()
                                    )
                                    guard skip == nil else { return }
                                    self.cancelPendingRerank()
                                    let generation = self.rerankGeneration
                                    let candidateTexts = answer.candidateTexts
                                    let originalCandidates = answer.candidates
                                    self.rerankTask = Task { @MainActor [weak self] in
                                        let outcome = await VoiceState.recognizer.scoreCandidatesIfWarm(candidateTexts)
                                        guard let self,
                                              !Task.isCancelled,
                                              self.rerankGeneration == generation,
                                              Key2TextState.client === helper else { return }
                                        let (applied, line) = Key2TextRerankGate.finishAndApply(
                                            session: session,
                                            originalCandidates: originalCandidates,
                                            expectedBuffer: buffer,
                                            expectedFixedCount: fixedCount,
                                            isVoiceIdle: (self.voiceSession?.state ?? .idle) == .idle,
                                            isSecureInputNow: IsSecureEventInputEnabled(),
                                            outcome: outcome
                                        )
                                        log.notice("\(line, privacy: .public)")
                                        if applied {
                                            self.apply(Response(consumed: true, commit: nil), client: client)
                                        }
                                    }
                                case .failure(.superseded):
                                    break
                                case let .failure(error):
                                    Key2TextState.logFailure(error)
                                }
                            }
                        }
                    }
                    return
                }
            }
        }
        pauseWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    /// Spec 007: send one step to the Taipo app's live inspector (no-op while it is off).
    static func inspect(_ kind: InspectorEvent.Kind, session: CompositionSession?, millis: Double,
                        note: String? = nil, chosen: Int? = nil) {
        guard InspectorFeed.isEnabled(), let session else { return }
        InspectorFeed.publish(InspectorEvent(kind: kind, keys: session.buffer,
                                             rows: InspectorEvent.rows(from: session.candidates),
                                             chosen: chosen ?? (session.candidates.isEmpty ? nil : session.selectedIndex),
                                             millis: millis, note: note))
    }

    private static func textBeforeCursor(_ client: IMKTextInput) -> String {
        let cursor = client.selectedRange().location
        guard cursor != NSNotFound, cursor > 0 else { return "" }
        let start = max(0, cursor - 20)
        return client.attributedSubstring(from: NSRange(location: start, length: cursor - start))?.string ?? ""
    }

    /// Spec 036 Behavior 3 (OD6 A): one clause per segment; the current segment has a thick underline
    /// and the caret at its start, so the candidate window opens near it.
    private func updateMarkedText(client: IMKTextInput) {
        let session = router.session
        let marked = session?.markedText ?? ""
        guard !marked.isEmpty || showsMarkedText else { return }
        let none = NSRange(location: NSNotFound, length: NSNotFound)
        let length = marked.utf16.count
        let attributed = NSMutableAttributedString(string: marked, attributes: [
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .markedClauseSegment: 0,
        ])
        let ranges = session?.segmentRanges ?? []
        let current = session?.segmentCursor
        let caret = min(max(0, session?.markedCaretLocation ?? length), length)
        for (i, range) in ranges.enumerated() {
            let lower = min(range.lowerBound, length), upper = min(range.upperBound, length)
            guard upper > lower else { continue }
            let style: NSUnderlineStyle = i == current ? .thick : .single
            attributed.addAttributes([.underlineStyle: style.rawValue, .markedClauseSegment: i],
                                     range: NSRange(location: lower, length: upper - lower))
        }
        client.setMarkedText(attributed, selectionRange: NSRange(location: caret, length: 0), replacementRange: none)
        showsMarkedText = !marked.isEmpty
    }

    /// Maps an AppKit key event to the session's key vocabulary (Spec 002 Behavior 2–9, 14; Spec 040).
    static func key(for event: NSEvent) -> Key {
        if !event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return .other }
        switch event.keyCode {
        case 48: return event.modifierFlags.contains(.shift) ? .shiftTab : .tab
        case 49: return .space
        case 36, 76: return .enter
        case 53: return .escape
        case 51: return .backspace
        case 126: return .up
        case 125: return .down
        case 123: return .left
        case 124: return .right
        case 116: return .pageUp
        case 121: return .pageDown
        case 83: return .keypadDigit(1)
        case 84: return .keypadDigit(2)
        case 85: return .keypadDigit(3)
        case 86: return .keypadDigit(4)
        case 87: return .keypadDigit(5)
        case 88: return .keypadDigit(6)
        case 89: return .keypadDigit(7)
        case 91: return .keypadDigit(8)
        case 92: return .keypadDigit(9)
        default: break
        }
        // Keypad 0 and operators are not Zhuyin keys.
        if event.modifierFlags.contains(.numericPad) { return .other }
        if event.characters == "\u{19}" { return .shiftTab }
        if event.characters == "=" { return .equals }
        return Key.typed(event.characters)  // Spec 040 Behavior 1: Shift+, is `.punctuation("<")`
    }
}

/// Spec 012 Behavior 8: the floating bar. A borderless, non-activating panel that never takes focus
/// from the app: a flat pill with ✕ (cancel) and the waveform, a spinner with "Thinking…" while
/// recognizing, or one error line. It fades in and out; releasing right Shift finishes recording.
@MainActor
enum VoiceBarPanel {
    /// The session the ✕ button and the microphone levels go to.
    static weak var session: VoiceSession?
    static let height: CGFloat = 40
    /// Above the Dock, from the bottom of the screen's visible frame.
    static let bottomOffset: CGFloat = 15
    static let fadeDuration = 0.2
    static let resizeDuration = 0.25
    private static var panel: NSPanel?
    /// W18, W25: whether the bar is shown, and what a show or an ended fade-out does to the panel.
    private static var fade = BarFade()
    /// The running fade. The fade steps the window alpha itself, so a new fade cancels the old one
    /// and the last show or hide always writes the final alpha.
    private static var fadeTimer: Timer?
    private static let content = VoiceBarView(frame: NSRect(x: 0, y: 0, width: 120, height: height))

    static func show(_ bar: VoiceBar, session: VoiceSession?, client: IMKTextInput?) {
        guard bar != .hidden else {
            hide()
            return
        }
        self.session = session
        let panel = self.panel ?? make()
        let width = content.apply(bar)
        let opaque = panel.alphaValue == 1
        if fade.show(visible: panel.isVisible, opaque: opaque) == .fadeIn {
            let area = screen(for: client)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            panel.setFrame(NSRect(x: (area.midX - width / 2).rounded(), y: area.minY + bottomOffset,
                                  width: width, height: height), display: true)
            fadeIn(panel)
        } else if panel.frame.width != width {
            var frame = panel.frame
            frame.origin.x = (frame.midX - width / 2).rounded()
            frame.size.width = width
            NSAnimationContext.runAnimationGroup { context in
                context.duration = resizeDuration
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        }
    }

    private static func hide() {
        guard let panel, let token = fade.hide() else { return }
        fade(panel, to: 0) {
            switch fade.fadeOutEnded(token) {
            case .orderOut:
                panel.orderOut(nil)
                content.stopAnimations()
            case .restore:
                if !panel.isVisible || panel.alphaValue != 1 { fadeIn(panel) }
            case .ignore:
                break
            }
        }
    }

    private static func fadeIn(_ panel: NSPanel) {
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
        }
        fade(panel, to: 1)
    }

    /// Cancels any running fade and steps the alpha from its current value to `target` in `fadeDuration`.
    private static func fade(_ panel: NSPanel, to target: CGFloat, then completion: (@MainActor () -> Void)? = nil) {
        fadeTimer?.invalidate()
        let start = panel.alphaValue
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { timer in
            MainActor.assumeIsolated {
                let progress = min(1, (CACurrentMediaTime() - began) / fadeDuration)
                panel.alphaValue = start + (target - start) * progress
                guard progress >= 1, fadeTimer === timer else { return }
                timer.invalidate()
                fadeTimer = nil
                completion?()
            }
        }
        fadeTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The screen with the caret, else the one with the mouse.
    private static func screen(for client: IMKTextInput?) -> NSScreen? {
        var line = NSRect.zero
        if let client { _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &line) }
        let point = line != .zero ? NSPoint(x: line.midX, y: line.midY) : NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    private static func make() -> NSPanel {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 120, height: height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        p.isFloatingPanel = true
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.isMovable = false
        content.autoresizingMask = [.width, .height]
        p.contentView = content
        panel = p
        return p
    }
}

/// A button that acts on the first click although its window is never key.
final class FirstClickButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The pill: a flat surface in the system appearance with a 1 px hairline border and no shadow.
final class VoiceBarView: NSView {
    static let inset: CGFloat = 8, buttonSide: CGFloat = 24, gap: CGFloat = 10, trailing: CGFloat = 16
    static let labelPadding: CGFloat = 6
    private let cancel = FirstClickButton(frame: .zero)
    private let wave = WaveformView(frame: NSRect(x: 0, y: 0, width: WaveformView.width, height: WaveformView.height))
    private let spinner = NSProgressIndicator()
    private let working = NSTextField(labelWithString: "Thinking…")
    private let message = NSTextField(labelWithString: "")
    /// Spec 031: the preview text, one line after the waveform.
    private let preview = NSTextField(labelWithString: "")
    /// Spec 031 OD8: the listening width only grows within one recording.
    private var listeningWidth = VoiceBarWidth()
    /// The last preview text and its fitted line; the fit reruns only when the text changes, not on
    /// every 30 Hz level update.
    private var fitted = (text: "", line: "")
    private var bar = VoiceBar.hidden

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = VoiceBarPanel.height / 2
        layer?.borderWidth = 1
        layer?.masksToBounds = true
        cancel.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "取消")?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        cancel.imagePosition = .imageOnly
        cancel.isBordered = false
        cancel.wantsLayer = true
        cancel.layer?.cornerRadius = Self.buttonSide / 2
        cancel.toolTip = "取消"
        cancel.target = self
        cancel.action = #selector(cancelTapped)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for label in [working, message] {
            label.font = .systemFont(ofSize: 12)
            label.lineBreakMode = .byTruncatingTail
        }
        message.alignment = .center
        preview.font = .systemFont(ofSize: 12)
        preview.lineBreakMode = .byClipping  // VoicePreviewLine.fit already kept the end
        for view in [cancel, wave, spinner, working, message, preview] as [NSView] { addSubview(view) }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.98).cgColor
        layer?.borderColor = NSColor.separatorColor.cgColor
        cancel.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        cancel.contentTintColor = .secondaryLabelColor
        working.textColor = .labelColor
        message.textColor = .labelColor
        preview.textColor = .labelColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        wave.refreshColors()
    }

    /// Shows `bar` and returns the pill width it needs.
    func apply(_ bar: VoiceBar) -> CGFloat {
        self.bar = bar
        let leading = Self.inset + Self.buttonSide + Self.gap
        var width = leading + WaveformView.width + Self.trailing
        switch bar {
        case .hidden:
            break
        case .arming:
            wave.arm()
            listeningWidth.reset()
            preview.stringValue = ""
            fitted = ("", "")
            width = listeningWidth.width(needed: width)
        case let .listening(levels, text):
            wave.show(levels)
            // Spec 031 Behavior 5: keep the end of the text, start with … when it does not fit.
            // The label adds a few points of padding around its text; leave room for it.
            let maxText = VoiceBarWidth.maximum - width - Self.gap - Self.labelPadding
            if text != fitted.text {
                let font = preview.font ?? .systemFont(ofSize: 12)
                let line = VoicePreviewLine.fit(text, maxWidth: maxText) {
                    Double(($0 as NSString).size(withAttributes: [.font: font]).width.rounded(.up))
                }
                fitted = (text, line)
            }
            let line = fitted.line
            preview.stringValue = line
            let needed = line.isEmpty ? width : width + Self.gap + preview.intrinsicContentSize.width
            width = listeningWidth.width(needed: min(needed, VoiceBarWidth.maximum))
        case .recognizing:
            width = leading + 16 + 6 + working.intrinsicContentSize.width + Self.trailing
        case let .error(text):
            message.stringValue = "⚠︎ " + text
            width = min(560, max(160, message.intrinsicContentSize.width + 32))
        }
        let isError: Bool = if case .error = bar { true } else { false }
        let isRecording: Bool = switch bar { case .arming, .listening: true; default: false }
        wave.isHidden = !isRecording
        if !isRecording { wave.stop() }
        if bar == .recognizing { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        spinner.isHidden = bar != .recognizing
        working.isHidden = bar != .recognizing
        message.isHidden = !isError
        preview.isHidden = !isRecording || preview.stringValue.isEmpty
        cancel.isHidden = isError
        needsLayout = true
        return width.rounded(.up)
    }

    func stopAnimations() {
        wave.stop()
        spinner.stopAnimation(nil)
    }

    override func layout() {
        super.layout()
        let h = bounds.height, side = Self.buttonSide
        cancel.frame = NSRect(x: Self.inset, y: (h - side) / 2, width: side, height: side)
        let x = Self.inset + side + Self.gap
        wave.frame = NSRect(x: x, y: (h - WaveformView.height) / 2, width: WaveformView.width, height: WaveformView.height)
        spinner.frame = NSRect(x: x, y: (h - 16) / 2, width: 16, height: 16)
        let labelHeight = working.intrinsicContentSize.height
        working.frame = NSRect(x: x + 16 + 6, y: (h - labelHeight) / 2,
                               width: max(0, bounds.width - x - 22 - Self.trailing + 2), height: labelHeight)
        message.frame = NSRect(x: 16, y: (h - labelHeight) / 2, width: max(0, bounds.width - 32), height: labelHeight)
        let previewX = x + WaveformView.width + Self.gap
        preview.frame = NSRect(x: previewX, y: (h - labelHeight) / 2,
                               width: max(0, bounds.width - previewX - Self.trailing), height: labelHeight)
    }

    @objc private func cancelTapped() { VoiceBarPanel.session?.cancel() }
}

/// Nine bars, one per band (W13). While arming (W16) they are muted grey with a pulse travelling
/// left to right; once levels arrive they follow the microphone.
final class WaveformView: NSView {
    static let count = VoiceSpectrum.bandCount
    static let barWidth: CGFloat = 4, gap: CGFloat = 3, height: CGFloat = 18, minimumBar: CGFloat = 3
    static let width = CGFloat(count) * barWidth + CGFloat(count - 1) * gap
    private var bars: [CALayer] = []
    private var isArming = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for i in 0..<Self.count {
            let bar = CALayer()
            bar.cornerRadius = Self.barWidth / 2
            bar.frame = Self.rect(i, height: Self.minimumBar)
            layer?.addSublayer(bar)
            bars.append(bar)
        }
        refreshColors()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func rect(_ i: Int, height: CGFloat) -> CGRect {
        CGRect(x: CGFloat(i) * (barWidth + gap), y: (Self.height - height) / 2, width: barWidth, height: height)
    }

    func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = (isArming ? NSColor.secondaryLabelColor : NSColor.labelColor).cgColor
            for bar in bars { bar.backgroundColor = color }
        }
    }

    func arm() {
        guard !isArming else { return }
        isArming = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        refreshColors()
        let start = CACurrentMediaTime()
        for (i, bar) in bars.enumerated() {
            bar.frame = Self.rect(i, height: 6)
            bar.opacity = 0.35
            let scale = CABasicAnimation(keyPath: "transform.scale.y")
            scale.fromValue = 0.55
            scale.toValue = 1.5
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.25
            fade.toValue = 0.7
            let pulse = CAAnimationGroup()
            pulse.animations = [scale, fade]
            pulse.duration = 0.45
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.beginTime = start + Double(i) * 0.075
            pulse.fillMode = .backwards
            bar.add(pulse, forKey: "arming")
        }
        CATransaction.commit()
    }

    func show(_ levels: [Float]) {
        if isArming { stop() }
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.08)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        for (i, bar) in bars.enumerated() {
            let level = i < levels.count ? CGFloat(levels[i]) : 0
            let h = max(Self.minimumBar, min(Self.height, Self.minimumBar + pow(level, 0.7) * (Self.height - Self.minimumBar)))
            bar.frame = Self.rect(i, height: h)
        }
        CATransaction.commit()
    }

    /// Back to flat bars in the live color, with no animation.
    func stop() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isArming = false
        for (i, bar) in bars.enumerated() {
            bar.removeAnimation(forKey: "arming")
            bar.opacity = 1
            bar.frame = Self.rect(i, height: Self.minimumBar)
        }
        refreshColors()
        CATransaction.commit()
    }
}

/// Spec 013 Behavior 5: a brief "A" / "注" near the caret after a mode switch.
@MainActor
enum ModeHUD {
    private static var panel: NSPanel?
    private static var hide: DispatchWorkItem?

    static func show(_ text: String, near client: IMKTextInput) {
        var line = NSRect.zero
        _ = client.attributes(forCharacterIndex: 0, lineHeightRectangle: &line)
        guard line != .zero else { return }
        let size = NSSize(width: 36, height: 30)
        let panel = self.panel ?? {
            let p = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
            p.level = .popUpMenu
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            let label = NSTextField(labelWithString: "")
            label.font = .systemFont(ofSize: 17, weight: .medium)
            label.alignment = .center
            label.frame = NSRect(x: 0, y: 5, width: size.width, height: 20)
            let box = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            box.material = .hudWindow
            box.state = .active
            box.wantsLayer = true
            box.layer?.cornerRadius = 7
            box.addSubview(label)
            p.contentView = box
            self.panel = p
            return p
        }()
        (panel.contentView?.subviews.first as? NSTextField)?.stringValue = text
        panel.setFrameOrigin(NSPoint(x: line.minX, y: line.minY - size.height - 4))
        panel.orderFrontRegardless()
        hide?.cancel()
        let work = DispatchWorkItem { panel.orderOut(nil) }
        hide = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }
}

let server = IMKServer(name: "com.unknowntpo.inputmethod.Taipo_Connection", bundleIdentifier: Bundle.main.bundleIdentifier)
AppState.candidates = IMKCandidates(server: server, panelType: kIMKSingleColumnScrollingCandidatePanel)
AppState.candidates.setAttributes([IMKCandidatesSendServerKeyEventFirst: true])
AppState.candidates.setDismissesAutomatically(false)
_ = AppState.decoder
// Spec 043 Behavior 12: start or end the Key2Text helper client when the switch changes.
DistributedNotificationCenter.default().addObserver(forName: Key2TextSettings.changed, object: nil, queue: .main) { _ in
    MainActor.assumeIsolated { Key2TextState.refresh() }
}
MainActor.assumeIsolated { Key2TextState.refresh() }
// Spec 044 Behavior 1: start or end the typing trace recorder when the switch changes.
DistributedNotificationCenter.default().addObserver(forName: TypingTraceSettings.changed, object: nil, queue: .main) { _ in
    MainActor.assumeIsolated { TypingTraceState.refresh() }
}
MainActor.assumeIsolated { TypingTraceState.refresh() }
// Spec 012: load or free the voice model when the switch changes or the model is downloaded.
DistributedNotificationCenter.default().addObserver(forName: VoiceSettings.changed, object: nil, queue: .main) { _ in
    MainActor.assumeIsolated { VoiceState.refresh() }
}
MainActor.assumeIsolated { VoiceState.refresh() }
// Spec 027 Behavior 5: unmute the output a previous IME process muted and did not restore.
MainActor.assumeIsolated {
    MutingRecorder.recoverAfterCrash(device: VoiceState.outputMute, defaults: .standard,
                                     onEvent: VoiceState.logOutputMute)
}
// Spec 012 W13, W16: the microphone band levels drive the floating bar's waveform.
MainActor.assumeIsolated {
    VoiceState.microphone.onLevels = { levels in
        DispatchQueue.main.async { MainActor.assumeIsolated { VoiceBarPanel.session?.updateLevels(levels) } }
    }
    // Spec 012 W26: the device starts off the main thread; a failure after `start()` returned ends the
    // recording with the same error bar as a failure before it.
    VoiceState.microphone.onStartFailure = { message in
        DispatchQueue.main.async { MainActor.assumeIsolated { VoiceBarPanel.session?.microphoneFailed(message) } }
    }
}
// Spec 010 / Spec 048 SL12 & SL15: apply ID/opcode-only personal memory sync events in memory
// and rewrite/trash user.json so stale in-memory writes cannot resurrect deleted entries.
func applyPersonalMemoryNotification(_ event: PersonalMemorySyncEvent) {
    guard let decoder = try? AppState.decoder.get() else { return }
    do {
        switch event.opcode {
        case .clearAuto:
            try decoder.applySyncEvent(event, persist: true)
            if !decoder.hasPreservedPersonalData {
                try UserDictionaryStore.clear(notify: {})
            }
        case .resetAll:
            decoder.resetAllUserDictionary()
            try UserDictionaryStore.resetAll(notify: {})
        case .forget, .forgetWithTombstone, .removeTombstone, .addManual:
            try decoder.applySyncEvent(event, persist: true)
        }
        log.notice("personal memory synced: \(event.opcode.rawValue, privacy: .public)")
    } catch {
        log.error("personal memory sync failed (\(event.opcode.rawValue, privacy: .public)): \(String(describing: error), privacy: .public)")
    }
}
DistributedNotificationCenter.default().addObserver(forName: UserDictionaryStore.cleared, object: nil, queue: .main) { note in
    let event = PersonalMemorySyncEvent.from(userInfo: note.userInfo) ?? PersonalMemorySyncEvent(opcode: .clearAuto)
    applyPersonalMemoryNotification(event)
}
DistributedNotificationCenter.default().addObserver(forName: UserDictionaryStore.synced, object: nil, queue: .main) { note in
    guard let event = PersonalMemorySyncEvent.from(userInfo: note.userInfo) else { return }
    applyPersonalMemoryNotification(event)
}
log.notice("Taipo input method started")
NSApplication.shared.run()
