import Foundation

// Spec 037 Behavior 3, 4, 6, 7, 8: the keyboard extension's side of the voice round trip.
// UIKit stays in iOS/Keyboard; this file decides, the extension only draws and forwards.

/// What a responder in the keyboard's responder chain is, as far as opening a URL goes.
public enum ResponderKind: Sendable { case application, scene, other }

/// How to open the main app (Behavior 4; Stage 0 report section 4 item 3).
public enum OpenRoute: Equatable, Sendable {
    /// `-[UIApplication openURL:options:completionHandler:]` with an `NSDictionary`.
    case application
    /// `-[UIScene openURL:options:completionHandler:]` with nil options.
    case scene
    case none
}

public enum ResponderOpenPlan {
    /// IV41: `UIApplication` anywhere in the chain wins; else the first `UIScene`; else none.
    public static func choose(_ chain: [ResponderKind]) -> OpenRoute {
        if chain.contains(.application) { return .application }
        if chain.contains(.scene) { return .scene }
        return .none
    }
}

/// What the candidate bar shows about voice.
public enum KeyboardVoiceBanner: Equatable, Sendable {
    case none
    case needsFullAccess        // 「語音需要完整取用」 (Behavior 3)
    case containerUnavailable   // `container_unavailable` (IV14)
    case cannotOpen             // 「無法開啟 Taipo」 (IV41)
    case recording, recognizing
    case interrupted            // 「語音中斷」 (Behavior 8)
    case insertResult           // 「插入語音結果」 (Behavior 6)
    case error(VoiceStateCode)  // an error state of the session this keyboard started
}

public enum ResultDecision: Equatable, Sendable {
    case nothing, autoInsert, offerButton, deleteExpired, deleteDuplicate
}

/// Anonymous outcome reported when the keyboard inspects `voice/result.json`.
public enum VoiceCheckOutcome: String, Equatable, Sendable {
    case noFile
    case staleExpired
    case alreadyInserted
    case deferredToButton
    case autoClaiming
    case manualClaiming
    case skippedSecure
    case skippedNoFullAccess
}

/// Whether a voice result claim was triggered automatically or by the manual button.
public enum VoiceClaimTrigger: String, Equatable, Sendable {
    case auto
    case manual
}

/// Anonymous diagnostic milestones for the keyboard's voice round trip (numbers and enum codes only;
/// never recognized text, audio, or session IDs).
public enum KeyboardVoiceDiagnosticEvent: Equatable, Sendable {
    case notifyReceived(isVisible: Bool)
    case checkResult(outcome: VoiceCheckOutcome, ageSec: Int?)
    case resultRemoved(mode: VoiceClaimTrigger, utf16Len: Int)
    case insertAttempt(mode: VoiceClaimTrigger, utf16Len: Int)
    case insertReturned(mode: VoiceClaimTrigger, utf16Len: Int)
    case insertRejected(mode: VoiceClaimTrigger, utf16Len: Int)
    case restoreSucceeded(mode: VoiceClaimTrigger)
    case restoreFailed(mode: VoiceClaimTrigger)
}

/// Behavior 6 and OD9, OD15, OD20: the session ID, the age and the field are compared.
public enum ResultMatcher {
    /// `isFinishedHere`: the user finished the recording on this keyboard. Whether that is still the field is asked once
    /// the result is taken (`KeyboardVoiceController.insert`).
    public static func decide(result: VoiceResult?, latestSession: String?, inserted: [String],
                              now: Double, isFinishedHere: Bool) -> ResultDecision {
        guard let result else { return .nothing }
        if inserted.contains(result.session) { return .deleteDuplicate }
        let age = now - result.createdAt
        if age > VoiceTiming.resultLifetime { return .deleteExpired }
        if result.session == latestSession, age <= VoiceTiming.autoInsertWindow, isFinishedHere { return .autoInsert }
        return .offerButton
    }
}

