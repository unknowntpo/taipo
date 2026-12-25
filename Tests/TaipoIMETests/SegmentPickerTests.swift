import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoKey2Text

// Spec 069: the picker of `⌄` and the one look of the rail, without a screen. The Key2Text sentences are fixed here.

// These sessions replay the same keystrokes with independent dictionaries and drafts.
let compositionFixtureRankings = Result { try Decoder.FixtureRankings(lexicon: sharedLexicon.get()) }

private struct Missing: Error {}

private func need<T>(_ value: T?) throws -> T {
    guard let value else { throw Missing() }
    return value
}

private final class Box { var isOn = false }

/// What a chip sends (Spec 069 Behavior 5): `head`, the text before the rest, and the chip. The space between them is the
/// one on screen. A chip that starts in another script than `first`, the rest on screen, has the space of its own:
/// one next to English, none after punctuation or between two Chinese characters.
private func sentence(_ head: String, _ first: String, _ chip: String) -> String {
    func isEnglish(_ ch: Character?) -> Bool { ch?.isASCII == true }
    let core = head.trimmingCharacters(in: .whitespaces)
    guard let last = core.last, isEnglish(chip.first) != isEnglish(first.first) else { return head + chip }
    let isSpaced = (last.isLetter || last.isNumber) && (isEnglish(last) || isEnglish(chip.first))
    return core + (isSpaced ? " " : "") + chip
}

private func type(_ s: CompositionSession, _ keys: String) {
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
}

/// A session that typed `keys` and shows the first of `texts`. No personal dictionary.
/// `keepsPunctuation`: the keyboard does not (Spec 069 SH18): there a punctuation key sends the sentence.
private func session(_ keys: String, _ texts: String..., secure: Box = Box(), keepsPunctuation: Bool = true,
                     shareRankings: Bool = true) throws -> CompositionSession {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-069-\(UUID().uuidString)/user.json")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: file)
    if shareRankings { decoder.fixtureRankings = try compositionFixtureRankings.get() }
    let s = CompositionSession(decoder: decoder,
                               isLearningEnabled: { false }, punctuationStyle: { .defaults },
                               wholeSentenceKey2Text: { true }, isSecureInput: { secure.isOn }, keepPunctuationInComposition: { keepsPunctuation },
                               keepsShownTextWhileEditing: true)
    type(s, keys)
    _ = s.insertGenerated(texts, ifBuffer: s.key2TextInput)
    guard s.markedText == texts[0] else { throw Missing() }
    return s
}

/// What the character grid has without near readings (Spec 068).
private func homophones(_ s: CompositionSession, _ index: Int) throws -> [NearCharacter] {
    let grain = try need(s.inlineDraft()).grains[index]
    return SegmentCorrectionModel.rankHomophones(
        SegmentCorrectionModel.queryHomophones(of: grain.text, keys: grain.lookupKeys, lexicon: s.decoder), excluding: grain.text
    ).map { NearCharacter(text: $0.text, keys: nil) }
}

private func opened(_ s: CompositionSession, _ index: Int, _ grid: SegmentPickGrid = SegmentPickGrid()) throws -> SegmentPicker {
    var picker = SegmentPicker(grid: grid)
    guard picker.open(index, in: s, characters: try homophones(s, index)) else { throw Missing() }
    return picker
}

private extension SegmentPicker {
    func cell(_ text: String) throws -> SegmentPickCell { try #require(cells.first { $0.text == text }, "\(cells.prefix(12).map(\.text))") }
    var chosen: String { header.filter(\.isChosen).map(\.text).joined() }
    var opened: String? { header.first(where: \.isOpen)?.text }
}

/// Picks `text` in the open picker, as the keyboard does: write, then the next place.
@discardableResult
private func pick(_ text: String, _ picker: inout SegmentPicker, _ s: CompositionSession) throws -> SegmentPicker.Action {
    let cell = try picker.cell(text), endsSentence = picker.endsSentence(cell), index = try need(picker.target).grainIndex
    guard case .applied = s.applySegmentPick(cell, at: try need(picker.target)) else { throw Missing() }
    let action = SegmentPicker.actionAfterPick(in: s)
    #expect(endsSentence == (action == .sendSentence), "asked before the pick, true after it")
    switch action {
    case let .open(next): guard picker.open(next, in: s, characters: try homophones(s, next)) else { throw Missing() }
    case .stay: guard picker.open(index, in: s, characters: try homophones(s, index)) else { throw Missing() }
    case .sendSentence: break
    }
    return action
}

/// 「刪除」 in the open picker, as the keyboard does it: take back, then open the place it names.
@discardableResult
private func back(_ picker: inout SegmentPicker, _ s: CompositionSession) throws -> Int {
    let place = try need(s.stepBackInPicker(at: try need(picker.target).grainIndex))
    guard picker.open(place, in: s, characters: try homophones(s, place)) else { throw Missing() }
    return place
}

/// Locks the prefix word `text`, as a tap on the rail does.
private func lock(_ text: String, _ s: CompositionSession) throws {
    guard s.lockSegment(try need(s.segmentPrefixCandidates().first { $0.text == text })) else { throw Missing() }
}

/// Opens `index`, or throws: `#expect` cannot hold a mutating call.
private func go(_ index: Int, _ picker: inout SegmentPicker, _ s: CompositionSession, _ characters: [NearCharacter] = []) throws {
    guard picker.open(index, in: s, characters: characters) else { throw Missing() }
}

private let east = (keys: "5 fu062k72j/ vu y94s84ao6u.3g;4vu04", text: "之前的東西在那沒有上限")
private let bar = (keys: "rup wu0 vu84103cjo4", text: "今天下班會")

@Suite struct SegmentPickerTests {
    // MARK: What is offered

    @Test("SH1: 之 of 之前的東西在那沒有上限: what is on screen, longest first, the character itself, then other phrases and characters, each text once")
    func cellsInOrder() throws {
        let s = try session(east.keys, east.text)
        let picker = try opened(s, 0)
        let cells = picker.cells
        #expect(cells.prefix(4).map(\.text) == ["之前的東西在", "之前的東西", "之前的", "之"])
        #expect(cells.prefix(4).allSatisfy(\.isShown) && cells.dropFirst(4).allSatisfy { !$0.isShown })
        #expect(Set(cells.map(\.text)).count == cells.count)
        let others = cells.dropFirst(4), phrases = others.prefix(while: \.isPhrase)
        #expect(phrases.count <= CompositionSession.otherPhraseLimit && phrases.map(\.texts.count) == phrases.map(\.texts.count).sorted(by: >))
        #expect(others.dropFirst(phrases.count).allSatisfy { !$0.isPhrase })
        #expect(others.contains { $0.text == "知" })
    }

    @Test("SH2: the top changed under a finger: the touched place opens only when it still shows the same text")
    func theTouchedPlace() {
        func tokens(_ text: String) -> [InlineDraftToken] { InlineDraftToken.tokens(of: text) }
        func same(_ index: Int, _ old: String, _ new: String) -> Bool { InlineDraftToken.isSamePlace(index, from: tokens(old), to: tokens(new)) }
        #expect(same(3, "之前的東西", "知前的東西") && !same(0, "之前的東西", "知前的東西"))
        #expect(same(1, "在那沒有", "在那沒有上"), "the end grew")
        #expect(!same(1, "taipo 一下", "台北一下") && !same(2, "taipo 一下", "台北一下"))
        #expect(!same(1, "taipo 好好", "台北好好"))
        #expect(!same(2, "taipo 好好", "台北好好"), "the same text at the same number, but the other 好")
        #expect(!same(4, "之前的東西", "之前的東") && !same(5, "之前的東西", "之前的東西"))
    }

    @Test("SH1: 上 of 上限: 上線 has the same keys, and the original 上 and 上限 stay; the last character has no phrase")
    func otherPhrasesFromTheLexicon() throws {
        let s = try session(east.keys, east.text)
        let picker = try opened(s, 9)
        #expect(picker.cells.prefix(2).map(\.text) == ["上限", "上"])
        #expect(try picker.cell("上線").texts == ["上", "線"])
        let last = try opened(s, 10)
        #expect(last.cells.first?.text == "限" && last.cells.contains { $0.text == "線" })
        #expect(last.cells.allSatisfy { !$0.isPhrase })
    }

