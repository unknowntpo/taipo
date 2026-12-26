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

@MainActor @Suite struct SimHarnessTests {
    @Test("KX51: eligible Mac pass-through keys wait at most 200 ms and keep passing through")
    func kx51PassThroughCommitWait() throws {
        let keys = "su3cl3rex"
        let answer = Key2TextResult(text: "你好 rex", helperMs: 0, roundTripMs: 0)
        let r = SimRunner(lexicon: try simLexicon.get(), model: SimKey2Text(table: [:]), config: SimConfig())
        for key in [Key.equals, .pageUp, .pageDown, .shiftTab] {
            let drive = try Drive(runner: r, profile: .mac, learning: false, seeds: [])
            defer { drive.cleanUp() }
            drive.type(keys)
            var cancelled = 0
            let outcome = Key2TextPolicy.finishBeforeCommit(for: key, session: drive.session, cancelPause: { cancelled += 1 }) { input, timeout in
                #expect(input == keys)
                #expect(timeout == 0.2)
                return .success(answer)
            }
            #expect(outcome == .inserted(answer))
            #expect(cancelled == 1)
            #expect(drive.session.handle(key) == Response(consumed: false, commit: answer.text))

            drive.type(keys)
            let preview = drive.session.markedText
            let expired = Key2TextPolicy.finishBeforeCommit(for: key, session: drive.session, cancelPause: {}) { _, _ in
                .failure(.displayTimeout)
            }
            #expect(expired == .failed(.displayTimeout))
            #expect(drive.session.handle(key) == Response(consumed: false, commit: preview))

            for input in ["", "abc", keys] {
                drive.type(input)
                if input == keys { _ = drive.session.handle(.down) }
                let skipped = Key2TextPolicy.finishBeforeCommit(for: key, session: drive.session, cancelPause: {
                    Issue.record("Unexpected pause cancellation for \(key) with \(input)")
                }) { _, _ in
                    Issue.record("Unexpected model request for \(key) with \(input)")
                    return .success(answer)
                }
                #expect(skipped == .skipped)
                if input == keys, key != .shiftTab {
                    #expect(drive.session.handle(key) == Response(consumed: true, commit: nil))
                } else {
                    #expect(!drive.session.handle(key).consumed)
                }
            }
        }
    }

    @Test("KX51: Mac review paging keeps the model idle and moves to the first candidate on the target page")
    func kx51ReviewPaging() throws {
        let mock = MockModel([:])
        let drive = try Drive(runner: runner(mock), profile: .mac, learning: false, seeds: [])
        defer { drive.cleanUp() }
        drive.type("jo3")
        drive.press(.down)

        let session = drive.session
        let pageSize = CompositionSession.pageSize
        let candidates = session.displayCandidates
        try #require(candidates.count > pageSize)
        try #require(session.showsCandidateWindow)
        #expect(session.pageStart == 0)

        for (key, start) in [(Key.equals, pageSize), (.pageUp, 0), (.pageDown, pageSize), (.pageUp, 0)] {
            drive.press(key)
            #expect(session.showsCandidateWindow)
            #expect(session.pageStart == start)
            #expect(session.currentIndex == start)
            #expect(session.visibleCandidates.first == candidates[start])
            #expect(session.markedText == candidates[start])
        }
        #expect(drive.commits.isEmpty)
        #expect(mock.calls.isEmpty)
    }

    @Test("KX52: Mac literals keep their leading symbols and the model alternatives remain selectable")
    func kx52MacDroppedKeys() throws {
        let mock = MockModel([
            "su3cl3rex": ["你好 rex"], "su3cl3": ["你好"],
            "https": ["https"], "http": ["http"], "//": ["//", "/."],
            "//taipo.dev": ["/taipodev", "/taipo. dev", "/taipondev", "/taipol dev"],
            "/": ["/", "."], "10": ["10"], "30": ["30", "40"],
            "/catchup": ["/catch up"],
        ])
        let r = try runner(mock)
        let url = try #require(Bundle.module.url(forResource: "Cases/mac-dropped-keys", withExtension: "json"))
        for scenario in try SimCaseFile.load(url) {
            let result = try r.run(scenario)
            #expect(result.passed, "\(scenario.id): \(result.failures)")
            if scenario.id == "KX52-url" {
                #expect(result.downCandidates.contains { $0.text == "/taipodev" })
            }
        }
        let selected = try r.run(SimCase(id: "url-model-selected", keys: "https://taipo.dev",
                                        actions: ["pause", "down", "select:2"],
                                        expectCommit: "https:/taipodev"))
        #expect(selected.passed, "\(selected.failures)")
        let unchanged = try r.run(SimCase(id: "slash-kept", keys: "/catchup", expectCommit: "/catch up"))
        #expect(unchanged.passed, "\(unchanged.failures)")
    }

