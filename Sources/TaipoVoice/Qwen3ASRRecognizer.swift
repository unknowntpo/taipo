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

    /// Behavior 8: the final's budget for `chunks` chunks: T + extra × (chunks − 1); T for 0 or 1.
    public static func finalBudget(chunks: Int, requestTimeout: TimeInterval,
                                   extraChunkBudget: TimeInterval = defaultExtraChunkBudget) -> TimeInterval {
        max(0, requestTimeout) + max(0, extraChunkBudget) * Double(max(0, chunks - 1))
    }

    private final class ContextState: @unchecked Sendable {
        private let lock = NSLock()
        private var loaded: String?
        func get() -> String? { lock.withLock { loaded } }
        func set(_ value: String?) { lock.withLock { loaded = value } }
    }

    private let core: SenseVoiceRecognizer
    public let engine: VoiceEngine
    private let helper: VoiceHelperConfiguration
    private let outputScriptProvider: @Sendable () -> VoiceOutputScript
    private let converterProvider: @Sendable () throws -> OpenCCConverter
    private let contextProvider: @Sendable () -> String
    private let contextState = ContextState()
    private let onLog: (@Sendable (String) -> Void)?
    private let extraChunkBudget: TimeInterval
    /// Tests only: runs on the recognizer's task after chunk `n` (1-based) returns, before the next.
    var afterChunk: (@Sendable (Int) -> Void)?
    /// Tests only (RR16): hook forwarded to `core.beforeRerankOnQueue`.
    var beforeRerankOnQueue: (@Sendable () -> Void)? {
        get { core.beforeRerankOnQueue }
        set { core.beforeRerankOnQueue = newValue }
    }

    /// Spec 045: sanitize and clamp injected context strings so raw IPC/providers never exceed caps
    /// or leak Qwen special tokens.
    static func normalizedContext(_ raw: String) -> String {
        let sanitized = VoiceHelperFrame.sanitizeQwenContext(raw)
        guard sanitized.utf8.count > VoiceHelperFrame.maxQwenContextBytes else { return sanitized }
        return VoiceHotwords.format(sanitized, maxBytes: VoiceHotwords.maxContextBytes).context
    }

    /// Spec 045 (2026-12-04): per-model prompt `context` capability gate.
    /// `0.6B` (`supportsPromptContext == false`) always receives `""`; `1.7B` receives the
    /// sanitized hotwords string.
    static func effectiveContext(for engine: VoiceEngine, raw: String) -> String {
        guard engine.supportsPromptContext else { return "" }
        return normalizedContext(raw)
    }

    /// `modelDirectory`: that directory, always (tools and tests). nil (the IME): at each launch,
    /// `VoiceSettings.qwenActiveModelDirectory(for: engine, modelsRoot: modelsRoot)` — for 0.6B the
    /// 8-bit encoder directory when valid else the 4-bit one (Stage 5, D3); for 1.7B the 1.7B 4-bit
    /// directory.
    public init(
        engine: VoiceEngine = .qwen3ASR,
        modelDirectory: URL? = nil,
        modelsRoot: URL = VoiceSettings.modelDirectory,
        helper: VoiceHelperConfiguration,
        cacheLimitBytes: UInt64 = Qwen3ASRRecognizer.defaultCacheLimitBytes,
        idleTimeout: TimeInterval = SenseVoiceRecognizer.defaultIdleTimeout,
        extraChunkBudget: TimeInterval = Qwen3ASRRecognizer.defaultExtraChunkBudget,
        outputScriptProvider: @escaping @Sendable () -> VoiceOutputScript = { VoiceSettings.outputScript() },
        converterProvider: @escaping @Sendable () throws -> OpenCCConverter = { try OpenCCConverter.bundled() },
        contextProvider: @escaping @Sendable () -> String = { VoiceHotwordsStore.loadContext() },
        scheduleIdle: @escaping SenseVoiceRecognizer.IdleScheduler = SenseVoiceRecognizer.defaultIdleScheduler,
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        let resolvedEngine: VoiceEngine = engine.isQwen ? engine : .qwen3ASR
        self.engine = resolvedEngine
        self.helper = helper
        self.outputScriptProvider = outputScriptProvider
        self.converterProvider = converterProvider
        self.contextProvider = contextProvider
        self.onLog = onLog
        self.extraChunkBudget = extraChunkBudget
        let contextState = self.contextState
        let directory: @Sendable () -> URL = {
            modelDirectory ?? VoiceSettings.qwenActiveModelDirectory(for: resolvedEngine, modelsRoot: modelsRoot)
        }
        let launch: @Sendable () throws -> any OfflineSenseVoiceBackend = {
            let resolved = directory()
            try Self.checkModel(resolved)
            let context = Self.effectiveContext(for: resolvedEngine, raw: contextProvider())
            let load = VoiceHelperFrame.QwenLoadRequest(modelDirectory: resolved.path, language: Self.language,
                                                        cacheLimitBytes: cacheLimitBytes, context: context)
            let backend = try VoiceHelperBackend.launch(helper, load: .qwen(load, engine: resolvedEngine), onLog: onLog)
            contextState.set(context)
            return backend
        }
        let unresolved = modelDirectory ?? VoiceSettings.qwenActiveModelDirectory(for: resolvedEngine, modelsRoot: modelsRoot)
        core = SenseVoiceRecognizer(
            engine: resolvedEngine,
            libraryURL: unresolved, modelURL: unresolved, tokensURL: unresolved,
            idleTimeout: idleTimeout,
            outputScriptProvider: outputScriptProvider,
            converterProvider: converterProvider,
            makeBackend: { _, _, _ in try launch() },
            scheduleIdle: scheduleIdle,
            onLog: onLog
        )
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

    /// Non-blocking O(1) lock-backed loaded state (Spec 050 Behavior 5): never waits on the voice serial queue.
    public var isLoaded: Bool { core.isLoaded }

    /// QW32: launched, `ready` not yet received. Never waits for the serial queue.
    public var isStartingHelper: Bool { core.isLaunchingBackend }

    /// QW32: helper launches begun so far (counted at launch, before `ready`). Never waits for the serial queue.
    public var helperLaunches: Int { core.backendLaunches }

    public func load() async throws {
        await refreshConfiguration()
        do { try await core.load() } catch { throw Qwen3ASRFailure.from(error) }
    }

    public func unload() {
        contextState.set(nil)
        core.unload()
    }

    public func unloadAndWait() async {
        await core.unloadAndWait()
        contextState.set(nil)
    }

    /// Spec 045 (OD2=A, HW8): unloads a warm helper only when the effective hotwords context
    /// differs from what was sent in `.load`, so the next utterance starts with the new context
    /// while unchanged hotwords (or 0.6B where prompt context is disabled) never trigger a cold restart.
    public func refreshConfiguration() async {
        guard core.isLoaded else { return }
        let desired = Self.effectiveContext(for: engine, raw: contextProvider())
        if contextState.get() != desired {
            await unloadAndWait()
        }
    }

    public func beginVoicePreempt() {
        core.beginVoicePreempt()
    }

    public func endVoicePreempt() {
        core.endVoicePreempt()
    }

    /// Spec 050 (RR4, RR10, RR15, RR16): warm-only candidate `log P` scoring for Qwen3-ASR 1.7B only.
    /// Returns `.skipped` at 0 ms whenever engine is not `.qwen3ASR1p7B`, helper is starting, or helper is unloaded.
    public func scoreCandidatesIfWarm(
        _ candidates: [String],
        timeout: TimeInterval = VoiceHelperConfiguration.defaultRerankTimeout
    ) async -> QwenRerankBackendOutcome {
        guard engine == .qwen3ASR1p7B else { return .skipped(.engineInactive) }
        guard !core.isLaunchingBackend else { return .skipped(.starting) }
        guard core.isLoaded else { return .skipped(.notWarm) }
        return await core.scoreCandidatesIfWarm(candidates, timeout: timeout)
    }

    /// Behavior 8: gate, then each chunk in order with one request in flight; any chunk failure fails
    /// the whole utterance with no partial text. All chunks share one budget, `finalBudget` (2026-11-25).
    public func transcribe(_ samples: [Float]) async throws -> String {
        let startNs = DispatchTime.now().uptimeNanoseconds
        let script = outputScriptProvider()
        func elapsedMs() -> Double { Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6 }
        let chunks = QwenSpeechGate.chunks(samples)
        guard !chunks.isEmpty else {
            // Behavior 5: no request, no helper; Spec 012 inserts nothing for an empty result.
            onLog?(VoicePrivacyLog.qwenRecognitionEvent(backend: engine, script: script, elapsedMs: elapsedMs(),
                                                        chars: 0, chunks: 0, speech: false))
            return ""
        }
        func fail(_ error: Error, sent: Int) -> Error {
            onLog?(VoicePrivacyLog.qwenRecognitionEvent(backend: engine, script: script, elapsedMs: elapsedMs(),
                                                        chars: 0, chunks: sent, speech: true, error: true))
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
        await refreshConfiguration()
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
        onLog?(VoicePrivacyLog.qwenRecognitionEvent(backend: engine, script: script, elapsedMs: elapsedMs(),
                                                    chars: text.count, chunks: chunks.count, speech: true))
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
            await refreshConfiguration()
            let raw = try await core.rawTranscribe(samples, isFinal: false)
            return converter?.convert(raw, script: script) ?? raw
        } catch {
            throw Qwen3ASRFailure.from(error)
        }
    }

    /// Behavior 5 + Spec 045 (2026-12-04): a tail window with no speech sends nothing; when speech
    /// is present, slice to the active speech `range` returned by `QwenSpeechGate` so leading and
    /// trailing silence never reach Qwen3-ASR and trigger hotword/prompt parroting.
    public func previewOutcome(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        guard let range = QwenSpeechGate.decide(samples).range else { return .gated }
        return .text(try await previewTranscribe(Array(samples[range])))
    }

    /// Z13: never fall back to unconverted Simplified text.
    private func resolveConverter(_ script: VoiceOutputScript) throws -> OpenCCConverter? {
        guard script == .traditionalTW else { return nil }
        do {
            return try converterProvider()
        } catch {
            onLog?(VoicePrivacyLog.lifecycleEvent(backend: engine, action: "opencc_unavailable"))
            throw Qwen3ASRFailure.conversionUnavailable
        }
    }
}
