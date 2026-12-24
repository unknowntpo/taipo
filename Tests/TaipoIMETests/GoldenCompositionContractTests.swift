import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

// Item #232 Phase 0: the Swift runner of the cross-platform golden contract
// (`contracts/composition-golden/*.json`, schema in that directory's README.md).
// The Rust runner (`linux/rust/taipo-core/tests/golden_contracts.rs`) reads the same files.
//
// The session is built like `TaipoIMEApp/main.swift` (`TaipoInputController.router`) with the
// model present: whole-sentence Key2Text on, Mac physical-keyboard priors on, review stage off.
// The model is the deterministic mock in `contracts/composition-golden/mock/`; glue mirrors
// `TaipoSim.Drive`: `flush` = the 150 ms pause (`deepen()` + Beam=4 `insertGenerated`), and
// every key first runs `Key2TextPolicy.finishBeforeCommit` (Greedy commit wait from `sync`).
//
// Set TAIPO_GOLDEN_TRACE=<file> to append one JSON line per step (differential miner input).

private let goldenRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let goldenContractsDir = goldenRepoRoot.appendingPathComponent("contracts/composition-golden")

/// Files in the contract directory that are not active cases.
private let goldenSkippedFiles: Set<String> = ["pending_divergences.json"]

struct GoldenMock {
    let beam: [String: [String]]
    let sync: [String: String]
    let lexicon: Lexicon

    static func load(_ name: String) throws -> GoldenMock {
        let url = goldenContractsDir.appendingPathComponent("mock/\(name).json")
        let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-golden-lex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let zh = dir.appendingPathComponent("zh.tsv"), en = dir.appendingPathComponent("en.tsv")
        try Data((obj["lexicon_zh"] as! String).utf8).write(to: zh)
        try Data((obj["lexicon_en"] as? String ?? "").utf8).write(to: en)
        return GoldenMock(beam: obj["beam"] as? [String: [String]] ?? [:],
                          sync: obj["sync"] as? [String: String] ?? [:],
                          lexicon: try Lexicon(zhURL: zh, enURL: en))
    }
}

private final class GoldenFlags {
    var secure = false
}

/// One case run against a real `CompositionSession`.
final class GoldenSwiftDriver {
    let session: CompositionSession
    let decoder: Decoder
    let mock: GoldenMock
    private let dir: URL
    private let flags = GoldenFlags()
    private(set) var commits: [String] = []
    private(set) var lastHandled: Bool?

