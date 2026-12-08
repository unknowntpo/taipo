import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 050 (RR4, RR7, RR10, RR15, RR16): warm-only zero-cold-boot reuse, OD-3=A idle timer
// discipline, voice priority arbitration, failure/timeout reaping & fail-open, and pre-pipe
// preemption via real `taipo-voice-helper-fake` child processes.

private final class RerankIdleRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var armedCount = 0
    private var lastFire: (@Sendable () -> Void)?

    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [weak self] _, fire in
            self?.lock.withLock {
                self?.armedCount += 1
                self?.lastFire = fire
            }
            return {}
        }
    }

    var count: Int { lock.withLock { armedCount } }

    func fireLatest() {
        let work = lock.withLock { lastFire }
        work?()
    }
}

private final class RerankDummyRecognizer: ManagedSpeechRecognizer, @unchecked Sendable {
    var isLoaded: Bool { false }
    func load() async throws {}
    func unload() {}
    func transcribe(_ samples: [Float]) async throws -> String { "breeze" }
}

private final class RerankFlagBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
}

private final class RerankFixture: @unchecked Sendable {
    let dir: URL
    let record: URL
    let plan: URL
    let model: URL

    static var fakeURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper-fake")
    }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-050-\(UUID().uuidString)")
        record = dir.appendingPathComponent("record.txt")
        plan = dir.appendingPathComponent("plan.json")
        model = dir.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "model.safetensors"] {
            try Data([1]).write(to: model.appendingPathComponent(name))
        }
        try setPlan([])
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func setPlan(_ plan: [[[String: Any]]]) throws {
        try JSONSerialization.data(withJSONObject: plan).write(to: self.plan)
    }

    func config(timeout: TimeInterval = 5) -> VoiceHelperConfiguration {
        VoiceHelperConfiguration(
            executableURL: Self.fakeURL,
            timeout: timeout,
            extraEnvironment: [
                "TAIPO_FAKE_HELPER_RECORD": record.path,
                "TAIPO_FAKE_HELPER_PLAN": plan.path,
                "TAIPO_FAKE_HELPER_VERSION": "\(VoiceHelperFrame.qwenVersion)",
            ]
        )
    }

    func makeQwen(
        engine: VoiceEngine = .qwen3ASR1p7B,
        timeout: TimeInterval = 5,
        idle: RerankIdleRecorder = RerankIdleRecorder()
    ) -> Qwen3ASRRecognizer {
        Qwen3ASRRecognizer(
            engine: engine,
            modelDirectory: model,
            helper: config(timeout: timeout),
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: { "" },
            scheduleIdle: idle.scheduler
        )
    }

    var recordLines: [String] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var launchedPids: [pid_t] {
        recordLines.compactMap { $0.hasPrefix("launch ") ? pid_t($0.dropFirst(7)) : nil }
    }

    var scoreRequests: [String] {
        recordLines.filter { $0.hasPrefix("req scoreCandidates ") }
    }

    func held(_ name: String) -> Bool { recordLines.contains("held \(name)") }

    func release(_ name: String) {
        FileManager.default.createFile(
            atPath: dir.appendingPathComponent("release-\(name)").path,
            contents: Data()
        )
    }
}

private func waitUntil(
    _ timeoutSeconds: Double = 3.0,
    pollMilliseconds: Int = 10,
    _ condition: @Sendable () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSeconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(pollMilliseconds))
    }
    return condition()
}

private func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

/// 2 s of speech-like frames that always pass `QwenSpeechGate` (same pattern as QwenRecognizerTests).
private func speechSamples() -> [Float] {
    var out: [Float] = []
    for (frames, db) in [(90, -30.0), (10, -80.0)] {
        let a = Float(pow(10.0, db / 20.0))
        for i in 0 ..< frames * 320 { out.append(i % 2 == 0 ? a : -a) }
    }
    return out
}

@Suite("Spec 050 Voice Router & Helper Rerank")
struct QwenRerankVoiceTests {
    @Test("RR4: warm Qwen 1.7B helper reuses existing process for scoreCandidates and OD-3=A does NOT reset the 120s voice idle timer")
    func rr4WarmReuseAndStrictIdleTimer() async throws {
        let fx = try RerankFixture()
        try fx.setPlan([[
            ["op": "ready"],
            ["op": "scores", "scores": [-79.5, -62.5], "inferenceMs": 42.0],
        ]])
        let idle = RerankIdleRecorder()
        let q17 = fx.makeQwen(engine: .qwen3ASR1p7B, idle: idle)
        defer { q17.unload() }
        let router = VoiceRecognizerRouter(
            breeze: RerankDummyRecognizer(),
            senseVoice: RerankDummyRecognizer(),
            qwen: nil,
            qwen1p7B: q17,
            selectedEngine: { .qwen3ASR1p7B },
            isVoiceEnabled: { true },
            isBreezeInstalled: { false }
        )

        // Warm via voice load().
        try await q17.load()
        #expect(q17.isLoaded == true)
        #expect(q17.helperLaunches == 1)
        let idleArmsBefore = idle.count
        #expect(idleArmsBefore == 1)

        // Typing rerank reuses the warm helper without launching another or re-arming the idle timer (OD-3=A).
        let outcome = await router.scoreCandidatesIfWarm(["我已經祭出信件", "我已經寄出信件"])
        guard case let .scores(scores, helperMs, rtMs) = outcome else {
            Issue.record("expected .scores, got \(outcome)")
            return
        }
        #expect(scores == [-79.5, -62.5])
        #expect(helperMs == 42.0)
        #expect(rtMs >= 0)
        #expect(q17.helperLaunches == 1)
        #expect(fx.launchedPids.count == 1)
        #expect(fx.scoreRequests.count == 1)
        #expect(idle.count == idleArmsBefore, "OD-3=A: typing rerank must not reset/re-arm the 120s voice idle timer")

        // Firing the original idle timer still unloads the helper cleanly.
        idle.fireLatest()
        let unloaded = await waitUntil(2.0) { !q17.isLoaded }
        #expect(unloaded == true)
        await q17.unloadAndWait()
    }

