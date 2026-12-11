import AVFoundation
import Foundation
import Testing
@testable import TaipoIME
@testable import TaipoVoice

// MARK: - Test Fakes & Harness

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

private final class FakeIdleScheduler: @unchecked Sendable {
    private struct Entry {
        let id: Int
        let due: Double
        var cancelled: Bool
        let work: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var currentTime: Double = 0
    private var nextID = 0
    private var entries: [Entry] = []

    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [weak self] delay, work in
            guard let self else { return {} }
            let id = self.lock.withLock {
                self.nextID += 1
                let id = self.nextID
                self.entries.append(Entry(id: id, due: self.currentTime + delay, cancelled: false, work: work))
                return id
            }
            return { [weak self] in
                self?.lock.withLock {
                    if let idx = self?.entries.firstIndex(where: { $0.id == id }) {
                        self?.entries[idx].cancelled = true
                    }
                }
            }
        }
    }

    func advance(by seconds: Double) {
        let targetEnd = lock.withLock { currentTime + seconds }
        while true {
            let work: (@Sendable () -> Void)? = lock.withLock {
                entries.removeAll { $0.cancelled }
                guard let idx = entries.indices
                    .filter({ entries[$0].due <= targetEnd })
                    .min(by: { (entries[$0].due, entries[$0].id) < (entries[$1].due, entries[$1].id) })
                else {
                    currentTime = targetEnd
                    return nil
                }
                let entry = entries.remove(at: idx)
                currentTime = entry.due
                return entry.work
            }
            guard let work else { break }
            work()
        }
    }
}

private final class SpyBreezeRecognizer: ManagedSpeechRecognizer, @unchecked Sendable {
    struct State {
        var loaded = false
        var loadCalls = 0
        var unloadCalls = 0
        var transcribeCalls = 0
        var nextText = "breeze result"
        var error: Error?
    }

    private let state = LockedBox(State())
    private let events: LockedBox<[String]>
    private let otherLoaded: (@Sendable () -> Bool)?

    init(events: LockedBox<[String]> = LockedBox([]), otherLoaded: (@Sendable () -> Bool)? = nil) {
        self.events = events
        self.otherLoaded = otherLoaded
    }

    var isLoaded: Bool { state.withLock { $0.loaded } }
    var loadCalls: Int { state.withLock { $0.loadCalls } }
    var unloadCalls: Int { state.withLock { $0.unloadCalls } }
    var transcribeCalls: Int { state.withLock { $0.transcribeCalls } }

    func setNextText(_ text: String) { state.withLock { $0.nextText = text } }
    func setError(_ err: Error?) { state.withLock { $0.error = err } }

    func load() async throws {
        events.withLock {
            $0.append("breeze.load(otherLoaded=\(otherLoaded?() ?? false))")
        }
        state.withLock {
            $0.loadCalls += 1
            $0.loaded = true
        }
    }

    func unload() {
        let wasLoaded = state.withLock { s in
            let prev = s.loaded
            s.loaded = false
            if prev { s.unloadCalls += 1 }
            return prev
        }
        if wasLoaded {
            events.withLock { $0.append("breeze.unload") }
        }
    }

    func unloadAndWait() async {
        unload()
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try Task.checkCancellation()
        events.withLock {
            $0.append("breeze.transcribe(otherLoaded=\(otherLoaded?() ?? false))")
        }
        let result: Result<String, Error> = state.withLock { s in
            s.transcribeCalls += 1
            s.loaded = true
            if let err = s.error { return .failure(err) }
            return .success(s.nextText)
        }
        return try result.get()
    }
}

private final class FakeSenseVoiceBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    enum Behavior: Sendable {
        case text(String)
        case fail(Error)
        case delay(TimeInterval, String)
    }

    private let behavior: Behavior
    private let onUnloadHook: @Sendable () -> Void
    private let onTranscribeHook: @Sendable () -> Void

    init(
        behavior: Behavior,
        onUnload: @escaping @Sendable () -> Void,
        onTranscribe: @escaping @Sendable () -> Void = {}
    ) {
        self.behavior = behavior
        self.onUnloadHook = onUnload
        self.onTranscribeHook = onTranscribe
    }

    func transcribe(samples: [Float]) throws -> String {
        onTranscribeHook()
        switch behavior {
        case let .text(s):
            return s
        case let .fail(err):
            throw err
        case let .delay(secs, s):
            Thread.sleep(forTimeInterval: secs)
            return s
        }
    }

    func unload() {
        onUnloadHook()
    }
}

@MainActor
private final class VoiceTestScheduler {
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

private final class SpyRecorder: VoiceRecorder {
    var samples: [Float] = Array(repeating: 0.1, count: 8_000)
    private(set) var started = 0
    private(set) var stopped = 0
    private(set) var cancelled = 0

    func start() throws { started += 1 }
    func stop() -> [Float] { stopped += 1; return samples }
    func cancel() { cancelled += 1 }
    func snapshot(maxSamples: Int) -> [Float] { Array(samples.suffix(maxSamples)) }
}

@MainActor
private final class SpyHost: VoiceHost {
    private(set) var inserted: [String] = []
    private(set) var bar: VoiceBar = .hidden
    private(set) var commitCount = 0

    var showsError: Bool {
        if case .error = bar { return true }
        return false
    }

    func commitComposition() { commitCount += 1 }
    func showVoiceBar(_ bar: VoiceBar) { self.bar = bar }
    func insertVoiceText(_ text: String) { inserted.append(text) }
}

private struct DummyError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
    try TestDefaults.make()
}

// MARK: - Spec 030 Acceptance Tests

@Test("Z1: experimental flag defaults off, round-trips through UserDefaults, notifies, and keeps Breeze default")
func z1DefaultOffAndRouting() async throws {
    let (defaults, suite) = try makeIsolatedDefaults()
    defer { TestDefaults.remove(suite) }

    #expect(VoiceSettings.isExperimentalSenseVoiceEnabled(in: defaults) == false)
    #expect(VoiceSettings.selectedEngine(in: defaults) == .breeze)
    #expect(VoiceSettings.outputScript(in: defaults) == .traditionalTW)

    let notifyCount = LockedBox(0)
    VoiceSettings.setExperimentalSenseVoiceEnabled(true, in: defaults, notify: { notifyCount.withLock { $0 += 1 } })
    #expect(VoiceSettings.isExperimentalSenseVoiceEnabled(in: defaults) == true)
    #expect(VoiceSettings.selectedEngine(in: defaults) == .senseVoice)
    #expect(notifyCount.withLock { $0 } == 1)

    VoiceSettings.setOutputScript(.simplifiedCN, in: defaults, notify: { notifyCount.withLock { $0 += 1 } })
    #expect(VoiceSettings.outputScript(in: defaults) == .simplifiedCN)
    #expect(notifyCount.withLock { $0 } == 2)

    VoiceSettings.setExperimentalSenseVoiceEnabled(false, in: defaults, notify: { notifyCount.withLock { $0 += 1 } })
    #expect(VoiceSettings.selectedEngine(in: defaults) == .breeze)

    let events = LockedBox<[String]>([])
    let svLoads = LockedBox(0)
    let svTranscribes = LockedBox(0)
    let breeze = SpyBreezeRecognizer(events: events)
    let senseVoice = SenseVoiceRecognizer(
        makeBackend: { _, _, _ in
            svLoads.withLock { $0 += 1 }
            return FakeSenseVoiceBackend(
                behavior: .text("sensevoice result"),
                onUnload: {},
                onTranscribe: { svTranscribes.withLock { $0 += 1 } }
            )
        },
        onLog: { _ in }
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: senseVoice,
        selectedEngine: { VoiceSettings.selectedEngine(in: UserDefaults(suiteName: suite)) },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )

    await router.refresh()
    let out = try await router.transcribe([0.1, 0.2])
    #expect(out == "breeze result")
    #expect(breeze.loadCalls == 1)
    #expect(breeze.transcribeCalls == 1)
    #expect(svLoads.withLock { $0 } == 0)
    #expect(svTranscribes.withLock { $0 } == 0)
    #expect(!senseVoice.isLoaded)

    // Positive control: the same counters move once the flag is on.
    VoiceSettings.setExperimentalSenseVoiceEnabled(true, in: defaults, notify: {})
    let svOut = try await router.transcribe([0.1, 0.2])
    #expect(svOut == "sensevoice result")
    #expect(svLoads.withLock { $0 } == 1)
    #expect(svTranscribes.withLock { $0 } == 1)
    #expect(breeze.transcribeCalls == 1)
}

