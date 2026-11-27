import Darwin
import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoVoice
import TaipoVoiceHelperProtocol

// Spec 034 Stage 4 (OD11 plan C): shared-LLM candidate decisions through the Qwen helper. The frame
// tests use the case file; the routing and priority tests drive real processes of the test-only fake
// helper (protocol version 2), which scores each candidate as minus its Unicode scalar count. Every
// candidate string is illustrative, never typed or spoken text.

// MARK: - QW33 frame (case file)

struct DecisionFrameCase: Decodable, Sendable, CustomTestStringConvertible {
    let id: String
    let name: String
    let kind: String
    let accepted: Bool
    let prefix: String?
    let texts: [String]?
    let bytes: Int?
    let count: Int?
    /// Numbers, or the string "-inf".
    let scores: [ScoreValue]?
    var testDescription: String { "\(id) \(name)" }

    enum ScoreValue: Decodable, Sendable {
        case number(Double)
        init(from decoder: Swift.Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let s = try? c.decode(String.self), s == "-inf" { self = .number(-.infinity); return }
            self = .number(try c.decode(Double.self))
        }
        var value: Double { if case let .number(v) = self { return v }; return .nan }
    }
}

private func decisionFrameCases() throws -> [DecisionFrameCase] {
    let url = try #require(Bundle.module.url(forResource: "qwen-decision-frame-cases", withExtension: "json",
                                             subdirectory: "Cases"))
    return try JSONDecoder().decode([DecisionFrameCase].self, from: Data(contentsOf: url))
}

private func header(_ frame: [UInt8], version: UInt8 = VoiceHelperFrame.qwenVersion) throws -> VoiceHelperFrame.Header {
    try VoiceHelperFrame.decodeHeader(Array(frame[0 ..< VoiceHelperFrame.headerSize]), version: version)
}

/// A response frame built by hand, so malformed bodies and foreign versions can be expressed.
private func rawFrame(version: UInt8, type: UInt8, id: UInt32, body: [UInt8]) -> [UInt8] {
    var out: [UInt8] = []
    func put<T: FixedWidthInteger>(_ v: T) { var le = v.littleEndian; withUnsafeBytes(of: &le) { out += $0 } }
    put(VoiceHelperFrame.magic)
    out += [version, type, 0, 0]
    put(id)
    put(UInt32(body.count))
    return out + body
}

@Test("QW33: score and scores frames (protocol version 2): candidates and −∞ round-trip, limits throw before sending, a count mismatch and version 1 readers are protocol errors (case file)",
      arguments: try decisionFrameCases())
func qw33DecisionFrames(_ row: DecisionFrameCase) throws {
    #expect(row.id == "QW33")
    let v2 = VoiceHelperFrame.qwenVersion
    switch row.kind {
    case "score":
        let request = VoiceHelperFrame.ScoreRequest(prefix: try #require(row.prefix), texts: try #require(row.texts))
        if row.accepted {
            let frame = try VoiceHelperFrame.encodeScore(id: 7, request)
            #expect(frame[4] == v2)
            let h = try header(frame)
            #expect(h.type == .score && h.requestID == 7)
            #expect(try VoiceHelperFrame.decodeScore(Array(frame[VoiceHelperFrame.headerSize...])) == request)
        } else {
            #expect(throws: VoiceHelperProtocolError.self) { _ = try VoiceHelperFrame.encodeScore(id: 7, request) }
        }
    case "score-size":
        // 4 (count) + 4 + prefix + 4 + 1 (one candidate "a") = the payload size.
        let target = try #require(row.bytes)
        let request = VoiceHelperFrame.ScoreRequest(prefix: String(repeating: "p", count: target - 13), texts: ["a"])
        if row.accepted {
            let frame = try VoiceHelperFrame.encodeScore(id: 1, request)
            #expect(frame.count - VoiceHelperFrame.headerSize == target)
            #expect(try VoiceHelperFrame.decodeScore(Array(frame[VoiceHelperFrame.headerSize...])) == request)
        } else {
            #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .score, length: UInt32(target))) {
                _ = try VoiceHelperFrame.encodeScore(id: 1, request)
            }
            // A reader never accepts that length either.
            let forged = rawFrame(version: v2, type: VoiceHelperFrameType.score.rawValue, id: 1, body: [])
            var bytes = Array(forged[0 ..< 16])
            withUnsafeBytes(of: UInt32(target).littleEndian) { bytes.replaceSubrange(12 ..< 16, with: $0) }
            #expect(throws: VoiceHelperProtocolError.payloadTooLarge(type: .score, length: UInt32(target))) {
                _ = try VoiceHelperFrame.decodeHeader(bytes, version: v2)
            }
        }
    case "scores":
        let values = try #require(row.scores).map(\.value)
        let expected = try #require(row.count)
        let frame = try VoiceHelperFrame.encodeResponse(id: 9, .scores(values, inferenceMs: 12.5), version: v2)
        let h = try header(frame)
        #expect(h.type == .scores)
        let decoded = try VoiceHelperFrame.decodeResponse(h, Array(frame[VoiceHelperFrame.headerSize...]))
        guard case let .scores(got, ms) = decoded else {
            Issue.record("not scores: \(decoded)")
            return
        }
        #expect(ms == 12.5)
        #expect(got.map(\.bitPattern) == values.map(\.bitPattern), "bit-exact, −∞ included")
        if row.accepted {
            try VoiceHelperFrame.checkScoreCount(got, expected: expected)
        } else {
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.scores)) {
                try VoiceHelperFrame.checkScoreCount(got, expected: expected)
            }
        }
    case "scores-malformed":
        // Count 2 but only one f64.
        var body: [UInt8] = []
        withUnsafeBytes(of: (1.0).bitPattern.littleEndian) { body += $0 }
        withUnsafeBytes(of: UInt32(2).littleEndian) { body += $0 }
        withUnsafeBytes(of: (-1.0).bitPattern.littleEndian) { body += $0 }
        let frame = rawFrame(version: v2, type: VoiceHelperFrameType.scores.rawValue, id: 3, body: body)
        let h = try header(frame)
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.scores)) {
            _ = try VoiceHelperFrame.decodeResponse(h, Array(frame[VoiceHelperFrame.headerSize...]))
        }
    case "score-reader":
        // A `score` body built by hand: declared count, prefix and texts, then `bytes` trailing bytes.
        var body: [UInt8] = []
        func put(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { body += $0 } }
        put(UInt32(try #require(row.count)))
        for text in [try #require(row.prefix)] + (try #require(row.texts)) {
            put(UInt32(text.utf8.count))
            body += Array(text.utf8)
        }
        body += [UInt8](repeating: 0, count: row.bytes ?? 0)
        if row.accepted {
            let request = try VoiceHelperFrame.decodeScore(body)
            #expect(request == VoiceHelperFrame.ScoreRequest(prefix: try #require(row.prefix), texts: try #require(row.texts)))
        } else {
            #expect(throws: VoiceHelperProtocolError.malformedPayload(.score)) { _ = try VoiceHelperFrame.decodeScore(body) }
        }
    case "scores-body":
        // A `scores` body whose declared count differs from the f64 values it carries.
        var body: [UInt8] = []
        withUnsafeBytes(of: (1.0).bitPattern.littleEndian) { body += $0 }
        withUnsafeBytes(of: UInt32(try #require(row.count)).littleEndian) { body += $0 }
        for value in try #require(row.scores) { withUnsafeBytes(of: value.value.bitPattern.littleEndian) { body += $0 } }
        let frame = rawFrame(version: v2, type: VoiceHelperFrameType.scores.rawValue, id: 3, body: body)
        let h = try header(frame)
        #expect(throws: VoiceHelperProtocolError.malformedPayload(.scores)) {
            _ = try VoiceHelperFrame.decodeResponse(h, Array(frame[VoiceHelperFrame.headerSize...]))
        }
    case "v1-reader":
        let type = UInt8(try #require(row.count))
        let frame = rawFrame(version: VoiceHelperFrame.version, type: type, id: 1, body: [])
        #expect(throws: VoiceHelperProtocolError.unknownType(type)) {
            _ = try VoiceHelperFrame.decodeHeader(Array(frame[0 ..< 16]), version: VoiceHelperFrame.version)
        }
        // Positive control: the same type is accepted by a version 2 reader.
        let v2Frame = rawFrame(version: v2, type: type, id: 1, body: [])
        #expect(try VoiceHelperFrame.decodeHeader(Array(v2Frame[0 ..< 16]), version: v2).type.rawValue == type)
    default:
        Issue.record("unknown case kind \(row.kind)")
    }
}

@Test("QW30 (Stage 4): a busy helper (ready, queue in use) keeps the original order and asks for no launch")
func qw30BusyKeepsOriginalOrder() {
    #expect(SharedLLMDecisionAdmission.admit(.busy) == .originalOrder(launchInBackground: false))
}

@Test("Stage 4: the shared decider uses ClefMini's prompt and λ (Spec 004)")
func stage4PromptAndLambda() throws {
    #expect(DecisionPolicy.languagePrompt == "以下是使用者正在輸入的一段文字：\n")
    #expect(DecisionPolicy.defaultLambda == 2.0)
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    #expect(DecisionSettings.source(in: defaults) == .clefMini)
}

// MARK: - Harness

private final class DLines: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.withLock { items.append(s) } }
    var all: [String] { lock.withLock { items } }
}