    @Test("SH1 NR4: with segment picking on, phrases stay first and single characters follow homophones -> slipped -> rare")
    func phrasesFirstThenNR4SingleCharacterOrder() throws {
        let ranker = NearReadingRanker(syllables: try sharedLexicon.get().singleCharacterSyllables())
        let s = try session("rup wu0 wu0 fu4c03cl3", "今天天氣很好")
        let draft = try need(s.inlineDraft())
        let target = try need(draft.target(at: 0))
        let req = try need(s.nearReadingRequest(for: target, touches: [
            .oneHot("r"), .oneHot("u"), Key2TextSoftKey(keys: ["p", "0"], probabilities: [0.6, 0.4], fallbackKey: "p"),
        ] + " wu0 wu0 fu4c03cl3".map { .oneHot($0) }))
        let all = Set(try sharedLexicon.get().singleCharacterSyllables().flatMap(\.characters))
        let ids = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0) })
        var row = [Float](repeating: -16, count: all.count)
        for (ch, score) in [("剪", -0.05), ("簡", -0.06), ("見", -0.07), ("檢", -0.08), ("間", -0.09), ("金", -2.0)] as [(Character, Float)] {
            row[ids[ch]!] = score
        }
        let next = Key2TextNextCharacters(logProbabilities: row, ids: ids)
        let choices = ranker.choices(for: req, next: next, others: ["今", "金", "埐"])

        var picker = SegmentPicker()
        try go(0, &picker, s, choices.characters)
        // Phrases stay before single characters (except shown after shown-phrases).
        let phrases = picker.cells.filter(\.isPhrase)
        #expect(!phrases.isEmpty && picker.cells.first?.isPhrase == true)
        let singles = picker.cells.filter { !$0.isPhrase }.map(\.text)
        #expect(singles.first == "今")
        #expect(try #require(singles.firstIndex(of: "金")) <= 3, "金 near front: \(singles.prefix(10))")
        let n = NearReadingRanker.leadingHomophoneLimit
        let m = NearReadingRanker.leadingSlippedLimit
        #expect(!singles.prefix(1 + n).contains("間"), "間 must stay behind the leading \(n) homophones")
        #expect(singles[(1 + n) ..< (1 + n + m)].contains("間"), "間 should sit in the leading \(m) slipped slots: \(singles.prefix(12))")
        // Only-characters mode drops phrases and preserves exact single-character order.
        picker.showOnlyCharacters(true)
        #expect(picker.cells.map(\.text) == singles)
    }

    @Test("SH1: the model's other sentence gives its phrase where it differs, from the open character to the end of the difference, also after a pick dropped the sentence list")
    func otherPhrasesFromTheModel() throws {
        let s = try session(east.keys, east.text, "之前的東西在哪沒有上限", "之前的東西在那沒有")
        var picker = try opened(s, 5)
        #expect(try picker.cell("在哪").isShown == false)
        #expect(!picker.cells.contains { $0.text == "在哪沒" })
        try go(0, &picker, s)
        try pick("之前的東西", &picker, s)
        #expect(s.candidates.isEmpty, "the pick fixed the draft")
        #expect(picker.opened == "在")
        #expect(picker.cells.contains { $0.text == "在哪" })
    }

    @Test("SH1: words, spaces and punctuation: a phrase keeps the space around an English word and never crosses punctuation")
    func mixedPhrases() throws {
        let s = try session("taipo u vu84", "taipo 一下")
        #expect(try opened(s, 0).cells.prefix(2).map(\.text) == ["taipo 一下", "taipo"])
        let p = try session("rup wu0 ", "今天")
        _ = p.handle(.punctuation(","))
        type(p, "vu84103")
        _ = p.insertGenerated(["下班"], ifBuffer: p.key2TextInput)
        #expect(p.markedText == "今天,下班")
        #expect(try opened(p, 0).cells.prefix(2).map(\.text) == ["今天", "今"])
    }

    @Test("SH1: keys without tones still give the word on screen and another one")
    func slippedKeys() throws {
        let s = try session("g;vu0", "上限")
        let picker = try opened(s, 0)
        #expect(picker.cells.first?.text == "上限")
        #expect(picker.cells.contains { $0.texts.count == 2 && !$0.isShown })
    }

    // MARK: The top

    @Test("SH2: a tap on any character of the top opens it, forwards and back; punctuation and a place outside open nothing and change nothing")
    func jump() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        let revision = s.draftRevision
        try go(10, &picker, s, try homophones(s, 10))
        #expect(picker.opened == "限")
        try go(3, &picker, s)
        #expect(picker.opened == "東")
        let outside = [picker.open(11, in: s, characters: []), picker.open(-1, in: s, characters: [])]
        #expect(outside == [false, false])
        #expect(picker.opened == "東" && picker.header.map(\.text).joined() == east.text)
        #expect(s.draftRevision == revision && s.markedText == east.text, "a jump writes nothing")

        let p = try session("rup wu0 ", "今天")
        _ = p.handle(.punctuation(","))
        type(p, "vu84103")
        _ = p.insertGenerated(["下班"], ifBuffer: p.key2TextInput)
        var other = try opened(p, 0)
        let onPunctuation = other.open(2, in: p, characters: [])
        #expect(!onPunctuation && other.opened == "今")
        #expect(other.header.map(\.isEditable) == [true, true, false, true, true])
    }

    @Test("SH2: 上限 → 上線 from the top: only the last character changes, nothing before it is picked again")
    func jumpToTheEnd() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 10)
        let action = try pick("線", &picker, s)
        #expect(action == .sendSentence)
        #expect(s.markedText == "之前的東西在那沒有上線" && s.buffer == east.keys)
        #expect(s.handle(.enter).commit == "之前的東西在那沒有上線")
    }

    @Test("SH3: the top tells the picked part, the open one and the rest apart, also for text that stayed the same and for a part locked on the rail")
    func headerStates() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        #expect(picker.chosen == "" && picker.opened == "之")
        try pick("之前的", &picker, s)
        #expect(picker.chosen == "之前的" && picker.opened == "東")
        try go(1, &picker, s)
        #expect(picker.opened == "前" && picker.chosen == "之前的", "open and picked")

        let l = try session(east.keys, east.text)
        try lock("之前的東西", l)
        #expect(try opened(l, 5).chosen == "之前的東西")
    }

    // MARK: Pages

    @Test("SH4: 16 cells of one column are one page of 4 × 4, 17 are two; nothing is lost or repeated; turning stops at both ends")
    func pages() throws {
        let grid = SegmentPickGrid()
        #expect(grid.pages([]) == [[]])
        #expect(grid.pages([String](repeating: "字", count: 16)).map(\.count) == [4])
        let two = grid.pages([String](repeating: "字", count: 17))
        #expect(two.map(\.count) == [4, 1] && two.flatMap { $0.flatMap { $0 } } == Array(0 ..< 17))

        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        #expect(picker.pageCount > 1)
        picker.turnPage(by: -1)
        #expect(picker.pageIndex == 0)
        var seen = picker.rows.flatMap { $0 }
        while picker.pageIndex < picker.pageCount - 1 {
            picker.turnPage(by: 1)
            seen += picker.rows.flatMap { $0 }
        }
        #expect(seen == picker.cells)
        picker.turnPage(by: 1)
        #expect(picker.pageIndex == picker.pageCount - 1)
        try go(1, &picker, s)
        #expect(picker.pageIndex == 0, "another character starts on page 1")
        try go(0, &picker, s, try homophones(s, 0))
        picker.turnPage(by: 1)
        try go(0, &picker, s, try homophones(s, 0))
        #expect(picker.pageIndex == 1, "the same character opened again keeps the page")
        try go(0, &picker, s)
        #expect(picker.pageIndex == picker.pageCount - 1, "a shorter list keeps it inside")
    }

    @Test("SH4: a cell is as wide as its text: 3 characters take one column, 4 take two; a cell that does not fit moves to the next row whole",
          arguments: [("前", 1), ("之前的", 1), ("之前的東", 2), ("之前的東西", 2), ("threads", 2), ("thread", 1), ("週末我們在家看 netflix", 4)])
    func widths(text: String, columns: Int) {
        let grid = SegmentPickGrid()
        #expect(grid.width(of: text) == columns)
        let rows = grid.pages(["前", "前", "前", text])[0]
        #expect(rows == (columns == 1 ? [[0, 1, 2, 3]] : [[0, 1, 2], [3]]))
    }

    @Test("SH4: the model's answer may shorten the list: the page stays inside it")
    func pageStaysInside() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        picker.turnPage(by: 99)
        #expect(picker.pageIndex > 0)
        picker.setCharacters([])
        #expect(picker.pageIndex == 0 && picker.rows.flatMap { $0 } == picker.cells)
    }

    @Test("SH8: only characters: no phrase, the character itself first; it stays on for the next character and is off after closing")
    func onlyCharacters() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        #expect(picker.cells.contains { $0.isPhrase })
        picker.turnPage(by: 1)
        picker.showOnlyCharacters(true)
        #expect(picker.pageIndex == 0 && picker.cells.first?.text == "之" && picker.cells.allSatisfy { !$0.isPhrase })
        try pick("之", &picker, s)
        #expect(picker.opened == "前" && picker.showsOnlyCharacters && picker.cells.allSatisfy { !$0.isPhrase })
        picker.showOnlyCharacters(false)
        #expect(picker.cells.contains { $0.isPhrase })
        picker.showOnlyCharacters(true)
        picker.close()
        #expect(!picker.showsOnlyCharacters)
    }

    // MARK: Picking

    @Test("SH5: phrase by phrase to the end: nothing leaves the draft before the last one, then the sentence goes once")
    func lockUntilTheEnd() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        let first = try pick("之前的東西", &picker, s)
        #expect(first == .open(5))
        #expect(s.markedText == east.text && s.buffer == east.keys && picker.chosen == "之前的東西")
        while picker.opened != "上" {
            let shown = try need(picker.cells.first).text
            guard case .open = try pick(shown, &picker, s) else { Issue.record("sent early at \(shown)"); return }
            #expect(s.markedText == east.text && s.buffer == east.keys)
        }
        let last = try pick("上線", &picker, s)
        #expect(last == .sendSentence)
        #expect(s.handle(.enter).commit == "之前的東西在那沒有上線")
        #expect(s.buffer.isEmpty && s.handle(.enter).commit == nil)
    }

    @Test("SH5: a jump back: after the change the first place not picked yet opens; with everything to the right picked the place stays and nothing is sent")
    func jumpBack() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        for text in ["之前的", "東西", "在那"] { try pick(text, &picker, s) }
        #expect(picker.opened == "沒")
        try go(0, &picker, s, try homophones(s, 0))
        let again = try pick("之前的", &picker, s)
        #expect(again == .open(7) && picker.opened == "沒")

        let t = try session(east.keys, east.text)
        picker = try opened(t, 10)
        #expect(try pick("限", &picker, t) == .sendSentence, "the keyboard could not send here, for example")
        try go(5, &picker, t)
        try pick("在那", &picker, t)
        #expect(picker.opened == "沒")
        while picker.opened != "在" && picker.opened != "上" { try pick(try need(picker.cells.first { !$0.isPhrase }).text, &picker, t) }
        let last = try pick("上", &picker, t)
        #expect(last == .stay && picker.opened == "上", "限 was picked before")
        try go(5, &picker, t, try homophones(t, 5))
        #expect(try pick("再", &picker, t) == .stay)
        #expect(picker.opened == "再" && t.markedText == "之前的東西再那沒有上限" && t.buffer == east.keys)
    }

    @Test("SH5: with punctuation or an unfinished syllable after it the last character that can be changed sends nothing")
    func stay() throws {
        let s = try session("rup wu0 ", "今天")
        _ = s.handle(.punctuation(","))
        var picker = try opened(s, 0)
        let action = try pick("今天", &picker, s)
        #expect(action == .stay)
        #expect(s.markedText == "今天,")

        let t = try session("rup wu0 ", "今天")
        type(t, "u.")
        let grains = try need(t.inlineDraft()).grains
        #expect(grains.count > 2 && grains.dropFirst(2).allSatisfy { !$0.isEditable }, "\(grains.map(\.text))")
        var open = try opened(t, 0)
        let unfinished = try pick("今天", &open, t)
        #expect(unfinished == .stay)
        type(t, "3")
        #expect(t.buffer == "rup wu0 u.3" && t.markedText.hasPrefix("今天"))
    }

    @Test("SH7: a phrase is one edit: the revision goes up by 1, the keys stay, one undo takes back all of it and the lock before it")
    func oneEdit() throws {
        let s = try session(east.keys, east.text)
        try lock("之前的東西", s)
        var picker = try opened(s, 9)
        let revision = s.draftRevision
        try pick("上線", &picker, s)
        #expect(s.draftRevision == revision + 1 && s.markedText == "之前的東西在那沒有上線" && s.buffer == east.keys)
        #expect(s.segmentLockCount == 2, "the pick is a step of its own")
        #expect(s.undoInlineEdit()?.text == east.text)
        #expect(s.segmentLockCount == 1 && s.buffer == east.keys)
        #expect(s.undoInlineEdit() == nil)
        #expect(try opened(s, 9).chosen == "之前的東西")
    }

    @Test("SH7: the right side is decoded again after a phrase: the picked characters stay, the rest may change, one undo takes both back")
    func recompute() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 10)
        _ = try pick("線", &picker, s)
        try go(0, &picker, s)
        try pick("之前的東西", &picker, s)
        let request = try need(s.inlineRecomputeRequest)
        #expect(request.prefix == "之前的東西" && request.keys == east.keys)
        #expect(!s.applyInlineRecompute("再那沒有上限", for: request), "限 was picked as 線")
        #expect(s.applyInlineRecompute("再那沒有上線", for: request))
        #expect(s.markedText == "之前的東西再那沒有上線")
        _ = s.undoInlineEdit()
        #expect(s.markedText == "之前的東西在那沒有上線")
    }

    @Test("SH7: another phrase never changes a character further right that the user picked; the phrase on screen may cover it")
    func pickedCharactersStay() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 10)
        _ = try pick("限", &picker, s)
        try go(9, &picker, s, try homophones(s, 9))
        #expect(picker.cells.contains { $0.text == "上限" } && !picker.cells.contains { $0.text == "上線" })
    }

    @Test("SH7: the trial goes off after a phrase: no step is left, and Backspace takes the keys after the phrase and never the phrase, also in a sentence the keys do not split",
          arguments: [(east.keys, east.text, 5, "在那"), ("g;vu0y9s84", "上限在那", 0, "上限"),
                      ("vu8492 56ru, fm4ck4d8 zo ", "下92直接去喝咖啡", 2, "直接")])
    func backspace(keys: String, text: String, index: Int, phrase: String) throws {
        let s = try session(keys, text)
        var picker = try opened(s, index)
        try pick(phrase, &picker, s)
        #expect(s.endSegmentLocks() && s.segmentLockCount == 0 && s.markedText == text)
        let grains = try need(s.inlineDraft()).grains[..<(index + phrase.count)]
        let end = try need(grains.last).keyRange.upperBound
        let kept = grains.map(\.text).joined()
        while s.buffer.utf8.count > end {
            _ = s.handle(.backspace)
            #expect(s.markedText.hasPrefix(kept), "\(s.buffer): \(s.markedText)")
        }
        #expect(s.markedText == kept)
        type(s, "ji3")
        #expect(s.markedText.hasPrefix(kept))
    }

    // MARK: 「刪除」

    @Test("SH16: 之前的, 東西, then 刪除 at 在: 東 opens again with every key still there; then 之; with nothing left to take back the last key goes")
    func stepBack() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        try pick("之前的", &picker, s)
        try pick("東西", &picker, s)
        #expect(picker.opened == "在" && s.lockedText == "之前的東西")
        #expect(try back(&picker, s) == 3)
        #expect(picker.opened == "東" && picker.chosen == "之前的" && s.lockedText == "之前的")
        #expect(s.markedText == east.text && s.buffer == east.keys && !s.canUndoInlineEdit)
        #expect(try back(&picker, s) == 0)
        #expect(picker.chosen == "" && s.lockedText == nil && s.markedText == east.text && s.buffer == east.keys)
        #expect(s.candidates.first?.text == east.text, "an ordinary draft again")
        #expect(try back(&picker, s) == 0)
        #expect(s.buffer == String(east.keys.dropLast()))
    }

    @Test("SH16: a lock on the rail and a pick are taken back in their order, latest first; the Backspace key does the same; keys typed later go first")
    func stepBackInOrder() throws {
        let s = try session(east.keys, east.text)
        try lock("之前的東西", s)
        var picker = try opened(s, 9)
        try pick("上線", &picker, s)
        type(s, "ji3")
        let typed = s.markedText
        #expect(typed.hasPrefix("之前的東西在那沒有上線") && typed != "之前的東西在那沒有上線")
        #expect(s.segmentForcedDecodeRequest?.prefix == "之前的東西在那沒有上線", "the model continues from the pick")
        picker = try opened(s, 0)
        for left in [2, 1, 0] {
            #expect(try back(&picker, s) == 0, "a key goes, the open place stays")
            #expect(s.buffer.utf8.count == east.keys.utf8.count + left)
        }
        #expect(s.markedText == "之前的東西在那沒有上線" && s.segmentLockCount == 2)
        _ = s.handle(.backspace)
        #expect(s.markedText == east.text && s.buffer == east.keys && s.segmentLockCount == 1 && s.lockedText == "之前的東西")
        #expect(try back(&picker, s) == 0)
        #expect(s.segmentLockCount == 0 && s.lockedText == nil && s.buffer == east.keys)
    }

    @Test("SH16: another reading with its keys and touches, the right side decoded again, keys typed and deleted: each 刪除 brings back exactly the step before")
    func stepBackOverReadings() throws {
        let keys = "vu8492 56ru, fm4ck4d8 zo ", new = "vu8410 56ru, fm4ck4d8 zo "
        let s = try session(keys, "下92直接去喝咖啡")
        let touches = keys.map { $0 == " " ? Key2TextSoftKey.oneHot($0) : Key2TextSoftKey(keys: [$0, "-"], probabilities: [0.8, 0.2], fallbackKey: $0) }
        var picker = try opened(s, 0)
        try pick("下", &picker, s)
        #expect(picker.opened == "92" && s.lockedText == "下")
        try go(1, &picker, s, [NearCharacter(text: "班", keys: "10 ")])
        let target = try need(picker.target), near = try need(s.nearReadingRequest(for: target, touches: touches))
        guard case .applied = s.applySegmentPick(try picker.cell("班"), at: target, near: near) else { throw Missing() }
        let changed = try need(s.draftTouches)
        #expect(s.buffer == new && changed.keys == new && s.lockedText == "下班")
        #expect(s.applyInlineRecompute("職接去喝咖啡", for: try need(s.inlineRecomputeRequest)))
        #expect(s.markedText == "下班職接去喝咖啡" && s.lockedText == "下班" && s.draftTouches == changed)

        try go(2, &picker, s, [NearCharacter(text: "直", keys: nil)])
        try pick("直", &picker, s)
        #expect(s.lockedText == "下班直" && s.draftTouches == nil)
        #expect(try back(&picker, s) == 2)
        #expect(s.markedText == "下班職接去喝咖啡" && s.lockedText == "下班" && s.buffer == new)
        #expect(s.draftTouches == nil, "the keys did not change: the keyboard keeps its touches")

        type(s, "ji")
        for _ in 0 ..< 2 { _ = s.handle(.backspace) }
        #expect(s.markedText == "下班職接去喝咖啡" && s.buffer == new && s.lockedText == "下班", "the decoded right side, not the one before it")
        try go(3, &picker, s)
        #expect(try back(&picker, s) == 1)
        #expect(s.markedText == "下92直接去喝咖啡" && s.buffer == keys && s.lockedText == "下")
        #expect(s.draftTouches == DraftTouches(keys: keys, softKeys: touches))
        #expect(try back(&picker, s) == 0)
        #expect(s.markedText == "下92直接去喝咖啡" && s.buffer == keys && s.lockedText == nil && s.draftTouches == nil)
    }

    @Test("SH16: two locks on the rail: 刪除 in the picker opens where the last one started; a phrase without a lock is forced for the keys after it")
    func stepBackToTheSecondLock() throws {
        let s = try session(east.keys, east.text)
        try lock("之前的東西", s)
        try lock("在那", s)
        var picker = try opened(s, 7)
        #expect(try back(&picker, s) == 5)
        #expect(picker.opened == "在" && s.lockedText == "之前的東西" && s.buffer == east.keys)
        #expect(try back(&picker, s) == 0)

        let t = try session(east.keys, east.text)
        picker = try opened(t, 0)
        try pick("之前的東西", &picker, t)
        type(t, "ji3")
        #expect(t.segmentForcedDecodeRequest?.prefix == east.text)
    }

    @Test("SH16: 復原 and 刪除 mixed: 復原 takes the last pick back and leaves the step before it for 刪除; after 刪除 there is no 復原")
    func undoAndStepBack() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 0)
        try pick("之前的", &picker, s)
        try pick("東西", &picker, s)
        #expect(s.undoInlineEdit()?.text == east.text)
        #expect(s.lockedText == "之前的" && s.segmentLockCount == 1 && s.buffer == east.keys)
        try go(3, &picker, s)
        #expect(try back(&picker, s) == 0)
        #expect(s.lockedText == nil && s.segmentLockCount == 0 && s.buffer == east.keys)
        #expect(!s.canUndoInlineEdit && s.undoInlineEdit() == nil)
        #expect(try back(&picker, s) == 0)
        #expect(s.buffer == String(east.keys.dropLast()))
    }

    @Test("SH16: 78 characters picked one by one: the last 64 can be taken back, then Backspace deletes keys and the older picks stay")
    func manySteps() throws {
        let keys = String(repeating: "u4", count: 78)
        func pick(_ places: Range<Int>, _ s: CompositionSession) throws {
            for i in places {
                let target = try need(s.inlineDraft()?.target(at: i))
                guard case .applied = s.applyInlineEdit(target, .replaceRun([i == 3 ? "意" : "義"]), staysWhole: true) else { throw Missing() }
            }
        }
        // A clause of 142 keys goes to the text field with the next key (Spec 043 Behavior 10): 70 characters, 13 picks,
        // then the other 8 characters, so the last 64 picks are all made on the 156 keys.
        let s = try session(String(keys.prefix(140)), String(repeating: "義", count: 70))
        let before = memoryInUse()
        try pick(0 ..< 13, s)
        type(s, String(keys.dropFirst(140)))
        _ = s.insertGenerated([String(repeating: "義", count: 8)], ifBuffer: s.key2TextInput)
        guard s.buffer == keys else { throw Missing() }
        try pick(13 ..< 77, s)
        let shown = s.markedText
        let kept = memoryInUse() - before
        print("[SH16] \(s.segmentLockCount) steps, \(keys.count) keys, keep \(kept / 1024) KB")
        #expect(kept < 8 * 1024 * 1024, "the limit of Spec 062 SP16")
        #expect(s.segmentLockCount == CompositionSession.maxSegmentLocks && s.lockedText?.count == 77)
        type(s, "u4u4")
        _ = s.insertGenerated(["義義"], ifBuffer: s.key2TextInput)
        #expect(!s.allSegmentPrefixes.isEmpty, "picks do not use up the 64 locks")
        for _ in 0 ..< 4 { _ = s.handle(.backspace) }
        #expect(s.buffer == keys && s.markedText == shown)
        for left in (0 ..< 64).reversed() {
            _ = s.handle(.backspace)
            #expect(s.segmentLockCount == left && s.buffer == keys)
        }
        #expect(s.markedText == shown && s.lockedText == nil, "nothing to take back, no label")
        #expect(s.currentDisplayCandidates.first?.count == 65, "the first 13 are still picked: the rail starts at the 14th")
        #expect(!s.segmentPrefixCandidates().isEmpty)
        type(s, "u4")
        #expect(s.currentDisplayCandidates.first?.count == 66, "not only the new character")
        _ = s.handle(.backspace)
        _ = s.handle(.backspace)
        #expect(s.buffer == keys && s.markedText == shown)
        _ = s.handle(.backspace)
        #expect(s.buffer == String(keys.dropLast()) && s.markedText.hasPrefix("義義義意"))
    }

    @Test("SH16: with the trial on Backspace decodes only the character that lost its key: a character confirmed to the right of a changed one stays, also when its step is too old")
    func confirmedCharactersStayAfterTheLastStep() throws {
        let s = try session(east.keys, east.text)
        func pick(_ index: Int, _ text: String) throws {
            let target = try need(s.inlineDraft()?.target(at: index))
            let request = try need(s.nearReadingRequest(for: target))
            guard case .applied = s.applyNearReading(NearCharacter(text: text, keys: nil), for: request, staysWhole: true) else { throw Missing() }
        }
        try pick(5, "在")
        // 66 steps in all: the first two, 在 and the first 知, are too old to be taken back.
        for i in 0 ..< 65 { try pick(0, i.isMultiple(of: 2) ? "知" : "之") }
        for _ in 0 ..< 64 { _ = s.handle(.backspace) }
        #expect(s.segmentLockCount == 0 && s.buffer == east.keys && s.markedText == "知前的東西在那沒有上限")
        _ = s.handle(.backspace)
        #expect(s.buffer == String(east.keys.dropLast()) && s.markedText.hasPrefix("知前的東西在那沒有上"), "\(s.markedText)")
        let forced = try need(s.segmentForcedDecodeRequest)
        #expect(forced.prefix.hasPrefix("知前的東西在"), "\(forced.prefix)")
    }

    /// Bytes of heap memory in use.
    private func memoryInUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    @Test("SH16: an edit with the trial off is no step: Backspace deletes a key and there is no label")
    func noStepWithTheTrialOff() throws {
        let s = try session(east.keys, east.text)
        guard case .applied = s.applyInlineEdit(try need(s.inlineDraft()?.target(at: 0)), .replace("知")) else { throw Missing() }
        #expect(s.segmentLockCount == 0 && s.lockedText == nil)
        _ = s.handle(.backspace)
        #expect(s.buffer == String(east.keys.dropLast()) && s.markedText.hasPrefix("知前的東西"))
    }

    @Test("SH7: a character with other keys (Spec 068) and its touches come back with one undo; a phrase after it leaves the keys alone")
    func nearReadings() throws {
        let keys = "vu8492 56ru, fm4ck4d8 zo "
        let s = try session(keys, "下92直接去喝咖啡")
        let touches = keys.map { $0 == " " ? Key2TextSoftKey.oneHot($0) : Key2TextSoftKey(keys: [$0, "-"], probabilities: [0.8, 0.2], fallbackKey: $0) }
        var picker = SegmentPicker()
        try go(1, &picker, s, [NearCharacter(text: "92", keys: nil), NearCharacter(text: "班", keys: "10 ")])
        #expect(picker.cells.filter { !$0.isPhrase }.map(\.text) == ["92", "班"])
        let target = try need(picker.target), near = try need(s.nearReadingRequest(for: target, touches: touches))
        guard case .applied = s.applySegmentPick(try picker.cell("班"), at: target, near: near) else { throw Missing() }
        #expect(s.markedText == "下班直接去喝咖啡" && s.buffer == "vu8410 56ru, fm4ck4d8 zo ")
        _ = s.undoInlineEdit()
        #expect(s.markedText == "下92直接去喝咖啡" && s.draftTouches == DraftTouches(keys: keys, softKeys: touches))

        try go(2, &picker, s)
        try pick("直接", &picker, s)
        #expect(s.buffer == keys && s.draftTouches == nil)
    }

    @Test("SH7: the phrases follow the new keys after a reading was written, and none shows while a tapped one waits")
    func phrasesFollowTheReading() throws {
        let s = try session("vu8492 ", "下92")
        var picker = SegmentPicker()
        try go(1, &picker, s)
        let near = try need(s.nearReadingRequest(for: try need(picker.target)))
        guard case .applied = s.applyNearReading(NearCharacter(text: "班", keys: "10 "), for: near) else { throw Missing() }
        try go(0, &picker, s)
        #expect(picker.cells.first?.text == "下班")
        picker.setCharacters([NearCharacter(text: "嚇", keys: "vu84")], keepsPhrases: false)
        #expect(picker.cells.map(\.text) == ["下", "嚇"])
    }

    // MARK: Failure

    @Test("SH9: after a key, a pick or an undo the old cell writes nothing; nor does a run that does not fit")
    func stale() throws {
        let s = try session(east.keys, east.text)
        let picker = try opened(s, 0), target = try need(picker.target), cell = try picker.cell("之前的")
        type(s, "j")
        let shown = s.markedText
        #expect(s.applySegmentPick(cell, at: target) == .stale && s.markedText == shown)

        let u = try session(east.keys, east.text)
        var again = try opened(u, 0)
        let first = try need(again.target)
        try pick("之前的", &again, u)
        let second = try need(again.target)
        #expect(u.applySegmentPick(cell, at: first) == .stale, "a pick")
        _ = u.undoInlineEdit()
        #expect(u.applySegmentPick(cell, at: first) == .stale && u.applySegmentPick(cell, at: second) == .stale, "an undo")
        #expect(u.markedText == east.text && u.buffer == east.keys)

        let t = try session(east.keys, east.text)
        let now = try need(try opened(t, 9).target)
        for texts in [["上", "限", "了"], ["上", "限制"], ["", "限"], ["上", "x"]] {
            #expect(t.applyInlineEdit(now, .replaceRun(texts)) == .stale, "\(texts)")
        }
        #expect(t.applyInlineEdit(now, .replaceRun([])) == .invalid)
        #expect(t.markedText == east.text && t.buffer == east.keys && !t.canUndoInlineEdit)
    }

    @Test("SH9: under Secure Input nothing opens and nothing is written")
    func secure() throws {
        let box = Box()
        let s = try session(east.keys, east.text, secure: box)
        var picker = try opened(s, 0)
        let cell = try picker.cell("之前的"), target = try need(picker.target)
        box.isOn = true
        #expect(s.applySegmentPick(cell, at: target) == .invalid)
        let isOpened = picker.open(1, in: s, characters: [])
        #expect(!isOpened)
        #expect(s.stepBackInPicker(at: 0) == nil)
        box.isOn = false
        #expect(s.markedText == east.text && s.buffer == east.keys, "刪除 in the picker did nothing")
        picker.close()
        #expect(picker.cells.isEmpty && picker.header.isEmpty && picker.target == nil && picker.rows.isEmpty)
    }

    @Test("SH9: other keys drop the model's sentences that were kept")
    func sentencesBelongToTheKeys() throws {
        let s = try session(east.keys, east.text, "之前的東西在哪沒有上限")
        var picker = try opened(s, 5)
        #expect(picker.cells.contains { $0.text == "在哪" })
        _ = try pick("在那", &picker, s)
        #expect(try back(&picker, s) == 5)
        #expect(picker.cells.contains { $0.text == "在哪" }, "the keys are the same")
        try back(&picker, s)
        #expect(s.buffer == String(east.keys.dropLast()))
        #expect(!picker.cells.contains { $0.text == "在哪" })
    }

    // MARK: The window of the top

    @Test("SH6: 週末我們在家看 netflix 配鹹酥雞: the open character is always whole, the left edge is the edge of a character, and netflix is whole or not there")
    func window() {
        let texts = ["週", "末", "我", "們", "在", "家", "看", "netflix", "配", "鹹", "酥", "雞"]
        let widths = texts.map { $0 == "netflix" ? 72.0 : 24.0 }
        var window: SegmentHeaderWindow?
        for open in texts.indices {
            let next = SegmentHeaderWindow.make(widths: widths, open: open, viewport: 200, previous: window)
            #expect(next.whole.contains(open), "\(texts[open])")
            #expect(next.offset == widths[..<next.whole.lowerBound].reduce(0, +))
            #expect(next.whole.map { widths[$0] }.reduce(0, +) <= 200)
            if let window, window.whole.contains(open), open + 1 < texts.count, window.whole.contains(open + 1) {
                #expect(next == window, "no jump while the next one is visible")
            }
            window = next
        }
        let end = SegmentHeaderWindow.make(widths: widths, open: 11, viewport: 200)
        #expect(end.whole.upperBound == 12 && end.whole.lowerBound == 6, "the end of the sentence fills the screen")
        #expect(SegmentHeaderWindow.make(widths: widths, open: 0, viewport: 1000).whole == 0 ..< 12)
    }

    @Test("SH6: a word wider than the screen starts at the left edge; no width or no open unit shows nothing")
    func wideWord() {
        let window = SegmentHeaderWindow.make(widths: [24, 300, 24], open: 1, viewport: 200)
        #expect(window == SegmentHeaderWindow(whole: 1 ..< 2, offset: 24))
        #expect(SegmentHeaderWindow.make(widths: [], open: 0, viewport: 200).whole.isEmpty)
    }
}

