import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 034 Stage 1: Qwen3ASRRecognizer, the three-engine router and the Qwen preview, driving real
// processes of the test-only fake helper (taipo-voice-helper-fake) in protocol version 2. No model:
// the fake turns samples into text, and every signal is synthetic.

// MARK: - Harness

private final class QLines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
    func clear() { lock.withLock { items.removeAll() } }
}

private final class QIdle: @unchecked Sendable {
    var scheduler: SenseVoiceRecognizer.IdleScheduler { { _, _ in {} } }
}

/// One fake helper: its record and plan files, and (for Qwen) a model directory with the files the
/// pre-check wants. `version` 1 acts as TaipoVoiceHelper, 2 as TaipoQwenHelper.
private final class QFixture: @unchecked Sendable {
    let dir: URL
    let record: URL
    let plan: URL
    let model: URL
    let version: UInt8
    let logs: QLines

    static var fakeURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper-fake")
    }

    init(version: UInt8 = VoiceHelperFrame.qwenVersion, logs: QLines = QLines()) throws {
        self.version = version
        self.logs = logs
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-034-\(UUID().uuidString)")
        record = dir.appendingPathComponent("record.txt")
        plan = dir.appendingPathComponent("plan.json")
        model = dir.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        // The literal list (not `requiredModelFiles`), so a shortened constant is caught by QW10.
        for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "model.safetensors", "libsherpa.dylib", "model.int8.onnx", "tokens.txt"] {
            try Data([1]).write(to: model.appendingPathComponent(name))
        }
        try setPlan([])
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    func setPlan(_ plan: [[[String: Any]]]) throws {
        try JSONSerialization.data(withJSONObject: plan).write(to: self.plan)
    }

    func configuration(timeout: TimeInterval = 10) -> VoiceHelperConfiguration {
        VoiceHelperConfiguration(
            executableURL: Self.fakeURL, timeout: timeout,
            extraEnvironment: ["TAIPO_FAKE_HELPER_RECORD": record.path, "TAIPO_FAKE_HELPER_PLAN": plan.path,
                               "TAIPO_FAKE_HELPER_VERSION": "\(version)"]
        )
    }

    func qwen(timeout: TimeInterval = 10, extraChunkBudget: TimeInterval = Qwen3ASRRecognizer.defaultExtraChunkBudget,
              script: VoiceOutputScript = .simplifiedCN,
              converter: @escaping @Sendable () throws -> OpenCCConverter = { .empty },
              contextProvider: @escaping @Sendable () -> String = { "" }) -> Qwen3ASRRecognizer {
        let logs = self.logs
        return Qwen3ASRRecognizer(modelDirectory: model, helper: configuration(timeout: timeout),
                                  extraChunkBudget: extraChunkBudget,
                                  outputScriptProvider: { script }, converterProvider: converter,
                                  contextProvider: contextProvider,
                                  scheduleIdle: QIdle().scheduler, onLog: { logs.append($0) })
    }

    func senseVoice(timeout: TimeInterval = 10, script: VoiceOutputScript = .simplifiedCN,
                    converter: @escaping @Sendable () throws -> OpenCCConverter = { .empty }) -> SenseVoiceRecognizer {
        let logs = self.logs
        return SenseVoiceRecognizer(
            libraryURL: model.appendingPathComponent("libsherpa.dylib"),
            modelURL: model.appendingPathComponent("model.int8.onnx"),
            tokensURL: model.appendingPathComponent("tokens.txt"),
            outputScriptProvider: { script }, converterProvider: converter,
            makeBackend: SenseVoiceRecognizer.helperBackendFactory(configuration(timeout: timeout), onLog: { logs.append($0) }),
            scheduleIdle: QIdle().scheduler, onLog: { logs.append($0) }
        )
    }

    var recordLines: [String] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// The fake helper is waiting inside a step that has `"hold": name`.
    func held(_ name: String) -> Bool { recordLines.contains("held \(name)") }

    /// Lets the held step answer.
    func release(_ name: String) {
        FileManager.default.createFile(atPath: dir.appendingPathComponent("release-\(name)").path, contents: Data())
    }

    var launchedPids: [pid_t] { recordLines.compactMap { $0.hasPrefix("launch ") ? pid_t($0.dropFirst(7)) : nil } }
    var transcribeRequests: [String] { recordLines.filter { $0.hasPrefix("req transcribe ") } }
    var qwenLoads: [String] { recordLines.filter { $0.hasPrefix("qwenload ") } }
    var liveHelpers: [pid_t] { launchedPids.filter { kill($0, 0) == 0 } }

    func exitLogs(_ reason: String) -> [String] {
        logs.all.filter { $0.contains("event=helper_exit reason=\(reason) ") }
    }
}

private func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

private func waitFor(_ seconds: Double, _ condition: @Sendable () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

/// Synthetic speech: `blocks` × 10 s of −30 dBFS constant-level frames with 60 quiet (−80 dBFS)
/// frames early in each block, so the gate sends one 160,000-sample chunk per block (QW4 layout).
private func speech(blocks: Int) -> [Float] {
    var out: [Float] = []
    for _ in 0 ..< blocks {
        for (frames, db) in [(100, -30.0), (60, -80.0), (340, -30.0)] {
            let a = Float(pow(10, db / 20))
            for i in 0 ..< frames * 320 { out.append(i % 2 == 0 ? a : -a) }
        }
    }
    return out
}

/// 2 s of speech-like frames that the gate trims to one 32,000-sample chunk.
private let shortSpeech: [Float] = {
    var out: [Float] = []
    for (frames, db) in [(90, -30.0), (10, -80.0)] {
        let a = Float(pow(10, db / 20))
        for i in 0 ..< frames * 320 { out.append(i % 2 == 0 ? a : -a) }
    }
    return out
}()

private let silence = [Float](repeating: 0, count: 16_000)

private final class QSpyBreeze: ManagedSpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    let events: QLines
    let liveHelpers: @Sendable () -> Int
    init(events: QLines, liveHelpers: @escaping @Sendable () -> Int) {
        self.events = events
        self.liveHelpers = liveHelpers
    }
    var callCount: Int { lock.withLock { calls } }
    func load() async throws {
        lock.withLock { calls += 1 }
        events.append("breeze.load helpers=\(liveHelpers())")
    }
    func unload() { events.append("breeze.unload helpers=\(liveHelpers())") }
    func transcribe(_ samples: [Float]) async throws -> String {
        lock.withLock { calls += 1 }
        events.append("breeze.transcribe helpers=\(liveHelpers())")
        return "breeze"
    }
}

private final class QBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    var get: T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
}

@MainActor
private final class QTime {
    private(set) var now = 0.0
    private var items: [(due: Double, seq: Int, work: @MainActor () -> Void)] = []
    private var seq = 0
    func schedule(_ delay: Double, _ work: @escaping @MainActor () -> Void) {
        seq += 1
        items.append((now + delay, seq, work))
    }
    func advance(_ seconds: Double) {
        let end = now + seconds
        while let next = items.filter({ $0.due <= end }).min(by: { ($0.due, $0.seq) < ($1.due, $1.seq) }) {
            items.removeAll { $0.seq == next.seq }
            now = next.due
            next.work()
        }
        now = end
    }
}

private final class QRecorder: VoiceRecorder, @unchecked Sendable {
    var samples: [Float]
    init(_ samples: [Float]) { self.samples = samples }
    func start() throws {}
    func stop() -> [Float] { samples }
    func cancel() {}
    func snapshot(maxSamples: Int) -> [Float] { Array(samples.suffix(maxSamples)) }
}

@MainActor
private final class QHost: VoiceHost {
    private(set) var inserted: [String] = []
    private(set) var bar: VoiceBar = .hidden
    var showsError: Bool { if case .error = bar { return true }; return false }
    var errorText: String? { if case let .error(text) = bar { return text }; return nil }
    var previewText: String? { if case let .listening(_, text) = bar { return text }; return nil }
    func commitComposition() {}
    func showVoiceBar(_ bar: VoiceBar) { self.bar = bar }
    func insertVoiceText(_ text: String) { inserted.append(text) }
}