/// Idle timers that never fire by themselves; `fire(_:)` runs one (QW35 re-arm test).
private final class DIdle: @unchecked Sendable {
    private let lock = NSLock()
    private var works: [@Sendable () -> Void] = []
    var scheduler: SenseVoiceRecognizer.IdleScheduler {
        { [self] _, work in lock.withLock { works.append(work) }; return {} }
    }
    var count: Int { lock.withLock { works.count } }
    func fire(_ index: Int) { let w = lock.withLock { works[index] }; w() }
}

private final class DFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool
    init(_ value: Bool) { self.value = value }
    var get: Bool { lock.withLock { value } }
    func set(_ v: Bool) { lock.withLock { value = v } }
}

/// The decision relaunch clock (monotonic ns), moved by hand; request deadlines keep real time.
private final class DClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000
    var now: UInt64 { lock.withLock { value } }
    func advance(seconds: Double) { lock.withLock { value += UInt64(seconds * 1e9) } }
}

private final class DFixture: @unchecked Sendable {
    let dir: URL
    let record: URL
    let plan: URL
    let model: URL
    let logs = DLines()
    let idle = DIdle()

    static var fakeURL: URL {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("taipo-voice-helper-fake")
    }

    init(plan steps: [[[String: Any]]] = []) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-034s4-\(UUID().uuidString)")
        record = dir.appendingPathComponent("record.txt")
        plan = dir.appendingPathComponent("plan.json")
        model = dir.appendingPathComponent("model")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "model.safetensors"] {
            try Data([1]).write(to: model.appendingPathComponent(name))
        }
        try JSONSerialization.data(withJSONObject: steps).write(to: plan)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// `modelsRoot`: resolve the directory at each launch under that root (the IME's way, Stage 5 D3)
    /// instead of the fixed `model`.
    func qwen(timeout: TimeInterval = 10, warmUpTimeout: TimeInterval = Qwen3ASRRecognizer.defaultDecisionWarmUpTimeout,
              clock: DClock = DClock(), modelsRoot: URL? = nil) -> Qwen3ASRRecognizer {
        let logs = self.logs
        return Qwen3ASRRecognizer(
            modelDirectory: modelsRoot == nil ? model : nil,
            modelsRoot: modelsRoot ?? model.deletingLastPathComponent(),
            helper: VoiceHelperConfiguration(
                executableURL: Self.fakeURL, timeout: timeout,
                extraEnvironment: ["TAIPO_FAKE_HELPER_RECORD": record.path, "TAIPO_FAKE_HELPER_PLAN": plan.path,
                                   "TAIPO_FAKE_HELPER_VERSION": "2"]),
            outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
            scheduleIdle: idle.scheduler, decisionWarmUpTimeout: warmUpTimeout, decisionClock: { clock.now },
            onLog: { logs.append($0) })
    }

    var lines: [String] {
        ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    var launches: Int { lines.filter { $0.hasPrefix("launch ") }.count }
    var scoreRequests: [String] { lines.filter { $0.hasPrefix("req score ") } }
    var transcribeRequests: [String] { lines.filter { $0.hasPrefix("req transcribe ") } }
    /// Stage 5: "audio=<0|1> dir=<name>" per launch's `load`.
    var models: [String] { lines.filter { $0.hasPrefix("qwenmodel ") }.map { String($0.dropFirst("qwenmodel ".count)) } }
}