@Test("Z2: switching backends unloads old backend strictly before activating new backend (mutual exclusion)")
func z2MutualExclusionSwitch() async throws {
    let events = LockedBox<[String]>([])
    let engineBox = LockedBox<VoiceEngine>(.breeze)
    let enabledBox = LockedBox(true)
    let svLoaded = LockedBox(false)
    let breezeHolder = LockedBox<SpyBreezeRecognizer?>(nil)

    let breeze = SpyBreezeRecognizer(
        events: events,
        otherLoaded: { svLoaded.withLock { $0 } }
    )
    breezeHolder.withLock { $0 = breeze }

    let senseVoice = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            let breezeStillLoaded = breezeHolder.withLock { $0?.isLoaded ?? false }
            events.withLock { $0.append("sv.makeBackend(breezeLoaded=\(breezeStillLoaded))") }
            svLoaded.withLock { $0 = true }
            return FakeSenseVoiceBackend(behavior: .text("sensevoice ok")) {
                svLoaded.withLock { $0 = false }
                events.withLock { $0.append("sv.unload") }
            }
        }
    )

    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: senseVoice,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { enabledBox.withLock { $0 } },
        isBreezeInstalled: { true }
    )

    // 1. Start in Breeze mode
    await router.refresh()
    #expect(breeze.isLoaded)
    #expect(!senseVoice.isLoaded)

    // 2. Switch Breeze -> SenseVoice
    engineBox.withLock { $0 = .senseVoice }
    await router.refresh()
    #expect(!breeze.isLoaded)
    #expect(!senseVoice.isLoaded) // OD2=A keeps unloaded until transcribe

    let svOut = try await router.transcribe([0.1, 0.2])
    #expect(svOut == "sensevoice ok")
    #expect(!breeze.isLoaded)
    #expect(senseVoice.isLoaded)

    // 3. Switch SenseVoice -> Breeze
    engineBox.withLock { $0 = .breeze }
    await router.refresh()
    #expect(!senseVoice.isLoaded)
    #expect(breeze.isLoaded)

    let brOut = try await router.transcribe([0.1, 0.2])
    #expect(brOut == "breeze result")
    #expect(breeze.isLoaded)
    #expect(!senseVoice.isLoaded)

    let timeline = events.withLock { $0 }
    let idxBreezeUnload = try #require(timeline.firstIndex(of: "breeze.unload"))
    let idxSvMake = try #require(timeline.firstIndex(where: { $0.hasPrefix("sv.makeBackend") }))
    #expect(idxBreezeUnload < idxSvMake)
    #expect(timeline.contains("sv.makeBackend(breezeLoaded=false)"))

    let idxSvUnload = try #require(timeline.firstIndex(of: "sv.unload"))
    let idxBreezeReload = try #require(timeline.lastIndex(where: { $0.hasPrefix("breeze.load") }))
    #expect(idxSvUnload < idxBreezeReload)
    #expect(timeline.contains("breeze.load(otherLoaded=false)"))
}

@Test("Z2: flag off/on while a SenseVoice transcription is in flight never loads Breeze or leaves both backends resident")
func z2ReentrantToggleDuringTranscription() async throws {
    let events = LockedBox<[String]>([])
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let svLoaded = LockedBox(false)
    let svEntered = LockedBox(0)
    let breezeHolder = LockedBox<SpyBreezeRecognizer?>(nil)
    let runGate = DispatchSemaphore(value: 0)
    defer { runGate.signal() }  // a failed #require must not leave the backend blocked

    let breeze = SpyBreezeRecognizer(events: events, otherLoaded: { svLoaded.withLock { $0 } })
    breezeHolder.withLock { $0 = breeze }

    let senseVoice = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            let breezeStillLoaded = breezeHolder.withLock { $0?.isLoaded ?? false }
            events.withLock { $0.append("sv.makeBackend(breezeLoaded=\(breezeStillLoaded))") }
            svLoaded.withLock { $0 = true }
            let isFirst = svEntered.withLock { $0 += 1; return $0 == 1 }
            // The first transcription blocks until every later request is queued (no wall-clock sleeps).
            // A later backend never blocks, so a mutant that reloads SenseVoice fails instead of hanging.
            return GatedSenseVoiceBackend(events: events, svLoaded: svLoaded, blockFirstRun: isFirst ? runGate : nil)
        },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )

    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: senseVoice,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )

    await router.refresh()
    let first = Task { try await router.transcribe([0.1]) }
    try #require(try await waitUntil(timeout: .seconds(120)) { events.withLock { $0 }.contains("sv.run(1)") })

    // The user turns the experimental flag off and on again while the first transcription runs,
    // then triggers voice once more.
    engineBox.withLock { $0 = .breeze }
    let off = Task { await router.refresh() }
    try #require(try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 1 })
    engineBox.withLock { $0 = .senseVoice }
    let on = Task { await router.refresh() }
    try #require(try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 2 })
    let second = Task { try await router.transcribe([0.1]) }
    try #require(try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 3 })
    runGate.signal()

    #expect(try await first.value == "sv")
    await off.value
    await on.value
    #expect(try await second.value == "sv")

    let timeline = events.withLock { $0 }
    #expect(!timeline.contains("breeze.load(otherLoaded=true)"), "Breeze loaded while SenseVoice was resident: \(timeline)")
    #expect(!timeline.contains("sv.makeBackend(breezeLoaded=true)"), "SenseVoice loaded while Breeze was resident: \(timeline)")
    #expect(!(breeze.isLoaded && senseVoice.isLoaded))
    #expect(senseVoice.isLoaded)
    #expect(!breeze.isLoaded)
    #expect(breeze.loadCalls == 0, "a refresh acted on the stale Breeze choice: \(timeline)")
}

@Test("Z3: VoiceSession hold, hands-free, Esc cancel, and FillerFilter work identically in experimental SenseVoice mode")
@MainActor func z3VoiceSessionCompatibility() async throws {
    let converter = try OpenCCConverter.loadBundled()
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let rawOutput = LockedBox("嗯，这个软件的内存有点高 API")

    let breeze = SpyBreezeRecognizer()
    let senseVoice = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { converter },
        makeBackend: { _, _, _ in
            FakeSenseVoiceBackend(behavior: .text(rawOutput.withLock { $0 }), onUnload: {})
        }
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: senseVoice,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { false }
    )

    let scheduler = VoiceTestScheduler()
    let recorder = SpyRecorder()
    let host = SpyHost()
    let session = VoiceSession(
        recorder: recorder,
        recognizer: router,
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    session.host = host

    // Hold >= 0.3s -> converts & strips filler "嗯，"
    session.handle(.triggerDown)
    scheduler.advance(0.4)
    session.handle(.triggerUp)
    await session.settle()
    #expect(host.inserted == ["這個軟體的記憶體有點高 api"])
    #expect(breeze.transcribeCalls == 0)

    // Hands-free tap start / tap stop
    rawOutput.withLock { $0 = "呃 打开 TERMINAL" }
    let sv2 = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { converter },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("呃 打开 TERMINAL"), onUnload: {}) }
    )
    let session2 = VoiceSession(
        recorder: recorder,
        recognizer: VoiceRecognizerRouter(breeze: breeze, senseVoice: sv2, selectedEngine: { .senseVoice }, isVoiceEnabled: { true }, isBreezeInstalled: { false }),
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    let host2 = SpyHost()
    session2.host = host2
    session2.handle(.triggerDown)
    scheduler.advance(0.05)
    session2.handle(.triggerUp) // hands-free
    #expect(session2.state == .recording)
    session2.handle(.triggerDown)
    session2.handle(.triggerUp)
    await session2.settle()
    #expect(host2.inserted == ["開啟 terminal"])

    // Esc cancels without transcribing
    session2.handle(.triggerDown)
    scheduler.advance(0.4)
    #expect(session2.handle(.escape))
    #expect(session2.state == .idle)
    #expect(host2.bar == .hidden)

    // Filler-only output inserts nothing
    let svFiller = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { converter },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("  嗯 呃  "), onUnload: {}) }
    )
    let session3 = VoiceSession(
        recorder: recorder,
        recognizer: svFiller,
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    let host3 = SpyHost()
    session3.host = host3
    session3.handle(.triggerDown)
    scheduler.advance(0.4)
    session3.handle(.triggerUp)
    await session3.settle()
    #expect(host3.inserted.isEmpty)
    #expect(host3.bar == .hidden)
}

