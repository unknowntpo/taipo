import Foundation
import Testing
import TaipoCore
@testable import TaipoIME
@testable import TaipoVoiceIPC
import TaipoVoice

// Spec 037 Stage 1: the iOS voice round trip on macOS, with a fake App Group container, a fake
// clock, a fake recorder, a fake recognizer and a fake URL opener (Behavior 10).
// Every text below is an illustration (示意), never user speech or a real recognition result.

// MARK: - Fakes

/// The App Group container in memory; counts every access (IV2).
final class MemoryContainer: VoiceContainer {
    var files: [String: Data] = [:]
    var reads = 0, writes = 0, removes = 0
    var readNames: [String] = []
    /// Every write and remove in order, e.g. "write command.json".
    var journal: [String] = []
    func read(_ name: String) -> Data? { reads += 1; readNames.append(name); return files[name] }
    func write(_ name: String, _ data: Data) throws { writes += 1; files[name] = data; journal.append("write \(name)") }
    func remove(_ name: String) { 
        removes += 1
        guard !stuck.contains(name) else { return }
        files[name] = nil
        journal.append("remove \(name)")
        didRemove(name)
    }
    func names() -> [String] { Array(files.keys) }
    var accesses: Int { reads + writes + removes }
    /// Files that cannot be deleted.
    var stuck: Set<String> = []
    /// Runs after a file was deleted: what another keyboard does at that moment.
    var didRemove: (String) -> Void = { _ in }
}

private final class WeakKeyboard { weak var value: KeyboardVoiceController? }

final class FakeNotifier: VoiceNotifier {
    var posted: [VoiceSignal] = []
    func post(_ signal: VoiceSignal) { posted.append(signal) }
}

final class FakeClock {
    var now: Double = 0
}

/// Captures `seconds` of audio per recording.
final class PhoneRecorder: VoiceAudioRecorder {
    var seconds: Double
    var starts = 0, stops = 0, sessionEnds = 0, standbyPrepares = 0
    var failStart = false
    var failStandby = false
    var liveSamples: [Float] = []
    var level: Double = 0
    /// Records "recorder stop" and "recorder end" in order with the container's journal (IV56).
    var journal: (String) -> Void = { _ in }
    init(seconds: Double = 1.0) { self.seconds = seconds }
    func start() throws {
        if failStart { throw CocoaError(.featureUnsupported) }
        starts += 1
    }
    func prepareStandby() throws {
        if failStandby { throw CocoaError(.featureUnsupported) }
        standbyPrepares += 1
        journal("recorder standby")
    }
    func stop() -> [Float] {
        stops += 1
        journal("recorder stop")
        return Array(repeating: 0, count: Int((seconds * VoiceTiming.sampleRate).rounded()))
    }
    func endSession() { sessionEnds += 1; journal("recorder end") }
    func snapshotSamples() -> [Float] { liveSamples }
    func currentLevel() -> Double { level }
}

final class FakeTranscriber: VoiceTranscriber {
    enum Mode { case text(String), fail }
    var mode: Mode
    var calls = 0
    /// When true, completions wait for `finish()` (an asynchronous recognizer).
    var deferred = false
    private var pending: [() -> Void] = []
    init(_ mode: Mode) { self.mode = mode }
    func finish() { let work = pending; pending = []; work.forEach { $0() } }
    func finishOne() { if !pending.isEmpty { pending.removeFirst()() } }
    func transcribe(_ samples: [Float], completion: @escaping (Result<String, VoiceRecognitionError>) -> Void) {
        calls += 1
        if deferred {
            let mode = mode
            pending.append {
                switch mode {
                case let .text(t): completion(.success(t))
                case .fail: completion(.failure(.modelUnavailable))
                }
            }
            return
        }
        switch mode {
        case let .text(t): completion(.success(t))
        case .fail: completion(.failure(.modelUnavailable))
        }
    }
}

final class FixedResolver: ReturnTargetResolver {
    var value: ReturnTarget
    init(_ value: ReturnTarget) { self.value = value }
    func target() -> ReturnTarget { value }
}

func throwawayDefaults() -> UserDefaults {
    // An absolute-path suite keeps the plist in the temporary directory, not ~/Library/Preferences.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-ios-voice-tests")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return UserDefaults(suiteName: dir.appendingPathComponent(UUID().uuidString).path)!
}

/// One keyboard and one main app sharing one container, as on the phone.
final class Harness {
    let container = MemoryContainer()
    lazy var store = VoiceStore(container: container)
    let clock = FakeClock()
    let keyboardNotifier = FakeNotifier()
    let appNotifier = FakeNotifier()
    let recorder: PhoneRecorder
    let transcriber: FakeTranscriber
    var hasFullAccess = true
    var containerAvailable = true
    var s2Enabled = false
    var pipActive = false
    var microphoneGranted = true
    var modelReady = true
    var microphoneRequests = 0
    var responders: [ResponderKind] = [.other, .scene, .application]
    var storeCalls = 0
    var keyboardOpens: [(OpenRoute, URL)] = []
    var appOpens: [URL] = []
    var openSucceeds = true
    var inserted: [String] = []
    var unloads = 0
    var foreground = true
    var backgroundTasks = 0
    /// When set, the microphone prompt waits for `grantMicrophone()` (IV62).
    var microphonePromptOpen = false
    private var microphoneWaiters: [(Bool) -> Void] = []
    func grantMicrophone() { let w = microphoneWaiters; microphoneWaiters = []; w.forEach { $0(microphoneGranted) } }
    /// Answers only the oldest open prompt (Spec 056 CC10: a revoked reply arriving before the new one).
    func answerOldestMicrophonePrompt() { guard !microphoneWaiters.isEmpty else { return }; microphoneWaiters.removeFirst()(microphoneGranted) }
    /// The field takes no voice text: a password field (IV69).
    var fieldIsSecure = false
    /// The field becomes a password field after `mayInsert`: the outlet refuses the text (IV71).
    var fieldRefuses = false
    /// The identifier of the field that has the focus. Nil: the host tells none.
    var field: UUID? = UUID()
    /// Runs after the host told its identifier; the keyboard still holds that answer.
    var didTellField: () -> Void = {}
    /// Runs after the keyboard compared the fields and before the text is written (IV77).
    var beforeWrite: () -> Void = {}
    var onDiagnostic: (KeyboardVoiceDiagnosticEvent) -> Void = { _ in }
    /// The keyboard holds keys that are not sent yet.
    var hasDraft = false
    /// Keyboard events in order: "commit", "insert".
    var keyboardEvents: [String] = []
    var logs: [String] = []
    var ids = ["S1", "S2", "S3", "S4", "S5"]
    let resolver: ReturnTargetResolver
    lazy var keyboard = makeKeyboard()
    /// A keyboard controller; a fresh `memory` stands for a new keyboard process.
    func makeKeyboard(memory: KeyboardVoiceMemory = KeyboardVoiceMemory()) -> KeyboardVoiceController {
        let made = WeakKeyboard()
        let keyboard = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
        hasFullAccess: { [unowned self] in hasFullAccess },
        store: { [unowned self] in storeCalls += 1; return containerAvailable ? store : nil },
        s2Enabled: { [unowned self] in s2Enabled },
        now: { [unowned self] in clock.now },
        newSessionID: { [unowned self] in ids.removeFirst() },
        responders: { [unowned self] in responders },
        open: { [unowned self] route, url in keyboardOpens.append((route, url)) },
        notifier: keyboardNotifier,
        document: { [unowned self] in
            defer { didTellField() }
            return field
        },
        insert: { [unowned self] text, into in
            beforeWrite()
            // The last question of the outlet, as in `performVoiceInsert`.
            guard !fieldRefuses, into == nil || into == field, made.value?.mayStillWrite == true else { return false }
            inserted.append(text)
            keyboardEvents.append("insert")
            return true
        },
        commitComposition: { [unowned self] in keyboardEvents.append("commit \(container.files[VoiceStore.File.command] == nil)") },
        log: { [unowned self] in logs.append($0) },
        mayInsert: { [unowned self] in !fieldIsSecure },
        hasDraft: { [unowned self] in hasDraft },
        onDiagnostic: { [unowned self] in onDiagnostic($0) }
        ), memory: memory)
        made.value = keyboard
        return keyboard
    }
    lazy var app = VoiceSessionController(environment: VoiceAppEnvironment(
        store: containerAvailable ? store : nil,
        recorder: recorder,
        transcriber: transcriber,
        postProcess: postProcess,
        now: { [unowned self] in clock.now },
        notifier: appNotifier,
        resolver: resolver,
        open: { [unowned self] url, done in
            appOpens.append(url)
            container.journal.append("open \(url.absoluteString)")
            done(openSucceeds)
        },
        s2Enabled: { [unowned self] in s2Enabled },
        requestMicrophone: { [unowned self] done in
            microphoneRequests += 1
            if microphonePromptOpen { microphoneWaiters.append(done) } else { done(microphoneGranted) }
        },
        log: { [unowned self] in logs.append($0) },
        unloadModel: { [unowned self] in unloads += 1 },
        isForeground: { [unowned self] in foreground },
        beginBackgroundTask: { [unowned self] in
            backgroundTasks += 1
            container.journal.append("bg begin")
            return { [unowned self] in container.journal.append("bg end") }
        },
        isPiPActive: { [unowned self] in pipActive },
        isModelReady: { [unowned self] in modelReady }
    ))
    let postProcess: (String) -> String

    init(recognizer: FakeTranscriber.Mode = .text("示意文字"), seconds: Double = 1.0,
         resolver: ReturnTargetResolver = FixedResolver(.url(URL(string: "mobilenotes://")!)),
         postProcess: @escaping (String) -> String = { FillerFilter.clean($0) }) {
        recorder = PhoneRecorder(seconds: seconds)
        transcriber = FakeTranscriber(recognizer)
        let container = container
        recorder.journal = { [unowned container] in container.journal.append($0) }
        self.resolver = resolver
        self.postProcess = postProcess
    }

    /// Puts a result of `session`, created `age` seconds ago, in the container.
    func placeResult(session: String, age: Double, text: String = "示意結果") throws {
        try store.write(VoiceResult(session: session, text: text, createdAt: clock.now - age))
    }

    /// Makes the keyboard remember `session` as the one it started last.
    func keyboardStarts(_ session: String) {
        ids = [session] + ids
        keyboard.viewWillAppear()
        keyboard.voiceKeyTapped()
        keyboard.viewDidDisappear()
        keyboardOpens.removeAll()
    }

    /// Makes the keyboard the one where the user finished `session`, with 「完成」, in the field of now. It stays up.
    func keyboardFinishes(_ session: String) throws {
        try store.write(VoiceState(code: .recording, session: session, heartbeat: clock.now))
        keyboard.viewWillAppear()
        keyboard.voiceKeyTapped()
        #expect(store.command == VoiceCommand(action: .stop, session: session, createdAt: clock.now), "precondition: finished on the keyboard")
        try store.write(VoiceState(code: .ready, session: session, heartbeat: clock.now))
    }

    func run(_ step: String, inForeground: Bool = true) {
        switch step {
        case "start": app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
        case "startBackground": app.handle(url: VoiceURL.start(session: "S1"), inForeground: false)
        case "stop": app.stopTapped()
        case "interrupt": app.interrupted()
        case "tick": app.tick()
        case "endS2": app.endS2Session()
        default:
            if step.hasPrefix("advance:"), let s = Double(step.dropFirst(8)) { clock.now += s; return }
            Issue.record("unknown step \(step)")
        }
    }
}

// MARK: - Case files

struct IOSVoiceCase: Sendable, CustomTestStringConvertible {
    let id: String, name: String
    let strings: [String: String]
    let numbers: [String: Double]
    let flags: [String: Bool]
    let steps: [String]
    var testDescription: String { "\(id) \(name)" }

    func string(_ key: String) -> String? { strings[key] }

    static func load(_ file: String, kind: String? = nil) -> [IOSVoiceCase] {
        guard let url = Bundle.module.url(forResource: file, withExtension: "json", subdirectory: "Cases"),
              let data = try? Data(contentsOf: url),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.filter { kind == nil || $0["kind"] as? String == kind }.map { row in
            var strings: [String: String] = [:], numbers: [String: Double] = [:], flags: [String: Bool] = [:]
            for (k, v) in row {
                if let s = v as? String { strings[k] = s }
                else if let n = v as? NSNumber {
                    if CFGetTypeID(n) == CFBooleanGetTypeID() { flags[k] = n.boolValue } else { numbers[k] = n.doubleValue }
                }
            }
            return IOSVoiceCase(id: strings["id"] ?? "?", name: strings["name"] ?? "?", strings: strings,
                                numbers: numbers, flags: flags, steps: row["steps"] as? [String] ?? [])
        }
    }
}

@Test("IV6/IV9/IV10/IV11/IV12/IV40/IV44/IV45/IV54/IV75: the result case file loads with both sides of every boundary")
func iosResultCaseFileLoads() {
    let cases = IOSVoiceCase.load("ios-voice-result-cases")
    #expect(cases.count == 18)
    let ages = Set(cases.compactMap { $0.numbers["age"] })
    #expect(ages.isSuperset(of: [119.9, 120.1, 599.9, 600.1]))
}

@Test("IV4/IV15-IV20/IV37/IV48/IV59: the session case file loads with both sides of every boundary")
func iosSessionCaseFileLoads() {
    let cases = IOSVoiceCase.load("ios-voice-session-cases")
    #expect(cases.count == 29)
    #expect(Set(cases.compactMap { $0.numbers["recordSeconds"] }) == [0.49, 0.499, 0.4999375, 0.5, 0.501, 0.51])
    #expect(Set(cases.compactMap { $0.numbers["heartbeatAge"] }).isSuperset(of: [4.9, 5.1]))
}