/// Everything the keyboard logic touches outside itself (Behavior 10).
public struct KeyboardVoiceEnvironment {
    public var hasFullAccess: () -> Bool
    /// nil when `containerURL` is nil (IV14). Called only with Full Access (IV2).
    public var store: () -> VoiceStore?
    public var s2Enabled: () -> Bool
    public var now: () -> Double
    public var newSessionID: () -> String
    public var responders: () -> [ResponderKind]
    public var open: (OpenRoute, URL) -> Void
    public var notifier: VoiceNotifier
    /// The identifier of the field the keyboard writes to now. Nil: the host tells none.
    public var document: () -> UUID?
    /// Writes a result. With an identifier: only into that field, asked again right before the write (Behavior 6, OD20).
    /// Nil: the user tapped the button, so any ordinary field takes it. False: nothing of the text was written.
    public var insert: (String, UUID?) -> Bool
    /// Asked right before a result is used up (Behavior 6). False: the field takes no voice text now (a password field).
    public var mayInsert: () -> Bool
    /// The keyboard holds a draft or keys that wait for their field: a result would take their place (Behavior 6).
    public var hasDraft: () -> Bool
    /// Commits the composition, if any, before voice starts (Behavior 4).
    public var commitComposition: () -> Void
    /// Status codes, session IDs and numbers only (Behavior 9).
    public var log: (String) -> Void
    /// Optional anonymous diagnostic observer (never receives text, audio, or session IDs).
    public var onDiagnostic: ((KeyboardVoiceDiagnosticEvent) -> Void)?

    public init(hasFullAccess: @escaping () -> Bool, store: @escaping () -> VoiceStore?,
                s2Enabled: @escaping () -> Bool, now: @escaping () -> Double,
                newSessionID: @escaping () -> String, responders: @escaping () -> [ResponderKind],
                open: @escaping (OpenRoute, URL) -> Void, notifier: VoiceNotifier,
                document: @escaping () -> UUID?, insert: @escaping (String, UUID?) -> Bool, commitComposition: @escaping () -> Void,
                log: @escaping (String) -> Void = { _ in }, mayInsert: @escaping () -> Bool = { true },
                hasDraft: @escaping () -> Bool = { false },
                onDiagnostic: ((KeyboardVoiceDiagnosticEvent) -> Void)? = nil) {
        self.hasFullAccess = hasFullAccess
        self.store = store
        self.s2Enabled = s2Enabled
        self.now = now
        self.newSessionID = newSessionID
        self.responders = responders
        self.open = open
        self.notifier = notifier
        self.document = document
        self.insert = insert
        self.mayInsert = mayInsert
        self.hasDraft = hasDraft
        self.commitComposition = commitComposition
        self.log = log
        self.onDiagnostic = onDiagnostic
    }
}

/// What the keyboard remembers for the life of its process. iOS rebuilds the keyboard's view
/// controller each time the user comes back from the main app, in the same process (Stage 0
/// report section 3, E1), so this outlives any one controller. Never written to disk.
public final class KeyboardVoiceMemory {
    /// The session this keyboard started last (Behavior 4).
    public var latestSession: String?
    /// The field is a password field: no preview text is shown.
    fileprivate var hidesPreview = false
    /// The preview from before the keyboard left the password field: that text is not shown again.
    fileprivate var oldPreview: VoicePreview?

    // MARK: Who may insert a result (Behavior 6, OD20). Nothing else decides it.

    /// Where the user pressed 「完成」 last (Behavior 4). `turn`: that keyboard, by the order in which they came up.
    fileprivate struct Finish: Equatable { let session: String, field: UUID, turn: Int }
    /// Nil once any keyboard came up after it, or once its text was held back: that text goes in only by the button.
    /// Only in memory: never in a file, a log or a diagnostic event.
    private var finish: Finish?
    /// The result that is being inserted now. `finish`: by itself, only while that still holds. Nil: by the button.
    private var claim: (session: String, finish: Finish?)?
    private var turns = 0
    /// Sessions whose text is not wanted (any more): already inserted (at most once), or cancelled (IV80). The newest are
    /// last. One result waits at a time, so a few are enough.
    public internal(set) var inserted: [String] = []

    public init() {}