@Test("Z4: bundled OpenCC s2twp converts Taiwan phrases offline, simplifiedCN passes through, FillerFilter runs after")
func z4OpenCCAndOutputScripts() async throws {
    let converter = try OpenCCConverter.loadBundled()

    // Stage 1 + Stage 2 Taiwan phrases & variant characters
    let sample = "这个软件的内存有点高，默认数据库和服务器都要用鼠标和U盘"
    #expect(converter.convert(sample, script: .traditionalTW) == "這個軟體的記憶體有點高，預設資料庫和伺服器都要用滑鼠和隨身碟")
    #expect(converter.convert("SQL注入", script: .traditionalTW) == "SQL隱碼攻擊")
    #expect(converter.convert("黃東樑", script: .traditionalTW) == "黃東樑")
    #expect(converter.convert("打开 TERMINAL 看一下", script: .traditionalTW) == "開啟 TERMINAL 看一下")
    #expect(converter.convert("這個軟體的記憶體很夠用 API", script: .traditionalTW) == "這個軟體的記憶體很夠用 API")

    // With SenseVoiceRecognizer + FillerFilter: traditionalTW
    let scriptBox = LockedBox<VoiceOutputScript>(.traditionalTW)
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { scriptBox.withLock { $0 } },
        converterProvider: { converter },
        makeBackend: { _, _, _ in
            FakeSenseVoiceBackend(behavior: .text("嗯，这个软件的内存有点高。"), onUnload: {})
        }
    )
    let twConverted = try await sv.transcribe([0.1, 0.2])
    #expect(twConverted == "嗯，這個軟體的記憶體有點高。")
    #expect(FillerFilter.clean(twConverted) == "這個軟體的記憶體有點高。")

    // Switching output script to simplifiedCN preserves Simplified text verbatim and still strips fillers
    scriptBox.withLock { $0 = .simplifiedCN }
    let cnConverted = try await sv.transcribe([0.1, 0.2])
    #expect(cnConverted == "嗯，这个软件的内存有点高。")
    #expect(FillerFilter.clean(cnConverted) == "这个软件的内存有点高。")

    // Optional real-runtime check when sherpa runtime + SenseVoice int8 files exist on this Mac
    if VoiceSettings.isSenseVoiceInstalled() {
        let tmpWav = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z4-sv-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: tmpWav) }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        proc.arguments = ["-v", "Meijia", "-o", tmpWav.path, "--file-format=WAVE", "--data-format=LEI16@16000", "這個軟體的記憶體有點高"]
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 {
            let file = try AVAudioFile(forReading: tmpWav)
            let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buf)
            let ch = try #require(buf.floatChannelData?[0])
            let samples = Array(UnsafeBufferPointer(start: ch, count: Int(buf.frameLength)))
            let realSV = SenseVoiceRecognizer(outputScriptProvider: { .traditionalTW }, converterProvider: { converter })
            let text = try await realSV.transcribe(samples)
            #expect(text.contains("軟體") || text.contains("記憶體"))
            await realSV.unloadAndWait()
            #expect(!realSV.isLoaded)
        }
    }
}

@Test("Z5: VoiceSettings.isAvailable requires all 3 SenseVoice files independently of Breeze when flag is on")
func z5AvailabilityChecks() throws {
    let (defaults, suite) = try makeIsolatedDefaults()
    defer { TestDefaults.remove(suite) }

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let lib = tmp.appendingPathComponent("libsherpa-onnx-c-api.dylib")
    let model = tmp.appendingPathComponent("model.int8.onnx")
    let tokens = tmp.appendingPathComponent("tokens.txt")
    let breeze = tmp.appendingPathComponent("breeze.bin")

    try Data([1]).write(to: lib)
    try Data([2]).write(to: model)
    try Data([3]).write(to: tokens)

    // Experimental ON + voice ON + all 3 SenseVoice files present (even with Breeze missing) -> available
    defaults.set(true, forKey: VoiceSettings.enabledKey)
    defaults.set(true, forKey: VoiceSettings.experimentalSenseVoiceKey)
    #expect(VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))

    // Each missing component causes unavailable
    try FileManager.default.removeItem(at: lib)
    #expect(!VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))
    try Data([1]).write(to: lib)

    try FileManager.default.removeItem(at: model)
    #expect(!VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))
    try Data([2]).write(to: model)

    try FileManager.default.removeItem(at: tokens)
    #expect(!VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))
    try Data([3]).write(to: tokens)

    // Master switch off -> unavailable
    defaults.set(false, forKey: VoiceSettings.enabledKey)
    #expect(!VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))

    // Positive control: experimental OFF checks only Breeze model
    defaults.set(true, forKey: VoiceSettings.enabledKey)
    defaults.set(false, forKey: VoiceSettings.experimentalSenseVoiceKey)
    #expect(!VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))
    try Data([4]).write(to: breeze)
    #expect(VoiceSettings.isAvailable(defaults: defaults, modelURL: breeze, sherpaLibraryURL: lib, senseVoiceModelURL: model, senseVoiceTokensURL: tokens))
}

@Test("Z6: OD2=A lazy on-demand load, warm reuse within 120s, automatic 120s idle unload, and immediate unload on switch off")
func z6LazyLoadAnd120sIdleUnload() async throws {
    let idle = FakeIdleScheduler()
    let loadCount = LockedBox(0)
    let unloadCount = LockedBox(0)
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let enabledBox = LockedBox(true)
    let breeze = SpyBreezeRecognizer()

    let sv = SenseVoiceRecognizer(
        idleTimeout: 120.0,
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            loadCount.withLock { $0 += 1 }
            return FakeSenseVoiceBackend(behavior: .text("ok")) {
                unloadCount.withLock { $0 += 1 }
            }
        },
        scheduleIdle: idle.scheduler
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: sv,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { enabledBox.withLock { $0 } },
        isBreezeInstalled: { false }
    )

    // Refresh with SenseVoice selected MUST NOT eagerly load
    await router.refresh()
    #expect(loadCount.withLock { $0 } == 0)
    #expect(!sv.isLoaded)

    // First transcribe triggers lazy load
    _ = try await router.transcribe([0.1])
    #expect(loadCount.withLock { $0 } == 1)
    #expect(unloadCount.withLock { $0 } == 0)
    #expect(sv.isLoaded)

    // 119.9s later: still warm -> second transcribe reuses without reloading and resets idle timer
    idle.advance(by: 119.9)
    #expect(sv.isLoaded)
    _ = try await router.transcribe([0.1])
    #expect(loadCount.withLock { $0 } == 1)
    #expect(unloadCount.withLock { $0 } == 0)

    // Advancing 1.0s only (1.0s since 2nd call) MUST NOT unload because timer reset at 119.9s
    idle.advance(by: 1.0)
    #expect(sv.isLoaded)
    #expect(unloadCount.withLock { $0 } == 0)

    // Advancing past 120s since 2nd call auto-unloads
    idle.advance(by: 119.1)
    #expect(unloadCount.withLock { $0 } == 1)
    #expect(!sv.isLoaded)

    // Next transcribe transparently reloads
    _ = try await router.transcribe([0.1])
    #expect(loadCount.withLock { $0 } == 2)
    #expect(sv.isLoaded)

    // Turning voice off unloads immediately before idle timeout
    enabledBox.withLock { $0 = false }
    await router.refresh()
    #expect(unloadCount.withLock { $0 } == 2)
    #expect(!sv.isLoaded)
}