@Test("IV6, IV9-IV12, IV40, IV44, IV45, IV54, IV75: keyboard result handling", arguments: IOSVoiceCase.load("ios-voice-result-cases"))
func iosResultCase(_ c: IOSVoiceCase) throws {
    let h = Harness()
    h.clock.now = 1000
    if let latest = c.string("latest") { h.keyboardStarts(latest) }
    try h.placeResult(session: try #require(c.string("resultSession")), age: try #require(c.numbers["age"]))
    let readsBefore = h.container.reads
    /// The user finished `latest` on the keyboard; the result comes after that.
    func finish() throws {
        h.store.removeResult()
        try h.keyboardFinishes(try #require(c.string("latest")))
        try h.placeResult(session: try #require(c.string("resultSession")), age: try #require(c.numbers["age"]))
    }
    switch try #require(c.string("event")) {
    case "tapLater", "refreshLater":
        // OD18: the button is shown at 200 s; the clock then runs to `age` while the keyboard stays up.
        try h.placeResult(session: c.string("resultSession")!, age: 200)
        h.keyboard.viewWillAppear()
        #expect(h.keyboard.banner == .insertResult, "precondition: the button is shown")
        h.clock.now += c.numbers["age"]! - 200
        if c.string("event") == "tapLater" { h.keyboard.insertButtonTapped() } else { h.keyboard.refreshStatus() }
    case "appear": h.keyboard.viewWillAppear()
    case "tap":
        h.keyboard.viewWillAppear()
        #expect(h.keyboard.banner == .insertResult, "precondition: the button is shown")
        h.keyboard.insertButtonTapped()
    case "finishedSignal":
        try finish()
        h.keyboard.resultReadySignal()
    case "signalThenAppear":
        try finish()
        h.keyboard.resultReadySignal()
        h.keyboard.viewDidDisappear()
        h.keyboard.viewWillAppear()
    case "appearThenSignal":
        try finish()
        h.keyboard.viewDidDisappear()
        h.keyboard.viewWillAppear()
        h.keyboard.resultReadySignal()
        #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult, "only the button")
        h.keyboard.insertButtonTapped()
    case "hiddenSignal":
        h.keyboard.resultReadySignal()
        #expect(h.container.reads == readsBefore, "a hidden keyboard reads nothing")
    case "visibleSignal":
        try finish()
        #expect(h.inserted.isEmpty, "precondition: nothing goes in before the signal")
        h.keyboard.resultReadySignal()
    case "voiceKey":
        h.keyboard.viewWillAppear()
        #expect(h.keyboard.banner == .insertResult, "precondition: the old result is offered")
        h.container.journal.removeAll()
        h.keyboard.voiceKeyTapped()
        #expect(h.container.journal.first == "write command.json" && !h.container.journal.contains("remove result.json"))
        #expect(h.keyboardOpens.count == 1, "the new session starts")
    default: Issue.record("unknown event")
    }
    #expect(h.inserted.count == Int(c.numbers["expectInserts"] ?? -1))
    #expect((h.store.result != nil) == c.flags["expectKept"])
    #expect((h.keyboard.banner == .insertResult) == c.flags["expectButton"])
}

@Test("IV4, IV15-IV19, IV37, IV59: main app session states", arguments: IOSVoiceCase.load("ios-voice-session-cases", kind: "app"))
func iosSessionAppCase(_ c: IOSVoiceCase) throws {
    let mode: FakeTranscriber.Mode = c.string("recognizer") == "fail" ? .fail : .text(c.string("recognizer") ?? "示意文字")
    let h = Harness(recognizer: mode, seconds: c.numbers["recordSeconds"] ?? 1.0)
    h.s2Enabled = c.flags["s2"] ?? false
    h.microphoneGranted = c.flags["mic"] ?? true
    for step in c.steps { h.run(step) }
    let state = try #require(h.store.state)
    #expect(state.code.rawValue == c.string("expectState"))
    if let starts = c.numbers["expectStarts"] { #expect(h.recorder.starts == Int(starts)) }
    if let result = c.flags["expectResult"] { #expect((h.store.result != nil) == result) }
    if let s2 = c.flags["expectS2"] { #expect((h.store.s2 != nil) == s2) }
    if let beat = c.numbers["expectHeartbeat"] { #expect(state.heartbeat == beat) }
    if let opens = c.numbers["expectAppOpens"] { #expect(h.appOpens.count == Int(opens)) }
    if state.code == .recording { #expect(state.session == "S1") }
}

@Test("IV20, IV37: keyboard banner from state.json", arguments: IOSVoiceCase.load("ios-voice-session-cases", kind: "keyboard"))
func iosSessionKeyboardCase(_ c: IOSVoiceCase) throws {
    let h = Harness()
    h.clock.now = 1000
    let code = try #require(VoiceStateCode(rawValue: c.string("stateCode") ?? ""))
    if c.string("stateSession") == "latest" { h.keyboardStarts("S0"); h.container.files[VoiceStore.File.command] = nil }
    let stateSession: String? = c.string("stateSession") == "none" ? nil : "S0"
    try h.store.write(VoiceState(code: code, session: stateSession, heartbeat: h.clock.now - (c.numbers["heartbeatAge"] ?? 0)))
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    let expected: KeyboardVoiceBanner = switch c.string("expectBanner") {
    case "recording": .recording
    case "recognizing": .recognizing
    case "interrupted": .interrupted
    case "error": .error(code)
    default: .none
    }
    #expect(h.keyboard.banner == expected)
    if let opens = c.numbers["expectOpens"] {
        let latestBefore = h.keyboard.latestSession
        h.keyboard.voiceKeyTapped()
        #expect(h.keyboardOpens.count == Int(opens))
        if c.flags["expectStop"] == true {
            #expect(h.store.command?.action == .stop && h.store.command?.session == "S0", "the voice key stops the live session")
            #expect(h.keyboardNotifier.posted == [.commandReady])
            #expect(h.keyboard.latestSession == "S0", "the stopped session is the latest")
        } else if opens == 0 {
            #expect(h.store.command == nil, "no command while a session is in progress")
            #expect(h.keyboard.latestSession == latestBefore)
        }
    }
}

// MARK: - Behavior

@Test("IV1: typing baseline — K1-K5 hold; .left/.right reach the host with an empty buffer, stay inside a composition")
func iv1TypingBaselineAndArrows() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    keyboard.press(.left)
    keyboard.press(.right)
    #expect(target.log == ["cursor -1", "cursor 1"])
    for key in parseKeys("ji3") { keyboard.press(key) }
    target.log.removeAll()
    keyboard.press(.left)
    #expect(!target.log.contains { $0.hasPrefix("cursor") }, "inside a composition the arrow stays in Taipo")
    #expect(target.marked == "我")
}

@Test("IV2: without Full Access the voice key explains, opens nothing and touches no App Group file")
func iv2NoFullAccess() {
    let h = Harness()
    h.hasFullAccess = false
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboard.banner == .needsFullAccess)
    #expect(h.keyboardOpens.isEmpty)
    #expect(h.storeCalls == 0 && h.container.accesses == 0)
    // Positive control: with Full Access the same tap opens the app once.
    h.hasFullAccess = true
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.count == 1)
}

@Test("IV3: the voice key commits the composition, writes start with a new session ID and opens that session's URL")
func iv3Start() throws {
    let h = Harness()
    h.clock.now = 42
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    let command = try #require(h.store.command)
    #expect(command == VoiceCommand(action: .start, session: "S1", createdAt: 42))
    #expect(h.keyboardOpens.map(\.1) == [VoiceURL.start(session: "S1")])
    #expect(VoiceURL.startSession(in: h.keyboardOpens[0].1) == "S1")
    #expect(h.keyboard.latestSession == "S1")
    #expect(h.keyboardEvents == ["commit true"], "the composition is committed before the command is written")
    let json = String(decoding: try #require(h.container.files[VoiceStore.File.command]), as: UTF8.self)
    #expect(!json.contains("document") && !json.contains("field"), "no text field identity (OD8)")
}

@Test("IV3: a composition ㄋㄧˇ is sent to the host before voice starts")
func iv3CommitsComposition() throws {
    let target = FakeTarget()
    let keyboard = try bridge(target)
    for key in parseKeys("su3") { keyboard.press(key) }
    #expect(!target.marked.isEmpty && target.text.isEmpty, "precondition: composing")
    keyboard.commitComposition()
    #expect(!target.text.isEmpty && target.marked.isEmpty)
}

@Test("IV5: stop writes s2twp-then-FillerFilter text for the command's session, signals once, ends in ready")
func iv5RecognitionAndPostProcessing() throws {
    let converter = try OpenCCConverter.bundled()
    let pipeline = VoicePostProcess.compose(s2twp: { converter.convert($0, script: .traditionalTW) },
                                            clean: FillerFilter.clean)
    let raw = "嗯，这个软件"
    let h = Harness(recognizer: .text(raw), postProcess: pipeline)
    h.run("start")
    h.run("stop")
    let result = try #require(h.store.result)
    #expect(result.text == FillerFilter.clean(converter.convert(raw, script: .traditionalTW)))
    #expect(result.text == "這個軟體")
    #expect(result.session == "S1")
    #expect(h.appNotifier.posted == [.resultReady])
    #expect(h.store.state?.code == .ready)
    // Order: s2twp runs first, then clean.
    let order = VoicePostProcess.compose(s2twp: { $0 + "s" }, clean: { $0 + "c" })
    #expect(order("x") == "xsc")
    #expect(RecognizerSettings.mvp == RecognizerSettings(provider: "cpu", threads: 4, language: "zh", useITN: true))
}

@Test("IV6: a result goes in by itself only into the field where the user finished it; elsewhere the button offers it")
func iv6OnlyTheFieldOfTheFinish() throws {
    for moves in [false, true] {
        let h = Harness()
        try h.keyboardFinishes("A")
        try h.placeResult(session: "A", age: 3)
        if moves { h.field = UUID() }
        h.keyboard.resultReadySignal()
        #expect(h.inserted == (moves ? [] : ["示意結果"]))
        #expect((h.store.result != nil) == moves)
        #expect(h.keyboard.banner == (moves ? .insertResult : .none))
        h.keyboard.insertButtonTapped()
        h.keyboard.insertButtonTapped()
        #expect(h.inserted == ["示意結果"], "moves \(moves): once, by the button after a move")
        #expect(h.store.result == nil && h.keyboard.banner == .none)
    }
}

@Test("IV75: after 「完成」 on the keyboard, another field, no identifier or a keyboard that came back leaves the result to the button",
      arguments: ["another field", "no identifier now", "no identifier at the finish", "the keyboard came back in the same field"])
func iv75NotSurelyTheSameField(_ what: String) throws {
    let h = Harness()
    let field = h.field
    if what == "no identifier at the finish" { h.field = nil }
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    let result = h.store.result
    switch what {
    case "another field": h.field = UUID()
    case "no identifier now": h.field = nil
    case "no identifier at the finish": h.field = field
    default:
        h.keyboard.viewDidDisappear()
        h.keyboard.viewWillAppear()
    }
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == result && h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil && h.keyboard.banner == .none, "the button inserts it")
}

@Test("IV75: no identifier at the finish and none now are not the same field")
func iv75TwoUnknownFieldsAreNotTheSame() throws {
    let h = Harness()
    h.field = nil
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
}

@Test("IV75: a recording that ended without 「完成」 on the keyboard is left to the button, also when the field never changed",
      arguments: ["stop", "limit", "interrupt", "keyboard"], [false, true])
func iv75EndedElsewhere(_ end: String, s2: Bool) throws {
    let h = Harness()
    h.s2Enabled = s2
    // A finish before this one in the same field: it must not count for the next recording.
    try h.keyboardFinishes("S0")
    if s2 { try h.store.write(VoiceS2Session(session: "S0", startedAt: h.clock.now, heartbeat: h.clock.now)) }
    h.keyboard.voiceKeyTapped()
    let session = try #require(h.store.command?.session)
    #expect(h.store.command?.action == .start && h.keyboard.latestSession == session)
    h.app.handle(url: VoiceURL.start(session: session), inForeground: true)
    #expect(h.app.recordingSession == session)
    h.keyboard.refreshStatus()
    switch end {
    case "stop": h.app.stopTapped()
    case "interrupt": h.app.interrupted()
    case "limit":
        h.clock.now += VoiceTiming.s1MaximumSeconds
        h.app.tick()
    default:
        h.keyboard.voiceKeyTapped()
        h.app.commandSignal(inForeground: false)
    }
    #expect(h.store.result?.session == session, "precondition: a result")
    h.keyboard.resultReadySignal()
    if end == "keyboard" {
        #expect(h.inserted.count == 1 && h.store.result == nil, "control: finished on the keyboard")
    } else {
        #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
        h.keyboard.insertButtonTapped()
        #expect(h.inserted.count == 1 && h.store.result == nil)
    }
}

/// Two keyboards of one process, both sure they are on screen: iOS does not always tell the older one that it went away.
private func twoKeyboards(_ h: Harness, s2Enabled: Bool = false) -> (a: KeyboardVoiceController, b: KeyboardVoiceController, inA: () -> [String], inB: () -> [String]) {
    var inA: [String] = [], inB: [String] = []
    let fieldA = UUID(), fieldB = UUID(), memory = KeyboardVoiceMemory()
    func make(_ field: UUID, _ write: @escaping (String) -> Void) -> KeyboardVoiceController {
        KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
            hasFullAccess: { true }, store: { h.store }, s2Enabled: { s2Enabled }, now: { h.clock.now },
            newSessionID: { "S" }, responders: { [.application] }, open: { _, _ in }, notifier: FakeNotifier(),
            document: {
                defer { h.didTellField() }
                return field
            }, insert: { text, into in
                guard into == nil || into == field else { return false }
                write(text)
                return true
            }, commitComposition: {}), memory: memory)
    }
    return (make(fieldA) { inA.append($0) }, make(fieldB) { inB.append($0) }, { inA }, { inB })
}

@Test("IV76: started in A, finished in B: the text goes into B once, whichever keyboard hears of it first",
      arguments: ["B comes up", "B was up before A and hears nothing", "「完成」 in A too, before B"], [true, false])
func iv76StartedInAFinishedInB(how: String, olderFirst: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h)
    if how != "B comes up" { b.viewWillAppear() }
    a.viewWillAppear()
    a.voiceKeyTapped()
    #expect(h.store.command?.action == .start, "precondition")
    try h.store.write(VoiceState(code: .recording, session: "S", heartbeat: h.clock.now))
    if how == "B comes up" { b.viewWillAppear() }
    if how == "「完成」 in A too, before B" { a.voiceKeyTapped() }
    b.voiceKeyTapped()
    #expect(h.store.command?.action == .stop)
    try h.placeResult(session: "S", age: 1)
    for keyboard in olderFirst ? [a, b, a] : [b, a, b] { keyboard.resultReadySignal() }
    #expect(inB() == ["示意結果"] && inA().isEmpty)
    #expect(h.store.result == nil)
}

@Test("IV76: finished in A, then B appears: neither takes the result by itself, the button in B inserts it once", arguments: [true, false])
func iv76FinishedInAThenB(olderFirst: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h)
    a.viewWillAppear()
    try h.store.write(VoiceState(code: .recording, session: "S", heartbeat: h.clock.now))
    a.voiceKeyTapped()
    b.viewWillAppear()
    try h.placeResult(session: "S", age: 1)
    for keyboard in olderFirst ? [a, b] : [b, a] { keyboard.resultReadySignal() }
    #expect(inA().isEmpty && inB().isEmpty && h.store.result != nil)
    #expect(b.banner == .insertResult)
    b.insertButtonTapped()
    a.resultReadySignal()
    a.insertButtonTapped()
    #expect(inB() == ["示意結果"] && inA().isEmpty && h.store.result == nil)
}

/// iOS does not always tell a keyboard that the user is back in its app.
@Test("IV76: A, then B came up, and the user is back in A, which hears nothing of it: finished in A, two recordings go into A by themselves, once each",
      arguments: [true, false], [true, false])
func iv76FinishedInTheOlderKeyboard(standby: Bool, olderFirst: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h, s2Enabled: standby)
    a.viewWillAppear()
    b.viewWillAppear()
    for round in 1 ... 2 {
        let session = "S\(round)"
        if standby { try h.store.write(VoiceS2Session(session: "S0", startedAt: h.clock.now, heartbeat: h.clock.now)) }
        try h.store.write(VoiceState(code: .recording, session: session, heartbeat: h.clock.now))
        a.voiceKeyTapped()
        #expect(h.store.command == VoiceCommand(action: .stop, session: session, createdAt: h.clock.now), "precondition")
        try h.store.write(VoiceState(code: .ready, session: session, heartbeat: h.clock.now))
        try h.placeResult(session: session, age: 1, text: session)
        for keyboard in olderFirst ? [a, b, a] : [b, a, b] {
            keyboard.refreshStatus()
            keyboard.resultReadySignal()
        }
        #expect(inA() == Array(["S1", "S2"].prefix(round)) && inB().isEmpty, "recording \(round)")
        #expect(h.store.result == nil && a.banner == .none && b.banner == .none, "recording \(round)")
    }
}

@Test("IV76: finished in A, the older keyboard: after B came up, or after A went away and came back, nothing goes in by itself",
      arguments: [true, false], [true, false])
func iv76FinishedInTheOlderKeyboardThenLeft(bComesUp: Bool, olderFirst: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h)
    a.viewWillAppear()
    b.viewWillAppear()
    try h.store.write(VoiceState(code: .recording, session: "S", heartbeat: h.clock.now))
    a.voiceKeyTapped()
    if bComesUp {
        b.viewWillAppear()
    } else {
        a.viewDidDisappear()
        a.viewWillAppear()
    }
    try h.store.write(VoiceState(code: .ready, session: "S", heartbeat: h.clock.now))
    try h.placeResult(session: "S", age: 1)
    for keyboard in olderFirst ? [a, b, a] : [b, a, b] { keyboard.resultReadySignal() }
    #expect(inA().isEmpty && inB().isEmpty && h.store.result != nil)
    let shown = bComesUp ? b : a
    #expect(shown.banner == .insertResult)
    shown.insertButtonTapped()
    #expect((bComesUp ? inB() : inA()) == ["示意結果"] && (bComesUp ? inA() : inB()).isEmpty && h.store.result == nil)
}

@Test("IV76: B comes up while the host tells A its field for 「完成」: A does not take the result by itself, also when B had come up before",
      arguments: [true, false])
func iv76AnotherKeyboardComesUpDuringTheFinish(bWasUpBefore: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h)
    a.viewWillAppear()
    if bWasUpBefore { b.viewWillAppear() }
    try h.store.write(VoiceState(code: .recording, session: "S", heartbeat: h.clock.now))
    var came = 0
    h.didTellField = {
        guard came == 0 else { return }
        came += 1
        b.viewWillAppear()
    }
    a.voiceKeyTapped()
    h.didTellField = {}
    #expect(came == 1 && h.store.command?.action == .stop, "precondition")
    try h.store.write(VoiceState(code: .ready, session: "S", heartbeat: h.clock.now))
    try h.placeResult(session: "S", age: 1)
    a.resultReadySignal()
    b.resultReadySignal()
    #expect(inA().isEmpty && inB().isEmpty && h.store.result != nil && b.banner == .insertResult)
    b.insertButtonTapped()
    a.resultReadySignal()
    #expect(inB() == ["示意結果"] && inA().isEmpty && h.store.result == nil)
}

@Test("IV77: the field changes after it was compared and before the write: the new one gets nothing, the result waits for the button")
func iv77ComparedAgainAtTheWrite() throws {
    let h = Harness()
    let first = h.field
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    let result = h.store.result
    h.beforeWrite = { h.field = UUID() }
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == result && h.keyboard.banner == .insertResult)
    #expect(!h.keyboard.memory.inserted.contains("A"))
    // What was held once never goes in by itself, not even where it was finished.
    h.beforeWrite = {}
    h.field = first
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == result)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil)
}

@Test("IV76: B comes up after A took the result and before A writes: A, whose field still answers, gets nothing; B offers the button", arguments: [false, true])
func iv76AnotherKeyboardComesUpBeforeTheWrite(bAlreadyLooked: Bool) throws {
    let h = Harness()
    let (a, b, inA, inB) = twoKeyboards(h)
    a.viewWillAppear()
    try h.store.write(VoiceState(code: .recording, session: "S", heartbeat: h.clock.now))
    a.voiceKeyTapped()
    try h.store.write(VoiceState(code: .ready, session: "S", heartbeat: h.clock.now))
    try h.placeResult(session: "S", age: 1)
    let result = h.store.result
    var came = 0
    h.container.didRemove = { name in
        guard name == VoiceStore.File.result, came == 0 else { return }
        came += 1
        b.viewWillAppear()
        if bAlreadyLooked { b.resultReadySignal() }
    }
    a.resultReadySignal()
    #expect(came == 1, "precondition: A took the result, B looked at an empty container")
    #expect(inA().isEmpty && inB().isEmpty && h.store.result == result)
    b.refreshStatus()  // the timer of the keyboard on screen
    #expect(b.banner == .insertResult)
    b.insertButtonTapped()
    a.resultReadySignal()
    #expect(inB() == ["示意結果"] && inA().isEmpty && h.store.result == nil)
}