    /// A keyboard came up. It cannot know that this is still the field of 「完成」: two chat rooms can share one text box and
    /// its identifier. This also ends what an older keyboard that is still alive may do.
    fileprivate func cameUp() -> Int {
        turns += 1
        finish = nil
        return turns
    }

    fileprivate func started(_ session: String) {
        latestSession = session
        finish = nil
    }

    /// 「完成」 makes its keyboard the one that came up last (`cameUp`, right before this): iOS does not always tell a keyboard
    /// that the user is back in its app (IV76). Another one that comes up while the host tells `field` still ends it.
    fileprivate func finished(_ session: String, turn: Int, in field: () -> UUID?) {
        started(session)
        if let field = field(), turn == turns { finish = Finish(session: session, field: field, turn: turn) }
    }

    fileprivate func finish(of session: String, turn: Int) -> Finish? {
        finish.flatMap { $0.session == session && $0.turn == turn ? $0 : nil }
    }

    /// Only this keyboard's: an older one that hears of a result first takes nothing from the one where the user finished.
    fileprivate func leaveToButton(_ session: String, turn: Int) {
        if finish(of: session, turn: turn) != nil { finish = nil }
    }

    /// Every insertion begins here and ends with `release`. False: it is being inserted, went in already or was cancelled.
    fileprivate func take(_ session: String, for finish: Finish?) -> Bool {
        guard claim == nil, !inserted.contains(session) else { return false }
        claim = (session, finish)
        return true
    }

    /// Asked again at the write: the host may take its time to answer, and meanwhile the user cancels or a keyboard comes up.
    fileprivate var mayWrite: Bool {
        guard let claim, !inserted.contains(claim.session) else { return false }
        return claim.finish == nil || claim.finish == finish
    }

    fileprivate func release(isInserted: Bool) {
        if isInserted, let claim { settle(claim.session) }
        claim = nil
    }

    fileprivate func settle(_ session: String) {
        inserted.removeAll { $0 == session }
        inserted = inserted.suffix(31) + [session]
    }
}

public final class KeyboardVoiceController {
    public private(set) var banner: KeyboardVoiceBanner = .none
    public let memory: KeyboardVoiceMemory
    public var latestSession: String? { memory.latestSession }
    public private(set) var isVisible = false
    /// Owner decision I: a recording with a fresh heartbeat is live; the voice key shows 「停」.
    public private(set) var isRecordingLive = false
    /// Live transient preview text streamed from the main app while recording.
    public private(set) var previewText: String = ""
    /// Live normalized microphone RMS level (`0.0...1.0`) while recording.
    public private(set) var audioLevel: Double = 0
    private let env: KeyboardVoiceEnvironment
    /// The state whose notice is gone (IV81).
    private var closedProblem: VoiceState?
    /// When this keyboard came up, among all of this process.
    private var turn = 0
    /// The last question before a result is written, after the host has told its field (IV76, IV79, IV80).
    public var mayStillWrite: Bool { memory.mayWrite && !env.hasDraft() }

    public init(environment: KeyboardVoiceEnvironment, memory: KeyboardVoiceMemory = KeyboardVoiceMemory()) {
        env = environment
        self.memory = memory
        // The keyboard went away in a password field. A new one starts in an ordinary field, or is told.
        if memory.hidesPreview { fieldBecameOrdinary() }
    }

    /// Spec 037 IV70: in a password field the preview text is forgotten. A result stays (IV69).
    public func fieldBecameSecure() {
        memory.hidesPreview = true
        memory.oldPreview = nil
        clearPreview()
    }

    /// The text of now is the old one, whenever the app writes it again (it does for every sound level).
    public func fieldBecameOrdinary() {
        memory.hidesPreview = false
        memory.oldPreview = env.hasFullAccess() ? env.store()?.preview : nil
    }

    public func viewWillAppear() {
        isVisible = true
        turn = memory.cameUp()
        refreshStatus()
        if isRecordingLive {
            previewUpdatedSignal()
        }
        checkResult()
    }

    public func viewDidDisappear() { isVisible = false }