@Test("Z7: missing runtime/model fails closed with redacted error, zero Breeze fallback, and recovers cleanly")
@MainActor func z7FailClosedMissingFiles() async throws {
    let syntheticRoot = "/Users" + "/fixture/Library/Application Support/Taipo"
    let missingLib = URL(fileURLWithPath: "\(syntheticRoot)/runtimes/libsherpa-onnx-c-api.dylib")
    let existingFile = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z7-dummy-\(UUID().uuidString)")
    try Data([1]).write(to: existingFile)
    defer { try? FileManager.default.removeItem(at: existingFile) }

    do {
        _ = try SenseVoiceRecognizer.defaultMakeBackend(missingLib, existingFile, existingFile)
        Issue.record("expected missingRuntime error")
    } catch let err as SenseVoiceFailure {
        let msg = err.localizedDescription
        #expect(msg.contains("~/Library/Application Support/Taipo"))
        #expect(!msg.contains("/Users" + "/fixture"))
    }

    let missingModel = URL(fileURLWithPath: "\(syntheticRoot)/models/model.int8.onnx")
    let missingTokens = URL(fileURLWithPath: "\(syntheticRoot)/models/tokens.txt")
    do {
        _ = try SenseVoiceRecognizer.defaultMakeBackend(existingFile, missingModel, missingTokens)
        Issue.record("expected missingModelFiles error")
    } catch let err as SenseVoiceFailure {
        let msg = err.localizedDescription
        #expect(msg.contains("~/Library/Application Support/Taipo/models"))
        #expect(!msg.contains("/Users" + "/fixture"))
    }

    // Inside VoiceSession: router fails closed and never falls back to Breeze
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let breeze = SpyBreezeRecognizer()
    let svFail = SenseVoiceRecognizer(libraryURL: missingLib, modelURL: missingModel, tokensURL: missingTokens)
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: svFail,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )
    let scheduler = VoiceTestScheduler()
    let recorder = SpyRecorder()
    let host = SpyHost()
    let session = VoiceSession(
        recorder: recorder,
        recognizer: router,
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    session.host = host

    session.handle(.triggerDown)
    scheduler.advance(0.4)
    session.handle(.triggerUp)
    await session.settle()

    #expect(host.inserted.isEmpty)
    #expect(host.showsError)
    #expect(breeze.loadCalls == 0)
    #expect(breeze.transcribeCalls == 0)

    scheduler.advance(2.1)
    #expect(host.bar == .hidden)

    // Positive control: switching back to Breeze restores voice input
    engineBox.withLock { $0 = .breeze }
    session.handle(.triggerDown)
    scheduler.advance(0.4)
    session.handle(.triggerUp)
    await session.settle()
    #expect(host.inserted == ["breeze result"])
    #expect(breeze.transcribeCalls == 1)
}

@Test("Z8: SenseVoice recognition error or >10s timeout inserts nothing, drops late output, keeps keys working, and recovers")
@MainActor func z8ErrorAndTimeoutRecovery() async throws {
    // 1. Real SenseVoiceRecognizer throwing backend error inside VoiceSession
    let svFail = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            FakeSenseVoiceBackend(behavior: .fail(DummyError(message: "模擬解碼異常")), onUnload: {})
        }
    )
    let failRouter = VoiceRecognizerRouter(
        breeze: SpyBreezeRecognizer(),
        senseVoice: svFail,
        selectedEngine: { .senseVoice },
        isVoiceEnabled: { true },
        isBreezeInstalled: { false }
    )
    let failScheduler = VoiceTestScheduler()
    let failHost = SpyHost()
    let failSession = VoiceSession(
        recorder: SpyRecorder(),
        recognizer: failRouter,
        isAvailable: { true },
        schedule: { failScheduler.schedule($0, $1) },
        now: { failScheduler.now }
    )
    failSession.host = failHost
    failSession.handle(.triggerDown)
    failScheduler.advance(0.4)
    failSession.handle(.triggerUp)
    await failSession.settle()
    #expect(failHost.inserted.isEmpty)
    #expect(failHost.showsError)
    #expect(!failSession.handle(.otherKey))

    enum Mode: Sendable { case slow, ok }
    let mode = LockedBox<Mode>(.slow)

    // 2. Async timeout (>10s) and recovery via VoiceSession
    final class ScriptedSV: ManagedSpeechRecognizer, @unchecked Sendable {
        let mode: LockedBox<Mode>
        init(mode: LockedBox<Mode>) { self.mode = mode }
        func load() async throws {}
        func unload() {}
        func transcribe(_ samples: [Float]) async throws -> String {
            switch mode.withLock({ $0 }) {
            case .slow:
                try await Task.sleep(for: .seconds(60))
                return "late result"
            case .ok:
                return "恢复 成功"
            }
        }
    }

    let scripted = ScriptedSV(mode: mode)
    let converter = try OpenCCConverter.loadBundled()
    let convertingWrapper = ManagedWrapper(inner: scripted, converter: converter)
    let router = VoiceRecognizerRouter(
        breeze: SpyBreezeRecognizer(),
        senseVoice: convertingWrapper,
        selectedEngine: { .senseVoice },
        isVoiceEnabled: { true },
        isBreezeInstalled: { false }
    )
    let scheduler = VoiceTestScheduler()
    let recorder = SpyRecorder()
    let host = SpyHost()
    let session = VoiceSession(
        recorder: recorder,
        recognizer: router,
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    session.host = host

    // Timeout case (> 10 s)
    session.handle(.triggerDown)
    scheduler.advance(0.4)
    session.handle(.triggerUp)
    scheduler.advance(9.9)
    #expect(host.bar == .recognizing)
    scheduler.advance(0.2)
    await session.settle()
    #expect(host.inserted.isEmpty)
    #expect(host.showsError)
    #expect(!session.handle(.otherKey))

    // Recovery positive control
    mode.withLock { $0 = .ok }
    session.handle(.triggerDown)
    scheduler.advance(0.4)
    session.handle(.triggerUp)
    await session.settle()
    #expect(host.inserted == ["恢復 成功"])
}

private final class ManagedWrapper: ManagedSpeechRecognizer, @unchecked Sendable {
    let inner: any ManagedSpeechRecognizer
    let converter: OpenCCConverter
    init(inner: any ManagedSpeechRecognizer, converter: OpenCCConverter) {
        self.inner = inner
        self.converter = converter
    }
    func load() async throws { try await inner.load() }
    func unload() { inner.unload() }
    func transcribe(_ samples: [Float]) async throws -> String {
        let raw = try await inner.transcribe(samples)
        return converter.convert(raw, script: .traditionalTW)
    }
}

@Test("Z12: non-content logs emit backend metadata without transcripts, audio, or /Users/<name>/ paths")
func z12PrivacyPreservingLogs() async throws {
    let logs = LockedBox<[String]>([])
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let secretTranscript = "秘密測試詞彙_PRIVATE_XYZ"
    let syntheticPath = "/Users" + "/fixture/Library/Application Support/Taipo/models/model.int8.onnx"

    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .traditionalTW },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            FakeSenseVoiceBackend(behavior: .text(secretTranscript), onUnload: {})
        },
        onLog: { entry in logs.withLock { $0.append(entry) } }
    )
    let breeze = SpyBreezeRecognizer()
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: sv,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true },
        onLog: { entry in logs.withLock { $0.append(entry) } }
    )

    await router.refresh()
    _ = try await router.transcribe([0.1, 0.2, 0.3])

    engineBox.withLock { $0 = .breeze }
    await router.refresh()
    _ = try await router.transcribe([0.1])

    let captured = logs.withLock { $0 }
    #expect(captured.contains { $0.contains("backend=sensevoice-int8") && $0.contains("script=zh-TW") && $0.contains("chars=\(secretTranscript.count)") })
    #expect(captured.contains { $0.contains("backend=breeze-q5_0") })
    for entry in captured {
        #expect(!entry.contains(secretTranscript))
        #expect(!entry.contains("/Users/"))
    }

    let redacted = VoicePrivacyLog.redactHomePath(syntheticPath)
    #expect(redacted == "~/Library/Application Support/Taipo/models/model.int8.onnx")
}

