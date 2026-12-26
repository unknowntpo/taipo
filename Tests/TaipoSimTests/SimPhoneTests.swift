// Spec 055 SM19–SM26: time, late answers and fields. The scenarios are in `Cases/ios-keyboard-scenarios.json`, so
// `taipo sim --no-model <file>` runs the same ones.
import Foundation
import Testing
import TaipoIME
@testable import TaipoSim

@MainActor @Suite struct SimPhoneTests {
    private static let url = Bundle.module.url(forResource: "Cases/ios-keyboard-scenarios", withExtension: "json")!

    private func run(_ keys: String, _ actions: [String], _ answers: [String: [String]] = [:], profile: SimProfile = .ios) throws -> SimResult {
        try runner(nil).run(SimCase(id: keys, keys: keys, actions: actions, profile: profile, modelAnswers: answers))
    }

    @Test("SM22: every scenario of the shipped file passes without a model folder")
    func scenarios() throws {
        let cases = try SimCaseFile.load(Self.url)
        #expect(cases.count >= 10)
        for c in cases {
            let result = try runner(nil).run(c)
            #expect(result.passed, "\(c.id): \(result.failures) \(result.key2text) \(result.fields ?? [])")
        }
    }

    @Test("SM19: a lock, a tap and a pick reach the field through the bridge; a lock only marks")
    func sm19Bridge() throws {
        let keys = "ji3q/6u.3cj;654jo3", answers = [keys: ["我朋友黃志偉", "我朋友黃智偉"]]
        let locked = try #require(try run(keys, ["pause", "prefix:1"], answers).fields?.first)
        #expect(locked.text.isEmpty && locked.marked == "我朋友黃志偉")
        #expect(locked.writes.allSatisfy { $0.hasPrefix("mark ") })
        // A lock is one step: Backspace takes it back and deletes no key. Without a lock it deletes the last tone.
        #expect(try run(keys, ["pause", "prefix:1", "backspace"], answers).pending == "我朋友黃志偉")
        #expect(try run(keys, ["pause", "backspace"], answers).pending != "我朋友黃志偉")
        let tapped = try #require(try run("su3cl3", ["pause", "select:2"], ["su3cl3": ["你好", "妳好"]]).fields?.first)
        #expect(tapped.text == "妳好" && tapped.marked.isEmpty && tapped.writes.last == "insert 妳好")
        let picked = try #require(try run("su3cl3", ["pause", "pick:1:妳"], ["su3cl3": ["你好"]]).fields?.first)
        #expect(picked.text.isEmpty && picked.writes.last == "mark 妳好")
    }

    @Test("SM20: nothing happens by itself; the model is asked when the pause is over and not a millisecond before")
    func sm20Time() throws {
        for (profile, pause) in [(SimProfile.ios, SimPhone.pauseMs), (.mac, Drive.macPauseMs)] {
            let mock = MockModel(["su3cl3": ["妳好"]])
            let r = try runner(mock) { $0.profile = profile; $0.mode = .fastEnter }
            func asked(_ actions: [String]) throws -> String? {
                try r.run(SimCase(id: "t", keys: "su3cl3", actions: actions)).pending
            }
            #expect(try asked([]) == "你好")
            #expect(try asked(["wait:\(pause - 1)"]) == "你好", "\(profile)")
            #expect(try asked(["wait:\(pause)"]) == "妳好", "\(profile)")
            #expect(try asked(["wait:\(pause - 1)", "wait:1"]) == "妳好", "\(profile)")
        }
    }