@MainActor
private func session(_ router: VoiceRecognizerRouter, _ samples: [Float]) -> (VoiceSession, QTime, QHost, QRecorder) {
    let time = QTime()
    let host = QHost()
    let recorder = QRecorder(samples)
    let s = VoiceSession(recorder: recorder, recognizer: router, isAvailable: { true },
                         schedule: { time.schedule($0, $1) }, now: { time.now })
    s.host = host
    return (s, time, host, recorder)
}

@MainActor
private func speak(_ s: VoiceSession, _ time: QTime) async {
    s.handle(.triggerDown)
    time.advance(0.35)
    s.handle(.triggerUp)
    await s.settle()
}

private func router(qwen: Qwen3ASRRecognizer?, senseVoice: (any ManagedSpeechRecognizer)? = nil,
                    breeze: (any ManagedSpeechRecognizer)? = nil,
                    engine: QBox<VoiceEngine> = QBox(.qwen3ASR), enabled: QBox<Bool> = QBox(true)) -> VoiceRecognizerRouter {
    let events = QLines()
    return VoiceRecognizerRouter(
        breeze: breeze ?? QSpyBreeze(events: events, liveHelpers: { 0 }),
        senseVoice: senseVoice ?? SenseVoiceRecognizer(makeBackend: { _, _, _ in throw SenseVoiceFailure.loadFailed("unused") }),
        qwen: qwen, selectedEngine: { engine.get }, isVoiceEnabled: { enabled.get }, isBreezeInstalled: { true }
    )
}

// MARK: - Tests

@Suite("Spec 034 Qwen engine", .serialized, .timeLimit(.minutes(3)))
struct QwenRecognizerTests {
    @Test("QW1: with Breeze or SenseVoice selected no TaipoQwenHelper launches through recording, preview and final; with Qwen selected the first request launches one and TaipoVoiceHelper none")
    @MainActor func qw1LaunchOnlyTheSelectedHelper() async throws {
        let logs = QLines()
        let q = try QFixture(logs: logs)
        let sv = try QFixture(version: VoiceHelperFrame.version, logs: logs)
        let engine = QBox(VoiceEngine.qwen3ASR)
        let breeze = QSpyBreeze(events: QLines(), liveHelpers: { 0 })
        let r = router(qwen: q.qwen(), senseVoice: sv.senseVoice(), breeze: breeze, engine: engine)

        // Positive control first: Qwen launches one TaipoQwenHelper, TaipoVoiceHelper none.
        #expect(try await r.transcribe(shortSpeech) == "samples=32000")
        #expect(q.launchedPids.count == 1)
        #expect(sv.launchedPids.isEmpty)

        for (selected, svLaunches) in [(VoiceEngine.breeze, 0), (.senseVoice, 1)] {
            engine.set(selected)
            let (s, time, host, _) = session(r, shortSpeech)
            s.handle(.triggerDown)
            time.advance(0.3)
            s.updateLevels([0.5])
            for _ in 0 ..< 3 {
                time.advance(0.4)
                await s.settlePreview()
            }
            s.handle(.triggerUp)
            await s.settle()
            await r.refresh()
            #expect(host.inserted.count == 1)
            #expect(q.launchedPids.count == 1, "\(selected): no new TaipoQwenHelper")
            #expect(q.liveHelpers.isEmpty, "\(selected): the Qwen helper was reaped")
            #expect(sv.launchedPids.count == svLaunches)
        }
    }

    @Test("QW2: engines exclude each other: switching from Qwen to Breeze or SenseVoice reaps the Qwen helper before the other engine starts, and back; at most one helper at any time (no refresh between switch and request)")
    func qw2MutualExclusion() async throws {
        let logs = QLines()
        let events = QLines()
        let q = try QFixture(logs: logs)
        let sv = try QFixture(version: VoiceHelperFrame.version, logs: logs)
        let engine = QBox(VoiceEngine.qwen3ASR)
        let breeze = QSpyBreeze(events: events, liveHelpers: { q.liveHelpers.count + sv.liveHelpers.count })
        let r = router(qwen: q.qwen(), senseVoice: sv.senseVoice(), breeze: breeze, engine: engine)

        _ = try await r.transcribe(shortSpeech)
        #expect(q.liveHelpers.count == 1)
        engine.set(.breeze)
        #expect(try await r.transcribe(shortSpeech) == "breeze")
        #expect(events.all.filter { $0.hasPrefix("breeze.transcribe") } == ["breeze.transcribe helpers=0"])  // Qwen reaped before Breeze ran

        engine.set(.qwen3ASR)
        events.clear()
        _ = try await r.transcribe(shortSpeech)
        #expect(q.liveHelpers.count == 1)
        // Breeze → Qwen: Breeze is unloaded before the Qwen helper launches.
        #expect(events.all.first == "breeze.unload helpers=0")
        engine.set(.senseVoice)
        _ = try await r.transcribe(shortSpeech)
        #expect(q.liveHelpers.isEmpty && sv.liveHelpers.count == 1)

        engine.set(.qwen3ASR)
        _ = try await r.transcribe(shortSpeech)
        #expect(sv.liveHelpers.isEmpty && q.liveHelpers.count == 1)

        // Order in the shared log: each helper_exit precedes the next engine's helper_launch.
        let lifecycle = logs.all.filter { $0.contains("event=helper_") }.map {
            ($0.contains("backend=qwen3-asr") ? "qwen" : "sv") + ($0.contains("helper_launch") ? ".launch" : ".exit")
        }
        #expect(lifecycle == ["qwen.launch", "qwen.exit", "qwen.launch", "qwen.exit", "sv.launch", "sv.exit", "qwen.launch"])
        // Preview path also excludes: a SenseVoice preview reaps the Qwen helper first.
        engine.set(.senseVoice)
        _ = try await r.preview(shortSpeech)
        #expect(q.liveHelpers.isEmpty && sv.liveHelpers.count == 1)
    }

    @Test("QW3: digital silence and −60 / −40 dBFS white noise send 0 requests, launch no helper and insert nothing; the tone-burst control and the +1 dB sides send requests (case file through the recognizer)",
          arguments: try qwenGateCases("QW3"))
    @MainActor func qw3NoSpeechSendsNothing(_ row: QwenGateCase) async throws {
        let q = try QFixture()
        let r = router(qwen: q.qwen())
        let (s, time, host, _) = session(r, row.samples)
        await speak(s, time)
        #expect(q.transcribeRequests.count == row.expectRequests)
        #expect(q.launchedPids.count == (row.expectRequests > 0 ? 1 : 0))
        #expect(host.inserted.count == (row.expectRequests > 0 ? 1 : 0))
        #expect(!host.showsError)
    }

    @Test("QW6: traditionalTW runs s2twp and keeps Qwen's English casing; simplifiedCN is unconverted; FillerFilter.clean runs; positive control: SenseVoice on the same router still lowercases (Z14)")
    @MainActor func qw6PostProcessing() async throws {
        let raw = "API 简体中文"
        let converter = try OpenCCConverter.loadBundled()
        let expectedTW = converter.convert(raw, script: .traditionalTW)
        #expect(expectedTW != raw && expectedTW.contains("API"))
        for (script, expected) in [(VoiceOutputScript.traditionalTW, expectedTW), (.simplifiedCN, raw)] {
            let q = try QFixture()
            try q.setPlan([[["op": "ready"], ["op": "text", "text": raw]]])
            let (s, time, host, _) = session(router(qwen: q.qwen(script: script, converter: { converter })), shortSpeech)
            await speak(s, time)
            #expect(host.inserted == [FillerFilter.clean(expected)])
        }
        let sv = try QFixture(version: VoiceHelperFrame.version)
        try sv.setPlan([[["op": "ready"], ["op": "text", "text": raw]]])
        let engine = QBox(VoiceEngine.senseVoice)
        let r = router(qwen: try QFixture().qwen(), senseVoice: sv.senseVoice(script: .traditionalTW, converter: { converter }), engine: engine)
        #expect(try await r.transcribe(shortSpeech) == SenseVoiceCasing.lowercaseASCII(expectedTW))
    }