// MARK: - Spec 030 Stage 5 mutation follow-up

/// Records idle timers without firing them, and lets a test fire any recorded timer, cancelled or not.
private final class RecordingIdleScheduler: @unchecked Sendable {
    private struct Entry {
        var cancelled: Bool
        let work: @Sendable () -> Void
    }

    private let entries = LockedBox<[Entry]>([])

    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [entries] _, work in
            let index = entries.withLock { list in
                list.append(Entry(cancelled: false, work: work))
                return list.count - 1
            }
            return { entries.withLock { $0[index].cancelled = true } }
        }
    }

    var count: Int { entries.withLock { $0.count } }
    var liveCount: Int { entries.withLock { $0.filter { !$0.cancelled }.count } }

    func fire(_ index: Int) {
        guard let work = entries.withLock({ $0.indices.contains(index) ? $0[index].work : nil }) else {
            Issue.record("no idle timer at index \(index); \(count) recorded")
            return
        }
        work()
    }
}

private func waitUntil(timeout: Duration, _ condition: @Sendable () -> Bool) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@Test("Z2: transcribe unloads the other backend first even when no refresh ran after the flag changed")
func z2TranscribeUnloadsOtherBackendWithoutRefresh() async throws {
    let events = LockedBox<[String]>([])
    let engineBox = LockedBox<VoiceEngine>(.breeze)
    let svLoaded = LockedBox(false)
    let breezeHolder = LockedBox<SpyBreezeRecognizer?>(nil)

    let breeze = SpyBreezeRecognizer(events: events, otherLoaded: { svLoaded.withLock { $0 } })
    breezeHolder.withLock { $0 = breeze }
    let senseVoice = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            let breezeStillLoaded = breezeHolder.withLock { $0?.isLoaded ?? false }
            events.withLock { $0.append("sv.makeBackend(breezeLoaded=\(breezeStillLoaded))") }
            svLoaded.withLock { $0 = true }
            return FakeSenseVoiceBackend(behavior: .text("sv")) {
                svLoaded.withLock { $0 = false }
                events.withLock { $0.append("sv.unload") }
            }
        },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: senseVoice,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )

    await router.refresh()
    #expect(breeze.isLoaded)

    // Breeze -> SenseVoice with no refresh: transcribe itself must free Breeze before SenseVoice loads.
    engineBox.withLock { $0 = .senseVoice }
    #expect(try await router.transcribe([0.1]) == "sv")
    #expect(!breeze.isLoaded)
    #expect(senseVoice.isLoaded)

    // SenseVoice -> Breeze with no refresh: transcribe itself must free SenseVoice before Breeze runs.
    engineBox.withLock { $0 = .breeze }
    #expect(try await router.transcribe([0.1]) == "breeze result")
    #expect(!senseVoice.isLoaded)

    let timeline = events.withLock { $0 }
    #expect(timeline.contains("sv.makeBackend(breezeLoaded=false)"), "\(timeline)")
    #expect(!timeline.contains("sv.makeBackend(breezeLoaded=true)"), "\(timeline)")
    #expect(timeline.contains("breeze.transcribe(otherLoaded=false)"), "\(timeline)")
    #expect(!timeline.contains("breeze.transcribe(otherLoaded=true)"), "\(timeline)")
}

@Test("Z6: master switch off unloads a prewarmed Breeze, and refresh never loads a Breeze model that is not installed")
func z6MasterSwitchOffUnloadsBreeze() async throws {
    let enabledBox = LockedBox(true)
    let breeze = SpyBreezeRecognizer()
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: SenseVoiceRecognizer(makeBackend: { _, _, _ in throw DummyError(message: "unused") }),
        selectedEngine: { .breeze },
        isVoiceEnabled: { enabledBox.withLock { $0 } },
        isBreezeInstalled: { true }
    )
    await router.refresh()
    #expect(breeze.isLoaded)
    #expect(breeze.loadCalls == 1)

    enabledBox.withLock { $0 = false }
    await router.refresh()
    #expect(!breeze.isLoaded)
    #expect(breeze.unloadCalls == 1)

    let notInstalled = SpyBreezeRecognizer()
    let router2 = VoiceRecognizerRouter(
        breeze: notInstalled,
        senseVoice: SenseVoiceRecognizer(makeBackend: { _, _, _ in throw DummyError(message: "unused") }),
        selectedEngine: { .breeze },
        isVoiceEnabled: { true },
        isBreezeInstalled: { false }
    )
    await router2.refresh()
    #expect(notInstalled.loadCalls == 0)
    #expect(!notInstalled.isLoaded)
}

@Test("Z1: the default settings notifier posts VoiceSettings.changed as a distributed notification")
func z1DefaultNotifierPostsDistributedNotification() async throws {
    let received = LockedBox(0)
    let center = DistributedNotificationCenter.default()
    let observer = center.addObserver(forName: VoiceSettings.changed, object: nil, queue: .main) { _ in
        received.withLock { $0 += 1 }
    }
    defer { center.removeObserver(observer) }

    VoiceSettings.postVoiceSettingsChanged()
    #expect(try await waitUntil(timeout: .seconds(5)) { received.withLock { $0 } > 0 })
}

@Test("Z6: the default idle timeout is 120 s, and the default scheduler fires after its delay but not after cancel")
func z6DefaultIdleTimeoutAndScheduler() async throws {
    #expect(SenseVoiceRecognizer.defaultIdleTimeout == 120)

    let idle = FakeIdleScheduler()
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("ok"), onUnload: {}) },
        scheduleIdle: idle.scheduler
    )
    _ = try await sv.transcribe([0.1])
    idle.advance(by: 119.9)
    #expect(sv.isLoaded)
    idle.advance(by: 0.2)
    #expect(!sv.isLoaded)

    // Event order, not elapsed time: a control timer scheduled after the cancelled one, with a
    // longer delay, must fire; by then the cancelled timer would have fired too.
    let cancelledFired = LockedBox(0)
    let controlFired = LockedBox(0)
    let cancel = SenseVoiceRecognizer.defaultIdleScheduler(0.05) { cancelledFired.withLock { $0 += 1 } }
    cancel()
    _ = SenseVoiceRecognizer.defaultIdleScheduler(0.1) { controlFired.withLock { $0 += 1 } }
    // The scheduler is a Swift Task, and a full `swift test` run can delay a Task by 25–60 s; the wait
    // returns as soon as the control timer fires.
    #expect(try await waitUntil(timeout: .seconds(120)) { controlFired.withLock { $0 } == 1 })
    #expect(cancelledFired.withLock { $0 } == 0)
}

@Test("Z6: re-arming cancels the previous idle timer, and a stale timer cannot unload a warm recognizer")
func z6StaleIdleTimerIsIgnored() async throws {
    let idle = RecordingIdleScheduler()
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("ok"), onUnload: {}) },
        scheduleIdle: idle.scheduler
    )

    try await sv.load()
    try await sv.load()
    try #require(idle.count == 2)
    #expect(idle.liveCount == 1)

    _ = try await sv.transcribe([0.1])
    try #require(idle.count == 3)

    // A timer that fires despite being cancelled (a race in a real scheduler) must not unload.
    idle.fire(0)
    idle.fire(1)
    #expect(sv.isLoaded)

    // Positive control: the current timer still unloads.
    idle.fire(2)
    #expect(!sv.isLoaded)
}

@Test("Z8: a transcription cancelled while the backend runs throws CancellationError instead of returning late text")
func z8CancelledTranscriptionDropsLateResult() async throws {
    let events = LockedBox<[String]>([])
    let runGate = DispatchSemaphore(value: 0)
    defer { runGate.signal() }  // a failed #require must not leave the backend blocked
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in GatedSenseVoiceBackend(events: events, svLoaded: LockedBox(true), blockFirstRun: runGate) },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let task = Task { try await sv.transcribe([0.1]) }
    try #require(try await waitUntil(timeout: .seconds(120)) { events.withLock { $0 }.contains("sv.run(1)") })
    // The backend stays inside `transcribe` until after the cancel, however slow the machine is.
    task.cancel()
    runGate.signal()
    await #expect(throws: CancellationError.self) { try await task.value }
}