private func waitFor(_ seconds: Double, _ condition: @Sendable () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private func ms(since start: ContinuousClock.Instant) -> Double {
    let d = ContinuousClock.now - start
    return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
}

/// Two illustrative candidates: the fake scores −3 and −2, so λ = 2 picks the second (index 1).
private let pair = [
    Candidate(text: "這個好", language: .zh, edits: [], score: -9, source: .lexicon),
    Candidate(text: "這個", language: .zh, edits: [], score: -10, source: .lexicon),
]

/// 2 s of speech-like frames that the gate trims to one chunk.
private let shortSpeech: [Float] = {
    var out: [Float] = []
    for (frames, db) in [(90, -30.0), (10, -80.0)] {
        let a = Float(pow(10, db / 20))
        for i in 0 ..< frames * 320 { out.append(i % 2 == 0 ? a : -a) }
    }
    return out
}()

// MARK: - QW34 routing and admission

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SharedDecisionRoutingTests {
    @Test("QW34: absent helper: the original order at once and one background launch; starting: the original order and no second launch; ready: one score request and the scored choice")
    func qw34AbsentStartingReady() async throws {
        let f = try DFixture(plan: [[["op": "ready", "ms": 1500]]])
        let qwen = f.qwen()
        let decider = SharedHelperDecider(recognizer: qwen)
        let start = ContinuousClock.now
        let first = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(ms(since: start) < 200, "a decision never waits for the launch")
        #expect(first == Decision(index: nil, scores: nil))
        // 15 s, not 3 s: under heavy load (full suite plus builds, load1 30–379) the detached launch task
        // starts late (measured: up to 480 ms before helperLaunches is 1, and the verifier saw over 3 s);
        // the launch is never lost. waitFor returns as soon as the condition holds.
        #expect(await waitFor(15) { f.launches == 1 }, "one background launch")
        #expect(await waitFor(15) { qwen.decisionHelperState == .starting })
        let second = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(second == Decision(index: nil, scores: nil))
        #expect(await waitFor(15) { qwen.decisionHelperState == .ready })
        #expect(f.launches == 1, "no second launch while starting")
        #expect(f.scoreRequests.count == 1, "only the warm-up after the decision's launch")
        let third = try await decider.decide(context: "今天", keys: "k", candidates: pair)
        #expect(third == Decision(index: 1, scores: [-3, -2]))
        #expect(f.scoreRequests.count == 2)
        #expect(f.lines.contains("score n=2"))
        await qwen.unloadAndWait()
    }

    @Test("QW38: D1: decisions ignore the voice settings: next to a router with Breeze selected and the voice master switch off, a decision launches the Qwen helper once and scores; after the router's refresh reaps it, the next decision launches it again at once (an absent helper, not a failure)")
    func qw38DecisionsIgnoreVoiceSettings() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        let breezeStandIn = SenseVoiceRecognizer(makeBackend: { _, _, _ in throw SenseVoiceFailure.loadFailed("unused") })
        let router = VoiceRecognizerRouter(breeze: breezeStandIn, senseVoice: breezeStandIn, qwen: qwen,
                                           selectedEngine: { .breeze }, isVoiceEnabled: { false },
                                           isBreezeInstalled: { false })
        let decider = SharedHelperDecider(recognizer: qwen)
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(await waitFor(3) { f.launches == 1 && qwen.decisionHelperState == .ready })
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        // The router's mutual exclusion is unchanged (adopted reading): its refresh reaps the helper.
        await router.refresh()
        #expect(qwen.decisionHelperState == .absent)
        #expect(f.logs.all.contains { $0.contains("event=helper_exit reason=unload ") })
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 }, "no 120 s wait: a normal end is not a failure")
        await qwen.unloadAndWait()
    }

    @Test("QW34: a helper crash during a decision: the original order, no voice error, no relaunch by later decisions; a final relaunches and succeeds, then decisions score again")
    func qw34FailureNoRelaunchUntilFinal() async throws {
        // The warm-up after the decision's launch is answered; the first real decision's request is killed.
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores"], ["op": "sigkill"]]])
        let qwen = f.qwen()
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { qwen.decisionHelperState == .ready })
        let failed = try? await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(failed?.index == nil)
        #expect(f.scoreRequests.count == 2)
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        _ = try? await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(400))
        #expect(f.launches == 1, "a decision does not relaunch after a helper failure")
        #expect(!f.logs.all.contains { $0.contains("error_shown") })
        let text = try await qwen.transcribe(shortSpeech)
        #expect(text.hasPrefix("samples="))
        #expect(f.launches == 2, "the final relaunches")
        let again = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(again.index == 1)
        await qwen.unloadAndWait()
    }

    // MARK: QW35 priority

    @Test("QW35: a decision during a final in flight keeps the original order at once and sends nothing")
    func qw35DecisionYieldsToFinal() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "echo", "ms": 800]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let final = Task { try await qwen.transcribe(shortSpeech) }
        #expect(await waitFor(2) { f.transcribeRequests.count == 1 })
        #expect(qwen.decisionHelperState == .busy)
        let start = ContinuousClock.now
        let d = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(ms(since: start) < 100)
        #expect(d == Decision(index: nil, scores: nil))
        #expect(try await final.value.hasPrefix("samples="))
        #expect(f.scoreRequests.isEmpty, "the busy decision sent nothing")
        // Positive control: once idle, the same decision is scored.
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        await qwen.unloadAndWait()
    }

    @Test("QW35: a final during a decision in flight waits only for that decision and succeeds; requests never overlap")
    func qw35FinalWaitsForOneDecision() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "ms": 500]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let decision = Task { try await decider.decide(context: "", keys: "k", candidates: pair) }
        #expect(await waitFor(2) { f.scoreRequests.count == 1 })
        let start = ContinuousClock.now
        let text = try await qwen.transcribe(shortSpeech)
        let waited = ms(since: start)
        #expect(text.hasPrefix("samples="))
        #expect(waited < 1500, "one decision (500 ms) plus the final, not more")
        #expect(try await decision.value.index == 1)
        let order = f.lines.filter { $0.hasPrefix("req ") }.map { $0.split(separator: " ")[1] }
        #expect(order == ["load", "score", "transcribe"])
        #expect(!f.lines.contains("overlap"))
        await qwen.unloadAndWait()
    }

    @Test("QW35: a decision re-arms the shared 120 s idle timer (the timer armed before it no longer ends the helper; the newest one does)")
    func qw35DecisionRearmsIdle() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let armedBefore = f.idle.count
        #expect(armedBefore >= 1)
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        #expect(f.idle.count > armedBefore, "the decision armed a new idle timer")
        f.idle.fire(armedBefore - 1)
        try await Task.sleep(for: .milliseconds(100))
        #expect(qwen.decisionHelperState == .ready, "the stale timer does nothing")
        f.idle.fire(f.idle.count - 1)
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent }, "the newest timer ends the helper")
        #expect(f.logs.all.contains { $0.contains("event=helper_exit reason=idle ") })
    }
}

// MARK: - QW34 decision rule, deadline and cold start (crafted scores)

