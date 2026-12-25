import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoKey2Text

// Spec 068 NR13...NR15: what the picker of one character shows, without a screen. The model's answers are fixed here.

private let syllables = Result { try sharedLexicon.get().singleCharacterSyllables() }
private let sharedRanker = Result { NearReadingRanker(syllables: try syllables.get()) }

private struct Missing: Error {}

/// `#require` cannot hold a mutating call or another `#require`.
private func need<T>(_ value: T?) throws -> T {
    guard let value else { throw Missing() }
    return value
}

private func session(_ keys: String, _ text: String) throws -> CompositionSession {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-068p-\(UUID().uuidString)/user.json")
    let s = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: file),
                               isLearningEnabled: { false }, punctuationStyle: { .defaults },
                               wholeSentenceKey2Text: { true }, keepPunctuationInComposition: { true }, keepsShownTextWhileEditing: true)
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
    _ = s.insertGenerated([text], ifBuffer: s.key2TextInput)
    guard s.markedText == text else { throw Missing() }
    return s
}

private func request(_ s: CompositionSession, _ text: String) throws -> NearReadingRequest {
    let draft = try need(s.inlineDraft())
    let index = try need(draft.grains.firstIndex { $0.text == text })
    return try need(s.nearReadingRequest(for: try need(draft.target(at: index)), touches: nil))
}

/// The model's answer: `likely` first, every other character far behind.
private func next(_ likely: String) -> Key2TextNextCharacters {
    let all = Set((try? syllables.get())?.flatMap(\.characters) ?? [])
    let ids = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0) })
    var row = [Float](repeating: -16, count: all.count)
    for (i, ch) in likely.enumerated() { row[ids[ch]!] = -0.5 - Float(i) }
    return Key2TextNextCharacters(logProbabilities: row, ids: ids)
}

@Suite struct NearReadingPickerTests {
    private let ranker: NearReadingRanker
    private let owner = (keys: "vu8492 56ru, fm4ck4d8 zo ", text: "下92直接去喝咖啡")

    init() throws { ranker = try sharedRanker.get() }

    /// The picker on 92, with the model's answer 班, and the request it was opened with.
    private func opened(_ s: CompositionSession) throws -> NearReadingPicker {
        var picker = NearReadingPicker()
        let question = try need(picker.open(try request(s, "92"), others: ["92", "玖"], ranker: ranker))
        #expect(picker.answer(next("班愛"), to: question.id, isPressed: false, ranker: ranker) == .refreshed)
        return picker
    }

    @Test("NR13: a number has five near readings, none highlighted; the shown text is the first cell before and after the model answers")
    func numberHasNoReadingOfItsOwn() throws {
        let s = try session(owner.keys, owner.text)
        var picker = NearReadingPicker()
        let question = try need(picker.open(try request(s, "92"), others: ["92", "玖"], ranker: ranker))
        #expect(question.input?.keys == owner.keys && question.input?.prefix == "下")
        #expect(picker.column.count == 5 && picker.selectedKeys == nil)
        #expect(picker.cells.map(\.text) == ["92", "玖"], "at once, without the model")
        #expect(picker.answer(next("班愛"), to: question.id, isPressed: false, ranker: ranker) == .refreshed)
        #expect(picker.column.count == 5 && picker.selectedKeys == nil)
        #expect(picker.column.first?.zhuyin == "ㄅㄢ")
        #expect(picker.cells.prefix(2).map(\.text) == ["92", "班"])
        #expect(picker.cells.filter { $0.text == "92" }.count == 1 && picker.cells.contains { $0.text == "玖" })
    }

    @Test("NR13: a Chinese character has its own reading on top, highlighted, then five others", arguments: [
        ("sk3u3", "惹以", "惹", "ㄖㄜˇ"), ("dk4", "課", "課", "ㄎㄜˋ"), ("dk", "課", "課", "ㄎㄜˋ"),
    ])
    func ownReadingFirst(keys: String, text: String, shown: String, zhuyin: String) throws {
        let s = try session(keys, text)
        var picker = NearReadingPicker()
        _ = picker.open(try request(s, shown), others: [], ranker: ranker)
        #expect(picker.column.count == 6)
        #expect(picker.column.first?.zhuyin == zhuyin)
        #expect(picker.selectedKeys == picker.column.first?.keys)
        #expect(Set(picker.column.map(\.keys)).count == 6, "no reading twice")
        #expect(picker.cells.first == NearCharacter(text: shown, keys: nil))
    }