    @Test("KX52: Mac literal protection covers only the specified leading symbols")
    func kx52LeadingSymbolBoundaries() throws {
        let cases = [
            (keys: "./BIN", reply: "/BIN", expected: "./BIN"),
            (keys: "../BIN", reply: "./BIN", expected: "../BIN"),
            (keys: "/BIN", reply: "BIN", expected: "/BIN"),
            (keys: "--HELP", reply: "-HELP", expected: "--HELP"),
            (keys: "-V", reply: "V", expected: "-V"),
            (keys: ".ENV", reply: "ENV", expected: "ENV"),
        ]
        let mock = MockModel(Dictionary(uniqueKeysWithValues: cases.map { ($0.keys, [$0.reply]) }))
        let r = try runner(mock)
        for (keys, reply, expected) in cases {
            let scenario = SimCase(id: keys, keys: keys, expectCommit: expected, expectTop: expected,
                                   expectCandidateContains: [reply])
            let result = try r.run(scenario)
            #expect(result.ruleCandidates.first == SimCandidate(text: keys, source: "literal"))
            #expect(result.passed, "\(keys): \(result.failures)")
        }
    }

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
        let trace = SimReport.trace(result, b1: ["尾"], b4: jo3Beams, header: ["model": "mock"], limits: SimReport.limits([.mac]))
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
        // Spec 072: the iPhone keeps a visible literal ahead of the model.
        #expect(ios.commit == "rex" && ios.downCandidates.prefix(2).map(\.text) == ["rex", "趕快來"])
    }

    @Test("SM14: with the confirmed draft rail on, as on the iPhone, a typed word that the rule engine shows first stays first; off, the model's first answer wins")
    func sm14ConfirmedDraftRail() throws {
        for (rail, sent) in [(true, "git"), (false, "師傅")] {
            for mode in SimMode.allCases {
                var config = SimConfig()
                config.profile = .ios
                config.usesConfirmedDraftRail = rail
                let r = SimRunner(lexicon: try simLexicon.get(), model: SimKey2Text(table: ["git": ["師傅", "git"]]), config: config)
                let result = try r.run(SimCase(id: "git", keys: "git", mode: mode, expectCommit: sent))
                #expect(result.ruleCandidates.first?.text == "git")
                #expect(result.passed, "\(rail) \(mode): \(result.failures) \(result.key2text)")
            }
        }
    }

    @Test("SM15: with the confirmed draft rail on, a fast Enter asks the model only for the last syllable that is still Zhuyin, as the iPhone does")
    func sm15FastEnterCompletesOnlyTheLastSyllable() throws {
        var asked: [String] = []
        let model = SimKey2Text({ keys, beam in asked.append("\(keys) B\(beam)"); return ["整句答案"] },
                                forced: { keys, prefix, beam in asked.append("\(keys) [\(prefix)] B\(beam)"); return ["批"] })
        var config = SimConfig()
        config.profile = .ios
        config.usesConfirmedDraftRail = true
        let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: config)

        let whole = try r.run(SimCase(id: "whole", keys: "su3cl3", mode: .fastEnter))
        #expect(asked.isEmpty)
        #expect(whole.commit == whole.ruleCandidates.first?.text)

        let drive = try Drive(runner: r, profile: .ios, learning: false, seeds: [])
        defer { drive.cleanUp() }
        drive.type("e; y94 xj4")
        #expect(drive.session.insertGenerated(["剛在陸"], ifBuffer: drive.session.key2TextInput))
        drive.type("qu")
        let request = try #require(drive.session.draftCompletionRequest)
        drive.press(.enter)
        #expect(asked == ["e; y94 xj4qu [\(request.prefix)] B1"])
        #expect(drive.committed == request.prefix + "批")
    }

    @Test("LK7: pick:<n>:<text> changes one character; repick also decodes the text to its right again")
    func lk7PickActions() throws {
        let model = SimKey2Text({ keys, _ in keys == "ao6204z83" ? ["每但法"] : ["我"] }, forced: { _, prefix, _ in prefix == "沒" ? ["辦法"] : [] })
        var config = SimConfig()
        config.profile = .ios
        let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: config)
        for (action, sent) in [("pick:1:沒", "沒但法"), ("repick:1:沒", "沒辦法"), ("repick:2:蛋", "每蛋法")] {
            let result = try r.run(SimCase(id: action, keys: "ao6204z83", actions: ["pause", action, "enter"], expectCommits: [sent]))
            #expect(result.passed, "\(result.failures) \(result.key2text)")
        }
        #expect(!SimRunner.isKnown("pick:0:沒") && !SimRunner.isKnown("repick:1"))
        // The picker of the trial offers 但 and its homophones; 辦 is a near reading (Spec 068), which needs the model.
        for action in ["pick:9:沒", "repick:2:辦"] {
            #expect(try r.run(SimCase(id: "none", keys: "ao6204z83", actions: ["pause", action])).unavailable == [action])
        }
    }

    @Test("SP8: prefix:<n> commits a prefix word and runs the forced decode on the whole keys; the Spec 062 case file parses")
    func sp8PrefixAction() throws {
        let url = try #require(Bundle.module.url(forResource: "Cases/ios-segment-prefix-commit", withExtension: "json"))
        let cases = try SimCaseFile.load(url)
        #expect(cases.count >= 5)
        #expect(cases.allSatisfy { ($0.actions ?? []).allSatisfy(SimRunner.isKnown) })

        var forcedCalls: [(String, String, Int)] = []
        let model = SimKey2Text({ keys, _ in keys == "ji3q/6u.3cj;654jo3" ? ["我朋友黃志偉", "我朋友黃智偉"] : ["我"] },
                                forced: { keys, prefix, beam in
                                    forcedCalls.append((keys, prefix, beam))
                                    return ["朋友黃志偉", "朋友黃志瑋"]
                                })
        var config = SimConfig()
        config.profile = .ios
        let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: config)
        let result = try r.run(SimCase(id: "wei", keys: "ji3q/6u.3cj;654jo3", actions: ["pause", "prefix:1", "enter"],
                                       expectCommit: "我朋友黃志偉"))
        #expect(result.passed, "\(result.failures) \(result.key2text)")
        #expect(forcedCalls.contains { $0 == ("ji3q/6u.3cj;654jo3", "我", 2) })
        #expect(result.key2text.contains { $0.hasPrefix("prefix words [\"我\", ") })
        #expect(!SimRunner.isKnown("prefix:0"))

        // A lock that finds nothing fails the case, unless the case says so; a missing failure fails too.
        func failures(_ actions: [String], commits: [String], unavailable: [String]? = nil) throws -> [String] {
            try r.run(SimCase(id: "wei", keys: "ji3q/6u.3cj;654jo3", actions: actions, expectCommits: commits,
                              expectUnavailable: unavailable)).failures
        }
        #expect(try failures(["pause", "prefix:1", "enter"], commits: ["我朋友黃志偉"]).isEmpty)
        #expect(try failures(["pause", "prefix:99", "enter"], commits: ["我朋友黃志偉"]).count == 1)
        #expect(try failures(["pause", "prefix:99", "enter"], commits: ["我朋友黃志偉"], unavailable: ["prefix:99"]).isEmpty)
        #expect(try failures(["pause", "prefix:1", "enter"], commits: ["我朋友黃志偉"], unavailable: ["prefix:1"]).count == 1)
        // Two sends are not one, although the joined text is the same.
        #expect(try failures(["pause", "prefix:1", "enter"], commits: ["我朋友黃", "志偉"]).count == 1)
    }

    @Test("SP8: the forced decode at a pause is Beam 2; Enter and punctuation ask for no sentence and send what is shown, like the iOS keyboard")
    func sp8ForcedBeamsMatchIOS() throws {
        /// `rail` off scores the model: only there does Enter ask for the sentence, with Beam 1.
        func run(_ finish: [String], rail: Bool = true) throws -> (beams: [Int], result: SimResult) {
            var beams: [Int] = []
            let model = SimKey2Text({ _, _ in ["我朋友黃志偉", "我朋友黃智偉"] }, forced: { _, _, beam in
                beams.append(beam)
                return beam == 1 ? ["朋友黃志偉亦瑋"] : ["朋友黃志偉義偉", "朋友黃志偉亦瑋"]
            })
            var config = SimConfig()
            config.profile = .ios
            config.usesConfirmedDraftRail = rail
            let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: config)
            let result = try r.run(SimCase(id: "fast", keys: "ji3q/6u.3cj;654jo3", actions: ["pause", "prefix:1", "type:u4jo3"] + finish))
            return (beams, result)
        }
        let shown = try #require(try run([]).result.pending)
        #expect(!shown.isEmpty && shown != "我朋友黃志偉亦瑋")
        for (finish, sent) in [("enter", shown), ("type:?", shown + "？")] {
            let phone = try run([finish])
            #expect(phone.beams == [2], "\(finish): \(phone.result.key2text)")
            #expect(phone.result.commit == sent, "\(finish): \(phone.result.key2text)")
            #expect(try run([finish], rail: false).beams == [2, 1], "\(finish)")
        }
        #expect(try run(["enter"], rail: false).result.commit == "我朋友黃志偉亦瑋")
    }

    @Test("a --user-dict path that does not exist is an empty dictionary, never the real one")
    func missingUserDictionaryIsEmpty() throws {
        var config = SimConfig()
        config.userDictionary = URL(fileURLWithPath: "/nonexistent/taipo-\(UUID().uuidString)/user.json")
        let r = SimRunner(lexicon: try simLexicon.get(), model: nil, config: config)
        let empty = SimRunner(lexicon: try simLexicon.get(), model: nil, config: SimConfig())
        let c = SimCase(id: "missing", keys: "ji3", actions: ["enter"])
        let result = try r.run(c)
        #expect(result.commit == (try empty.run(c)).commit)
        #expect(!FileManager.default.fileExists(atPath: config.userDictionary!.path), "nothing is written there")
    }
}