private func cand(_ text: String, edits: Int = 0) -> Candidate {
    Candidate(text: text, language: .zh, edits: Array(repeating: .substitute(at: 0, typed: "a", intended: "b"), count: edits),
              score: -9, source: .lexicon)
}

/// `score` payload bytes for this prefix and these texts (VoiceHelperFrame.encodeScore layout).
private func scorePayloadBytes(prefix: String, texts: [String]) -> Int {
    4 + ([prefix] + texts).reduce(0) { $0 + 4 + $1.utf8.count }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SharedDecisionRuleTests {
    @Test("QW34: the decision rule is ClefMini's: total = −edit penalty + λ·score with λ = 2 (crafted scores: a one-edit candidate wins only when λ·Δ > penalty)")
    func qw34LambdaAndPenaltySign() async throws {
        let p = Decoder.editPenalty
        // Δ = 0.75·p: 2·Δ > p, the edited candidate wins; Δ = 0.25·p: 2·Δ < p, the clean one wins.
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "values": [-10, -10 + 0.75 * p]],
                                     ["op": "scores", "values": [-10, -10 + 0.25 * p]]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let candidates = [cand("甲甲"), cand("乙乙", edits: 1)]
        #expect(try await decider.decide(context: "", keys: "k", candidates: candidates) == Decision(index: 1, scores: [-10, -10 + 0.75 * p]))
        #expect(try await decider.decide(context: "", keys: "k", candidates: candidates) == Decision(index: 0, scores: [-10, -10 + 0.25 * p]))
        await qwen.unloadAndWait()
    }

    @Test("QW34: equal totals go to the earlier candidate (engine order)")
    func qw34TieGoesToEngineOrder() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "values": [-5, -1, -1]]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let d = try await decider.decide(context: "", keys: "k", candidates: [cand("一"), cand("二"), cand("三")])
        #expect(d.index == 1)
        await qwen.unloadAndWait()
    }

    @Test("QW34: only the first 5 candidates are scored; one candidate sends nothing; the prefix is the prompt plus the context")
    func qw34TopFiveSingleAndPrompt() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        // The fake scores minus the scalar count, so the 1-scalar 6th and 7th candidates would win if sent.
        let seven = [cand("五五五五五"), cand("四四四四"), cand("三三三"), cand("三三三"), cand("五五五五五"), cand("一"), cand("一")]
        let d = try await decider.decide(context: "今天", keys: "k", candidates: seven)
        #expect(d == Decision(index: 2, scores: [-5, -4, -3, -3, -5]))
        #expect(f.lines.contains("score n=5"))
        let texts = seven.prefix(5).map(\.text)
        #expect(f.scoreRequests.last?.hasSuffix(" \(scorePayloadBytes(prefix: DecisionPolicy.languagePrompt + "今天", texts: texts))") == true,
                "\(f.scoreRequests)")
        // One candidate: nothing to choose, nothing sent.
        let before = f.scoreRequests.count
        #expect(try await decider.decide(context: "", keys: "k", candidates: [cand("一")]) == Decision(index: nil, scores: nil))
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.scoreRequests.count == before)
        await qwen.unloadAndWait()
    }

    @Test("QW35: a decision's request ends at the decider's deadline, not the helper's T (injected 0.3 s against T = 10 s): the helper is reaped as a timeout")
    func qw35InjectedDeadline() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "hang"]]])
        let qwen = f.qwen(timeout: 10)
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen, timeout: 0.3)
        let start = ContinuousClock.now
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await decider.decide(context: "", keys: "k", candidates: pair) }
        #expect(ms(since: start) < 5_000)
        #expect(f.logs.all.contains { $0.contains("event=helper_exit reason=timeout ") })
        #expect(qwen.decisionHelperState == .absent)
    }

    @Test("QW35: the default decision deadline is 2 s (SharedHelperDecider.requestTimeout); a hung score request fails after it")
    func qw35DefaultDeadline() async throws {
        #expect(SharedHelperDecider.requestTimeout == 2)
        let f = try DFixture(plan: [[["op": "ready"], ["op": "hang"]]])
        let qwen = f.qwen(timeout: 30)
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let start = ContinuousClock.now
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await decider.decide(context: "", keys: "k", candidates: pair) }
        let waited = ms(since: start)
        #expect(waited >= 1_900 && waited < 10_000, "\(waited) ms")
        #expect(f.logs.all.contains { $0.contains("event=helper_exit reason=timeout ") })
    }

    @Test("QW34: loadForDecision ends its own request like load(), so a final more than T later gets a full budget")
    func qw34LoadForDecisionEndsColdStart() async throws {
        let f = try DFixture()
        let qwen = f.qwen(timeout: 1)
        try await qwen.loadForDecision()
        try await Task.sleep(for: .milliseconds(1_300))
        #expect(try await qwen.transcribe(shortSpeech).hasPrefix("samples="))
        #expect(!f.logs.all.contains { $0.contains("reason=timeout") })
        await qwen.unloadAndWait()
    }
}

// MARK: - Recovery after a decision-caused failure, and the warm-up (2026-11-25)

