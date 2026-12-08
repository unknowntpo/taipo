import Foundation
import TaipoIME
import TaipoSherpa

/// Abstraction over `SherpaOfflineRecognizer` so unit tests can inject fake loaders and timings.
public protocol OfflineSenseVoiceBackend: AnyObject, Sendable {
    func transcribe(samples: [Float]) throws -> String
    func unload()
    /// Spec 033 Behavior 11: lets the helper backend log `helper_exit reason=idle|unload`.
    func unload(reason: SenseVoiceUnloadReason)
    /// Spec 033 Behavior 9: a load that no recognition follows (`load()`) ends its request, so the
    /// next request gets a full timeout.
    func endColdStartRequest()
    /// Spec 034 Behavior 8: one chunk of a final whose whole utterance shares one budget; the
    /// request ends at `deadlineNs` (monotonic, the helper configuration's clock) if that is earlier
    /// than its own T.
    func transcribe(samples: [Float], deadlineNs: UInt64?) throws -> String
    /// Spec 050 (RR4, RR15): score 2..4 candidates via Qwen v2 `scoreCandidates` frame.
    func scoreCandidates(_ candidates: [String], timeout: TimeInterval) throws -> (scores: [Float], helperMs: Double)
}

public enum SenseVoiceUnloadReason: Sendable {
    /// The 120 s idle timer (OD2).
    case idle
    /// Engine switch, master switch off, flag off, or deinit.
    case unload
}

public extension OfflineSenseVoiceBackend {
    func unload(reason: SenseVoiceUnloadReason) { unload() }
    func endColdStartRequest() {}
    func transcribe(samples: [Float], deadlineNs: UInt64?) throws -> String { try transcribe(samples: samples) }
    func scoreCandidates(_ candidates: [String], timeout: TimeInterval) throws -> (scores: [Float], helperMs: Double) {
        throw SenseVoiceFailure.transcriptionFailed("不支援候選重排")
    }
}

/// Recognizer settings evaluated in Exp 2 (Spec 030 Evidence 1); the Z10 and Z11 targets assume them.
struct SenseVoiceBackendConfig: Equatable, Sendable {
    let numThreads: Int32
    let language: String
    let useITN: Bool

    static let evaluated = SenseVoiceBackendConfig(
        numThreads: 4,
        language: "zh",
        useITN: true
    )
}

/// The last hop to sherpa-onnx. Every recognizer setting is an explicit argument, so a test can
/// see exactly what reaches `SherpaOfflineRecognizer` (Spec 030 Behavior 3).
typealias SherpaBackendConstructor = @Sendable (
    _ libraryPath: String, _ modelPath: String, _ tokensPath: String,
    _ numThreads: Int32, _ language: String, _ useITN: Bool
) throws -> any OfflineSenseVoiceBackend

private final class SherpaOfflineBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    private var recognizer: SherpaOfflineRecognizer?

    init(recognizer: SherpaOfflineRecognizer) {
        self.recognizer = recognizer
    }

    static let construct: SherpaBackendConstructor = { libraryPath, modelPath, tokensPath, numThreads, language, useITN in
        SherpaOfflineBackend(recognizer: try SherpaOfflineRecognizer(
            libraryPath: libraryPath,
            modelPath: modelPath,
            tokensPath: tokensPath,
            numThreads: numThreads,
            language: language,
            useITN: useITN
        ))
    }

    func transcribe(samples: [Float]) throws -> String {
        guard let recognizer else {
            throw SenseVoiceFailure.loadFailed("SenseVoice 尚未載入")
        }
        return try recognizer.transcribe(samples: samples, sampleRate: 16_000)
    }

    func unload() {
        recognizer = nil
    }
}

public enum SenseVoiceFailure: LocalizedError, Equatable {
    case missingRuntime(String)
    case missingModelFiles([String])
    case loadFailed(String)
    case transcriptionFailed(String)
    /// Spec 030 Z13: zh-TW output was requested but the bundled OpenCC dictionaries are unavailable.
    case conversionUnavailable

    public var errorDescription: String? {
        switch self {
        case let .missingRuntime(path):
            return "找不到 sherpa-onnx runtime（\(VoicePrivacyLog.redactHomePath(path))）"
        case let .missingModelFiles(paths):
            let names = paths.map { VoicePrivacyLog.redactHomePath($0) }.joined(separator: ", ")
            return "缺少 SenseVoice 模型檔（\(names)）"
        case let .loadFailed(detail):
            return "SenseVoice 載入失敗：\(VoicePrivacyLog.redactHomePath(detail))"
        case let .transcriptionFailed(detail):
            return "SenseVoice 辨識失敗：\(VoicePrivacyLog.redactHomePath(detail))"
        case .conversionUnavailable:
            return "繁體轉換詞典缺失，未送出文字"
        }
    }
}