@Test("IV75: a result that was held back once does not go in by itself when the user is back in the first field",
      arguments: ["another field", "password field", "no identifier", "draft"])
func iv75HeldOnceOnlyTheButton(_ what: String) throws {
    let h = Harness()
    let first = h.field
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    switch what {
    case "another field": h.field = UUID()
    case "password field": h.fieldIsSecure = true
    case "no identifier": h.field = nil
    default: h.hasDraft = true
    }
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult, "precondition: held back")
    h.field = first
    h.fieldIsSecure = false
    h.hasDraft = false
    h.keyboard.resultReadySignal()
    h.keyboard.refreshStatus()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"])
}

@Test("IV75: the 1 s refresh sees the result while the keyboard is elsewhere: back in the first field it does not go in by itself",
      arguments: ["the same field", "another field", "password field", "no identifier", "draft"], [false, true])
func iv75RefreshSeesTheResultFirst(_ what: String, buttonIsShown: Bool) throws {
    let h = Harness()
    let first = h.field
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    if buttonIsShown {
        h.keyboard.refreshStatus()
        #expect(h.keyboard.banner == .insertResult, "precondition: seen in the first field")
    }
    switch what {
    case "the same field": break
    case "another field": h.field = UUID()
    case "password field": h.fieldIsSecure = true
    case "no identifier": h.field = nil
    default: h.hasDraft = true
    }
    h.keyboard.refreshStatus()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult, "the refresh never inserts")
    h.field = first
    h.fieldIsSecure = false
    h.hasDraft = false
    h.keyboard.resultReadySignal()
    if what == "the same field" {
        #expect(h.inserted == ["示意結果"] && h.store.result == nil && h.keyboard.banner == .none, "control")
        return
    }
    #expect(h.inserted.isEmpty && h.store.result != nil && h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil)
}

@Test("IV75: a waiting result of another recording does not take the finish of this one away")
func iv75OtherResultKeepsTheFinish() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "OLD", age: 30, text: "舊示意")
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
    try h.placeResult(session: "A", age: 1)
    h.keyboard.resultReadySignal()
    #expect(h.inserted == ["示意結果"])
}

@Test("IV79: a draft in the keyboard: no result goes in, by itself or by the button, until the draft is sent")
func iv79DraftHoldsTheResult() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    let result = h.store.result
    h.hasDraft = true
    h.keyboard.resultReadySignal()
    h.keyboard.insertButtonTapped()
    #expect(h.inserted.isEmpty && h.store.result == result && h.keyboard.banner == .insertResult)
    h.hasDraft = false
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil)
}

/// The user finished A here; `automatic`: its result goes in by itself, else by the button.
private func writeResultOfA(_ h: Harness, automatic: Bool) throws {
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    if automatic { h.keyboard.resultReadySignal() } else { h.keyboard.insertButtonTapped() }
}

@Test("IV79: a draft that begins right before the write goes first; the result is back and waits", arguments: [true, false])
func iv79DraftRightBeforeTheWrite(automatic: Bool) throws {
    let h = Harness()
    var asked = 0
    h.beforeWrite = { asked += 1; h.hasDraft = true }
    try writeResultOfA(h, automatic: automatic)
    #expect(asked == 1, "precondition: it came to the write")
    #expect(h.inserted.isEmpty && h.store.result?.session == "A" && h.keyboard.banner == .insertResult)
    h.beforeWrite = {}
    h.hasDraft = false
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty, "held once")
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil)
}

@Test("IV80: a cancel right before the write: nothing goes in, nothing comes back", arguments: [true, false])
func iv80CancelRightBeforeTheWrite(automatic: Bool) throws {
    let h = Harness()
    var asked = 0
    h.beforeWrite = { asked += 1; h.keyboard.cancelVoiceTapped() }
    try writeResultOfA(h, automatic: automatic)
    #expect(asked == 1, "precondition: it came to the write")
    #expect(h.inserted.isEmpty && h.store.result == nil && h.keyboard.banner == .none)
    h.keyboard.resultReadySignal()
    h.keyboard.refreshStatus()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .none)
}

@Test("IV80: the records of cancelled and inserted recordings stay few, and the newest ones count")
func iv80RecordsStayFew() throws {
    let h = Harness()
    for n in 0 ..< 100 {
        try h.keyboardFinishes("C\(n)")
        h.keyboard.cancelVoiceTapped()
        try h.keyboardFinishes("I\(n)")
        try h.placeResult(session: "I\(n)", age: 1)
        h.keyboard.resultReadySignal()
    }
    #expect(h.inserted.count == 100, "precondition")
    #expect(h.keyboard.memory.inserted.count <= 32)
    for session in ["C99", "I99", "C95", "I95"] {
        try h.placeResult(session: session, age: 1)
        h.keyboard.insertButtonTapped()
        #expect(h.inserted.count == 100 && h.store.result == nil, "\(session)")
    }
    // The app: a cancel that names no recording it knows is forgotten when nothing is recognized any more.
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    try h.store.write(VoiceCommand(action: .cancel, session: "UNKNOWN", createdAt: 1))
    h.app.commandSignal(inForeground: false)
    #expect(h.app.cancelledRecognitions == ["UNKNOWN"], "precondition")
    h.transcriber.finish()
    #expect(h.app.cancelledRecognitions.isEmpty)
}

@Test("IV80: 「取消」 after 「完成」: the late text of that recording is not written, not inserted and not offered",
      arguments: ["keyboard", "app"], [false, true])
func iv80CancelDuringRecognition(from: String, s2: Bool) throws {
    let h = Harness()
    h.ids.removeFirst()  // `run("start")` is S1
    h.s2Enabled = s2
    h.transcriber.deferred = true
    h.run("start")
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    h.app.commandSignal(inForeground: false)
    #expect(h.store.state?.code == .recognizing, "precondition: the recognition runs")
    if from == "keyboard" {
        h.keyboard.cancelVoiceTapped()
        #expect(h.store.command == VoiceCommand(action: .cancel, session: "S1", createdAt: h.clock.now))
        h.app.commandSignal(inForeground: false)
    } else {
        h.app.cancelTapped()
    }
    h.transcriber.finish()
    #expect(h.store.result == nil && h.store.state?.code == .idle)
    h.keyboard.resultReadySignal()
    h.keyboard.refreshStatus()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .none)
    // The next recording is not cancelled.
    h.keyboard.voiceKeyTapped()
    if s2 { h.app.commandSignal(inForeground: false) } else { h.app.handle(url: VoiceURL.start(session: try #require(h.store.command?.session)), inForeground: true) }
    #expect(h.app.recordingSession != nil)
    h.keyboard.refreshStatus()
    h.keyboard.voiceKeyTapped()
    h.app.commandSignal(inForeground: false)
    h.transcriber.finish()
    h.keyboard.resultReadySignal()
    #expect(h.inserted.count == 1)
}

@Test("IV80: the app wrote the result before it heard of the cancel: the keyboard neither inserts nor offers it")
func iv80CancelAfterTheResultWasWritten() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    h.keyboard.cancelVoiceTapped()
    try h.placeResult(session: "A", age: 0)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == nil && h.keyboard.banner == .none)
}

@Test("IV80: 「取消」 right after a start in place names the new recording, not the one before")
func iv80CancelNamesTheRightRecording() throws {
    let h = Harness()
    h.ids.removeFirst()  // `run("start")` is S1
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    h.keyboard.viewWillAppear()
    #expect(h.keyboard.banner == .insertResult, "precondition: the first one waits")
    h.keyboard.voiceKeyTapped()
    let second = try #require(h.keyboard.latestSession)
    #expect(h.store.state?.session == "S1", "precondition: the app has not started yet")
    h.keyboard.cancelVoiceTapped()
    #expect(h.store.command?.action == .cancel && h.store.command?.session == second && second != "S1")
    h.app.commandSignal(inForeground: false)
    #expect(h.store.result?.session == "S1")
}

@Test("IV81: the first recording waits for the button; a second one that gives no text leaves it there, one with text replaces it",
      arguments: ["cancel on the keyboard", "cancel while recognizing", "cancel heard after the recognition", "cancel in the app", "failed", "empty", "text"], [false, true])
func iv81SecondRecordingAndTheWaitingResult(_ second: String, s2: Bool) throws {
    let h = Harness(recognizer: .text("第一段示意"))
    h.ids.removeFirst()  // `run("start")` is S1
    h.s2Enabled = s2
    h.run("start")
    h.run("stop")  // in the app: only the button
    h.keyboard.viewWillAppear()
    let first = try #require(h.store.result)
    #expect(h.keyboard.banner == .insertResult, "precondition: the first one waits")
    h.transcriber.deferred = true
    h.transcriber.mode = second == "failed" ? .fail : .text(second == "empty" ? "" : "第二段示意")
    h.keyboard.voiceKeyTapped()
    let session = try #require(h.store.command?.session)
    if s2 { h.app.commandSignal(inForeground: false) } else { h.app.handle(url: VoiceURL.start(session: session), inForeground: true) }
    #expect(h.app.recordingSession == session && h.store.result == first)
    h.keyboard.refreshStatus()
    switch second {
    case "cancel on the keyboard":
        h.keyboard.cancelVoiceTapped()
        h.app.commandSignal(inForeground: false)
    case "cancel in the app": h.app.cancelTapped()
    default:
        h.keyboard.voiceKeyTapped()
        h.app.commandSignal(inForeground: false)
        #expect(h.store.result == first, "the first one is there until the second has text")
        if second.hasPrefix("cancel") { h.keyboard.cancelVoiceTapped() }
        if second == "cancel while recognizing" { h.app.commandSignal(inForeground: false) }
        h.transcriber.finish()
        if second == "cancel heard after the recognition" { h.app.commandSignal(inForeground: false) }
        h.keyboard.resultReadySignal()
    }
    if second == "text" {
        #expect(h.inserted == ["第二段示意"] && h.store.result == nil)
        return
    }
    #expect(h.inserted.isEmpty && h.store.result == first, "same text, same time")
    // What went wrong is shown first, whatever comes late meanwhile; then the button is back.
    let problem: KeyboardVoiceBanner? = second == "failed" ? .error(.modelUnavailable) : second == "empty" ? .error(.empty) : nil
    let failedAt = h.clock.now
    for _ in 0 ..< 2 where problem != nil {
        h.keyboard.refreshStatus()
        #expect(h.keyboard.banner == problem)
        h.clock.now += 1.9
        h.keyboard.resultReadySignal()
        #expect(h.keyboard.banner == problem, "a late signal")
    }
    h.clock.now = failedAt + 4
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["第一段示意"] && h.store.result == nil)
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .none, "what went wrong before does not come back")
}

@Test("IV81: when what went wrong is closed early, the button is there at once; the same problem does not come back, a new one does",
      arguments: ["failed", "interrupted"], [false, true])
func iv81ClosedProblem(_ what: String, waits: Bool) throws {
    let h = Harness()
    h.clock.now = 1000
    h.keyboardStarts("B")
    if waits { try h.placeResult(session: "A", age: 30) }
    let isStale = what == "interrupted", problem: KeyboardVoiceBanner = isStale ? .interrupted : .error(.empty)
    /// The app wrote it `ago` seconds after the first moment at which the keyboard can tell.
    func goesWrong(ago: Double) throws {
        try h.store.write(VoiceState(code: isStale ? .recording : .empty, session: "B", heartbeat: h.clock.now - ago - (isStale ? 5 : 0)))
    }
    try goesWrong(ago: 0.1)
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == problem)
    h.keyboard.closeProblem()
    let after: KeyboardVoiceBanner = waits ? .insertResult : .none
    #expect(h.keyboard.banner == after)
    h.keyboard.refreshStatus()
    h.keyboard.resultReadySignal()
    #expect(h.keyboard.banner == after, "not again")
    h.clock.now += 1
    try goesWrong(ago: 0.1)
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == problem, "a new one")
    h.clock.now += 3.8
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == problem)
    h.clock.now += 0.2
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == (waits ? .insertResult : problem), "with nothing to offer it stays until its notice is gone")
    #expect((h.store.result != nil) == waits && h.inserted.isEmpty)
    if waits { h.keyboard.insertButtonTapped() } else { h.keyboard.closeProblem() }
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .none)
    #expect(h.inserted.count == (waits ? 1 : 0))
}

@Test("IV81: the cancel of the second recording comes while the app prepares its text: the first one stays", arguments: [false, true], [false, true])
func iv81CancelWhileTheTextIsPrepared(isHeard: Bool, s2: Bool) throws {
    var whilePreparing: () -> Void = {}
    let h = Harness(recognizer: .text("第一段示意"), postProcess: { whilePreparing(); return $0 })
    h.ids.removeFirst()  // `run("start")` is S1
    h.s2Enabled = s2
    h.run("start")
    h.run("stop")
    h.keyboard.viewWillAppear()
    let first = try #require(h.store.result)
    h.keyboard.voiceKeyTapped()
    let session = try #require(h.store.command?.session)
    if s2 { h.app.commandSignal(inForeground: false) } else { h.app.handle(url: VoiceURL.start(session: session), inForeground: true) }
    h.keyboard.refreshStatus()
    h.keyboard.voiceKeyTapped()
    var prepared = 0
    whilePreparing = {
        prepared += 1
        h.keyboard.cancelVoiceTapped()
        if isHeard { h.app.commandSignal(inForeground: false) }
    }
    h.app.commandSignal(inForeground: false)
    if !isHeard { h.app.commandSignal(inForeground: false) }
    #expect(prepared == 1, "precondition")
    #expect(h.store.result == first && h.store.state?.code == .idle)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["第一段示意"] && h.store.result == nil)
}

@Test("IV82: a result file that cannot be deleted is not inserted; once it can, it goes in once", arguments: [true, false])
func iv82StuckFile(automatic: Bool) throws {
    let h = Harness()
    if automatic { try h.keyboardFinishes("A") } else { h.keyboard.viewWillAppear() }
    try h.placeResult(session: "A", age: 3)
    let result = h.store.result
    h.container.stuck = [VoiceStore.File.result]
    if automatic { h.keyboard.resultReadySignal() }
    h.keyboard.insertButtonTapped()
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == result && h.keyboard.banner == .insertResult)
    h.container.stuck = []
    h.keyboard.insertButtonTapped()
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == ["示意結果"] && h.store.result == nil)
}

@Test("IV82: the button is tapped while the host tells its field for the automatic insertion: the text goes in once")
func iv82ButtonDuringTheAutomaticInsertion() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    var taps = 0
    h.didTellField = {
        guard taps == 0 else { return }
        taps += 1
        h.keyboard.insertButtonTapped()
    }
    h.keyboard.resultReadySignal()
    #expect(taps == 1, "precondition")
    #expect(h.inserted == ["示意結果"] && h.store.result == nil && h.keyboard.banner == .none)
}

@Test("IV82: somebody else took the file while the host told its field: nothing goes in, nothing comes back")
func iv82FileTakenMeanwhile() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.didTellField = { h.container.files[VoiceStore.File.result] = nil }
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == nil && h.keyboard.banner == .none)
}

@Test("IV82: deleting tells apart: deleted now, was not there, cannot be deleted; in memory and on disk")
func iv82DeleteTellsWhatHappened() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-iv82-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let memory = MemoryContainer(), disk = DirectoryContainer(url: dir)
    for container in [memory, disk] as [VoiceContainer] {
        let store = VoiceStore(container: container)
        #expect(try store.deleteResult() == false, "no folder or file yet")
        try store.write(VoiceResult(session: "A", text: "示意", createdAt: 0))
        #expect(try store.deleteResult())
        #expect(store.result == nil)
        #expect(try store.deleteResult() == false)
    }
    try memory.write(VoiceStore.File.result, Data())
    memory.stuck = [VoiceStore.File.result]
    // `unlink` refuses a folder.
    try FileManager.default.createDirectory(at: dir.appendingPathComponent(VoiceStore.File.result), withIntermediateDirectories: true)
    for container in [memory, disk] as [VoiceContainer] {
        #expect(throws: (any Error).self) { try container.delete(VoiceStore.File.result) }
    }
}

@Test("IV82: the button does not insert what went in already, by itself or by the button", arguments: [true, false])
func iv82ButtonKnowsWhatWentIn(automatic: Bool) throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    if automatic { h.keyboard.resultReadySignal() } else { h.keyboard.insertButtonTapped() }
    #expect(h.inserted.count == 1, "precondition")
    try h.placeResult(session: "A", age: 3)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted.count == 1 && h.store.result == nil && h.keyboard.banner == .none)
}

@Test("IV77: another keyboard comes up while the first one asks: its text does not go into that field as if the button was tapped")
func iv77AnotherKeyboardComesUpBeforeTheWrite() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    let result = h.store.result
    let other = h.makeKeyboard(memory: h.keyboard.memory)
    h.onDiagnostic = { [unowned h] event in
        guard case .insertAttempt(mode: .auto, _) = event else { return }
        h.field = UUID()
        other.viewWillAppear()
    }
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.store.result == result && h.keyboard.banner == .insertResult)
}