@Suite struct CandidateRailTests {
    private func prefix(_ text: String, inside: Bool = false, homophone: Bool = false) -> SegmentPrefixCandidate {
        SegmentPrefixCandidate(text: text, tailText: "", keyCount: 1, replacesFirstCharacter: homophone, isInsideWord: inside, revision: 0)
    }

    @Test("CR1: VoiceOver distinguishes sending an alternate from locking a prefix")
    func oneLook() {
        let shown = "今天下班之後可以一起去 bar"
        let another = "今天下班之後可以一起去吧"
        let rail = RailCandidate.list(sentences: [shown, another], shown: shown,
                                      prefixes: ["今天下班之後", "今天下班", "今天"].map { prefix($0) }
                                          + [prefix("今", inside: true), prefix("金", homophone: true)],
                                      isTrialOn: true)
        #expect(rail.first { $0.text == "今天" }?.accessibilityLabel == "鎖住「今天」")
        #expect(rail.first { $0.text == "金" }?.accessibilityLabel == "第一個字改成「金」並鎖住")
        #expect(rail.last?.accessibilityLabel == "送出「今天下班之後可以一起去吧」")
    }

    @Test("CR2: prefix words, the first character, homophones, English fixes, then different sentences")
    func order() {
        let rail = RailCandidate.list(sentences: ["今天下班會", "今天下班", "今天下班回"], shown: "今天下班會",
                                      prefixes: [prefix("今天下班"), prefix("今天"), prefix("今", inside: true), prefix("金", homophone: true)],
                                      fixes: ["bar"], isTrialOn: true)
        #expect(rail.map(\.text) == ["今天下班", "今天", "今", "金", "bar", "今天下班回"])
        #expect(rail.map(\.action) == [.prefix(0), .prefix(1), .prefix(2), .prefix(3), .fix(0), .sentence(2)])
    }