    init(config: [String: Any], mock: GoldenMock) throws {
        for key in config.keys where !["learning", "vim_mode"].contains(key) {
            throw GoldenError.bad("unknown config key \(key)")
        }
        let learning = config["learning"] as? Bool ?? true
        let vim = config["vim_mode"] as? Bool ?? false
        self.mock = mock
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-golden-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        decoder = try Decoder(lexicon: mock.lexicon, userDictionaryURL: dir.appendingPathComponent("user.json"))
        let flags = self.flags
        session = CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: { flags.secure },
                                     twoStageEnterReview: { false }, vimEditNavigation: { vim },
                                     keepPunctuationInComposition: { true },
                                     preferMacPhysicalKeyboardPriors: { true })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }

    static func key(_ name: String) throws -> Key {
        switch name {
        case "Enter": return .enter
        case "Esc": return .escape
        case "Backspace": return .backspace
        case "Up": return .up
        case "Down": return .down
        case "Left": return .left
        case "Right": return .right
        case "Tab": return .tab
        case "Space": return .space
        case "=": return .equals
        default:
            guard name.count == 1 else { throw GoldenError.bad("unknown key \(name)") }
            return name == " " ? .space : Key.typed(name)
        }
    }

    func press(_ key: Key) {
        _ = Key2TextPolicy.finishBeforeCommit(for: key, session: session, cancelPause: {}) { keys, _ in
            let texts: [String]
            if key == .tab {
                texts = self.mock.beam[keys] ?? []
            } else {
                texts = self.mock.sync[keys].map { [$0] } ?? []
            }
            return .success(Key2TextResult(candidates: texts.map { Key2TextCandidate(text: $0, score: 0) },
                                           helperMs: 0, roundTripMs: 0))
        }
        let response = session.handle(key)
        if let text = response.commit, !text.isEmpty { commits.append(text) }
        lastHandled = response.consumed
    }

    /// The 150 ms pause in `TaipoIMEApp.schedulePause`.
    func flush() {
        _ = session.deepen()
        guard !session.hasGeneratedForCurrentBuffer, Key2TextPolicy.shouldConvert(session) else { return }
        let keys = session.key2TextInput
        _ = session.insertGenerated(mock.beam[keys] ?? [], ifBuffer: keys)
    }

    func seed(keys: String, text: String) throws {
        // A seed is an established memory: pick it until the decoder promotes it.
        for _ in 0..<3 where decoder.learnedMatch(for: keys)?.text != text {
            _ = try decoder.learn(input: keys, chosen: text)
        }
        guard decoder.learnedMatch(for: keys)?.text == text else { throw GoldenError.bad("seed \(keys) rejected") }
    }

    func run(step: [String: Any]) throws -> [String: Any]? {
        guard step.count == 1, let (op, arg) = step.first else { throw GoldenError.bad("step \(step)") }
        switch op {
        case "type":
            for ch in arg as! String { press(ch == " " ? .space : Key.typed(String(ch))) }
        case "key": press(try Self.key(arg as! String))
        case "flush": flush()
        case "select":
            let n = arg as! Int
            if let text = session.selectInCandidateWindow(n - 1), !text.isEmpty { commits.append(text) }
        case "secure": flags.secure = arg as! Bool
        case "seed":
            let s = arg as! [String: String]
            try seed(keys: s["keys"]!, text: s["text"]!)
        case "expect": return arg as? [String: Any]
        default: throw GoldenError.bad("unknown step \(op)")
        }
        return nil
    }

    private var isComposing: Bool { !session.buffer.isEmpty || session.isRetyping }

    /// Language-neutral observable state (same field names as the Rust runner's `observe`).
    func observe() -> [String: Any] {
        let composing = isComposing
        var focus: Any = NSNull()
        if composing, !session.isRetyping, let c = session.segmentCursor, session.segmentTexts.indices.contains(c) {
            focus = session.segmentTexts[c]
        }
        return [
            "preedit": composing ? session.markedText : "",
            "committed": commits,
            "candidates": composing ? session.currentDisplayCandidates : [String](),
            "candidate_window_visible": session.showsCandidateWindow,
            "focus_text": focus,
            "user_dict_entries": decoder.listPersonalEntries().count,
            // Trace only: a repeated write to an existing entry raises its count, not the entry number.
            "user_dict_uses": decoder.listPersonalEntries().reduce(0) { $0 + $1.count },
            "handled": lastHandled.map { $0 as Any } ?? NSNull(),
        ]
    }

    /// Every personal-dictionary entry as `[keys, text]`, sorted.
    func userDictRows() -> [[String]] {
        decoder.listPersonalEntries().map { [$0.keys, $0.text] }.sorted { $0.lexicographicallyPrecedes($1) }
    }

    func learned(_ keys: String) -> String? { decoder.learnedMatch(for: keys)?.text }
}

enum GoldenError: Error, CustomStringConvertible {
    case bad(String)
    var description: String { if case let .bad(s) = self { return s }; return "" }
}

/// Checks one `expect` object; returns failure messages.
func goldenCheck(_ expect: [String: Any], _ d: GoldenSwiftDriver) -> [String] {
    let st = d.observe()
    var fails: [String] = []
    func eq(_ a: Any?, _ b: Any?) -> Bool {
        if a is NSNull || a == nil { return b is NSNull || b == nil }
        return (a as AnyObject).isEqual(b)
    }
    let cands = st["candidates"] as! [String]
    for (k, v) in expect {
        switch k {
        case "preedit", "committed", "candidate_window_visible", "focus_text", "user_dict_entries", "handled":
            if !eq(st[k], v) { fails.append("\(k): expected \(v), got \(st[k] ?? "nil")") }
        case "user_dict_rows":
            let rows = d.userDictRows()
            if rows != v as? [[String]] { fails.append("user_dict_rows: expected \(v), got \(rows)") }
        case "candidates_contain":
            for t in v as! [String] where !cands.contains(t) { fails.append("candidates lack \(t): \(cands)") }
        case "candidates_not_contain":
            for t in v as! [String] where cands.contains(t) { fails.append("candidates contain \(t): \(cands)") }
        case "candidates_prefix":
            let want = v as! [String]
            if Array(cands.prefix(want.count)) != want { fails.append("candidates prefix \(want), got \(cands)") }
        case "candidates_first":
            if cands.first != v as? String { fails.append("candidates_first \(v), got \(cands.first ?? "∅")") }
        case "learned":
            for (keys, text) in v as! [String: Any] {
                let got = d.learned(keys)
                if !eq(got.map { $0 as Any } ?? NSNull(), text) { fails.append("learned[\(keys)]: expected \(text), got \(got ?? "null")") }
            }
        default: fails.append("unknown expectation \(k)")
        }
    }
    return fails
}

struct GoldenCase {
    let file: String
    let id: String
    let obj: [String: Any]
}

