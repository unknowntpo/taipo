import Foundation

// Spec 037 Behavior 5, 7, 8, 11: the main app's side. Recording, recognition, URL opening and the
// clock are injected; the iOS app supplies AVAudioEngine, sherpa-onnx and UIApplication.

public protocol VoiceAudioRecorder: AnyObject {
    /// Starts capturing 16 kHz mono. Throws when the audio session cannot start.
    func start() throws
    /// Arms the audio session and engine in warm standby without capturing samples (Item #145 PiP).
    func prepareStandby() throws
    /// Stops capturing and returns the samples. Audio stays in memory only (Behavior 5).
    func stop() -> [Float]
    /// S2: releases the microphone at the end of a session (Behavior 7).
    func endSession()
    /// Non-destructive snapshot of in-memory audio while recording.
    func snapshotSamples() -> [Float]
    /// Live normalized RMS microphone level in `0.0...1.0`.
    func currentLevel() -> Double
}

public extension VoiceAudioRecorder {
    func prepareStandby() throws {}
    func snapshotSamples() -> [Float] { [] }
    func currentLevel() -> Double { 0.0 }
}

public enum VoiceRecognitionError: Error, Equatable, Sendable { case modelUnavailable }

public protocol VoiceTranscriber: AnyObject {
    /// The completion runs on the caller's queue (the main queue in the app).
    func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void)
}

/// Behavior 5: SenseVoice int8, CPU provider, 4 threads (Evidence 1; not CoreML).
public struct RecognizerSettings: Equatable, Sendable {
    public var provider: String
    public var threads: Int
    public var language: String
    public var useITN: Bool
    public static let mvp = RecognizerSettings(provider: "cpu", threads: 4, language: "zh", useITN: true)
}

public enum VoicePostProcess {
    /// Behavior 5: OpenCC `s2twp` first, then `FillerFilter.clean` (same as Spec 030 on macOS).
    public static func compose(s2twp: @escaping (String) -> String,
                               clean: @escaping (String) -> String) -> (String) -> String { { clean(s2twp($0)) } }
}

public enum ReturnStatus: Equatable, Sendable {
    case none
    case opened
    /// 「請點左上角返回」 (Behavior 11).
    case manualReturn
}

/// Anonymous diagnostic milestones for the main app's voice round trip (numbers and enum codes only;
/// never recognized text, audio, or session IDs).
public enum VoiceAppDiagnosticEvent: Equatable, Sendable {
    case resultWritten(utf16Len: Int)
}

public struct VoiceAppEnvironment {
    public var store: VoiceStore?
    public var recorder: VoiceAudioRecorder
    public var transcriber: VoiceTranscriber
    public var postProcess: (String) -> String
    public var now: () -> Double
    public var notifier: VoiceNotifier
    public var resolver: ReturnTargetResolver
    public var open: (URL, @escaping (Bool) -> Void) -> Void
    public var s2Enabled: () -> Bool
    public var requestMicrophone: (@escaping (Bool) -> Void) -> Void
    public var log: (String) -> Void
    /// OD7: release the recognition model (and relieve malloc pressure).
    public var unloadModel: () -> Void
    /// Whether the main app is in the foreground now (OD7 unload after a background recognition).
    public var isForeground: () -> Bool
    /// Owner decision G: `UIApplication.beginBackgroundTask`; the returned closure ends the task.
    public var beginBackgroundTask: () -> (() -> Void)
    /// Item #145: while Picture-in-Picture standby is active, S2 keeps refreshing without expiring.
    public var isPiPActive: () -> Bool
    /// Whether a recording can be recognized now: the offline voice model is installed (IV66).
    public var isModelReady: () -> Bool
    /// Optional anonymous diagnostic observer (never receives text, audio, or session IDs).
    public var onDiagnostic: ((VoiceAppDiagnosticEvent) -> Void)?