    @Test("CR2: duplicate English fixes and the displayed sentence do not add chips", arguments: [false, true])
    func noTextTwice(trial: Bool) {
        let rail = RailCandidate.list(sentences: ["hell", "help"], shown: "hell", prefixes: [],
                                      fixes: ["hell", "help", "hello"], isTrialOn: trial)
        #expect(rail.map(\.text) == ["help", "hello"])
        #expect(rail.map(\.action) == (trial ? [.fix(1), .fix(2)] : [.sentence(1), .fix(2)]))
    }

    @Test("CR2: when the only candidate is already marked, both modes leave the strip empty", arguments: [false, true])
    func onlyCandidateIsAlreadyShown(trial: Bool) {
        #expect(RailCandidate.list(sentences: ["限"], shown: "限", prefixes: [], isTrialOn: trial).isEmpty)
    }

    /// About the width of the 15 pt system font.
    private func measure(_ text: String) -> Double { text.reduce(0) { $0 + ($1 == " " ? 4 : $1 == "✓" ? 13 : $1.isASCII ? 8 : 15) } }

    @Test("CR3: 「✓ 之前的東西」 shows every locked part; keys typed later change nothing; Backspace takes those keys, then the last lock: shorter, then gone")
    func lockedLabel() throws {
        let s = try session(east.keys, east.text)
        #expect(s.lockedText == nil && RailLockedLabel(lockedText: s.lockedText) == nil)
        try lock("之前的東西", s)
        let label = try need(RailLockedLabel(lockedText: s.lockedText))
        #expect(label.shown(within: 200, measure: measure) == "✓ 之前的東西" && label.accessibilityLabel == "已鎖住：之前的東西")
        #expect(s.candidates.first?.text == "在那沒有上限")
        try lock("在那", s)
        #expect(s.lockedText == "之前的東西在那")
        type(s, "ji3")
        #expect(s.lockedText == "之前的東西在那")
        for _ in 0 ..< 3 { _ = s.handle(.backspace) }
        #expect(s.buffer == east.keys && s.lockedText == "之前的東西在那", "the keys typed after the lock go first")
        _ = s.handle(.backspace)
        #expect(s.lockedText == "之前的東西" && s.markedText == east.text)
        _ = s.handle(.backspace)
        #expect(s.lockedText == nil && s.markedText == east.text && s.buffer == east.keys)
    }

    @Test("CR3: the label goes when the sentence is sent, the trial is switched off or the field is secure, also after a pick in the picker",
          arguments: ["send", "off", "secure"], [false, true])
    func lockedLabelEnds(how: String, picks: Bool) throws {
        let box = Box()
        let s = try session("taipo u vu84", "taipo 一下", secure: box)
        try lock("taipo", s)
        #expect(s.lockedText == "taipo", "without the space after it")
        if picks {
            var picker = try opened(s, 1)
            try pick("一下", &picker, s)
            #expect(s.lockedText == "taipo 一下")
        }
        switch how {
        case "send": #expect(s.handle(.enter).commit == "taipo 一下")
        case "off": #expect(s.endSegmentLocks())
        default: box.isOn = true
        }
        #expect(s.lockedText == nil)
    }

    @Test("CR3: a locked part changed in the picker: the label stays with the new text; Backspace and 復原 each bring the old text back, with the lock")
    func lockedLabelFollowsAChange() throws {
        let s = try session(east.keys, east.text)
        try lock("之前的東西", s)
        for undoes in [true, false] {
            var picker = try opened(s, 0)
            try pick("知", &picker, s)
            #expect(s.lockedText == "知前的東西" && s.segmentLockCount == 2 && picker.opened == "在")
            if undoes { _ = s.undoInlineEdit() } else { _ = s.handle(.backspace) }
            #expect(s.lockedText == "之前的東西" && s.segmentLockCount == 1 && s.buffer == east.keys)
        }
        _ = s.handle(.backspace)
        #expect(s.lockedText == nil && s.buffer == east.keys && s.markedText == east.text)
    }

    @Test("CR3: picked in the picker, the label is the same as after a lock on the rail; the label is the run around the last step, also away from the start of the sentence, and no pick changes later")
    func lockedLabelAroundTheLastStep() throws {
        let s = try session(east.keys, east.text)
        var picker = try opened(s, 10)
        try pick("線", &picker, s)
        #expect(s.lockedText == "線" && s.segmentLockCount == 1)
        try go(0, &picker, s)
        try pick("之前的東西", &picker, s)
        #expect(s.lockedText == "之前的東西")
        #expect(!s.applyInlineRecompute("再那沒有上限", for: try need(s.inlineRecomputeRequest)), "線 was picked")
        #expect(s.applyInlineRecompute("再那沒有上線", for: try need(s.inlineRecomputeRequest)))
        #expect(s.lockedText == "之前的東西" && s.markedText == "之前的東西再那沒有上線")
        try go(5, &picker, s)
        for _ in 5 ..< 10 { try pick(try need(picker.cells.first { !$0.isPhrase }).text, &picker, s) }
        #expect(s.lockedText == s.markedText, "the gap is closed: 線 is part of it now")
    }

    @Test("CR3: 之前的, then a jump to 沒有: the label is 沒有, what 刪除 takes back; then it is 之前的 again; 復原 does the same")
    func lockedLabelAfterAJump() throws {
        for undoes in [false, true] {
            let s = try session(east.keys, east.text)
            var picker = try opened(s, 0)
            try pick("之前的", &picker, s)
            try go(7, &picker, s, try homophones(s, 7))
            try pick("沒有", &picker, s)
            #expect(s.lockedText == "沒有")
            if undoes { _ = s.undoInlineEdit() } else { _ = s.handle(.backspace) }
            #expect(s.lockedText == "之前的" && s.buffer == east.keys)
            _ = s.handle(.backspace)
            #expect(s.lockedText == nil && s.buffer == east.keys)
        }
    }

    @Test("CR3: punctuation between two picked parts is no gap; a part before it that was not picked is not in the label, also for a lock on the rail")
    func lockedLabelAcrossPunctuation() throws {
        func clauses() throws -> CompositionSession {
            let s = try session("rup wu0 ", "今天")
            _ = s.handle(.punctuation(","))
            type(s, "vu84103cjo4")
            _ = s.insertGenerated(["下班會"], ifBuffer: s.key2TextInput)
            guard s.markedText == "今天,下班會" else { throw Missing() }
            return s
        }
        let s = try clauses()
        var picker = try opened(s, 0)
        try pick("今天", &picker, s)
        #expect(s.lockedText == "今天" && picker.opened == "下")
        try pick("下班", &picker, s)
        #expect(s.lockedText == "今天,下班")

        let t = try clauses()
        try lock("下班", t)
        #expect(t.lockedText == "下班" && t.segmentLockCount == 1)
        _ = t.handle(.backspace)
        #expect(t.segmentLockCount == 0 && t.markedText == "今天,下班會")
    }

    @Test("SH16: the trial goes off after a lock and a pick: the text and the keys stay, no step is left, 復原 takes only the pick back, and the pick survives the next decode")
    func trialOffAfterAPick() throws {
        for undoes in [true, false] {
            let s = try session(east.keys, east.text)
            try lock("之前的東西", s)
            var picker = try opened(s, 0)
            try pick("知", &picker, s)
            #expect(s.endSegmentLocks())
            #expect(s.markedText == "知前的東西在那沒有上限" && s.buffer == east.keys && !s.hasSegmentLock)
            if undoes {
                #expect(s.undoInlineEdit()?.text == east.text)
                #expect(s.segmentLockCount == 0 && s.candidates.first?.text == east.text, "an ordinary draft")
            } else {
                type(s, "ji3")
                _ = s.insertGenerated(["我"], ifBuffer: s.key2TextInput)
                #expect(s.markedText.hasPrefix("知前的東西"))
            }
            let keys = s.buffer
            _ = s.handle(.backspace)
            #expect(s.buffer == String(keys.dropLast()))
        }
    }

    @Test("CR4: too long: 「…」 and the last characters, whole English words while one fits, else the end of the last one; the whole text stays for VoiceOver", arguments: [
        ("之前的東西", "✓ …的東西"), ("的東西", "✓ 的東西"), ("週末我們在家看 netflix", "✓ …etflix"), ("用 thread", "✓ …thread"), ("我的 feature 很好", "✓ …很好"), ("用 app 好", "✓ 用 app 好"),
    ])
    func lockedLabelShortened(text: String, shown: String) throws {
        let label = try need(RailLockedLabel(lockedText: text))
        #expect(label.shown(within: RailLockedLabel.maxWidth, measure: measure) == shown)
        #expect(measure(shown) + 2 * RailLockedLabel.horizontalPadding <= RailLockedLabel.maxWidth)
        #expect(label.accessibilityLabel == "已鎖住：\(text)")
    }