    @Test("NR13: more than five keys that are not spaces: the picker stays closed, the grid is as before")
    func longWordsKeepTheirGrid() throws {
        for (word, opens) in [("chill", true), ("iphone", false)] {
            let s = try session("ji3 \(word) ji3", "我 \(word) 我")
            var picker = NearReadingPicker()
            let question = picker.open(try request(s, word), others: ["x"], ranker: ranker)
            #expect((question != nil) == opens && picker.isOpen == opens, "\(word)")
            if opens { #expect(picker.cells.first?.text == word) } else { #expect(picker.cells.isEmpty && picker.column.isEmpty) }
        }
    }

    @Test("NR14: a tapped reading is highlighted and lists its characters; the model's first one is written, and the column stays")
    func tapAReading() throws {
        let s = try session(owner.keys, owner.text)
        var picker = try opened(s)
        let column = picker.column, ban = try need(column.first)
        let question = try need(picker.tap(ban))
        #expect(question.input?.keys == "vu8410 56ru, fm4ck4d8 zo ")
        #expect(picker.selectedKeys == "10 " && picker.column == column)
        #expect(picker.cells.first?.text == "92" && picker.cells.count == ban.characters.count + 1)
        #expect(s.markedText == owner.text, "nothing is written before the answer")
        #expect(picker.tap(ban) == nil, "the highlighted reading again")
        guard case let .fill(cell) = picker.answer(next("斑"), to: question.id, isPressed: false, ranker: ranker) else { throw Missing() }
        #expect(cell == NearCharacter(text: "斑", keys: "10 "))
        guard case .applied = s.applyNearReading(cell, for: try need(picker.request), staysWhole: true) else { throw Missing() }
        picker.filled(try request(s, "斑"))
        #expect(picker.column == column && picker.selectedKeys == "10 ")
        #expect(picker.cells.first?.text == "斑" && !picker.cells.contains { $0.text == "92" })
        // Another reading from the same column, then a character of it.
        let other = try need(column.last)
        let second = try need(picker.tap(other))
        #expect(second.input?.keys == "vu84\(other.keys)56ru, fm4ck4d8 zo ")
        #expect(picker.cells.first?.text == "斑")
    }

    @Test("NR14: without an answer the most frequent character of the tapped reading is written")
    func tapWithoutTheModel() throws {
        let s = try session(owner.keys, owner.text)
        var picker = try opened(s)
        let ban = try need(picker.column.first), question = try need(picker.tap(ban))
        #expect(picker.answer(nil, to: question.id, isPressed: false, ranker: ranker)
            == .fill(NearCharacter(text: String(try need(ban.characters.first)), keys: "10 ")))
        #expect(picker.answer(next("斑"), to: question.id, isPressed: false, ranker: ranker) == .nothing, "once")
    }

    @Test("NR15: an answer to an older question, or after the picker closed, changes nothing")
    func lateAnswers() throws {
        let s = try session(owner.keys, owner.text)
        var picker = NearReadingPicker()
        let first = try need(picker.open(try request(s, "92"), others: [], ranker: ranker))
        let second = try need(picker.open(try request(s, "直"), others: [], ranker: ranker))
        let shown = picker.cells
        #expect(picker.answer(next("班"), to: first.id, isPressed: false, ranker: ranker) == .nothing)
        #expect(picker.cells == shown)
        let reading = try need(picker.column.last)
        let tapped = try need(picker.tap(reading))
        #expect(picker.answer(next("班"), to: second.id, isPressed: false, ranker: ranker) == .nothing, "the tap replaced it")
        picker.close()
        #expect(picker.answer(next("班"), to: tapped.id, isPressed: false, ranker: ranker) == .nothing)
        #expect(!picker.isOpen && picker.cells.isEmpty && picker.column.isEmpty && picker.selectedKeys == nil)
    }