    public init(store: VoiceStore?, recorder: VoiceAudioRecorder, transcriber: VoiceTranscriber,
                postProcess: @escaping (String) -> String, now: @escaping () -> Double,
                notifier: VoiceNotifier, resolver: ReturnTargetResolver,
                open: @escaping (URL, @escaping (Bool) -> Void) -> Void, s2Enabled: @escaping () -> Bool,
                requestMicrophone: @escaping (@escaping (Bool) -> Void) -> Void,
                log: @escaping (String) -> Void = { _ in }, unloadModel: @escaping () -> Void = {},
                isForeground: @escaping () -> Bool = { true },
                beginBackgroundTask: @escaping () -> (() -> Void) = { {} },
                isPiPActive: @escaping () -> Bool = { false },
                isModelReady: @escaping () -> Bool = { true },
                onDiagnostic: ((VoiceAppDiagnosticEvent) -> Void)? = nil) {
        self.store = store
        self.recorder = recorder
        self.transcriber = transcriber
        self.postProcess = postProcess
        self.now = now
        self.notifier = notifier
        self.resolver = resolver
        self.open = open
        self.s2Enabled = s2Enabled
        self.requestMicrophone = requestMicrophone
        self.log = log
        self.unloadModel = unloadModel
        self.isForeground = isForeground
        self.beginBackgroundTask = beginBackgroundTask
        self.isPiPActive = isPiPActive
        self.isModelReady = isModelReady
        self.onDiagnostic = onDiagnostic
    }
}

public final class VoiceSessionController {
    public private(set) var returnStatus: ReturnStatus = .none
    /// The session whose audio is being captured now.
    public private(set) var recordingSession: String?
    /// Recording, or any recognition is still open: its text can come at any moment. `lastCode` may already say
    /// `.ready` for an earlier recording.
    public var isBusy: Bool { recordingSession != nil || pendingRecognitions > 0 }
    public private(set) var s2Active = false
    /// The last status code written, for the debug section (IV29). Never text.
    public private(set) var lastCode: VoiceStateCode = .idle
    /// Latest transient live preview text (in memory while recording; cleared on stop/cancel/idle).
    public private(set) var latestPreviewText: String = ""
    /// Latest live normalized RMS mic level (`0.0...1.0`).
    public private(set) var latestAudioLevel: Double = 0
    /// Elapsed seconds of the active recording segment, or `0` when not recording.
    public var recordingElapsedSeconds: Double {
        guard recordingSession != nil else { return 0 }
        return max(0, env.now() - recordingStartedAt)
    }
    private let env: VoiceAppEnvironment
    private var s2Session: String?
    private var s2StartedAt: Double = 0
    private var lastActivity: Double = 0
    private var handledCommand: VoiceCommand?
    /// Recognitions started but not completed (the recognizer may be asynchronous).
    private var pendingRecognitions = 0
    /// The S2 session ended while a recognition was pending: write idle and unload after it (IV49, IV52).
    private var finishSessionAfterRecognition = false
    /// The session being recognized now, for its heartbeat (IV60).
    private var recognizingSession: String?
    /// IV68: a recognition that started before the last `discardRecordings()` gives no result.
    private var discards = 0
    /// IV80: recordings cancelled while they are being recognized give no result.
    private(set) var cancelledRecognitions: Set<String> = []
    /// When the current recording started (S1 limit, Owner decision H).
    private var recordingStartedAt: Double = 0
    /// A start waiting for the microphone prompt (IV62).
    private var startAwaitingMicrophone: String?
    /// Spec 056 Behavior 11: the microphone request that may still start recording. `cancelTapped()`
    /// bumps it, so a permission reply that arrives after a cancel never records.
    private var microphoneRequestID: UInt64 = 0
    /// Single-flight live preview decoding guard & sample counter.
    private var isPreviewDecoding = false
    private var lastPreviewSampleCount = 0
    private var previewGeneration: UInt64 = 0
    private var hasPublishedPreview = false

    public init(environment: VoiceAppEnvironment) { env = environment }