    @Test("RR4: isLoaded is lock-backed non-blocking O(1) and returns in < 50 ms while a slow transcribe holds the voice serial queue")
    func rr4IsLoadedNeverBlocksOnVoiceSerialQueue() async throws {
        let fx = try RerankFixture()
        try fx.setPlan([[
            ["op": "ready"],
            ["op": "text", "text": "慢速辨識完成", "hold": "slow_transcribe"],
        ]])
        let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
        defer { q17.unload() }

        try await q17.load()
        #expect(q17.isLoaded == true)

        // Hold the voice serial queue inside a slow transcribe (simulating Probe B's 1.3 s transcribe).
        let transcribeTask = Task { try await q17.transcribe(speechSamples()) }
        #expect(await waitUntil(3.0) { fx.held("slow_transcribe") } == true)

        // Safety fallback release after 350 ms so a regression to queue.sync fails deterministically
        // with elapsedMs >= 300 ms instead of hanging.
        let safetyRelease = Task {
            try? await Task.sleep(for: .milliseconds(350))
            fx.release("slow_transcribe")
        }
        defer { safetyRelease.cancel(); fx.release("slow_transcribe") }

        let startNs = DispatchTime.now().uptimeNanoseconds
        let loadedWhileBusy = q17.isLoaded
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startNs) / 1e6

        #expect(loadedWhileBusy == true)
        #expect(elapsedMs < 50.0, "isLoaded blocked on voice serial queue for \(elapsedMs) ms (must be O(1) non-blocking)")