/// Experimental SenseVoice-Small int8 recognizer (Spec 030):
/// - OD1=B: configurable `zh-TW` (bundled OpenCC `s2twp`) / `zh-CN` pass-through before `FillerFilter.clean`
/// - OD2=A: lazy on-demand load on first `transcribe`, auto-unload after 120 s idle
/// - OD3 (Owner amendment 2026-11-24, Z14): lowercases ASCII letters after OpenCC
public final class SenseVoiceRecognizer: ManagedSpeechRecognizer, @unchecked Sendable {
    public typealias IdleCanceller = @Sendable () -> Void
    public typealias IdleScheduler = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> IdleCanceller
    public typealias BackendFactory = @Sendable (URL, URL, URL) throws -> any OfflineSenseVoiceBackend

    public static let defaultIdleTimeout: TimeInterval = 120.0

    public static let defaultIdleScheduler: IdleScheduler = { delay, work in
        let task = Task {
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            work()
        }
        return { task.cancel() }
    }

    public static let defaultMakeBackend: BackendFactory = { libraryURL, modelURL, tokensURL in
        try makeCheckedBackend(libraryURL, modelURL, tokensURL, construct: SherpaOfflineBackend.construct)
    }

    /// Pre-checks the three files, then builds the backend with `SenseVoiceBackendConfig.evaluated`.
    static func makeCheckedBackend(
        _ libraryURL: URL, _ modelURL: URL, _ tokensURL: URL,
        construct: SherpaBackendConstructor
    ) throws -> any OfflineSenseVoiceBackend {
        let fm = FileManager.default
        guard fm.fileExists(atPath: libraryURL.path) else {
            throw SenseVoiceFailure.missingRuntime(libraryURL.path)
        }
        let missing = [modelURL, tokensURL].filter { !fm.fileExists(atPath: $0.path) }.map(\.path)
        if !missing.isEmpty {
            throw SenseVoiceFailure.missingModelFiles(missing)
        }
        let config = SenseVoiceBackendConfig.evaluated
        do {
            return try construct(libraryURL.path, modelURL.path, tokensURL.path,
                                 config.numThreads, config.language, config.useITN)
        } catch let failure as SenseVoiceFailure {
            throw failure
        } catch let termination as SenseVoiceHelperTermination {
            throw termination
        } catch {
            throw SenseVoiceFailure.loadFailed("\(error)")
        }
    }

    private let libraryURL: URL
    private let modelURL: URL
    private let tokensURL: URL
    private let idleTimeout: TimeInterval
    private let outputScriptProvider: @Sendable () -> VoiceOutputScript
    private let converterProvider: @Sendable () throws -> OpenCCConverter
    private let makeBackend: BackendFactory
    private let scheduleIdle: IdleScheduler
    private let onLog: (@Sendable (String) -> Void)?
    /// The log label. Spec 034 Behavior 2: `Qwen3ASRRecognizer` reuses this helper lifecycle (queue,
    /// idle timer, relaunch rule) under its own label, and never the Z14 casing (raw path only).
    let engine: VoiceEngine