    @Test("CR4: not one character fits: 「✓」 alone; not even that: no label; what is drawn is never wider than the limit")
    func lockedLabelVeryNarrow() throws {
        let label = try need(RailLockedLabel(lockedText: "之前的東西"))
        #expect(label.shown(within: 55, measure: measure) == "✓ …西")
        #expect(label.shown(within: 40, measure: measure) == "✓")
        #expect(label.shown(within: 20, measure: measure) == nil && label.shown(within: 0, measure: measure) == nil)
        for limit in stride(from: 0.0, through: 120, by: 1) {
            guard let shown = label.shown(within: limit, measure: measure) else { continue }
            #expect(measure(shown) + 2 * RailLockedLabel.horizontalPadding <= limit, "\(limit): \(shown)")
        }
    }

    @Test("CR6: too narrow: the label gives way first, down to its last two characters; below that only when the sentence itself would lose its last two", arguments: [
        (440.0, 0.0, "✓ …的東西"), (402, 0, "✓ …東西"), (390, 0, "✓ …東西"), (375, 0, "✓ …東西"),
        (440, 64, "✓ …東西"), (402, 64, "✓ …東西"), (390, 64, "✓ …東西"), (375, 64, "✓ …東西"), (320, 64, "✓"),
    ])
    func lockedLabelGivesWayFirst(screen: Double, undo: Double, shown: String) throws {
        // Side padding 12, ⌄ 44, EN 48, two gaps of 6. 「整句 …上線」 is 103 pt, 「在那沒有」 94 pt, 20 pt of the next one.
        let shared = screen - 12 - 44 - 48 - 12 - undo, sentence = 103.0, candidates = sentence + 6 + 94 + 6 + 20
        let label = try need(RailLockedLabel(lockedText: "之前的東西")), least = label.leastWidth(measure: measure)
        #expect(least == measure("✓ …東西") + 2 * RailLockedLabel.horizontalPadding)
        let limit = RailLockedLabel.limit(sharing: shared, least: least, sentence: sentence, candidates: candidates)
        #expect(label.shown(within: limit, measure: measure) == shown)
        #expect(limit <= RailLockedLabel.maxWidth && shared - limit - 6 >= sentence, "the sentence keeps its last two characters")
    }

    @Test("CR6: the least label is two characters or words; one word when two are too wide; a short text stays whole", arguments: [
        ("之前的東西", "✓ …東西"), ("東西", "✓ 東西"), ("今天的 app", "✓ …的 app"), ("我的 taipo", "✓ …taipo"), ("好", "✓ 好"),
    ])
    func leastLabel(text: String, shown: String) throws {
        let label = try need(RailLockedLabel(lockedText: text)), least = label.leastWidth(measure: measure)
        #expect(least == measure(shown) + 2 * RailLockedLabel.horizontalPadding)
        #expect(label.shown(within: least, measure: measure) == shown)
        #expect(RailLockedLabel.limit(sharing: 1000, least: least, sentence: 103, candidates: 200) == RailLockedLabel.maxWidth)
        #expect(RailLockedLabel.limit(sharing: 60, least: least, sentence: 103, candidates: 200) == 0)
    }

    @Test("CR2: with the trial off, skipping a shown candidate preserves the other selection indices")
    func trialOff() {
        let rail = RailCandidate.list(sentences: ["我", "喔", "窩"], shown: "喔", prefixes: [], fixes: ["bar"], isTrialOn: false)
        #expect(rail.map(\.action) == [.sentence(0), .sentence(2), .fix(0)])
        #expect(rail.map(\.text) == ["我", "窩", "bar"])
    }
}

// MARK: - The rail after a pick

@Suite struct RailAfterPickTests {
    /// What the keyboard reads for the rail: the sentences, the prefix words, the homophones of the first character.
    private struct Rail: Equatable {
        var sentences: [String], words: [String], tails: [String], keyCounts: [Int], homophones: [String]
        init(_ s: CompositionSession) {
            let all = s.segmentPrefixCandidates()
            sentences = s.currentDisplayCandidates
            words = all.map { ($0.isInsideWord ? "'" : "") + $0.text }
            tails = all.map(\.tailText)
            keyCounts = all.map(\.keyCount)
            homophones = s.segmentHomophoneCandidates(["再", "載"]).map { $0.text + $0.tailText }
        }
    }

    private func picked(_ text: String, at index: Int = 0, _ s: CompositionSession) throws {
        var picker = try opened(s, index)
        try pick(text, &picker, s)
    }

    private func lockedAndPicked() throws -> (CompositionSession, CompositionSession) {
        let locked = try session(east.keys, east.text), other = try session(east.keys, east.text)
        try lock("之前的東西", locked)
        try picked("之前的東西", other)
        return (locked, other)
    }

    private func rest(_ s: CompositionSession, _ index: Int) throws -> String { try need(s.currentDisplayCandidates.dropFirst(index).first) }

