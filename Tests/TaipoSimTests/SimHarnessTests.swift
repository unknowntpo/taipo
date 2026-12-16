// Spec 055: the `taipo sim` / `taipo trace` harness with a mock Key2Text (no CoreML weights needed in CI).
import Foundation
import Testing
import TaipoCore
import TaipoIME
@testable import TaipoSim

let simLexicon = Result { try Lexicon.bundled() }

/// Mock model: fixed answers per keys, and a log of every (keys, beam) call.
final class MockModel {
    var calls: [(String, Int)] = []
    let answers: [String: [String]]
    init(_ answers: [String: [String]]) { self.answers = answers }
    lazy var key2text = SimKey2Text { [unowned self] keys, beam in
        self.calls.append((keys, beam))
        return Array((self.answers[keys] ?? []).prefix(beam))
    }
}

func runner(_ mock: MockModel?, _ edit: (inout SimConfig) -> Void = { _ in }) throws -> SimRunner {
    var config = SimConfig()
    edit(&config)
    return SimRunner(lexicon: try simLexicon.get(), model: mock?.key2text, config: config)
}

let rexBeams = ["趕快來", "出來", "回來", "起來"]
let jo3Beams = ["尾", "唯", "偉", "我"]

@Suite struct SimHarnessTests {
    @Test("SM1: the shipped regression suite and the TSV format parse; every action and seed is accepted")
    func sm1ParseSuite() throws {
        let url = try #require(Bundle.module.url(forResource: "Cases/macos-threads-regression", withExtension: "json"))
        let cases = try SimCaseFile.load(url)
        #expect(cases.count >= 30)
        #expect(Set(cases.map(\.id)).count == cases.count)
        #expect(cases.contains { !($0.seedLearned ?? []).isEmpty })
        let r = try runner(nil)
        for c in cases { _ = try r.run(c) }

        let tsv = try SimCaseFile.parseTSV("# comment\nhi\thi\thi\n\notp\t482910\t482910\tfast-enter\n")
        #expect(tsv.map(\.id) == ["hi", "otp"])
        #expect(tsv[1].mode == .fastEnter && tsv[1].expectCommit == "482910")
        #expect(throws: SimCaseFileError.self) { try SimCaseFile.parseTSV("only\ttwo\n") }
        let json = try SimCaseFile.parseJSON(Data(#"[{"id":"a","keys":"jo3","expectTabContains":"偉"}]"#.utf8))
        #expect(json[0].expectTabContains == ["偉"])
    }

    @Test("SM2: pause runs Beam=4 and the Mac priors keep rex verbatim at #1; the guard is reported")
    func sm2MacPriorsAndPause() throws {
        let mock = MockModel(["rex": rexBeams])
        let result = try runner(mock).run(SimCase(id: "rex", keys: "rex", expectCommit: "rex"))
        #expect(result.passed, "\(result.failures)")
        #expect(result.commit == "rex")
        #expect(result.downCandidates.first?.text == "rex")
        #expect(result.guards.contains("withMacPhysicalKeyboardPriors"))
        #expect(mock.calls.contains { $0 == ("rex", 4) })
    }

    @Test("SM3: protected digits skip Key2Text, commit verbatim, and report PureDigitVerbatimGuard")
    func sm3PureDigits() throws {
        let mock = MockModel(["482910": ["四八二九一零"]])
        for mode in SimMode.allCases {
            let result = try runner(mock) { $0.mode = mode }.run(SimCase(id: "otp", keys: "482910", expectCommit: "482910"))
            #expect(result.passed, "\(result.failures)")
            #expect(result.guards.contains("PureDigitVerbatimGuard"))
        }
        #expect(mock.calls.isEmpty)
    }

    @Test("SM4: fast-enter commits through the Greedy commit wait (beam 1); pause asks for Beam=4")
    func sm4FastEnterGreedy() throws {
        let fast = MockModel(["su3cl3": ["你好", "妳好"]])
        let result = try runner(fast) { $0.mode = .fastEnter }.run(SimCase(id: "nihao", keys: "su3cl3", expectCommit: "你好"))
        #expect(result.passed, "\(result.failures)")
        // The Tab probe asks for Beam=4 (as the app does); the commit itself used beam 1.
        #expect(result.key2text.contains { $0.hasPrefix("Key2Text B1 commit-wait") })
        #expect(fast.calls.contains { $0 == ("su3cl3", 1) })

        let paused = MockModel(["su3cl3": ["你好", "妳好"]])
        let p = try runner(paused).run(SimCase(id: "nihao", keys: "su3cl3"))
        #expect(p.key2text.contains { $0.hasPrefix("Key2Text B4 pause") })
        #expect(!paused.calls.contains { $0.1 == 1 })
    }

    @Test("SM5: seeded dirty memory wins at #1, the literal stays reachable, and unrelated keys are unaffected")
    func sm5DirtyMemory() throws {
        let mock = MockModel(["npm": ["生育", "身宇"], "hi": ["hi"]])
        let seeds = [SimSeed(keys: "npm", text: "生育")]
        let r = try runner(mock) { $0.seeds = seeds }
        let npm = try r.run(SimCase(id: "npm", keys: "npm", expectCommit: "生育", expectCandidateContains: ["npm"]))
        #expect(npm.passed, "\(npm.failures)")
        #expect(npm.downCandidates.first?.source == "learned")
        let hi = try r.run(SimCase(id: "hi", keys: "hi", expectCommit: "hi"))
        #expect(hi.passed, "\(hi.failures)")
        #expect(throws: SimError.self) {
            try runner(mock).run(SimCase(id: "x", keys: "jo3", seedLearned: [SimSeed(keys: "jo3", text: "煒")]))
        }
        let manual = try runner(mock).run(SimCase(id: "m", keys: "jo3", seedLearned: [SimSeed(keys: "jo3", text: "煒", manual: true)],
                                                  expectCommit: "煒"))
        #expect(manual.passed, "\(manual.failures)")
    }

    @Test("SM6: --user-dict is copied; learning during the run never writes to the given file")
    func sm6UserDictionaryIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-sim-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("seed.json")
        _ = try Decoder(lexicon: try simLexicon.get(), userDictionaryURL: url).learn(input: "su3cl3", chosen: "妳好")
        let before = try Data(contentsOf: url)
        let mock = MockModel(["su3cl3": ["你好"], "rex": rexBeams])
        let r = try runner(mock) { $0.userDictionary = url; $0.learning = true }
        let result = try r.run(SimCase(id: "nihao", keys: "su3cl3", actions: ["pause", "down", "down", "enter"]))
        _ = try r.run(SimCase(id: "rex", keys: "rex", actions: ["pause", "select:4"]))
        #expect(result.downCandidates.first?.text == "妳好")
        #expect(try Data(contentsOf: url) == before)
    }