@Test("IV77: the identifier of the field is in no log, diagnostic event or file")
func iv77IdentifierStaysInMemory() throws {
    let h = Harness()
    let id = try #require(h.field).uuidString
    var events: [KeyboardVoiceDiagnosticEvent] = []
    h.onDiagnostic = { events.append($0) }
    for moves in [false, true] {
        try h.keyboardFinishes("A\(moves)")
        try h.placeResult(session: "A\(moves)", age: 3)
        if moves { h.field = UUID() }
        h.keyboard.resultReadySignal()
    }
    #expect(h.inserted.count == 1 && h.keyboard.banner == .insertResult, "control: the identifier was used")
    let files = h.container.files.values.map { String(decoding: $0, as: UTF8.self) }
    #expect(!h.logs.isEmpty && !events.isEmpty && !files.isEmpty)
    let all = (h.logs + ["\(events)"] + files).joined().lowercased()
    for secret in [id, try #require(h.field).uuidString] { #expect(!all.contains(secret.lowercased())) }
}

@Test("IV7: S2 switch on — while a session is alive the voice key only signals; after it ends it opens the app")
func iv7S2KeyboardPath() throws {
    let h = Harness()
    h.s2Enabled = true
    h.clock.now = 100
    try h.store.write(VoiceS2Session(session: "S0", startedAt: 90, heartbeat: 99.5))
    try h.store.write(VoiceState(code: .recording, session: "S0", heartbeat: 99.5))
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.isEmpty)
    #expect(h.keyboardNotifier.posted == [.commandReady])
    #expect(h.store.command?.action == .stop)
    // Idle inside the session: a new segment starts by signal too.
    try h.store.write(VoiceState(code: .ready, session: "S0", heartbeat: 99.5))
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.isEmpty)
    #expect(h.store.command?.action == .start)
    #expect(h.keyboardNotifier.posted == [.commandReady, .commandReady], "start signals too")
    #expect(h.keyboard.latestSession == h.store.command?.session)
    // The session is over (heartbeat 5.5 s old): back to S1.
    h.clock.now = 105
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.count == 1)
}

@Test("IV7: S2 switch on — the app starts a new segment from a background command only while the session lives")
func iv7S2AppPath() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    try h.store.write(VoiceCommand(action: .start, session: "S9", createdAt: 0))
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 2)
    #expect(h.store.state?.code == .recording && h.store.state?.session == "S9")
    h.app.endS2Session()
    try h.store.write(VoiceCommand(action: .start, session: "S10", createdAt: 0))
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 2)
    #expect(h.store.state?.code == .cannotStartInBackground)
}

@Test("IV32: S1 auto return — after stop, result.json is written first, then mobilenotes:// opens once")
func iv32S1AutoReturn() throws {
    let settings = VoiceSettings(defaults: throwawayDefaults())
    settings.returnChoice = .notes
    let h = Harness(resolver: ChosenReturnTargetResolver(settings: settings))
    h.run("start")
    h.container.journal.removeAll()
    h.run("stop")
    #expect(h.appOpens == [URL(string: "mobilenotes://")!])
    let resultIndex = try #require(h.container.journal.firstIndex(of: "write result.json"))
    let openIndex = try #require(h.container.journal.firstIndex(of: "open mobilenotes://"))
    #expect(resultIndex < openIndex)
    #expect(h.app.returnStatus == .opened)
}

@Test("IV33: S2 auto return — recording is in state.json and s2.json before the target opens")
func iv33S2AutoReturn() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    #expect(h.appOpens == [URL(string: "mobilenotes://")!])
    let journal = h.container.journal
    let openIndex = try #require(journal.firstIndex(of: "open mobilenotes://"))
    #expect(journal[..<openIndex].contains("write state.json"))
    #expect(journal[..<openIndex].contains("write s2.json"))
    #expect(h.store.s2?.session == "S1")
    #expect(h.store.state?.code == .recording)
    h.run("advance:1")
    h.run("tick")
    #expect(h.store.s2?.heartbeat == 1, "s2.json heartbeat follows the clock")
    h.run("stop")
    #expect(h.appOpens.count == 1, "a segment stop inside S2 does not open the target again")
    #expect(h.store.result != nil)
}

@Test("IV34: return target defaults to off so other apps are never hijacked; Notes and LINE still persist and resolve")
func iv34DefaultTarget() {
    let defaults = throwawayDefaults()
    let settings = VoiceSettings(defaults: defaults)
    let resolver = ChosenReturnTargetResolver(settings: settings)
    #expect(settings.returnChoice == .off)
    #expect(resolver.target() == .none)
    // Positive controls: Notes and LINE persist and resolve identically.
    settings.returnChoice = .notes
    #expect(VoiceSettings(defaults: defaults).returnChoice == .notes)
    #expect(resolver.target() == .url(URL(string: "mobilenotes://")!))
    settings.returnChoice = .line
    #expect(VoiceSettings(defaults: defaults).returnChoice == .line)
    #expect(resolver.target() == .url(URL(string: "line://")!))
}

@Test("IV35: S2 switch defaults to on for zero-jump dictation; off persists, ignores s2.json, and never opens a session")
func iv35S2OnByDefaultWithOffControl() throws {
    let defaults = throwawayDefaults()
    let settings = VoiceSettings(defaults: defaults)
    #expect(settings.s2Enabled == true)

    // Default ON: starting opens an S2 session automatically.
    let onHarness = Harness()
    onHarness.s2Enabled = settings.s2Enabled
    onHarness.run("start")
    #expect(onHarness.store.s2 != nil)
    #expect(onHarness.app.s2Active)

    // Positive control: turning S2 off persists, ignores live s2.json, and never opens an S2 session.
    settings.s2Enabled = false
    #expect(VoiceSettings(defaults: defaults).s2Enabled == false)
    let h = Harness()
    h.s2Enabled = settings.s2Enabled
    h.clock.now = 100
    try h.store.write(VoiceS2Session(session: "S0", startedAt: 90, heartbeat: 99.5))
    try h.store.write(VoiceState(code: .ready, session: "S0", heartbeat: 99.5))
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.count == 1)
    #expect(h.keyboardNotifier.posted.isEmpty)
    #expect(!h.container.readNames.contains(VoiceStore.File.s2), "the keyboard never reads s2.json while S2 is off")
    h.store.removeS2()
    h.run("start")
    #expect(h.store.s2 == nil)
    #expect(!h.app.s2Active)
}

@Test("IV36: the keyboard is 330 pt high and its content (326 pt) fits")
func iv36KeyboardHeight() {
    #expect(KeyboardMetrics.height == 330)
    #expect(KeyboardMetrics.contentHeight == 326)
    #expect(KeyboardMetrics.contentHeight <= KeyboardMetrics.height)
}

// MARK: - Failure and retry

@Test("IV13: after insertion no file in the container holds the recognized text")
func iv13NoTextLeftAfterConsume() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 1, text: "獨特示意")
    h.keyboard.resultReadySignal()
    #expect(h.inserted == ["獨特示意"])
    for (_, data) in h.container.files {
        #expect(!String(decoding: data, as: UTF8.self).contains("獨特示意"))
    }
}

@Test("IV14: container unavailable — the voice key shows container_unavailable; typing still works")
func iv14ContainerUnavailable() throws {
    let h = Harness()
    h.containerAvailable = false
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboard.banner == .containerUnavailable)
    #expect(h.keyboardOpens.isEmpty)
    let target = FakeTarget()
    let typing = try bridge(target)
    for key in parseKeys("ji3{Enter}") { typing.press(key) }
    #expect(target.text == "我")
}

@Test("IV18: model_unavailable is shown by the keyboard that started the session")
func iv18KeyboardShowsModelUnavailable() throws {
    let h = Harness()
    h.keyboardStarts("A")
    try h.store.write(VoiceState(code: .modelUnavailable, session: "A", heartbeat: h.clock.now))
    h.keyboard.viewWillAppear()
    #expect(h.keyboard.banner == .error(.modelUnavailable))
}

@Test("IV19: an empty result is never inserted")
func iv19EmptyNeverInserted() {
    let h = Harness(recognizer: .text("嗯"))
    h.keyboardStarts("S1")
    h.run("start")
    h.run("stop")
    h.keyboard.viewWillAppear()
    #expect(h.inserted.isEmpty)
    #expect(h.store.state?.code == .empty)
}

#if os(macOS)
/// One at a time: IV21 (voice) and Z1 wait for the same notification name, and each ends only after its own arrived.
/// Limit: the name is shared, so a post by someone else at the same moment also counts. Key2TextSessionTests posts
/// through the same setter; Key2TextModelSelectionTests posts through `selectModel`.
@Suite(.serialized) struct SettingsNotificationTests {
    /// Ends as soon as the notification arrives. It arrives on the main thread, which other tests may hold for long.
    private func expectPost(_ name: Notification.Name, _ post: () -> Void) async {
        let center = DistributedNotificationCenter.default()
        let events = AsyncStream<Void>.makeStream()
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in events.continuation.yield() }
        defer { center.removeObserver(token) }
        post()
        let arrived: Void? = await events.stream.first { _ in true } // nil: the time limit cancelled the wait
        #expect(arrived != nil, "\(name.rawValue) not posted")
    }

    @Test("IV21: on macOS the guarded Key2Text settings notification is still posted", .timeLimit(.minutes(2)))
    func iv21Key2TextNotificationStillPosted() async {
        await expectPost(Key2TextSettings.changed) { Key2TextSettings.setEnabled(false, in: throwawayDefaults()) }
    }

    @Test("IV21: on macOS the guarded voice settings notification is still posted", .timeLimit(.minutes(2)))
    func iv21VoiceNotificationStillPosted() async {
        await expectPost(TaipoIME.VoiceSettings.changed) { TaipoIME.VoiceSettings.setEnabled(false, in: throwawayDefaults()) }
    }

    @Test("Z1: the default settings notifier posts VoiceSettings.changed as a distributed notification", .timeLimit(.minutes(2)))
    func z1DefaultNotifierPostsDistributedNotification() async {
        await expectPost(TaipoIME.VoiceSettings.changed) { TaipoIME.VoiceSettings.postVoiceSettingsChanged() }
    }
}
#endif

@Test("IV38: auto return fails — opened once, no retry, manual return shown, result kept for the keyboard")
func iv38OpenFails() throws {
    let h = Harness()
    h.openSucceeds = false
    h.keyboardStarts("S1")
    h.run("start")
    h.run("stop")
    #expect(h.appOpens.count == 1)
    #expect(h.app.returnStatus == .manualReturn)
    #expect(h.store.result != nil)
    h.keyboard.viewWillAppear()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult)
    h.keyboard.insertButtonTapped()
    #expect(h.inserted.count == 1)
}

@Test("IV39: return target off — nothing opens, manual return shown")
func iv39NoTarget() {
    let settings = VoiceSettings(defaults: throwawayDefaults())
    settings.returnChoice = .off
    let h = Harness(resolver: ChosenReturnTargetResolver(settings: settings))
    h.run("start")
    h.run("stop")
    #expect(h.appOpens.isEmpty)
    #expect(h.app.returnStatus == .manualReturn)
}

@Test("IV41: responder chain — UIApplication first, else UIScene, else none and no command")
func iv41ResponderOrder() {
    #expect(ResponderOpenPlan.choose([.other, .scene, .application]) == .application)
    #expect(ResponderOpenPlan.choose([.other, .scene]) == .scene)
    #expect(ResponderOpenPlan.choose([.other]) == OpenRoute.none)
    let h = Harness()
    h.responders = [.other]
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.isEmpty)
    #expect(h.keyboard.banner == .cannotOpen)
    #expect(h.store.command == nil)
    h.responders = [.scene]
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.map(\.0) == [.scene])
}

@Test("IV42: leftover state — a stale recording or an idle after S2 shows idle and lets a new session start")
func iv42LeftoverState() throws {
    let h = Harness()
    h.clock.now = 1000
    try h.store.write(VoiceState(code: .recording, session: "S0", heartbeat: 940))
    h.keyboard.viewWillAppear()
    #expect(h.keyboard.banner == .interrupted)
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.count == 1)
    #expect(h.store.command?.session == "S1")
    try h.store.write(VoiceState(code: .idle, session: nil, heartbeat: 999))
    h.keyboard.viewWillAppear()
    #expect(h.keyboard.banner == .none)
}

@Test("IV46: the state machine asks only the ReturnTargetResolver")
func iv46ResolverSeam() {
    let resolver = FixedResolver(.url(URL(string: "taipotesthost://")!))
    let h = Harness(resolver: resolver)
    h.run("start")
    h.run("stop")
    #expect(h.appOpens == [URL(string: "taipotesthost://")!])
    resolver.value = .none
    h.run("start")
    h.run("stop")
    #expect(h.appOpens.count == 1)
    #expect(h.app.returnStatus == .manualReturn)
}

// MARK: - Observability