    @Test("SM21: an early answer changes the draft; without one in time the shown text is sent")
    func sm21Answers() throws {
        let answers = ["su3cl3": ["妳好"]]
        for (profile, pause, limit) in [(SimProfile.ios, SimPhone.pauseMs, SimPhone.commitWaitMs), (.mac, Drive.macPauseMs, Drive.macCommitWaitMs)] {
            for (actions, sent) in [
                (["model:50", "wait:\(pause)", "wait:50", "model:fail", "enter"], "妳好"),
                (["model:fail", "wait:\(pause)", "enter"], "你好"),
                // At Enter the Mac asks for the sentence. The iPhone sends the Chinese that is shown (Spec 072).
                (["model:\(limit)", "enter"], profile == .mac ? "妳好" : "你好"),
                (["model:\(limit + 1)", "enter"], "你好"),
                (["model:fail", "model:0", "enter"], profile == .mac ? "妳好" : "你好"),
            ] {
                let result = try run("su3cl3", actions, answers, profile: profile)
                #expect(result.commits == [sent] && result.failures.isEmpty, "\(profile) \(actions): \(result.key2text)")
            }
        }
        // One millisecond too early. The Mac app would share the running request at Enter: the simulator says it cannot show that.
        #expect(try run("su3cl3", ["model:50", "wait:\(SimPhone.pauseMs)", "wait:49", "enter"], answers).commits == ["你好"])
        #expect(try run("su3cl3", ["model:50", "wait:\(Drive.macPauseMs)", "wait:49"], answers, profile: .mac).pending == "你好")
        // Also when a later request was answered first, and when a list is open so that Enter asks nothing.
        for actions in [["model:300", "pause", "wait:200", "enter"], ["model:300", "pause", "down", "enter"],
                        ["model:1000", "pause", "model:1", "type:cl3", "pause", "wait:1", "enter"],
                        ["model:1000", "enter", "model:0", "type:su3cl3", "enter"]] {
            let shared = try run("su3cl3", actions, answers, profile: .mac)
            #expect(shared.failures.count == 1 && shared.failures[0].hasPrefix("cannot be tested here"), "\(actions): \(shared.failures)")
        }
    }