    @Test("SH18: 之前的東西 picked in the picker gives the rail of a lock: 在那沒有上限 first, the same sentences, prefix words and homophones, before and after the decode, whose first result is the text of both",
          arguments: [["在那沒有上限", "在哪沒有上限"], ["在哪沒有上限"], ["在哪沒有上限", "再那沒有上限"]])
    func sameAsALock(texts: [String]) throws {
        let (a, b) = try lockedAndPicked()
        #expect(try rest(b, 0) == "在那沒有上限")
        #expect(Rail(a) == Rail(b), "before the decode came")
        #expect(!Rail(b).words.isEmpty && !Rail(b).homophones.isEmpty)
        #expect(a.lockedText == b.lockedText && b.offersRestAfterPick && !a.offersRestAfterPick)

        #expect(a.insertForcedContinuations(texts, for: try need(a.segmentForcedDecodeRequest)))
        #expect(b.applyInlineRecompute(texts, for: try need(b.inlineRecomputeRequest)))
        #expect(Rail(a) == Rail(b))
        #expect(Array(b.currentDisplayCandidates.prefix(texts.count + (texts[0] == "在那沒有上限" ? 0 : 1)))
            == texts + (texts[0] == "在那沒有上限" ? [] : ["在那沒有上限"]), "the old text is still offered")
        let shown = "之前的東西" + texts[0]
        #expect(a.markedText == shown && b.markedText == shown && b.buffer == east.keys && b.canUndoInlineEdit)
        #expect(a.lockedText == "之前的東西" && b.lockedText == "之前的東西")
        for s in [a, b] {
            type(s, "j")
            _ = s.handle(.backspace)
            #expect(s.markedText == shown)
            let back = Rail(s)
            #expect(Array(back.sentences.prefix(texts.count)) == texts, "also after a key and Backspace")
        }
        let sent = a.select(0)
        #expect(sent == shown && b.select(0) == shown)
    }

    @Test("SH18: a result with another number of characters is only offered, after a lock and after a pick; it sends as it is shown")
    func resultThatDoesNotFit() throws {
        for index in [0, 1] {
            let (a, b) = try lockedAndPicked()
            _ = a.insertForcedContinuations(["在那沒上限"], for: try need(a.segmentForcedDecodeRequest))
            _ = b.applyInlineRecompute(["在那沒上限"], for: try need(b.inlineRecomputeRequest))
            #expect(Rail(a) == Rail(b) && b.currentDisplayCandidates.prefix(2) == ["在那沒有上限", "在那沒上限"])
            let sent = b.select(index)
            #expect(sent == "之前的東西" + ["在那沒有上限", "在那沒上限"][index] && sent == a.select(index))
        }
    }

    @Test("SH18: a tap on a sentence sends the same whole text as after a lock, once", arguments: [0, 1])
    func sentencesSend(index: Int) throws {
        let (a, b) = try lockedAndPicked()
        let texts = ["在哪沒有上限", "再那沒有上限"]
        _ = a.insertForcedContinuations(texts, for: try need(a.segmentForcedDecodeRequest))
        _ = b.applyInlineRecompute(texts, for: try need(b.inlineRecomputeRequest))
        let sent = b.select(index)
        #expect(sent == "之前的東西" + texts[index] && sent == a.select(index))
        #expect(b.buffer.isEmpty && b.currentDisplayCandidates.isEmpty && b.lockedText == nil && b.select(0) == nil)
    }

    @Test("SH18: a prefix word of the rest locks it as after a lock; Backspace gives the rail before it; a homophone changes one character and asks for the right side")
    func prefixWordsLock() throws {
        let (a, b) = try lockedAndPicked()
        let before = Rail(b)
        try lock("在那", a)
        try lock("在那", b)
        #expect(b.lockedText == "之前的東西在那" && b.markedText == east.text && Rail(a) == Rail(b))
        #expect(try rest(b, 0) == "沒有上限")
        _ = b.handle(.backspace)
        #expect(Rail(b) == before && b.lockedText == "之前的東西" && b.buffer == east.keys)

        let old = try need(b.segmentHomophoneCandidates(["再"]).first)
        #expect(b.lockSegment(old))
        #expect(b.markedText == "之前的東西再那沒有上限" && b.lockedText == "之前的東西再" && b.buffer == east.keys)
        #expect(b.inlineRecomputeRequest?.prefix == "之前的東西再")
        #expect(!b.lockSegment(old), "an old chip does nothing")
    }

    /// Where `⌄` opens the picker.
    private func place(_ s: CompositionSession) throws -> Int { try need(try need(s.inlineDraft()).placeToPick) }

    @Test("SH19: `⌄` opens the first character nobody picked, where the rail starts: after a lock, a pick and a jump; with nothing or everything picked the first one")
    func expandOpensTheFirstLeft() throws {
        let (a, b) = try lockedAndPicked()
        for s in [a, b] {
            #expect(try place(s) == 5 && s.inlineDraft()?.grains[5].text == "在")
            #expect(try rest(s, 0).hasPrefix("在"))
            try lock("在那", s)
            #expect(try place(s) == 7)
            _ = s.handle(.backspace)
            #expect(try place(s) == 5)
            _ = s.handle(.backspace)
            #expect(try place(s) == 0, "nothing is picked any more")
        }
        let s = try session(east.keys, east.text)
        try picked("沒有", at: 7, s)
        #expect(try place(s) == 0)
        try picked("之前的", s)
        #expect(try place(s) == 3 && rest(s, 0).hasPrefix("東西"))
        try picked("東西在那", at: 3, s)
        #expect(try place(s) == 9, "沒有 was picked before")
        try picked("上", at: 9, s)
        #expect(try place(s) == 10)
        try picked("限", at: 10, s)
        #expect(s.inlineDraft()?.grains.allSatisfy(\.isChosen) == true)
        #expect(try place(s) == 0, "everything is picked")
    }

    @Test("SH19: with punctuation the last clause comes first, then the whole draft; a mark and an unfinished syllable are never opened")
    func expandWithPunctuation() throws {
        let s = try twoClauses()
        #expect(try place(s) == 5 && rest(s, 0).hasPrefix("之"), "the rail offers this clause too")
        try picked("今天", s)
        #expect(try place(s) == 5 && rest(s, 0).hasPrefix("之"))
        try picked("之前的東西", at: 5, s)
        #expect(try place(s) == 10 && rest(s, 0).hasPrefix("在"))
        try picked("在那", at: 10, s)
        #expect(try place(s) == 2 && rest(s, 0).hasPrefix("下班"))

        let mark = try twoClauses(more: false)
        try picked("今天", mark)
        #expect(try place(mark) == 2, "nothing is typed after the mark yet")
        type(mark, "u.")
        let grains = try need(mark.inlineDraft()).grains
        #expect(grains.count > 5 && grains.dropFirst(5).allSatisfy { !$0.isPickable }, "\(grains.map(\.text))")
        #expect(try place(mark) == 2)
    }

    @Test("SH19: an unfinished syllable after a mark or a pick is never opened, on top neither; it stays the one being typed after a pick before it: its tone makes a character",
          arguments: [("u.", "3", "有"), ("u", "3", "以"), ("ji", "3", "我"), ("vup", " ", "心")])
    func unfinishedSyllable(letters: String, tone: String, character: String) throws {
        let s = try twoClauses(more: false)
        type(s, letters)
        #expect(s.markedText == "今天下班，" + letters)
        #expect(try place(s) == 0, "nothing is picked: 今")
        var picker = try opened(s, 0)
        #expect(picker.header.map(\.isEditable) == [true, true, true, true, false, false])
        #expect(!picker.open(5, in: s, characters: []) && picker.opened == "今")
        #expect(try pick("今天", &picker, s) == .open(2))
        #expect(try place(s) == 2)
        #expect(try pick("下班", &picker, s) == .stay, "only the mark and the syllable are left: nothing is sent")
        #expect(s.markedText == "今天下班，" + letters)
        type(s, tone)
        _ = s.insertGenerated([character], ifBuffer: s.key2TextInput)
        #expect(s.markedText == "今天下班，" + character, "\(s.markedText)")
        #expect(try place(s) == 5, "now it can be picked")

        let after = try session("rup wu0 vu84103", "今天下班")
        try picked("下班", at: 2, after)
        type(after, letters)
        #expect(try place(after) == 0)
        try picked("今天", after)
        #expect(try place(after) == 0, "everything else is picked: the first character")
        type(after, tone)
        _ = after.insertGenerated([character], ifBuffer: after.key2TextInput)
        #expect(after.markedText == "今天下班" + character, "\(after.markedText)")
    }

    @Test("SH19: an English word after a mark is opened, also one that could start a syllable", arguments: ["bar", "threads", "hi", "so"])
    func englishWordAfterAMark(word: String) throws {
        let s = try twoClauses(more: false)
        type(s, word)
        #expect(s.markedText == "今天下班，" + word)
        #expect(try place(s) == 5)
        var picker = try opened(s, 0)
        #expect(picker.header.last?.isEditable == true)
        #expect(try pick("今天下班", &picker, s) == .open(5))
        type(s, " ")
        #expect(s.markedText.hasPrefix("今天下班，" + word))
    }

    @Test("SH18: the same result for an unfinished syllable after a pick adds no space to the draft: the first chip is what the screen shows")
    func sameResultForAnUnfinishedSyllable() throws {
        let s = try session("ji3", "我")
        type(s, "u4u")
        _ = s.insertGenerated(["我一u"], ifBuffer: s.key2TextInput)
        guard s.markedText == "我一u" else { throw Missing() }
        try picked("一", at: 1, s)
        #expect(s.markedText == "我一u" && s.currentDisplayCandidates.first == "我一u")
        for _ in 0 ..< 3 {
            _ = s.insertForcedContinuations(["u", "u"], for: try need(s.segmentForcedDecodeRequest))
            #expect(s.markedText == "我一u" && s.currentDisplayCandidates.first == "我一u", "\(s.markedText)")
        }
        #expect(s.select(0) == "我一u")
    }

    @Test("SH18: a part picked further right: the rail starts at the first part not picked, and no chip changes the picked one")
    func pickedPartInTheMiddle() throws {
        let s = try session(east.keys, east.text)
        try picked("沒有", at: 7, s)
        #expect(try rest(s, 0) == east.text, "from the start: nothing before 沒有 was picked")
        try picked("之前的", s)
        #expect(try rest(s, 0) == "東西在那沒有上限")
        #expect(s.applyInlineRecompute(["東西在哪沒有上線", "東西在那梅友上限"], for: try need(s.inlineRecomputeRequest)))
        #expect(s.markedText == "之前的東西在哪沒有上線" && s.lockedText == "之前的")
        let chips = s.currentDisplayCandidates
        #expect(chips.prefix(2) == ["東西在哪沒有上線", "東西在那沒有上限"], "what was on screen before is still offered")
        #expect(chips.allSatisfy { $0.count == 8 && Array($0)[4 ... 5] == ["沒", "有"] }, "\(chips)")
        #expect(s.segmentPrefixCandidates().contains { $0.text == "東西" })
        try lock("東西", s)
        #expect(s.lockedText == "之前的東西" && s.markedText == "之前的東西在哪沒有上線")
        #expect(try rest(s, 0) == "在哪沒有上線")
        let sent = s.select(0)
        #expect(sent == "之前的東西在哪沒有上線")
    }

    @Test("SH18: the decode comes late: the text on screen is the first chip until then, and the new text after it; after another key the result is dropped")
    func lateDecode() throws {
        let s = try session(east.keys, east.text)
        try picked("之前的東西", s)
        let request = try need(s.inlineRecomputeRequest)
        #expect(try rest(s, 0) == "在那沒有上限")
        #expect(s.applyInlineRecompute(["在哪沒有上限"], for: request))
        #expect(s.markedText == "之前的東西在哪沒有上限" && s.currentDisplayCandidates.prefix(2) == ["在哪沒有上限", "在那沒有上限"])
        #expect(s.lockedText == "之前的東西")
        #expect(s.lockSegment(try need(s.segmentPrefixCandidates().last)))
        #expect(!s.currentDisplayCandidates.contains { $0.hasSuffix("在那沒有上限") }, "the old results end with the next step")

        let t = try session(east.keys, east.text)
        try picked("之前的東西", t)
        let old = try need(t.inlineRecomputeRequest)
        type(t, "ji3")
        #expect(!t.applyInlineRecompute(["在哪沒有上限"], for: old))
        #expect(t.markedText.hasPrefix(east.text) && t.markedText != east.text)
        #expect(try rest(t, 0) == String(t.markedText.dropFirst(5)), "the rest and the new keys")
        #expect(t.currentDisplayCandidates.allSatisfy { !$0.isEmpty } && t.lockedText == "之前的東西")
        #expect(t.segmentPrefixCandidates().contains { $0.text == "在那" })
        let shown = t.markedText, sent = t.select(0)
        #expect(sent == shown)
    }

    @Test("SH18: another chip after more keys sends what it shows")
    func otherChipAfterMoreKeys() throws {
        let s = try session(east.keys, east.text)
        try picked("之前的東西", s)
        type(s, "ji3")
        _ = s.insertGenerated(["我", "喔"], ifBuffer: s.key2TextInput)
        #expect(s.currentDisplayCandidates.prefix(2) == ["在那沒有上限我", "在那沒有上限喔"])
        let sent = s.select(1)
        #expect(sent == "之前的東西在那沒有上限喔")
    }

    @Test("SH18: 復原 and Backspace give back the rail before the pick")
    func undoAndBackspace() throws {
        for undoes in [true, false] {
            let s = try session(east.keys, east.text)
            let ordinary = Rail(s)
            try picked("之前的", s)
            let one = Rail(s)
            #expect(one.sentences.first == "東西在那沒有上限" && one != ordinary)
            try picked("東西", at: 3, s)
            #expect(try rest(s, 0) == "在那沒有上限")
            if undoes { _ = s.undoInlineEdit() } else { _ = s.handle(.backspace) }
            #expect(Rail(s) == one)
            _ = s.handle(.backspace)
            #expect(Rail(s) == ordinary && !s.offersRestAfterPick && s.buffer == east.keys)
        }
    }

    @Test("SH18: another reading with its keys and touches: the rest keeps its text and keys; reading the rail leaves the touches; Backspace brings the old keys, touches and rail back")
    func otherReading() throws {
        let keys = "vu8492 56ru, fm4ck4d8 zo ", s = try session(keys, "下92直接去喝咖啡")
        let touches = keys.map { $0 == " " ? Key2TextSoftKey.oneHot($0) : Key2TextSoftKey(keys: [$0, "-"], probabilities: [0.8, 0.2], fallbackKey: $0) }
        try picked("下", s)
        let before = Rail(s)
        #expect(before.sentences.first == "92直接去喝咖啡")
        var picker = SegmentPicker()
        try go(1, &picker, s, [NearCharacter(text: "班", keys: "10 ")])
        let target = try need(picker.target), near = try need(s.nearReadingRequest(for: target, touches: touches))
        guard case .applied = s.applySegmentPick(try picker.cell("班"), at: target, near: near) else { throw Missing() }
        let changed = try need(s.draftTouches)
        let rail = Rail(s)
        #expect(rail.sentences.first == "直接去喝咖啡" && rail.words.contains("直接"))
        #expect(s.draftTouches == changed && s.buffer == "vu8410 56ru, fm4ck4d8 zo " && s.lockedText == "下班")
        #expect(s.applyInlineRecompute(["直接去喝咖啡", "職接去喝咖啡"], for: try need(s.inlineRecomputeRequest)))
        #expect(s.currentDisplayCandidates.prefix(2) == ["直接去喝咖啡", "職接去喝咖啡"] && s.draftTouches == changed)
        try lock("直接", s)
        #expect(s.lockedText == "下班直接" && s.draftTouches == nil)
        _ = s.handle(.backspace)
        _ = s.handle(.backspace)
        #expect(s.buffer == keys && s.markedText == "下92直接去喝咖啡" && Rail(s) == before)
        #expect(s.draftTouches == DraftTouches(keys: keys, softKeys: touches))
    }

    @Test("SH18: everything to the right is picked: the rail starts at the part not picked on the left; everything is picked: one chip, the whole sentence, sends it once")
    func rightSidePicked() throws {
        let s = try session(east.keys, east.text)
        for (index, text) in [(5, "在那"), (7, "沒有"), (9, "上限")] { try picked(text, at: index, s) }
        #expect(s.lockedText == "在那沒有上限")
        let chips = s.currentDisplayCandidates
        #expect(chips.first == east.text && chips.allSatisfy { $0.hasSuffix("在那沒有上限") }, "\(chips)")
        try picked("之前的東西", s)
        #expect(s.lockedText == east.text && s.currentDisplayCandidates == [east.text])
        #expect(s.segmentPrefixCandidates().isEmpty && s.segmentHomophoneCandidates(["再"]).isEmpty)
        let sent = s.select(0)
        #expect(sent == east.text && s.buffer.isEmpty && s.select(0) == nil)
    }

    @Test("SH18: only the last character is left: it is the first chip, its homophones follow, there is nothing to lock")
    func lastCharacter() throws {
        let s = try session(east.keys, east.text)
        for (index, text) in [(0, "之前的東西"), (5, "在那"), (7, "沒有"), (9, "上")] { try picked(text, at: index, s) }
        #expect(s.lockedText == "之前的東西在那沒有上")
        #expect(try rest(s, 0) == "限" && s.currentDisplayCandidates.contains("線"))
        #expect(s.segmentPrefixCandidates().isEmpty)
        let index = try need(s.currentDisplayCandidates.firstIndex(of: "線")), sent = s.select(index)
        #expect(sent == "之前的東西在那沒有上線")
    }

    /// 「今天下班，」 and, with `more`, 「之前的東西在那」 after the mark: 「打標點先不送出」 (Spec 071) is on.
    private func twoClauses(more: Bool = true) throws -> CompositionSession {
        let s = try session("rup wu0 vu84103", "今天下班")
        _ = s.handle(.punctuation("，"))
        guard more else { return s }
        type(s, "5 fu062k72j/ vu y94s84")
        _ = s.insertGenerated(["之前的東西在那"], ifBuffer: s.key2TextInput)
        guard s.markedText == "今天下班，之前的東西在那" else { throw Missing() }
        return s
    }

    /// Every chip, each from a draft of its own, sends the whole draft once: `head`, what it shows, and one mark.
    private func sendsTheWholeDraft(_ head: String, _ make: () throws -> CompositionSession) throws {
        for (i, chip) in try make().currentDisplayCandidates.enumerated() {
            let s = try make(), sent = try need(s.select(i))
            #expect(sent.hasPrefix(head) && sent.hasSuffix(chip) && sent.filter { $0 == "，" }.count == 1, "\(chip) sent \(sent)")
            #expect(s.buffer.isEmpty && s.select(0) == nil, "once")
        }
    }

    @Test("SH18: something is left after the last mark: the rail goes on there, not in the clause before it, after a lock and after a pick")
    func restAfterTheMark() throws {
        for locks in [true, false] {
            func make() throws -> CompositionSession {
                let s = try twoClauses()
                if locks { try lock("之前的", s) } else { try picked("之前的", at: 5, s) }
                return s
            }
            let s = try make()
            #expect(s.lockedText == "之前的" && s.markedText == "今天下班，之前的東西在那")
            #expect(try rest(s, 0) == "東西在那")
            let words = s.segmentPrefixCandidates().map(\.text)
            #expect(words.contains("東西") && words.allSatisfy { "東西在那".hasPrefix($0) }, "\(words)")
            try sendsTheWholeDraft("今天下班，之前的", make)
            // On to the end of the clause, one part at a time.
            try lock("東西", s)
            #expect(try rest(s, 0) == "在那" && s.lockedText == "之前的東西")
        }
    }

    @Test("SH18: everything after the last mark is picked: the rail goes to the first part not picked in the whole draft; the mark and the picks stay on every chip")
    func allPickedAfterTheMark() throws {
        func make() throws -> CompositionSession {
            let s = try twoClauses()
            try picked("之前的東西", at: 5, s)
            try picked("在那", at: 10, s)
            return s
        }
        let s = try make(), chips = s.currentDisplayCandidates
        #expect(chips.first == "今天下班，之前的東西在那" && chips.allSatisfy { $0.hasSuffix("，之前的東西在那") }, "\(chips)")
        let words = s.segmentPrefixCandidates().map(\.text)
        #expect(words.contains("今天") && words.allSatisfy { "今天下班".hasPrefix($0) }, "no word across the mark: \(words)")
        try sendsTheWholeDraft("", make)
        try picked("今天下班", s)
        #expect(s.currentDisplayCandidates == ["今天下班，之前的東西在那"] && s.segmentPrefixCandidates().isEmpty)
    }

    @Test("SH18: nothing is typed after the last mark yet: the rail offers the first part not picked in the whole draft, and goes to the new clause with its first keys")
    func nothingAfterTheMark() throws {
        func make() throws -> CompositionSession {
            let s = try session("rup wu0 vu84103", "今天下班")
            try lock("今天", s)
            _ = s.handle(.punctuation("，"))
            return s
        }
        let s = try make(), chips = s.currentDisplayCandidates
        #expect(s.markedText == "今天下班，" && chips.first == "下班，" && chips.allSatisfy { $0.hasSuffix("，") }, "\(chips)")
        #expect(s.segmentPrefixCandidates().allSatisfy { "下班".hasPrefix($0.text) })
        try sendsTheWholeDraft("今天", make)
        type(s, "5 fu062k72j/ vu ")
        _ = s.insertGenerated(["之前的東西"], ifBuffer: s.key2TextInput)
        #expect(try rest(s, 0) == "之前的東西" && s.markedText == "今天下班，之前的東西")

        // Nothing picked: as before, the mark leaves no candidates.
        let t = try twoClauses(more: false)
        #expect(t.currentDisplayCandidates.isEmpty && !t.offersRestAfterPick)
    }

    @Test("SH18: the last clause has something left: a part picked in it, and everything before it, is on no chip and in every sentence")
    func punctuation() throws {
        func make() throws -> CompositionSession {
            let s = try session("rup wu0 ", "今天")
            _ = s.handle(.punctuation(","))
            type(s, "vu84103cjo4")
            _ = s.insertGenerated(["下班會"], ifBuffer: s.key2TextInput)
            try picked("下班", at: 3, s)
            return s
        }
        let s = try make()
        #expect(s.lockedText == "下班" && s.currentDisplayCandidates.first == "會")
        try sendEveryChip(make) { $0.hasPrefix("今天,下班") }
    }

    @Test("SH18: with the trial off, switched off after a pick, or under Secure Input the rail after a pick is empty as before")
    func trialOff() throws {
        let s = try session(east.keys, east.text)
        guard case .applied = s.applyInlineEdit(try need(s.inlineDraft()?.target(at: 0)), .replace("知")) else { throw Missing() }
        #expect(s.currentDisplayCandidates.isEmpty && s.segmentPrefixCandidates().isEmpty && !s.offersRestAfterPick && s.select(0) == nil)

        let t = try session(east.keys, east.text)
        try picked("之前的東西", t)
        #expect(t.endSegmentLocks())
        #expect(t.currentDisplayCandidates.isEmpty && !t.offersRestAfterPick && t.markedText == east.text)

        let box = Box()
        let u = try session(east.keys, east.text, secure: box)
        try picked("之前的東西", u)
        #expect(!u.currentDisplayCandidates.isEmpty)
        box.isOn = true
        #expect(u.currentDisplayCandidates.isEmpty && u.segmentPrefixCandidates().isEmpty && u.select(0) == nil)
    }

    /// Every chip of the rail `make` ends with, each sent from a draft of its own: what was shown is what goes.
    private func sendEveryChip(_ make: () throws -> CompositionSession, _ check: (String) -> Bool) throws {
        let s = try make(), chips = s.currentDisplayCandidates, head = String(s.markedText.dropLast(try need(chips.first).count))
        #expect(s.markedText == head + chips[0] && Set(chips).count == chips.count)
        for (i, chip) in chips.enumerated() {
            let sent = try need(try make().select(i))
            #expect(sent == sentence(head, chips[0], chip) && check(sent), "\(chip) sent \(sent)")
        }
    }

    @Test("SH18: short drafts, where the whole tail in Zhuyin is a candidate: no chip sends something else for a character picked further right",
          arguments: [("su3cl3", "你好", ""), ("su3cl3a87", "你好嗎", ""), ("su3cl3", "你好", "u4")])
    func zhuyinNeverReplacesAPick(keys: String, text: String, afterComma: String) throws {
        let plain = try session(keys, text)
        #expect(plain.currentDisplayCandidates.contains { $0.contains("ㄋ") }, "there is one to keep out")
        func make() throws -> CompositionSession {
            let s = try session(keys, text)
            if !afterComma.isEmpty {
                _ = s.handle(.punctuation(","))
                type(s, afterComma)
                _ = s.insertGenerated(["意"], ifBuffer: s.key2TextInput)
            }
            let target = try need(s.inlineDraft()?.target(at: 1))
            guard case .applied = s.applyInlineEdit(target, .replaceRun(["好"]), staysWhole: true) else { throw Missing() }
            return s
        }
        #expect(try make().currentDisplayCandidates.count > 1)
        try sendEveryChip(make) { sent in
            Array(sent)[1] == "好" && (afterComma.isEmpty || Array(sent)[2] == ",")
        }
    }

    @Test("SH18: the other results of a decode come back with the step and with 復原, and after keys that were typed and deleted")
    func otherResultsComeBack() throws {
        for undoes in [true, false] {
            let s = try session(east.keys, east.text)
            try picked("之前的東西", s)
            #expect(s.applyInlineRecompute(["在哪沒有上限", "再那沒有尚現"], for: try need(s.inlineRecomputeRequest)))
            let rail = Rail(s)
            #expect(rail.sentences.prefix(3) == ["在哪沒有上限", "再那沒有尚現", "在那沒有上限"])
            type(s, "ji3")
            #expect(!s.currentDisplayCandidates.contains("再那沒有尚現"), "they are for other keys")
            for _ in 0 ..< 3 { _ = s.handle(.backspace) }
            #expect(Rail(s) == rail)
            try picked("在", at: 5, s)
            #expect(s.currentDisplayCandidates.first == "哪沒有上限" && !s.currentDisplayCandidates.contains("再那沒有尚現"))
            if undoes { _ = s.undoInlineEdit() } else { _ = s.handle(.backspace) }
            #expect(Rail(s) == rail && s.lockedText == "之前的東西")
            let sent = s.select(1)
            #expect(sent == "之前的東西再那沒有尚現")
        }
    }

    @Test("SH18: a result that comes after another pick, after 復原 or after the same keys again changes nothing")
    func staleDecode() throws {
        for change in 0 ..< 3 {
            let s = try session(east.keys, east.text)
            try picked("之前的東西", s)
            let old = try need(s.inlineRecomputeRequest)
            switch change {
            case 0: try picked("在那", at: 5, s)
            case 1: _ = s.undoInlineEdit()
            default: type(s, "j"); _ = s.handle(.backspace)
            }
            let before = Rail(s), revision = s.draftRevision
            #expect(!s.applyInlineRecompute(["在哪沒有上限"], for: old))
            #expect(Rail(s) == before && s.markedText == east.text && s.draftRevision == revision)
        }
    }

    @Test("SH18: as the keyboard is set up, a punctuation key sends the sentence with the picks, once, and no step is left")
    func punctuationKeySends() throws {
        let s = try session(east.keys, east.text, keepsPunctuation: false)
        try picked("之前的東西", s)
        guard case .applied = s.applyInlineEdit(try need(s.inlineDraft()?.target(at: 5)), .replaceRun(["在", "哪"]), staysWhole: true) else { throw Missing() }
        let shown = s.markedText, sent = s.handle(.punctuation(",")).commit
        #expect(shown == "之前的東西在哪沒有上限" && sent == shown + ",")
        #expect(s.buffer.isEmpty && s.lockedText == nil && s.segmentLockCount == 0 && s.currentDisplayCandidates.isEmpty)
    }

    @Test("SH9: 64 steps, then a password field: the keyboard drops the draft, and nothing of it is there afterwards")
    func secureFieldAfterManySteps() throws {
        let box = Box(), s = try session(String(repeating: "u4", count: 70), String(repeating: "義", count: 70), secure: box)
        for i in 0 ..< 66 {
            guard case .applied = s.applyInlineEdit(try need(s.inlineDraft()?.target(at: i)), .replaceRun(["意"]), staysWhole: true) else { throw Missing() }
        }
        #expect(s.segmentLockCount == 64)
        var picker = try opened(s, 66)
        box.isOn = true
        #expect(s.currentDisplayCandidates.isEmpty && s.lockedText == nil)
        let opens = picker.open(0, in: s, characters: [])
        #expect(!opens && picker.cells.isEmpty && picker.header.isEmpty, "the picker keeps nothing either")
        s.discardComposition()
        box.isOn = false
        #expect(s.buffer.isEmpty && s.markedText.isEmpty && s.segmentLockCount == 0 && !s.hasSegmentLock && s.lockedText == nil)
        #expect(!s.canUndoInlineEdit && s.undoInlineEdit() == nil && s.draftTouches == nil && s.currentDisplayCandidates.isEmpty)
        type(s, "u4")
        _ = s.handle(.backspace)
        #expect(s.buffer == "u" && s.segmentLockCount == 0)
    }
}