@Suite(.serialized, .timeLimit(.minutes(1)))
struct SharedDecisionRecoveryTests {
    @Test("QW34: recovery: after a decision-caused helper failure, decisions relaunch at most once per 120 s (119 s: none; 120 s: one, even for two decisions); a failed relaunch (warm-up killed) blocks again for 120 s; previews stay blocked; the third relaunch scores")
    func decisionRelaunchOncePerInterval() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]], [["op": "ready"], ["op": "sigkill"]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try? await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        #expect(f.scoreRequests.count == 1)

        clock.advance(seconds: 119)
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1, "119 s after the failure: no relaunch")
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.previewTranscribe(shortSpeech) }
        #expect(f.launches == 1, "a preview stays blocked")

        clock.advance(seconds: 1)
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(await waitFor(3) { f.launches == 2 }, "120 s after the failure: one relaunch")
        #expect(await waitFor(3) { f.scoreRequests.count == 2 }, "the warm-up was sent (and killed)")
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 2, "two decisions, one relaunch")

        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 2, "the failed relaunch blocks again for 120 s")

        clock.advance(seconds: 1)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 3 && qwen.decisionHelperState == .ready })
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        #expect(f.scoreRequests.count == 4, "decision, warm-up, warm-up, decision")
        #expect(f.logs.all.filter { $0.contains("event=helper_exit reason=crash ") }.count == 2)
        await qwen.unloadAndWait()
    }

    @Test("QW39: D2: after a final's request crashes, decisions wait 120 s like after a decision-caused failure (119 s: none; 120 s: one); a preview stays blocked; a final relaunches")
    func qw39VoiceRequestFailure() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        let decider = SharedHelperDecider(recognizer: qwen)
        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1, "119 s after the voice failure: no relaunch")
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.previewTranscribe(shortSpeech) }
        #expect(f.launches == 1, "a preview stays blocked")
        clock.advance(seconds: 1)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 && qwen.decisionHelperState == .ready }, "120 s: one relaunch")
        #expect(f.models.last == "audio=0 dir=model", "a decision's launch")
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        await qwen.unloadAndWait()

        // A final still relaunches at once after a voice failure (Spec 033 Behavior 6).
        let g = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]]])
        let voice = g.qwen()
        try await voice.load()
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await voice.transcribe(shortSpeech) }
        #expect(try await voice.transcribe(shortSpeech).hasPrefix("samples="))
        #expect(g.launches == 2)
        await voice.unloadAndWait()
    }

    @Test("QW39: D2: a final's failed launch counts like any failure: after a decision-caused failure and then a final whose launch fails, the 120 s run from the final's failure (119 s: none; 120 s: one); the next final relaunches")
    func failedFinalLaunchAfterDecisionFailure() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]], [["op": "error", "code": 3]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try? await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        clock.advance(seconds: 100)
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        #expect(f.launches == 2, "the final tried to relaunch")
        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 2, "219 s after the decision failure but 119 s after the final's: none")
        clock.advance(seconds: 1)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 3 && qwen.decisionHelperState == .ready })
        #expect(try await qwen.transcribe(shortSpeech).hasPrefix("samples="))
        #expect(f.launches == 3, "the final uses the decision's helper")
        await qwen.unloadAndWait()
    }

    @Test("QW39: D2: a refused decision launch does not restart the 120 s (60 s: refused; 120 s: one launch, not at 180 s)")
    func refusedLaunchKeepsClock() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        let decider = SharedHelperDecider(recognizer: qwen)
        clock.advance(seconds: 60)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1)
        clock.advance(seconds: 60)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 })
        await qwen.unloadAndWait()
    }

    @Test("QW39: D2: a voice launch failure (a final's helper cannot load) also blocks decisions for 120 s only")
    func voiceLaunchFailure() async throws {
        let f = try DFixture(plan: [[["op": "error", "code": 3]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        let decider = SharedHelperDecider(recognizer: qwen)
        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1)
        clock.advance(seconds: 1)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 && qwen.decisionHelperState == .ready })
        await qwen.unloadAndWait()
    }

    @Test("QW34: warm-up: a decision's launch sends one score request after ready and before the first real decision (decisions during it keep the original order and send nothing); its result is discarded and not logged; load() sends none")
    func warmUpAfterDecisionLaunch() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "ms": 600]]])
        let qwen = f.qwen()
        let decider = SharedHelperDecider(recognizer: qwen)
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(await waitFor(3) { f.scoreRequests.count == 1 }, "the warm-up")
        #expect(qwen.decisionHelperState == .busy)
        let start = ContinuousClock.now
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(ms(since: start) < 200)
        #expect(await waitFor(3) { qwen.decisionHelperState == .ready })
        #expect(f.scoreRequests.count == 1, "the decision during the warm-up sent nothing")
        #expect(f.lines.filter { $0.hasPrefix("req ") }.map { $0.split(separator: " ")[1] } == ["load", "score"])
        let logsAfterWarmUp = f.logs.all
        #expect(logsAfterWarmUp.allSatisfy { $0.contains(" event=helper_launch ") || $0.contains(" event=load ") }, "\(logsAfterWarmUp)")
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        #expect(f.scoreRequests.count == 2)
        await qwen.unloadAndWait()

        // Control: a voice load sends no warm-up.
        let g = try DFixture()
        let voice = g.qwen()
        try await voice.load()
        try await Task.sleep(for: .milliseconds(200))
        #expect(g.scoreRequests.isEmpty)
        await voice.unloadAndWait()
    }

    @Test("QW34: warm-up: a hung warm-up ends at its own limit and reaps the helper as a decision-caused failure (no decision relaunch before 120 s)")
    func hungWarmUpIsDecisionFailure() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "hang"]]])
        let clock = DClock()
        let qwen = f.qwen(timeout: 10, warmUpTimeout: 0.3, clock: clock)
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(5) { f.logs.all.contains { $0.contains("event=helper_exit reason=timeout ") } })
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1)
        clock.advance(seconds: 120)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 })
        await qwen.unloadAndWait()
    }

    @Test("QW34: recovery: a decision's relaunch that fails at load is decision-caused too: the next decision relaunch waits another 120 s, then succeeds")
    func failedDecisionLaunchIsDecisionCaused() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]], [["op": "error", "code": 3]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try? await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(2) { qwen.decisionHelperState == .absent })
        clock.advance(seconds: 120)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 })
        #expect(await waitFor(3) { f.logs.all.contains { $0.contains("event=helper_exit reason=launch_failed ") } })
        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 2)
        clock.advance(seconds: 1)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 3 && qwen.decisionHelperState == .ready })
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        await qwen.unloadAndWait()
    }

    @Test("QW34: warm-up: none when loadForDecision finds the helper already loaded")
    func noWarmUpWhenLoaded() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        try await qwen.load()
        try await qwen.loadForDecision()
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.scoreRequests.isEmpty)
        #expect(f.launches == 1)
        await qwen.unloadAndWait()
    }

    @Test("QW34: warm-up: its default limit is 5 s, longer than the 2 s decision limit: a 2.5 s first decode is not reaped")
    func warmUpDefaultLimit() async throws {
        #expect(Qwen3ASRRecognizer.defaultDecisionWarmUpTimeout == 5)
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "ms": 2500]]])
        let qwen = f.qwen(timeout: 30)
        try await qwen.loadForDecision()
        #expect(f.scoreRequests.count == 1)
        #expect(!f.logs.all.contains { $0.contains("event=helper_exit") })
        #expect(qwen.decisionHelperState == .ready)
        await qwen.unloadAndWait()
    }

    @Test("QW35: two decisions together: only the first is sent; the second keeps the original order (the first claims the queue)")
    func twoDecisionsOneRequest() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "scores", "ms": 500]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        let first = Task { try await decider.decide(context: "", keys: "k", candidates: pair) }
        #expect(await waitFor(2) { f.scoreRequests.count == 1 })
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair) == Decision(index: nil, scores: nil))
        #expect(try await first.value.index == 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(f.scoreRequests.count == 1)
        await qwen.unloadAndWait()
    }

    @Test("QW35: a helper `error` answer to a decision keeps the helper (no exit line); the next decision is scored")
    func errorAnswerKeepsHelper() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "error", "code": 4]]])
        let qwen = f.qwen()
        try await qwen.load()
        let decider = SharedHelperDecider(recognizer: qwen)
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await decider.decide(context: "", keys: "k", candidates: pair) }
        #expect(qwen.decisionHelperState == .ready)
        #expect(!f.logs.all.contains { $0.contains("event=helper_exit") })
        #expect(try await decider.decide(context: "", keys: "k", candidates: pair).index == 1)
        #expect(f.launches == 1)
        await qwen.unloadAndWait()
    }
}