    @Test("SM7: a wrong expectation fails with an expected/got diff, guards and top candidates")
    func sm7FailureReport() throws {
        let mock = MockModel(["jo3": jo3Beams])
        let result = try runner(mock).run(SimCase(id: "jo3", keys: "jo3", expectCommit: "我", expectFirstPageNotContains: ["jo3"]))
        #expect(!result.passed)
        #expect(result.failures == ["commit: expected \"我\", got \"尾\""])
        let summary = SimSummary(results: [result], errors: [], modelCalls: 1, loadMs: 0, runMs: 1, header: [:])
        let table = SimReport.render([result], summary: summary, format: .table)
        #expect(table.contains("FAIL  jo3"))
        #expect(table.contains("guards: withZhuyinLiteral, Key2Text"))
        #expect(table.contains("FAIL: 0/1 passed, 1 failed"))
        let json = SimReport.render([result], summary: summary, format: .json)
        #expect(json.contains("\"failed\" : 1"))
        #expect(SimReport.render([result], summary: summary, format: .md).contains("| FAIL | jo3 |"))
    }

    @Test("SM8: Tab focuses a segment and lists its choices; trace shows every stage")
    func sm8TabAndTrace() throws {
        let mock = MockModel(["jo3": jo3Beams])
        let result = try runner(mock).run(SimCase(id: "jo3", keys: "jo3", expectCandidateContains: ["煒"], expectTabContains: ["偉"]))
        #expect(result.passed, "\(result.failures)")
        #expect(result.tabCursor == 0)
        let trace = SimReport.trace(result, b1: ["尾"], b4: jo3Beams, header: ["model": "mock"])
        for stage in ["1. rule engine:", "2. Key2Text B1: 尾", "3. ↓ candidates: 1.尾", "Tab: segments", "4. guards:", "5. commit: 尾"] {
            #expect(trace.contains(stage), "\(stage)")
        }
    }