@Test("Z7: each missing SenseVoice file has its own pre-check, and load-failure details are redacted")
func z7EachPreCheckAndLoadFailureRedaction() throws {
    let syntheticRoot = "/Users" + "/fixture/Library/Application Support/Taipo"
    let missingLib = URL(fileURLWithPath: "\(syntheticRoot)/runtimes/libsherpa-onnx-c-api.dylib")
    let missingModel = URL(fileURLWithPath: "\(syntheticRoot)/models/model.int8.onnx")
    let missingTokens = URL(fileURLWithPath: "\(syntheticRoot)/models/tokens.txt")
    let existing = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z7b-\(UUID().uuidString)")
    try Data([1]).write(to: existing)
    defer { try? FileManager.default.removeItem(at: existing) }

    func failure(_ lib: URL, _ model: URL, _ tokens: URL) -> SenseVoiceFailure? {
        do {
            _ = try SenseVoiceRecognizer.defaultMakeBackend(lib, model, tokens)
            return nil
        } catch {
            return error as? SenseVoiceFailure
        }
    }

    #expect(failure(missingLib, existing, existing) == .missingRuntime(missingLib.path))
    #expect(failure(existing, missingModel, existing) == .missingModelFiles([missingModel.path]))
    #expect(failure(existing, existing, missingTokens) == .missingModelFiles([missingTokens.path]))

    let loadFailed = SenseVoiceFailure.loadFailed("dlopen \(syntheticRoot)/runtimes/x.dylib")
    let message = try #require(loadFailed.errorDescription)
    #expect(message == "SenseVoice 載入失敗：dlopen ~/Library/Application Support/Taipo/runtimes/x.dylib")
}

@Test("Z11: SenseVoice uses the recognizer config evaluated in Exp 2 (language zh, ITN on, 4 CPU threads)")
func z11EvaluatedBackendConfig() {
    #expect(SenseVoiceBackendConfig.evaluated == SenseVoiceBackendConfig(numThreads: 4, language: "zh", useITN: true))
}

@Test("Z4: s2twp uses longest match, every stage-1 phrase table, TWVariants, and the shared bundled converter")
func z4OpenCCTablesAndLongestMatch() throws {
    let converter = try OpenCCConverter.loadBundled()
    // 头发 is a phrase in STPhrases; char by char (or shortest match) gives 頭發.
    #expect(converter.convert("头发很长", script: .traditionalTW) == "頭髮很長")
    // 傅里叶 maps only through STPhrases_GeneratedFromRegionalPhrases, then TWPhrases.
    #expect(converter.convert("傅里叶", script: .traditionalTW) == "傅立葉")
    // 啓 -> 啟 and 爲 -> 為 come from TWVariants.
    #expect(converter.convert("启动", script: .traditionalTW) == "啟動")
    #expect(converter.convert("为什么", script: .traditionalTW) == "為什麼")
    // The production default converter is the bundled one, not the empty fallback.
    #expect(try OpenCCConverter.bundled().convert("这个软件", script: .traditionalTW) == "這個軟體")
}

@Test("OpenCC Taiwan phrase table keeps 優化 unchanged while preserving Taiwan technical vocabulary")
func openCCPreservesYouhuaAndTaiwanTechnicalPhrases() throws {
    let converter = try OpenCCConverter.loadBundled()
    #expect(converter.convert("优化", script: .traditionalTW) == "優化")
    #expect(converter.convert("效能优化", script: .traditionalTW) == "效能優化")
    #expect(converter.convert("软件默认内存视频", script: .traditionalTW) == "軟體預設記憶體影片")
}

@Test("Z4: missing dictionaries make loadBundled throw instead of returning a converter (Z13 turns that into a fail-closed error)")
func z4MissingDictionaryThrows() throws {
    let emptyDir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z4-empty-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: emptyDir) }
    let emptyBundle = try #require(Bundle(path: emptyDir.path))

    #expect(throws: OpenCCError.missingDictionary("STCharacters")) {
        _ = try OpenCCConverter.loadBundled(bundle: emptyBundle)
    }
}

@Test("Z12: backend switch, SenseVoice load and unload, and Breeze recognition each emit a structured log line")
func z12LifecycleAndRecognitionLogLines() async throws {
    #expect(VoicePrivacyLog.switchEvent(from: nil, to: .senseVoice, enabled: true)
        == "voice backend=sensevoice-int8 prev=none enabled=true event=switch")
    #expect(VoicePrivacyLog.lifecycleEvent(backend: .senseVoice, action: "unload")
        == "voice backend=sensevoice-int8 event=unload")
    #expect(VoicePrivacyLog.lifecycleEvent(backend: .breeze, action: "load", loadMs: 12.34)
        == "voice backend=breeze-q5_0 event=load ms=12.3")

    let logs = LockedBox<[String]>([])
    let engineBox = LockedBox<VoiceEngine>(.senseVoice)
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("sv"), onUnload: {}) },
        scheduleIdle: RecordingIdleScheduler().scheduler,
        onLog: { entry in logs.withLock { $0.append(entry) } }
    )
    let router = VoiceRecognizerRouter(
        breeze: SpyBreezeRecognizer(),
        senseVoice: sv,
        selectedEngine: { engineBox.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true },
        onLog: { entry in logs.withLock { $0.append(entry) } }
    )

    await router.refresh()
    _ = try await router.transcribe([0.1])
    engineBox.withLock { $0 = .breeze }
    await router.refresh()
    let breezeText = try await router.transcribe([0.1])

    let captured = logs.withLock { $0 }
    #expect(captured.contains("voice backend=sensevoice-int8 prev=none enabled=true event=switch"), "\(captured)")
    #expect(captured.contains("voice backend=breeze-q5_0 prev=sensevoice-int8 enabled=true event=switch"), "\(captured)")
    #expect(captured.contains { $0.hasPrefix("voice backend=sensevoice-int8 event=load ms=") }, "\(captured)")
    #expect(captured.contains("voice backend=sensevoice-int8 event=unload"), "\(captured)")
    #expect(captured.contains {
        $0.hasPrefix("voice backend=breeze-q5_0 script=none ms=") && $0.hasSuffix("chars=\(breezeText.count) error=false")
    }, "\(captured)")
    #expect(!captured.contains(""), "\(captured)")
}

// MARK: - Spec 030 follow-up (2026-11-24)