// MARK: - The built helper with the real model (gated)

private let builtProducts: URL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent(".build/xcode-qwen/Build/Products/Release")

private var realHelperReady: Bool {
    FileManager.default.isExecutableFile(atPath: builtProducts.appendingPathComponent("TaipoQwenHelper").path)
        && QwenModelFiles.missing(in: VoiceSettings.qwenModelDirectory).isEmpty
}

@Test("QW33 (built TaipoQwenHelper, real model): a score request returns one finite score per candidate, −∞ for an empty one, and ranks a natural phrase above a typo",
      .enabled(if: realHelperReady, "build Packages/TaipoQwenHelper with xcodebuild and install the Qwen3-ASR model first"),
      .timeLimit(.minutes(2)))
func builtHelperScoresText() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-034s4-real-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let contents = dir.appendingPathComponent("Taipo.app/Contents")
    try FileManager.default.createDirectory(at: contents.appendingPathComponent("Helpers"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
    let helper = contents.appendingPathComponent("Helpers/TaipoQwenHelper")
    try FileManager.default.copyItem(at: builtProducts.appendingPathComponent("TaipoQwenHelper"), to: helper)
    try FileManager.default.copyItem(
        at: builtProducts.appendingPathComponent("mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"),
        to: contents.appendingPathComponent("Resources/TaipoQwenHelper.metallib"))
    let qwen = Qwen3ASRRecognizer(helper: VoiceHelperConfiguration(executableURL: helper),
                                  scheduleIdle: { _, _ in {} })
    try await qwen.load()
    let scores = try #require(try await qwen.scoreIfReady(prefix: DecisionPolicy.languagePrompt,
                                                          texts: ["今天天氣很好", "金天天氣很好", ""], timeout: 10))
    #expect(scores.count == 3)
    #expect(scores[0].isFinite && scores[1].isFinite)
    #expect(scores[2] == -.infinity)
    #expect(scores[0] > scores[1])
    await qwen.unloadAndWait()
}

// MARK: - QW34 setting and IME routing (static)

@Test("QW38 (static): SharedHelperDecider reads no voice setting (D1): no VoiceSettings, master switch or engine in its code; its only gate is the candidate count")
func qw38DeciderReadsNoVoiceSetting() throws {
    // The behaviour test (qw38DecisionsIgnoreVoiceSettings) injects the router's settings, but a
    // decider that read the global settings would pass it on a machine whose own setting is Qwen.
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let text = try String(contentsOf: root.appendingPathComponent("Sources/TaipoVoice/SharedHelperDecider.swift"), encoding: .utf8)
    let code = text.split(separator: "\n").map { line -> Substring in
        line.range(of: "//").map { line[..<$0.lowerBound] } ?? line[...]
    }.joined(separator: "\n")
    for banned in ["VoiceSettings", "selectedEngine", "isVoiceEnabled", "isEnabled", "isAllowed", "UserDefaults"] {
        #expect(!code.contains(banned), "\(banned)")
    }
    #expect(code.contains("guard considered.count > 1 else { return Decision(index: nil, scores: nil) }"))
}

@Test("QW34: decisionModelSource round-trips; absent or unknown means ClefMini")
func qw34SourceSetting() throws {
    let (defaults, suite) = try TestDefaults.make()
    defer { TestDefaults.remove(suite) }
    #expect(DecisionSettings.source(in: defaults) == .clefMini)
    DecisionSettings.setSource(.sharedQwenHelper, in: defaults)
    #expect(defaults.string(forKey: "decisionModelSource") == "shared-qwen-helper")
    #expect(DecisionSettings.source(in: defaults) == .sharedQwenHelper)
    defaults.set("something-else", forKey: DecisionSettings.sourceKey)
    #expect(DecisionSettings.source(in: defaults) == .clefMini)
}

@Test("QW38 (static): the IME's DecisionState is only wiring: DecisionSourceSwitch with the decision settings, a SharedHelperDecider on VoiceState.qwen with no voice-settings input, and ClefMini.load for ClefMini")
func qw34IMERoutingStatic() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let code = try String(contentsOf: root.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
    let start = try #require(code.range(of: "static let sources = DecisionSourceSwitch("))
    let end = try #require(code.range(of: "static func refresh() { sources.refresh() }", range: start.upperBound ..< code.endIndex))
    let wiring = String(code[start.upperBound ..< end.lowerBound])
    #expect(wiring.contains("isEnabled: { DecisionSettings.isEnabled() },"))
    #expect(wiring.contains("source: { DecisionSettings.source() },"))
    #expect(wiring.contains("makeShared: { SharedHelperDecider(recognizer: VoiceState.qwen) },"))
    #expect(wiring.contains("loadClef: { try await ClefMini.load() },"))
    #expect(!wiring.contains("VoiceSettings"), "D1: no voice setting decides")
}

// MARK: - Spec 034 Stage 5 (Owner decisions D1–D4) with the fake helper

/// Writes a model directory of one-byte files, a `model.safetensors` of `weightBytes` bytes and,
/// when given, the 8-bit directory's manifest.
private func makeQwenModelDir(_ dir: URL, manifest: [String: Any]? = nil, weightBytes: Int = 1) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for name in ["config.json", "vocab.json", "merges.txt", "tokenizer_config.json", "tokenizer.json"] {
        try Data([1]).write(to: dir.appendingPathComponent(name))
    }
    try Data(repeating: 7, count: weightBytes).write(to: dir.appendingPathComponent("model.safetensors"))
    if let manifest {
        try JSONSerialization.data(withJSONObject: manifest).write(to: dir.appendingPathComponent(QwenModelFiles.manifestName))
    }
}