    private let queue = DispatchQueue(label: "com.unknowntpo.inputmethod.Taipo.sensevoice", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Bool>()

    // Only accessed on `queue`.
    private var backend: (any OfflineSenseVoiceBackend)? {
        didSet {
            let isNowLoaded = backend != nil
            launchLock.withLock { loaded = isNowLoaded }
        }
    }
    private var cancelIdleTimer: IdleCanceller?
    private var idleGeneration: UInt64 = 0
    /// Spec 033 Behavior 6 (OD6): after any helper failure (crash, kill, timeout, protocol error,
    /// launch failure, load `error`), previews do not launch a new one; only a final does.
    /// Cleared by a successful load and by any normal unload.
    private var previewRestartBlocked = false
    /// Spec 034 QW32 & Spec 050 B1: lock-backed state readable in O(1) without waiting on `queue`
    /// so main-thread checks (`isLoaded`, `isLaunchingBackend`, `backendLaunches`) never block while
    /// a launch or slow `transcribe` holds the voice serial queue.
    private let launchLock = NSLock()
    private var launching = false
    private var launches = 0
    private var loaded = false
    /// Spec 050 (RR16): non-zero while a voice request is pending/active so queued reranks yield before I/O.
    private var voicePreemptDepth = 0
    /// Tests only (RR16): runs on `queue` right before the pre-pipe preemption/cancellation check.
    var beforeRerankOnQueue: (@Sendable () -> Void)?
    /// Read by `Qwen3ASRRecognizer.isStartingHelper` only; SenseVoice never shows a warm-up hint.
    var isLaunchingBackend: Bool { launchLock.withLock { launching } }
    /// Launches begun so far, counted when `makeBackend` starts. Read by `Qwen3ASRRecognizer.helperLaunches` only.
    var backendLaunches: Int { launchLock.withLock { launches } }
    private var hasPendingVoicePreempt: Bool { launchLock.withLock { voicePreemptDepth > 0 } }

    public func beginVoicePreempt() {
        launchLock.withLock { voicePreemptDepth += 1 }
    }

    public func endVoicePreempt() {
        launchLock.withLock { voicePreemptDepth = max(0, voicePreemptDepth - 1) }
    }

    public convenience init(
        libraryURL: URL = VoiceSettings.sherpaLibraryURL,
        modelURL: URL = VoiceSettings.senseVoiceModelURL,
        tokensURL: URL = VoiceSettings.senseVoiceTokensURL,
        idleTimeout: TimeInterval = SenseVoiceRecognizer.defaultIdleTimeout,
        outputScriptProvider: @escaping @Sendable () -> VoiceOutputScript = { VoiceSettings.outputScript() },
        converterProvider: @escaping @Sendable () throws -> OpenCCConverter = { try OpenCCConverter.bundled() },
        makeBackend: @escaping BackendFactory = SenseVoiceRecognizer.defaultMakeBackend,
        scheduleIdle: @escaping IdleScheduler = SenseVoiceRecognizer.defaultIdleScheduler,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.init(engine: .senseVoice, libraryURL: libraryURL, modelURL: modelURL, tokensURL: tokensURL,
                  idleTimeout: idleTimeout, outputScriptProvider: outputScriptProvider,
                  converterProvider: converterProvider, makeBackend: makeBackend, scheduleIdle: scheduleIdle,
                  onLog: onLog)
    }

    init(
        engine: VoiceEngine,
        libraryURL: URL = VoiceSettings.sherpaLibraryURL,
        modelURL: URL = VoiceSettings.senseVoiceModelURL,
        tokensURL: URL = VoiceSettings.senseVoiceTokensURL,
        idleTimeout: TimeInterval = SenseVoiceRecognizer.defaultIdleTimeout,
        outputScriptProvider: @escaping @Sendable () -> VoiceOutputScript = { VoiceSettings.outputScript() },
        converterProvider: @escaping @Sendable () throws -> OpenCCConverter = { try OpenCCConverter.bundled() },
        makeBackend: @escaping BackendFactory = SenseVoiceRecognizer.defaultMakeBackend,
        scheduleIdle: @escaping IdleScheduler = SenseVoiceRecognizer.defaultIdleScheduler,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.libraryURL = libraryURL
        self.modelURL = modelURL
        self.tokensURL = tokensURL
        self.idleTimeout = idleTimeout
        self.outputScriptProvider = outputScriptProvider
        self.converterProvider = converterProvider
        self.makeBackend = makeBackend
        self.scheduleIdle = scheduleIdle
        self.onLog = onLog
        self.engine = engine
        queue.setSpecific(key: queueKey, value: true)
    }

    deinit {
        cancelIdleTimer?()
        backend?.unload()
        backend = nil
    }

    /// Non-blocking O(1) lock-backed loaded state (Spec 050 Behavior 5): safe to read from the
    /// main thread without waiting on `queue`. Authoritative operations on `queue` still check
    /// `self.backend` directly so any lock-to-queue race stays zero-spawn.
    public var isLoaded: Bool {
        launchLock.withLock { loaded }
    }

    public func load() async throws {
        try await onQueue {
            try self.ensureLoadedLocked().endColdStartRequest()
            self.armIdleTimerLocked()
        }
    }

    public func unload() {
        queue.async {
            self.unloadLocked(action: "unload")
        }
    }

    public func unloadAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.unloadLocked(action: "unload")
                continuation.resume()
            }
        }
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        try await run(samples, logsRecognition: true)
    }

    /// Spec 031 Behavior 11: same inference, load and idle timer as `transcribe`, but no per-call
    /// `recognitionEvent`; the session writes one `preview_summary` per recording instead.
    public func previewTranscribe(_ samples: [Float]) async throws -> String {
        try await run(samples, logsRecognition: false)
    }

    private func run(_ samples: [Float], logsRecognition: Bool) async throws -> String {
        try Task.checkCancellation()
        guard !samples.isEmpty else { return "" }
        beginVoicePreempt()
        defer { endVoicePreempt() }
        let text = try await onQueue {
            try self.runLocked(samples, logsRecognition: logsRecognition)
        }
        try Task.checkCancellation()
        return text
    }

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let result = Result { try work() }
                continuation.resume(with: result)
            }
        }
    }

    private func syncOnQueue<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            return try work()
        }
        return try queue.sync(execute: work)
    }

    private func ensureLoadedLocked() throws -> any OfflineSenseVoiceBackend {
        if let existing = backend {
            return existing
        }
        let startNs = DispatchTime.now().uptimeNanoseconds
        let created: any OfflineSenseVoiceBackend
        do {
            launchLock.withLock { launching = true; launches += 1 }
            defer { launchLock.withLock { launching = false } }
            created = try makeBackend(libraryURL, modelURL, tokensURL)
        } catch let termination as SenseVoiceHelperTermination {
            previewRestartBlocked = true
            throw termination.failure
        }
        let loadMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
        backend = created
        previewRestartBlocked = false
        onLog?(VoicePrivacyLog.lifecycleEvent(backend: engine, action: "load", loadMs: loadMs))
        return created
    }

    private func runLocked(_ samples: [Float], logsRecognition: Bool) throws -> String {
        let script = outputScriptProvider()
        // Z13: resolve the converter before touching the idle timer, so a warm backend keeps its
        // timer, and never fall back to unconverted Simplified text.
        let converter: OpenCCConverter?
        if script == .traditionalTW {
            do {
                converter = try converterProvider()
            } catch {
                if logsRecognition {
                    onLog?(VoicePrivacyLog.lifecycleEvent(backend: .senseVoice, action: "opencc_unavailable"))
                }
                throw SenseVoiceFailure.conversionUnavailable
            }
        } else {
            converter = nil
        }

        let logRecognition = logsRecognition ? onLog : nil
        let startNs = DispatchTime.now().uptimeNanoseconds
        let raw: String
        do {
            raw = try rawLocked(samples, isFinal: logsRecognition, deadlineNs: nil)
        } catch {
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
            logRecognition?(VoicePrivacyLog.recognitionEvent(backend: .senseVoice, script: script, elapsedMs: elapsedMs, chars: 0, error: true))
            throw error
        }
        let converted = SenseVoiceCasing.lowercaseASCII(converter?.convert(raw, script: script) ?? raw)
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
        logRecognition?(VoicePrivacyLog.recognitionEvent(backend: .senseVoice, script: script, elapsedMs: elapsedMs, chars: converted.count))
        return converted
    }

    /// Spec 034 Behavior 8: one helper request with no conversion, casing or `recognitionEvent`.
    /// `isFinal` picks the Spec 033 Behavior 6 rule: only a final may relaunch after a failure. The
    /// idle timer, load, failure handling and relaunch rule are the ones `transcribe` uses.
    func rawTranscribe(_ samples: [Float], isFinal: Bool, deadlineNs: UInt64? = nil) async throws -> String {
        try Task.checkCancellation()
        guard !samples.isEmpty else { return "" }
        beginVoicePreempt()
        defer { endVoicePreempt() }
        let text = try await onQueue {
            try self.rawLocked(samples, isFinal: isFinal, deadlineNs: deadlineNs)
        }
        try Task.checkCancellation()
        return text
    }

    /// Spec 050 (RR4, RR10, RR15, RR16, OD-3=A): warm-only candidate `log P` scoring.
    /// Never calls `ensureLoadedLocked()`, sets `previewRestartBlocked = true` on helper termination
    /// (preserving Spec 033 Behavior 6 / OD6 adopted by Spec 034:227), and (OD-3=A) never resets or
    /// re-arms the 120 s voice idle unload timer.
    public func scoreCandidatesIfWarm(
        _ candidates: [String],
        timeout: TimeInterval = VoiceHelperConfiguration.defaultRerankTimeout
    ) async -> QwenRerankBackendOutcome {
        guard !Task.isCancelled else { return .skipped(.cancelled) }
        guard !isLaunchingBackend else { return .skipped(.starting) }
        guard !hasPendingVoicePreempt else { return .skipped(.voiceBusy) }
        return await withCheckedContinuation { continuation in
            queue.async {
                self.beforeRerankOnQueue?()
                if Task.isCancelled {
                    continuation.resume(returning: .skipped(.cancelled))
                    return
                }
                if self.hasPendingVoicePreempt {
                    continuation.resume(returning: .skipped(.voiceBusy))
                    return
                }
                // Strict zero-cold-boot guard (RR10): never launch a helper for typing rerank.
                guard let loaded = self.backend else {
                    continuation.resume(returning: .skipped(.notWarm))
                    return
                }
                // OD-3=A: intentionally do NOT cancel or re-arm the 120 s voice idle timer.
                let sentNs = DispatchTime.now().uptimeNanoseconds
                do {
                    let result = try loaded.scoreCandidates(candidates, timeout: timeout)
                    let rtMs = Double(DispatchTime.now().uptimeNanoseconds - sentNs) / 1e6
                    continuation.resume(returning: .scores(result.scores, helperMs: result.helperMs, roundTripMs: rtMs))
                } catch let termination as SenseVoiceHelperTermination {
                    // Already reaped by VoiceHelperBackend; drop reference and block preview relaunch
                    // until an explicit final transcribe (Spec 033 Behavior 6 / OD6; Spec 034:227).
                    self.backend = nil
                    self.previewRestartBlocked = true
                    continuation.resume(returning: .failed(termination.reason.rawValue))
                } catch {
                    // Helper returned an error code (e.g. `.scoringFailed`) and remains alive.
                    continuation.resume(returning: .failed("scoring_failed"))
                }
            }
        }
    }

    private func rawLocked(_ samples: [Float], isFinal: Bool, deadlineNs: UInt64?) throws -> String {
        cancelIdleTimer?()
        cancelIdleTimer = nil
        idleGeneration &+= 1

        if backend == nil, !isFinal, previewRestartBlocked {
            throw SenseVoiceFailure.loadFailed("語音子程序異常結束，下一次定稿時重新啟動")
        }
        let loaded = try ensureLoadedLocked()

        do {
            let raw = try loaded.transcribe(samples: samples, deadlineNs: deadlineNs)
            armIdleTimerLocked()
            return raw
        } catch let termination as SenseVoiceHelperTermination {
            // Behavior 5: the helper is already reaped; drop it so the next request relaunches.
            backend = nil
            previewRestartBlocked = true
            throw termination.failure
        } catch let failure as SenseVoiceFailure {
            armIdleTimerLocked()
            throw failure
        } catch {
            armIdleTimerLocked()
            throw SenseVoiceFailure.transcriptionFailed("\(error)")
        }
    }

    private func armIdleTimerLocked() {
        cancelIdleTimer?()
        cancelIdleTimer = nil
        guard backend != nil, idleTimeout > 0 else { return }
        idleGeneration &+= 1
        let expectedGeneration = idleGeneration
        cancelIdleTimer = scheduleIdle(idleTimeout) { [weak self] in
            self?.idleTimerFired(expectedGeneration: expectedGeneration)
        }
    }

    private func idleTimerFired(expectedGeneration: UInt64) {
        syncOnQueue {
            guard self.idleGeneration == expectedGeneration else { return }
            self.unloadLocked(action: "unload_idle")
        }
    }

    private func unloadLocked(action: String) {
        cancelIdleTimer?()
        cancelIdleTimer = nil
        idleGeneration &+= 1
        // A normal end (idle, switch, master switch) lifts the Behavior 6 rule.
        previewRestartBlocked = false
        if let existing = backend {
            existing.unload(reason: action == "unload_idle" ? .idle : .unload)
            backend = nil
            onLog?(VoicePrivacyLog.lifecycleEvent(backend: engine, action: action))
        }
    }
}

/// Spec 030 Z14 (Owner amendment of OD3, 2026-11-24): SenseVoice spells English in capitals; the
/// measured best rule lowercases every ASCII letter. Runs after OpenCC and before `FillerFilter`.
enum SenseVoiceCasing {
    static func lowercaseASCII(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if (0x41...0x5A).contains(scalar.value), let lower = Unicode.Scalar(scalar.value + 0x20) {
                scalars.append(lower)
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}