    @Test("NR15: while a finger is on the picker an answer waits; it counts once the finger is gone")
    func answerUnderTheFinger() throws {
        let s = try session(owner.keys, owner.text)
        var picker = NearReadingPicker()
        let question = try need(picker.open(try request(s, "92"), others: [], ranker: ranker))
        #expect(picker.released(ranker: ranker) == .nothing, "no answer yet")
        #expect(picker.answer(next("班"), to: question.id, isPressed: true, ranker: ranker) == .nothing)
        #expect(picker.cells.map(\.text) == ["92"])
        #expect(picker.released(ranker: ranker) == .refreshed)
        #expect(picker.cells.dropFirst().first?.text == "班")
        #expect(picker.released(ranker: ranker) == .nothing, "once")
        // A tap while an answer waits makes the answer stale.
        picker = NearReadingPicker()
        let third = try need(picker.open(try request(s, "92"), others: [], ranker: ranker))
        _ = picker.answer(next("班"), to: third.id, isPressed: true, ranker: ranker)
        _ = picker.tap(try need(picker.column.first))
        #expect(picker.released(ranker: ranker) == .nothing)
    }

    @Test("NR14 NR15: under a finger the first result of a tapped reading counts: the model's answer or the end of the wait", arguments: [true, false])
    func theFirstResultCounts(modelFirst: Bool) throws {
        let s = try session(owner.keys, owner.text)
        var picker = try opened(s)
        let ban = try need(picker.column.first), tapped = try need(picker.tap(ban))
        let frequent = String(try need(ban.characters.first))
        #expect(frequent != "斑", "the two results differ")
        for result in modelFirst ? [next("斑"), nil] : [nil, next("斑")] {
            #expect(picker.answer(result, to: tapped.id, isPressed: true, ranker: ranker) == .nothing)
        }
        #expect(picker.released(ranker: ranker) == .fill(NearCharacter(text: modelFirst ? "斑" : frequent, keys: "10 ")))
        #expect(picker.released(ranker: ranker) == .nothing, "once")
        #expect(picker.answer(next("斑"), to: tapped.id, isPressed: false, ranker: ranker) == .nothing)
    }

    @Test("NR14 NR15: the first result also counts when the second one comes after the finger left and before the first one was shown", arguments: [true, false])
    func theFirstResultCountsAfterTheFinger(modelFirst: Bool) throws {
        let s = try session(owner.keys, owner.text)
        var picker = try opened(s)
        let ban = try need(picker.column.first), tapped = try need(picker.tap(ban))
        let results = modelFirst ? [next("斑"), nil] : [nil, next("斑")], cells = picker.cells
        #expect(picker.answer(results[0], to: tapped.id, isPressed: true, ranker: ranker) == .nothing)
        #expect(picker.answer(results[1], to: tapped.id, isPressed: false, ranker: ranker) == .nothing)
        #expect(picker.cells == cells)
        let first = modelFirst ? "斑" : String(try need(ban.characters.first))
        #expect(picker.released(ranker: ranker) == .fill(NearCharacter(text: first, keys: "10 ")))
    }

    @Test("NR16: the table of readings is asked for only to rank a list: not for a long word, a tapped reading, a late answer or a lifted finger")
    func theTableIsBuiltOnlyWhenNeeded() throws {
        var built = 0
        func table() -> NearReadingRanker? { built += 1; return ranker }
        var picker = NearReadingPicker()
        _ = picker.open(try request(try session("ji3 iphone ji3", "我 iphone 我"), "iphone"), others: [], ranker: table())
        #expect(built == 0 && !picker.isOpen)
        let s = try session(owner.keys, owner.text)
        let question = try need(picker.open(try request(s, "92"), others: [], ranker: table()))
        #expect(built == 1)
        let tapped = try need(picker.tap(try need(picker.column.first)))
        _ = picker.answer(next("班"), to: question.id, isPressed: false, ranker: table())
        _ = picker.released(ranker: table())
        guard case .fill = picker.answer(nil, to: tapped.id, isPressed: false, ranker: table()) else { throw Missing() }
        _ = picker.answer(next("班"), to: tapped.id, isPressed: false, ranker: table())
        #expect(built == 1)
        #expect(picker.open(try request(s, "92"), others: [], ranker: nil) == nil && !picker.isOpen, "no table, no column")
    }