@Suite(.serialized, .timeLimit(.minutes(1)))
struct Stage5FakeHelperTests {
    @Test("QW41: the launch's load frame says whether to load the audio encoder: a decision's launch sends 0; load(), a final and a preview from an absent helper send 1")
    func qw41AudioEncoderByte() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        try await qwen.loadForDecision()
        #expect(f.models == ["audio=0 dir=model"])
        await qwen.unloadAndWait()
        try await qwen.load()
        await qwen.unloadAndWait()
        _ = try await qwen.transcribe(shortSpeech)
        await qwen.unloadAndWait()
        _ = try await qwen.previewTranscribe(shortSpeech)
        await qwen.unloadAndWait()
        #expect(f.models == ["audio=0 dir=model", "audio=1 dir=model", "audio=1 dir=model", "audio=1 dir=model"])
        #expect(f.launches == 4)
    }

    @Test("QW41: a voice request on a decision-only helper uses that helper (no relaunch); the helper loads the encoder itself")
    func qw41VoiceOnDecisionHelper() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        try await qwen.loadForDecision()
        #expect(try await qwen.transcribe(shortSpeech).hasPrefix("samples="))
        #expect(f.launches == 1)
        #expect(f.models == ["audio=0 dir=model"])
        await qwen.unloadAndWait()
    }

    @Test("QW40: the model directory is chosen at each launch: the 4-bit one; then the 8-bit one once it passes the file check; then the 4-bit one again when its manifest no longer matches")
    func qw40DirectoryPerLaunch() async throws {
        let f = try DFixture()
        let root = f.dir.appendingPathComponent("models")
        let fourBit = root.appendingPathComponent("mlx-community-Qwen3-ASR-0.6B-4bit")
        let audio8 = root.appendingPathComponent(QwenModelFiles.audio8DirectoryName)
        try makeQwenModelDir(fourBit)
        let qwen = f.qwen(modelsRoot: root)
        try await qwen.load()
        await qwen.unloadAndWait()
        try makeQwenModelDir(audio8, manifest: ["variant": QwenModelFiles.audio8Variant, "model_bytes": 3], weightBytes: 3)
        try await qwen.loadForDecision()
        await qwen.unloadAndWait()
        try makeQwenModelDir(audio8, manifest: ["variant": QwenModelFiles.audio8Variant, "model_bytes": 4], weightBytes: 3)
        _ = try await qwen.transcribe(shortSpeech)
        await qwen.unloadAndWait()
        #expect(f.models == ["audio=1 dir=mlx-community-Qwen3-ASR-0.6B-4bit",
                             "audio=0 dir=\(QwenModelFiles.audio8DirectoryName)",
                             "audio=1 dir=mlx-community-Qwen3-ASR-0.6B-4bit"])
    }

    @Test("QW39: D2 with D1: after a helper failure, the router's reap before another engine's dictation (unloadAndWait with no helper) does not restart the decision clock: 1 s later no launch; at 120 s one launch. Positive control: a live helper's normal end still clears it (an immediate relaunch)")
    func qw39RouterReapKeepsClock() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        let standIn = SenseVoiceRecognizer(makeBackend: { _, _, _ in throw SenseVoiceFailure.loadFailed("unused") })
        let router = VoiceRecognizerRouter(breeze: standIn, senseVoice: standIn, qwen: qwen,
                                           selectedEngine: { .breeze }, isVoiceEnabled: { true },
                                           isBreezeInstalled: { false })
        try await qwen.load()
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        let decider = SharedHelperDecider(recognizer: qwen)
        clock.advance(seconds: 1)
        await router.refresh()  // what the router does before every Breeze final
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        try await Task.sleep(for: .milliseconds(300))
        #expect(f.launches == 1, "the reap of an absent helper is not a normal end")
        clock.advance(seconds: 119)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 2 && qwen.decisionHelperState == .ready })
        // Positive control: the live helper ends normally; the next decision relaunches at once.
        await router.refresh()
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(3) { f.launches == 3 })
        await qwen.unloadAndWait()
    }

    @Test("QW39: D2: a successful load and a live helper's normal end clear the 120 s clock: after a final's crash, the next final relaunches and succeeds, the helper ends normally, and 10 s after the crash a decision launches at once")
    func qw39SuccessClearsClock() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "sigkill"]]])
        let clock = DClock()
        let qwen = f.qwen(clock: clock)
        try await qwen.load()
        await #expect(throws: Qwen3ASRFailure.self) { _ = try await qwen.transcribe(shortSpeech) }
        clock.advance(seconds: 5)
        #expect(try await qwen.transcribe(shortSpeech).hasPrefix("samples="), "a final relaunches and succeeds")
        #expect(f.launches == 2)
        await qwen.unloadAndWait()
        clock.advance(seconds: 5)
        let decider = SharedHelperDecider(recognizer: qwen)
        _ = try await decider.decide(context: "", keys: "k", candidates: pair)
        #expect(await waitFor(10) { f.launches == 3 }, "no 120 s wait after a successful load and a normal end")
        await qwen.unloadAndWait()
    }

    @Test("QW35: a request is counted as finished before its caller resumes: sampled on the queue just before each of 20 finals and 20 scores resumes its caller, the helper is ready (never busy) for a decision; positive control: busy while a final is in flight")
    func qw35ReadyRightAfterRequest() async throws {
        let f = try DFixture(plan: [[["op": "ready"], ["op": "text", "text": "x", "ms": 300]]])
        let qwen = f.qwen()
        try await qwen.load()
        let inFlight = Task { try await qwen.transcribe(shortSpeech) }
        #expect(await waitFor(10) { qwen.decisionHelperState == .busy }, "positive control: a final in flight is busy")
        _ = try await inFlight.value
        final class Weak: @unchecked Sendable { weak var qwen: Qwen3ASRRecognizer? }
        let ref = Weak()
        ref.qwen = qwen
        let seen = DLines()
        // Deterministic: the probe runs on the queue after the request is counted as finished and before
        // `continuation.resume`, so a decrement made after the resume is always seen as busy.
        qwen.beforeCallerResumes = { seen.append("\(ref.qwen?.decisionHelperState ?? .absent)") }
        for _ in 0 ..< 20 {
            _ = try await qwen.transcribe(shortSpeech)
            _ = try await qwen.scoreIfReady(prefix: "", texts: ["a", "b"], timeout: 2)
        }
        qwen.beforeCallerResumes = nil
        #expect(seen.all.count >= 40)
        #expect(seen.all.allSatisfy { $0 == "ready" }, "\(Dictionary(grouping: seen.all, by: { $0 }).mapValues(\.count))")
        await qwen.unloadAndWait()
    }

    @Test("QW35 (R2): scoreIfReady never launches: when the helper ends between admission and the queue (unload() just before), it returns nil and nothing is launched or sent (10 rounds)")
    func r2ScoreNeverLaunches() async throws {
        let f = try DFixture()
        let qwen = f.qwen()
        for round in 1 ... 10 {
            try await qwen.load()
            #expect(f.launches == round)
            qwen.unload()
            let scores = try await qwen.scoreIfReady(prefix: "", texts: ["a", "b"], timeout: 2)
            #expect(scores == nil)
            await qwen.unloadAndWait()
            #expect(f.launches == round, "no launch from a score request")
        }
        #expect(f.scoreRequests.isEmpty)
        // Positive control: a ready helper is scored.
        try await qwen.load()
        #expect(try await qwen.scoreIfReady(prefix: "", texts: ["a", "bb"], timeout: 2) == [-1, -2])
        await qwen.unloadAndWait()
    }

    @Test("QW33 (B2): a protocol version 1 helper (SenseVoice) refuses a decision before sending: 此引擎不支援選字, no score frame, the helper stays ready and still transcribes")
    func b2VersionOneRefusesScores() async throws {
        let f = try DFixture()
        let library = f.dir.appendingPathComponent("libsherpa-onnx-c-api.dylib")
        let model = f.dir.appendingPathComponent("model.int8.onnx")
        let tokens = f.dir.appendingPathComponent("tokens.txt")
        for url in [library, model, tokens] { try Data([1]).write(to: url) }
        let configuration = VoiceHelperConfiguration(
            executableURL: DFixture.fakeURL, timeout: 10,
            extraEnvironment: ["TAIPO_FAKE_HELPER_RECORD": f.record.path, "TAIPO_FAKE_HELPER_PLAN": f.plan.path])
        let sv = SenseVoiceRecognizer(libraryURL: library, modelURL: model, tokensURL: tokens,
                                      outputScriptProvider: { .simplifiedCN }, converterProvider: { .empty },
                                      makeBackend: SenseVoiceRecognizer.helperBackendFactory(configuration),
                                      scheduleIdle: { _, _ in {} })
        try await sv.load()
        await #expect(throws: SenseVoiceFailure.transcriptionFailed("此引擎不支援選字")) {
            _ = try await sv.scoreIfReady(prefix: "", texts: ["a", "b"], timeout: 2)
        }
        #expect(f.scoreRequests.isEmpty && !f.lines.contains { $0.hasPrefix("req score") })
        #expect(sv.decisionHelperState == .ready)
        #expect(try await sv.transcribe(shortSpeech).hasPrefix("samples="))
        #expect(f.launches == 1)
        await sv.unloadAndWait()
    }
}