        // Release immediately once non-blocking read is verified, and confirm transcribe completes.
        fx.release("slow_transcribe")
        let transcript = try await transcribeTask.value
        #expect(transcript == "慢速辨識完成")
        await q17.unloadAndWait()
        #expect(q17.isLoaded == false)
    }

    @Test("RR10: strict zero-cold-boot guard skips with 0 spawns when unloaded, starting, idle-reaped, voice-off, or non-1.7B engine (with warm positive control)")
    func rr10ZeroColdBootGuard() async throws {
        let fx17 = try RerankFixture()
        let fx06 = try RerankFixture()
        try fx17.setPlan([[
            ["op": "ready", "hold": "load17"],
            ["op": "scores", "scores": [-70.0, -50.0]],
        ]])
        try fx06.setPlan([
            [["op": "ready"], ["op": "scores", "scores": [-10.0, -5.0]]],
        ])
        let idle = RerankIdleRecorder()
        let q17 = fx17.makeQwen(engine: .qwen3ASR1p7B, idle: idle)
        let q06 = fx06.makeQwen(engine: .qwen3ASR)
        defer { q17.unload(); q06.unload() }

        let voiceEnabled = RerankFlagBox(true)
        let selected = RerankFlagBox(VoiceEngine.qwen3ASR1p7B)
        let router = VoiceRecognizerRouter(
            breeze: RerankDummyRecognizer(),
            senseVoice: RerankDummyRecognizer(),
            qwen: q06,
            qwen1p7B: q17,
            selectedEngine: { selected.get() },
            isVoiceEnabled: { voiceEnabled.get() },
            isBreezeInstalled: { false }
        )

        // 1. Unloaded Qwen 1.7B -> .skipped(.notWarm), 0 spawns.
        let whenUnloaded = await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
        #expect(whenUnloaded == .skipped(.notWarm))
        #expect(q17.helperLaunches == 0)
        #expect(fx17.launchedPids.isEmpty)

        // 2. Voice master switch OFF -> .skipped(.engineInactive), 0 spawns.
        voiceEnabled.set(false)
        #expect(await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"]) == .skipped(.engineInactive))
        #expect(q17.helperLaunches == 0)
        voiceEnabled.set(true)

        // 3. Other engines (Breeze, SenseVoice, warm Qwen 0.6B) -> .skipped(.engineInactive), 0 1.7B spawns.
        try await q06.load()
        #expect(q06.isLoaded == true)
        for other in [VoiceEngine.breeze, .senseVoice, .qwen3ASR] {
            selected.set(other)
            #expect(await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"]) == .skipped(.engineInactive))
        }
        #expect(q17.helperLaunches == 0)
        #expect(fx06.scoreRequests.isEmpty, "0.6B helper must never receive scoreCandidates")
        await q06.unloadAndWait()

        // 4. Cold-starting (isStartingHelper == true) -> .skipped(.starting) or .skipped(.voiceBusy), no second spawn.
        selected.set(.qwen3ASR1p7B)
        let loadTask = Task { try await q17.load() }
        let heldLoad = await waitUntil(3.0) { fx17.held("load17") }
        #expect(heldLoad == true)
        #expect(q17.isStartingHelper == true)
        let whileStarting = await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
        #expect(whileStarting == .skipped(.starting))
        #expect(q17.helperLaunches == 1)

        // Positive control: once load finishes, warm 1.7B accepts scoreCandidates with no new launch.
        fx17.release("load17")
        try await loadTask.value
        let warmResult = await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
        guard case let .scores(scores, _, _) = warmResult else {
            Issue.record("positive control expected .scores, got \(warmResult)")
            return
        }
        #expect(scores == [-70.0, -50.0])
        #expect(q17.helperLaunches == 1)

        // 5. After 120s idle unload -> .skipped(.notWarm) again, no relaunch.
        idle.fireLatest()
        #expect(await waitUntil(2.0) { !q17.isLoaded } == true)
        #expect(await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"]) == .skipped(.notWarm))
        #expect(q17.helperLaunches == 1)
    }

    @Test("RR10: idle-unload race between outer isLoaded check and in-queue backend check skips with .notWarm and zero relaunch")
    func rr10IdleUnloadRaceInsideQueue() async throws {
        // Part A (Probe C reproduction): helper is warm when router/Qwen3ASRRecognizer checks `isLoaded`,
        // then idle timer unloads right before the in-queue `guard let loaded = self.backend` runs.
        do {
            let fx = try RerankFixture()
            try fx.setPlan([
                [["op": "ready"], ["op": "scores", "scores": [-40.0, -30.0]]],
                [["op": "ready"], ["op": "scores", "scores": [-10.0, -5.0]]],
            ])
            let idle = RerankIdleRecorder()
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B, idle: idle)
            defer { q17.unload() }
            let router = VoiceRecognizerRouter(
                breeze: RerankDummyRecognizer(),
                senseVoice: RerankDummyRecognizer(),
                qwen: nil,
                qwen1p7B: q17,
                selectedEngine: { .qwen3ASR1p7B },
                isVoiceEnabled: { true },
                isBreezeInstalled: { false }
            )

            try await q17.load()
            #expect(q17.isLoaded == true)
            #expect(q17.helperLaunches == 1)

            // Inject idle unload synchronously on `queue` right after outer `isLoaded` passed.
            q17.beforeRerankOnQueue = { idle.fireLatest() }
            let raceOutcome = await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
            #expect(raceOutcome == .skipped(.notWarm))
            #expect(q17.isLoaded == false)
            #expect(q17.helperLaunches == 1, "in-queue nil backend must never relaunch helper")
            #expect(fx.scoreRequests.isEmpty)

            // Positive control: reload once via voice and run without unload -> succeeds with same launch.
            q17.beforeRerankOnQueue = nil
            try await q17.load()
            #expect(q17.helperLaunches == 2)
            let warmOutcome = await router.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
            guard case let .scores(scores, _, _) = warmOutcome else {
                Issue.record("expected .scores positive control, got \(warmOutcome)")
                return
            }
            #expect(scores == [-10.0, -5.0])
            #expect(q17.helperLaunches == 2)
            await q17.unloadAndWait()
        }

        // Part B: calling SenseVoiceRecognizer.scoreCandidatesIfWarm directly when unloaded bypasses
        // Qwen3ASRRecognizer's outer `isLoaded` check and still returns `.skipped(.notWarm)` with 0 spawns.
        do {
            let launches = RerankFlagBox(0)
            let sv = SenseVoiceRecognizer(
                outputScriptProvider: { .simplifiedCN },
                converterProvider: { .empty },
                makeBackend: { _, _, _ in
                    launches.set(launches.get() + 1)
                    throw SenseVoiceFailure.loadFailed("must never be called")
                }
            )
            let directOutcome = await sv.scoreCandidatesIfWarm(["測試候選一", "測試候選二"])
            #expect(directOutcome == .skipped(.notWarm))
            #expect(launches.get() == 0)
            #expect(sv.isLoaded == false)
        }
    }

    @Test("RR7: voice priority arbitration skips immediately with gateWaiterCount == 0 while voice is active (with idle positive control)")
    func rr7VoicePriorityArbitration() async throws {
        let fx = try RerankFixture()
        try fx.setPlan([[
            ["op": "ready"],
            ["op": "text", "text": "語音辨識結果", "hold": "voice1"],
            ["op": "scores", "scores": [-60.0, -45.0]],
        ]])
        let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
        defer { q17.unload() }
        let router = VoiceRecognizerRouter(
            breeze: RerankDummyRecognizer(),
            senseVoice: RerankDummyRecognizer(),
            qwen: nil,
            qwen1p7B: q17,
            selectedEngine: { .qwen3ASR1p7B },
            isVoiceEnabled: { true },
            isBreezeInstalled: { false }
        )

        try await q17.load()
        let voiceTask = Task { try await router.transcribe(speechSamples()) }
        #expect(await waitUntil(3.0) { fx.held("voice1") } == true)

        // While voice holds Coordinator.busy == true, rerank skips immediately and never queues in FIFO.
        let busyOutcome = await router.scoreCandidatesIfWarm(["候選甲", "候選乙"])
        #expect(busyOutcome == .skipped(.voiceBusy))
        #expect(await router.gateWaiterCount() == 0)
        #expect(fx.scoreRequests.isEmpty)

        // Release voice; positive control: once voice returns to idle, rerank succeeds.
        fx.release("voice1")
        let transcript = try await voiceTask.value
        #expect(transcript == "語音辨識結果")

        let afterIdle = await router.scoreCandidatesIfWarm(["候選甲", "候選乙"])
        guard case let .scores(scores, _, _) = afterIdle else {
            Issue.record("expected .scores after voice returned to idle, got \(afterIdle)")
            return
        }
        #expect(scores == [-60.0, -45.0])
        await q17.unloadAndWait()
    }

    @Test("RR15: timeout, crash, protocol error reap helper cleanly (no zombies) and fail open; scoringFailed keeps helper alive")
    func rr15FailureAndScoringFailedBehavior() async throws {
        // 1. Timeout: helper hangs -> reaped cleanly, fail-open.
        do {
            let fx = try RerankFixture()
            try fx.setPlan([[["op": "ready"], ["op": "hang"]]])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer { q17.unload() }
            try await q17.load()
            let pid = try #require(fx.launchedPids.first)
            #expect(isAlive(pid) == true)

            let res = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 0.15)
            #expect(res == .failed("timeout"))
            #expect(q17.isLoaded == false)
            #expect(isAlive(pid) == false, "timed-out helper must be SIGKILLed and reaped (no zombie)")
        }

        // 2. Crash (SIGKILL / EOF) -> reaped cleanly, fail-open.
        do {
            let fx = try RerankFixture()
            try fx.setPlan([[["op": "ready"], ["op": "sigkill"]]])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer { q17.unload() }
            try await q17.load()
            let pid = try #require(fx.launchedPids.first)

            let res = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 1.0)
            #expect(res == .failed("crash"))
            #expect(q17.isLoaded == false)
            #expect(isAlive(pid) == false)
        }

        // 3. Protocol error (badScoresCount / NaN score) -> reaped cleanly, fail-open.
        for badOp in ["badScoresCount", "nanScore", "badMagic"] {
            let fx = try RerankFixture()
            try fx.setPlan([[["op": "ready"], ["op": badOp]]])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer { q17.unload() }
            try await q17.load()
            let pid = try #require(fx.launchedPids.first)

            let res = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 1.0)
            #expect(res == .failed("protocol"), "op=\(badOp)")
            #expect(q17.isLoaded == false)
            #expect(isAlive(pid) == false)
        }

        // 4. `.error(.scoringFailed)` (code 6): helper STAYS ALIVE and next request succeeds on same PID!
        do {
            let fx = try RerankFixture()
            try fx.setPlan([[
                ["op": "ready"],
                ["op": "error", "code": Int(VoiceHelperErrorCode.scoringFailed.rawValue)],
                ["op": "scores", "scores": [-50.0, -40.0]],
            ]])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer { q17.unload() }
            try await q17.load()
            let pid = try #require(fx.launchedPids.first)

            let failed = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 1.0)
            #expect(failed == .failed("scoring_failed"))
            #expect(q17.isLoaded == true)
            #expect(isAlive(pid) == true, "scoringFailed must keep helper alive")

            let recovered = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 1.0)
            guard case let .scores(scores, _, _) = recovered else {
                Issue.record("expected recovery on same warm helper, got \(recovered)")
                return
            }
            #expect(scores == [-50.0, -40.0])
            #expect(fx.launchedPids == [pid])
            await q17.unloadAndWait()
        }
    }

    @Test("RR15: after rerank timeout or crash, previewTranscribe does NOT relaunch helper (Spec 033 OD6 / Spec 034:227) while final transcribe DOES relaunch")
    func rr15PreviewRestartBlockedAfterRerankFailure() async throws {
        for (failureOp, expectedReason, timeout) in [
            ("hang", "timeout", 0.15),
            ("sigkill", "crash", 1.0),
        ] {
            let fx = try RerankFixture()
            try fx.setPlan([
                [["op": "ready"], ["op": failureOp]],
                [["op": "ready"], ["op": "text", "text": "定稿正常重啟"]],
            ])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer { q17.unload() }

            try await q17.load()
            #expect(q17.helperLaunches == 1)

            // Rerank fails and tears down backend -> must set previewRestartBlocked = true.
            let res = await q17.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: timeout)
            #expect(res == .failed(expectedReason))
            #expect(q17.isLoaded == false)

            // previewTranscribe must NOT relaunch the crashed/timed-out helper (still 1 launch total).
            await #expect(throws: Qwen3ASRFailure.self) {
                _ = try await q17.previewTranscribe(speechSamples())
            }
            #expect(q17.helperLaunches == 1, "previewTranscribe must not relaunch after rerank \(expectedReason)")
            #expect(q17.isLoaded == false)

            // Positive control: explicit final transcribe DOES relaunch helper and succeeds.
            let transcript = try await q17.transcribe(speechSamples())
            #expect(transcript == "定稿正常重啟")
            #expect(q17.helperLaunches == 2)
            #expect(q17.isLoaded == true)
            await q17.unloadAndWait()
        }
    }

    @Test("RR16: concurrent voice transcribe arriving before rerank writes to pipe preempts rerank immediately without starving voice")
    func rr16VoicePreemptionBeforePipeWrite() async throws {
        let fx = try RerankFixture()
        try fx.setPlan([[
            ["op": "ready"],
            ["op": "text", "text": "語音搶佔成功"],
        ]])
        let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
        defer { q17.unload() }
        let router = VoiceRecognizerRouter(
            breeze: RerankDummyRecognizer(),
            senseVoice: RerankDummyRecognizer(),
            qwen: nil,
            qwen1p7B: q17,
            selectedEngine: { .qwen3ASR1p7B },
            isVoiceEnabled: { true },
            isBreezeInstalled: { false }
        )

        try await q17.load()

        let enteredQueue = RerankFlagBox(false)
        let allowContinue = DispatchSemaphore(value: 0)
        q17.beforeRerankOnQueue = {
            enteredQueue.set(true)
            _ = allowContinue.wait(timeout: .now() + .seconds(3))
        }

        // Start background rerank; pause right before its pre-pipe preemption check.
        let rerankTask = Task {
            await router.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: 1.0)
        }
        #expect(await waitUntil(3.0) { enteredQueue.get() } == true)

        // Voice transcribe arrives while rerank is queued before pipe write.
        let voiceTask = Task {
            try await router.transcribe(speechSamples())
        }
        // Wait until Coordinator has queued voice (signaling beginVoicePreempt before acquire).
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if await router.gateWaiterCount() > 0 { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await router.gateWaiterCount() == 1)

        // Release rerank hook: it must see voice preemption and immediately yield `.skipped(.voiceBusy)` with 0 pipe writes!
        allowContinue.signal()
        let rerankOutcome = await rerankTask.value
        #expect(rerankOutcome == .skipped(.voiceBusy))
        #expect(fx.scoreRequests.isEmpty, "preempted rerank must never write scoreCandidates to helper pipe")

        // Voice transcribe finishes cleanly with zero starvation.
        let transcript = try await voiceTask.value
        #expect(transcript == "語音搶佔成功")
        await q17.unloadAndWait()
    }

    @Test("RR16: in-flight rerank holding Coordinator.busy lets preview skip in 0 ms and bounds transcribe wait by rerankTimeout (OD-4=1)")
    func rr16InFlightRerankBoundedWait() async throws {
        #expect(VoiceHelperConfiguration.defaultRerankTimeout == 0.5)
        let samples = speechSamples()

        // (a) Healthy in-flight rerank (~120 ms, well below rerankTimeout):
        //     while it holds Coordinator.busy, preview skips immediately without waiting or relaunching,
        //     and concurrent transcribe finishes cleanly right after the in-flight rerank returns on the
        //     SAME warm helper (0 relaunches, launchCount == 1).
        do {
            let fx = try RerankFixture()
            try fx.setPlan([[
                ["op": "ready"],
                ["op": "scores", "scores": [-75.0, -55.0], "inferenceMs": 120.0, "hold": "inflight_healthy", "ms": 120],
                ["op": "text", "text": "在途重排後定稿成功"],
            ]])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer {
                fx.release("inflight_healthy")
                q17.unload()
            }
            let router = VoiceRecognizerRouter(
                breeze: RerankDummyRecognizer(),
                senseVoice: RerankDummyRecognizer(),
                qwen: nil,
                qwen1p7B: q17,
                selectedEngine: { .qwen3ASR1p7B },
                isVoiceEnabled: { true },
                isBreezeInstalled: { false }
            )

            try await q17.load()
            let initialPid = try #require(fx.launchedPids.first)
            #expect(q17.helperLaunches == 1)

            // Use a rerankTimeout well above the 120 ms delay so parallel test pool scheduling during
            // the deterministic hold handshake cannot spuriously expire the healthy case.
            let healthyRerankTimeout: TimeInterval = 2.0
            let rerankTask = Task {
                await router.scoreCandidatesIfWarm(["我已經祭出信件", "我已經寄出信件"], timeout: healthyRerankTimeout)
            }
            #expect(await waitUntil(3.0, pollMilliseconds: 2) { fx.held("inflight_healthy") } == true)

            // 1. Best-effort preview skips immediately while in-flight rerank is still held on Coordinator.busy
            //    (causally verified: preview returns `.skipped` before `inflight_healthy` is even released).
            let previewOutcome = try await router.preview(samples)
            #expect(previewOutcome == .skipped)
            #expect(q17.helperLaunches == 1)

            // 2. Final transcribe arrives concurrently while in-flight rerank holds Coordinator.busy.
            let transcribeStartNs = DispatchTime.now().uptimeNanoseconds
            let transcribeTask = Task {
                try await router.transcribe(samples)
            }
            let waiterDeadline = Date().addingTimeInterval(3.0)
            while Date() < waiterDeadline {
                if await router.gateWaiterCount() == 1 { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(await router.gateWaiterCount() == 1)

            // Release hold so fake helper performs its controlled ~120 ms in-flight delay and returns scores.
            let afterReleaseNs = DispatchTime.now().uptimeNanoseconds
            fx.release("inflight_healthy")

            let rerankOutcome = await rerankTask.value
            guard case let .scores(scores, _, rtMs) = rerankOutcome else {
                Issue.record("expected healthy in-flight rerank to return .scores, got \(rerankOutcome)")
                return
            }
            #expect(scores == [-75.0, -55.0])
            #expect(rtMs < healthyRerankTimeout * 1000.0)

            let transcript = try await transcribeTask.value
            let transcribeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - transcribeStartNs) / 1e6
            let afterReleaseElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - afterReleaseNs) / 1e6
            #expect(transcript == "在途重排後定稿成功")
            #expect(transcribeElapsedMs >= 100.0, "transcribe should wait for the ~120 ms in-flight rerank (got \(transcribeElapsedMs) ms)")
            #expect(afterReleaseElapsedMs < 5000.0, "transcribe wait exceeded bounded budget after release: \(afterReleaseElapsedMs) ms")
            #expect(q17.helperLaunches == 1, "OD-4=1: healthy in-flight rerank must preserve the warm 1.7B helper with 0 relaunches")
            #expect(fx.launchedPids == [initialPid])
            await q17.unloadAndWait()
        }

        // (b) Hung in-flight rerank bounded by rerankTimeout (1.5 s test timeout for parallel CI
        //     scheduling stability, well below the 10 s voice timeout; production 0.5 s default is
        //     verified above): timed-out rerank is SIGKILLed and reaped (no zombie), and concurrent
        //     transcribe takes over and completes cleanly within bounded time without starving.
        do {
            let fx = try RerankFixture()
            try fx.setPlan([
                [
                    ["op": "ready"],
                    ["op": "hang", "hold": "inflight_hang"],
                ],
                [
                    ["op": "ready"],
                    ["op": "text", "text": "逾時回收後語音接手成功"],
                ],
            ])
            let q17 = fx.makeQwen(engine: .qwen3ASR1p7B)
            defer {
                fx.release("inflight_hang")
                q17.unload()
            }
            let router = VoiceRecognizerRouter(
                breeze: RerankDummyRecognizer(),
                senseVoice: RerankDummyRecognizer(),
                qwen: nil,
                qwen1p7B: q17,
                selectedEngine: { .qwen3ASR1p7B },
                isVoiceEnabled: { true },
                isBreezeInstalled: { false }
            )

            try await q17.load()
            let hungPid = try #require(fx.launchedPids.first)
            #expect(isAlive(hungPid) == true)
            #expect(q17.helperLaunches == 1)

            let boundedTimeout: TimeInterval = 1.5
            let rerankTask = Task {
                await router.scoreCandidatesIfWarm(["候選甲", "候選乙"], timeout: boundedTimeout)
            }
            #expect(await waitUntil(3.0, pollMilliseconds: 2) { fx.held("inflight_hang") } == true)

            let transcribeStartNs = DispatchTime.now().uptimeNanoseconds
            let transcribeTask = Task {
                try await router.transcribe(samples)
            }
            let waiterDeadline = Date().addingTimeInterval(3.0)
            while Date() < waiterDeadline {
                if await router.gateWaiterCount() == 1 { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(await router.gateWaiterCount() == 1)

            // Let fake helper proceed into its permanent hang so rerankTimeout terminates and reaps it.
            fx.release("inflight_hang")

            let rerankOutcome = await rerankTask.value
            #expect(rerankOutcome == .failed("timeout"))
            #expect(isAlive(hungPid) == false, "hung in-flight rerank helper must be SIGKILLed and reaped (no zombie)")

            let transcript = try await transcribeTask.value
            let transcribeElapsedMs = Double(DispatchTime.now().uptimeNanoseconds - transcribeStartNs) / 1e6
            #expect(transcript == "逾時回收後語音接手成功")
            #expect(transcribeElapsedMs < 5000.0, "transcribe must finish within bounded time after rerankTimeout (got \(transcribeElapsedMs) ms)")
            #expect(q17.helperLaunches == 2, "final transcribe must cleanly relaunch helper after hung rerank is reaped")
            #expect(fx.launchedPids.count == 2)
            #expect(fx.launchedPids.first == hungPid)
            await q17.unloadAndWait()
        }
    }

    @Test("RR3: TaipoQwenHelper QwenCandidateScorer uses Qwen3ASRModel.callAsFunction(inputIds:, inputFeatures: nil, cache: nil), MLXNN.crossEntropy, QwenScoringBatcher.execute, and Memory.clearCache()")
    func rr3QwenHelperScorerContract() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let scorerRaw = try String(
            contentsOf: root.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/QwenCandidateScorer.swift"),
            encoding: .utf8
        )
        let scorer = scorerRaw.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
        let helperMain = try String(
            contentsOf: root.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"),
            encoding: .utf8
        )
        #expect(scorer.contains("model(inputIds: x, inputFeatures: nil, cache: nil)"))
        #expect(scorer.contains("MLXNN.crossEntropy("))
        #expect(scorer.contains("QwenScoringBatcher.plan("))
        #expect(scorer.contains("QwenScoringBatcher.execute("))
        let clearCacheClause = try #require(scorer.range(of: "clearCache:"))
        let clearCacheTail = String(scorer[clearCacheClause.upperBound...])
        #expect(clearCacheTail.contains("Memory.clearCache()"), "QwenCandidateScorer must wire Memory.clearCache() into QwenScoringBatcher.execute clearCache hook")
        #expect(!scorer.contains(".generate("))
        #expect(helperMain.contains("case .scoreCandidates:"))
        #expect(helperMain.contains(".candidateScores(scores, inferenceMs: ms)"))
        #expect(helperMain.contains(".error(.scoringFailed)"))
    }
}

