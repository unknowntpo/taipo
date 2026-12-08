import Foundation
import TaipoIME

/// Serializes backend selection, mutual exclusion, and fail-closed routing between Breeze, SenseVoice
/// and Qwen3-ASR (Spec 030 Z2, Z6, Z7; Spec 034 Behavior 2). Before any engine loads or runs, every
/// other engine is unloaded and waited for, so at most one model and one helper exist.
public final class VoiceRecognizerRouter: VoicePreviewRecognizer, @unchecked Sendable {
    private actor Coordinator {
        private let breeze: any ManagedSpeechRecognizer
        private let senseVoice: any ManagedSpeechRecognizer
        /// Spec 034: nil where Qwen 0.6B is not wired; selecting it then fails closed.
        private let qwen: (any ManagedSpeechRecognizer)?
        /// Spec 045: nil where Qwen 1.7B is not wired; selecting it then fails closed.
        private let qwen1p7B: (any ManagedSpeechRecognizer)?
        private let selectedEngine: @Sendable () -> VoiceEngine
        private let isVoiceEnabled: @Sendable () -> Bool
        private let isBreezeInstalled: @Sendable () -> Bool
        private let onLog: (@Sendable (String) -> Void)?

        private var lastEngine: VoiceEngine?
        private var lastEnabled: Bool?
        private var breezePrewarmed = false

        // Actor methods are reentrant at every `await`. Without a FIFO gate, a refresh that is
        // waiting for SenseVoice to unload can resume after a newer refresh or transcribe has
        // already run, act on a stale engine choice, and leave both backends resident (Z2).
        private var busy = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        private func acquire() async {
            guard busy else {
                busy = true
                return
            }
            await withCheckedContinuation { waiters.append($0) }
        }

        private func release() {
            if waiters.isEmpty {
                busy = false
            } else {
                waiters.removeFirst().resume()
            }
        }

        init(
            breeze: any ManagedSpeechRecognizer,
            senseVoice: any ManagedSpeechRecognizer,
            qwen: (any ManagedSpeechRecognizer)?,
            qwen1p7B: (any ManagedSpeechRecognizer)?,
            selectedEngine: @escaping @Sendable () -> VoiceEngine,
            isVoiceEnabled: @escaping @Sendable () -> Bool,
            isBreezeInstalled: @escaping @Sendable () -> Bool,
            onLog: (@Sendable (String) -> Void)?
        ) {
            self.breeze = breeze
            self.senseVoice = senseVoice
            self.qwen = qwen
            self.qwen1p7B = qwen1p7B
            self.selectedEngine = selectedEngine
            self.isVoiceEnabled = isVoiceEnabled
            self.isBreezeInstalled = isBreezeInstalled
            self.onLog = onLog
        }

        func refresh() async {
            await acquire()
            defer { release() }
            await refreshLocked()
        }

        func transcribe(_ samples: [Float]) async throws -> String {
            qwen1p7B?.beginVoicePreempt()
            defer { qwen1p7B?.endVoicePreempt() }
            await acquire()
            defer { release() }
            return try await transcribeLocked(samples)
        }

        /// Spec 031 Behavior 8: runs only when the gate is free and never waits in the FIFO, so a
        /// final waits for at most one preview. Breeze never previews (OD4) and nothing is loaded for it.
        func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome {
            // Z6: no load while the master switch is off; read synchronously, like the engine.
            guard isVoiceEnabled() else { return .inactive }
            let engine = selectedEngine()
            guard engine != .breeze, let recognizer = helperEngine(engine) else { return .inactive }
            qwen1p7B?.beginVoicePreempt()
            defer { qwen1p7B?.endVoicePreempt() }
            // Check and take the gate with no suspension in between (actor reentrancy).
            guard !busy else { return .skipped }
            busy = true
            defer { release() }
            await prepareLocked(engine)
            // Fail-closed like the final (Z7): an error is thrown, never routed to another engine.
            // Spec 034 Behavior 5: Qwen's gate may answer `.gated` without sending anything.
            return try await recognizer.previewOutcome(samples)
        }

        /// Spec 050 (RR4, RR7, RR10, RR16): non-blocking, warm-only typing rerank.
        /// Never enters the FIFO `waiters` queue and never launches a helper.
        func scoreCandidatesIfWarm(_ candidates: [String], timeout: TimeInterval) async -> QwenRerankBackendOutcome {
            guard isVoiceEnabled() else { return .skipped(.engineInactive) }
            guard selectedEngine() == .qwen3ASR1p7B, let recognizer = qwen1p7B else {
                return .skipped(.engineInactive)
            }
            // Non-blocking voice priority arbitration (RR7): zero suspension before taking `busy`.
            guard !busy else { return .skipped(.voiceBusy) }
            busy = true
            defer { release() }
            return await recognizer.scoreCandidatesIfWarm(candidates, timeout: timeout)
        }

        /// The recognizer of a helper engine (SenseVoice, Qwen 0.6B, or Qwen 1.7B); nil for Breeze or an unwired Qwen.
        private func helperEngine(_ engine: VoiceEngine) -> (any ManagedSpeechRecognizer)? {
            switch engine {
            case .breeze: return nil
            case .senseVoice: return senseVoice
            case .qwen3ASR: return qwen
            case .qwen3ASR1p7B: return qwen1p7B
            }
        }

        /// Requests waiting behind the current holder of the gate (tests).
        var waiterCount: Int { waiters.count }

        private func refreshLocked() async {
            let enabled = isVoiceEnabled()
            let engine = selectedEngine()
            if lastEngine != engine || lastEnabled != enabled {
                onLog?(VoicePrivacyLog.switchEvent(from: lastEngine, to: engine, enabled: enabled))
                lastEngine = engine
                lastEnabled = enabled
            }

            guard enabled else {
                await breeze.unloadAndWait()
                await senseVoice.unloadAndWait()
                await qwen?.unloadAndWait()
                await qwen1p7B?.unloadAndWait()
                if breezePrewarmed {
                    breezePrewarmed = false
                    onLog?(VoicePrivacyLog.lifecycleEvent(backend: .breeze, action: "unload"))
                }
                return
            }

            switch engine {
            case .breeze:
                await senseVoice.unloadAndWait()
                await qwen?.unloadAndWait()
                await qwen1p7B?.unloadAndWait()
                if isBreezeInstalled() {
                    guard !breezePrewarmed else { return }
                    breezePrewarmed = true
                    let startNs = DispatchTime.now().uptimeNanoseconds
                    do {
                        try await breeze.load()
                        let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
                        onLog?(VoicePrivacyLog.lifecycleEvent(backend: .breeze, action: "load", loadMs: ms))
                    } catch {
                        breezePrewarmed = false
                        onLog?(VoicePrivacyLog.lifecycleEvent(backend: .breeze, action: "load_failed"))
                    }
                } else {
                    await breeze.unloadAndWait()
                    breezePrewarmed = false
                }
            case .senseVoice, .qwen3ASR, .qwen3ASR1p7B:
                // OD2 = A: stay unloaded until first voice trigger.
                await prepareLocked(engine)
                if engine.isQwen {
                    await helperEngine(engine)?.refreshConfiguration()
                }
            }
        }

        private func transcribeLocked(_ samples: [Float]) async throws -> String {
            // Z6: read after the gate is taken; a disabled switch loads and runs nothing.
            guard isVoiceEnabled() else { throw VoiceRouterFailure.voiceDisabled }
            let engine = selectedEngine()
            switch engine {
            case .breeze:
                await senseVoice.unloadAndWait()
                await qwen?.unloadAndWait()
                await qwen1p7B?.unloadAndWait()
                let startNs = DispatchTime.now().uptimeNanoseconds
                do {
                    let text = try await breeze.transcribe(samples)
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
                    onLog?(VoicePrivacyLog.recognitionEvent(backend: .breeze, script: nil, elapsedMs: ms, chars: text.count))
                    return text
                } catch {
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6
                    onLog?(VoicePrivacyLog.recognitionEvent(backend: .breeze, script: nil, elapsedMs: ms, chars: 0, error: true))
                    throw error
                }
            case .senseVoice, .qwen3ASR, .qwen3ASR1p7B:
                await prepareLocked(engine)
                // Fail-closed: never fall back to another engine on missing files or errors.
                guard let recognizer = helperEngine(engine) else { throw VoiceRouterFailure.engineUnavailable }
                return try await recognizer.transcribe(samples)
            }
        }

        /// Z2, Spec 034 Behavior 2: Breeze and every other helper engine are unloaded (and their
        /// helper reaped) before a helper engine runs (final or preview).
        private func prepareLocked(_ engine: VoiceEngine) async {
            await breeze.unloadAndWait()
            if breezePrewarmed {
                breezePrewarmed = false
                onLog?(VoicePrivacyLog.lifecycleEvent(backend: .breeze, action: "unload"))
            }
            if engine != .senseVoice { await senseVoice.unloadAndWait() }
            if engine != .qwen3ASR { await qwen?.unloadAndWait() }
            if engine != .qwen3ASR1p7B { await qwen1p7B?.unloadAndWait() }
        }
    }