private func makeEmptyBundle() throws -> (Bundle, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z13-empty-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return (try #require(Bundle(path: dir.path)), dir)
}

@Test("Z13: missing OpenCC dictionaries fail closed in zh-TW mode (final and preview), log one fixed line, keep the idle timer, and simplifiedCN still inserts")
@MainActor func z13MissingOpenCCDictionariesFailClosed() async throws {
    let (emptyBundle, emptyDir) = try makeEmptyBundle()
    defer { try? FileManager.default.removeItem(at: emptyDir) }
    let bundled = try OpenCCConverter.loadBundled()
    let dictionariesPresent = LockedBox(false)
    let scriptBox = LockedBox<VoiceOutputScript>(.traditionalTW)
    let logs = LockedBox<[String]>([])
    let idle = RecordingIdleScheduler()
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { scriptBox.withLock { $0 } },
        // The real loader against a bundle without dictionaries (the production failure mode).
        converterProvider: {
            dictionariesPresent.withLock { $0 } ? bundled : try OpenCCConverter.loadBundled(bundle: emptyBundle)
        },
        makeBackend: { _, _, _ in FakeSenseVoiceBackend(behavior: .text("这个软件"), onUnload: {}) },
        scheduleIdle: idle.scheduler,
        onLog: { line in logs.withLock { $0.append(line) } }
    )

    // A warm recognizer: the failure must not strand it without an idle timer.
    try await sv.load()
    try #require(idle.liveCount == 1)
    logs.withLock { $0.removeAll() }

    await #expect(throws: SenseVoiceFailure.conversionUnavailable) { try await sv.transcribe([0.1]) }
    await #expect(throws: SenseVoiceFailure.conversionUnavailable) { try await sv.previewTranscribe([0.1]) }
    #expect(sv.isLoaded)
    #expect(idle.liveCount == 1)
    #expect(logs.withLock { $0 } == ["voice backend=sensevoice-int8 event=opencc_unavailable"])

    // Inside VoiceSession: nothing is inserted (not even the Simplified text) and the error bar shows.
    let breeze = SpyBreezeRecognizer()
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: sv,
        selectedEngine: { .senseVoice },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )
    let scheduler = VoiceTestScheduler()
    let host = SpyHost()
    let session = VoiceSession(
        recorder: SpyRecorder(),
        recognizer: router,
        isAvailable: { true },
        schedule: { scheduler.schedule($0, $1) },
        now: { scheduler.now }
    )
    session.host = host
    func speak() async {
        session.handle(.triggerDown)
        scheduler.advance(0.4)
        session.handle(.triggerUp)
        await session.settle()
    }

    await speak()
    #expect(host.inserted.isEmpty)
    #expect(host.bar == .error("辨識失敗：繁體轉換詞典缺失，未送出文字"))
    #expect(breeze.loadCalls == 0)
    #expect(breeze.transcribeCalls == 0)
    scheduler.advance(2.1)

    // Positive control 1: simplifiedCN needs no dictionary and inserts on the same path.
    scriptBox.withLock { $0 = .simplifiedCN }
    await speak()
    #expect(host.inserted == ["这个软件"])

    // Positive control 2: zh-TW with dictionaries available inserts Taiwan text on the same path.
    scheduler.advance(2.1)
    scriptBox.withLock { $0 = .traditionalTW }
    dictionariesPresent.withLock { $0 = true }
    await speak()
    #expect(host.inserted == ["这个软件", "這個軟體"])
}

@Test("Z6: with the master voice switch off, transcribe throws and preview is inactive without loading SenseVoice or Breeze; switching it on restores both")
func z6MasterSwitchOffBlocksTranscribeAndPreview() async throws {
    let enabled = LockedBox(false)
    let engine = LockedBox<VoiceEngine>(.senseVoice)
    let makeCalls = LockedBox(0)
    let breeze = SpyBreezeRecognizer()
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            makeCalls.withLock { $0 += 1 }
            return FakeSenseVoiceBackend(behavior: .text("sv"), onUnload: {})
        },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: sv,
        selectedEngine: { engine.withLock { $0 } },
        isVoiceEnabled: { enabled.withLock { $0 } },
        isBreezeInstalled: { true }
    )

    await #expect(throws: VoiceRouterFailure.voiceDisabled) { try await router.transcribe([0.1]) }
    #expect(try await router.preview([0.1]) == .inactive)
    engine.withLock { $0 = .breeze }
    await #expect(throws: VoiceRouterFailure.voiceDisabled) { try await router.transcribe([0.1]) }
    #expect(makeCalls.withLock { $0 } == 0)
    #expect(!sv.isLoaded)
    #expect(breeze.loadCalls == 0)
    #expect(breeze.transcribeCalls == 0)

    // Positive control: the same router recognizes once the switch is on.
    enabled.withLock { $0 = true }
    #expect(try await router.transcribe([0.1]) == "breeze result")
    engine.withLock { $0 = .senseVoice }
    #expect(try await router.transcribe([0.1]) == "sv")
    #expect(try await router.preview([0.1]) == .text("sv"))
    #expect(makeCalls.withLock { $0 } == 1)
}

/// A SenseVoice backend whose `unload` or first `transcribe` blocks until the test opens the gate,
/// so a request stays suspended at a known point without wall-clock sleeps.
private final class GatedSenseVoiceBackend: OfflineSenseVoiceBackend, @unchecked Sendable {
    let events: LockedBox<[String]>
    let svLoaded: LockedBox<Bool>
    let blockUnload: DispatchSemaphore?
    let blockFirstRun: DispatchSemaphore?
    private let runs = LockedBox(0)

    init(events: LockedBox<[String]>, svLoaded: LockedBox<Bool>, blockUnload: DispatchSemaphore? = nil, blockFirstRun: DispatchSemaphore? = nil) {
        self.events = events
        self.svLoaded = svLoaded
        self.blockUnload = blockUnload
        self.blockFirstRun = blockFirstRun
    }

    func transcribe(samples: [Float]) throws -> String {
        let run = runs.withLock { $0 += 1; return $0 }
        events.withLock { $0.append("sv.run(\(samples.count))") }
        if run == 1 { Self.wait(blockFirstRun, "first transcribe") }
        return "sv"
    }

    /// Blocks at most 600 s of real time. A mutant that never opens the gate (or a deinit unload the
    /// test never reaches) then fails the run instead of hanging it; the issue runs on the recognizer's
    /// queue, so the log shows it outside any test. The limit is longer than all the waits a test makes
    /// while its gate is closed (at most 3 × 120 s): in a full `swift test` run a test task can be
    /// frozen for 25–60 s, and a shorter limit opened the gate early and broke the event order (Z2, Z8).
    private static func wait(_ gate: DispatchSemaphore?, _ what: String) {
        guard let gate else { return }
        if gate.wait(timeout: .now() + 600) == .timedOut {
            Issue.record("GatedSenseVoiceBackend: \(what) was never released within 600 s")
        }
    }

    func unload() {
        events.withLock { $0.append("sv.unload.begin") }
        Self.wait(blockUnload, "unload")
        svLoaded.withLock { $0 = false }
        events.withLock { $0.append("sv.unload.end") }
    }
}

@Test("Z2: a SenseVoice trigger that arrives while refresh(.breeze) is still unloading SenseVoice waits for it and never ends with both backends resident")
func z2TriggerDuringSlowUnloadNeverCoLoads() async throws {
    let events = LockedBox<[String]>([])
    let engine = LockedBox<VoiceEngine>(.senseVoice)
    let svLoaded = LockedBox(false)
    let breezeHolder = LockedBox<SpyBreezeRecognizer?>(nil)
    let unloadGate = DispatchSemaphore(value: 0)
    defer { unloadGate.signal() }  // a failed #require must not leave the unload blocked
    let backends = LockedBox(0)
    let breeze = SpyBreezeRecognizer(events: events, otherLoaded: { svLoaded.withLock { $0 } })
    breezeHolder.withLock { $0 = breeze }
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in
            let breezeLoaded = breezeHolder.withLock { $0?.isLoaded ?? false }
            events.withLock { $0.append("sv.makeBackend(breezeLoaded=\(breezeLoaded))") }
            svLoaded.withLock { $0 = true }
            // Only the first backend's unload blocks; a later one unloads freely (deinit included).
            let isFirst = backends.withLock { $0 += 1; return $0 == 1 }
            return GatedSenseVoiceBackend(events: events, svLoaded: svLoaded, blockUnload: isFirst ? unloadGate : nil)
        },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let router = VoiceRecognizerRouter(
        breeze: breeze,
        senseVoice: sv,
        selectedEngine: { engine.withLock { $0 } },
        isVoiceEnabled: { true },
        isBreezeInstalled: { true }
    )
    await router.refresh()
    #expect(try await router.transcribe([0.1]) == "sv")

    // Flag off: refresh(.breeze) holds the gate and blocks inside the SenseVoice unload.
    engine.withLock { $0 = .breeze }
    let off = Task { await router.refresh() }
    try #require(try await waitUntil(timeout: .seconds(120)) { events.withLock { $0 }.contains("sv.unload.begin") })

    // Flag on again and a trigger while that refresh is in flight: the trigger must queue.
    engine.withLock { $0 = .senseVoice }
    let trigger = Task { try await router.transcribe([0.1]) }
    let queued = try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 1 }
    unloadGate.signal()
    #expect(try await trigger.value == "sv")
    await off.value

    let timeline = events.withLock { $0 }
    #expect(queued, "the trigger did not wait behind the refresh: \(timeline)")
    #expect(!timeline.contains("breeze.load(otherLoaded=true)"), "\(timeline)")
    #expect(!timeline.contains("sv.makeBackend(breezeLoaded=true)"), "\(timeline)")
    #expect(!(breeze.isLoaded && sv.isLoaded), "\(timeline)")
    // Positive control: the newest choice (SenseVoice) wins and its trigger ran.
    #expect(sv.isLoaded)
    #expect(!breeze.isLoaded)
}