private let rr3RepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()
private let rr3QwenProducts = rr3RepoRoot.appendingPathComponent(".build/xcode-qwen/Build/Products/Release")
private let rr3Qwen1p7BDir = VoiceSettings.qwen1p7BModelDirectory
private let rr3RealE2EEnabled: Bool = {
    guard ProcessInfo.processInfo.environment["TAIPO_QWEN_RERANK_E2E"] == "1" else { return false }
    let fm = FileManager.default
    return fm.isExecutableFile(atPath: rr3QwenProducts.appendingPathComponent("TaipoQwenHelper").path)
        && fm.fileExists(atPath: rr3QwenProducts.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib").path)
        && QwenModelFiles.missing(in: rr3Qwen1p7BDir).isEmpty
}()

private func rr3PhysFootprint(_ pid: Int32) -> UInt64? {
    var info = rusage_info_v4()
    let rc = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    return rc == 0 ? info.ri_phys_footprint : nil
}

private final class RR3PidCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var pid: pid_t?
    func record(_ line: String) {
        guard line.contains("event=helper_launch "),
              let range = line.range(of: "pid=") else { return }
        let rest = line[range.upperBound...].prefix { $0.isNumber }
        if let v = pid_t(rest) { lock.withLock { pid = v } }
    }
    var current: pid_t? { lock.withLock { pid } }
}