@Test("IV28: logs, state.json and command.json never contain any character of the recognized text")
func iv28NoTextInLogsOrFiles() throws {
    let text = "鷹鷲鶚"
    let h = Harness(recognizer: .text(text))
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    h.keyboard.viewDidDisappear()
    let session = try #require(h.store.command?.session)
    h.app.handle(url: VoiceURL.start(session: session), inForeground: true)
    h.app.tick()
    h.app.stopTapped()
    h.keyboard.viewWillAppear()
    h.keyboard.insertButtonTapped()
    #expect(h.inserted == [text], "positive control: the text did travel")
    #expect(!h.logs.isEmpty, "positive control: something was logged")
    let files = [VoiceStore.File.state, VoiceStore.File.command].compactMap { h.container.files[$0] }
    #expect(files.count == 2)
    let haystack = h.logs.joined(separator: "\n") + files.map { String(decoding: $0, as: UTF8.self) }.joined()
    for c in text { #expect(!haystack.contains(c)) }
}

/// The repository root, from this file's path.
let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

func iosSwiftFiles() -> [URL] {
    let dir = repoRoot.appendingPathComponent("iOS")
    return (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        .filter { $0.pathExtension == "swift" }
}

@Test("IV72: the shared iOS recorder configures playback-and-record, opts into haptics, then activates")
func iv72RecordingAudioSessionOrder() throws {
    let url = repoRoot.appendingPathComponent("iOS/App/LiveVoice.swift")
    let source = try String(contentsOf: url, encoding: .utf8)
    let activation = try #require(source.range(of: "func activateForRecording() throws {"))
    let driver = source[activation.upperBound...]
    let category = try #require(driver.range(of: "try session.setCategory("))
    let allow = try #require(driver.range(of: "try session.setAllowHapticsAndSystemSoundsDuringRecording(true)"))
    let active = try #require(driver.range(of: "try session.setActive(true, options: [])"))
    #expect(category.lowerBound < allow.lowerBound && allow.lowerBound < active.lowerBound)
}

@Test("IV73: the keyboard prepares on appearance and emits one pulse at touch down")
func iv73KeyboardPreparesFeedbackAndPlaysAtTouchDown() throws {
    let controller = try String(contentsOf: repoRoot.appendingPathComponent("iOS/Keyboard/KeyboardViewController.swift"), encoding: .utf8)
    let start = try #require(controller.range(of: "func appeared()"))
    #expect(controller[start.upperBound...].prefix(while: { $0 != "}" }).contains("keyHaptics.prepare()"))
    let grid = try String(contentsOf: repoRoot.appendingPathComponent("iOS/Keyboard/MultiTouchKeyGrid.swift"), encoding: .utf8)
    let touch = try #require(grid.range(of: "override func touchesBegan"))
    let begin = try #require(grid[touch.upperBound...].range(of: "apply(tracker.commitPendingCharTouches())"))
    let capture = try #require(grid.range(of: "uncommittedCharNeedsHaptic = onCharTouchDown?("))
    #expect(begin.lowerBound < capture.lowerBound)
    #expect(grid.contains("onCommitChar?(resolution, needsHaptic)"))
    let feedback = try String(contentsOf: repoRoot.appendingPathComponent("iOS/Keyboard/KeyboardKeyHaptics.swift"), encoding: .utf8)
    let touchDown = try #require(feedback.range(of: "func touchDown("))
    let touchDownBody = feedback[touchDown.upperBound...].prefix(while: { $0 != "}" })
    #expect(touchDownBody.contains("press(character)\n        return false"))
}

@Test("IV74: both hosts present shared controls and the app shows secondary actions only in standby")
func iv74UsesSharedVoiceControls() throws {
    func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }
    let keyboard = try source("iOS/Keyboard/KeyboardView.swift")
    let app = try source("iOS/App/VoiceSessionView.swift")
    let shared = try source("iOS/Shared/VoiceRecordingControls.swift")
    #expect(keyboard.contains("VoiceRecordingControls(") && keyboard.contains("placement: .keyboard"))
    #expect(app.contains("VoiceRecordingControls(") && app.contains("placement: .app"))
    #expect(app.contains("if Self.showsStandbyControls(isRecording: model.isRecording, recognizing: recognizing)"))
    let standby = try #require(app.range(of: "if Self.showsStandbyControls"))
    let recording = try #require(app.range(of: "VoiceRecordingControls("))
    #expect(app[standby.upperBound..<recording.lowerBound].contains("actions"))
    #expect(shared.contains(".opacity(recognizing ? 0 : 1)"))
    #expect(shared.contains(".accessibilityHidden(recognizing)") && shared.contains(".disabled(recognizing)"))
    #expect(!shared.contains("離線語音"))
    #expect(!shared.contains("正在轉成文字"))
}

@Test("IV43: the test recorder and corpus live only in TaipoUITestApp; no private API in iOS code; documentIdentifier only in the one safe read")
func iv43TestOnlyCodeAndNoPrivateAPI() throws {
    let yml = try String(contentsOf: repoRoot.appendingPathComponent("iOS/project.yml"), encoding: .utf8)
    // The block of a target under `targets:`: its two-space header line plus every deeper line.
    func target(_ name: String) -> String? {
        let lines = yml.components(separatedBy: "\n")
        guard let section = lines.firstIndex(of: "targets:"),
              let start = lines[section...].firstIndex(of: "  \(name):") else { return nil }
        let body = lines[(start + 1)...].prefix { $0.isEmpty || $0.hasPrefix("    ") }
        return ([lines[start]] + body).joined(separator: "\n")
    }
    let shipping = try #require(target("Taipo"), "the Taipo target exists")
    let uiTest = try #require(target("TaipoUITestApp"), "the test app target exists")
    #expect(!shipping.contains("TestSupport") && !shipping.contains("corpus") && !shipping.contains("TAIPO_UITEST"))
    #expect(uiTest.contains("TestSupport") && uiTest.contains("TAIPO_UITEST") && uiTest.contains("corpus"), "positive control")
    #expect(shipping.contains("VoiceApp"), "positive control: the shipping block was parsed")
    let files = iosSwiftFiles()
    let recorderFiles = try files.filter { try String(contentsOf: $0, encoding: .utf8).contains("CorpusRecorder") }
    #expect(!recorderFiles.isEmpty, "positive control: the test recorder exists")
    for file in recorderFiles {
        let text = try String(contentsOf: file, encoding: .utf8)
        if file.path.contains("/iOS/TestSupport/") { continue }
        #expect(!text.contains("class CorpusRecorder"), "\(file.lastPathComponent) defines CorpusRecorder outside TestSupport")
        #expect(linesOutsideUITestBlocks(text, containing: "CorpusRecorder").isEmpty,
                "\(file.lastPathComponent) uses CorpusRecorder outside #if TAIPO_UITEST")
    }
    let definedInSupport = try files.contains { file in
        guard file.path.contains("/iOS/TestSupport/") else { return false }
        return try String(contentsOf: file, encoding: .utf8).contains("final class CorpusRecorder")
    }
    #expect(definedInSupport, "positive control: defined in TestSupport")
    // Positive controls for the scanner itself.
    #expect(linesOutsideUITestBlocks("let a = CorpusRecorder()", containing: "CorpusRecorder") == [1])
    #expect(linesOutsideUITestBlocks("#if TAIPO_UITEST\nlet a = CorpusRecorder()\n#else\nlet b = CorpusRecorder()\n#endif",
                                     containing: "CorpusRecorder") == [4])
    #expect(linesOutsideUITestBlocks("#if TAIPO_UITEST\n#if DEBUG\nlet a = CorpusRecorder()\n#endif\n#endif",
                                     containing: "CorpusRecorder").isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        for forbidden in ["_hostBundleID", "_UIRemoteKeyboards", "_systemNavigationAction", "_UIKeyboardArbiterClient",
                          "LSApplicationWorkspace"] {
            #expect(!text.contains(forbidden), "\(file.lastPathComponent) contains \(forbidden)")
        }
        #expect(unsafeDocumentIdentifierLines(text, path: file.path).isEmpty,
                "\(file.lastPathComponent) reads documentIdentifier outside the safe read of Spec 065")
    }
    // Positive controls: the safe read exists once, and every other read is found.
    let path = "/iOS/Keyboard/KeyboardViewController.swift"
    let keyboard = try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    #expect(keyboard.components(separatedBy: safeDocumentIdentifierRead).count == 2, "the safe read of Spec 065 exists once")
    let direct = "        let id = textDocumentProxy.documentIdentifier\n"
    #expect(unsafeDocumentIdentifierLines(keyboard + direct, path: path).count == 1, "a direct read in the same file")
    #expect(unsafeDocumentIdentifierLines(direct, path: "/iOS/Keyboard/KeyboardModel+Trial.swift") == [1], "a direct read elsewhere")
    #expect(unsafeDocumentIdentifierLines(direct, path: "/iOS/UnitTests/IOSKeyboardDraftFieldTests.swift") == [1], "a direct read in a test")
    #expect(!unsafeDocumentIdentifierLines(safeDocumentIdentifierRead, path: "/iOS/App/TaipoApp.swift").isEmpty, "the safe read elsewhere")
    #expect(!unsafeDocumentIdentifierLines(keyboard + safeDocumentIdentifierRead, path: path).isEmpty, "a second safe read")
    let unchecked = keyboard.replacingOccurrences(of: ", proxy.responds(to: selector)", with: "")
    #expect(!unsafeDocumentIdentifierLines(unchecked, path: path).isEmpty, "the safe read without its check")
}

@Test("IV7: a Darwin notification posted by one notifier reaches an observer, and carries no data")
func iv7DarwinNotifierRoundTrip() async throws {
    let sender = DarwinNotifier()
    let receiver = DarwinNotifier()
    final class Box: @unchecked Sendable { var hits = 0 }
    let box = Box()
    await MainActor.run { receiver.observe(.commandReady) { box.hits += 1 } }
    sender.post(.resultReady)
    sender.post(.commandReady)
    for _ in 0..<50 where await MainActor.run(body: { box.hits }) == 0 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(await MainActor.run { box.hits } == 1, "only the observed signal arrives")
    withExtendedLifetime(receiver) {}
}

@Test("IV6: a keyboard that was rebuilt after 「完成」 (Stage 0 report 3, E1), in the same process or a new one, only offers the button")
func iv6RebuiltKeyboardOffersTheButton() throws {
    for newProcess in [false, true] {
        let h = Harness()
        try h.keyboardFinishes("A")
        try h.placeResult(session: "A", age: 3)
        h.keyboard = h.makeKeyboard(memory: newProcess ? KeyboardVoiceMemory() : h.keyboard.memory)
        h.keyboard.viewWillAppear()
        h.keyboard.resultReadySignal()
        #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult, "new process \(newProcess)")
        h.keyboard.insertButtonTapped()
        #expect(h.inserted == ["示意結果"])
    }
    // Control: the rebuilt keyboard is the one where the user finishes.
    let h = Harness()
    h.keyboardStarts("A")
    h.keyboard = h.makeKeyboard(memory: h.keyboard.memory)
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.keyboard.resultReadySignal()
    #expect(h.inserted == ["示意結果"])
}

@Test("IV69: a password field takes no voice result, automatic or by the button; the result waits, never goes in by itself later, and the button inserts it once")
func iv69PasswordFieldTakesNoVoiceResult() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.fieldIsSecure = true          // the same field: only the password check holds the text back
    h.keyboard.resultReadySignal()  // the automatic path
    h.keyboard.viewWillAppear()     // the keyboard comes back there
    h.keyboard.insertButtonTapped() // the button
    #expect(h.inserted.isEmpty, "nothing goes into the password field")
    #expect(h.store.result?.session == "A", "the result is kept")
    #expect(!h.keyboard.memory.inserted.contains("A"), "it is not recorded as inserted")
    #expect(h.keyboard.banner == .insertResult, "the button offers it")
    h.fieldIsSecure = false
    h.keyboard.insertButtonTapped()
    h.keyboard.insertButtonTapped()
    h.keyboard.resultReadySignal()
    #expect(h.inserted == ["示意結果"], "an ordinary field gets it once")
    #expect(h.store.result == nil)
    #expect(h.keyboard.memory.inserted.contains("A"))
    #expect(h.keyboard.banner == .none)

    // Held once, the result never goes in by itself: not in the same field, not in another one, not when the keyboard comes back.
    for place in ["the same field", "another field", "the keyboard comes back in another field"] {
        let other = Harness()
        try other.keyboardFinishes("B")
        try other.placeResult(session: "B", age: 3)
        other.fieldIsSecure = true
        other.keyboard.resultReadySignal()
        #expect(other.inserted.isEmpty && other.keyboard.banner == .insertResult, "precondition: held")
        other.fieldIsSecure = false
        if place != "the same field" { other.field = UUID() }
        if place.contains("comes back") {
            other.keyboard.viewDidDisappear()
            other.keyboard.viewWillAppear()
        }
        other.keyboard.resultReadySignal()
        #expect(other.inserted.isEmpty && other.store.result != nil && other.keyboard.banner == .insertResult, "\(place)")
        other.keyboard.insertButtonTapped()
        #expect(other.inserted == ["示意結果"], "\(place): by the button")
    }
}

@Test("IV71: the field refuses the text after it was asked: the result is back, not recorded as inserted, and goes in once later")
func iv71RefusedVoiceResultComesBack() throws {
    for automatic in [true, false] {
        let h = Harness()
        if automatic { try h.keyboardFinishes("A") } else { h.keyboard.viewWillAppear() }
        try h.placeResult(session: "A", age: 3)
        let result = h.store.result
        var asked = 0
        h.beforeWrite = { asked += 1 }
        h.fieldRefuses = true
        if automatic { h.keyboard.resultReadySignal() } else { h.keyboard.insertButtonTapped() }
        #expect(asked == 1, "automatic \(automatic): the write was tried")
        #expect(h.inserted.isEmpty && h.store.result == result, "automatic \(automatic): refused")
        h.keyboard.insertButtonTapped()
        #expect(h.inserted.isEmpty && h.store.result == result, "automatic \(automatic): the same result, with its age")
        #expect(!h.keyboard.memory.inserted.contains("A") && h.keyboard.banner == .insertResult, "automatic \(automatic)")
        h.fieldRefuses = false
        h.keyboard.insertButtonTapped()
        h.keyboard.insertButtonTapped()
        h.keyboard.resultReadySignal()
        #expect(h.inserted == ["示意結果"] && h.store.result == nil && h.keyboard.banner == .none, "automatic \(automatic): once")
    }
}

@Test("IV70: a password field forgets the preview; the same text never comes back, new text does; also after the keyboard was rebuilt")
func iv70PasswordFieldForgetsThePreview() throws {
    for rebuilt in [false, true] {
        let h = Harness()
        h.s2Enabled = true
        h.clock.now = 500
        h.run("start")
        var keyboard = h.keyboard
        keyboard.viewWillAppear()
        func publish(_ text: String) { h.clock.now += 0.1; h.app.publishPreview(text: text, level: 0.5); keyboard.previewUpdatedSignal() }
        publish("舊的")
        #expect(keyboard.previewText == "舊的")
        keyboard.fieldBecameSecure()
        #expect(keyboard.previewText == "" && keyboard.audioLevel == 0)
        publish("舊的")
        publish("舊的字")
        #expect(keyboard.previewText == "", "nothing in the password field")
        if rebuilt {
            keyboard = h.makeKeyboard(memory: keyboard.memory)
            keyboard.viewWillAppear()
        } else {
            keyboard.fieldBecameOrdinary()
        }
        keyboard.previewUpdatedSignal()
        #expect(keyboard.previewText == "", "rebuilt \(rebuilt)")
        publish("舊的字")  // the app writes the same text again for every sound level
        #expect(keyboard.previewText == "" && keyboard.audioLevel == 0.5, "rebuilt \(rebuilt): the recording goes on")
        publish("舊的字加新的")
        #expect(keyboard.previewText == "舊的字加新的", "rebuilt \(rebuilt)")
    }
}

// MARK: - Verifier findings (2026-11-26)

@Test("IV12: a result whose session was already inserted is not inserted again (e.g. its delete failed)")
func iv12AlreadyInsertedSession() throws {
    let h = Harness()
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.count == 1)
    try h.placeResult(session: "A", age: 3)
    h.keyboard.resultReadySignal()
    h.keyboard.viewDidDisappear()
    h.keyboard.viewWillAppear()
    #expect(h.inserted.count == 1)
    // Positive control: the same result again, finished again, but with no "inserted" record, goes in.
    h.keyboard.memory.inserted = []
    try h.keyboardFinishes("A")
    try h.placeResult(session: "A", age: 3)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.count == 2)
}

@Test("IV7: the app handles each command once; a repeated Darwin signal does not start recording again")
func iv7DuplicateCommandSignal() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    try h.store.write(VoiceCommand(action: .start, session: "S9", createdAt: 0))
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 2)
    h.app.stopTapped()
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 2, "the same start command again")
    // Positive control: a new command starts.
    try h.store.write(VoiceCommand(action: .start, session: "S10", createdAt: 1))
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 3)
}

@Test("IV47: S1 stop and S1 interruption release the recorder; an S2 segment stop does not, the S2 end does")
func iv47S1ReleasesRecorder() {
    let stop = Harness()
    stop.run("start")
    stop.run("stop")
    #expect(stop.recorder.sessionEnds == 1)

    let interrupt = Harness()
    interrupt.run("start")
    interrupt.run("interrupt")
    #expect(interrupt.recorder.sessionEnds == 1)

    let s2 = Harness()
    s2.s2Enabled = true
    s2.run("start")
    s2.run("stop")
    #expect(s2.recorder.sessionEnds == 0, "control: a segment stop keeps the microphone")
    s2.run("endS2")
    #expect(s2.recorder.sessionEnds == 1)
}

@Test("IV48: the app ignores a second start URL while recording; the session stays the first one")
func iv48SecondStartIgnored() throws {
    let h = Harness()
    h.run("start")
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    #expect(h.recorder.starts == 1)
    #expect(h.store.state?.session == "S1")
    #expect(h.app.recordingSession == "S1")
}

@Test("IV49: the S2 session ends while recognition is pending; the result is written and state.json ends idle")
func iv49IdleSurvivesLateRecognition() throws {
    let h = Harness()
    h.s2Enabled = true
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    h.run("endS2")
    h.transcriber.finish()
    #expect(h.store.result != nil)
    #expect(h.store.state?.code == .idle)
    // Positive control: without the session end the same completion ends in ready.
    let c = Harness()
    c.s2Enabled = true
    c.transcriber.deferred = true
    c.run("start")
    c.run("stop")
    c.transcriber.finish()
    #expect(c.store.state?.code == .ready)
}

@Test("IV50: without the App Group container the app records nothing, opens nothing, and reports container_unavailable")
func iv50AppContainerUnavailable() {
    let h = Harness()
    h.containerAvailable = false
    h.run("start")
    #expect(h.recorder.starts == 0)
    #expect(h.app.recordingSession == nil)
    h.run("stop")
    #expect(h.appOpens.isEmpty)
    #expect(h.app.lastCode == .containerUnavailable)
    // Positive control: with the container the same start records.
    let c = Harness()
    c.run("start")
    #expect(c.recorder.starts == 1)
}

@Test("IV52: the S2 session end unloads the model once, after any pending recognition; a segment stop does not")
func iv52UnloadOnS2End() {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    #expect(h.unloads == 0, "control: a segment stop keeps the model")
    h.run("endS2")
    #expect(h.unloads == 1)

    let late = Harness()
    late.s2Enabled = true
    late.transcriber.deferred = true
    late.run("start")
    late.run("stop")
    late.run("endS2")
    #expect(late.unloads == 0, "recognition still pending")
    late.transcriber.finish()
    #expect(late.unloads == 1)
}

/// Spec 065: the only read of `documentIdentifier`. The property is not optional, but the host has none while the
/// keyboard is hidden or the focus moves, and then reading it directly traps (Stage 0 report 4.2).
let safeDocumentIdentifierRead = """
    var hostDocument: UUID? {
        let selector = #selector(getter: UITextDocumentProxy.documentIdentifier)
        guard let proxy = controller?.hostProxy as? NSObject, proxy.responds(to: selector) else { return nil }
        return proxy.perform(selector)?.takeUnretainedValue() as? UUID
    }

"""

/// IV43: 1-based line numbers that name `documentIdentifier` outside that one read. The unit tests' stand-in for a
/// host field has to declare the property.
func unsafeDocumentIdentifierLines(_ text: String, path: String) -> [Int] {
    if path.hasSuffix("/iOS/UnitTests/FakeHostField.swift") { return [] }
    var rest = text
    if path.hasSuffix("/iOS/Keyboard/KeyboardViewController.swift"), let safe = rest.range(of: safeDocumentIdentifierRead) {
        let lines = safeDocumentIdentifierRead.filter { $0 == "\n" }.count
        rest.replaceSubrange(safe, with: String(repeating: "\n", count: lines))
    }
    return rest.components(separatedBy: "\n").enumerated().filter { $0.element.contains("documentIdentifier") }.map { $0.offset + 1 }
}

