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

/// Behavior 6 and OD8, OD9, OD15. Only the session ID and the age are compared.
public enum ResultMatcher {
    public static func decide(result: VoiceResult?, latestSession: String?, inserted: Set<String>,
                              now: Double) -> ResultDecision {
        guard let result else { return .nothing }
        if inserted.contains(result.session) { return .deleteDuplicate }
        let age = now - result.createdAt
        if age > VoiceTiming.resultLifetime { return .deleteExpired }
        if result.session == latestSession, age <= VoiceTiming.autoInsertWindow { return .autoInsert }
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
    /// False: the field refused the text and nothing of it was written.
    public var insert: (String) -> Bool
    /// Asked right before a result is used up (Behavior 6). False: the field takes no voice text now (a password field).
    public var mayInsert: () -> Bool
    /// Commits the composition, if any, before voice starts (Behavior 4).
    public var commitComposition: () -> Void
    /// Status codes, session IDs and numbers only (Behavior 9).
    public var log: (String) -> Void

    public init(hasFullAccess: @escaping () -> Bool, store: @escaping () -> VoiceStore?,
                s2Enabled: @escaping () -> Bool, now: @escaping () -> Double,
                newSessionID: @escaping () -> String, responders: @escaping () -> [ResponderKind],
                open: @escaping (OpenRoute, URL) -> Void, notifier: VoiceNotifier,
                insert: @escaping (String) -> Bool, commitComposition: @escaping () -> Void,
                log: @escaping (String) -> Void = { _ in }, mayInsert: @escaping () -> Bool = { true }) {
        self.hasFullAccess = hasFullAccess
        self.store = store
        self.s2Enabled = s2Enabled
        self.now = now
        self.newSessionID = newSessionID
        self.responders = responders
        self.open = open
        self.notifier = notifier
        self.insert = insert
        self.mayInsert = mayInsert
        self.commitComposition = commitComposition
        self.log = log
    }
}

/// What the keyboard remembers for the life of its process. iOS rebuilds the keyboard's view
/// controller each time the user comes back from the main app, in the same process (Stage 0
/// report section 3, E1), so this outlives any one controller. Never written to disk.
public final class KeyboardVoiceMemory {
    /// The session this keyboard started last (Behavior 4).
    public var latestSession: String?
    /// Sessions already inserted (Behavior 6: at most once).
    public var inserted: Set<String> = []
    /// The field is a password field: no preview text is shown.
    fileprivate var hidesPreview = false
    /// The preview from before the keyboard left the password field: that text is not shown again.
    fileprivate var oldPreview: VoicePreview?
    public init() {}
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
        let activeSession = store.state?.session ?? memory.latestSession ?? ""
        store.removeResult()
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
            // The key is 「停」: stop that session in the background app; its result inserts here (OD8).
            // Owner decision L: 停 is like a new session (OD15); the offered result never comes back (IV65).
            store.removeResult()
            do { try store.write(VoiceCommand(action: .stop, session: session, createdAt: now)) }
            catch { banner = .containerUnavailable; return }
            memory.latestSession = session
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
        guard env.hasFullAccess(), let store = env.store(), let result = store.result else { return }
        // OD18: the button may have stayed up past the result's lifetime.
        if env.now() - result.createdAt > VoiceTiming.resultLifetime {
            store.removeResult()
            banner = .none
            env.log("voice expired session=\(result.session)")
            return
        }
        insert(result, store: store)
    }

    /// Re-reads `state.json` for the banner; the extension calls this on a 1 s timer while visible.
    public func refreshStatus() {
        guard env.hasFullAccess(), let store = env.store() else { return }
        let state = store.state
        let fresh = state.map { env.now() - $0.heartbeat <= VoiceTiming.heartbeatTimeout } ?? false
        isRecordingLive = state?.code == .recording && fresh  // Owner decision I
        if banner == .insertResult {
            // OD18: the 1 s refresh also expires an offered result.
            guard let result = store.result else { banner = .none; return }
            if env.now() - result.createdAt > VoiceTiming.resultLifetime {
                store.removeResult()
                banner = .none
                clearPreview()
                env.log("voice expired session=\(result.session)")
            }
            if !isRecordingLive { clearPreview() }
            return
        }
        guard let state else { banner = .none; clearPreview(); return }
        switch state.code {
        case .recording:
            banner = fresh ? .recording : .interrupted
            if !fresh { clearPreview() }
        case .recognizing:
            banner = fresh ? .recognizing : .interrupted
            audioLevel = 0
            if !fresh { clearPreview() }
        case .idle, .ready:
            banner = .none
            clearPreview()
        default:
            banner = state.session != nil && state.session == latestSession ? .error(state.code) : .none
            clearPreview()
        }
    }

    // MARK: - Private

    private func clearPreview() {
        previewText = ""
        audioLevel = 0
    }

    /// OD15 (b): an un-inserted result is deleted before a new session's command is written.
    private func begin(store: VoiceStore, now: Double) -> String? {
        env.commitComposition()
        store.removeResult()
        let session = env.newSessionID()
        do {
            try store.write(VoiceCommand(action: .start, session: session, createdAt: now))
        } catch {
            banner = .containerUnavailable
            return nil
        }
        memory.latestSession = session
        banner = .none
        return session
    }

    /// Behavior 7: inside a live S2 session the voice key only writes a command and signals.
    private func signalS2(store: VoiceStore, s2: VoiceS2Session, now: Double) {
        if let state = store.state, state.code == .recording,
           now - state.heartbeat <= VoiceTiming.heartbeatTimeout, let session = state.session {
            store.removeResult()  // Owner decision L (IV65)
            do { try store.write(VoiceCommand(action: .stop, session: session, createdAt: now)) }
            catch { banner = .containerUnavailable; return }
            memory.latestSession = session  // a new keyboard process still auto-inserts (IV53)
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

    private func checkResult() {
        guard env.hasFullAccess(), let store = env.store() else { return }
        let result = store.result
        switch ResultMatcher.decide(result: result, latestSession: memory.latestSession, inserted: memory.inserted, now: env.now()) {
        case .nothing:
            if banner == .insertResult { banner = .none }
        case .autoInsert:
            if let result { insert(result, store: store) }
        case .offerButton:
            banner = .insertResult
        case .deleteExpired, .deleteDuplicate:
            store.removeResult()
            if banner == .insertResult { banner = .none }
            env.log("voice result_dropped")
        }
    }

    /// Delete first, then insert: a crash in between loses the text instead of inserting it twice. A password field
    /// takes nothing: the result stays, it is not recorded as inserted, and the button offers it.
    private func insert(_ result: VoiceResult, store: VoiceStore) {
        guard env.mayInsert() else { return hold(result) }
        store.removeResult()
        memory.inserted.insert(result.session)
        guard env.insert(result.text) else {
            // The field became a password field after `mayInsert`: nothing was written, so the result waits as before.
            memory.inserted.remove(result.session)
            do { try store.write(result) } catch { banner = .containerUnavailable; return }
            return hold(result)
        }
        banner = .none
        isRecordingLive = false
        clearPreview()
        env.log("voice inserted session=\(result.session) chars=\(result.text.count)")
    }

    private func hold(_ result: VoiceResult) {
        banner = .insertResult
        isRecordingLive = false
        clearPreview()
        env.log("voice held session=\(result.session)")
    }
}