    @Test("NR15: after the text to the right was decoded again the lists and an answer on its way stay good; another character opens again")
    func followsTheRecompute() throws {
        let s = try session(owner.keys, owner.text)
        guard case .applied = s.applyNearReading(NearCharacter(text: "班", keys: "10 "), for: try request(s, "92"), staysWhole: true) else { throw Missing() }
        var picker = NearReadingPicker()
        let question = try need(picker.open(try request(s, "班"), others: [], ranker: ranker))
        let recompute = try need(s.inlineRecomputeRequest)
        #expect(s.applyInlineRecompute("職階去喝咖啡", for: recompute))
        #expect(s.markedText == "下班職階去喝咖啡")
        #expect(picker.follow(try request(s, "班")))
        #expect(picker.answer(next("斑"), to: question.id, isPressed: false, ranker: ranker) == .refreshed)
        guard case .applied = s.applyNearReading(try need(picker.cells.first { $0.text == "斑" }), for: try need(picker.request)) else {
            Issue.record("the request is of the new revision")
            return
        }
        #expect(!picker.follow(try request(s, "職")), "another character")
    }

    @Test("NR14 NR8: after a reading was picked nothing has to be decoded again; more keys keep the pick and Enter sends the sentence once")
    func typeOnAfterAReading() throws {
        for staysWhole in [true, false] {
            let s = try session(owner.keys, owner.text)
            guard case .applied = s.applyNearReading(NearCharacter(text: "班", keys: "10 "), for: try request(s, "92"), staysWhole: staysWhole) else { throw Missing() }
            #expect(s.markedText == "下班直接去喝咖啡")
            for ch in "ji3" { #expect(s.handle(.char(ch)).commit == nil) }
            #expect(s.markedText.hasPrefix("下班直接去喝咖啡"), "staysWhole \(staysWhole)")
            let shown = s.markedText
            #expect(s.handle(.enter).commit == shown)
            #expect(s.buffer.isEmpty && s.markedText.isEmpty)
        }
    }
}

/// Time that passes only when the test says so.
@MainActor
private final class Clock {
    private(set) var now: TimeInterval = 0
    private var due: [(at: TimeInterval, act: @MainActor () -> Void)] = []
    func after(_ delay: TimeInterval, _ act: @escaping @MainActor () -> Void) { due.append((now + delay, act)) }
    /// The main thread was busy: what is due by now has not run yet.
    func block(for seconds: TimeInterval) { now += seconds }
    /// Runs what is due, in order; without a time only the next turn.
    func run(for seconds: TimeInterval = 0) {
        let end = now + seconds
        while let i = due.indices.filter({ due[$0].at <= end }).min(by: { due[$0].at < due[$1].at }) {
            let next = due.remove(at: i)
            now = max(now, next.at)
            next.act()
        }
        now = end
    }
}

@Suite("Spec 068: fingers, answers and the clock on the open picker")
@MainActor
struct PickerGateTests {
    private let clock = Clock()
    private let gate: PickerGate
    private let log = Log()
    private final class Log { var outcomes: [NearReadingPicker.Outcome] = [], released = 0, reply: (@MainActor (Key2TextNextCharacters?) -> Void)? }
    private let ban: NearReading
    private var frequent: NearCharacter { NearCharacter(text: String(ban.characters[0]), keys: "10 ") }

    /// 「ㄅㄢ」 of 「92」 was tapped at time 0; the model has not answered.
    init() throws {
        let ranker = try sharedRanker.get(), clock = clock, log = log
        let gate = PickerGate { clock.after($0, $1) }
        gate.ranker = { ranker }
        gate.onOutcome = { if $0 != .nothing { log.outcomes.append($0) } }
        gate.onReleased = { log.released += 1 }
        let s = try session("vu8492 56ru, fm4ck4d8 zo ", "下92直接去喝咖啡")
        let open = try need(gate.near.open(try request(s, "92"), others: ["92"], ranker: ranker))
        _ = gate.near.answer(next("班愛"), to: open.id, isPressed: false, ranker: ranker)
        ban = try need(gate.near.column.first { $0.keys == "10 " })
        gate.ask(try need(gate.near.tap(ban)), limit: PickerGate.readingTimeout) { log.reply = $1 }
        self.gate = gate
    }

    @Test("NR14: the model answers in time, or the wait ends after a second; the other one changes nothing")
    func theWait() throws {
        for answers in [true, false] {
            let t = try PickerGateTests()
            t.clock.run(for: PickerGate.readingTimeout - 0.01)
            #expect(t.log.outcomes == [])
            if answers { t.log.reply?(next("斑")) }
            t.clock.run(for: 0.02)
            t.log.reply?(next("斑"))
            #expect(t.log.outcomes == [.fill(answers ? NearCharacter(text: "斑", keys: "10 ") : t.frequent)])
        }
    }