    private let coordinator: Coordinator
    private let selectedEngine: @Sendable () -> VoiceEngine
    private let qwen: (any ManagedSpeechRecognizer)?
    private let qwen1p7B: (any ManagedSpeechRecognizer)?

    /// `qwen` (0.6B) and `qwen1p7B` (1.7B) are the Spec 034 / Spec 045 engines; selecting an unwired
    /// variant fails closed.
    public init(
        breeze: any ManagedSpeechRecognizer,
        senseVoice: any ManagedSpeechRecognizer,
        qwen: (any ManagedSpeechRecognizer)? = nil,
        qwen1p7B: (any ManagedSpeechRecognizer)? = nil,
        selectedEngine: @escaping @Sendable () -> VoiceEngine = { VoiceSettings.selectedEngine() },
        isVoiceEnabled: @escaping @Sendable () -> Bool = { VoiceSettings.isEnabled() },
        isBreezeInstalled: @escaping @Sendable () -> Bool = { VoiceSettings.isModelInstalled() },
        onLog: (@Sendable (String) -> Void)? = nil
    ) {
        self.selectedEngine = selectedEngine
        self.qwen = qwen
        self.qwen1p7B = qwen1p7B
        self.coordinator = Coordinator(
            breeze: breeze,
            senseVoice: senseVoice,
            qwen: qwen,
            qwen1p7B: qwen1p7B,
            selectedEngine: selectedEngine,
            isVoiceEnabled: isVoiceEnabled,
            isBreezeInstalled: isBreezeInstalled,
            onLog: onLog
        )
    }