/// IV43: 1-based line numbers that contain `needle` outside any `#if TAIPO_UITEST` branch.
func linesOutsideUITestBlocks(_ text: String, containing needle: String) -> [Int] {
    var stack: [Bool] = []  // true while inside the TAIPO_UITEST branch of that #if
    var hits: [Int] = []
    for (index, raw) in text.components(separatedBy: "\n").enumerated() {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("#if ") { stack.append(line == "#if TAIPO_UITEST"); continue }
        if line.hasPrefix("#elseif") || line == "#else" { if !stack.isEmpty { stack[stack.count - 1] = false }; continue }
        if line == "#endif" { _ = stack.popLast(); continue }
        if raw.contains(needle) && !stack.contains(true) { hits.append(index + 1) }
    }
    return hits
}

// MARK: - Owner decisions OD17-OD19 (2026-11-26)

@Test("IV53: S1 recording in the background; the keyboard's voice key stops it, the app does not jump, the result auto-inserts")
func iv53KeyboardStopsLiveS1() throws {
    for freshProcess in [false, true] {
        let h = Harness()
        h.keyboard.viewWillAppear()
        h.keyboard.voiceKeyTapped()
        let url = try #require(h.keyboardOpens.first?.1)
        h.keyboard.viewDidDisappear()
        h.app.handle(url: url, inForeground: true)
        #expect(h.app.recordingSession == "S1")
        h.run("advance:1")
        h.run("tick")
        // The user goes back to the original app without pressing stop.
        if freshProcess { h.keyboard = h.makeKeyboard() }
        h.keyboard.viewWillAppear()
        h.keyboard.refreshStatus()
        #expect(h.keyboard.banner == .recording)
        h.keyboard.voiceKeyTapped()
        #expect(h.keyboardOpens.count == 1, "no second jump")
        h.app.commandSignal(inForeground: false)
        #expect(h.recorder.stops == 1)
        #expect(h.recorder.sessionEnds == 1)
        #expect(h.store.result?.session == "S1")
        #expect(h.appOpens.isEmpty, "the keyboard is already in the original app")
        #expect(h.appNotifier.posted.contains(.resultReady))
        h.keyboard.resultReadySignal()
        #expect(h.inserted.count == 1, "fresh process: \(freshProcess)")
    }
    // Positive control: stop in the main app returns to the target.
    let c = Harness()
    c.run("start")
    c.run("stop")
    #expect(c.appOpens.count == 1)
}

@Test("IV55: switching S2 off during a session ends it like 「結束錄音段落」; the next S1 stop returns")
func iv55S2SwitchOffEndsSession() {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    #expect(h.store.s2 != nil)
    h.s2Enabled = false
    h.app.s2SwitchChanged(enabled: false)
    #expect(h.store.s2 == nil)
    #expect(!h.app.s2Active)
    #expect(h.store.state?.code == .idle)
    #expect(h.recorder.sessionEnds == 1)
    let opensBefore = h.appOpens.count
    h.run("start")
    h.run("stop")
    #expect(h.appOpens.count == opensBefore + 1, "S1 auto return works again")
    // Positive control: the switch stays on, the session stays.
    let c = Harness()
    c.s2Enabled = true
    c.run("start")
    c.app.s2SwitchChanged(enabled: true)
    #expect(c.store.s2 != nil && c.app.s2Active)
}

// MARK: - Owner decisions G-J and verifier round 2 (2026-11-26)

/// The IV56 tokens of the journal, in order.
func backgroundOrder(_ h: Harness) -> [String] {
    h.container.journal.filter { ["bg begin", "bg end", "recorder stop", "recorder end", "write result.json"].contains($0) }
}

@Test("IV56: every S1 stop runs begin task → stop → write result → release recorder → end task; an S2 segment releases nothing")
func iv56BackgroundTaskOrder() throws {
    let s1Order = ["bg begin", "recorder stop", "write result.json", "recorder end", "bg end"]
    // The main app's stop button.
    let button = Harness()
    button.run("start")
    button.container.journal.removeAll()
    button.run("stop")
    #expect(backgroundOrder(button) == s1Order)
    // The keyboard's stop (OD17), app in the background.
    let keyboard = Harness()
    keyboard.run("start")
    keyboard.foreground = false
    keyboard.container.journal.removeAll()
    try keyboard.store.write(VoiceCommand(action: .stop, session: "S1", createdAt: 0))
    keyboard.app.commandSignal(inForeground: false)
    #expect(backgroundOrder(keyboard) == s1Order)
    // An interruption.
    let interrupt = Harness()
    interrupt.run("start")
    interrupt.container.journal.removeAll()
    interrupt.run("interrupt")
    #expect(backgroundOrder(interrupt) == s1Order)
    // The 10-minute limit.
    let limit = Harness()
    limit.run("start")
    limit.container.journal.removeAll()
    limit.run("advance:600.1")
    limit.run("tick")
    #expect(backgroundOrder(limit) == s1Order)
    // An asynchronous recognizer: nothing is released before the result.
    let late = Harness()
    late.transcriber.deferred = true
    late.run("start")
    late.container.journal.removeAll()
    late.run("stop")
    #expect(backgroundOrder(late) == ["bg begin", "recorder stop"])
    late.transcriber.finish()
    #expect(backgroundOrder(late) == s1Order)
    // Control: an S2 segment.
    let s2 = Harness()
    s2.s2Enabled = true
    s2.run("start")
    s2.container.journal.removeAll()
    s2.run("stop")
    #expect(backgroundOrder(s2) == ["bg begin", "recorder stop", "write result.json", "bg end"])
}

@Test("IV58: a recognition finished in the background with no session unloads the model; a foreground stop does not")
func iv58UnloadAfterBackgroundRecognition() throws {
    let keyboard = Harness()
    keyboard.run("start")
    keyboard.foreground = false
    try keyboard.store.write(VoiceCommand(action: .stop, session: "S1", createdAt: 0))
    keyboard.app.commandSignal(inForeground: false)
    #expect(keyboard.unloads == 1)
    let interrupt = Harness()
    interrupt.run("start")
    interrupt.foreground = false
    interrupt.run("interrupt")
    #expect(interrupt.unloads == 1)
    // Control: the app's own stop in the foreground (it unloads later, on entering the background).
    let c = Harness()
    c.run("start")
    c.run("stop")
    #expect(c.unloads == 0)
}

@Test("IV60: recognizing keeps a heartbeat; a late completion does not overwrite a newer recording, idle or unload")
func iv60RecognizingHeartbeatAndLateCompletion() throws {
    let h = Harness()
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    h.run("advance:1")
    h.run("tick")
    #expect(h.store.state?.code == .recognizing && h.store.state?.heartbeat == 1)
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    #expect(h.store.state?.code == .recording)
    h.transcriber.finish()
    #expect(h.store.state?.code == .recording && h.store.state?.session == "S9", "the old completion does not overwrite")
    #expect(h.store.result?.session == "S1", "the old result is still written")
    // S2 ends with a recognition pending; a new S1 recording starts before it completes.
    let s = Harness()
    s.s2Enabled = true
    s.transcriber.deferred = true
    s.run("start")
    s.run("stop")
    s.run("endS2")
    s.s2Enabled = false
    s.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    s.transcriber.finish()
    #expect(s.store.state?.code == .recording)
    #expect(s.unloads == 0, "no unload under a live recording")
}

@Test("IV61: with 「插入語音結果」 shown and a live recording, the key is 停, the button stays, and the key stops")
func iv61KeyLabelFollowsRecording() throws {
    for (age, live) in [(4.9, true), (5.1, false)] {
        let h = Harness()
        h.clock.now = 1000
        h.keyboardStarts("A")
        try h.placeResult(session: "B", age: 200)
        try h.store.write(VoiceState(code: .recording, session: "S0", heartbeat: h.clock.now - age))
        h.keyboard.viewWillAppear()
        h.keyboard.refreshStatus()
        // A heartbeat that is too old: the recording broke off, which is told for 4 s before the button (IV81).
        #expect(h.keyboard.banner == (live ? .insertResult : .interrupted), "heartbeat \(age) s")
        #expect(h.keyboard.isRecordingLive == live, "heartbeat \(age) s")
        if live {
            h.keyboard.voiceKeyTapped()
            #expect(h.store.command?.action == .stop && h.store.command?.session == "S0")
        } else {
            h.clock.now += VoiceTiming.problemNotice
            h.keyboard.refreshStatus()
            #expect(h.keyboard.banner == .insertResult && h.store.result?.session == "B", "then the button is there")
        }
    }
}

@Test("IV62: a second start URL during the microphone prompt is ignored")
func iv62PermissionPromptRace() {
    let h = Harness()
    h.microphonePromptOpen = true
    h.app.handle(url: VoiceURL.start(session: "S1"), inForeground: true)
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    h.grantMicrophone()
    #expect(h.recorder.starts == 1)
    #expect(h.app.recordingSession == "S1")
}

@Test("IV63: a start URL inside a live S2 session records without restarting the 10-minute limit")
func iv63S2StartKeepsLimit() {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    h.run("advance:300")
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    #expect(h.app.recordingSession == "S9")
    #expect(h.store.s2?.startedAt == 0, "the session start time is kept")
    #expect(h.appOpens.count == 2, "the first start and this start each return once")
    h.run("advance:300")
    h.run("tick")
    #expect(h.store.s2 == nil, "the session ends 600 s after its first start")
}

@Test("IV48: inside a live S2 session a recognizing state blocks the voice key too")
func iv48S2Recognizing() throws {
    let h = Harness()
    h.s2Enabled = true
    h.clock.now = 100
    try h.store.write(VoiceS2Session(session: "S0", startedAt: 90, heartbeat: 99.5))
    try h.store.write(VoiceState(code: .recognizing, session: "S0", heartbeat: 99.5))
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command == nil)
    #expect(h.keyboardNotifier.posted.isEmpty)
    #expect(h.keyboard.banner == .recognizing)
}

@Test("IV7: inside a live S2 session a stale recording heartbeat makes the key start, not stop")
func iv7S2StaleRecordingStarts() throws {
    let h = Harness()
    h.s2Enabled = true
    h.clock.now = 100
    try h.store.write(VoiceS2Session(session: "S0", startedAt: 90, heartbeat: 99.5))
    try h.store.write(VoiceState(code: .recording, session: "S0", heartbeat: 94.9))
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command?.action == .start)
    #expect(h.keyboard.banner == .recording)
}

@Test("IV53: a new keyboard process stops an S2 segment and still auto-inserts; a stop for another session is ignored")
func iv53S2NewProcessAndOtherSession() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("advance:1")
    h.run("tick")
    h.keyboard = h.makeKeyboard()
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command?.action == .stop && h.store.command?.session == "S1")
    #expect(h.keyboard.latestSession == "S1")
    #expect(h.keyboard.banner == .recording)
    h.app.commandSignal(inForeground: false)
    h.keyboard.resultReadySignal()
    #expect(h.inserted.count == 1)
    // A stop command for another session does not stop the current recording.
    let o = Harness()
    o.run("start")
    try o.store.write(VoiceCommand(action: .stop, session: "S9", createdAt: 0))
    o.app.commandSignal(inForeground: false)
    #expect(o.app.recordingSession == "S1")
    #expect(o.recorder.stops == 0)
}

@Test("IV49: two pending recognitions at the session end; idle and unload wait for the last one")
func iv49TwoPendingRecognitions() throws {
    let h = Harness()
    h.s2Enabled = true
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    try h.store.write(VoiceCommand(action: .start, session: "S9", createdAt: 1))
    h.app.commandSignal(inForeground: false)
    try h.store.write(VoiceCommand(action: .stop, session: "S9", createdAt: 2))
    h.app.commandSignal(inForeground: false)
    h.run("endS2")
    h.transcriber.finishOne()
    #expect(h.store.state?.code != .idle)
    #expect(h.unloads == 0)
    h.transcriber.finishOne()
    #expect(h.store.state?.code == .idle)
    #expect(h.unloads == 1)
}

@Test("IV3: only taipo://voice/start is a start URL")
func iv3StartURLPath() {
    #expect(VoiceURL.startSession(in: VoiceURL.start(session: "X")) == "X")
    #expect(VoiceURL.startSession(in: URL(string: "taipo://voice/stop?session=X")!) == nil)
    #expect(VoiceURL.startSession(in: URL(string: "taipo://other/start?session=X")!) == nil)
}

@Test("IV5: the result's creation time is the injected clock")
func iv5ResultCreatedAt() {
    let h = Harness()
    h.clock.now = 123
    h.run("start")
    h.run("stop")
    #expect(h.store.result?.createdAt == 123)
}

@Test("IV13: the real DirectoryContainer writes, reads and removes in a temporary directory")
func iv13DirectoryContainer() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-iv13-\(UUID().uuidString)")
    let container = DirectoryContainer(url: dir)
    try container.write("x.json", Data("示意".utf8))
    #expect(container.read("x.json") == Data("示意".utf8))
    #expect(container.names().contains("x.json"))
    container.remove("x.json")
    #expect(container.read("x.json") == nil)
    #expect(!container.names().contains("x.json"))
}

@Test("IV64: XCUITests add no screenshots or attachments; the scheme turns automatic capture off; the xcresult check exists")
func iv64NoUITestAttachments() throws {
    let uiTests = try String(contentsOf: repoRoot.appendingPathComponent("iOS/UITests/TaipoUITests.swift"), encoding: .utf8)
    for forbidden in ["screenshot()", "XCTAttachment", "add("] {
        #expect(!uiTests.contains(forbidden), "TaipoUITests.swift contains \(forbidden)")
    }
    #expect(uiTests.contains("XCUIApplication"), "positive control: the UI test file was read")
    let yml = try String(contentsOf: repoRoot.appendingPathComponent("iOS/project.yml"), encoding: .utf8)
    #expect(yml.contains("captureScreenshotsAutomatically: false"))
    let script = repoRoot.appendingPathComponent("scripts/ios/check-xcresult-attachments.sh")
    #expect(FileManager.default.isExecutableFile(atPath: script.path))
}

// MARK: - Verifier round 3 (2026-11-27)

@Test("IV60: a late completion does not release the recorder of a newer recording")
func iv60LateCompletionKeepsNewRecorder() {
    let h = Harness()
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    h.transcriber.finish()
    #expect(h.recorder.sessionEnds == 0, "S9 is still recording")
    h.run("stop")
    h.transcriber.finish()
    #expect(h.recorder.sessionEnds == 1)
}

@Test("IV56: interruption order — too short releases at once; with an async recognizer it waits for the result")
func iv56InterruptionOrder() {
    let short = Harness(seconds: 0.3)
    short.run("start")
    short.container.journal.removeAll()
    short.run("interrupt")
    #expect(backgroundOrder(short) == ["bg begin", "recorder stop", "recorder end", "bg end"])
    let late = Harness()
    late.transcriber.deferred = true
    late.run("start")
    late.container.journal.removeAll()
    late.run("interrupt")
    #expect(backgroundOrder(late) == ["bg begin", "recorder stop"])
    late.transcriber.finish()
    #expect(backgroundOrder(late) == ["bg begin", "recorder stop", "write result.json", "recorder end", "bg end"])
}

@Test("IV58: a too-short background interruption unloads; a background completion under a newer recording does not")
func iv58UnloadEdges() {
    let short = Harness(seconds: 0.3)
    short.run("start")
    short.foreground = false
    short.run("interrupt")
    #expect(short.unloads == 1)
    let busy = Harness()
    busy.transcriber.deferred = true
    busy.run("start")
    busy.foreground = false
    busy.run("stop")
    busy.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    busy.transcriber.finish()
    #expect(busy.unloads == 0)
}

@Test("IV59: the S1 limit counts from the recording start, does not return in the background, and leaves S2 to its own limit")
func iv59LimitEdges() {
    let h = Harness()
    h.clock.now = 1000
    h.run("start")
    h.run("advance:599.9")
    h.run("tick")
    #expect(h.app.recordingSession == "S1")
    h.run("advance:0.2")
    h.run("tick")
    #expect(h.app.recordingSession == nil)
    #expect(h.store.result != nil)
    let background = Harness()
    background.run("start")
    background.foreground = false
    background.run("advance:600.1")
    background.run("tick")
    #expect(background.store.result != nil)
    #expect(background.appOpens.isEmpty, "no return from the background")
    let s2 = Harness()
    s2.s2Enabled = true
    s2.run("start")
    s2.run("advance:600.1")
    s2.run("tick")
    #expect(s2.store.s2 == nil, "the S2 limit ended the session")
    #expect(s2.appOpens.count == 1, "only the session start returned")
}

@Test("IV62: inside S2, a start command while a start URL waits for the microphone does not record twice")
func iv62S2CommandDuringPrompt() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    h.microphonePromptOpen = true
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    try h.store.write(VoiceCommand(action: .start, session: "S10", createdAt: 5))
    h.app.commandSignal(inForeground: false)
    h.grantMicrophone()
    #expect(h.recorder.starts == 2)
    #expect(h.app.recordingSession == "S9")
}

@Test("IV53: in S2 the voice key stops the live recording and shows the recording banner at once")
func iv53S2StopBannerWithoutRefresh() {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    #expect(h.keyboard.banner != .recording, "precondition: the keyboard has not refreshed")
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command?.action == .stop)
    #expect(h.keyboard.banner == .recording)
}

