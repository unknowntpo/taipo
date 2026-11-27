import Foundation
import TaipoIME
import TaipoVoiceHelperProtocol

/// Spec 034: a readable Qwen failure. File names only, never a path (QW10).
public enum Qwen3ASRFailure: LocalizedError, Equatable {
    case missingModel([String])
    case loadFailed(String)
    case transcriptionFailed(String)
    /// Spec 030 Z13: zh-TW output was requested but the bundled OpenCC dictionaries are unavailable.
    case conversionUnavailable

    public var errorDescription: String? {
        switch self {
        case let .missingModel(names):
            return "缺少 Qwen3-ASR 模型檔（\(names.joined(separator: ", "))）"
        case let .loadFailed(detail):
            return "Qwen3-ASR 載入失敗：\(VoicePrivacyLog.redactHomePath(detail))"
        case let .transcriptionFailed(detail):
            return "Qwen3-ASR 辨識失敗：\(VoicePrivacyLog.redactHomePath(detail))"
        case .conversionUnavailable:
            return "繁體轉換詞典缺失，未送出文字"
        }
    }

    /// Maps the shared helper lifecycle's failure to Qwen's own wording.
    static func from(_ error: Error) -> Error {
        guard let failure = error as? SenseVoiceFailure else { return error }
        switch failure {
        case let .missingModelFiles(paths): return missingModel(paths.map { URL(fileURLWithPath: $0).lastPathComponent })
        case let .missingRuntime(path): return loadFailed(URL(fileURLWithPath: path).lastPathComponent)
        case let .loadFailed(detail): return loadFailed(detail)
        case let .transcriptionFailed(detail): return transcriptionFailed(detail)
        case .conversionUnavailable: return conversionUnavailable
        }
    }
}

/// Spec 034 Behavior 2, 5–11, 13: Qwen3-ASR in `TaipoQwenHelper`.
///
/// The helper lifecycle (serial queue, 120 s idle end, reap on unload, the Spec 033 Behavior 6
/// relaunch rule, per-request T) is the Spec 033 one: `core` is a `SenseVoiceRecognizer` labelled
/// `qwen3-asr-0.6b-mlx4` whose backend is a protocol-version-2 helper. Only its raw path is used, so
/// the Z14 lowercasing and the SenseVoice log label never apply. This class adds the VAD gate,
/// chunking, joining, `s2twp` once on the joined text, and one log line per final.
public final class Qwen3ASRRecognizer: ManagedSpeechRecognizer, @unchecked Sendable {
    /// Spec 034 OD8: the Qwen preview interval I_Q.
    public static let previewInterval = 0.8
    /// Behavior 11 (Owner decision 2026-11-25, QW32): the bar text after a cold start in this
    /// recording, until the first preview text.
    public static let warmingUpHint = "Qwen 載入中…"
    /// Behavior 3: the MLX buffer cache limit sent in `load`: Stage 0 Round 3 setting G, decimal
    /// 1,000 MB. With 0 or 32 MB, freed Metal buffers outside MLX's own accounting pushed the
    /// helper's peak over 1,200 MB. The helper itself sets `memoryLimit` from the weight sizes
    /// (Stage 5, D4: `QwenModelFiles.memoryLimitBytes`).
    public static let defaultCacheLimitBytes: UInt64 = 1_000_000_000
    /// Behavior 9 (OD3).
    public static let language = "Chinese"
    /// Read by `mlx-audio-swift` `Qwen3ASRModel.fromModelDirectory` (v0.2.1): `config.json`, the
    /// tokenizer sources, and at least one `.safetensors` file.
    public static let requiredModelFiles = VoiceSettings.qwenRequiredModelFiles
    /// Behavior 8 (Owner decision 2026-11-25): each chunk after the first adds this to the final's
    /// budget T, so 1 chunk = 10 s and 6 chunks = 35 s. Each request still ends at T.
    public static let defaultExtraChunkBudget: TimeInterval = 5
    /// Spec 034 Stage 4 (2026-11-25): the limit of the one warm-up `score` request that follows a
    /// decision's launch. Longer than the 2 s decision limit, so a slow first decode is not reaped.
    public static let defaultDecisionWarmUpTimeout: TimeInterval = 5
    /// Illustrative warm-up candidates (never typed text); the result is discarded.
    static let decisionWarmUpTexts = ["今天天氣很好", "金天天氣很好"]