    /// `taipo://voice/start?session=…` arrived (Behavior 5, 7).
    public func handle(url: URL, inForeground: Bool) {
        guard let session = VoiceURL.startSession(in: url) else { return }
        guard recordingSession == nil, startAwaitingMicrophone == nil else { env.log("voice start_ignored busy"); return }
        guard env.store != nil else { write(.containerUnavailable, session); return }
        guard inForeground else { write(.cannotStartInBackground, session); return }
        returnStatus = .none
        guard env.isModelReady() else { refuseWithoutModel(session); return }
        startAwaitingMicrophone = session
        microphoneRequestID &+= 1
        let requestID = microphoneRequestID
        env.requestMicrophone { [self] granted in
            guard requestID == microphoneRequestID, startAwaitingMicrophone == session else {
                env.log("voice mic_reply_ignored revoked session=\(session)")
                return
            }
            startAwaitingMicrophone = nil
            guard granted else { write(.micDenied, session); return }
            guard beginRecording(session) else { return }
            guard env.s2Enabled() else { return }
            // IV63: a start inside a live session keeps the session's start time.
            if s2Active { autoReturn() } else { openS2(session) }
        }
    }

    /// The stop button in the main app (S1), or the end of an S2 segment.
    public func stopTapped() { stop(returnAfter: !s2Active) }

    /// Cancels the active recording, discarding samples (no transcription, no `VoiceResult`),
    /// deleting transient preview/result, and writing `.idle`. Keeps an active S2 session alive.
    /// Without a recording it cancels the start that waits, else the recognition that runs.
    public func cancelTapped() { cancel(recordingSession ?? startAwaitingMicrophone ?? recognizingSession) }

    /// Only this session (OD20): the result of another one may still wait for the user.
    private func cancel(_ session: String?) {
        // Spec 056 Behavior 11: revoke a start still waiting for the microphone prompt.
        if startAwaitingMicrophone != nil, startAwaitingMicrophone == session {
            startAwaitingMicrophone = nil
            microphoneRequestID &+= 1
        }
        if let session {
            if pendingRecognitions > 0, session != recordingSession { cancelledRecognitions.insert(session) }
            if env.store?.result?.session == session { env.store?.removeResult() }
        }
        // Another recording goes on: its preview and its state stay.
        guard recordingSession == nil || recordingSession == session else { return }
        if recordingSession != nil {
            _ = env.recorder.stop()
            recordingSession = nil
            lastActivity = env.now()
            if !s2Active {
                env.recorder.endSession()
            }
        }
        clearPreviewState(notify: true)
        if pendingRecognitions == 0 {
            write(.idle, nil)
        }
        env.log("voice cancelled session=\(session ?? "-")")
        unloadIfIdleInBackground()
    }

    /// IV68: the voice model is being deleted. The current recording and the recognitions that still run
    /// give no text. With neither, nothing changes.
    public func discardRecordings() {
        guard recordingSession != nil || startAwaitingMicrophone != nil || pendingRecognitions > 0 else { return }
        discards += 1
        cancelTapped()
    }

    /// Publishes transient live preview text & level to `preview.json` and notifies the keyboard.
    /// Logs ONLY session ID and char count — NEVER the text (Spec 037 Behavior 9 / IV29).
    public func publishPreview(text: String, level: Double) {
        guard let session = recordingSession, let store = env.store else { return }
        let clamped = min(max(level, 0), 1)
        latestPreviewText = text
        latestAudioLevel = clamped
        hasPublishedPreview = true
        try? store.write(VoicePreview(session: session, text: text, level: clamped, updatedAt: env.now()))
        env.notifier.post(.previewUpdated)
        env.log("voice preview session=\(session) chars=\(text.count)")
    }

    /// Lightweight audio-level heartbeat (~0.12 s while recording) that updates `preview.level`
    /// while keeping the latest `preview.text` intact for smooth waveform animation.
    public func publishAudioLevel() {
        guard let session = recordingSession, let store = env.store else { return }
        let clamped = min(max(env.recorder.currentLevel(), 0), 1)
        latestAudioLevel = clamped
        hasPublishedPreview = true
        try? store.write(VoicePreview(session: session, text: latestPreviewText, level: clamped, updatedAt: env.now()))
        env.notifier.post(.previewUpdated)
    }