    @Test("NR14 NR15: one result came under the finger, the other between lifting it and the next turn: the first one is written, once", arguments: [true, false])
    func theTurnAfterTheFinger(modelFirst: Bool) throws {
        #expect(frequent.text != "斑", "the two results differ")
        gate.press(.cell(1))
        if modelFirst {
            log.reply?(next("斑"))
            clock.block(for: PickerGate.readingTimeout)  // the end of the wait is due before the turn after the finger
            gate.lift(.cell(1))
        } else {
            clock.run(for: PickerGate.readingTimeout)
            gate.lift(.cell(1))
            log.reply?(next("斑"))
        }
        #expect(log.outcomes == [] && log.released == 0)
        clock.run()
        #expect(log.outcomes == [.fill(modelFirst ? NearCharacter(text: "斑", keys: "10 ") : frequent)])
        #expect(log.released == 1)
        clock.run(for: 5)
        #expect(log.outcomes.count == 1 && log.released == 1)
    }

    @Test("NR15: a finger that left without a result holds nothing: the answer after it counts at once")
    func nothingCameUnderTheFinger() throws {
        gate.press(.cell(1))
        gate.lift(.cell(1))
        clock.run()
        #expect(log.outcomes == [] && log.released == 1)
        log.reply?(next("斑"))
        #expect(log.outcomes == [.fill(NearCharacter(text: "斑", keys: "10 "))])
    }

    @Test("NR15: a tap does nothing while another finger is down, whichever was tapped and whether its release is told before or after the tap",
          arguments: [true, false], [true, false])
    func aTapUnderAnotherFinger(tapsReading: Bool, releaseFirst: Bool) throws {
        let reading = PickerGate.Item.reading(keys: ban.keys), cell = PickerGate.Item.cell(1)
        let (tapped, other) = tapsReading ? (reading, cell) : (cell, reading)
        let epoch = gate.epoch
        gate.press(other)
        gate.press(tapped)
        if releaseFirst { gate.lift(tapped) }
        #expect(!gate.mayTap(tapped, epoch: epoch))
        if !releaseFirst { gate.lift(tapped) }
        log.reply?(next("斑"))
        clock.run(for: 2)
        #expect(gate.isPressed && log.outcomes == [] && log.released == 0 && gate.epoch == epoch)
        gate.lift(other)
        clock.run()
        #expect(log.outcomes == [.fill(NearCharacter(text: "斑", keys: "10 "))] && log.released == 1)
        // The last finger may tap, in both orders, and is let go of once.
        gate.press(other)
        if releaseFirst { gate.lift(other) }
        #expect(gate.mayTap(other, epoch: epoch))
        if !releaseFirst { gate.lift(other) }
        clock.run()
        #expect(log.released == 2 && !gate.isPressed)
        gate.showedNewList()
        #expect(!gate.mayTap(other, epoch: epoch), "a cell of an older list")
    }

    @Test("NR15: a tap, a press or a release told late for a cell of an older list changes nothing about the finger on the same cell of the new one")
    func anOlderListAndANewFinger() throws {
        let cell = PickerGate.Item.cell(0), old = gate.epoch
        gate.press(cell, epoch: old)
        gate.showedNewList()
        #expect(!gate.isPressed, "that cell is gone")
        gate.press(cell, epoch: gate.epoch)
        #expect(!gate.mayTap(cell, epoch: old))
        gate.lift(cell, epoch: old)
        gate.press(.cell(2), epoch: old)
        #expect(gate.isPressed)
        log.reply?(next("斑"))
        clock.run(for: 2)
        #expect(log.outcomes == [] && log.released == 0, "the new finger still holds the list")
        gate.lift(cell, epoch: gate.epoch)
        clock.run()
        #expect(!gate.isPressed && log.released == 1)
        #expect(log.outcomes == [.fill(NearCharacter(text: "斑", keys: "10 "))])
    }

    @Test("NR15: another character opened or the picker closed: a finger whose cell is gone holds nothing any more")
    func forgottenFingers() throws {
        gate.press(.cell(1))
        gate.forgetFingers()
        #expect(gate.mayTap(.cell(0)))
        gate.lift(.cell(1))
        clock.run()
        #expect(log.released == 0)
    }
}