@Test("IV65: 停 over 「插入語音結果」 hides the button; the new result replaces the old one and auto-inserts once")
func iv65NewResultReplacesOffered() throws {
    let h = Harness()
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    let url = try #require(h.keyboardOpens.first?.1)
    h.keyboard.viewDidDisappear()
    h.app.handle(url: url, inForeground: true)
    h.run("advance:1")
    h.run("tick")
    try h.placeResult(session: "OLD", age: 200, text: "舊示意")
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .insertResult, "precondition: the old result is offered")
    #expect(h.keyboard.isRecordingLive, "precondition: the key is 停")
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboard.banner == .recording, "the button is hidden")
    #expect(h.store.result?.session == "OLD", "kept until the new one has text")
    h.app.commandSignal(inForeground: false)
    #expect(h.store.result?.session == "S1", "the new result replaced the old one")
    h.keyboard.resultReadySignal()
    #expect(h.inserted.count == 1)
    #expect(!h.inserted.contains("舊示意"), "the old result is never inserted")
}

// MARK: - Verifier round 4 (2026-11-27)

/// The keyboard starts S1, the app records it, and an old result of another session is offered.
private func offerOldResultWhileRecording(_ h: Harness) throws {
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    let url = try #require(h.keyboardOpens.first?.1)
    h.keyboard.viewDidDisappear()
    h.app.handle(url: url, inForeground: true)
    h.run("advance:1")
    h.run("tick")
    try h.placeResult(session: "OLD", age: 200, text: "舊示意")
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .insertResult, "precondition: the old result is offered")
}

@Test("IV65: 停 keeps the offered result until the new one replaces it")
func iv65StopKeepsOffered() throws {
    let h = Harness()
    h.transcriber.deferred = true
    try offerOldResultWhileRecording(h)
    h.container.journal.removeAll()
    h.keyboard.voiceKeyTapped()
    #expect(h.store.result?.session == "OLD", "停 deletes nothing")
    #expect(h.container.journal == ["write command.json"])
    h.app.commandSignal(inForeground: false)
    h.keyboard.viewDidDisappear()
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .insertResult, "the old one can still be inserted")
    h.transcriber.finish()
    h.keyboard.resultReadySignal()
    #expect(h.inserted.isEmpty && h.keyboard.banner == .insertResult, "the keyboard came back after 停: the button offers the new result")
    h.keyboard.insertButtonTapped()
    #expect(h.inserted.count == 1)
    #expect(!h.inserted.contains("舊示意"))
}

@Test("IV65: after 停, a failed or empty recognition inserts nothing and the old result is still offered")
func iv65StopThenNoResult() throws {
    for mode in [FakeTranscriber.Mode.fail, .text("")] {
        let h = Harness(recognizer: mode)
        try offerOldResultWhileRecording(h)
        h.keyboard.voiceKeyTapped()
        h.app.commandSignal(inForeground: false)
        h.keyboard.resultReadySignal()
        h.keyboard.viewDidDisappear()
        h.keyboard.viewWillAppear()
        h.keyboard.refreshStatus()
        #expect(h.inserted.isEmpty)
        let code = try #require(h.store.state?.code)
        #expect([.modelUnavailable, .empty].contains(code) && h.keyboard.banner == .error(code), "what went wrong first")
        let failedAt = h.clock.now
        h.clock.now = failedAt + 3.9
        h.keyboard.refreshStatus()
        #expect(h.keyboard.banner == .error(code))
        h.clock.now = failedAt + 4
        h.keyboard.refreshStatus()
        #expect(h.keyboard.banner == .insertResult)
        #expect(h.store.result?.session == "OLD")
        h.keyboard.insertButtonTapped()
        #expect(h.inserted == ["舊示意"])
    }
}

@Test("IV65: inside S2, 停 also keeps the offered result")
func iv65S2StopKeepsOffered() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("advance:1")
    h.run("tick")
    try h.placeResult(session: "OLD", age: 200, text: "舊示意")
    h.keyboard.viewWillAppear()
    #expect(h.keyboard.banner == .insertResult, "precondition: the old result is offered")
    h.container.journal.removeAll()
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command?.action == .stop)
    #expect(h.store.result?.session == "OLD")
    #expect(h.container.journal == ["write command.json"])
}

@Test("IV60: an S1 late completion does not release the recorder inside an S2 session")
func iv60S1LateCompletionInsideS2() {
    let h = Harness()
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    h.s2Enabled = true
    h.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    h.run("stop")
    h.transcriber.finishOne()
    #expect(h.recorder.sessionEnds == 0, "the S2 session keeps the microphone")
}

@Test("IV58: no background unload while another recognition is pending or inside an S2 session")
func iv58NoUnloadWhileBusy() {
    let two = Harness()
    two.transcriber.deferred = true
    two.run("start")
    two.run("stop")
    two.app.handle(url: VoiceURL.start(session: "S9"), inForeground: true)
    two.run("stop")
    two.foreground = false
    two.transcriber.finishOne()
    #expect(two.unloads == 0, "one recognition is still pending")
    two.transcriber.finishOne()
    #expect(two.unloads == 1)
    let s2 = Harness()
    s2.s2Enabled = true
    s2.run("start")
    s2.foreground = false
    try? s2.store.write(VoiceCommand(action: .stop, session: s2.app.recordingSession ?? "", createdAt: 1))
    s2.app.commandSignal(inForeground: false)
    #expect(s2.app.recordingSession == nil, "precondition: the segment stopped")
    #expect(s2.store.result != nil, "precondition: recognized")
    #expect(s2.unloads == 0, "the S2 session is still open")
}

// MARK: - Typeless-style Live Preview, Audio Level & Cancel (Item #144)

@Test("Item #144: live VoicePreview streams to keyboard, never logs text, and deletes preview.json on stop")
func item144LivePreviewStreamingAndCleanupOnStop() throws {
    let previewPhrase = "測試即時語音預覽"
    let h = Harness(recognizer: .text("最終完整文字"))
    h.s2Enabled = true
    h.clock.now = 500
    h.run("start")
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    #expect(h.keyboard.isRecordingLive)

    h.app.publishPreview(text: previewPhrase, level: 0.72)
    #expect(h.store.preview == VoicePreview(session: "S1", text: previewPhrase, level: 0.72, updatedAt: 500))
    #expect(h.appNotifier.posted.contains(.previewUpdated))

    // Keyboard picks up preview text and audio level on previewUpdatedSignal().
    h.keyboard.previewUpdatedSignal()
    #expect(h.keyboard.previewText == previewPhrase)
    #expect(h.keyboard.audioLevel == 0.72)

    // Privacy red line (IV29): logs contain char count only, NEVER any character of preview text.
    let joinedLogs = h.logs.joined(separator: "\n")
    #expect(joinedLogs.contains("voice preview session=S1 chars=\(previewPhrase.count)"))
    for ch in previewPhrase {
        #expect(!joinedLogs.contains(ch), "preview text must never be logged")
    }

    // Audio level update preserves latest preview text while refreshing RMS level.
    h.recorder.level = 0.35
    h.clock.now = 500.12
    h.app.publishAudioLevel()
    h.keyboard.previewUpdatedSignal()
    #expect(h.keyboard.previewText == previewPhrase)
    #expect(h.keyboard.audioLevel == 0.35)

    // Stopping deletes preview.json immediately and clears keyboard preview state.
    h.run("stop")
    #expect(h.store.preview == nil, "preview.json must be deleted immediately on stop")
    #expect(h.app.latestPreviewText.isEmpty)
    h.keyboard.previewUpdatedSignal()
    #expect(h.keyboard.previewText.isEmpty)
    #expect(h.keyboard.audioLevel == 0)
}

@Test("Item #144: requestLivePreviewIfReady respects thresholds, single-flight, and drops stale previews after stop")
func item144RequestLivePreviewSingleFlightAndStaleDrop() {
    let h = Harness(recognizer: .text("嗯，即時串流"))
    h.transcriber.deferred = true
    h.clock.now = 100
    h.run("start")

    // Below 0.45 s threshold -> does not invoke transcriber.
    h.recorder.liveSamples = Array(repeating: 0.05, count: Int(0.30 * VoiceTiming.sampleRate))
    h.app.requestLivePreviewIfReady()
    #expect(h.transcriber.calls == 0)

    // Above 0.45 s -> invokes transcriber once; a second call while in-flight is ignored.
    h.recorder.liveSamples = Array(repeating: 0.05, count: Int(0.60 * VoiceTiming.sampleRate))
    h.recorder.level = 0.55
    h.app.requestLivePreviewIfReady()
    h.recorder.liveSamples = Array(repeating: 0.05, count: Int(1.20 * VoiceTiming.sampleRate))
    h.app.requestLivePreviewIfReady()
    #expect(h.transcriber.calls == 1, "single-flight prevents overlapping preview decodes")

    // Completing the preview writes post-processed text to preview.json.
    h.transcriber.finishOne()
    #expect(h.store.preview?.text == "即時串流")
    #expect(h.store.preview?.level == 0.55)

    // Start another preview decode, then stop before it finishes -> stale completion is dropped.
    h.recorder.liveSamples = Array(repeating: 0.05, count: Int(2.00 * VoiceTiming.sampleRate))
    h.app.requestLivePreviewIfReady()
    #expect(h.transcriber.calls == 2)
    h.run("stop")  // queues final recognition (call #3) and removes preview.json
    #expect(h.store.preview == nil)
    h.transcriber.finishOne()  // stale preview finishes
    #expect(h.store.preview == nil, "stale preview must not recreate preview.json after stop")
}

@Test("Item #144: cancel from keyboard discards audio, writes no VoiceResult, deletes preview.json, and keeps S2 alive")
func item144CancelDiscardsAudioAndKeepsS2Alive() throws {
    let h = Harness(recognizer: .text("不應該被輸出"))
    h.s2Enabled = true
    h.clock.now = 200
    h.run("start")
    h.app.publishPreview(text: "講到一半取消", level: 0.6)
    h.keyboard.viewWillAppear()
    h.keyboard.refreshStatus()
    h.keyboard.previewUpdatedSignal()
    #expect(h.keyboard.previewText == "講到一半取消")
    #expect(h.store.preview != nil)

    // Tap Cancel on keyboard.
    h.keyboard.cancelVoiceTapped()
    #expect(h.store.command?.action == .cancel)
    #expect(h.store.command?.session == "S1")
    #expect(h.store.preview == nil)
    #expect(h.keyboard.previewText.isEmpty)
    #expect(h.keyboard.audioLevel == 0)
    #expect(h.keyboard.banner == .none)
    #expect(!h.keyboard.isRecordingLive)
    #expect(h.keyboardNotifier.posted.contains(.commandReady))

    // Main app handles cancel command in background.
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.stops == 1)
    #expect(h.transcriber.calls == 0, "cancel must never invoke transcription")
    #expect(h.store.result == nil, "cancel must never write VoiceResult")
    #expect(h.store.preview == nil, "preview.json must remain deleted")
    #expect(h.store.state?.code == .idle)
    #expect(h.app.s2Active, "S2 session stays alive after cancel so next tap needs zero app-switch")
    #expect(h.store.s2 != nil)
    #expect(h.recorder.sessionEnds == 0)

    // Positive control: next tap starts a fresh S2 segment with zero app-switch.
    h.keyboardOpens.removeAll()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.isEmpty)
    #expect(h.store.command?.action == .start)
}

@Test("Item #144: preview.json is deleted on interruption, S2 end, and idle cleanup; DarwinNotifier delivers previewUpdated")
func item144PreviewCleanupAndDarwinSignal() async throws {
    // Interruption cleanup.
    let h1 = Harness(seconds: 0.2)
    h1.run("start")
    h1.app.publishPreview(text: "中斷測試", level: 0.4)
    #expect(h1.store.preview != nil)
    h1.run("interrupt")
    #expect(h1.store.preview == nil)

    // S2 end cleanup.
    let h2 = Harness()
    h2.s2Enabled = true
    h2.run("start")
    h2.app.publishPreview(text: "結束測試", level: 0.5)
    #expect(h2.store.preview != nil)
    h2.run("endS2")
    #expect(h2.store.preview == nil)

    // Stale preview ignored by keyboard.
    let h3 = Harness()
    h3.clock.now = 100
    h3.run("start")
    h3.app.publishPreview(text: "過期預覽", level: 0.5)
    h3.keyboard.viewWillAppear()
    h3.clock.now = 106  // older than VoiceTiming.heartbeatTimeout (5s)
    h3.keyboard.previewUpdatedSignal()
    #expect(h3.keyboard.previewText.isEmpty)
    #expect(h3.keyboard.audioLevel == 0)

    // DarwinNotifier round-trip for `.previewUpdated`.
    #expect(VoiceSignal.previewUpdated.rawValue == "com.unknowntpo.taipo.voice.previewUpdated")
    let sender = DarwinNotifier()
    let receiver = DarwinNotifier()
    final class Box: @unchecked Sendable { var hits = 0 }
    let box = Box()
    await MainActor.run { receiver.observe(.previewUpdated) { box.hits += 1 } }
    sender.post(.previewUpdated)
    for _ in 0..<50 where await MainActor.run(body: { box.hits }) == 0 { try await Task.sleep(for: .milliseconds(50)) }
    #expect(await MainActor.run { box.hits } == 1)
    withExtendedLifetime(receiver) {}
}

// MARK: - Typeless-style Picture-in-Picture Skip-App-Switching Voice Mode (Item #145)

@Test("Item #145: isPiPActive keeps S2 alive past idle and 10-minute limits; flipping it off expires and cleans up")
func item145PiPKeepAlivePreventsS2Expiry() throws {
    let h = Harness()
    h.s2Enabled = true
    h.pipActive = true
    h.clock.now = 100
    h.run("start")
    h.run("stop")
    #expect(h.app.s2Active)
    #expect(h.store.s2 != nil)

    // Advance past s2IdleSeconds (120 s) -> stays alive while PiP is active.
    h.clock.now = 350
    h.run("tick")
    #expect(h.app.s2Active)
    #expect(h.store.s2?.heartbeat == 350)
    #expect(h.recorder.sessionEnds == 0)
    #expect(h.unloads == 0)

    // Advance well past s2MaximumSeconds (600 s) -> still alive while PiP is active.
    h.clock.now = 2_000
    h.run("tick")
    #expect(h.app.s2Active)
    #expect(h.store.s2?.heartbeat == 2_000)
    #expect(h.recorder.sessionEnds == 0)
    #expect(h.unloads == 0)

    // Positive control: once PiP is no longer active, the next tick expires S2 cleanly.
    h.pipActive = false
    h.clock.now = 2_001
    h.run("tick")
    #expect(!h.app.s2Active)
    #expect(h.store.s2 == nil)
    #expect(h.store.preview == nil)
    #expect(h.store.state?.code == .idle)
    #expect(h.recorder.sessionEnds == 1)
    #expect(h.unloads == 1)
}

@Test("Item #145: ensureStandbyS2ForPiP arms warm S2 standby without recording until keyboard taps 說")
func item145EnsureStandbyS2ForPiPZeroJumpFlow() throws {
    let h = Harness(recognizer: .text("畫中畫零跳轉"))
    h.s2Enabled = true
    h.pipActive = true
    h.clock.now = 50

    var readyResult: Bool?
    h.app.ensureStandbyS2ForPiP { readyResult = $0 }
    #expect(readyResult == true)
    #expect(h.recorder.standbyPrepares == 1)
    #expect(h.recorder.starts == 0, "warm standby must not start capturing audio until user taps 說")
    #expect(h.app.s2Active)
    #expect(h.app.recordingSession == nil)
    #expect(h.store.s2?.heartbeat == 50)
    #expect(h.store.state?.code == .idle)

    // Keyboard taps 說 -> zero app-switch, signals S2 start command directly.
    h.keyboard.viewWillAppear()
    h.keyboard.voiceKeyTapped()
    #expect(h.keyboardOpens.isEmpty, "keyboard must not jump to TaipoApp when PiP standby S2 is live")
    #expect(h.store.command?.action == .start)
    #expect(h.keyboardNotifier.posted == [.commandReady])

    // Main app handles start command in background -> starts capturing.
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 1)
    #expect(h.app.recordingSession == h.store.command?.session)
    #expect(h.store.state?.code == .recording)

    // Keyboard taps 停 -> stops segment, transcribes, auto-inserts, and keeps standby S2 alive.
    h.clock.now = 54
    h.app.tick()
    #expect(h.app.recordingElapsedSeconds == 4)
    h.keyboard.voiceKeyTapped()
    #expect(h.store.command?.action == .stop)
    h.app.commandSignal(inForeground: false)
    h.keyboard.resultReadySignal()
    #expect(h.inserted == ["畫中畫零跳轉"])
    #expect(h.app.s2Active)
    #expect(h.recorder.sessionEnds == 0)

    // Closing PiP (`×`) calls endS2Session() -> releases mic, deletes s2.json & preview.json, unloads model.
    h.pipActive = false
    h.app.endS2Session()
    #expect(!h.app.s2Active)
    #expect(h.store.s2 == nil)
    #expect(h.store.preview == nil)
    #expect(h.store.state?.code == .idle)
    #expect(h.recorder.sessionEnds == 1)
    #expect(h.unloads == 1)
}