    /// Single-flight non-blocking live preview decoder for in-memory audio while recording.
    public func requestLivePreviewIfReady() {
        guard let session = recordingSession, !isPreviewDecoding, env.store != nil else { return }
        let samples = env.recorder.snapshotSamples()
        let minSamples = Int(0.45 * VoiceTiming.sampleRate)
        let minDelta = Int(0.25 * VoiceTiming.sampleRate)
        guard samples.count >= minSamples, samples.count - lastPreviewSampleCount >= minDelta else { return }
        let maxWindowSamples = Int(15.0 * VoiceTiming.sampleRate)
        let window: [Float] = samples.count > maxWindowSamples ? Array(samples.suffix(maxWindowSamples)) : samples
        isPreviewDecoding = true
        lastPreviewSampleCount = samples.count
        let gen = previewGeneration
        env.transcriber.transcribe(window) { [self] outcome in
            guard previewGeneration == gen else { return }
            isPreviewDecoding = false
            guard recordingSession == session else { return }
            guard case let .success(raw) = outcome else { return }
            let text = env.postProcess(raw)
            let level = env.recorder.currentLevel()
            publishPreview(text: text, level: level)
        }
    }

    /// Removes any leftover transient `preview.json` when the app goes idle/background.
    public func clearTransientPreview() {
        guard recordingSession == nil else { return }
        clearPreviewState(notify: false)
    }

    /// Stops the current recording. Only the main app's own stop in S1 returns to the target app; a stop
    /// sent by the keyboard (S2 segment, or OD17 in S1) leaves the user where they are.
    private func stop(returnAfter: Bool) {
        guard let session = recordingSession else { return }
        let notifyPreview = hasPublishedPreview
        clearPreviewState(notify: notifyPreview)
        // Owner decision G: the background task covers stop → recognition → result → release.
        let endTask = env.beginBackgroundTask()
        let samples = env.recorder.stop()
        recordingSession = nil
        recognize(samples, session: session, returnAfter: returnAfter, then: releaseThenEnd(endTask))
    }

    /// The Darwin `commandReady` callback (S2).
    public func commandSignal(inForeground: Bool) {
        guard let store = env.store, let command = store.command, command != handledCommand else { return }
        handledCommand = command
        switch command.action {
        case .stop:
            if recordingSession == command.session { stop(returnAfter: false) }
        case .cancel:
            if command.session.isEmpty { cancelTapped() } else { cancel(command.session) }
        case .start:
            guard recordingSession == nil else { return }
            guard env.isModelReady() else { refuseWithoutModel(command.session); return }
            if s2Active {
                // A start URL is waiting for the microphone reply and will record (IV62).
                guard startAwaitingMicrophone == nil else { return }
                _ = beginRecording(command.session)
            } else if !inForeground {
                write(.cannotStartInBackground, command.session)
            } else {
                handle(url: VoiceURL.start(session: command.session), inForeground: true)
            }
        }
    }

    /// `AVAudioSession.interruptionNotification` began (Behavior 8).
    public func interrupted() {
        let notifyPreview = hasPublishedPreview
        clearPreviewState(notify: notifyPreview)
        if let session = recordingSession {
            let endTask = env.beginBackgroundTask()
            let samples = env.recorder.stop()
            recordingSession = nil
            let done = releaseThenEnd(endTask)
            let seconds = Double(samples.count) / VoiceTiming.sampleRate
            if seconds < VoiceTiming.minimumInterruptedSeconds {
                write(.tooShort, session)
                done()
                unloadIfIdleInBackground()
            } else {
                recognize(samples, session: session, returnAfter: false, then: done)
            }
        }
        if s2Active { endS2Session() }
    }

    /// Called every second: heartbeats and the S2 limits.
    public func tick() {
        let now = env.now()
        if let session = recordingSession {
            if !s2Active && now - recordingStartedAt >= VoiceTiming.s1MaximumSeconds {
                // Owner decision H: the S1 limit stops like the stop button.
                env.log("voice s1_limit session=\(session)")
                stop(returnAfter: env.isForeground())
            } else {
                write(.recording, session, quiet: true)
            }
        } else if let session = recognizingSession {
            write(.recognizing, session, quiet: true)
        }
        guard s2Active, let session = s2Session else { return }
        if !env.isPiPActive()
            && (now - s2StartedAt >= VoiceTiming.s2MaximumSeconds
                || (recordingSession == nil && now - lastActivity >= VoiceTiming.s2IdleSeconds)) {
            endS2Session()
            return
        }
        try? env.store?.write(VoiceS2Session(session: session, startedAt: s2StartedAt, heartbeat: now))
    }