// MARK: - Cells belong to a draft and a place

@Suite struct SegmentPickCellTests {
    @Test("SH9: taipo → 台北 with the same keys: the old sentences have another number of characters and are dropped; every place opens, and the next one follows what was written")
    func numberOfCharactersChanges() throws {
        for other in ["taipo 壹下", "taipo 一夏"] {
            let s = try session("taipo u vu84", "taipo 一下", other)
            var picker = SegmentPicker()
            try go(0, &picker, s, [NearCharacter(text: "台北", keys: nil)])
            try pick("台北", &picker, s)
            #expect(s.markedText.filter { $0 != " " } == "台北一下" && s.buffer == "taipo u vu84")
            #expect(picker.opened == "一" && picker.target?.grainIndex == 2 && picker.chosen == "台北")
            for i in [3, 2, 1, 0] { try go(i, &picker, s) }

            // The same through the near readings, with the picker left as it was.
            let t = try session("taipo u vu84", "taipo 一下", other)
            try go(0, &picker, t)
            let near = try need(t.nearReadingRequest(for: try need(picker.target)))
            guard case .applied = t.applyNearReading(NearCharacter(text: "台北", keys: nil), for: near, staysWhole: true) else { throw Missing() }
            for i in [2, 3] { try go(i, &picker, t) }
            #expect(picker.header.map(\.text) == ["台", "北", "一", "下"])
        }
    }

    @Test("SH9: 上線 was offered, then 限 was picked: the old cell does not write over it, also at a new target; nor does a run")
    func oldPhraseKeepsThePick() throws {
        let s = try session("g;4vu042k7", "上限了")
        var picker = try opened(s, 0)
        let old = try picker.cell("上線")
        try go(1, &picker, s, try homophones(s, 1))
        try pick("限", &picker, s)
        let target = try need(s.inlineDraft()?.target(at: 0))
        #expect(s.applySegmentPick(old, at: target) == .stale)
        #expect(s.applyInlineEdit(target, .replaceRun(["上", "線"])) == .stale)
        #expect(s.markedText == "上限了" && s.segmentLockCount == 1)
        let sent = s.handle(.enter).commit
        #expect(sent == "上限了")
    }

    @Test("SH9: a cell of 你 is not written over 好, whether the target or the near reading is the one of 好")
    func cellKeepsItsPlace() throws {
        let s = try session("su3cl3", "你好")
        var picker = SegmentPicker()
        try go(0, &picker, s, [NearCharacter(text: "妳", keys: nil)])
        let cell = try picker.cell("妳"), target = try need(picker.target), other = try need(s.inlineDraft()?.target(at: 1))
        let near = try need(s.nearReadingRequest(for: other))
        #expect(s.applySegmentPick(cell, at: target, near: near) == .stale && s.applySegmentPick(cell, at: other) == .stale)
        #expect(s.applySegmentPick(cell, at: other, near: near) == .stale && s.markedText == "你好" && s.segmentLockCount == 0)
        guard case .applied = s.applySegmentPick(cell, at: target, near: try need(s.nearReadingRequest(for: target))) else { throw Missing() }
        let sent = s.select(0)
        #expect(sent == "妳好")
    }

    @Test("SH1: another phrase over an English word keeps its space on the cell and in the sentence")
    func spaceInAnotherPhrase() throws {
        let s = try session("taipo u vu84", "taipo 一下", "taipo 一夏")
        var picker = try opened(s, 0)
        let action = try pick("taipo 一夏", &picker, s)
        #expect(action == .sendSentence && s.markedText == "taipo 一夏")
        let sent = s.handle(.enter).commit
        #expect(sent == "taipo 一夏")
    }

    @Test("SH7: an English word too long for the near readings: another word over it works, and Backspace brings it back")
    func longEnglishWord() throws {
        let s = try session("threads u4", "threads 義")
        var picker = SegmentPicker()
        try go(0, &picker, s, [NearCharacter(text: "Threads", keys: nil)])
        #expect(try pick("Threads", &picker, s) == .open(1))
        #expect(s.markedText == "Threads 義" && s.buffer == "threads u4" && s.lockedText == "Threads")
        _ = s.handle(.backspace)
        #expect(s.markedText == "threads 義" && s.lockedText == nil)
        try go(0, &picker, s, [NearCharacter(text: "Threads", keys: nil)])
        try pick("Threads", &picker, s)
        let sent = s.select(0)
        #expect(sent == "Threads 義")
    }
}