    @Test("QW7: Qwen previews tick every I_Q = 0.8 s; a busy gate skips without sending; a window without speech sends nothing and keeps the last text; a late result is dropped; the final waits for one in-flight preview")
    @MainActor func qw7Preview() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": "暫定一"], ["op": "text", "text": "暫定二"],
                        ["op": "text", "text": "暫定三", "ms": 400], ["op": "text", "text": "定稿"]],
                       [["op": "ready"], ["op": "echo", "ms": 600]]])
        let rec = q.qwen()
        let r = router(qwen: rec)
        #expect(r.previewInterval == 0.8)
        let (s, time, host, recorder) = session(r, shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)  // recording starts at 0.3
        s.updateLevels([0.5])
        time.advance(0.4)  // 0.7: a 0.4 s interval would tick here
        await s.settlePreview()
        #expect(s.previewLaunches == 0)
        time.advance(0.4)  // 1.1: first I_Q tick
        await s.settlePreview()
        #expect(s.previewLaunches == 1)
        #expect(host.previewText == "暫定一")
        time.advance(0.8)
        await s.settlePreview()
        #expect(host.previewText == "暫定二")
        #expect(q.transcribeRequests.count == 2)

        // No speech in the tail window: nothing sent, the bar keeps the last text.
        recorder.samples = shortSpeech + [Float](repeating: 0, count: 160_000)
        time.advance(0.8)
        await s.settlePreview()
        #expect(q.transcribeRequests.count == 2)
        #expect(host.previewText == "暫定二")

        // A slow preview is in flight at release: the final waits for it, its text is dropped.
        recorder.samples = shortSpeech
        time.advance(0.8)
        // Release only after the slow preview's request reached the helper, so the final always
        // queues behind it (without this wait the final could take the gate first: a test race).
        let previewInFlight = await waitFor(5) { q.transcribeRequests.count == 3 }
        #expect(previewInFlight)
        s.handle(.triggerUp)
        await s.settlePreview()
        await s.settle()
        #expect(host.inserted == ["定稿"])
        #expect(!q.recordLines.contains("overlap"))
        #expect(q.transcribeRequests.count == 4)

        // Busy gate: a preview during a final is skipped and never reaches the helper.
        await rec.unloadAndWait()  // the next launch uses the second plan: a slow final
        let before = q.transcribeRequests.count
        let final = Task { try await r.transcribe(shortSpeech) }
        let started = await waitFor(5) { q.transcribeRequests.count == before + 1 }
        #expect(started)
        #expect(try await r.preview(shortSpeech) == .skipped)
        _ = try await final.value
        #expect(q.transcribeRequests.count == before + 1)
    }

    @Test("QW10: a missing or incomplete model directory fails with a readable error without a home path, never uses another engine, launches nothing for later previews, and the next final succeeds once restored")
    func qw10MissingModel() async throws {
        let q = try QFixture()
        let events = QLines()
        let breeze = QSpyBreeze(events: events, liveHelpers: { 0 })
        let r = router(qwen: q.qwen(), breeze: breeze)
        let weights = q.model.appendingPathComponent("model.safetensors")
        let config = q.model.appendingPathComponent("config.json")
        for missing in [config, weights] {
            try FileManager.default.moveItem(at: missing, to: q.dir.appendingPathComponent("parked"))
            do {
                _ = try await r.transcribe(shortSpeech)
                Issue.record("expected a missing-model error")
            } catch {
                let text = error.localizedDescription
                #expect(error is Qwen3ASRFailure)
                #expect(text.contains("缺少 Qwen3-ASR 模型檔"))
                #expect(!text.contains("/"), "file names only: \(text)")
                #expect(!text.contains(q.model.path) && !text.contains(NSHomeDirectory()))
            }
            await #expect(throws: (any Error).self) { _ = try await r.preview(shortSpeech) }
            #expect(q.launchedPids.isEmpty)
            try FileManager.default.moveItem(at: q.dir.appendingPathComponent("parked"), to: missing)
        }
        #expect(breeze.callCount == 0)
        // Files restored: no helper failed (Spec 033 Behavior 6 does not apply), so a preview may launch.
        #expect(try await r.preview(shortSpeech) == .text("samples=32000"))
        #expect(q.launchedPids.count == 1)
        #expect(try await r.transcribe(shortSpeech) == "samples=32000")
        #expect(q.launchedPids.count == 1)
    }

    @Test("QW10: a model directory that does not exist (a path under the home directory) fails before any launch with file names only, never the home path; the required list is config.json, vocab.json, merges.txt, tokenizer_config.json and a .safetensors file")
    func qw10ModelDirectoryMissing() async throws {
        #expect(Qwen3ASRRecognizer.requiredModelFiles == ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json"])
        let q = try QFixture()
        let absent = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("taipo-034-absent-\(UUID().uuidString)/mlx-community-Qwen3-ASR-0.6B-4bit")
        #expect(!FileManager.default.fileExists(atPath: absent.path))
        let rec = Qwen3ASRRecognizer(modelDirectory: absent, helper: q.configuration(),
                                     outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
                                     contextProvider: { "" },
                                     scheduleIdle: QIdle().scheduler)
        do {
            _ = try await rec.transcribe(shortSpeech)
            Issue.record("expected a missing-model error")
        } catch {
            let text = error.localizedDescription
            #expect(error as? Qwen3ASRFailure == .missingModel(["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "*.safetensors"]))
            #expect(!text.contains("/") && !text.contains(NSHomeDirectory()), "\(text)")
        }
        #expect(q.launchedPids.isEmpty)
        // Each file of the list on its own is required.
        for name in ["vocab.json", "merges.txt", "tokenizer_config.json"] {
            let file = q.model.appendingPathComponent(name)
            try FileManager.default.moveItem(at: file, to: q.dir.appendingPathComponent("parked"))
            await #expect(throws: Qwen3ASRFailure.missingModel([name])) { _ = try await q.qwen().transcribe(shortSpeech) }
            try FileManager.default.moveItem(at: q.dir.appendingPathComponent("parked"), to: file)
        }
        #expect(q.launchedPids.isEmpty)
    }

    @Test("QW10: the helper's own missing-model-files answer to load becomes the readable Qwen error with the directory name only; the helper is reaped and nothing else runs")
    func qw10HelperReportsMissingFiles() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "error", "code": Int(VoiceHelperErrorCode.missingModelFiles.rawValue)]]])
        await #expect(throws: Qwen3ASRFailure.missingModel([q.model.lastPathComponent])) {
            _ = try await q.qwen().transcribe(shortSpeech)
        }
        #expect(q.exitLogs("launch_failed").count == 1)
        #expect(q.liveHelpers.isEmpty)
        #expect(q.transcribeRequests.isEmpty)
    }

    @Test("QW11: a helper crash at chunk k of 3 (first, middle, last) fails the whole utterance with no chunk's text, shows the error for 2 s and inserts nothing; the next final relaunches and inserts")
    @MainActor func qw11CrashAtChunk() async throws {
        let three = speech(blocks: 3)
        for k in 1 ... 3 {
            let q = try QFixture()
            let texts: [[String: Any]] = (1 ..< k).map { ["op": "text", "text": "第\($0)段"] }
            try q.setPlan([[["op": "ready"]] + texts + [["op": "exit", "code": 255]]])
            let (s, time, host, _) = session(router(qwen: q.qwen()), three)
            await speak(s, time)
            #expect(host.inserted.isEmpty, "k=\(k)")
            #expect(host.showsError)
            #expect(!(host.errorText ?? "").contains("第"))
            #expect(q.transcribeRequests.count == k)
            #expect(q.exitLogs("crash").count == 1)
            time.advance(1.9)
            #expect(host.showsError, "k=\(k): the error stays for 2 s")
            time.advance(0.2)
            #expect(host.bar == .hidden)
            await speak(s, time)
            #expect(host.inserted == [QwenSpeechGate.join(Array(repeating: "samples=160000", count: 3))])
            #expect(q.launchedPids.count == 2)
        }
    }

    @Test("QW12: chunks share one budget B = T + E × (n − 1): with T = 2 s and E = 0.5 s, 3 chunks get 3 s; chunks 1 and 2 use 2.4 s, chunk 3 hangs, the helper is SIGKILLed and reaped and the utterance fails at B (not at chunk 3's own T, 4.4 s) with no partial text; the serial queue unblocks")
    func qw12OneBudgetPerUtterance() async throws {
        let sessionTimeout = await MainActor.run { VoiceSession.recognitionTimeout }
        #expect(VoiceHelperConfiguration.defaultTimeout == sessionTimeout)
        let t = 2.0
        let budget = Qwen3ASRRecognizer.finalBudget(chunks: 3, requestTimeout: t, extraChunkBudget: 0.5)
        #expect(budget == 3.0)
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "echo", "ms": 1_200], ["op": "echo", "ms": 1_200], ["op": "hang"]]])
        let rec = q.qwen(timeout: t, extraChunkBudget: 0.5)
        #expect(rec.recognitionTimeout(for: speech(blocks: 3)) == budget)
        let start = Date()
        await #expect(throws: Qwen3ASRFailure.transcriptionFailed("語音子程序逾時")) {
            _ = try await rec.transcribe(speech(blocks: 3))
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed >= budget - 0.05 && elapsed < budget + 0.8, "elapsed \(elapsed) s")
        #expect(q.transcribeRequests.count == 3)
        #expect(q.exitLogs("timeout").count == 1)
        #expect(q.liveHelpers.isEmpty)
        #expect(try await rec.transcribe(shortSpeech) == "samples=32000")
    }

    @Test("QW12: budget boundaries: 0 and 1 chunk = 10 s, 2 = 15 s, 6 = 35 s; 160,001 samples is 1 chunk (10 s); 960,000 hard-cut samples are 6 chunks (35 s); the router gives Qwen's budget only while Qwen is selected")
    func qw12BudgetBoundaries() throws {
        #expect([0, 1, 2, 6].map { Qwen3ASRRecognizer.finalBudget(chunks: $0, requestTimeout: 10) } == [10, 10, 15, 35])
        // The QW4 case-file signals samples-160001 and samples-960000.
        func loud(_ n: Int) -> [Float] {
            var out = speech(blocks: n / 160_000)
            out += [Float](repeating: Float(pow(10, -30.0 / 20)), count: n % 160_000)
            return out
        }
        let q = try QFixture()
        let rec = q.qwen()
        #expect(QwenSpeechGate.chunks(loud(160_001)).count == 1)
        #expect(rec.recognitionTimeout(for: loud(160_001)) == 10)
        #expect(QwenSpeechGate.chunks(loud(960_000)).count == 6)
        #expect(rec.recognitionTimeout(for: loud(960_000)) == 35)
        #expect(rec.recognitionTimeout(for: [Float](repeating: 0, count: 160_000)) == 10)
        let engine = QBox<VoiceEngine>(.qwen3ASR)
        let r = router(qwen: rec, engine: engine)
        #expect(r.recognitionTimeout(for: loud(960_000)) == 35)
        engine.set(.senseVoice)
        #expect(r.recognitionTimeout(for: loud(960_000)) == VoiceSession.recognitionTimeout)
    }

    @Test("QW12: the final budget scales with chunk count (2026-11-25): 3 chunks of 0.8 s each with T = 2 s take 2.4 s, more than T and less than T + 5 s × 2, and all three chunks' text is returned")
    func qw12BudgetScalesWithChunks() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "echo", "ms": 800], ["op": "echo", "ms": 800], ["op": "echo", "ms": 800]]])
        let rec = q.qwen(timeout: 2)
        let text = try await rec.transcribe(speech(blocks: 3))
        #expect(text == QwenSpeechGate.join(Array(repeating: "samples=160000", count: 3)))
        #expect(q.exitLogs("timeout").isEmpty)
    }

    @Test("QW12: VoiceSession's recognition timeout is the selected recognizer's budget: a 3-chunk Qwen final is not cut at 10 s; the session inserts it")
    @MainActor func qw12SessionTimeoutFollowsBudget() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "echo"], ["op": "echo"], ["op": "echo"]]])
        let (s, time, host, _) = session(router(qwen: q.qwen()), speech(blocks: 3))
        s.handle(.triggerDown)
        time.advance(0.35)
        s.handle(.triggerUp)
        time.advance(10.5)
        await s.settle()
        #expect(!host.showsError)
        #expect(host.inserted == [QwenSpeechGate.join(Array(repeating: "samples=160000", count: 3))])
    }

    @Test("QW13: a helper `error` GPU-unavailable shows a readable error, logs helper_exit reason=launch_failed for Qwen, previews do not relaunch, and a final may retry")
    func qw13GPUUnavailable() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "error", "code": Int(VoiceHelperErrorCode.gpuUnavailable.rawValue)]]])
        let r = router(qwen: q.qwen())
        do {
            _ = try await r.transcribe(shortSpeech)
            Issue.record("expected GPU unavailable")
        } catch {
            #expect(error as? Qwen3ASRFailure == .loadFailed("語音子程序回報 GPU 不可用"))
            #expect(error.localizedDescription.contains("GPU"))
        }
        #expect(q.logs.all.contains { $0.contains("backend=qwen3-asr-0.6b-mlx4 event=helper_exit reason=launch_failed ") })
        await #expect(throws: (any Error).self) { _ = try await r.preview(shortSpeech) }
        #expect(q.launchedPids.count == 1)
        #expect(try await r.transcribe(shortSpeech) == "samples=32000")
        #expect(q.launchedPids.count == 2)
    }

    @Test("QW14: a version 1 response from the Qwen helper is a protocol error: the helper is reaped, no partial text; the next final launches again with version 2 (the fake rejects version 1 requests)")
    func qw14VersionMismatch() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "otherVersion"]]])
        let rec = q.qwen()
        await #expect(throws: Qwen3ASRFailure.transcriptionFailed("語音子程序協定錯誤")) {
            _ = try await rec.transcribe(shortSpeech)
        }
        #expect(q.exitLogs("protocol").count == 1)
        #expect(q.liveHelpers.isEmpty)
        #expect(try await rec.transcribe(shortSpeech) == "samples=32000")
        #expect(q.launchedPids.count == 2)

        // Helper side: a version 2 helper ends on a version 1 request (protocol error exit code).
        let child = try VoiceHelperSpawn.spawn(executablePath: QFixture.fakeURL.path,
                                               environment: VoiceHelperSpawn.environment(adding: q.configuration().extraEnvironment))
        defer { close(child.requestFD); close(child.responseFD) }
        let v1 = try VoiceHelperFrame.encodeLoad(id: 1, .init(libraryPath: "-", modelPath: "-", tokensPath: "-",
                                                               language: "zh", numThreads: 1, useITN: true))
        _ = v1.withUnsafeBytes { write(child.requestFD, $0.baseAddress!, v1.count) }
        // Bounded wait: a helper that accepts the version 1 request would block a plain waitpid forever.
        var status: Int32 = 0
        var reaped = false
        let until = Date().addingTimeInterval(5)
        while Date() < until {
            if waitpid(child.pid, &status, WNOHANG) == child.pid { reaped = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        if !reaped { kill(child.pid, SIGKILL); _ = waitpid(child.pid, &status, 0) }
        #expect(reaped, "the version 2 helper must end on a version 1 request")
        #expect((status >> 8) & 0xFF == VoiceHelperRuntime.ExitCode.protocolError)
    }

    @Test("QW15: the version 2 fake runs on the Spec 033 helper runtime: when its parent is killed with -9 while idle or decoding, it is gone within 1 s (positive control: it lives while the parent lives)")
    func qw15NoOrphansVersion2() async throws {
        for mode in ["idle", "decoding"] {
            let q = try QFixture()
            try q.setPlan([[["op": "ready"], ["op": "echo", "ms": 30_000]]])
            let parent = try VoiceHelperSpawn.spawn(
                executablePath: QFixture.fakeURL.path, arguments: ["--intermediate", mode, "2"],
                environment: VoiceHelperSpawn.environment(adding: q.configuration().extraEnvironment)
            )
            defer { close(parent.requestFD); close(parent.responseFD) }
            var line = [UInt8]()
            let deadline = Date().addingTimeInterval(10)
            while !line.contains(10), Date() < deadline {
                var p = pollfd(fd: parent.responseFD, events: Int16(POLLIN), revents: 0)
                guard poll(&p, 1, 100) == 1 else { continue }
                var byte: UInt8 = 0
                guard read(parent.responseFD, &byte, 1) == 1 else { break }
                line.append(byte)
            }
            let helper = try #require(pid_t(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
            #expect(q.launchedPids == [helper])
            if mode == "decoding" { #expect(q.transcribeRequests.count == 1) }
            try await Task.sleep(for: .milliseconds(1_500))
            #expect(alive(helper), "\(mode): positive control, parent alive")
            kill(parent.pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(parent.pid, &status, 0)
            let gone = await waitFor(1.0) { !alive(helper) }
            #expect(gone, "\(mode): helper still exists 1 s after the parent died")
            if !gone { kill(helper, SIGKILL) }
        }
    }

    @Test("QW16: a helper killed between two chunks gives EPIPE on the next chunk's write; the test process survives SIGPIPE at its default action; the utterance fails and the next final relaunches")
    func qw16KillBetweenChunks() async throws {
        var action = sigaction()
        sigaction(SIGPIPE, nil, &action)
        #expect(unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self) == 0, "SIGPIPE is not at its default action")
        let q = try QFixture()
        let rec = q.qwen()
        rec.afterChunk = { _ in
            if let pid = q.launchedPids.first { kill(pid, SIGKILL) }
            usleep(200_000)
        }
        await #expect(throws: Qwen3ASRFailure.transcriptionFailed("語音子程序異常結束")) {
            _ = try await rec.transcribe(speech(blocks: 2))
        }
        #expect(q.transcribeRequests.count == 1)
        #expect(q.exitLogs("crash").first?.contains("status=signal:9") == true)
        rec.afterChunk = nil
        #expect(try await rec.transcribe(speech(blocks: 2)) == "samples=160000 samples=160000")
        #expect(q.launchedPids.count == 2)
    }

    @Test("QW17: all chunks empty gives an empty result, inserts nothing and shows no error; some empty chunks join the rest by the joining rule")
    @MainActor func qw17EmptyChunks() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": ""], ["op": "text", "text": ""],
                        ["op": "text", "text": "API"], ["op": "text", "text": ""], ["op": "text", "text": "Gateway"]]])
        let r = router(qwen: q.qwen())
        let (s, time, host, recorder) = session(r, speech(blocks: 2))
        await speak(s, time)
        #expect(host.inserted.isEmpty)
        #expect(!host.showsError)
        recorder.samples = speech(blocks: 3)
        await speak(s, time)
        #expect(host.inserted == ["API Gateway"])
    }

    @Test("QW27: Qwen log lines carry only the Behavior 13 fields (chunks, vad, preview vad_skips), never text, audio or a home path (positive control: VoiceReport.text is the final text)")
    @MainActor func qw27LogFields() async throws {
        let secret = "秘密測試句 SECRET"
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": secret], ["op": "text", "text": secret]]])
        let r = router(qwen: q.qwen())
        let (s, time, _, recorder) = session(r, shortSpeech)
        var reports: [VoiceReport] = []
        s.onReport = { reports.append($0) }
        s.onPreviewSummary = { q.logs.append(VoicePrivacyLog.previewSummary(backend: .qwen3ASR, $0)) }
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        await s.settlePreview()
        recorder.samples = silence
        time.advance(0.8)
        await s.settlePreview()
        recorder.samples = shortSpeech
        s.handle(.triggerUp)
        await s.settle()
        recorder.samples = silence
        await speak(s, time)

        #expect(reports.first?.text == FillerFilter.clean(secret))
        let lines = q.logs.all
        #expect(lines.contains { $0.contains("backend=qwen3-asr-0.6b-mlx4 script=zh-CN") && $0.hasSuffix("error=false chunks=1 vad=speech") })
        #expect(lines.contains { $0.hasSuffix("chars=0 error=false chunks=0 vad=rejected") })
        #expect(lines.contains { $0.contains("event=preview_summary runs=1 ") && $0.hasSuffix(" vad_skips=1") })
        #expect(lines.contains { $0.contains("backend=qwen3-asr-0.6b-mlx4 event=helper_launch pid=") })
        let allowed: Set<String> = ["backend", "event", "pid", "ms", "reason", "status", "script", "chars", "error",
                                    "chunks", "vad", "runs", "skips", "p50_ms", "max_ms", "max_window_s", "errors", "vad_skips"]
        for line in lines {
            #expect(line.hasPrefix("voice backend=qwen3-asr-0.6b-mlx4 "), "\(line)")
            #expect(!line.contains("秘密") && !line.contains("SECRET") && !line.contains("/Users/") && !line.contains(q.dir.path))
            for field in line.split(separator: " ").dropFirst() {
                let key = String(field.split(separator: "=").first ?? "")
                #expect(allowed.contains(key), "\(key) in \(line)")
            }
        }
    }

    @Test("QW8: the recognizer's version 2 load carries language Chinese (Behavior 9) and the setting G cache limit of 1,000,000,000 bytes (Behavior 3)")
    func qw8RecognizerLoadContent() async throws {
        #expect(Qwen3ASRRecognizer.defaultCacheLimitBytes == 1_000_000_000)
        let q = try QFixture()
        _ = try await q.qwen().transcribe(shortSpeech)
        #expect(q.qwenLoads == ["qwenload language=Chinese cache=1000000000"])
    }

    @Test("QW6: zh-TW output with the OpenCC dictionary unavailable fails closed for Qwen (Z13): the final and the preview throw, no helper launches, no request is sent, nothing is inserted; positive control: zh-CN on the same fixture runs")
    @MainActor func qw6ConversionUnavailableFailsClosed() async throws {
        struct Missing: Error {}
        let q = try QFixture()
        let rec = q.qwen(script: .traditionalTW, converter: { throw Missing() })
        let r = router(qwen: rec)
        let (s, time, host, _) = session(r, shortSpeech)
        await speak(s, time)
        #expect(host.inserted.isEmpty)
        #expect(host.errorText?.contains(Qwen3ASRFailure.conversionUnavailable.errorDescription ?? "?") == true)
        await #expect(throws: Qwen3ASRFailure.conversionUnavailable) { _ = try await rec.transcribe(shortSpeech) }
        await #expect(throws: Qwen3ASRFailure.conversionUnavailable) { _ = try await rec.previewTranscribe(shortSpeech) }
        #expect(q.launchedPids.isEmpty && q.transcribeRequests.isEmpty)
        #expect(q.logs.all.contains { $0.contains("backend=qwen3-asr-0.6b-mlx4 event=opencc_unavailable") })
        #expect(try await q.qwen().transcribe(shortSpeech) == "samples=32000")
    }

    @Test("QW27: a failed final logs only the chunks actually sent: chunks=0 when the model is missing or load fails, chunks=1 when the helper crashes on chunk 1, chunks=2 when it crashes on chunk 2")
    func qw27FailureChunkCount() async throws {
        func failLine(_ q: QFixture, _ samples: [Float]) async -> String? {
            _ = try? await q.qwen().transcribe(samples)
            return q.logs.all.last { $0.contains("error=true") }
        }
        let missing = try QFixture()
        try FileManager.default.removeItem(at: missing.model.appendingPathComponent("config.json"))
        #expect(await failLine(missing, shortSpeech)?.hasSuffix("error=true chunks=0 vad=speech") == true)
        let gpu = try QFixture()
        try gpu.setPlan([[["op": "error", "code": Int(VoiceHelperErrorCode.gpuUnavailable.rawValue)]]])
        #expect(await failLine(gpu, speech(blocks: 2))?.hasSuffix("error=true chunks=0 vad=speech") == true)
        for k in 1 ... 2 {
            let q = try QFixture()
            let texts: [[String: Any]] = (1 ..< k).map { _ in ["op": "text", "text": "x"] }
            try q.setPlan([[["op": "ready"]] + texts + [["op": "exit", "code": 255]]])
            #expect(await failLine(q, speech(blocks: 3))?.hasSuffix("error=true chunks=\(k) vad=speech") == true, "k=\(k)")
            #expect(q.transcribeRequests.count == k)
        }
    }

    @Test("QW2: a refresh alone (no request) reaps the Qwen helper when Breeze is selected and when the master switch goes off")
    func qw2RefreshReapsQwen() async throws {
        for path in ["breeze", "disabled"] {
            let q = try QFixture()
            let engine = QBox(VoiceEngine.qwen3ASR)
            let enabled = QBox(true)
            let r = router(qwen: q.qwen(), engine: engine, enabled: enabled)
            _ = try await r.transcribe(shortSpeech)
            #expect(q.liveHelpers.count == 1, "\(path): positive control")
            if path == "breeze" { engine.set(.breeze) } else { enabled.set(false) }
            await r.refresh()
            #expect(q.liveHelpers.isEmpty, "\(path): the Qwen helper is reaped by refresh()")
            #expect(q.exitLogs("unload").count == 1)
        }
    }

    @Test("Spec 034 Behavior 2: Qwen selected on a router without a Qwen recognizer fails closed: the final throws, the preview is inactive, Breeze is never used")
    func unwiredQwenFailsClosed() async throws {
        let events = QLines()
        let breeze = QSpyBreeze(events: events, liveHelpers: { 0 })
        let r = router(qwen: nil, breeze: breeze)
        await #expect(throws: VoiceRouterFailure.engineUnavailable) { _ = try await r.transcribe(shortSpeech) }
        #expect(try await r.preview(shortSpeech) == .inactive)
        #expect(breeze.callCount == 0)
    }

    @Test("QW27: the TaipoQwenHelper source never logs (no Logger, print, NSLog, FileHandle.standardError) and QW15: it runs on the Spec 033 helper runtime (prepareChannel in version 2 first, then the parent watch); Behavior 3, Stage 5 (D4): it sets MLX memoryLimit from the weight sizes (QwenModelFiles.memoryLimitBytes), never a fixed number, and the cache limit before the weights load")
    func qw27QwenHelperSourceStaticCheck() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let helperDir = root.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper")
        let files = try FileManager.default.contentsOfDirectory(atPath: helperDir.path).filter { $0.hasSuffix(".swift") }
        #expect(!files.isEmpty)
        var all = ""
        var main = ""
        for name in files {
            let text = try String(contentsOf: helperDir.appendingPathComponent(name), encoding: .utf8)
            // Comments may name the forbidden calls; only code counts.
            let code = text.split(separator: "\n").map { line -> Substring in
                line.range(of: "//").map { line[..<$0.lowerBound] } ?? line[...]
            }.joined(separator: "\n")
            for banned in ["Logger", "print(", "NSLog", "FileHandle.standardError", "os_log", "debugPrint"] {
                #expect(!code.contains(banned), "\(banned) in \(name)")
            }
            all += code
            if name == "main.swift" { main = code }
        }
        // main.swift is the entry point; the other files only define types and functions.
        let prepare = try #require(main.range(of: "VoiceHelperRuntime.prepareChannel(version: VoiceHelperFrame.qwenVersion)"))
        let watch = try #require(main.range(of: "VoiceHelperRuntime.startParentWatch(channel)"))
        #expect(prepare.lowerBound < watch.lowerBound)
        // Nothing MLX runs before the channel is prepared.
        #expect(!main[..<prepare.lowerBound].contains("Memory.") && !main[..<prepare.lowerBound].contains("GPU."))
        #expect(!all.contains("800_000_000"), "Stage 5: no fixed memoryLimit")
        #expect(all.components(separatedBy: "Memory.memoryLimit = QwenModelFiles.memoryLimitBytes(").count == 3,
                "QwenWeights.load and libraryLoad (loadAudioEncoder removed in OD11)")
        let cache = try #require(main.range(of: "Memory.cacheLimit = Int(clamping: request.cacheLimitBytes)"))
        let load = try #require(main.range(of: "weights = try await QwenWeights.load("))
        #expect(cache.lowerBound < load.lowerBound)
        // The root package's protocol target is shared by symlink, not copied.
        let link = root.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoVoiceHelperProtocol")
        let dest = try FileManager.default.destinationOfSymbolicLink(atPath: link.path)
        #expect(dest == "../../../Sources/TaipoVoiceHelperProtocol")
    }

    @Test("Spec 034 Stage 2, QW1: the IME builds Qwen3ASRRecognizer at Contents/Helpers/TaipoQwenHelper with the voice log and hands it to the router")
    func qw1IMEWiresQwenHelper() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "static let qwen = Qwen3ASRRecognizer("))
        let declaration = String(source[start.lowerBound...].prefix(400))
        #expect(declaration.contains("VoiceHelperConfiguration.bundledQwenExecutableURL(appBundle: Bundle.main.bundleURL)"))
        #expect(declaration.contains("voiceLog.notice("))
        let router = try #require(source.range(of: "static let recognizer = VoiceRecognizerRouter("))
        #expect(source[router.upperBound...].prefix(200).contains("qwen: qwen,"))
        let url = VoiceHelperConfiguration.bundledQwenExecutableURL(appBundle: URL(fileURLWithPath: "/A/Taipo.app"))
        #expect(url.path == "/A/Taipo.app/Contents/Helpers/TaipoQwenHelper")
    }

    @Test("Spec 034 Behavior 15: install-ime.sh builds TaipoQwenHelper with xcodebuild, copies it to Contents/Helpers and its shaders to Contents/Resources/TaipoQwenHelper.metallib, signs it ad-hoc before the bundle, then checks its signature")
    func installScriptBundlesQwenHelper() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/install-ime.sh"), encoding: .utf8)
        func at(_ needle: String) throws -> String.Index { try #require(script.range(of: needle), "\(needle)").lowerBound }
        let build = try at("(cd Packages/TaipoQwenHelper && xcodebuild -scheme TaipoQwenHelper -configuration Release")
        let dir = try at(#"mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" "$APP/Contents/Helpers""#)
        let copy = try at(#"cp "$QWEN_PRODUCTS/TaipoQwenHelper" "$QWEN_HELPER""#)
        let shaders = try at(#"cp "$QWEN_PRODUCTS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$APP/Contents/Resources/TaipoQwenHelper.metallib""#)
        let sign = try at(#"codesign --force --sign - "$QWEN_HELPER""#)
        let signBundle = try at(#"codesign --force --deep --sign - "$app""#)
        let check = try at(#"scripts/check-helper-signature.sh "$QWEN_HELPER""#)
        #expect(build < dir && dir < copy && copy < sign && shaders < signBundle && sign < signBundle && signBundle < check)
        #expect(script.contains(#"QWEN_HELPER="$APP/Contents/Helpers/TaipoQwenHelper""#))
        #expect(script.contains("QWEN_PRODUCTS=.build/xcode-qwen/Build/Products/Release"))
        #expect(!script.contains("--options runtime"))
        // The shader file name is the one the helper loads.
        let helper = try String(contentsOf: root.appendingPathComponent("Packages/TaipoQwenHelper/Sources/TaipoQwenHelper/main.swift"), encoding: .utf8)
        #expect(QwenModelFiles.metallibName == "TaipoQwenHelper.metallib")
        #expect(helper.contains("QwenModelFiles.metallibURL(executablePath: CommandLine.arguments[0])"))
    }

    @Test("Spec 034 Behavior 1: the settings app's engine choice stores Qwen or SenseVoice under voiceExperimentalEngine and notifies; Breeze is not an experimental engine; Behavior 15: missing Qwen model files are listed by name")
    func experimentalEngineSetting() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        var notified = 0
        #expect(VoiceSettings.experimentalEngine(in: defaults) == .senseVoice)
        VoiceSettings.setExperimentalEngine(.qwen3ASR, in: defaults) { notified += 1 }
        #expect(defaults.string(forKey: "voiceExperimentalEngine") == "qwen3-asr-0.6b-mlx4")
        #expect(VoiceSettings.experimentalEngine(in: defaults) == .qwen3ASR)
        #expect(VoiceSettings.selectedEngine(in: defaults) == .breeze, "the flag is still off")
        VoiceSettings.setExperimentalEngine(.breeze, in: defaults) { notified += 1 }
        #expect(VoiceSettings.experimentalEngine(in: defaults) == .qwen3ASR)
        VoiceSettings.setExperimentalEngine(.senseVoice, in: defaults) { notified += 1 }
        #expect(VoiceSettings.experimentalEngine(in: defaults) == .senseVoice)
        #expect(notified == 2)

        let q = try QFixture()
        #expect(VoiceSettings.missingQwenModelFiles(directory: q.model).isEmpty)
        try FileManager.default.removeItem(at: q.model.appendingPathComponent("merges.txt"))
        try FileManager.default.removeItem(at: q.model.appendingPathComponent("model.safetensors"))
        #expect(VoiceSettings.missingQwenModelFiles(directory: q.model) == ["merges.txt", "*.safetensors"])
    }

    @Test("Spec 034 Behavior 1: the Qwen engine is selected only under the experimental flag with the engine key set; otherwise SenseVoice or Breeze as before")
    func engineSelection() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(VoiceSettings.selectedEngine(in: defaults) == .breeze)
        defaults.set(VoiceEngine.qwen3ASR.rawValue, forKey: VoiceSettings.experimentalEngineKey)
        #expect(VoiceSettings.selectedEngine(in: defaults) == .breeze)
        defaults.set(true, forKey: VoiceSettings.experimentalSenseVoiceKey)
        #expect(VoiceSettings.selectedEngine(in: defaults) == .qwen3ASR)
        defaults.set("unknown", forKey: VoiceSettings.experimentalEngineKey)
        #expect(VoiceSettings.selectedEngine(in: defaults) == .senseVoice)
        #expect(VoiceEngine.qwen3ASR.rawValue == "qwen3-asr-0.6b-mlx4")
    }
}

// MARK: - QW32: the bar's hint while the Qwen helper starts

/// The literal text (Owner decision 2026-11-25); one U+2026 at the end.
private let qw32Hint = "Qwen 載入中…"

/// The helper request budget in the QW32 tests: longer than any hold a delayed test task can cause.
private let qw32HelperTimeout: TimeInterval = 600

/// Redraws the bar (as microphone levels do) until `done` holds for its text or `seconds` pass;
/// returns every text seen, in order.
@MainActor
private func barTexts(_ s: VoiceSession, _ host: QHost, for seconds: Double,
                      until done: (String?) -> Bool = { _ in false }) async -> [String?] {
    var seen: [String?] = []
    let end = Date().addingTimeInterval(seconds)
    repeat {
        s.updateLevels([0.5])
        seen.append(host.previewText)
        if done(host.previewText) { break }
        try? await Task.sleep(for: .milliseconds(10))
    } while Date() < end
    return seen
}

@Suite("Spec 034 QW32 Qwen warm-up hint", .serialized, .timeLimit(.minutes(3)))
struct QwenWarmingUpHintTests {
    /// Recording with Qwen until the fake helper has the `load` request. With `holdReady`, `ready`
    /// waits for `q.release("ready")`; otherwise it comes after 50 ms.
    @MainActor
    private func startLoading(_ q: QFixture, holdReady: Bool = false, then steps: [[String: Any]],
                              engine: QBox<VoiceEngine> = QBox(.qwen3ASR))
        async throws -> (VoiceSession, QTime, QHost) {
        let ready: [String: Any] = holdReady ? ["op": "ready", "hold": "ready"] : ["op": "ready", "ms": 50]
        try q.setPlan([[ready] + steps])
        let r = router(qwen: q.qwen(timeout: qw32HelperTimeout), engine: engine)
        let (s, time, host, _) = session(r, shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)  // recording starts at 0.3
        s.updateLevels([0.5])
        #expect(host.previewText == "")
        time.advance(0.8)  // 1.1: the first I_Q tick launches TaipoQwenHelper
        let loading = await waitFor(120) { q.recordLines.contains { $0.hasPrefix("req load ") } }
        #expect(loading)
        return (s, time, host)
    }

    // In a full `swift test` run a test task can be delayed by 25–60 s. So a step whose timing an
    // assertion depends on is held until the test releases it (`"hold"`), never a fixed `"ms"` delay;
    // waits get 120 s (they return as soon as the condition holds); and the helper's own request
    // budget is `qw32HelperTimeout`, so a held step is not cut off by the 10 s default.

    @Test("QW32: a cold start in this recording keeps 「Qwen 載入中…」 after ready, through a slow first decode, until the first preview text replaces it; nothing is inserted")
    @MainActor func qw32HintUntilFirstPreview() async throws {
        let q = try QFixture()
        // ready comes fast; the first decode is slow (the 4,548.1 ms first run on a new path): held
        // until the test releases it.
        let (s, _, host) = try await startLoading(q, then: [
            ["op": "text", "text": "暫定一", "hold": "first"], ["op": "text", "text": "定稿"],
        ])
        defer { q.release("first") }
        let sent = await waitFor(120) { q.held("first") }
        #expect(sent)  // ready came back; the first decode is in flight
        // While the decode runs, the bar shows the hint.
        let decoding = await barTexts(s, host, for: 0.8)
        #expect(decoding.allSatisfy { $0 == qw32Hint }, "\(decoding)")
        #expect(host.inserted.isEmpty)
        // Then only the first preview text: never an empty bar.
        q.release("first")
        let replaced = await barTexts(s, host, for: 120) { $0 == "暫定一" }
        #expect(replaced.last == "暫定一" && replaced.allSatisfy { $0 == qw32Hint || $0 == "暫定一" }, "\(replaced)")
        #expect(host.inserted.isEmpty)
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")  // the first preview text replaces the hint
        #expect(host.inserted.isEmpty)

        s.handle(.triggerUp)
        await s.settle()
        #expect(host.inserted == ["定稿"])
    }

    @Test("QW32: on the same session, a recording after the helper is ready never shows the hint, even with a slow preview")
    @MainActor func qw32NoHintWithWarmHelper() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": "暫定一", "hold": "p1"],
                        ["op": "text", "text": "暫定二", "hold": "p2"]]])
        defer { q.release("p1"); q.release("p2") }
        let rec = q.qwen(timeout: qw32HelperTimeout)
        let (s, time, host, _) = session(router(qwen: rec), shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        #expect(await waitFor(120) { q.held("p1") })
        // positive control: the first recording cold-started the helper and showed the hint
        #expect(await barTexts(s, host, for: 0.2).allSatisfy { $0 == qw32Hint })
        q.release("p1")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")
        s.handle(.escape)
        #expect(rec.isLoaded)

        s.handle(.triggerDown)  // the same session records again; the helper is warm
        time.advance(0.3)
        s.updateLevels([0.5])
        #expect(host.previewText == "")
        time.advance(0.8)
        let sent = await waitFor(120) { q.held("p2") }
        #expect(sent)
        let decoding = await barTexts(s, host, for: 0.8)
        #expect(decoding.allSatisfy { $0 == "" }, "\(decoding)")
        q.release("p2")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定二")
        #expect(q.recordLines.filter { $0.hasPrefix("req load ") }.count == 1)
        s.handle(.escape)
    }

    @Test("QW32: on the same session, a recording that cold-starts the helper again shows the hint again")
    @MainActor func qw32ColdStartAgainOnSameSession() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": "暫定一"]],
                       [["op": "ready", "ms": 50], ["op": "text", "text": "暫定二", "hold": "p2"]]])
        defer { q.release("p2") }
        let rec = q.qwen(timeout: qw32HelperTimeout)
        let (s, time, host, _) = session(router(qwen: rec), shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")
        s.handle(.escape)
        await rec.unloadAndWait()  // the next recording launches the helper again

        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        let sent = await waitFor(120) { q.held("p2") }
        #expect(sent)
        let decoding = await barTexts(s, host, for: 0.8)
        #expect(decoding.allSatisfy { $0 == qw32Hint }, "\(decoding)")
        q.release("p2")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定二")
        #expect(host.inserted.isEmpty)
        s.handle(.escape)
    }

    @Test("QW32: a first preview that cleans to empty keeps the hint; after the first preview text, a later empty result leaves the bar empty")
    @MainActor func qw32EmptyResultKeepsHint() async throws {
        let q = try QFixture()
        let (s, time, host) = try await startLoading(q, then: [
            ["op": "text", "text": "嗯"], ["op": "text", "text": "暫定一"], ["op": "text", "text": "嗯"],
        ])
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(q.transcribeRequests.count == 1)
        #expect(host.previewText == qw32Hint)  // 「嗯」 cleans to "": not preview text yet
        time.advance(0.8)
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")
        time.advance(0.8)
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(q.transcribeRequests.count == 3)
        #expect(host.previewText == "")  // the hint does not come back
        #expect(host.inserted.isEmpty)
        s.handle(.escape)
    }

    @Test("QW32: release while the helper holds ready shows recognizing and inserts only the final text; Esc hides the bar")
    @MainActor func qw32HintEndsWithTheRecording() async throws {
        let q = try QFixture()
        let (s, _, host) = try await startLoading(q, holdReady: true, then: [
            ["op": "text", "text": "暫定一"], ["op": "text", "text": "定稿"],
        ])
        defer { q.release("ready") }
        #expect(await waitFor(120) { q.held("ready") })
        #expect(await barTexts(s, host, for: 120) { $0 == qw32Hint }.last == qw32Hint)
        s.handle(.triggerUp)
        #expect(host.bar == .recognizing)
        q.release("ready")
        await s.settlePreview()
        await s.settle()
        #expect(host.inserted == ["定稿"])
        #expect(host.bar == .hidden)

        let q2 = try QFixture()
        let engine = QBox(VoiceEngine.qwen3ASR)
        let (s2, _, host2) = try await startLoading(q2, holdReady: true, then: [["op": "text", "text": "暫定一"]],
                                                    engine: engine)
        defer { q2.release("ready") }
        #expect(await waitFor(120) { q2.held("ready") })
        #expect(await barTexts(s2, host2, for: 120) { $0 == qw32Hint }.last == qw32Hint)
        // The router answers for the selected engine only: with SenseVoice selected, no hint.
        engine.set(.senseVoice)
        s2.updateLevels([0.5])
        #expect(host2.previewText == "")
        engine.set(.qwen3ASR)
        s2.updateLevels([0.5])
        #expect(host2.previewText == qw32Hint)
        s2.handle(.escape)
        #expect(host2.bar == .hidden)
        q2.release("ready")
        await s2.settlePreview()
        s2.updateLevels([0.5])  // not recording: ignored
        #expect(host2.bar == .hidden)
        #expect(host2.inserted.isEmpty)
    }

    @Test("QW32: a helper that answers load with an error after a delay clears the hint")
    @MainActor func qw32HintClearsOnLaunchFailure() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "error", "code": Int(VoiceHelperErrorCode.loadFailed.rawValue), "hold": "load"]]])
        defer { q.release("load") }
        let r = router(qwen: q.qwen(timeout: qw32HelperTimeout))
        let (s, time, host, _) = session(r, shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        #expect(await waitFor(120) { q.held("load") })
        #expect(await barTexts(s, host, for: 120) { $0 == qw32Hint }.last == qw32Hint)
        q.release("load")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "")
        #expect(host.inserted.isEmpty)
        s.handle(.escape)
    }

    @Test("QW32: once this recording has preview text, a later helper start keeps that text instead of the hint")
    @MainActor func qw32TextBeatsHint() async throws {
        let q = try QFixture()
        try q.setPlan([[["op": "ready"], ["op": "text", "text": "暫定一"]],
                       [["op": "ready", "hold": "ready2"], ["op": "text", "text": "暫定二"]]])
        defer { q.release("ready2") }
        let rec = q.qwen(timeout: qw32HelperTimeout)
        let (s, time, host, _) = session(router(qwen: rec), shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.8)
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")
        await rec.unloadAndWait()  // the next preview launches the second plan: a delayed ready
        time.advance(0.8)
        let relaunching = await waitFor(120) { q.held("ready2") }
        #expect(relaunching)
        #expect(rec.isStartingHelper)  // positive control: the helper really is starting now
        #expect(await barTexts(s, host, for: 0.3).allSatisfy { $0 == "暫定一" })
        q.release("ready2")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定二")
        s.handle(.escape)
    }

    @Test("QW32: SenseVoice with the same delayed ready never shows the hint (and still previews); Breeze never shows it")
    @MainActor func qw32NotForSenseVoiceOrBreeze() async throws {
        let q = try QFixture(version: 1)
        try q.setPlan([[["op": "ready", "hold": "ready"], ["op": "text", "text": "暫定一"]]])
        defer { q.release("ready") }
        let r = router(qwen: nil, senseVoice: q.senseVoice(timeout: qw32HelperTimeout), engine: QBox(.senseVoice))
        let (s, time, host, _) = session(r, shortSpeech)
        s.handle(.triggerDown)
        time.advance(0.3)
        s.updateLevels([0.5])
        time.advance(0.4)  // 0.7: the first SenseVoice tick (I = 0.4 s) launches TaipoVoiceHelper
        #expect(await waitFor(120) { q.held("ready") })
        let during = await barTexts(s, host, for: 0.5)
        #expect(q.transcribeRequests.isEmpty)  // the samples above were all inside the launch window
        #expect(during.allSatisfy { $0 == "" })
        q.release("ready")
        await s.settlePreview()
        s.updateLevels([0.5])
        #expect(host.previewText == "暫定一")  // positive control: SenseVoice previews still show
        s.handle(.escape)

        let breeze = router(qwen: nil, engine: QBox(.breeze))
        let (b, bTime, bHost, _) = session(breeze, shortSpeech)
        b.handle(.triggerDown)
        bTime.advance(0.3)
        bTime.advance(1.6)
        await b.settlePreview()
        #expect(await barTexts(b, bHost, for: 0.1).allSatisfy { $0 == "" })
        b.handle(.escape)
    }
}