    /// Behavior 8: the final's budget for `chunks` chunks: T + extra × (chunks − 1); T for 0 or 1.
    public static func finalBudget(chunks: Int, requestTimeout: TimeInterval,
                                   extraChunkBudget: TimeInterval = defaultExtraChunkBudget) -> TimeInterval {
        max(0, requestTimeout) + max(0, extraChunkBudget) * Double(max(0, chunks - 1))
    }

    private let core: SenseVoiceRecognizer
    private let helper: VoiceHelperConfiguration
    private let outputScriptProvider: @Sendable () -> VoiceOutputScript
    private let converterProvider: @Sendable () throws -> OpenCCConverter
    private let onLog: (@Sendable (String) -> Void)?
    private let extraChunkBudget: TimeInterval
    private let decisionWarmUp: SenseVoiceRecognizer.DecisionWarmUp
    /// Tests only: runs on the recognizer's task after chunk `n` (1-based) returns, before the next.
    var afterChunk: (@Sendable (Int) -> Void)?

    /// `modelDirectory`: that directory, always (tools and tests). nil (the IME): at each launch,
    /// `QwenModelFiles.preferredDirectory` under `modelsRoot`, the 8-bit encoder directory when it is
    /// valid, else the 4-bit one (Stage 5, D3).
    public init(
        modelDirectory: URL? = nil,
        modelsRoot: URL = VoiceSettings.modelDirectory,
        helper: VoiceHelperConfiguration,
        cacheLimitBytes: UInt64 = Qwen3ASRRecognizer.defaultCacheLimitBytes,
        idleTimeout: TimeInterval = SenseVoiceRecognizer.defaultIdleTimeout,
        extraChunkBudget: TimeInterval = Qwen3ASRRecognizer.defaultExtraChunkBudget,
        outputScriptProvider: @escaping @Sendable () -> VoiceOutputScript = { VoiceSettings.outputScript() },
        converterProvider: @escaping @Sendable () throws -> OpenCCConverter = { try OpenCCConverter.bundled() },
        scheduleIdle: @escaping SenseVoiceRecognizer.IdleScheduler = SenseVoiceRecognizer.defaultIdleScheduler,
        decisionWarmUpTimeout: TimeInterval = Qwen3ASRRecognizer.defaultDecisionWarmUpTimeout,
        decisionClock: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) },
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.helper = helper
        self.outputScriptProvider = outputScriptProvider
        self.converterProvider = converterProvider
        self.onLog = onLog
        self.extraChunkBudget = extraChunkBudget
        let directory: @Sendable () -> URL = {
            modelDirectory ?? VoiceSettings.qwenActiveModelDirectory(modelsRoot: modelsRoot)
        }
        // Stage 5 (D4): a voice launch loads the audio encoder; a decision's launch does not, and the
        // helper loads it on the first voice request.
        let launch: @Sendable (Bool) throws -> any OfflineSenseVoiceBackend = { audioEncoder in
            let resolved = directory()
            try Self.checkModel(resolved)
            let load = VoiceHelperFrame.QwenLoadRequest(modelDirectory: resolved.path, language: Self.language,
                                                        cacheLimitBytes: cacheLimitBytes, audioEncoder: audioEncoder)
            return try VoiceHelperBackend.launch(helper, load: .qwen(load), onLog: onLog)
        }
        let unresolved = modelDirectory ?? VoiceSettings.qwenModelDirectory(modelsRoot: modelsRoot)
        core = SenseVoiceRecognizer(
            engine: .qwen3ASR,
            libraryURL: unresolved, modelURL: unresolved, tokensURL: unresolved,
            idleTimeout: idleTimeout,
            outputScriptProvider: outputScriptProvider,
            converterProvider: converterProvider,
            makeBackend: { _, _, _ in try launch(true) },
            makeDecisionBackend: { _, _, _ in try launch(false) },
            scheduleIdle: scheduleIdle,
            decisionClock: decisionClock,
            onLog: onLog
        )
        decisionWarmUp = .init(prefix: DecisionPolicy.languagePrompt, texts: Self.decisionWarmUpTexts,
                               timeout: decisionWarmUpTimeout)
    }

    /// Behavior 15: a missing or incomplete model directory fails before any launch (QW10).
    static func checkModel(_ directory: URL) throws {
        let fm = FileManager.default
        var missing = requiredModelFiles.filter { !fm.fileExists(atPath: directory.appendingPathComponent($0).path) }
        let weights = (try? fm.contentsOfDirectory(atPath: directory.path))?.contains { $0.hasSuffix(".safetensors") } ?? false
        if !weights { missing.append("*.safetensors") }
        guard missing.isEmpty else {
            throw SenseVoiceFailure.missingModelFiles(missing.map { directory.appendingPathComponent($0).path })
        }
    }

    public var isLoaded: Bool { core.isLoaded }

    /// QW32: launched, `ready` not yet received. Never waits for the serial queue.
    public var isStartingHelper: Bool { core.isLaunchingBackend }

    /// QW32: helper launches begun so far (counted at launch, before `ready`). Never waits for the serial queue.
    public var helperLaunches: Int { core.backendLaunches }

    /// Spec 034 Stage 4: the helper state a decision sees. Never waits for the serial queue.
    public var decisionHelperState: SharedLLMDecisionAdmission.HelperState { core.decisionHelperState }

    /// QW35 test seam (`SenseVoiceRecognizer.beforeCallerResumes`); nil outside tests.
    var beforeCallerResumes: (@Sendable () -> Void)? {
        get { core.beforeCallerResumes }
        set { core.beforeCallerResumes = newValue }
    }

    /// Spec 034 Stage 4: a decision's background launch (no audio encoder, Stage 5 D4), then one
    /// warm-up `score`. After a helper failure of any cause it launches only once the failure is 120 s
    /// old (Stage 5, D2).
    public func loadForDecision() async throws {
        do { try await core.loadForDecision(warmUp: decisionWarmUp) } catch { throw Qwen3ASRFailure.from(error) }
    }

    /// Spec 034 Stage 4: candidate scores, or nil when the helper is not ready or the queue is busy.
    public func scoreIfReady(prefix: String, texts: [String], timeout: TimeInterval) async throws -> [Double]? {
        do { return try await core.scoreIfReady(prefix: prefix, texts: texts, timeout: timeout) } catch {
            throw Qwen3ASRFailure.from(error)
        }
    }

    public func load() async throws {
        do { try await core.load() } catch { throw Qwen3ASRFailure.from(error) }
    }

    public func unload() { core.unload() }

    public func unloadAndWait() async { await core.unloadAndWait() }

    /// Behavior 8: gate, then each chunk in order with one request in flight; any chunk failure fails
    /// the whole utterance with no partial text. All chunks share one budget, `finalBudget` (2026-11-25).
    public func transcribe(_ samples: [Float]) async throws -> String {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let script = outputScriptProvider()
        func elapsedMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6 }
        let chunks = QwenSpeechGate.chunks(samples)
        guard !chunks.isEmpty else {
            // Behavior 5: no request, no helper; Spec 012 inserts nothing for an empty result.
            onLog?(VoicePrivacyLog.qwenRecognitionEvent(script: script, elapsedMs: elapsedMs(), chars: 0, chunks: 0, speech: false))
            return ""
        }
        func fail(_ error: Error, sent: Int) -> Error {
            onLog?(VoicePrivacyLog.qwenRecognitionEvent(script: script, elapsedMs: elapsedMs(), chars: 0, chunks: sent,
                                                        speech: true, error: true))
            return Qwen3ASRFailure.from(error)
        }
        let converter: OpenCCConverter?
        do {
            converter = try resolveConverter(script)
        } catch {
            throw fail(error, sent: 0)
        }
        let budget = Self.finalBudget(chunks: chunks.count, requestTimeout: helper.timeout, extraChunkBudget: extraChunkBudget)
        let deadlineNs = helper.now() + UInt64(budget * 1e9)
        var texts: [String] = []
        for (index, chunk) in chunks.enumerated() {
            let wasLoaded = core.isLoaded
            do {
                texts.append(try await core.rawTranscribe(Array(samples[chunk]), isFinal: true, deadlineNs: deadlineNs))
            } catch {
                // The failing chunk counts only if its request was written: the helper was already
                // loaded, or the failure came from the transcribe step (a launch or `load` failure
                // never sends a `transcribe` frame).
                let sent = wasLoaded || Self.isTranscribeFailure(error)
                throw fail(error, sent: texts.count + (sent ? 1 : 0))
            }
            if index + 1 < chunks.count { afterChunk?(index + 1) }
        }
        let joined = QwenSpeechGate.join(texts)
        // Behavior 10: s2twp once on the joined text; English keeps Qwen's casing (no Z14).
        let text = converter?.convert(joined, script: script) ?? joined
        onLog?(VoicePrivacyLog.qwenRecognitionEvent(script: script, elapsedMs: elapsedMs(), chars: text.count,
                                                    chunks: chunks.count, speech: true))
        return text
    }

    /// Behavior 8: `VoiceSession` waits exactly the budget that `transcribe` uses for these samples.
    public func recognitionTimeout(for samples: [Float]) -> TimeInterval {
        Self.finalBudget(chunks: QwenSpeechGate.chunks(samples).count, requestTimeout: helper.timeout,
                         extraChunkBudget: extraChunkBudget)
    }

    static func isTranscribeFailure(_ error: Error) -> Bool {
        if case .transcriptionFailed = error as? SenseVoiceFailure { return true }
        return false
    }

    /// Spec 031 preview on the tail window, ungated; `previewOutcome` applies the gate first.
    public func previewTranscribe(_ samples: [Float]) async throws -> String {
        let script = outputScriptProvider()
        do {
            let converter = try resolveConverter(script)
            let raw = try await core.rawTranscribe(samples, isFinal: false)
            return converter?.convert(raw, script: script) ?? raw
        } catch {
            throw Qwen3ASRFailure.from(error)
        }
    }

    /// Behavior 5: a tail window with no speech sends nothing.
    public func previewOutcome(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        guard QwenSpeechGate.decide(samples).passes else { return .gated }
        return .text(try await previewTranscribe(samples))
    }

    /// Z13: never fall back to unconverted Simplified text.
    private func resolveConverter(_ script: VoiceOutputScript) throws -> OpenCCConverter? {
        guard script == .traditionalTW else { return nil }
        do {
            return try converterProvider()
        } catch {
            onLog?(VoicePrivacyLog.lifecycleEvent(backend: .qwen3ASR, action: "opencc_unavailable"))
            throw Qwen3ASRFailure.conversionUnavailable
        }
    }
}

/// Spec 034 Behavior 16 (OD11 plan C): may a candidate decision use the shared helper now? A
/// decision never waits for a launch or a load; it keeps the original candidate order until the
/// helper is ready, and only an absent helper is launched (in the background).
public enum SharedLLMDecisionAdmission {
    public enum HelperState: Sendable, Equatable {
        case absent
        /// Launched, `ready` not yet received.
        case starting
        case ready
        /// Spec 034 Stage 4: ready (or about to launch) but the serial queue has a request running or
        /// waiting; voice goes first.
        case busy
    }

    public enum Action: Sendable, Equatable {
        case originalOrder(launchInBackground: Bool)
        case askHelper
    }

    public static func admit(_ state: HelperState) -> Action {
        switch state {
        case .absent: return .originalOrder(launchInBackground: true)
        case .starting: return .originalOrder(launchInBackground: false)
        case .ready: return .askHelper
        case .busy: return .originalOrder(launchInBackground: false)
        }
    }
}