@Suite("Spec 050 Real TaipoQwenHelper E2E", .serialized)
struct QwenRerankRealHelperE2ETests {
    @Test(
        "RR3 (built TaipoQwenHelper, TAIPO_QWEN_RERANK_E2E=1): real Qwen3-ASR 1.7B 4-bit batched scoreCandidates matches B=1 ordering, scores 1-token candidates, meets p50/p95 <= 100/120 ms, and keeps phys_footprint delta <= +100 MB over 80 calls",
        .enabled(if: rr3RealE2EEnabled, "set TAIPO_QWEN_RERANK_E2E=1 with built TaipoQwenHelper and installed Qwen3-ASR 1.7B 4-bit model"),
        .timeLimit(.minutes(3))
    )
    func rr3RealQwenHelperE2E() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-050-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let contents = dir.appendingPathComponent("Taipo.app/Contents")
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        let helper = contents.appendingPathComponent("Helpers/TaipoQwenHelper")
        try FileManager.default.copyItem(at: rr3QwenProducts.appendingPathComponent("TaipoQwenHelper"), to: helper)
        try FileManager.default.copyItem(
            at: rr3QwenProducts.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
            to: contents.appendingPathComponent("Resources/TaipoQwenHelper.metallib")
        )

        var loadStart: [Double] = [0, 0, 0]
        _ = getloadavg(&loadStart, 3)