    /// The Darwin `resultReady` callback. Ignored while hidden (Behavior 6): the next
    /// `viewWillAppear` checks again.
    public func resultReadySignal() {
        env.onDiagnostic?(.notifyReceived(isVisible: isVisible))
        guard isVisible else { return }
        checkResult()
    }

    /// The Darwin `previewUpdated` callback: refreshes live transcript preview & mic level while visible.
    public func previewUpdatedSignal() {
        guard isVisible, env.hasFullAccess(), let store = env.store() else { return }
        guard let preview = store.preview else {
            clearPreview()
            return
        }
        let now = env.now()
        guard now - preview.updatedAt <= VoiceTiming.heartbeatTimeout else {
            clearPreview()
            return
        }
        if let state = store.state {
            let stateFresh = now - state.heartbeat <= VoiceTiming.heartbeatTimeout
            guard state.code == .recording, stateFresh else {
                clearPreview()
                return
            }
            if let stateSession = state.session, preview.session != stateSession {
                clearPreview()
                return
            }
            isRecordingLive = true
            if banner != .insertResult { banner = .recording }
        } else {
            guard isRecordingLive || banner == .recording else {
                clearPreview()
                return
            }
            if let latest = memory.latestSession, preview.session != latest {
                clearPreview()
                return
            }
        }
        let isOld = preview.session == memory.oldPreview?.session && preview.text == memory.oldPreview?.text
        previewText = memory.hidesPreview || isOld ? "" : preview.text
        audioLevel = min(max(preview.level, 0), 1)
    }

    /// Cancels the active recording from the keyboard without producing any text.
    public func cancelVoiceTapped() {
        clearPreview()
        isRecordingLive = false
        banner = .none
        guard env.hasFullAccess(), let store = env.store() else { return }
        let now = env.now()
        // `state.json` names the session only while it is busy: right after a start it still tells the one before.
        let state = store.state
        let isBusy = state.map { ($0.code == .recording || $0.code == .recognizing) && now - $0.heartbeat <= VoiceTiming.heartbeatTimeout } ?? false
        let activeSession = (isBusy ? state?.session : nil) ?? memory.latestSession ?? state?.session ?? ""
        // Its text may still come. A result of another session stays (OD20).
        memory.settle(activeSession)
        if store.result?.session == activeSession { store.removeResult() }
        store.removePreview()
        try? store.write(VoiceCommand(action: .cancel, session: activeSession, createdAt: now))
        env.notifier.post(.commandReady)
        env.log("voice cancel session=\(activeSession.isEmpty ? "-" : activeSession)")
    }

    public func voiceKeyTapped() {
        guard env.hasFullAccess() else { banner = .needsFullAccess; return }
        guard let store = env.store() else { banner = .containerUnavailable; return }
        let now = env.now()
        // Behavior 4: a fresh `recognizing` blocks the key, with or without S2 (a new S2 segment would
        // replace the latest session and strand the first segment's result).
        if let state = store.state, state.code == .recognizing, now - state.heartbeat <= VoiceTiming.heartbeatTimeout {
            banner = .recognizing
            env.log("voice start_ignored recognizing")
            return
        }
        if env.s2Enabled(), let s2 = store.s2, now - s2.heartbeat <= VoiceTiming.heartbeatTimeout {
            signalS2(store: store, s2: s2, now: now)
            return
        }
        // Behavior 4, OD17: a live recording (fresh heartbeat) is stopped, not replaced; a stale one is (IV20).
        if let state = store.state, state.code == .recording, let session = state.session,
           now - state.heartbeat <= VoiceTiming.heartbeatTimeout {
            // The key is 「停」: stop that session in the background app; its result inserts here (OD20).
            // An offered result stays until this session has text (OD20, IV65).
            do { try store.write(VoiceCommand(action: .stop, session: session, createdAt: now)) }
            catch { banner = .containerUnavailable; return }
            turn = memory.cameUp()  // the user is here, whatever iOS told: see `finished`
            memory.finished(session, turn: turn, in: env.document)
            env.notifier.post(.commandReady)
            banner = .recording
            env.log("voice stop_live session=\(session)")
            return
        }
        let route = ResponderOpenPlan.choose(env.responders())
        guard route != .none else { banner = .cannotOpen; env.log("voice open_unavailable"); return }
        guard let session = begin(store: store, now: now) else { return }
        env.open(route, VoiceURL.start(session: session))
        env.log("voice start session=\(session) route=\(route)")
    }