    /// Item #145: arms an S2 warm-standby session for Picture-in-Picture mode while foregrounded.
    /// Requests microphone permission if needed, starts the recorder in warm standby without capturing
    /// samples, writes a fresh `VoiceS2Session` heartbeat and `.idle` state so the keyboard can start
    /// recording with zero app-switching.
    public func ensureStandbyS2ForPiP(completion: ((Bool) -> Void)? = nil) {
        if s2Active {
            if let session = s2Session {
                try? env.store?.write(VoiceS2Session(session: session, startedAt: s2StartedAt, heartbeat: env.now()))
            }
            completion?(true)
            return
        }
        guard env.store != nil else {
            write(.containerUnavailable, nil)
            completion?(false)
            return
        }
        if let session = recordingSession {
            let now = env.now()
            s2Active = true
            s2Session = session
            s2StartedAt = now
            lastActivity = now
            try? env.store?.write(VoiceS2Session(session: session, startedAt: now, heartbeat: now))
            completion?(true)
            return
        }
        guard startAwaitingMicrophone == nil else {
            env.log("voice pip_standby_ignored busy")
            completion?(false)
            return
        }
        let session = "pip-\(UUID().uuidString.prefix(8).lowercased())"
        startAwaitingMicrophone = session
        microphoneRequestID &+= 1
        let requestID = microphoneRequestID
        env.requestMicrophone { [self] granted in
            // Spec 056 Behavior 11: a cancel revoked this request; a newer one may be waiting.
            guard requestID == microphoneRequestID else {
                env.log("voice mic_reply_ignored revoked session=\(session)")
                completion?(false)
                return
            }
            startAwaitingMicrophone = nil
            guard granted else {
                write(.micDenied, nil)
                completion?(false)
                return
            }
            if s2Active {
                completion?(true)
                return
            }
            do {
                try env.recorder.prepareStandby()
            } catch {
                write(.interrupted, nil)
                completion?(false)
                return
            }
            let now = env.now()
            s2Active = true
            s2Session = session
            s2StartedAt = now
            lastActivity = now
            clearPreviewState(notify: false)
            try? env.store?.write(VoiceS2Session(session: session, startedAt: now, heartbeat: now))
            write(.idle, nil)
            env.log("voice pip_standby_ready session=\(session)")
            completion?(true)
        }
    }

    /// IV66: the download ended, so the missing-model state is no longer true, here and on the keyboard.
    public func modelBecameReady() {
        if lastCode == .modelUnavailable && recordingSession == nil { write(.idle, nil) }
    }

    /// OD19: switching S2 off ends a live session, like 「結束錄音段落」.
    public func s2SwitchChanged(enabled: Bool) {
        if !enabled { endS2Session() }
    }

    /// The user ends the S2 session in the main app; also time limit, idle limit and interruption.
    public func endS2Session() {
        guard s2Active else { return }
        if recordingSession != nil { stopTapped() }
        clearPreviewState(notify: hasPublishedPreview)
        env.recorder.endSession()
        env.store?.removeS2()
        s2Active = false
        s2Session = nil
        returnStatus = .none  // IV67: no session to go back to
        if pendingRecognitions > 0 {
            finishSessionAfterRecognition = true
        } else {
            finishSession()
        }
    }

    /// Behavior 7 and OD7: the session's last state is idle, then the model is unloaded.
    private func finishSession() {
        finishSessionAfterRecognition = false
        clearPreviewState(notify: false)
        write(.idle, nil)
        env.unloadModel()
    }

    // MARK: - Private

    private func clearPreviewState(notify: Bool) {
        previewGeneration &+= 1
        isPreviewDecoding = false
        lastPreviewSampleCount = 0
        latestPreviewText = ""
        latestAudioLevel = 0
        hasPublishedPreview = false
        env.store?.removePreview()
        if notify {
            env.notifier.post(.previewUpdated)
        }
    }

    /// IV66: nobody should talk into a recording that cannot be recognized. A standby ends too, so the
    /// next voice key opens the app on its download page.
    private func refuseWithoutModel(_ session: String) {
        endS2Session()
        write(.modelUnavailable, session)
    }