func goldenCases() throws -> [GoldenCase] {
    let files = try FileManager.default.contentsOfDirectory(atPath: goldenContractsDir.path)
        .filter { $0.hasSuffix(".json") && !goldenSkippedFiles.contains($0) }.sorted()
    var out: [GoldenCase] = []
    for f in files {
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: goldenContractsDir.appendingPathComponent(f))) as! [String: Any]
        for c in root["cases"] as! [[String: Any]] {
            out.append(GoldenCase(file: f, id: c["id"] as! String, obj: c))
        }
    }
    return out
}

private let caseKeys: Set<String> = ["id", "group", "description", "force", "control", "source", "config", "mock_model", "steps", "expect"]

/// Runs one case. `trace` receives (step index, step, observed state) after every step.
func goldenRun(_ c: GoldenCase, mocks: inout [String: GoldenMock],
               trace: ((Int, [String: Any], [String: Any]) -> Void)? = nil) throws -> [String] {
    for k in c.obj.keys where !caseKeys.contains(k) { throw GoldenError.bad("\(c.id): unknown case key \(k)") }
    let mockName = c.obj["mock_model"] as? String ?? "default"
    if mocks[mockName] == nil { mocks[mockName] = try GoldenMock.load(mockName) }
    let d = try GoldenSwiftDriver(config: c.obj["config"] as? [String: Any] ?? [:], mock: mocks[mockName]!)
    defer { d.cleanUp() }
    var fails: [String] = []
    let steps = (c.obj["steps"] as! [[String: Any]]) + [["expect": c.obj["expect"] as? [String: Any] ?? [:]]]
    for (i, step) in steps.enumerated() {
        if let exp = try d.run(step: step) {
            fails += goldenCheck(exp, d).map { "\(c.id) step \(i): \($0)" }
        }
        trace?(i, step, d.observe())
    }
    return fails
}

@Suite("Item #232 golden composition contract (Swift runner)", .serialized)
struct GoldenCompositionContractTests {
    @Test("GC-SWIFT: every active golden case passes on CompositionSession")
    func allCasesPass() throws {
        let cases = try goldenCases()
        #expect(cases.count >= 35, "only \(cases.count) golden cases")
        #expect(Set(cases.map(\.id)).count == cases.count, "duplicate case id")
        var mocks: [String: GoldenMock] = [:]
        var failures: [String] = []
        for c in cases { failures += try goldenRun(c, mocks: &mocks) }
        #expect(failures.isEmpty, "\(failures.count) failures:\n\(failures.joined(separator: "\n"))")
    }

    @Test("GC-SWIFT-PENDING: the recorded Swift output of the Spec 036 Behavior 17 differences (PD-33 to PD-36) is what the session does")
    func recordedDifferencesHold() throws {
        let file = "pending_divergences.json"
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: goldenContractsDir.appendingPathComponent(file))) as! [String: Any]
        let recorded = (root["divergences"] as! [[String: Any]]).filter { $0["mock_model"] as? String == "keep-after-pick" }
        #expect(recorded.compactMap { $0["id"] as? String } == ["PD-33", "PD-34", "PD-35", "PD-36"])
        var mocks: [String: GoldenMock] = [:]
        var failures: [String] = []
        for pd in recorded {
            let id = pd["id"] as! String
            let obj: [String: Any] = ["id": id, "mock_model": "keep-after-pick", "steps": pd["steps"]!, "expect": pd["swift_v0.1.3"]!]
            failures += try goldenRun(GoldenCase(file: file, id: id, obj: obj), mocks: &mocks)
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }

    /// Differential miner input: TAIPO_GOLDEN_MINE=<corpus.json> TAIPO_GOLDEN_TRACE=<out.jsonl>.
    /// The corpus has the case schema; every step's observed state is written, no expectation checked.
    @Test("GC-SWIFT-MINE: trace a miner corpus when TAIPO_GOLDEN_MINE is set")
    func mineCorpus() throws {
        let env = ProcessInfo.processInfo.environment
        guard let corpus = env["TAIPO_GOLDEN_MINE"], let out = env["TAIPO_GOLDEN_TRACE"] else { return }
        let root = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: corpus))) as! [String: Any]
        var mocks: [String: GoldenMock] = [:]
        var lines: [String] = []
        for c in root["cases"] as! [[String: Any]] {
            var obj = c
            obj["expect"] = [:] as [String: Any]
            let gc = GoldenCase(file: corpus, id: c["id"] as! String, obj: obj)
            _ = try goldenRun(gc, mocks: &mocks) { i, _, st in
                let row: [String: Any] = ["id": gc.id, "step": i, "state": st]
                let data = try! JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
                lines.append(String(decoding: data, as: UTF8.self))
            }
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: out))
    }
}