    public func insertButtonTapped() {
        guard env.hasFullAccess() else {
            env.onDiagnostic?(.checkResult(outcome: .skippedNoFullAccess, ageSec: nil))
            return
        }
        guard let store = env.store(), let result = store.result else {
            env.onDiagnostic?(.checkResult(outcome: .noFile, ageSec: nil))
            return
        }
        let now = env.now()
        let ageSec = env.onDiagnostic != nil ? Self.safeAgeSec(now: now, createdAt: result.createdAt) : nil
        guard !memory.inserted.contains(result.session) else {
            env.onDiagnostic?(.checkResult(outcome: .alreadyInserted, ageSec: ageSec))
            store.removeResult()
            banner = .none
            env.log("voice result_dropped")
            return
        }
        // OD18: the button may have stayed up past the result's lifetime.
        if now - result.createdAt > VoiceTiming.resultLifetime {
            env.onDiagnostic?(.checkResult(outcome: .staleExpired, ageSec: ageSec))
            store.removeResult()
            banner = .none
            env.log("voice expired session=\(result.session)")
            return
        }
        insert(result, store: store, for: nil, ageSec: ageSec)
    }

    /// Re-reads `state.json` for the banner; the extension calls this on a 1 s timer while visible.
    public func refreshStatus() {
        guard env.hasFullAccess(), let store = env.store() else { return }
        let state = store.state
        let age = state.map { env.now() - $0.heartbeat } ?? 0
        let fresh = state != nil && age <= VoiceTiming.heartbeatTimeout
        isRecordingLive = state?.code == .recording && fresh  // Owner decision I
        if let result = store.result {
            if env.now() - result.createdAt > VoiceTiming.resultLifetime {
                // OD18: the 1 s refresh also expires an offered result.
                env.onDiagnostic?(.checkResult(outcome: .staleExpired, ageSec: Self.safeAgeSec(now: env.now(), createdAt: result.createdAt)))
                store.removeResult()
                env.log("voice expired session=\(result.session)")
            } else if let finish = memory.finish(of: result.session, turn: turn), refusal(for: finish) != nil {
                // Seen while the keyboard is elsewhere: the button is there from now on (IV75).
                memory.leaveToButton(result.session, turn: turn)
            }
        }
        if banner == .insertResult {
            banner = waitingOr(.none, store)
            if !isRecordingLive { clearPreview() }
            return
        }
        // OD20: nothing is recorded or recognized, so a result that waits gets its button back.
        guard let state else { banner = waitingOr(.none, store); clearPreview(); return }
        switch state.code {
        case .recording where fresh: banner = .recording
        case .recognizing where fresh:
            banner = .recognizing
            audioLevel = 0
        case .recording, .recognizing:
            banner = waitingOr(problem(state) ?? .none, store)
            clearPreview()
        case .idle, .ready:
            banner = waitingOr(.none, store)
            clearPreview()
        default:
            banner = waitingOr(problem(state) ?? .none, store)
            clearPreview()
        }
    }

    /// The button when a result waits for it, else `banner`. What just went wrong with a later recording is told first, for
    /// `VoiceTiming.problemNotice` (IV81). Never inserts.
    private func waitingOr(_ banner: KeyboardVoiceBanner, _ store: VoiceStore) -> KeyboardVoiceBanner {
        guard ResultMatcher.decide(result: store.result, latestSession: memory.latestSession, inserted: memory.inserted, now: env.now(),
                                   isFinishedHere: false) == .offerButton else { return banner }
        guard let state = store.state, let problem = problem(state) else { return .insertResult }
        let isStale = problem == .interrupted  // told only once the heartbeat is too old
        if env.now() - state.heartbeat < VoiceTiming.problemNotice + (isStale ? VoiceTiming.heartbeatTimeout : 0) { return problem }
        closedProblem = state
        return .insertResult
    }