    @Test("SM11: guards are reported only for the final buffer, not for a prefix such as re of rel")
    func sm11GuardsForFinalBufferOnly() throws {
        let re = try runner(nil).run(SimCase(id: "re", keys: "re"))
        #expect(re.guards.contains("withMacPhysicalKeyboardPriors"))
        let rel = try runner(nil).run(SimCase(id: "rel", keys: "rel"))
        #expect(!rel.guards.contains("withMacPhysicalKeyboardPriors"), "\(rel.guards)")
        // Still composing (no Enter): the last typed key's guards count.
        let pending = try runner(nil).run(SimCase(id: "re-pending", keys: "re", actions: []))
        #expect(pending.pending == "re")
        #expect(pending.guards.contains("withMacPhysicalKeyboardPriors"))
    }

    @Test("SM12: expectTop4Contains is rank-bounded; fast-enter reports Key2Text when the Greedy answer changes the list")
    func sm12Top4AndFastEnterKey2Text() throws {
        let mock = MockModel(["npm": ["生育", "身宇", "身語", "身于"], "jo3": ["偉"]])
        let npm = try runner(mock).run(SimCase(id: "npm", keys: "npm", expectTop4Contains: ["npm"]))
        #expect(npm.passed, "\(npm.failures) \(npm.downCandidates.prefix(5))")
        let late = SimRunner.check(SimCase(id: "x", keys: "x", expectTop4Contains: ["e"]), SimResult(
            id: "x", keys: "x", profile: .mac, mode: .pause, actions: [], commit: "", pending: nil, ruleCandidates: [],
            downCandidates: ["a", "b", "c", "d", "e"].map { SimCandidate(text: $0, source: "lexicon") },
            tabSegments: nil, tabCursor: nil, tabCandidates: nil, guards: [], key2text: [], failures: []))
        #expect(late == ["↓ #1–#4 lack \"e\" (at #5)"])
        // `偉` is a lexicon candidate: the Greedy answer moves it to #1 without a `.generated` source.
        let fast = try runner(mock) { $0.mode = .fastEnter }.run(SimCase(id: "jo3", keys: "jo3", expectCommit: "偉"))
        #expect(fast.passed, "\(fast.failures)")
        #expect(fast.guards.contains("Key2Text"), "\(fast.guards)")
    }

    @Test("SM13: every result carries elapsedMs, and the JSON report shows it")
    func sm13ElapsedMs() throws {
        let mock = MockModel(["jo3": jo3Beams])
        let result = try runner(mock).run(SimCase(id: "jo3", keys: "jo3"))
        let ms = try #require(result.elapsedMs)
        #expect(ms >= 0)
        let summary = SimSummary(results: [result], errors: [], modelCalls: 1, loadMs: 0, runMs: ms, header: [:])
        #expect(SimReport.render([result], summary: summary, format: .json).contains("\"elapsedMs\""))
    }

    @Test("SM9: unknown actions are rejected before anything runs; the iOS profile has no Mac priors")
    func sm9ActionsAndProfiles() throws {
        #expect(throws: SimError.self) { try runner(nil).run(SimCase(id: "x", keys: "hi", actions: ["jump"])) }
        let mock = MockModel(["rex": rexBeams])
        let ios = try runner(mock) { $0.profile = .ios }.run(SimCase(id: "rex", keys: "rex"))
        #expect(!ios.guards.contains("withMacPhysicalKeyboardPriors"))
        #expect(ios.commit == "趕快來")
    }
}