        let pidCapture = RR3PidCapture()
        let q17 = Qwen3ASRRecognizer(
            engine: .qwen3ASR1p7B,
            modelDirectory: rr3Qwen1p7BDir,
            helper: VoiceHelperConfiguration(executableURL: helper, timeout: 30),
            outputScriptProvider: { .simplifiedCN },
            converterProvider: { .empty },
            contextProvider: { "" },
            scheduleIdle: { _, _ in {} },
            onLog: { pidCapture.record($0) }
        )
        defer { q17.unload() }

        try await q17.load()
        let pid = try #require(pidCapture.current)
        let readyBytes = try #require(rr3PhysFootprint(pid))

        // 1. 1-token candidate scoring (prepends <|endoftext|>).
        let oneTok = await q17.scoreCandidatesIfWarm(["好", "豪"], timeout: 5.0)
        guard case let .scores(oneScores, _, _) = oneTok else {
            Issue.record("1-token scoring failed: \(oneTok)")
            return
        }
        #expect(oneScores.count == 2)
        #expect(oneScores.allSatisfy { $0.isFinite && $0 < 0 })

        // 2. Real Beam=4 homophone fix + batched B=4 vs sequential B=2 pairwise ordering check.
        let zhBatch = [
            "我已經祭出信件請你收信之後回覆我",
            "我已經寄出信件請你收信之後回覆我",
            "我已經祭出信件請你收信之後回復我",
            "我以經濟出信件請你收信之後回覆我",
        ]
        let zhRes = await q17.scoreCandidatesIfWarm(zhBatch, timeout: 5.0)
        guard case let .scores(zhScores, _, _) = zhRes else {
            Issue.record("zhBatch scoring failed: \(zhRes)")
            return
        }
        #expect(zhScores[1] > zhScores[0], "寄出信件 must score higher than 祭出信件: \(zhScores)")
        #expect(zhScores[1] == zhScores.max(), "寄出信件 must be #1 in batch: \(zhScores)")

