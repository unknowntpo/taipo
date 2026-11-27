import Darwin
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 033 Stage 1: SenseVoiceRecognizer with the helper backend, driving real processes of the
// test-only fake helper (taipo-voice-helper-fake). The fake only turns samples into text (C8), so
// no model is needed and CI can run every case. Every test has a real-time limit.

// MARK: - Harness

private final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

/// Manual idle timer (same contract as SenseVoiceRecognizer.IdleScheduler).
private final class ManualIdleScheduler: @unchecked Sendable {
    private struct Entry { let id: Int; let due: Double; var cancelled: Bool; let work: @Sendable () -> Void }
    private let lock = NSLock()
    private var now = 0.0
    private var nextID = 0
    private var entries: [Entry] = []

    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [weak self] delay, work in
            guard let self else { return {} }
            let id = self.lock.withLock { () -> Int in
                self.nextID += 1
                self.entries.append(Entry(id: self.nextID, due: self.now + delay, cancelled: false, work: work))
                return self.nextID
            }
            return { [weak self] in
                self?.lock.withLock {
                    if let i = self?.entries.firstIndex(where: { $0.id == id }) { self?.entries[i].cancelled = true }
                }
            }
        }
    }

    func advance(by seconds: Double) {
        let end = lock.withLock { now + seconds }
        while true {
            let work: (@Sendable () -> Void)? = lock.withLock {
                entries.removeAll { $0.cancelled }
                guard let i = entries.indices.filter({ entries[$0].due <= end + 1e-9 }).min(by: { entries[$0].due < entries[$1].due }) else {
                    now = end
                    return nil
                }
                let e = entries.remove(at: i)
                now = e.due
                return e.work
            }
            guard let work else { break }
            work()
        }
    }
}

private final class SpyBreeze: ManagedSpeechRecognizer, @unchecked Sendable {
    private let lock = NSLock()
    private var loads = 0
    private var transcribes = 0
    private var loaded = false
    let events: Lines
    var helperAlive: @Sendable () -> Bool = { false }
    init(events: Lines = Lines()) { self.events = events }
    var isLoaded: Bool { lock.withLock { loaded } }
    var loadCalls: Int { lock.withLock { loads } }
    var transcribeCalls: Int { lock.withLock { transcribes } }
    func load() async throws {
        events.append("breeze.load(helperAlive=\(helperAlive()))")
        lock.withLock { loads += 1; loaded = true }
    }
    func unload() { lock.withLock { loaded = false } }
    func unloadAndWait() async { unload() }
    func transcribe(_ samples: [Float]) async throws -> String {
        events.append("breeze.transcribe")
        lock.withLock { transcribes += 1; loaded = true }
        return "breeze result"
    }
}

private final class PlainBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    let text: String
    init(_ text: String) { self.text = text }
    func transcribe(samples: [Float]) throws -> String { text }
    func unload() {}
}

/// A temp directory with the fake helper's record and plan files and three dummy model files
/// (so the IME-side pre-check passes; the fake never opens them).
private final class FakeHelperFixture: @unchecked Sendable {
    let dir: URL
    let record: URL
    let plan: URL
    let library: URL
    let model: URL
    let tokens: URL
    let logs = Lines()
    let idle = ManualIdleScheduler()

    static var fakeURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper-fake")
    }

    static var realURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper")
    }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-033-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        record = dir.appendingPathComponent("record.txt")
        plan = dir.appendingPathComponent("plan.json")
        library = dir.appendingPathComponent("libsherpa-onnx-c-api.dylib")
        model = dir.appendingPathComponent("model.int8.onnx")
        tokens = dir.appendingPathComponent("tokens.txt")
        for url in [library, model, tokens] { try Data([1]).write(to: url) }
        try setPlan([])
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// One step list per launch; steps are `["op": ..., "ms": ..., ...]`.
    func setPlan(_ plan: [[[String: Any]]]) throws {
        try JSONSerialization.data(withJSONObject: plan).write(to: self.plan)
    }

    func configuration(executable: URL? = nil, timeout: TimeInterval = 10, environment: [String: String] = [:],
                       now: @escaping @Sendable () -> UInt64 = { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }) -> VoiceHelperConfiguration {
        VoiceHelperConfiguration(
            executableURL: executable ?? Self.fakeURL,
            timeout: timeout,
            extraEnvironment: ["TAIPO_FAKE_HELPER_RECORD": record.path, "TAIPO_FAKE_HELPER_PLAN": plan.path]
                .merging(environment) { $1 },
            now: now
        )
    }

    func recognizer(_ configuration: VoiceHelperConfiguration? = nil,
                    script: VoiceOutputScript = .simplifiedCN,
                    converter: @escaping @Sendable () throws -> OpenCCConverter = { .empty }) -> SenseVoiceRecognizer {
        let logs = self.logs
        return SenseVoiceRecognizer(
            libraryURL: library, modelURL: model, tokensURL: tokens,
            outputScriptProvider: { script },
            converterProvider: converter,
            makeBackend: SenseVoiceRecognizer.helperBackendFactory(configuration ?? self.configuration(),
                                                                   onLog: { logs.append($0) }),
            scheduleIdle: idle.scheduler,
            onLog: { logs.append($0) }
        )
    }

    var recordLines: [String] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    var launchedPids: [pid_t] {
        recordLines.compactMap { $0.hasPrefix("launch ") ? pid_t($0.dropFirst(7)) : nil }
    }

    var requests: [String] { recordLines.filter { $0.hasPrefix("req ") } }

    /// Launched helpers that still exist (a reaped helper gives ESRCH; a zombie would not).
    var liveHelpers: [pid_t] { launchedPids.filter { kill($0, 0) == 0 } }

    func exitLogs(_ reason: String) -> [String] {
        logs.all.filter { $0.contains("event=helper_exit reason=\(reason) ") }
    }
}