// MARK: - QW38 DecisionSourceSwitch (S2, S4)

private struct NamedDecider: CandidateDecider {
    let name: String
    func choose(context: String, keys: String, candidates: [Candidate]) async throws -> Int? { nil }
    func decide(context: String, keys: String, candidates: [Candidate]) async throws -> Decision {
        Decision(index: nil, scores: nil)
    }
}

/// Holds a ClefMini load until `open()`.
private final class LoadGate: @unchecked Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    init() { (stream, continuation) = AsyncStream<Void>.makeStream() }
    func wait() async { for await _ in stream { return } }
    func open() { continuation.yield() }
}

@MainActor
private final class SwitchRig {
    var enabled = true
    var source: DecisionSource = .sharedQwenHelper
    var sharedMade = 0
    var clefLoads = 0
    var logs: [String] = []
    let gate = LoadGate()
    var gated = false
    private(set) var sources: DecisionSourceSwitch!

    init() {
        sources = DecisionSourceSwitch(
            isEnabled: { [unowned self] in enabled },
            source: { [unowned self] in source },
            makeShared: { [unowned self] in sharedMade += 1; return NamedDecider(name: "shared") },
            loadClef: { @MainActor [unowned self] in
                clefLoads += 1
                if gated { await gate.wait() }
                return NamedDecider(name: "clef")
            },
            onLog: { [unowned self] in logs.append($0) })
    }

    /// Strong references keep each coordinator alive, so `===` never compares a reused address.
    var coordinator: DecisionCoordinator? { sources.coordinator }
}

@Suite(.serialized)
@MainActor
struct DecisionSourceSwitchTests {
    @Test("QW38 (S2): a change of source drops the old coordinator and builds the new one; the same source keeps it (positive control); the switch off changes nothing")
    func s2SourceChange() async throws {
        let rig = SwitchRig()
        rig.sources.refresh()
        let shared = try #require(rig.coordinator)
        rig.sources.refresh()
        #expect(rig.coordinator === shared && rig.sharedMade == 1, "same source: same coordinator")
        rig.source = .clefMini
        rig.sources.refresh()
        #expect(rig.coordinator == nil, "the shared coordinator is dropped at once")
        await rig.sources.loadTask?.value
        let clef = try #require(rig.coordinator)
        #expect(clef !== shared && rig.clefLoads == 1)
        rig.source = .sharedQwenHelper
        rig.sources.refresh()
        let sharedAgain = try #require(rig.coordinator)
        #expect(sharedAgain !== clef && sharedAgain !== shared && rig.sharedMade == 2)
        #expect(rig.clefLoads == 1, "the shared source never loads ClefMini")
        rig.enabled = false
        rig.source = .clefMini
        rig.sources.refresh()
        #expect(rig.coordinator === sharedAgain && rig.clefLoads == 1, "switch off: nothing changes")
    }

    @Test("QW38 (S4): a ClefMini load that ends after the source changed is not used: the source is read again when it ends (switch off meanwhile: no coordinator; shared meanwhile: the shared one)")
    func s4SourceReadAfterLoad() async throws {
        let rig = SwitchRig()
        rig.gated = true
        rig.source = .clefMini
        rig.sources.refresh()
        try await Task.sleep(for: .milliseconds(50))
        #expect(rig.clefLoads == 1 && rig.sources.coordinator == nil)
        rig.source = .sharedQwenHelper
        rig.enabled = false
        rig.gate.open()
        await rig.sources.loadTask?.value
        #expect(rig.sources.coordinator == nil, "the finished ClefMini is dropped")
        #expect(rig.sharedMade == 0)

        let again = SwitchRig()
        again.gated = true
        again.source = .clefMini
        again.sources.refresh()
        try await Task.sleep(for: .milliseconds(50))
        again.source = .sharedQwenHelper
        again.sources.refresh()
        #expect(again.sources.coordinator == nil && again.sharedMade == 0, "waits for the running load")
        again.gate.open()
        await again.sources.loadTask?.value
        #expect(again.sources.coordinator != nil && again.sharedMade == 1, "the change is applied when the load ends")

        // Positive control: an unchanged source uses the loaded ClefMini.
        let same = SwitchRig()
        same.source = .clefMini
        same.sources.refresh()
        await same.sources.loadTask?.value
        #expect(same.sources.coordinator != nil && same.sharedMade == 0 && same.clefLoads == 1)
    }
}