        // Compare pair-by-pair against B=4 to verify right-padded causal mask equivalence.
        let pairRes = await q17.scoreCandidatesIfWarm([zhBatch[0], zhBatch[1]], timeout: 5.0)
        guard case let .scores(pairScores, _, _) = pairRes else {
            Issue.record("pair scoring failed: \(pairRes)")
            return
        }
        #expect(pairScores[1] > pairScores[0])
        #expect(abs(pairScores[0] - zhScores[0]) < 1.0, "batched vs pair diff too large: \(pairScores[0]) vs \(zhScores[0])")
        #expect(abs(pairScores[1] - zhScores[1]) < 1.0, "batched vs pair diff too large: \(pairScores[1]) vs \(zhScores[1])")

        // 3. Real Beam=4 mixed-language dev sentence (`Gitchub -> GitHub`).
        let devBatch = [
            "請確認 Gitchub Actions 有沒有通過",
            "請確認 Gitchub Actions有沒有通過",
            "請確認 GitHub Actions 有沒有通過",
            "請確認 GitHub Actions有沒有通過",
        ]
        let devRes = await q17.scoreCandidatesIfWarm(devBatch, timeout: 5.0)
        guard case let .scores(devScores, _, _) = devRes else {
            Issue.record("devBatch scoring failed: \(devRes)")
            return
        }
        #expect(devScores[2] > devScores[0], "GitHub Actions must beat Gitchub Actions: \(devScores)")
        let afterWarmupBytes = try #require(rr3PhysFootprint(pid))