private func exists(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

private func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private let samples8k = [Float](repeating: 0.1, count: 8_000)

private func previewText(_ router: VoiceRecognizerRouter) async throws -> String? {
    if case let .text(text) = try await router.preview(samples8k) { return text }
    return nil
}

// Session fixtures (Spec 012 VoiceSession with fake time).

@MainActor
private final class FakeTime {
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

private final class StubRecorder: VoiceRecorder {
    var samples: [Float] = [Float](repeating: 0.1, count: 8_000)
    func start() throws {}
    func stop() -> [Float] { samples }
    func cancel() {}
    func snapshot(maxSamples: Int) -> [Float] { Array(samples.suffix(maxSamples)) }
}

@MainActor
private final class StubHost: VoiceHost {
    private(set) var inserted: [String] = []
    private(set) var bar: VoiceBar = .hidden
    var showsError: Bool { if case .error = bar { return true }; return false }
    var previewText: String? { if case let .listening(_, text) = bar { return text }; return nil }
    func commitComposition() {}
    func showVoiceBar(_ bar: VoiceBar) { self.bar = bar }
    func insertVoiceText(_ text: String) { inserted.append(text) }
}

@MainActor
private func makeSession(_ router: VoiceRecognizerRouter) -> (VoiceSession, FakeTime, StubHost) {
    let time = FakeTime()
    let host = StubHost()
    let session = VoiceSession(recorder: StubRecorder(), recognizer: router, isAvailable: { true },
                               schedule: { time.schedule($0, $1) }, now: { time.now })
    session.host = host
    return (session, time, host)
}

/// Hold right Shift past the minimum hold, release, and wait for the final.
@MainActor
private func speak(_ session: VoiceSession, _ time: FakeTime) async {
    session.handle(.triggerDown)
    time.advance(0.35)
    session.handle(.triggerUp)
    await session.settle()
}

private func makeRouter(_ sv: SenseVoiceRecognizer, breeze: SpyBreeze = SpyBreeze(),
                        engine: @escaping @Sendable () -> VoiceEngine = { .senseVoice },
                        enabled: @escaping @Sendable () -> Bool = { true }) -> VoiceRecognizerRouter {
    VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: engine, isVoiceEnabled: enabled,
                          isBreezeInstalled: { true })
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    var get: T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
}

// MARK: - Tests

@Suite("Spec 033 helper process", .serialized, .timeLimit(.minutes(2)))
struct VoiceHelperProcessTests {
    @Test("C1: no helper launches before the first SenseVoice request, and none for Breeze recording, final or refresh (positive control: SenseVoice launches one)")
    func c1NoLaunchUntilNeeded() async throws {
        let fx = try FakeHelperFixture()
        let engine = Box<VoiceEngine>(.senseVoice)
        let breeze = SpyBreeze()
        let sv = fx.recognizer()
        let router = makeRouter(sv, breeze: breeze, engine: { engine.get })
        await router.refresh()
        #expect(fx.launchedPids.isEmpty)

        engine.set(.breeze)
        await router.refresh()
        #expect(try await router.preview(samples8k) == .inactive)
        #expect(try await router.transcribe(samples8k) == "breeze result")
        await router.refresh()
        #expect(fx.launchedPids.isEmpty)
        #expect(breeze.transcribeCalls == 1)

        engine.set(.senseVoice)
        #expect(try await router.transcribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 1)
    }

    @Test("C2: the first request (preview or final) launches one helper, sends transcribe only after ready, and a second request reuses the same pid")
    func c2LaunchOnceAndReuse() async throws {
        for firstIsPreview in [true, false] {
            let fx = try FakeHelperFixture()
            // `ready` comes 300 ms late; a transcribe sent before it would be seen as "overlap".
            try fx.setPlan([[["op": "ready", "ms": 300]]])
            let router = makeRouter(fx.recognizer())
            let first = firstIsPreview ? try await previewText(router) : try await router.transcribe(samples8k)
            #expect(first == "samples=8000")
            #expect(fx.launchedPids.count == 1)
            #expect(fx.liveHelpers.count == 1)
            #expect(fx.requests.map { $0.split(separator: " ")[1] } == ["load", "transcribe"])
            #expect(!fx.recordLines.contains("overlap"))

            let second = firstIsPreview ? try await router.transcribe(samples8k) : try await previewText(router)
            #expect(second == "samples=8000")
            #expect(fx.launchedPids.count == 1)
            #expect(fx.liveHelpers == fx.launchedPids)
            #expect(fx.requests.count == 3)
            #expect(fx.logs.all.filter { $0.contains("event=helper_launch") }.count == 1)
        }
    }

    @Test("C3: the helper lives until 120 s idle, is SIGKILLed and reaped at 120 s, and relaunches; master switch off and flag off also reap at once")
    func c3IdleAndSwitchReap() async throws {
        let fx = try FakeHelperFixture()
        let enabled = Box(true)
        let engine = Box<VoiceEngine>(.senseVoice)
        let router = makeRouter(fx.recognizer(), engine: { engine.get }, enabled: { enabled.get })
        _ = try await router.transcribe(samples8k)
        let first = try #require(fx.launchedPids.first)

        fx.idle.advance(by: 119.999)
        #expect(exists(first))
        fx.idle.advance(by: 0.001)
        #expect(!exists(first))  // ESRCH: killed and already reaped
        #expect(fx.exitLogs("idle").count == 1)
        #expect(fx.exitLogs("idle").first?.contains("status=signal:9") == true)

        #expect(try await router.transcribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 2)
        let second = fx.launchedPids[1]
        #expect(exists(second))

        enabled.set(false)
        await router.refresh()  // master switch off
        #expect(!exists(second))
        #expect(fx.exitLogs("unload").count == 1)

        enabled.set(true)
        _ = try await router.transcribe(samples8k)
        let third = fx.launchedPids[2]
        engine.set(.breeze)  // experimental flag off selects Breeze
        await router.refresh()
        #expect(!exists(third))
        #expect(fx.exitLogs("unload").count == 2)
        #expect(fx.liveHelpers.isEmpty)
    }

    @Test("C4: switching SenseVoice to Breeze reaps the helper before Breeze starts loading; unloadAndWait returns after waitpid")
    func c4ReapBeforeBreezeLoad() async throws {
        let fx = try FakeHelperFixture()
        let events = Lines()
        let breeze = SpyBreeze(events: events)
        let engine = Box<VoiceEngine>(.senseVoice)
        let sv = fx.recognizer()
        let router = makeRouter(sv, breeze: breeze, engine: { engine.get })
        _ = try await router.transcribe(samples8k)
        let pid = try #require(fx.launchedPids.first)
        breeze.helperAlive = { exists(pid) }

        engine.set(.breeze)
        await router.refresh()
        #expect(events.all == ["breeze.load(helperAlive=false)"])
        #expect(fx.exitLogs("unload").count == 1)

        // Direct form: after unloadAndWait returns the pid is gone (a zombie would still exist).
        engine.set(.senseVoice)
        _ = try await router.transcribe(samples8k)
        let next = fx.launchedPids[1]
        #expect(exists(next))
        await sv.unloadAndWait()
        #expect(!exists(next))
    }

    @Test("C5: preview and final share one helper; a busy gate skips the preview without sending it; the helper never sees two requests in flight")
    func c5SharedHelperAndGate() async throws {
        let fx = try FakeHelperFixture()
        // load, preview, then a slow final (800 ms) that holds the router gate.
        try fx.setPlan([[["op": "ready"], ["op": "echo"], ["op": "echo", "ms": 800]]])
        let router = makeRouter(fx.recognizer())
        #expect(try await router.preview(samples8k) == .text("samples=8000"))
        let final = Task { try await router.transcribe(samples8k) }
        #expect(await waitUntil(5) { fx.requests.count == 3 })
        #expect(try await router.preview(samples8k) == .skipped)
        #expect(try await final.value == "samples=8000")
        #expect(fx.requests.count == 3)  // the skipped preview never reached the helper
        #expect(fx.launchedPids.count == 1)
        #expect(!fx.recordLines.contains("overlap"))
    }

    @Test("C7: the same raw text through the helper and through the in-process backend gives the same output in traditionalTW and simplifiedCN; conversion happens in the IME")
    func c7SameOutputBothBackends() async throws {
        let raw = "今天天气很好，我们用软件 OK"
        let converter = try OpenCCConverter.loadBundled()
        for script in [VoiceOutputScript.traditionalTW, .simplifiedCN] {
            let fx = try FakeHelperFixture()
            try fx.setPlan([[["op": "ready"], ["op": "text", "text": raw]]])
            let viaHelper = try await fx.recognizer(script: script, converter: { converter }).transcribe(samples8k)
            let inProcess = SenseVoiceRecognizer(
                libraryURL: fx.library, modelURL: fx.model, tokensURL: fx.tokens,
                outputScriptProvider: { script }, converterProvider: { converter },
                makeBackend: { _, _, _ in PlainBackend(raw) }
            )
            let viaProcess = try await inProcess.transcribe(samples8k)
            #expect(viaHelper == viaProcess)
            if script == .traditionalTW {
                #expect(viaHelper == SenseVoiceCasing.lowercaseASCII(converter.convert(raw, script: .traditionalTW)))
                #expect(viaHelper != SenseVoiceCasing.lowercaseASCII(raw))  // the helper returned Simplified; the IME converted it
            } else {
                #expect(viaHelper == SenseVoiceCasing.lowercaseASCII(raw))
            }
        }
    }

    @Test("C9: a helper crash in recognition (exit 255, SIGKILL) shows an error for 2 s, inserts nothing, never uses Breeze, and the next final relaunches and inserts")
    @MainActor func c9CrashFailsClosedAndRecovers() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([
            [["op": "ready"], ["op": "exit", "code": 255]],
            [["op": "ready"], ["op": "sigkill"]],
        ])
        let breeze = SpyBreeze()
        let (session, time, host) = makeSession(makeRouter(fx.recognizer(), breeze: breeze))
        for expected in ["exit:255", "signal:9"] {
            await speak(session, time)
            #expect(host.inserted.isEmpty)
            #expect(host.showsError)
            #expect(fx.exitLogs("crash").last?.contains("status=\(expected)") == true)
            #expect(fx.liveHelpers.isEmpty)
            time.advance(2.1)
            #expect(host.bar == .hidden)
        }
        await speak(session, time)
        #expect(host.inserted == [FillerFilter.clean("samples=8000")])
        #expect(fx.launchedPids.count == 3)
        #expect(breeze.loadCalls == 0)
        #expect(breeze.transcribeCalls == 0)
    }

    @Test("C10: a missing or non-executable helper fails with a readable error without a home path, logs launch_failed, never uses Breeze; later previews launch nothing; once restored the next final works and previews resume")
    func c10LaunchFailure() async throws {
        let fx = try FakeHelperFixture()
        let path = fx.dir.appendingPathComponent("TaipoVoiceHelper")
        let breeze = SpyBreeze()
        let router = makeRouter(fx.recognizer(fx.configuration(executable: path)), breeze: breeze)

        for (setup, errnoText) in [({}, "errno:2"), ({ try? Data([0x23, 0x21]).write(to: path) }, "errno:13")] as [(() -> Void, String)] {
            setup()
            do {
                _ = try await router.transcribe(samples8k)
                Issue.record("expected a launch failure")
            } catch {
                let message = error.localizedDescription
                #expect(error is SenseVoiceFailure)
                #expect(message.contains("TaipoVoiceHelper"))
                #expect(!message.contains("/Users/"))
                #expect(!message.contains(fx.dir.path))
            }
            #expect(fx.exitLogs("launch_failed").last?.contains("status=\(errnoText)") == true)
        }
        #expect(breeze.transcribeCalls == 0)

        // Behavior 6 (2026-11-24): previews after a launch failure never try to launch (no 0.4 s loop).
        for _ in 0 ..< 5 { _ = try? await router.preview(samples8k) }
        #expect(fx.exitLogs("launch_failed").count == 2)

        try FileManager.default.removeItem(at: path)
        try FileManager.default.copyItem(at: FakeHelperFixture.fakeURL, to: path)
        await #expect(throws: SenseVoiceFailure.self) { _ = try await router.preview(samples8k) }
        #expect(fx.launchedPids.isEmpty)
        // Only a final relaunches; previews then resume on that helper.
        #expect(try await router.transcribe(samples8k) == "samples=8000")
        #expect(try await router.preview(samples8k) == .text("samples=8000"))
        #expect(fx.launchedPids.count == 1)
    }

    @Test("C11: a helper `error` for missing runtime, missing model or load failure maps to the Spec 030 SenseVoiceFailure and reaps the helper; later previews launch nothing; the next final relaunches")
    func c11HelperLoadErrors() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "error", "code": 1]], [["op": "error", "code": 2]], [["op": "error", "code": 3]]])
        let sv = fx.recognizer()
        let expected: [SenseVoiceFailure] = [
            .missingRuntime(fx.library.path),
            .missingModelFiles([fx.model.path, fx.tokens.path]),
            .loadFailed("語音子程序無法載入模型"),
        ]
        for (i, failure) in expected.enumerated() {
            await #expect(throws: failure) { _ = try await sv.transcribe(samples8k) }
            #expect(failure.errorDescription?.isEmpty == false)
            #expect(fx.launchedPids.count == i + 1)
            #expect(fx.liveHelpers.isEmpty)
            #expect(fx.exitLogs("launch_failed").count == i + 1)
        }
        // Behavior 6 (2026-11-24): no preview relaunch after a load error (no 0.4 s loop).
        for _ in 0 ..< 5 {
            await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.previewTranscribe(samples8k) }
        }
        #expect(fx.launchedPids.count == 3)
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(try await sv.previewTranscribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 4)

        // A transcribe `error` is an answer, not an exit: the helper stays and serves the next request.
        let tx = try FakeHelperFixture()
        try tx.setPlan([[["op": "ready"], ["op": "error", "code": 4]]])
        let tsv = tx.recognizer()
        await #expect(throws: SenseVoiceFailure.transcriptionFailed("語音子程序辨識失敗")) {
            _ = try await tsv.transcribe(samples8k)
        }
        #expect(tx.liveHelpers.count == 1)
        #expect(tx.logs.all.filter { $0.contains("event=helper_exit") }.isEmpty)
        #expect(try await tsv.previewTranscribe(samples8k) == "samples=8000")
        #expect(tx.launchedPids.count == 1)
    }

    @Test("C12: a reply before T succeeds; no reply, a helper that stops reading, or no ready is killed and reaped at T; the queue unblocks")
    func c12Timeouts() async throws {
        let t = 1.0
        func elapsed(_ body: () async throws -> Void) async -> (Double, Error?) {
            let start = Date()
            do { try await body(); return (Date().timeIntervalSince(start), nil) } catch { return (Date().timeIntervalSince(start), error) }
        }
        // Request timeout.
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "echo", "ms": 300], ["op": "hang"]],
                        [["op": "ready"], ["op": "stall"]]])
        let sv = fx.recognizer(fx.configuration(timeout: t))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        let first = fx.launchedPids[0]
        #expect(exists(first))

        let (hangTime, hangError) = await elapsed { _ = try await sv.transcribe(samples8k) }
        #expect(hangError as? SenseVoiceFailure == .transcriptionFailed("語音子程序逾時"))
        #expect(hangTime >= t && hangTime < t + 3)
        #expect(!exists(first))
        #expect(fx.exitLogs("timeout").count == 1)

        // The helper never reads the 3.84 MB payload: the write itself ends at T.
        let big = [Float](repeating: 0.2, count: 960_000)
        let (stallTime, stallError) = await elapsed { _ = try await sv.transcribe(big) }
        #expect(stallError as? SenseVoiceFailure == .transcriptionFailed("語音子程序逾時"))
        #expect(stallTime >= t && stallTime < t + 3)
        #expect(fx.recordLines.contains { $0.hasSuffix("stalled") })
        #expect(fx.liveHelpers.isEmpty)
        // The serial queue is free again: a final (launch 3, default plan) succeeds.
        #expect(try await sv.transcribe(samples8k) == "samples=8000")

        // Launch timeout.
        let lx = try FakeHelperFixture()
        try lx.setPlan([[["op": "ready", "ms": 300]], [["op": "hang"]]])
        let lsv = lx.recognizer(lx.configuration(timeout: t))
        #expect(try await lsv.transcribe(samples8k) == "samples=8000")
        await lsv.unloadAndWait()
        let (launchTime, launchError) = await elapsed { _ = try await lsv.transcribe(samples8k) }
        #expect(launchError as? SenseVoiceFailure == .loadFailed("語音子程序逾時"))
        #expect(launchTime >= t && launchTime < t + 3)
        #expect(lx.liveHelpers.isEmpty)
        #expect(lx.exitLogs("timeout").count == 1)
    }

    @Test("C12: cold start and recognition share one budget T: time used by the launch is taken from the request (injectable clock); a warm request gets a full T")
    func c12OneBudgetForColdStartAndRequest() async throws {
        // Real time plus an offset the test moves forward the moment the helper reports ready.
        final class Clock: @unchecked Sendable {
            let lock = NSLock()
            var offset: UInt64 = 0
            var jumpOnLaunch: UInt64 = 0
            func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + lock.withLock { offset } }
            func launched() { lock.withLock { offset += jumpOnLaunch } }
        }
        for (jump, succeeds) in [(1.8, false), (1.0, true)] {
            let fx = try FakeHelperFixture()
            // Recognition takes 500 ms; T = 2 s.
            try fx.setPlan([[["op": "ready"], ["op": "echo", "ms": 500], ["op": "echo", "ms": 500]]])
            let clock = Clock()
            clock.jumpOnLaunch = UInt64(jump * 1e9)
            let logs = fx.logs
            let sv = SenseVoiceRecognizer(
                libraryURL: fx.library, modelURL: fx.model, tokensURL: fx.tokens,
                outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
                makeBackend: SenseVoiceRecognizer.helperBackendFactory(
                    fx.configuration(timeout: 2, now: { clock.now() }),
                    onLog: { line in
                        logs.append(line)
                        if line.contains("event=helper_launch") { clock.launched() }
                    }),
                scheduleIdle: fx.idle.scheduler
            )
            if succeeds {
                // 1.0 s of the budget used by the launch: 1.0 s left > 0.5 s recognition.
                #expect(try await sv.transcribe(samples8k) == "samples=8000")
                // Warm: the next request has a full T of its own.
                clock.lock.withLock { clock.offset += UInt64(1.8e9) }
                #expect(try await sv.transcribe(samples8k) == "samples=8000")
            } else {
                // 1.8 s used by the launch: 0.2 s left < 0.5 s recognition.
                await #expect(throws: SenseVoiceFailure.transcriptionFailed("語音子程序逾時")) {
                    _ = try await sv.transcribe(samples8k)
                }
                #expect(fx.exitLogs("timeout").count == 1)
                #expect(fx.liveHelpers.isEmpty)
            }
        }
    }

    @Test("C13: bad magic, bad version, over-long length, wrong request id or invalid UTF-8 returns no partial text, reaps the helper, and the next final succeeds")
    func c13ProtocolErrors() async throws {
        let ops = ["badMagic", "badVersion", "overLength", "wrongID", "badUTF8"]
        let fx = try FakeHelperFixture()
        try fx.setPlan(ops.map { op -> [[String: Any]] in [["op": "ready"], ["op": op]] })
        let sv = fx.recognizer()
        for (i, op) in ops.enumerated() {
            do {
                let text = try await sv.transcribe(samples8k)
                Issue.record("\(op): expected a protocol error, got text of \(text.count) chars")
            } catch {
                #expect(error as? SenseVoiceFailure == .transcriptionFailed("語音子程序協定錯誤"), "\(op)")
            }
            #expect(fx.launchedPids.count == i + 1)
            #expect(fx.liveHelpers.isEmpty, "\(op)")
            #expect(fx.exitLogs("protocol").count == i + 1)
        }
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
    }

    @Test("C6: 1,920,001 samples fail before any byte reaches the helper; a 65,536-byte text is accepted and 65,537 bytes is a protocol error")
    func c6CapsThroughProcess() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "textBytes", "bytes": 65_536], ["op": "textBytes", "bytes": 65_537]]])
        let sv = fx.recognizer()
        #expect(try await sv.transcribe(samples8k).utf8.count == 65_536)
        let before = fx.requests.count
        await #expect(throws: SenseVoiceFailure.self) {
            _ = try await sv.transcribe([Float](repeating: 0, count: VoiceHelperFrame.maxSamples + 1))
        }
        #expect(fx.requests.count == before)
        #expect(fx.liveHelpers.count == 1)  // the helper stays
        await #expect(throws: SenseVoiceFailure.transcriptionFailed("語音子程序協定錯誤")) {
            _ = try await sv.transcribe(samples8k)
        }
        #expect(fx.exitLogs("protocol").count == 1)
    }

    @Test("C14: when the helper's parent is killed with -9 while the helper is idle or decoding, the helper is gone within 1 s (positive control: it lives while the parent lives)")
    func c14NoOrphans() async throws {
        for mode in ["idle", "decoding"] {
            let fx = try FakeHelperFixture()
            try fx.setPlan([[["op": "ready"], ["op": "echo", "ms": 30_000]]])
            let parent = try VoiceHelperSpawn.spawn(
                executablePath: FakeHelperFixture.fakeURL.path, arguments: ["--intermediate", mode],
                environment: VoiceHelperSpawn.environment(adding: fx.configuration().extraEnvironment)
            )
            defer { close(parent.requestFD); close(parent.responseFD) }
            // The intermediate prints the helper pid once the helper is loaded (and decoding).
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
            #expect(fx.launchedPids == [helper])

            try await Task.sleep(for: .milliseconds(1_500))
            #expect(exists(helper), "\(mode): positive control, parent alive")

            kill(parent.pid, SIGKILL)
            var status: Int32 = 0
            _ = waitpid(parent.pid, &status, 0)
            let start = Date()
            let gone = await waitUntil(1.0) { !exists(helper) }
            let ms = Date().timeIntervalSince(start) * 1000
            #expect(gone, "\(mode): helper still exists \(Int(ms)) ms after the parent died")
            if !gone { kill(helper, SIGKILL) }
        }
    }

    @Test("C15: after an abnormal exit, previews in the same recording launch nothing and keep the last preview text; the final relaunches and previews resume (positive control: after an idle end a preview launches)")
    @MainActor func c15PreviewDoesNotRelaunch() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "text", "text": "第一句"], ["op": "exit", "code": 255]]])
        let sv = fx.recognizer()
        let (session, time, host) = makeSession(makeRouter(sv))
        session.handle(.triggerDown)
        time.advance(0.3)  // recording starts
        session.updateLevels([0.5])
        time.advance(0.4)  // preview 1
        await session.settlePreview()
        #expect(host.previewText == "第一句")
        time.advance(0.4)  // preview 2: the helper exits 255
        await session.settlePreview()
        #expect(fx.exitLogs("crash").count == 1)
        #expect(host.previewText == "第一句")
        #expect(!host.showsError)
        for _ in 0 ..< 3 {  // previews 3–5: blocked, no launch
            time.advance(0.4)
            await session.settlePreview()
        }
        #expect(fx.launchedPids.count == 1)
        #expect(host.previewText == "第一句")
        #expect(!host.showsError)

        session.handle(.triggerUp)
        await session.settle()
        #expect(host.inserted == [FillerFilter.clean("samples=8000")])
        #expect(fx.launchedPids.count == 2)

        // Previews resume on the relaunched helper.
        session.handle(.triggerDown)
        time.advance(0.3)
        session.updateLevels([0.5])
        time.advance(0.4)
        await session.settlePreview()
        #expect(host.previewText == FillerFilter.clean("samples=8000"))
        #expect(fx.launchedPids.count == 2)
        session.handle(.triggerUp)
        await session.settle()

        // Positive control: a normal idle end does not block the next preview.
        fx.idle.advance(by: 120)
        #expect(fx.liveHelpers.isEmpty)
        session.handle(.triggerDown)
        time.advance(0.3)
        session.updateLevels([0.5])
        time.advance(0.4)
        await session.settlePreview()
        #expect(fx.launchedPids.count == 3)
        #expect(host.previewText == FillerFilter.clean("samples=8000"))
        session.handle(.triggerUp)
        await session.settle()
    }

    @Test("C16: a helper killed between requests gives EPIPE on the next write; the test process survives SIGPIPE at its default action; the final after relaunches")
    func c16ExternalKillBetweenRequests() async throws {
        var action = sigaction()
        sigaction(SIGPIPE, nil, &action)
        let handler = unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
        // SIG_DFL is 0. With SIGPIPE ignored this test could not catch a missing F_SETNOSIGPIPE.
        #expect(handler == 0, "SIGPIPE is not at its default action in the test process")

        let fx = try FakeHelperFixture()
        let sv = fx.recognizer()
        _ = try await sv.transcribe(samples8k)
        let pid = try #require(fx.launchedPids.first)
        kill(pid, SIGKILL)
        try await Task.sleep(for: .milliseconds(200))
        await #expect(throws: SenseVoiceFailure.transcriptionFailed("語音子程序異常結束")) {
            _ = try await sv.transcribe(samples8k)
        }
        #expect(fx.exitLogs("crash").first?.contains("status=signal:9") == true)
        #expect(!exists(pid))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 2)
    }

    @Test("C16: the parent's request pipe end has F_SETNOSIGPIPE and both parent ends are close-on-exec")
    func c16PipeFlags() throws {
        let fx = try FakeHelperFixture()
        let spawned = try VoiceHelperSpawn.spawn(executablePath: FakeHelperFixture.fakeURL.path,
                                                 environment: VoiceHelperSpawn.environment(adding: fx.configuration().extraEnvironment))
        let process = VoiceHelperProcess(spawned)
        #expect(fcntl(spawned.requestFD, F_GETNOSIGPIPE) == 1)
        #expect(fcntl(spawned.requestFD, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(spawned.responseFD, F_GETFD) & FD_CLOEXEC != 0)
        // Positive control: a fresh pipe has neither flag.
        var plain: [Int32] = [-1, -1]
        #expect(pipe(&plain) == 0)
        #expect(fcntl(plain[1], F_GETNOSIGPIPE) == 0)
        #expect(fcntl(plain[1], F_GETFD) & FD_CLOEXEC == 0)
        close(plain[0]); close(plain[1])
        process.terminate()
        #expect(!exists(spawned.pid))
    }

    @Test("C23: helper_launch and helper_exit lines carry only the Behavior 11 fields, never text, audio or a home path (positive control: VoiceReport.text is the final text)")
    @MainActor func c23LifecycleLogFields() async throws {
        let fx = try FakeHelperFixture()
        let secret = "機密句子 secret"
        try fx.setPlan([[["op": "ready"], ["op": "text", "text": secret], ["op": "exit", "code": 255]]])
        let sv = fx.recognizer()
        let (session, time, host) = makeSession(makeRouter(sv))
        var reports: [VoiceReport] = []
        session.onReport = { reports.append($0) }
        await speak(session, time)  // launch + text
        await speak(session, time)  // crash
        time.advance(2.1)
        await speak(session, time)  // relaunch + default text
        fx.idle.advance(by: 120)    // idle exit
        _ = try? await sv.transcribe([Float](repeating: 0, count: VoiceHelperFrame.maxSamples + 1))

        let helperLines = fx.logs.all.filter { $0.contains("event=helper_") }
        #expect(helperLines.count == 5)  // launch, crash, launch, idle exit, launch
        let launch = try NSRegularExpression(pattern: #"^voice backend=sensevoice-int8 event=helper_launch pid=\d+ ms=\d+\.\d$"#)
        let exit = try NSRegularExpression(pattern: #"^voice backend=sensevoice-int8 event=helper_exit reason=(idle|unload|crash|timeout|protocol|launch_failed)( pid=\d+)? status=(exit|signal|errno):\d+$"#)
        for line in helperLines {
            let range = NSRange(line.startIndex..., in: line)
            #expect(launch.firstMatch(in: line, range: range) != nil || exit.firstMatch(in: line, range: range) != nil, "\(line)")
        }
        for line in fx.logs.all {
            #expect(!line.contains("機密"), "\(line)")
            #expect(!line.contains("secret"), "\(line)")
            #expect(!line.contains("samples="), "\(line)")
            #expect(!line.contains("/Users/"), "\(line)")
            #expect(!line.contains(fx.dir.path), "\(line)")
        }
        #expect(reports.first?.text?.contains("機密") == true)
        #expect(host.inserted.first == reports.first?.text)
    }


    // MARK: Verifier follow-ups (2026-11-24)

    @Test("C12: an over-cap first request does not leave the cold-start deadline behind; a normal request after T succeeds on the same helper")
    func c12OverCapFirstRequestClearsColdStartDeadline() async throws {
        let fx = try FakeHelperFixture()
        let sv = fx.recognizer(fx.configuration(timeout: 1))
        await #expect(throws: SenseVoiceFailure.self) {
            _ = try await sv.transcribe([Float](repeating: 0, count: VoiceHelperFrame.maxSamples + 1))
        }
        #expect(fx.liveHelpers.count == 1)
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(fx.exitLogs("timeout").isEmpty)
        #expect(fx.launchedPids.count == 1)
    }

    @Test("C12: a helper `error` answer to the first request ends the cold-start budget; a normal request after T succeeds on the same helper")
    func c12HelperErrorClearsColdStartDeadline() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "error", "code": 4]]])
        let sv = fx.recognizer(fx.configuration(timeout: 1))
        await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.transcribe(samples8k) }
        #expect(fx.liveHelpers.count == 1)
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(fx.exitLogs("timeout").isEmpty)
        #expect(fx.launchedPids.count == 1)
    }

    @Test("C12: load() ends its own request, so a recognition more than T later gets a full budget")
    func c12LoadEndsColdStartRequest() async throws {
        let fx = try FakeHelperFixture()
        let sv = fx.recognizer(fx.configuration(timeout: 1))
        try await sv.load()
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(fx.exitLogs("timeout").isEmpty)
    }

    @Test("C23: the helper_exit launch_failed line carries no path at all (positive control: the line exists)")
    func c23LaunchFailedLineHasNoPath() async throws {
        let fx = try FakeHelperFixture()
        let missing = fx.dir.appendingPathComponent("TaipoVoiceHelper")
        let sv = fx.recognizer(fx.configuration(executable: missing))
        await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.transcribe(samples8k) }
        let lines = fx.exitLogs("launch_failed")
        #expect(lines.count == 1)
        for line in lines {
            #expect(!line.contains("/"), "\(line)")
            #expect(!line.contains("TaipoVoiceHelper"), "\(line)")
            #expect(line.hasSuffix("status=errno:2"), "\(line)")
        }
    }

    @Test("C23: inside the helper, fd 0–2 are /dev/null, the private protocol fds are close-on-exec, and no parent fd beyond 0–2 is inherited (positive control: the probe file is open in the test process)")
    func c23HelperFileDescriptorLayout() async throws {
        let fx = try FakeHelperFixture()
        // A file the test opens without close-on-exec; the helper must not inherit it.
        let probe = fx.dir.appendingPathComponent("probe.txt")
        try Data([1]).write(to: probe)
        let fd = open(probe.path, O_RDONLY)
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(fcntl(fd, F_GETFD) & FD_CLOEXEC == 0)
        var st = stat()
        #expect(fstat(fd, &st) == 0)
        try fx.setPlan([[["op": "ready"], ["op": "fdinfo"]]])
        let sv = fx.recognizer(fx.configuration(environment: ["TAIPO_FAKE_HELPER_PROBE_INO": String(st.st_ino)]))
        #expect(try await sv.transcribe(samples8k) == "null=111 cloexec=1 probe=closed")
    }

    @Test("C14: a kevent interrupted by a signal (EINTR) does not end the helper; it keeps serving requests")
    func c14KeventErrorIsNotParentExit() async throws {
        let fx = try FakeHelperFixture()
        let sv = fx.recognizer(fx.configuration(environment: ["TAIPO_FAKE_HELPER_SIGNAL_PROBE": "1"]))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        let pid = try #require(fx.launchedPids.first)
        for _ in 0 ..< 8 {
            kill(pid, SIGUSR1)
            try await Task.sleep(for: .milliseconds(60))
        }
        try await Task.sleep(for: .milliseconds(300))
        #expect(exists(pid))
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids == [pid])
        #expect(fx.exitLogs("crash").isEmpty)
    }

    @Test("C14: the helper exits with status 0 on request-pipe EOF while its parent lives")
    func c14HelperExitsOnEOF() async throws {
        let fx = try FakeHelperFixture()
        let spawned = try VoiceHelperSpawn.spawn(executablePath: FakeHelperFixture.fakeURL.path,
                                                 environment: VoiceHelperSpawn.environment(adding: fx.configuration().extraEnvironment))
        defer { close(spawned.responseFD) }
        #expect(await waitUntil(5) { fx.launchedPids == [spawned.pid] })
        close(spawned.requestFD)
        var status: Int32 = -1
        let reaped = await waitUntil(2) { waitpid(spawned.pid, &status, WNOHANG) == spawned.pid }
        if !reaped {
            kill(spawned.pid, SIGKILL)
            _ = waitpid(spawned.pid, &status, 0)
        }
        #expect(reaped)
        #expect(VoiceHelperProcess.describe(status: status) == "exit:0")
    }

    @Test("C3: 30 launch–reap cycles (normal unload, exit 255, bad magic) and 10 launch failures leave the test process's open fd count unchanged")
    func c3NoFileDescriptorLeak() async throws {
        func openFDs() -> Int { (0 ..< Int32(getdtablesize())).filter { fcntl($0, F_GETFD) != -1 }.count }
        let fx = try FakeHelperFixture()
        let sv = fx.recognizer()
        let missing = fx.recognizer(fx.configuration(executable: fx.dir.appendingPathComponent("TaipoVoiceHelper")))
        _ = try await sv.transcribe(samples8k)  // warm caches that open fds once
        await sv.unloadAndWait()
        _ = try? await missing.transcribe(samples8k)
        try fx.setPlan([[]] + (0 ..< 10).flatMap { _ in
            [[["op": "ready"]], [["op": "ready"], ["op": "exit", "code": 255]], [["op": "ready"], ["op": "badMagic"]]] as [[[String: Any]]]
        })
        let before = openFDs()
        for _ in 0 ..< 10 {
            _ = try await sv.transcribe(samples8k)
            await sv.unloadAndWait()
            _ = try? await sv.transcribe(samples8k)
            _ = try? await sv.transcribe(samples8k)
            await #expect(throws: SenseVoiceFailure.self) { _ = try await missing.transcribe(samples8k) }
        }
        let after = openFDs()
        #expect(fx.launchedPids.count == 31)
        #expect(fx.liveHelpers.isEmpty)
        #expect(fx.exitLogs("launch_failed").count == 11)
        // One fd leaked on one path alone adds 10; the verifier measured 0 noise in 8 runs.
        #expect(after - before <= 2, "open fds \(before) → \(after)")
    }

    @Test("C6: 1,920,000- and 960,000-sample requests round-trip through a helper that reads them, and a response split across three writes is reassembled")
    func c6LargePayloadsAndSplitFrames() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "echo"], ["op": "echo"], ["op": "textSplit", "text": "分三次送 OK"]]])
        let sv = fx.recognizer()
        #expect(try await sv.transcribe([Float](repeating: 0.3, count: VoiceHelperFrame.maxSamples)) == "samples=1920000")
        #expect(try await sv.transcribe([Float](repeating: 0.3, count: 960_000)) == "samples=960000")
        #expect(try await sv.transcribe(samples8k) == "分三次送 ok")
        #expect(fx.launchedPids.count == 1)
        #expect(fx.liveHelpers.count == 1)
    }

    @Test("C15: after a crash blocks previews, a normal unload (engine switch) lifts the block and the next preview launches")
    func c15NormalUnloadLiftsPreviewBlock() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "exit", "code": 255]]])
        let sv = fx.recognizer()
        await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.transcribe(samples8k) }
        await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.previewTranscribe(samples8k) }
        #expect(fx.launchedPids.count == 1)
        await sv.unloadAndWait()
        #expect(try await sv.previewTranscribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 2)
    }

    // MARK: Stage 2 (IME wiring and measurement hook)

    @Test("C10: the IME's helper is <app>/Contents/Helpers/TaipoVoiceHelper; a bundle with it there recognizes, a bundle without it fails as launch_failed")
    func c10BundledHelperPath() async throws {
        let fx = try FakeHelperFixture()
        let app = fx.dir.appendingPathComponent("Taipo.app")
        let url = VoiceHelperConfiguration.bundledExecutableURL(appBundle: app)
        #expect(url.path == app.path + "/Contents/Helpers/TaipoVoiceHelper")
        let empty = fx.recognizer(fx.configuration(executable: url))
        await #expect(throws: SenseVoiceFailure.self) { _ = try await empty.transcribe(samples8k) }
        #expect(fx.exitLogs("launch_failed").count == 1)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: FakeHelperFixture.fakeURL, to: url)
        let bundled = fx.recognizer(fx.configuration(executable: url))
        #expect(try await bundled.transcribe(samples8k) == "samples=8000")
        #expect(fx.launchedPids.count == 1)
        await bundled.unloadAndWait()
    }

    @Test("C20: each answered transcribe reports its sample count, the IME round trip and the helper's own time; an error answer reports nothing")
    func c20RequestTimingHook() async throws {
        let fx = try FakeHelperFixture()
        try fx.setPlan([[["op": "ready"], ["op": "echo", "ms": 50], ["op": "error", "code": 4]]])
        let timings = Lines()
        var configuration = fx.configuration()
        configuration.onRequestTiming = { t in timings.append("\(t.samples) \(t.roundTripMs) \(t.helperMs)") }
        let sv = fx.recognizer(configuration)
        #expect(try await sv.transcribe(samples8k) == "samples=8000")
        await #expect(throws: SenseVoiceFailure.self) { _ = try await sv.transcribe(samples8k) }
        let all = timings.all
        #expect(all.count == 1)
        let fields = try #require(all.first).split(separator: " ").compactMap { Double($0) }
        #expect(fields.count == 3)
        #expect(fields.first == 8_000)
        #expect(fields.last == 1)  // the fake always reports 1 ms
        #expect(fields.count == 3 && fields[1] >= 50, "the fake waits 50 ms before answering: \(fields)")
        await sv.unloadAndWait()
    }

    @Test("Spec 033 smoke: the real taipo-voice-helper loads SenseVoice and answers one transcribe (skipped when the model files are absent)")
    func realHelperSmoke() async throws {
        let fm = FileManager.default
        let files = [VoiceSettings.sherpaLibraryURL, VoiceSettings.senseVoiceModelURL, VoiceSettings.senseVoiceTokensURL]
        guard files.allSatisfy({ fm.fileExists(atPath: $0.path) }) else { return }
        let logs = Lines()
        let sv = SenseVoiceRecognizer(
            outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
            makeBackend: SenseVoiceRecognizer.helperBackendFactory(
                VoiceHelperConfiguration(executableURL: FakeHelperFixture.realURL), onLog: { logs.append($0) })
        )
        // One second of a quiet 220 Hz tone; the text is not checked or printed (FC8).
        let tone = (0 ..< 16_000).map { Float(sin(Double($0) * 2 * .pi * 220 / 16_000)) * 0.01 }
        _ = try await sv.transcribe(tone)
        #expect(logs.all.contains { $0.contains("event=helper_launch") })
        await sv.unloadAndWait()
        #expect(logs.all.contains { $0.contains("event=helper_exit reason=unload") })
    }
}