@Test("Item #145: ensureStandbyS2ForPiP fails closed on mic denied or recorder error, and VoiceSettings.pipEnabled defaults false")
func item145PiPStandbyFailurePathsAndSettings() {
    // Mic denied
    let denied = Harness()
    denied.microphoneGranted = false
    var deniedOK: Bool?
    denied.app.ensureStandbyS2ForPiP { deniedOK = $0 }
    #expect(deniedOK == false)
    #expect(!denied.app.s2Active)
    #expect(denied.store.s2 == nil)
    #expect(denied.store.state?.code == .micDenied)
    #expect(denied.recorder.standbyPrepares == 0)

    // Recorder standby failure
    let failed = Harness()
    failed.recorder.failStandby = true
    var failedOK: Bool?
    failed.app.ensureStandbyS2ForPiP { failedOK = $0 }
    #expect(failedOK == false)
    #expect(!failed.app.s2Active)
    #expect(failed.store.s2 == nil)
    #expect(failed.store.state?.code == .interrupted)

    // VoiceSettings.pipEnabled defaults to false and persists cleanly.
    let defaults = throwawayDefaults()
    let settings = VoiceSettings(defaults: defaults)
    #expect(settings.pipEnabled == false)
    settings.pipEnabled = true
    #expect(VoiceSettings(defaults: defaults).pipEnabled == true)
    settings.pipEnabled = false
    #expect(VoiceSettings(defaults: defaults).pipEnabled == false)
}

// MARK: - No voice model, and the end of a standby (Spec 066, 2026-12-19)

@Test("IV66: without the voice model a start URL opens no microphone and no standby; it reports model_unavailable at once", arguments: [true, false])
func iv66NoModelStartsNothing(s2: Bool) throws {
    let h = Harness()
    h.s2Enabled = s2
    h.modelReady = false
    h.keyboard.voiceKeyTapped()
    let session = try #require(h.keyboard.latestSession)
    h.app.handle(url: VoiceURL.start(session: session), inForeground: true)
    #expect(h.microphoneRequests == 0 && h.recorder.starts == 0)
    #expect(h.app.recordingSession == nil && !h.app.s2Active && h.store.s2 == nil)
    #expect(h.app.returnStatus == .none && h.appOpens.isEmpty)
    #expect(h.app.lastCode == .modelUnavailable && h.store.state?.code == .modelUnavailable)
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .error(.modelUnavailable), "the keyboard that started it says why")
    // The download ends: the reason goes away on both sides, and the next key records as before.
    h.modelReady = true
    h.app.modelBecameReady()
    #expect(h.app.lastCode == .idle && h.store.state?.code == .idle)
    h.app.handle(url: VoiceURL.start(session: "NEXT"), inForeground: true)
    #expect(h.app.recordingSession == "NEXT" && h.recorder.starts == 1 && h.microphoneRequests == 1)
    #expect(h.app.s2Active == s2)
    h.app.modelBecameReady()
    #expect(h.app.lastCode == .recording, "only the missing-model state is cleared")
}

@Test("IV66: the model is gone during a standby — an in-place start records nothing, ends the standby and says why")
func iv66ModelGoneDuringStandby() throws {
    let h = Harness()
    h.s2Enabled = true
    h.run("start")
    h.run("stop")
    #expect(h.app.s2Active)
    h.modelReady = false
    h.keyboard.voiceKeyTapped()  // in place: a command, no URL
    h.app.commandSignal(inForeground: false)
    #expect(h.recorder.starts == 1 && h.app.recordingSession == nil)
    #expect(!h.app.s2Active && h.store.s2 == nil && h.recorder.sessionEnds == 1)
    #expect(h.store.state?.code == .modelUnavailable)
    h.keyboard.refreshStatus()
    #expect(h.keyboard.banner == .error(.modelUnavailable))
    // Positive control: with the model the same key records in place, without another microphone request.
    let c = Harness()
    c.s2Enabled = true
    c.run("start")
    c.run("stop")
    c.keyboard.voiceKeyTapped()
    c.app.commandSignal(inForeground: false)
    #expect(c.recorder.starts == 2 && c.app.recordingSession != nil && c.app.s2Active)
    #expect(c.microphoneRequests == 1 && c.keyboardOpens.isEmpty)
}

@Test("IV67: a standby that ended has nothing to go back to: the manual-return hint ends with it", arguments: ["button", "switch", "idle"])
func iv67StandbyEndClearsManualReturn(how: String) {
    let h = Harness(resolver: FixedResolver(.none))
    h.s2Enabled = true
    h.run("start")
    #expect(h.app.returnStatus == .manualReturn, "the hint is there during the standby")
    h.app.cancelTapped()
    #expect(h.app.returnStatus == .manualReturn && h.app.s2Active)
    switch how {
    case "button": h.app.endS2Session()
    case "switch": h.app.s2SwitchChanged(enabled: false)
    default: h.clock.now += VoiceTiming.s2IdleSeconds + 1; h.app.tick()
    }
    #expect(!h.app.s2Active && h.app.lastCode == .idle)
    #expect(h.app.returnStatus == .none)
}

// MARK: - Deleting the voice model (Spec 066, 2026-12-19)

@Test("IV68: deleting the model discards the recording and what is being recognized: a late text is never inserted", arguments: [true, false])
func iv68DiscardedRecognitionGivesNothing(s2: Bool) {
    let h = Harness()
    h.s2Enabled = s2
    h.transcriber.deferred = true
    h.run("start")
    h.run("stop")
    #expect(h.app.lastCode == .recognizing)
    h.app.discardRecordings()
    h.app.endS2Session()
    h.transcriber.finish()
    #expect(h.store.result == nil && h.app.lastCode == .idle && h.store.state?.code == .idle)
    #expect(!h.app.s2Active && h.store.s2 == nil)
    // The next recording is recognized as before.
    h.run("start")
    h.run("stop")
    h.transcriber.finish()
    #expect(h.store.result != nil && h.app.lastCode == .ready)
    // While recording: the samples are dropped, nothing is recognized.
    let calls = h.transcriber.calls
    h.run("start")
    h.app.discardRecordings()
    #expect(h.app.recordingSession == nil && h.transcriber.calls == calls && h.store.result == nil)
}

@Test("IV68: with nothing recorded or recognized a finished result stays")
func iv68FinishedResultStays() {
    let h = Harness()
    h.run("start")
    h.run("stop")
    #expect(h.store.result != nil)
    h.app.discardRecordings()
    #expect(h.store.result != nil && h.app.lastCode == .ready)
}

// MARK: - 1.1 (29) Anonymous Voice Diagnostic Callbacks

private final class FailingResultWriteContainer: VoiceContainer {
    var files: [String: Data] = [:]
    var failWriteResult = false
    func read(_ name: String) -> Data? { files[name] }
    func write(_ name: String, _ data: Data) throws {
        if failWriteResult && name == VoiceStore.File.result {
            throw CocoaError(.fileWriteNoPermission)
        }
        files[name] = data
    }
    func remove(_ name: String) { files[name] = nil }
    func names() -> [String] { Array(files.keys) }
}

@Test("1.1 (29): voice anonymous diagnostic callbacks cover happy auto-claim path without text or session IDs")
func voiceAnonymousDiagnosticHappyPath() {
    let container = MemoryContainer()
    let store = VoiceStore(container: container)
    let clock = FakeClock()
    let appNotifier = FakeNotifier()
    let kbNotifier = FakeNotifier()
    var appEvents: [VoiceAppDiagnosticEvent] = []
    var kbEvents: [KeyboardVoiceDiagnosticEvent] = []
    var inserted: [String] = []
    let field = UUID()

    let app = VoiceSessionController(environment: VoiceAppEnvironment(
        store: store,
        recorder: PhoneRecorder(),
        transcriber: FakeTranscriber(.text("SECRET_VOICE_CANARY_42")),
        postProcess: { $0 },
        now: { clock.now },
        notifier: appNotifier,
        resolver: FixedResolver(.none),
        open: { _, done in done(false) },
        s2Enabled: { false },
        requestMicrophone: { $0(true) },
        onDiagnostic: { appEvents.append($0) }
    ))
    let memory = KeyboardVoiceMemory()
    let kb = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
        hasFullAccess: { true },
        store: { store },
        s2Enabled: { false },
        now: { clock.now },
        newSessionID: { "SESSION_SECRET_999" },
        responders: { [.application] },
        open: { _, url in app.handle(url: url, inForeground: true) },
        notifier: kbNotifier,
        document: { field },
        insert: { text, _ in inserted.append(text); return true },
        commitComposition: {},
        mayInsert: { true },
        onDiagnostic: { kbEvents.append($0) }
    ), memory: memory)

    kb.viewWillAppear()
    kb.voiceKeyTapped()
    clock.now += 2
    app.tick()
    kb.voiceKeyTapped()  // finished on the keyboard, so the result goes in by itself
    app.commandSignal(inForeground: false)
    clock.now += 3
    kb.resultReadySignal()

    let expectedLen = "SECRET_VOICE_CANARY_42".utf16.count
    #expect(appEvents == [.resultWritten(utf16Len: expectedLen)])
    #expect(kbEvents == [
        .checkResult(outcome: .noFile, ageSec: nil),
        .notifyReceived(isVisible: true),
        .checkResult(outcome: .autoClaiming, ageSec: 3),
        .resultRemoved(mode: .auto, utf16Len: expectedLen),
        .insertAttempt(mode: .auto, utf16Len: expectedLen),
        .insertReturned(mode: .auto, utf16Len: expectedLen),
    ])
    #expect(inserted == ["SECRET_VOICE_CANARY_42"])
    let serialized = "\(appEvents) \(kbEvents)"
    #expect(!serialized.contains("SECRET_VOICE_CANARY"))
    #expect(!serialized.contains("SESSION_SECRET"))
    #expect(!serialized.contains(field.uuidString))
}

@Test("1.1 (29): voice anonymous diagnostic callbacks cover check outcomes, rejection, and restore success/failure")
func voiceAnonymousDiagnosticEdgeAndFailurePaths() throws {
    let container = FailingResultWriteContainer()
    let store = VoiceStore(container: container)
    let clock = FakeClock()
    var hasFullAccess = false
    var mayInsert = true
    var insertAccepts = true
    var kbEvents: [KeyboardVoiceDiagnosticEvent] = []
    let memory = KeyboardVoiceMemory()
    let kb = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
        hasFullAccess: { hasFullAccess },
        store: { store },
        s2Enabled: { false },
        now: { clock.now },
        newSessionID: { "S-NEW" },
        responders: { [.application] },
        open: { _, _ in },
        notifier: FakeNotifier(),
        document: { nil },
        insert: { _, _ in insertAccepts },
        commitComposition: {},
        mayInsert: { mayInsert },
        onDiagnostic: { kbEvents.append($0) }
    ), memory: memory)

    // Hidden notify + no full access
    kb.resultReadySignal()
    kb.viewWillAppear()
    #expect(kbEvents == [
        .notifyReceived(isVisible: false),
        .checkResult(outcome: .skippedNoFullAccess, ageSec: nil),
    ])

    // Deferred to button (unknown session), then secure skip, then manual reject + restoreSucceeded, then restoreFailed
    hasFullAccess = true
    kbEvents.removeAll()
    try store.write(VoiceResult(session: "OTHER-S", text: "語音測試", createdAt: 10))
    clock.now = 15
    kb.resultReadySignal()
    #expect(kbEvents == [
        .notifyReceived(isVisible: true),
        .checkResult(outcome: .deferredToButton, ageSec: 5),
    ])

    // Manual button while secure (mayInsert == false)
    kbEvents.removeAll()
    mayInsert = false
    kb.insertButtonTapped()
    #expect(kbEvents == [
        .checkResult(outcome: .skippedSecure, ageSec: 5),
        .insertRejected(mode: .manual, utf16Len: 4),
    ])

    // Manual button: env.insert refuses -> restoreSucceeded
    kbEvents.removeAll()
    mayInsert = true
    insertAccepts = false
    kb.insertButtonTapped()
    #expect(kbEvents == [
        .checkResult(outcome: .manualClaiming, ageSec: 5),
        .resultRemoved(mode: .manual, utf16Len: 4),
        .insertAttempt(mode: .manual, utf16Len: 4),
        .insertRejected(mode: .manual, utf16Len: 4),
        .restoreSucceeded(mode: .manual),
    ])

    // Manual button: env.insert refuses and store.write fails -> restoreFailed
    kbEvents.removeAll()
    container.failWriteResult = true
    kb.insertButtonTapped()
    #expect(kbEvents == [
        .checkResult(outcome: .manualClaiming, ageSec: 5),
        .resultRemoved(mode: .manual, utf16Len: 4),
        .insertAttempt(mode: .manual, utf16Len: 4),
        .insertRejected(mode: .manual, utf16Len: 4),
        .restoreFailed(mode: .manual),
    ])
    #expect(kb.banner == .containerUnavailable)

    // Stale expired + alreadyInserted
    container.failWriteResult = false
    kbEvents.removeAll()
    try store.write(VoiceResult(session: "DUP-S", text: "重複", createdAt: 10))
    memory.inserted = ["DUP-S"]
    kb.resultReadySignal()
    #expect(kbEvents.contains(.checkResult(outcome: .alreadyInserted, ageSec: 5)))

    kbEvents.removeAll()
    try store.write(VoiceResult(session: "OLD-S", text: "過期", createdAt: 10))
    clock.now = 10 + VoiceTiming.resultLifetime + 10
    kb.resultReadySignal()
    #expect(kbEvents.contains(.checkResult(outcome: .staleExpired, ageSec: Int(VoiceTiming.resultLifetime + 10))))
}

@Test("1.1 (29) R2 Item 3: App voice diagnostic runs only after resultReady notification and autoReturn")
func voiceAppDiagnosticRunsAfterNotifyAndAutoReturn() {
    let container = MemoryContainer()
    let store = VoiceStore(container: container)
    let clock = FakeClock()
    var order: [String] = []

    final class RecordingNotifier: VoiceNotifier {
        let onPost: (VoiceSignal) -> Void
        init(_ onPost: @escaping (VoiceSignal) -> Void) { self.onPost = onPost }
        func post(_ signal: VoiceSignal) { onPost(signal) }
    }

    let app = VoiceSessionController(environment: VoiceAppEnvironment(
        store: store,
        recorder: PhoneRecorder(),
        transcriber: FakeTranscriber(.text("測試語音")),
        postProcess: { $0 },
        now: { clock.now },
        notifier: RecordingNotifier { order.append("notify:\($0.rawValue)") },
        resolver: FixedResolver(.url(URL(string: "testapp://back")!)),
        open: { _, done in
            order.append("autoReturn")
            done(true)
        },
        s2Enabled: { false },
        requestMicrophone: { $0(true) },
        onDiagnostic: { _ in order.append("diag") }
    ))

    app.handle(url: VoiceURL.start(session: "S-ORDER"), inForeground: true)
    clock.now += 1
    app.stopTapped()

    #expect(order == ["notify:\(VoiceSignal.resultReady.rawValue)", "autoReturn", "diag"])
}

@Test("1.1 (29) R2 Item 4: out-of-range VoiceResult.createdAt never crashes with or without diagnostic observer")
func voiceOutOfRangeCreatedAtNeverCrashes() throws {
    for createdAt in [-1e30, -Double.greatestFiniteMagnitude, 1e30] {
        // Without observer (diagnostic disabled): must still not crash!
        do {
            let store = VoiceStore(container: MemoryContainer())
            try store.write(VoiceResult(session: "S-NIL-\(createdAt)", text: "語音", createdAt: createdAt))
            let kb = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
                hasFullAccess: { true },
                store: { store },
                s2Enabled: { false },
                now: { 1_800_000_000 },
                newSessionID: { "S-KB" },
                responders: { [.application] },
                open: { _, _ in },
                notifier: FakeNotifier(),
                document: { nil },
                insert: { _, _ in true },
                commitComposition: {},
                mayInsert: { true },
                onDiagnostic: nil
            ))
            kb.viewWillAppear()
            try store.write(VoiceResult(session: "S-NIL-BTN-\(createdAt)", text: "語音", createdAt: createdAt))
            kb.insertButtonTapped()
        }

        // With observer: out-of-range ageSec reports nil (never traps); negative age clamps to 0.
        do {
            let store = VoiceStore(container: MemoryContainer())
            var events: [KeyboardVoiceDiagnosticEvent] = []
            try store.write(VoiceResult(session: "S-OBS-\(createdAt)", text: "語音", createdAt: createdAt))
            let kb = KeyboardVoiceController(environment: KeyboardVoiceEnvironment(
                hasFullAccess: { true },
                store: { store },
                s2Enabled: { false },
                now: { 1_800_000_000 },
                newSessionID: { "S-KB" },
                responders: { [.application] },
                open: { _, _ in },
                notifier: FakeNotifier(),
                document: { nil },
                insert: { _, _ in true },
                commitComposition: {},
                mayInsert: { true },
                onDiagnostic: { events.append($0) }
            ))
            kb.viewWillAppear()
            if createdAt < 0 {
                #expect(events.contains(.checkResult(outcome: .staleExpired, ageSec: nil)))
                #expect(store.result == nil)
            } else {
                #expect(events.contains(.checkResult(outcome: .deferredToButton, ageSec: 0)))
            }
            events.removeAll()
            try store.write(VoiceResult(session: "S-OBS-BTN-\(createdAt)", text: "語音", createdAt: createdAt))
            kb.insertButtonTapped()
            if createdAt < 0 {
                #expect(events.contains(.checkResult(outcome: .staleExpired, ageSec: nil)))
                #expect(store.result == nil)
            }
        }
    }
}