    private func beginRecording(_ session: String) -> Bool {
        clearPreviewState(notify: false)
        do { try env.recorder.start() } catch {
            write(.interrupted, session)
            return false
        }
        recordingSession = session
        recordingStartedAt = env.now()
        lastActivity = env.now()
        write(.recording, session)
        return true
    }

    /// Behavior 5: S1 releases the microphone after the result; S2 keeps it until the session ends.
    /// A newer recording uses the same recorder, so a late completion never releases it (IV60).
    /// An S2 session opened meanwhile keeps the microphone until it ends (IV60).
    /// Owner decision G: the background task ends after the release.
    private func releaseThenEnd(_ endTask: @escaping () -> Void) -> () -> Void {
        let release = !s2Active
        return { [self] in
            if release && recordingSession == nil && !s2Active { env.recorder.endSession() }
            endTask()
        }
    }

    /// OD7: nothing is left to do in the background, so unload the model (IV58).
    private func unloadIfIdleInBackground() {
        if pendingRecognitions == 0 && recordingSession == nil && !s2Active && !env.isForeground() {
            env.unloadModel()
        }
    }

    private func openS2(_ session: String) {
        let now = env.now()
        s2Active = true
        s2Session = session
        s2StartedAt = now
        lastActivity = now
        try? env.store?.write(VoiceS2Session(session: session, startedAt: now, heartbeat: now))
        autoReturn()
    }

    private func recognize(_ samples: [Float], session: String, returnAfter: Bool, then done: @escaping () -> Void) {
        write(.recognizing, session)
        pendingRecognitions += 1
        recognizingSession = session
        let discardsAtStart = discards
        env.transcriber.transcribe(samples) { [self] outcome in
            lastActivity = env.now()
            defer {
                pendingRecognitions -= 1
                if pendingRecognitions == 0 {
                    recognizingSession = nil
                    cancelledRecognitions = []
                }
                done()
                if pendingRecognitions == 0 && finishSessionAfterRecognition {
                    // A newer recording owns state.json and needs the model (IV60).
                    if recordingSession == nil { finishSession() } else { finishSessionAfterRecognition = false }
                } else {
                    unloadIfIdleInBackground()
                }
            }
            let text: String? = if case let .success(raw) = outcome { env.postProcess(raw) } else { nil }
            // Asked right before the write. The keyboard's cancel may be written and not heard of yet: this text must not
            // replace one that waits (IV81).
            let isCancelled = cancelledRecognitions.remove(session) != nil
                || env.store?.command.map { $0.action == .cancel && $0.session == session } ?? false
            guard discards == discardsAtStart, !isCancelled else { report(.idle, session); return }
            guard let text else { report(.modelUnavailable, session); return }
            guard !text.isEmpty else { report(.empty, session); return }
            do {
                guard let store = env.store else { throw CocoaError(.fileNoSuchFile) }
                try store.write(VoiceResult(session: session, text: text, createdAt: env.now()))
            } catch {
                report(.containerUnavailable, session)
                return
            }
            env.notifier.post(.resultReady)
            report(.ready, session)
            env.log("voice result session=\(session) chars=\(text.count)")
            if returnAfter { autoReturn() }
            env.onDiagnostic?(.resultWritten(utf16Len: text.utf16.count))
        }
    }

    /// A completion's final state, unless a newer recording already owns `state.json` (IV60).
    private func report(_ code: VoiceStateCode, _ session: String) {
        if recordingSession == nil { write(code, session) } else { env.log("voice state_kept \(code.rawValue) session=\(session)") }
    }

    /// Behavior 11: open the resolver's target once; no retry, no other app.
    private func autoReturn() {
        switch env.resolver.target() {
        case .none:
            returnStatus = .manualReturn
            env.log("voice return manual")
        case let .url(url):
            env.open(url) { [self] opened in
                returnStatus = opened ? .opened : .manualReturn
                env.log("voice return \(opened ? "opened" : "failed")")
            }
        }
    }

    private func write(_ code: VoiceStateCode, _ session: String?, quiet: Bool = false) {
        lastCode = code
        try? env.store?.write(VoiceState(code: code, session: session, heartbeat: env.now()))
        if !quiet { env.log("voice state \(code.rawValue) session=\(session ?? "-")") }
    }
}