// MARK: - Any order of steps

/// SplitMix64: the same numbers for the same seed.
private struct Dice: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite struct AnyOrderTests {
    private static let syllables = [("ji3", "我"), ("u4", "義"), ("jo3", "偉"), ("54", "志"), ("su3", "你"), ("cl3", "好")]
    private static let same: [[Character]] = [["義", "意", "亦"], ["偉", "葦", "委"], ["志", "智", "制"], ["你", "妳"], ["好", "郝"]]

    private struct State: Equatable {
        struct Pick: Equatable { let place: Int, text: String }
        var buffer: String, shown: String, chips: [String], label: String?, picks: [Pick]
        init(_ s: CompositionSession) {
            buffer = s.buffer
            shown = s.markedText
            chips = s.currentDisplayCandidates
            label = s.lockedText
            picks = (s.inlineDraft()?.grains ?? []).enumerated().filter(\.element.isChosen).map { Pick(place: $0.offset, text: $0.element.text) }
        }
    }

    /// Other characters for some of `text`, as a decode may answer.
    private func vary(_ text: some StringProtocol, _ dice: inout Dice) -> String {
        String(text.map { ch in
            guard Bool.random(using: &dice), let set = Self.same.first(where: { $0.contains(ch) }) else { return ch }
            return set.randomElement(using: &dice) ?? ch
        })
    }

    /// `count` steps from `seed`: the same draft every time. `checks`: what must hold after each of them.
    private func run(_ seed: UInt64, _ count: Int, checks: Bool) throws -> CompositionSession {
        var dice = Dice(state: seed)
        let s = try session("su3cl3u4", "你好義")
        var steps: [(before: State, after: State)] = []
        var late: InlineRecomputeRequest?
        var log: [String] = []
        for _ in 0 ..< count {
            if s.buffer.isEmpty { type(s, "su3cl3"); steps = []; late = nil }
            let before = State(s), revision = s.draftRevision
            let grains = s.inlineDraft()?.grains ?? []
            var touched: Range<Int>?, isStep = false
            switch Int.random(in: 0 ..< 9, using: &dice) {
            case 0, 1:
                guard s.buffer.utf8.count < 40 else { continue }
                let more = Self.syllables.randomElement(using: &dice)!
                type(s, Bool.random(using: &dice) ? more.0 : more.0 + "u")
                log.append("type \(more.0)")
            case 2:
                let keys = s.key2TextInput, texts = [vary(String(s.candidates.first?.text ?? ""), &dice), vary(String(s.candidates.first?.text ?? ""), &dice)]
                if let request = s.segmentForcedDecodeRequest, Bool.random(using: &dice) { _ = s.insertForcedContinuations(texts, for: request) }
                else { _ = s.insertGenerated(texts, ifBuffer: keys) }
                log.append("decode \(texts)")
            case 3:
                let first = s.firstSegmentCharacter?.text.first.flatMap { ch in Self.same.first { $0.contains(ch) } } ?? []
                let words = s.segmentPrefixCandidates() + s.segmentHomophoneCandidates(first.map { String($0) })
                guard let word = words.randomElement(using: &dice), s.lockSegment(word) else { continue }
                touched = before.picks.count ..< before.picks.count
                isStep = true
                log.append("lock \(word.text)")
            case 4, 5:
                guard !grains.isEmpty else { continue }
                let place = Int.random(in: grains.indices, using: &dice)
                var picker = SegmentPicker()
                guard picker.open(place, in: s, characters: try homophones(s, place)), let target = picker.target else { continue }
                let cell = try need(picker.cells.prefix(12).randomElement(using: &dice))
                guard case .applied = s.applySegmentPick(cell, at: target) else { Issue.record("\(cell.text) was offered; \(log)"); continue }
                #expect(s.applySegmentPick(cell, at: target) == .stale)
                touched = place ..< place + cell.texts.count
                isStep = true
                late = s.inlineRecomputeRequest
                log.append("pick \(cell.text) at \(place)")
            case 6:
                guard !grains.isEmpty else { continue }
                let place = Int.random(in: grains.indices, using: &dice), new = Self.syllables.randomElement(using: &dice)!
                guard let target = s.inlineDraft()?.target(at: place), let near = s.nearReadingRequest(for: target) else { continue }
                guard case .applied = s.applyNearReading(NearCharacter(text: new.1, keys: new.0), for: near, staysWhole: true) else { continue }
                touched = place ..< place + 1
                isStep = true
                late = s.inlineRecomputeRequest
                log.append("read \(new.1) at \(place)")
            case 7:
                guard let request = late else { continue }
                let isNow = s.inlineRecomputeRequest == request
                let right = s.markedText.dropFirst(request.prefix.count), texts = [vary(right, &dice), vary(right, &dice)]
                let changed = s.applyInlineRecompute(texts, for: request)
                if !isNow, checks { #expect(!changed && State(s) == before && s.draftRevision == revision, "late; \(log)") }
                log.append("recompute \(texts) \(isNow)")
            default:
                if s.canUndoInlineEdit, Bool.random(using: &dice) {
                    _ = s.undoInlineEdit()
                    if checks { #expect(State(s) == steps.last?.before, "復原; \(log)") }
                    _ = steps.popLast()
                    log.append("undo")
                } else {
                    let last = steps.last
                    _ = s.handle(.backspace)
                    log.append("backspace")
                    if let last, last.after.buffer == before.buffer {
                        if checks { #expect(State(s) == last.before, "刪除 takes the step back; \(log)") }
                        steps.removeLast()
                    } else if checks {
                        #expect(s.buffer == String(before.buffer.dropLast()), "\(log)")
                        if let last, last.after.buffer == s.buffer { #expect(State(s) == last.after, "刪除 gets to the step; \(log)") }
                    }
                }
                if !checks || s.buffer.isEmpty { continue }
            }
            let now = State(s)
            if isStep { steps.append((before, now)) } else if let last = steps.last, last.after.buffer == now.buffer { steps[steps.count - 1].after = now }
            guard checks, !s.buffer.isEmpty else { continue }
            if log.last != "undo", log.last != "backspace" {
                let kept = before.picks.filter { touched?.contains($0.place) != true }
                #expect(kept.allSatisfy { now.picks.contains($0) }, "a picked character changed: \(before.shown) → \(now.shown); \(log)")
                if !isStep { #expect(now.picks == before.picks, "\(log)") }
            }
            #expect(s.segmentLockCount == steps.count, "\(log)")
            #expect((now.label == nil) == steps.isEmpty && now.label.map { !$0.isEmpty && now.shown.contains($0) } != false, "\(now); \(log)")
            #expect(!now.chips.isEmpty && now.shown.hasSuffix(now.chips.first ?? "?"), "\(now); \(log)")
            #expect(Set(now.chips).count == now.chips.count, "\(now); \(log)")
        }
        return s
    }

    @Test("SH18: typing, locks, picks, jumps, readings, late decodes, 刪除 and 復原 in any order: a picked character never changes, 刪除 and the label agree, and a chip sends what it shows",
          arguments: 1 ... 40)
    func anyOrder(seed: Int) throws {
        let count = 24, end = try run(UInt64(seed), count, checks: true)
        guard !end.buffer.isEmpty else { return }
        let now = State(end), head = String(now.shown.dropLast(now.chips[0].count))
        var dice = Dice(state: UInt64(seed) &* 7919)
        for i in Set([0, now.chips.count - 1] + (0 ..< 3).map { _ in Int.random(in: now.chips.indices, using: &dice) }).sorted() {
            let s = try run(UInt64(seed), count, checks: false)
            #expect(State(s) == now, "the same steps, the same draft")
            let sent = try need(s.select(i)), texts = InlineDraftToken.tokens(of: sent).map(\.text)
            #expect(sent == sentence(head, now.chips[0], now.chips[i]) && s.buffer.isEmpty && s.select(0) == nil, "\(now)")
            #expect(now.picks.allSatisfy { texts.indices.contains($0.place) && texts[$0.place] == $0.text }, "\(sent): \(now)")
        }
    }
}

// MARK: - What the steps keep

@Suite(.serialized) struct StepMemoryTests {
    private static func inUse() -> Int {
        var stats = malloc_statistics_t()
        malloc_zone_statistics(nil, &stats)
        return Int(stats.size_in_use)
    }

    private final class Peak: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0, isDone = false
        func run() { while !finished { let now = StepMemoryTests.inUse(); lock.withLock { value = max(value, now) }; usleep(200) } }
        private var finished: Bool { lock.withLock { isDone } }
        func stop() -> Int { lock.withLock { isDone = true; return value } }
    }

    /// The most heap memory in use during `body`, over what was in use before. The least of three runs: the first one
    /// fills caches that stay, and other tests may run at the same time.
    private func peak(_ name: String, _ body: () throws -> Void) rethrows -> Int {
        var least = Int.max
        for _ in 0 ..< 3 {
            let before = Self.inUse(), peak = Peak()
            let thread = Thread { peak.run() }
            thread.start()
            do { try body() } catch { _ = peak.stop(); throw error }
            least = min(least, peak.stop() - before)
        }
        print("[SH16] \(name): peak \(least / 1024) KB")
        return least
    }

    private func touches(_ keys: String) -> [Key2TextSoftKey] {
        keys.map { Key2TextSoftKey(keys: [$0, "-"], probabilities: [0.8, 0.2], fallbackKey: $0) }
    }

    /// Changes character `i` to another reading with its keys, and the touches of all keys with them.
    private func read(_ i: Int, _ s: CompositionSession, _ soft: inout [Key2TextSoftKey]) throws {
        let target = try need(s.inlineDraft()?.target(at: i)), near = try need(s.nearReadingRequest(for: target, touches: soft))
        // By its keys: the decode before may have made 意 or 亦 of 義. Every step changes the keys.
        let isShort = Array(s.buffer.utf8)[near.range].elementsEqual("u4".utf8), old = s.buffer
        let new = isShort ? NearCharacter(text: "我", keys: "ji3") : NearCharacter(text: "義", keys: "u4")
        guard case .applied = s.applyNearReading(new, for: near, staysWhole: true), s.buffer != old else { throw Missing() }
        soft = try need(s.draftTouches).softKeys
    }

    @Test("SH16: 70 steps that change keys and are decoded again, on the longest sentence the model takes: less than 8 MB at any moment")
    func readingsAndRecomputes() throws {
        let used = try peak("keys and recompute") {
            let keys = String(repeating: "u4", count: 60), s = try session(keys, String(repeating: "義", count: 60), shareRankings: false)
            var soft = touches(keys)
            for i in 0 ..< 70 {
                try read(i % 30, s, &soft)
                let request = try need(s.inlineRecomputeRequest), right = s.markedText.dropFirst(request.prefix.count)
                _ = s.applyInlineRecompute([String(right.map { $0 == "義" ? "意" : $0 }), String(right.map { $0 == "意" ? "亦" : $0 })], for: request)
                _ = s.currentDisplayCandidates
                _ = s.segmentPrefixCandidates()
            }
            #expect(s.segmentLockCount == CompositionSession.maxSegmentLocks)
        }
        #expect(used < 8 * 1024 * 1024)
    }

    @Test("SH16: 600 keys with long English words in several parts, then 70 steps that change keys: less than 8 MB at any moment")
    func longMixedDraft() throws {
        let used = try peak("600 keys, mixed") {
            let mixed = (keys: String(repeating: "threads u4u4u4u4u4u4", count: 7), text: Array(repeating: "threads 義義義義義義", count: 7).joined(separator: " "))
            // Each part is under 142 keys, where a clause goes to the text field (Spec 043 Behavior 10).
            let plain = (keys: String(repeating: "u4", count: 70), text: String(repeating: "義", count: 70))
            let short = (keys: String(repeating: "threads u4u4u4u4u4u4", count: 2), text: "threads 義義義義義義 threads 義義義義義義")
            let s = try session(mixed.keys, mixed.text, shareRankings: false)
            for part in [plain, mixed, plain, short] {
                // Everything on screen is picked, so the next keys are a part of their own.
                let last = try need(s.inlineDraft()?.grains.count) - 1
                guard case .applied = s.applyInlineEdit(try need(s.inlineDraft()?.target(at: last)), .replaceRun(["義"]), staysWhole: true) else { throw Missing() }
                type(s, part.keys)
                _ = s.insertGenerated([part.text], ifBuffer: s.key2TextInput)
            }
            var soft = touches(s.buffer)
            guard s.buffer == mixed.keys + plain.keys + mixed.keys + plain.keys + short.keys, s.buffer.utf8.count == 600 else { throw Missing() }
            let places = try need(s.inlineDraft()).grains.enumerated().filter { $0.element.text == "義" }.map(\.offset)
            for i in 0 ..< 70 { try read(places[i], s, &soft) }
            _ = s.currentDisplayCandidates
            #expect(s.segmentLockCount == CompositionSession.maxSegmentLocks)
        }
        #expect(used < 8 * 1024 * 1024)
    }
}
