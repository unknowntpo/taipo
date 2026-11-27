import Foundation

// Spec 037 Behavior 5, 7, 8, 11: the main app's side. Recording, recognition, URL opening and the
// clock are injected; the iOS app supplies AVAudioEngine, sherpa-onnx and UIApplication.

public protocol VoiceAudioRecorder: AnyObject {
    /// Starts capturing 16 kHz mono. Throws when the audio session cannot start.
    func start() throws
    /// Stops capturing and returns the samples. Audio stays in memory only (Behavior 5).
    func stop() -> [Float]
    /// S2: releases the microphone at the end of a session (Behavior 7).
    func endSession()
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

    public init(store: VoiceStore?, recorder: VoiceAudioRecorder, transcriber: VoiceTranscriber,
                postProcess: @escaping (String) -> String, now: @escaping () -> Double,
                notifier: VoiceNotifier, resolver: ReturnTargetResolver,
                open: @escaping (URL, @escaping (Bool) -> Void) -> Void, s2Enabled: @escaping () -> Bool,
                requestMicrophone: @escaping (@escaping (Bool) -> Void) -> Void,
                log: @escaping (String) -> Void = { _ in }, unloadModel: @escaping () -> Void = {},
                isForeground: @escaping () -> Bool = { true },
                beginBackgroundTask: @escaping () -> (() -> Void) = { {} }) {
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
    }
}

public final class VoiceSessionController {
    public private(set) var returnStatus: ReturnStatus = .none
    /// The session whose audio is being captured now.
    public private(set) var recordingSession: String?
    public private(set) var s2Active = false
    /// The last status code written, for the debug section (IV29). Never text.
    public private(set) var lastCode: VoiceStateCode = .idle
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
    /// When the current recording started (S1 limit, Owner decision H).
    private var recordingStartedAt: Double = 0
    /// A start waiting for the microphone prompt (IV62).
    private var startAwaitingMicrophone: String?

    public init(environment: VoiceAppEnvironment) { env = environment }

    /// `taipo://voice/start?session=…` arrived (Behavior 5, 7).
    public func handle(url: URL, inForeground: Bool) {
        guard let session = VoiceURL.startSession(in: url) else { return }
        guard recordingSession == nil, startAwaitingMicrophone == nil else { env.log("voice start_ignored busy"); return }
        guard env.store != nil else { write(.containerUnavailable, session); return }
        guard inForeground else { write(.cannotStartInBackground, session); return }
        returnStatus = .none
        startAwaitingMicrophone = session
        env.requestMicrophone { [self] granted in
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

    /// Stops the current recording. Only the main app's own stop in S1 returns to the target app; a stop
    /// sent by the keyboard (S2 segment, or OD17 in S1) leaves the user where they are.
    private func stop(returnAfter: Bool) {
        guard let session = recordingSession else { return }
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
        case .start:
            guard recordingSession == nil else { return }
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
        if now - s2StartedAt >= VoiceTiming.s2MaximumSeconds
            || (recordingSession == nil && now - lastActivity >= VoiceTiming.s2IdleSeconds) {
            endS2Session()
            return
        }
        try? env.store?.write(VoiceS2Session(session: session, startedAt: s2StartedAt, heartbeat: now))
    }

    /// OD19: switching S2 off ends a live session, like 「結束錄音段落」.
    public func s2SwitchChanged(enabled: Bool) {
        if !enabled { endS2Session() }
    }

    /// The user ends the S2 session in the main app; also time limit, idle limit and interruption.
    public func endS2Session() {
        guard s2Active else { return }
        if recordingSession != nil { stopTapped() }
        env.recorder.endSession()
        env.store?.removeS2()
        s2Active = false
        s2Session = nil
        if pendingRecognitions > 0 {
            finishSessionAfterRecognition = true
        } else {
            finishSession()
        }
    }

    /// Behavior 7 and OD7: the session's last state is idle, then the model is unloaded.
    private func finishSession() {
        finishSessionAfterRecognition = false
        write(.idle, nil)
        env.unloadModel()
    }

    // MARK: - Private

    private func beginRecording(_ session: String) -> Bool {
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
        env.transcriber.transcribe(samples) { [self] outcome in
            lastActivity = env.now()
            defer {
                pendingRecognitions -= 1
                if pendingRecognitions == 0 { recognizingSession = nil }
                done()
                if pendingRecognitions == 0 && finishSessionAfterRecognition {
                    // A newer recording owns state.json and needs the model (IV60).
                    if recordingSession == nil { finishSession() } else { finishSessionAfterRecognition = false }
                } else {
                    unloadIfIdleInBackground()
                }
            }
            switch outcome {
            case .failure:
                report(.modelUnavailable, session)
            case let .success(raw):
                let text = env.postProcess(raw)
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
            }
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