    /// The notice of what went wrong is gone: the user closed it, typed on, or its time is over. The button takes its place
    /// at once, and it does not come back (IV81).
    public func closeProblem() {
        guard env.hasFullAccess(), let state = env.store()?.state else { return }
        if problem(state) == banner { closedProblem = state }
        refreshStatus()
    }

    /// What `state` says went wrong with the last recording, until its notice is gone. The whole state is compared, so the
    /// same error once more is told again.
    private func problem(_ state: VoiceState) -> KeyboardVoiceBanner? {
        guard state != closedProblem else { return nil }
        switch state.code {
        case .idle, .ready: return nil
        case .recording, .recognizing: return env.now() - state.heartbeat > VoiceTiming.heartbeatTimeout ? .interrupted : nil
        default: return state.session != nil && state.session == latestSession ? .error(state.code) : nil
        }
    }

    // MARK: - Private

    private func clearPreview() {
        previewText = ""
        audioLevel = 0
    }

    /// A result that waits for the button stays until the new session has text (OD20, IV45).
    private func begin(store: VoiceStore, now: Double) -> String? {
        env.commitComposition()
        let session = env.newSessionID()
        do {
            try store.write(VoiceCommand(action: .start, session: session, createdAt: now))
        } catch {
            banner = .containerUnavailable
            return nil
        }
        memory.started(session)
        banner = .none
        return session
    }

    /// Behavior 7: inside a live S2 session the voice key only writes a command and signals.
    private func signalS2(store: VoiceStore, s2: VoiceS2Session, now: Double) {
        if let state = store.state, state.code == .recording,
           now - state.heartbeat <= VoiceTiming.heartbeatTimeout, let session = state.session {
            do { try store.write(VoiceCommand(action: .stop, session: session, createdAt: now)) }
            catch { banner = .containerUnavailable; return }
            turn = memory.cameUp()  // the user is here, whatever iOS told: see `finished`
            memory.finished(session, turn: turn, in: env.document)  // also in a new keyboard process (IV53)
            env.notifier.post(.commandReady)
            banner = .recording
            env.log("voice s2_stop session=\(session)")
            return
        }
        guard let session = begin(store: store, now: now) else { return }
        env.notifier.post(.commandReady)
        banner = .recording
        env.log("voice s2_start session=\(session)")
    }

    private static func safeAgeSec(now: Double, createdAt: Double) -> Int? {
        let delta = now - createdAt
        guard delta.isFinite else { return nil }
        let floored = max(0.0, delta.rounded(.down))
        return Int(exactly: floored)
    }

    private func checkResult() {
        guard env.hasFullAccess() else {
            env.onDiagnostic?(.checkResult(outcome: .skippedNoFullAccess, ageSec: nil))
            return
        }
        guard let store = env.store() else {
            env.onDiagnostic?(.checkResult(outcome: .noFile, ageSec: nil))
            return
        }
        let result = store.result
        let now = env.now()
        let ageSec: Int? = if env.onDiagnostic != nil, let result {
            Self.safeAgeSec(now: now, createdAt: result.createdAt)
        } else {
            nil
        }
        let finish = result.flatMap { memory.finish(of: $0.session, turn: turn) }
        switch ResultMatcher.decide(result: result, latestSession: memory.latestSession, inserted: memory.inserted, now: now,
                                     isFinishedHere: finish != nil) {
        case .nothing:
            env.onDiagnostic?(.checkResult(outcome: .noFile, ageSec: nil))
            if banner == .insertResult { banner = .none }
        case .autoInsert:
            if let result, let finish { insert(result, store: store, for: finish, ageSec: ageSec) }
        case .offerButton:
            env.onDiagnostic?(.checkResult(outcome: .deferredToButton, ageSec: ageSec))
            if let result { memory.leaveToButton(result.session, turn: turn) }
            banner = waitingOr(.none, store)
        case .deleteExpired:
            env.onDiagnostic?(.checkResult(outcome: .staleExpired, ageSec: ageSec))
            store.removeResult()
            if banner == .insertResult { banner = .none }
            env.log("voice result_dropped")
        case .deleteDuplicate:
            env.onDiagnostic?(.checkResult(outcome: .alreadyInserted, ageSec: ageSec))
            store.removeResult()
            if banner == .insertResult { banner = .none }
            env.log("voice result_dropped")
        }
    }