@Test("Z2: requests queued behind the gate holder run in arrival order; a third request never overtakes the second")
func z2GateHandsOffToOldestWaiter() async throws {
    let events = LockedBox<[String]>([])
    let runGate = DispatchSemaphore(value: 0)
    defer { runGate.signal() }  // a failed #require must not leave the backend blocked
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { .simplifiedCN },
        converterProvider: { .empty },
        makeBackend: { _, _, _ in GatedSenseVoiceBackend(events: events, svLoaded: LockedBox(true), blockFirstRun: runGate) },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let router = VoiceRecognizerRouter(
        breeze: SpyBreezeRecognizer(),
        senseVoice: sv,
        selectedEngine: { .senseVoice },
        isVoiceEnabled: { true },
        isBreezeInstalled: { false }
    )

    let first = Task { try await router.transcribe([Float](repeating: 0.1, count: 1)) }
    try #require(try await waitUntil(timeout: .seconds(120)) { events.withLock { $0 }.contains("sv.run(1)") })
    let second = Task { try await router.transcribe([Float](repeating: 0.1, count: 2)) }
    try #require(try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 1 })
    let third = Task { try await router.transcribe([Float](repeating: 0.1, count: 3)) }
    try #require(try await waitUntilAsync(timeout: .seconds(120)) { await router.gateWaiterCount() == 2 })

    runGate.signal()
    _ = try await (first.value, second.value, third.value)
    #expect(events.withLock { $0 }.filter { $0.hasPrefix("sv.run") } == ["sv.run(1)", "sv.run(2)", "sv.run(3)"])
    #expect(await router.gateWaiterCount() == 0)
}

private func waitUntilAsync(timeout: Duration, _ condition: @Sendable () async -> Bool) async throws -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now + timeout
    while clock.now < deadline {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

@Test("Z11: the SenseVoice backend factory hands sherpa-onnx exactly SenseVoiceBackendConfig.evaluated (4 threads, zh, ITN on) and the checked file paths")
func z11FactoryPassesEvaluatedConfigToSherpa() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-z11-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let lib = dir.appendingPathComponent("lib.dylib"), model = dir.appendingPathComponent("model.int8.onnx"), tokens = dir.appendingPathComponent("tokens.txt")
    for url in [lib, model, tokens] { try Data([1]).write(to: url) }

    struct Call: Equatable { let lib, model, tokens: String; let threads: Int32; let language: String; let itn: Bool }
    let calls = LockedBox<[Call]>([])
    _ = try SenseVoiceRecognizer.makeCheckedBackend(lib, model, tokens) { l, m, t, threads, language, itn in
        calls.withLock { $0.append(Call(lib: l, model: m, tokens: t, threads: threads, language: language, itn: itn)) }
        return FakeSenseVoiceBackend(behavior: .text(""), onUnload: {})
    }
    // Literal values, not `.evaluated`, so a change to the constant itself also fails here.
    #expect(calls.withLock { $0 } == [Call(lib: lib.path, model: model.path, tokens: tokens.path, threads: 4, language: "zh", itn: true)])

    // Positive control: a construction error is wrapped as a redacted load failure, not swallowed.
    let error = #expect(throws: SenseVoiceFailure.self) {
        _ = try SenseVoiceRecognizer.makeCheckedBackend(lib, model, tokens) { _, _, _, _, _, _ in throw DummyError(message: "boom") }
    }
    guard case let .loadFailed(detail)? = error else {
        Issue.record("expected loadFailed, got \(String(describing: error))")
        return
    }
    #expect(detail.contains("boom"))
}

@Test("Z14: SenseVoice English is lowercased (ASCII letters only); Chinese, digits, full-width letters and punctuation are untouched")
func z14LowercaseASCIIRule() {
    #expect(SenseVoiceCasing.lowercaseASCII("KUBERNETES 的 TIMEOUT") == "kubernetes 的 timeout")
    #expect(SenseVoiceCasing.lowercaseASCII("API，OK？") == "api，ok？")
    #expect(SenseVoiceCasing.lowercaseASCII("HTTP2") == "http2")
    // Positive controls: nothing else changes.
    #expect(SenseVoiceCasing.lowercaseASCII("這個軟體的記憶體有點高") == "這個軟體的記憶體有點高")
    #expect(SenseVoiceCasing.lowercaseASCII("ＡＢＣ 123") == "ＡＢＣ 123")
    #expect(SenseVoiceCasing.lowercaseASCII("already lower") == "already lower")
}

@Test("Z14: SenseVoice lowercases after OpenCC and before FillerFilter in both scripts; Breeze output keeps its casing")
@MainActor func z14SenseVoiceOnlyLowercasingInPipeline() async throws {
    let converter = try OpenCCConverter.loadBundled()
    let script = LockedBox<VoiceOutputScript>(.traditionalTW)
    let raw = LockedBox("呃 打开 TERMINAL 的 U盘")
    let engine = LockedBox<VoiceEngine>(.senseVoice)
    let sv = SenseVoiceRecognizer(
        outputScriptProvider: { script.withLock { $0 } },
        converterProvider: { converter },
        makeBackend: { _, _, _ in
            final class Echo: OfflineSenseVoiceBackend, @unchecked Sendable {
                let raw: LockedBox<String>
                init(_ raw: LockedBox<String>) { self.raw = raw }
                func transcribe(samples: [Float]) throws -> String { raw.withLock { $0 } }
                func unload() {}
            }
            return Echo(raw)
        },
        scheduleIdle: RecordingIdleScheduler().scheduler
    )
    let breeze = SpyBreezeRecognizer()
    breeze.setNextText("OK API")
    let router = VoiceRecognizerRouter(breeze: breeze, senseVoice: sv, selectedEngine: { engine.withLock { $0 } },
                                       isVoiceEnabled: { true }, isBreezeInstalled: { true })
    let scheduler = VoiceTestScheduler()
    let host = SpyHost()
    let session = VoiceSession(recorder: SpyRecorder(), recognizer: router, isAvailable: { true },
                               schedule: { scheduler.schedule($0, $1) }, now: { scheduler.now })
    session.host = host
    func speak() async {
        session.handle(.triggerDown)
        scheduler.advance(0.4)
        session.handle(.triggerUp)
        await session.settle()
        scheduler.advance(2.1)
    }

    // zh-TW: OpenCC still sees "U盘" (so it becomes 隨身碟), then FillerFilter drops 呃.
    await speak()
    // zh-CN pass-through is lowercased too.
    script.withLock { $0 = .simplifiedCN }
    raw.withLock { $0 = "这个 API 的 TIMEOUT" }
    await speak()
    // The preview path uses the same post-processing.
    #expect(try await sv.previewTranscribe([0.1]) == "这个 api 的 timeout")
    // Positive control: Breeze output on the same router and session keeps its casing.
    engine.withLock { $0 = .breeze }
    await speak()

    #expect(host.inserted == ["開啟 terminal 的 隨身碟", "这个 api 的 timeout", "OK API"])
}

@Test("Z12: the IME's `error shown:` log line rewrites the home path to ~ like InspectorFeed (positive control: a path-free message is kept)")
func z12ErrorShownLineIsRedacted() {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    #expect(VoicePrivacyLog.errorShownEvent("辨識失敗：找不到 \(home)/Library/x.dylib") == "error shown: 辨識失敗：找不到 ~/Library/x.dylib")
    #expect(VoicePrivacyLog.errorShownEvent("辨識失敗：" + "/Users" + "/fixture/a.onnx") == "error shown: 辨識失敗：~/a.onnx")
    #expect(VoicePrivacyLog.errorShownEvent("辨識逾時") == "error shown: 辨識逾時")
}