    private func activeQwenRecognizer() -> (any ManagedSpeechRecognizer)? {
        switch selectedEngine() {
        case .qwen3ASR: qwen
        case .qwen3ASR1p7B: qwen1p7B
        case .breeze, .senseVoice: nil
        }
    }

    public func refresh() async {
        await coordinator.refresh()
    }

    public func transcribe(_ samples: [Float]) async throws -> String {
        try await coordinator.transcribe(samples)
    }

    /// Spec 031 Behavior 8: a preview inference with the selected engine, or `.skipped` at once when
    /// the gate is busy, or `.inactive` when Breeze is selected (OD4).
    public func preview(_ samples: [Float]) async throws -> VoicePreviewOutcome {
        try await coordinator.preview(samples)
    }

    /// Spec 034 Behavior 8 (2026-11-25): the selected engine's final budget; Spec 012's 10 s otherwise.
    public func recognitionTimeout(for samples: [Float]) -> TimeInterval {
        guard let active = activeQwenRecognizer() else { return VoiceSession.recognitionTimeout }
        return active.recognitionTimeout(for: samples)
    }

    /// Spec 034 QW32: Qwen's hint and helper state, only while a Qwen engine is selected.
    public var warmUp: VoiceWarmUp? {
        guard let active = activeQwenRecognizer() else { return nil }
        return VoiceWarmUp(hint: Qwen3ASRRecognizer.warmingUpHint, isStarting: active.isStartingHelper,
                           launches: active.helperLaunches)
    }

    /// Spec 034 Behavior 11: I_Q for Qwen (0.6B or 1.7B), Spec 031 I otherwise.
    public var previewInterval: Double {
        selectedEngine().isQwen ? Qwen3ASRRecognizer.previewInterval : VoiceSession.previewInterval
    }

    /// Spec 050 (RR4, RR7, RR10, RR16): warm-only zero-cold-boot typing candidate `log P` scoring.
    /// Never queues ahead of voice requests; if transcribe arrives while a rerank is already in flight
    /// on Coordinator.busy, transcribe waits up to rerankTimeout (500 ms, ~86 ms typical) to preserve
    /// the warm 1.7B model, while best-effort preview skips immediately.
    public func scoreCandidatesIfWarm(
        _ candidates: [String],
        timeout: TimeInterval = VoiceHelperConfiguration.defaultRerankTimeout
    ) async -> QwenRerankBackendOutcome {
        await coordinator.scoreCandidatesIfWarm(candidates, timeout: timeout)
    }

    /// Requests queued behind the gate holder (tests).
    func gateWaiterCount() async -> Int {
        await coordinator.waiterCount
    }
}

/// Spec 030 Z6: the router refuses to recognize while the master voice switch is off.
public enum VoiceRouterFailure: LocalizedError, Equatable {
    case voiceDisabled
    /// Spec 034: the selected engine is not wired into this router.
    case engineUnavailable

    public var errorDescription: String? {
        switch self {
        case .voiceDisabled:
            return "語音輸入已關閉"
        case .engineUnavailable:
            return "選用的語音引擎無法使用"
        }
    }
}