    /// The one way in for a voice result: by itself into the field of `finish`, or by the button (nil) into any ordinary
    /// field. Taken first, so that nothing that happens while the host answers inserts it too. A field that takes no text
    /// leaves it to the button, wherever the keyboard is from then on (OD20).
    private func insert(_ result: VoiceResult, store: VoiceStore, for finish: KeyboardVoiceMemory.Finish?, ageSec: Int?) {
        guard memory.take(result.session, for: finish) else { return }
        let outcome = write(result, store: store, for: finish, ageSec: ageSec)
        memory.release(isInserted: outcome == .inserted)
        isRecordingLive = false
        clearPreview()
        switch outcome {
        case .inserted:
            banner = .none
            env.log("voice inserted session=\(result.session) chars=\(result.text.count)")
        case .held:
            memory.leaveToButton(result.session, turn: turn)
            banner = waitingOr(.none, store)
            env.log("voice held session=\(result.session)")
        case .lost:
            banner = .containerUnavailable
        }
    }

    private enum Outcome { case inserted, held, lost }

    /// Only for `insert`. Delete first, then write: a crash in between loses the text instead of inserting it twice, and a
    /// file that this call did not delete is not inserted (IV82).
    private func write(_ result: VoiceResult, store: VoiceStore, for finish: KeyboardVoiceMemory.Finish?, ageSec: Int?) -> Outcome {
        let mode: VoiceClaimTrigger = finish == nil ? .manual : .auto, utf16Len = result.text.utf16.count
        if let refusal = refusal(for: finish) {
            env.onDiagnostic?(.checkResult(outcome: refusal, ageSec: ageSec))
            if refusal == .skippedSecure { env.onDiagnostic?(.insertRejected(mode: mode, utf16Len: utf16Len)) }
            return .held
        }
        env.onDiagnostic?(.checkResult(outcome: mode == .auto ? .autoClaiming : .manualClaiming, ageSec: ageSec))
        guard mayStillWrite, store.result == result, (try? store.deleteResult()) == true else {
            env.onDiagnostic?(.insertRejected(mode: mode, utf16Len: utf16Len))
            return .held
        }
        env.onDiagnostic?(.resultRemoved(mode: mode, utf16Len: utf16Len))
        env.onDiagnostic?(.insertAttempt(mode: mode, utf16Len: utf16Len))
        if mayStillWrite, env.insert(result.text, finish?.field) {
            env.onDiagnostic?(.insertReturned(mode: mode, utf16Len: utf16Len))
            return .inserted
        }
        // Something changed after it was asked and nothing was written, so the result waits as before, unless the user
        // cancelled it or a newer one is there. The keyboard on screen finds it with its next `refreshStatus()`.
        env.onDiagnostic?(.insertRejected(mode: mode, utf16Len: utf16Len))
        guard !memory.inserted.contains(result.session), store.result == nil else { return .held }
        do {
            try store.write(result)
            env.onDiagnostic?(.restoreSucceeded(mode: mode))
            return .held
        } catch {
            env.onDiagnostic?(.restoreFailed(mode: mode))
            return .lost
        }
    }

    /// Why the field of now takes no text: not the field of `finish` (OD20), a password field, or a draft or keys that
    /// wait, which go out first (IV79).
    private func refusal(for finish: KeyboardVoiceMemory.Finish?) -> VoiceCheckOutcome? {
        if let finish, env.document() != finish.field { return .deferredToButton }
        if !env.mayInsert() { return .skippedSecure }
        return env.hasDraft() ? .deferredToButton : nil
    }
}