        // 4. 80 consecutive B=4 batched calls: measure helper_ms, rt_ms, and steady-state phys_footprint.
        let benchBatches: [[String]] = [
            zhBatch,
            [
                "我已經把修改好的程式馬上傳上去了",
                "我已經把修改好的城市馬上傳上去了",
                "我已經把修改好的程式馬上船上去了",
                "我已經把修改好的程式碼上傳上去了",
            ],
            devBatch,
            [
                "我再確認一次以免在現場出錯",
                "我在確認一次以免在現場出錯",
                "我再確認一次已免在現場出錯",
                "我再確認一次以面在現場出錯",
            ],
        ]

        var helperTimes: [Double] = []
        var rtTimes: [Double] = []
        helperTimes.reserveCapacity(80)
        rtTimes.reserveCapacity(80)

        for i in 0 ..< 80 {
            let batch = benchBatches[i % benchBatches.count]
            let outcome = await q17.scoreCandidatesIfWarm(batch, timeout: 5.0)
            guard case let .scores(s, helperMs, rtMs) = outcome else {
                Issue.record("call \(i) failed: \(outcome)")
                return
            }
            #expect(s.count == batch.count && s.allSatisfy(\.isFinite))
            helperTimes.append(helperMs)
            rtTimes.append(rtMs)
        }

        let afterBytes = try #require(rr3PhysFootprint(pid))
        let deltaBytes = Int64(afterBytes) - Int64(readyBytes)
        var loadEnd: [Double] = [0, 0, 0]
        _ = getloadavg(&loadEnd, 3)

        func percentile(_ values: [Double], _ p: Double) -> Double {
            let sorted = values.sorted()
            let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
            return sorted[idx]
        }

        let helperP50 = percentile(helperTimes, 0.50)
        let helperP95 = percentile(helperTimes, 0.95)
        let rtP50 = percentile(rtTimes, 0.50)
        let rtP95 = percentile(rtTimes, 0.95)
        let readyMB = Double(readyBytes) / 1_000_000.0
        let warmupMB = Double(afterWarmupBytes) / 1_000_000.0
        let afterMB = Double(afterBytes) / 1_000_000.0
        let deltaMB = Double(deltaBytes) / 1_000_000.0
        let driftMB = Double(Int64(afterBytes) - Int64(afterWarmupBytes)) / 1_000_000.0

        print(String(
            format: "RR3_SWIFT_E2E calls=80 helper_p50_ms=%.2f helper_p95_ms=%.2f rt_p50_ms=%.2f rt_p95_ms=%.2f ready_mb=%.1f warmup_mb=%.1f after80_mb=%.1f delta_mb=%+.1f drift80_mb=%+.1f load1_start=%.2f load1_end=%.2f",
            helperP50, helperP95, rtP50, rtP95, readyMB, warmupMB, afterMB, deltaMB, driftMB, loadStart[0], loadEnd[0]
        ))

        await q17.unloadAndWait()

        #expect(rtP50 <= 100.0, "Swift E2E rt p50 \(rtP50) ms > 100 ms")
        #expect(rtP95 <= 120.0, "Swift E2E rt p95 \(rtP95) ms > 120 ms")
        #expect(deltaBytes <= 100_000_000, "phys_footprint delta \(deltaMB) MB > +100 MB")
    }
}