    @Test("SM21: at Enter the iPhone waits only for the last syllable that is still Zhuyin")
    func sm21LastSyllable() throws {
        let limit = SimPhone.commitWaitMs
        for (actions, sent, isAsked) in [(["enter"], "你很", true), (["model:\(limit)", "enter"], "你很", true),
                                         (["model:\(limit + 1)", "enter"], "你cp", false), (["model:fail", "enter"], "你cp", false)] {
            var asked: [String] = []
            let model = SimKey2Text({ keys, _ in asked.append(keys); return ["妳很"] }, forced: { keys, prefix, beam in
                asked.append("\(prefix)|\(keys)|\(beam)")
                return ["很"]
            })
            let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: SimConfig())
            let result = try r.run(SimCase(id: "tail", keys: "su3cp", actions: actions, mode: .fastEnter, profile: .ios))
            #expect(result.commits == [sent], "\(actions): \(result.key2text)")
            #expect(asked == (isAsked ? ["你|su3cp|1"] : []), "\(actions): never the whole sentence")
        }
    }

    @Test("SM20: pause goes to the end of the pause that is running and not further; without one nothing happens")
    func sm20Pause() throws {
        for (profile, pause) in [(SimProfile.ios, SimPhone.pauseMs), (.mac, Drive.macPauseMs)] {
            let result = try run("su3cl3", ["model:50", "wait:\(pause - 1)", "pause", "pause"], ["su3cl3": ["妳好"]], profile: profile)
            #expect(result.pending == "你好", "\(profile): the answer is still 50 ms away")
            #expect(result.key2text.contains("\(pause) ms: pause: no pause is running"), "\(result.key2text)")
        }
    }

    @Test("SM22: the late answers of the scenarios do arrive, and are dropped for what they are")
    func sm22Arrives() throws {
        for id in ["late-answer-after-typing", "late-answer-same-keys", "late-answer-while-away"] {
            let c = try #require(try SimCaseFile.load(Self.url).first { $0.id == id })
            let events = try runner(nil).run(c).key2text
            #expect(events.contains("420 ms: the answer arrives"), "\(id): \(events)")
            #expect(events.contains("420 ms: the answer is dropped, it is for another field or draft"), "\(id): \(events)")
        }
    }

    @Test("SM24: what is typed in the new field is written there as in a field that never saw a draft")
    func sm24NothingElse() throws {
        let answers = ["su3cl3": ["妳好"], "ji3": ["我"]]
        let alone = try #require(try run("ji3", ["enter"], answers).fields?.first)
        #expect(alone.text == "我" && alone.writes.count > 1)
        for move in ["field:other", "quiet-field:other"] {
            let other = try #require(try run("su3cl3", [move, "wait:120", "type:ji3", "enter"], answers).fields?.last)
            #expect(other.name == "other" && other.writes == alone.writes, "\(move): \(other.writes)")
        }
    }

    @Test("SM27: the last character is sent once, by a homophone or in the picker")
    func sm27Last() throws {
        let tapped = try run("cj;6", ["pause", "prefix:1"], ["cj;6": ["黃"]])
        #expect(tapped.commits.count == 1 && tapped.commit.count == 1 && tapped.commit != "黃" && tapped.pending == nil, "\(tapped.key2text)")
        #expect(tapped.fields?.first?.writes.filter { !$0.hasPrefix("mark ") } == ["insert \(tapped.commit)"])
        #expect(tapped.fields?.first?.writes.contains("mark \(tapped.commit)") == false, "no preview of the pick")
        let picked = try #require(try run("ao6204z83", ["pause", "repick:3:髮"], ["ao6204z83": ["每但法"]]).fields?.first)
        #expect(picked.writes.last == "insert 每但髮" && picked.writes.filter { $0.contains("髮") }.count == 1, "\(picked.writes)")
    }

    @Test("SM28: a scenario that ends while an answer is on its way leaves nothing behind")
    func sm28Released() throws {
        for actions in [["pause", "model:300", "repick:1:沒"], ["model:300", "pause"], ["leave", "type:a"]] {
            weak var left: Drive?
            try {
                let drive = try Drive(runner: runner(nil), profile: .ios, learning: false, seeds: [], model: SimKey2Text(table: ["ao6204z83": ["每但法"]]))
                defer { drive.cleanUp() }
                drive.type("ao6204z83")
                for action in actions { drive.perform(action) }
                left = drive
            }()
            #expect(left == nil, "\(actions)")
        }
    }

    @Test("SM29: every format says what the run cannot show, and the iPhone never uses a beam over 2")
    func sm29Limits() throws {
        let result = try run("su3cl3", ["enter"])
        func summary(_ limits: [String]) -> SimSummary { SimSummary(results: [result], errors: [], modelCalls: 0, loadMs: 0, runMs: 1, header: ["model": "some header"], limits: limits) }
        let limits = SimReport.limits([.ios])
        for format in SimFormat.allCases {
            let text = SimReport.render([result], summary: summary(limits), format: format)
            #expect(limits.allSatisfy { text.contains($0) } && text.contains("some header"), "\(format)")
        }
        let trace = SimReport.trace(result, b1: nil, b4: nil, header: [:], limits: limits)
        #expect(limits.allSatisfy { trace.contains($0) })
        #expect(SimReport.limits([.mac]).count == 2 && SimReport.limits([.ios], scoresModel: true).count == limits.count)
        for (rail, beam, asked, sent) in [(true, nil, 2, "你好"), (true, 4, 2, "你好"), (false, nil, 4, "妳好"), (false, 4, 4, "妳好")] as [(Bool, Int?, Int, String)] {
            let mock = MockModel(["su3cl3": ["妳好"]])
            let r = try runner(mock) { $0.profile = .ios; $0.pauseBeam = beam; $0.usesConfirmedDraftRail = rail }
            #expect(try r.run(SimCase(id: "t", keys: "su3cl3", actions: ["enter"])).commit == sent, "\(rail) \(asked)")
            #expect(mock.calls.contains { $0.1 == asked } && mock.calls.allSatisfy { $0.1 <= asked }, "\(mock.calls)")
        }
    }

    @Test("SM30: only what is on the rail can be tapped: nothing new before the pause is over, and no prefix while the picker is open")
    func sm30OnlyTheRail() throws {
        let keys = "ji3q/6u.3cj;654jo3", answers = [keys: ["我朋友黃志偉", "我朋友黃智偉"], "ao6204z83": ["每但法"]]
        #expect(try run(keys, ["prefix:1"], answers).unavailable == ["prefix:1"])
        #expect(try run(keys, ["pause", "prefix:1"], answers).unavailable.isEmpty)
        #expect(try run(keys, ["select:2"], answers).unavailable == ["select:2"])
        #expect(try run(keys, ["pause", "select:2"], answers).commits == ["我朋友黃智偉"])
        #expect(try run(keys, ["pause", "select:1"], answers).commits == ["我朋友黃志偉"], "the shown sentence is the chip on the left")
        #expect(try run(keys, ["pause", "select:99"], answers).unavailable == ["select:99"])
        for hidden in ["prefix:1", "select:1", "select:2"] {
            let result = try run("ao6204z83", ["pause", "repick:2:蛋", hidden], answers)
            #expect(result.unavailable == [hidden] && result.commits.isEmpty, "\(hidden)")
        }
        #expect(try run("su3cl3", ["pause", "pick:1:龍"], ["su3cl3": ["你好"]]).unavailable == ["pick:1:龍"], "the grid does not list it")
    }

    @Test("SM30: one visit to the picker takes one character after the other; an English word gets its capitals; the two kinds of picks do not mix")
    func sm30Picks() throws {
        let answers = ["ao6204z83": ["每但法"], "taipo u vu84": ["taipo 一下"]]
        let two = try run("ao6204z83", ["pause", "repick:1:沒", "repick:2:蛋", "enter"], answers)
        #expect(two.commits == ["沒蛋法"] && two.unavailable.isEmpty, "\(two.key2text)")
        let mixed = try run("taipo u vu84", ["pause", "pick:1:TAIPO", "pick:3:夏", "space", "pause", "enter"], answers)
        #expect(mixed.unavailable.isEmpty && mixed.commit == "TAIPO 一夏  ", "\(mixed.key2text)")
        #expect(throws: SimError.self) { try run("ao6204z83", ["pause", "repick:2:蛋", "pick:3:髮"], answers) }
        #expect(throws: SimError.self) { try run("taipo u vu84", ["pause", "prefix:1", "pick:3:夏"], answers) }
        #expect(SimRunner.pick("type:1:x") == nil, "typed text is no pick")
    }

    @Test("SM30: Enter in the open picker is its 確認: it sends now or not at all, and never waits for a field")
    func sm30ConfirmInThePicker() throws {
        let answers = ["ao6204z83": ["每但法"]]
        #expect(try run("ao6204z83", ["pause", "repick:2:蛋", "enter"], answers).commits == ["每蛋法"])
        let away = try run("ao6204z83", ["pause", "repick:2:蛋", "quiet-leave", "enter", "field:main"], answers)
        #expect(away.commits.isEmpty && away.unavailable == ["enter"] && away.pending == "每蛋法", "\(away.key2text)")
    }

    @Test("SM31: after Backspace the pause asks only for the syllable that lost its tone, never for the sentence again")
    func sm31Backspace() throws {
        var forced: [String] = []
        let model = SimKey2Text({ _, _ in ["你好"] }, forced: { keys, prefix, _ in forced.append("\(prefix)|\(keys)"); return ["好"] })
        let r = SimRunner(lexicon: try simLexicon.get(), model: model, config: SimConfig())
        let result = try r.run(SimCase(id: "bs", keys: "su3cl3", actions: ["pause", "backspace", "pause"], profile: .ios))
        // The events are those of the main run alone, also for an answer that was cached.
        #expect(result.key2text.filter { $0.hasPrefix("Key2Text B") }.count == 1, "\(result.key2text)")
        #expect(result.key2text.filter { $0.hasPrefix("Key2Text forced B2 after backspace [你]") }.count == 1, "\(result.key2text)")
        #expect(forced == ["你|su3cl"] && result.pending == "你好", "\(forced) \(result.key2text)")
    }

    @Test("SM23: in an ordinary field the same pause does write, so the password scenarios are not empty")
    func sm23Control() throws {
        let answers = ["su3cl3": ["妳好"]]
        #expect(try run("su3cl3", ["wait:120"], answers).fields?.first?.writes.last == "mark 妳好")
        let back = try run("su3cl3", ["secure", "type:a", "ordinary", "type:su3cl3", "wait:120", "enter"], answers)
        #expect(back.fields?.first?.text == "a妳好" && back.fields?.first?.passwordWrites == ["insert a"])
    }

    @Test("SM24: the field that was left keeps the marked text it showed, and the list names every field")
    func sm24OldField() throws {
        let result = try run("su3cl3", ["quiet-field:other", "type:ji3", "enter"], ["ji3": ["我"]])
        #expect(result.fields?.map(\.name) == ["main", "other"])
        #expect(result.fields?.first?.marked == "你好" && result.fields?.last?.writes.last == "insert 我")
        let summary = SimSummary(results: [result], errors: [], modelCalls: 0, loadMs: 0, runMs: 1, header: [:])
        let table = SimReport.render([result], summary: summary, format: .table)
        #expect(table.contains("field main: text \"\" marked \"你好\"") && table.contains("field other: text \"我\""))
        #expect(SimReport.render([result], summary: summary, format: .json).contains("\"fields\""))
        let plain = try run("su3cl3", ["enter"])
        #expect(!SimReport.render([plain], summary: summary, format: .table).contains("field main"))
    }

    @Test("SM25: when the wait for a field is over, the keys that waited go in once")
    func sm25WaitIsOver() throws {
        let result = try run("", ["type:su3", "enter", "leave", "wait:300", "field:other", "type:ji3", "enter"], ["su3": ["你"], "ji3": ["我"]])
        // One millisecond before the end of the wait the keys are still put aside; then they join the draft.
        let limit = Int(DraftFocusGate.limit * 1000)
        let early = try run("su3", ["leave", "type:cl3", "wait:\(limit - 1)"]), late = try run("su3", ["leave", "type:cl3", "wait:\(limit)"])
        #expect(early.pending == "你" && early.fields?.last?.writes == [], "\(early.key2text)")
        #expect(late.pending == "你好" && late.commits.isEmpty, "\(late.key2text)")
        #expect(result.commits == ["你", "我"] && result.fields?.map(\.text) == ["你", "", "我"], "\(result.fields ?? [])")
    }

    @Test("SM26: a bad action, and a field action on the Mac, are refused before anything runs")
    func sm26Refused() throws {
        for action in ["wait:", "wait:-1", "wait:x", "model:", "model:late", "field:", "quiet-pause", "secure:1"] {
            #expect(!SimRunner.isKnown(action), "\(action)")
        }
        for action in ["wait:0", "model:0", "model:fail", "field:a", "quiet-field:a", "leave", "quiet-leave", "secure", "quiet-ordinary"] {
            #expect(SimRunner.isKnown(action), "\(action)")
        }
        for action in ["secure", "prefix:1", "pick:1:妳", "repick:1:妳"] {
            #expect(throws: SimError.self, "\(action)") { try run("su3", [action], profile: .mac) }
        }
        for action in ["tab", "down", "escape", "left", "pagedown"] {
            #expect(throws: SimError.self, "\(action)") { try run("su3", [action]) }
        }
        #expect(throws: SimError.self) { try runner(nil).run(SimCase(id: "x", keys: "su3", profile: .mac, expectFields: ["main": ""])) }
        let typo = try runner(nil).run(SimCase(id: "x", keys: "su3", profile: .ios, expectFields: ["mian": ""]))
        #expect(typo.failures == ["no field \"mian\""])
    }
}
