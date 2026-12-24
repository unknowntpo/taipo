import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 036 Behavior 17: after a pick or a punctuation mark the shown text is fixed; later keys only change what is typed
// from then on. The rule engine reads `ji3ao6204z83` as 我沒但法, so a re-decode of the shown
// 我沒辦法 is visible at once.

private let sentenceKeys = "ji3ao6204z83"
private let beams = ["我沒辦法", "我沒但法"]

private final class Keep {
    let session: CompositionSession
    private let decoder: Decoder
    var learned: [[String]] = []
    var committed = ""
    private let dir: URL

    /// Types `keys`; `model` is the Key2Text answer for them.
    init(_ keys: String = sentenceKeys, model: [String] = beams, vim: Bool = false) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-036k-\(UUID().uuidString)")
        decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        final class Secure { var isOn = false }
        let flag = Secure()
        setSecure = { flag.isOn = $0 }
        session = CompositionSession(decoder: decoder, isLearningEnabled: { true }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: { flag.isOn },
                                     vimEditNavigation: { vim }, keepPunctuationInComposition: { true },
                                     preferMacPhysicalKeyboardPriors: { true })
        session.onLearn = { [unowned self] in learned.append([$0, $1]) }
        type(keys)
        if !model.isEmpty {
            _ = session.insertGenerated(model, ifBuffer: keys)
            try #require(session.markedText == model[0])
        }
    }

    let setSecure: (Bool) -> Void

    deinit { try? FileManager.default.removeItem(at: dir) }

    var text: String { session.markedText }

    /// What the personal dictionary really holds: `[keys, text]`.
    var memory: [[String]] { decoder.listPersonalEntries().map { [$0.keys, $0.text] } }

    func press(_ key: Key) { committed += session.handle(key).commit ?? "" }

    func type(_ keys: String) {
        for ch in keys { press(ch == " " ? .space : Key.typed(String(ch))) }
    }

    /// `←` until the focused segment is `text`.
    func focus(_ text: String) throws {
        for _ in 0..<16 {
            press(.left)
            if let c = session.segmentCursor, session.segmentTexts[c] == text { return }
        }
        Issue.record("no stop on \(text): \(session.segmentTexts)")
        throw Missing()
    }

    /// Opens the list of the segment `text`; returns the row of its first other Chinese character.
    func open(_ text: String) throws -> (row: Int, text: String) {
        try focus(text)
        press(.down)
        let list = session.currentCandidates
        let row = try #require(list.firstIndex { c in
            c.text != text && c.text.count == 1 && c.text.allSatisfy(SegmentCorrectionModel.isCJK)
        }, "\(list.map(\.text))")
        return (row, list[row].text)
    }

    /// Replaces the segment `old` by a click; returns the new character.
    func pick(_ old: String) throws -> String {
        let other = try open(old)
        #expect(session.selectInCandidateWindow(other.row) == nil)
        #expect(session.segmentTexts.contains(other.text))
        return other.text
    }

    /// The iPhone way: replaces the character at `index` on the draft rail.
    func pickOnPhone(at index: Int, _ new: String) throws {
        let target = try #require(session.inlineDraft()?.target(at: index))
        guard case .applied = session.applyInlineEdit(target, .replace(new)) else { throw Missing() }
    }

    /// `→` until the cursor is at the end.
    func toEnd() {
        for _ in 0..<16 where session.segmentCursor != nil { press(.right) }
        #expect(session.segmentCursor == nil)
    }

    /// The Key2Text answer for what it is asked now; false when it is not asked or changes nothing.
    @discardableResult
    func model(_ texts: String...) -> Bool {
        guard Key2TextPolicy.shouldConvert(session) else { return false }
        return session.insertGenerated(texts, ifBuffer: session.key2TextInput)
    }
}

private struct Missing: Error {}

@Suite struct KeepTextAfterPickTests {
    @Test("CE46: after 我 is replaced, typing ji3 keeps 沒辦法 for every way to pick")
    func typingAfterAnEdit() throws {
        let clicked = try Keep()
        let byClick = try clicked.pick("我")

        let digit = try Keep()
        let byDigit = try digit.open("我")
        try #require(byDigit.row < CompositionSession.pageSize)
        digit.type(String(byDigit.row + 1))

        // The highlighted character counts without a confirmation, typed on directly or left with `→`.
        let highlighted = try Keep()
        let byHighlight = try highlighted.open("我")
        for _ in 0..<byHighlight.row { highlighted.press(.down) }
        let moved = try Keep()
        let byMove = try moved.open("我")
        for _ in 0..<byMove.row { moved.press(.down) }
        moved.press(.right)

        for (name, s, new) in [("click", clicked, byClick), ("digit", digit, byDigit.text),
                               ("highlight", highlighted, byHighlight.text), ("arrow", moved, byMove.text)] {
            #expect(s.text == new + "沒辦法", "\(name)")
            s.type("ji3")
            #expect(s.text == new + "沒辦法我", "\(name)")
            s.model("我")
            #expect(s.text == new + "沒辦法我", "\(name): after the model")
            s.type("cl3")
            #expect(s.text.hasPrefix(new + "沒辦法"), "\(name): \(s.text)")
            #expect(s.committed.isEmpty, "\(name)")
        }
    }

    @Test("CE46: a pick in the middle keeps the text on both sides")
    func pickInTheMiddle() throws {
        let s = try Keep()
        let new = try s.pick("沒")
        s.type("ji3")
        #expect(s.text == "我" + new + "辦法我")
    }

    @Test("CE46 control: without a pick, typing still decodes the whole buffer again")
    func noPickStillRedecodes() throws {
        let s = try Keep()
        s.press(.left)
        s.press(.right)
        s.type("ji3")
        #expect(s.session.key2TextInput == sentenceKeys + "ji3")
        #expect(s.session.lockedSegments.isEmpty)
    }

    @Test("CE47: a confirmed 辦 stays when typing goes on, by digit, click or Space")
    func confirmedCharacterStays() throws {
        for way in ["digit", "click", "space"] {
            let s = try Keep()
            try s.focus("辦")
            s.press(.down)
            #expect(s.session.currentCandidates.first?.text == "辦")
            switch way {
            case "digit": s.type("1")
            case "click": #expect(s.session.selectInCandidateWindow(0) == nil)
            default: s.press(.space)
            }
            #expect(s.text == "我沒辦法", "\(way)")
            #expect(s.session.lockedSegments.isEmpty, "\(way): the original text is not a lock")
            s.type("ji3")
            #expect(s.text == "我沒辦法我", "\(way)")
            s.press(.enter)
            #expect(s.committed == "我沒辦法我", "\(way)")
            #expect(s.learned.isEmpty && s.memory.isEmpty, "\(way)")
        }
    }

    @Test("CE47: between the pick and the next key no late result changes the shown text")
    func lateResultsAfterAConfirmation() throws {
        let s = try Keep()
        try s.focus("辦")
        s.press(.down)
        s.type("1")
        s.toEnd()
        #expect(!s.session.canConvertActiveTail && !Key2TextPolicy.shouldConvert(s.session))
        #expect(!s.session.insertGenerated(["我沒但法"], ifBuffer: s.session.key2TextInput))
        #expect(!s.session.promote(1, ifBuffer: s.session.buffer))
        #expect(!s.session.deepen())
        #expect(s.text == "我沒辦法")
    }

    @Test("CE47: the deeper decode after a pause does not run on a confirmed sentence, and does without one")
    func noDeeperDecodeAfterAConfirmation() throws {
        let control = try Keep("ao6vu;3q2lr3", model: [])
        #expect(control.session.deepen(), "positive control: this input changes")

        let s = try Keep("ao6vu;3q2lr3", model: [])
        let shown = s.text
        s.press(.left)
        s.press(.down)
        s.type("1")
        s.toEnd()
        #expect(!s.session.deepen())
        #expect(s.text == shown)
    }

    @Test("CE48: Backspace after an edit decodes only the last character again")
    func backspaceAfterAnEdit() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.toEnd()
        s.press(.backspace)
        #expect(s.text.hasPrefix(new + "沒辦"), "\(s.text)")
        #expect(s.session.key2TextInput == "z8")
        s.model("法")
        #expect(s.text == new + "沒辦法")
        s.press(.backspace)
        s.press(.backspace)
        #expect(s.text == new + "沒辦")
        s.press(.backspace)
        #expect(s.text.hasPrefix(new + "沒"), "\(s.text)")
        #expect(s.session.key2TextInput == "20")
    }

    @Test("CE48: Backspace into a word nobody changed keeps the word's other characters")
    func backspaceIntoAWord() throws {
        let s = try Keep("w8 y94ej/ m06", model: [])
        try #require(s.session.segmentTexts == ["他在", "公園"])
        try s.focus("他在")
        s.press(.down)
        let row = try #require(s.session.currentCandidates.firstIndex { $0.text == "她在" })
        #expect(s.session.selectInCandidateWindow(row) == nil)
        s.toEnd()
        s.press(.backspace)
        #expect(s.session.segmentTexts.prefix(2) == ["她在", "公"], "\(s.session.segmentTexts)")
        #expect(s.session.key2TextInput == "m0")
        s.type("6")
        #expect(s.text.hasPrefix("她在公"), "\(s.text)")
    }

    @Test("CE49: a comma after an edit, then more typing, and Backspace over both keep the sentence")
    func punctuationAfterAnEdit() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.type("<")
        #expect(s.text == new + "沒辦法，")
        s.type("ji3")
        #expect(s.text == new + "沒辦法，我")
        for _ in 0..<4 { s.press(.backspace) }
        #expect(s.text == new + "沒辦法")
        s.type("ji3")
        #expect(s.text == new + "沒辦法我")
        #expect(s.committed.isEmpty)
    }

    @Test("CE58: deleting the mark just typed is an undo: the same text, the same candidates, no new guess")
    func deletedMarkIsAnUndo() throws {
        for marks in ["<", "<>"] {
            let s = try Keep()
            let before = s.session.currentCandidates.map(\.text)
            try #require(before.contains("我沒但法"))
            s.type(marks)
            #expect(s.text.hasPrefix("我沒辦法，"), "\(marks)")
            for _ in marks { s.press(.backspace) }
            #expect(s.text == "我沒辦法" && s.session.buffer == sentenceKeys, "\(marks)")
            #expect(s.session.currentCandidates.map(\.text) == before, "\(marks)")
            #expect(s.session.hasGeneratedForCurrentBuffer && !s.session.deepen(), "\(marks): not asked again")
            // As if the mark was never typed: the whole sentence goes on.
            s.type("cl3")
            #expect(s.session.key2TextInput == sentenceKeys + "cl3", "\(marks)")
            s.model("我沒辦法好")
            s.press(.enter)
            #expect(s.committed == "我沒辦法好", "\(marks)")
            #expect(s.learned.isEmpty && s.memory.isEmpty, "\(marks): a mark is no pick")
        }
    }

    @Test("CE58: the undo keeps the shown text also when the model had not answered before the mark")
    func deletedMarkWithoutAnAnswer() throws {
        let s = try Keep(model: [])
        let shown = s.text, before = s.session.currentCandidates.map(\.text)
        for _ in 0..<2 {
            s.type("<")
            s.press(.backspace)
            #expect(s.text == shown && s.session.currentCandidates.map(\.text) == before)
            #expect(s.session.hasGeneratedForCurrentBuffer && !s.session.deepen())
        }
        #expect(s.text == shown)
    }

    @Test("CE58 control: after more typing, or a change before the mark, the text stays fixed when the mark is deleted")
    func laterDeletedMarkIsNoUndo() throws {
        let typed = try Keep()
        typed.type("<ji3")
        for _ in 0..<4 { typed.press(.backspace) }
        let picked = try Keep()
        picked.type("<")
        let new = try picked.pick("我")
        picked.toEnd()
        picked.press(.backspace)
        for (name, s, text) in [("typed", typed, "我沒辦法"), ("picked", picked, new + "沒辦法")] {
            #expect(s.text == text && s.session.buffer == sentenceKeys, "\(name)")
            #expect(s.session.key2TextInput.isEmpty, "\(name)")
            s.type("cl3")
            #expect(s.session.key2TextInput == "cl3", "\(name)")
            s.model("好")
            #expect(s.text == text + "好", "\(name)")
        }
        picked.press(.enter)
        #expect(picked.memory == [["ji3", new]])
    }

    @Test("CE61: a confirmed or changed character, a mark and its deletion: the candidates are back, and the text still waits to be fixed", arguments: ["<", "<>"])
    func deletedMarkAfterAPick(marks: String) throws {
        for change in [false, true] {
            let s = try Keep()
            var shown = "我沒辦法"
            if change {
                shown = try s.pick("我") + "沒辦法"
            } else {
                try s.focus("辦")
                s.press(.down)
                s.type("1")
            }
            s.toEnd()
            let before = s.session.currentCandidates.map(\.text)
            try #require(before.count > 1)
            s.type(marks)
            for _ in marks { s.press(.backspace) }
            #expect(s.text == shown && s.session.buffer == sentenceKeys, "change \(change)")
            #expect(s.session.currentCandidates.map(\.text) == before, "change \(change)")
            // Still waiting: no late result changes it, and the next key fixes it.
            #expect(!s.session.canConvertActiveTail && !Key2TextPolicy.shouldConvert(s.session), "change \(change)")
            #expect(!s.session.insertGenerated(["我沒但法"], ifBuffer: s.session.key2TextInput), "change \(change)")
            #expect(!s.session.promote(1, ifBuffer: s.session.buffer) && !s.session.deepen(), "change \(change)")
            s.type("ji3")
            #expect(s.text == shown + "我" && s.session.key2TextInput == "ji3", "change \(change)")
            s.press(.enter)
            #expect(s.committed == shown + "我", "change \(change)")
            #expect(s.memory == (change ? [["ji3", String(shown.prefix(1))]] : []), "change \(change)")
        }
    }

    @Test("CE61: the mark may come right after the pick, with the cursor still on the character")
    func markWithTheCursorOnThePick() throws {
        let s = try Keep()
        let before = s.session.currentCandidates.map(\.text)
        try s.focus("辦")
        s.press(.down)
        s.type("1")
        s.type("<")
        #expect(s.text == "我沒辦法，")
        s.press(.backspace)
        #expect(s.text == "我沒辦法" && s.session.segmentCursor == nil)
        #expect(s.session.currentCandidates.map(\.text) == before)
        s.type("ji3")
        #expect(s.text == "我沒辦法我" && s.session.key2TextInput == "ji3")
    }

    @Test("CE61 control: after a mark, a pick and another mark only the second mark is an undo")
    func pickBetweenTwoMarks() throws {
        for change in [false, true] {
            let s = try Keep()
            s.type("<")
            var shown = "我沒辦法"
            if change {
                shown = try s.pick("我") + "沒辦法"
            } else {
                try s.focus("沒辦法")  // before a mark the segments are words
                s.press(.down)
                s.type("1")
            }
            s.toEnd()
            s.type(">")
            s.press(.backspace)
            #expect(s.text == shown + "，", "change \(change)")
            s.press(.backspace)
            #expect(s.text == shown && s.session.buffer == sentenceKeys, "change \(change)")
            #expect(s.session.key2TextInput.isEmpty, "change \(change): fixed, as after any pick")
        }
    }

    @Test("CE58: the key after a deleted mark may still finish the last syllable")
    func toneAfterADeletedMark() throws {
        for (typed, asked) in [("<", "ji3ul4"), ("<j", "ul4")] {
            let s = try Keep("ji3ul", model: ["我腰"])
            s.type(typed)
            for _ in typed { s.press(.backspace) }
            #expect(s.text == "我腰", "\(typed)")
            s.type("4")
            #expect(s.session.key2TextInput == asked, "\(typed)")
            #expect(s.text == "我要", "\(typed)")
        }
    }

    @Test("CE59: change a character, type a mark, type on, change a character before the mark: both changes stay, and only they are learned")
    func changesOnBothSidesOfTheMark() throws {
        let s = try Keep()
        let first = try s.pick("我")
        s.type("<")
        s.type("ji3")
        s.model("我")
        #expect(s.text == first + "沒辦法，我")
        let second = try s.pick("沒")
        #expect(s.text == first + second + "辦法，我")
        s.type("cl3")
        s.model("好")
        #expect(s.text == first + second + "辦法，我好")
        #expect(s.committed.isEmpty && s.learned.isEmpty, "nothing is sent or learned before Enter")
        s.press(.enter)
        #expect(s.committed == first + second + "辦法，我好")
        #expect(s.learned == [["ji3", first], ["ao6", second]])
        #expect(Set(s.memory) == [["ji3", first], ["ao6", second]])
    }

    @Test("CE50: Enter learns only the character the user changed, never the ones that were only kept")
    func learnsOnlyThePick() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.toEnd()
        try s.focus("辦")
        s.press(.down)
        s.type("1")
        s.type("ji3")
        s.press(.enter)
        #expect(s.committed == new + "沒辦法我")
        #expect(s.learned == [["ji3", new]])
        #expect(s.memory == [["ji3", new]], "no entry for the whole sentence or a kept character")
    }

    @Test("CE50: after an edit, a key under Secure Input drops the composition and nothing is learned")
    func secureInputAfterAnEdit() throws {
        let s = try Keep()
        _ = try s.pick("我")
        s.setSecure(true)
        #expect(s.session.handle(.char("j")) == Response(consumed: false, commit: nil))
        #expect(s.text.isEmpty)
        s.setSecure(false)
        s.type("ji3")
        #expect(s.session.canConvertActiveTail, "the next composition starts clean")
        s.press(.enter)
        #expect(s.committed == "我")
        #expect(s.learned.isEmpty && s.memory.isEmpty)
    }

    @Test("CE51: a tone finishes the last shown syllable: 要 stays, 腰 (ul) becomes a ul4 reading")
    func toneFinishesTheLastSyllable() throws {
        let kept = try Keep("ji3ul", model: ["我要"])
        let a = try kept.pick("我")
        kept.toEnd()  // on the segment the digit would be swallowed (CE54)
        kept.type("4")
        #expect(kept.text == a + "要")
        #expect(kept.session.buffer == "ji3ul4")
        #expect(kept.session.key2TextInput.isEmpty, "要 took the tone key")
        kept.type("ji3")
        #expect(kept.text == a + "要我")

        let changed = try Keep("ji3ul", model: ["我腰"])
        let b = try changed.pick("我")
        changed.toEnd()
        changed.type("4")
        #expect(changed.session.key2TextInput == "ul4")
        #expect(changed.text == b + "要")
    }

    @Test("CE51: the rest of an English word joins it")
    func englishWordGoesOn() throws {
        let s = try Keep("ji3ul4meet", model: ["我要 meet"])
        let new = try s.pick("我")
        s.type("ing")
        #expect(s.session.key2TextInput == "meeting")
        s.model("meeting")
        #expect(s.text == new + "要 meeting")
    }

    @Test("CE51: after 2026 a letter starts new text, and a digit still belongs to the number", arguments: [
        ("s", "s"), ("7", "20267"),
    ])
    func keyAfterANumber(key: String, asked: String) throws {
        let s = try Keep("ji3ul42026", model: ["我要2026"])
        let new = try s.pick("我")
        s.toEnd()
        s.type(key)
        #expect(s.session.key2TextInput == asked)
        #expect(s.text.hasPrefix(new + "要2026"), "\(s.text)")
    }

    @Test("CE51: when the last character itself was changed, a Space does not join it and the next syllable drops the Space")
    func spaceAfterAChangedLastCharacter() throws {
        let s = try Keep()
        let new = try s.pick("法")
        s.toEnd()
        s.press(.space)
        #expect(s.text.hasPrefix("我沒辦" + new), "\(s.text)")
        #expect(s.session.key2TextInput == " ")
        s.type("ji3")
        #expect(s.text == "我沒辦" + new + "我")
    }

    @Test("CE51: a Space after a finished syllable changes no text, and Backspace takes only the Space back")
    func spareSpace() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.toEnd()
        s.press(.space)
        #expect(s.text == new + "沒辦法")
        #expect(s.session.buffer == sentenceKeys + " ")
        s.press(.backspace)
        #expect(s.text == new + "沒辦法")
        #expect(s.session.buffer == sentenceKeys)
        s.press(.space)
        s.type("ji3")
        #expect(s.text == new + "沒辦法我")
    }

    @Test("CE52: before and after typing goes on, Tab still finds the least certain word, 辦")
    func tabAfterAnEdit() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.toEnd()
        s.press(.tab)
        #expect(s.session.segmentCursor == 2 && s.session.isSelecting)
        s.press(.escape)
        #expect(s.text == new + "沒辦法" && s.session.segmentCursor == nil)
        s.type("ji3")
        s.model("我")
        s.press(.tab)
        #expect(s.session.segmentCursor == 2 && s.session.isSelecting)
        #expect(s.session.currentCandidates.contains { $0.text == "但" })
        #expect(s.text == new + "沒辦法我")
    }

    @Test("CE52: Esc still restores an unconfirmed highlight, and the earlier pick stays")
    func escapeAfterAnEdit() throws {
        let s = try Keep()
        let new = try s.pick("我")
        s.toEnd()
        _ = try s.open("辦")
        s.press(.down)
        #expect(s.text != new + "沒辦法")
        s.press(.escape)
        #expect(s.text == new + "沒辦法")
        s.press(.escape)
        s.type("ji3")
        #expect(s.text == new + "沒辦法我")
    }

    @Test("CE52: an in-place retype changes only its character, and typing on keeps the sentence")
    func retypeThenType() throws {
        let s = try Keep()
        try s.focus("沒")
        s.press(.backspace)
        #expect(s.session.isRetyping)
        s.type("su3")
        s.press(.right)
        #expect(s.text == "我你辦法")
        s.type("ji3")
        #expect(s.text == "我你辦法我")
        s.press(.enter)
        #expect(s.committed == "我你辦法我")
    }

    @Test("CE52: Vim mode confirms into Normal mode, and typing after Esc keeps the sentence")
    func vimAfterAnEdit() throws {
        let s = try Keep(vim: true)
        s.press(.left)
        s.press(.left)
        #expect(s.session.segmentTexts[s.session.segmentCursor ?? 0] == "辦")
        s.type("j")
        #expect(s.session.isSelecting)
        s.press(.enter)
        #expect(!s.session.isSelecting && s.session.segmentCursor == 2 && s.committed.isEmpty)
        s.type("h")
        #expect(s.session.segmentCursor == 1 && s.text == "我沒辦法")
        s.press(.escape)
        s.type("ji3")
        #expect(s.text == "我沒辦法我")
    }

    @Test("CE52: after an edit Key2Text is asked for the new keys only")
    func modelSeesOnlyTheNewKeys() throws {
        let s = try Keep()
        let new = try s.pick("我")
        #expect(!Key2TextPolicy.shouldConvert(s.session))
        s.type("ji3cl3")
        #expect(s.session.key2TextInput == "ji3cl3")
        #expect(s.model("握好"))
        #expect(s.text == new + "沒辦法握好")
    }

    @Test("CE53: macOS picks and iPhone picks show the same text for the same later keys", arguments: [
        ["j", "i", "3"], ["j", "i", "3", "c", "l", "3"], ["BS"], ["BS", "BS", "BS"],
        ["BS", "BS", "BS", "BS"], ["BS", "3"], ["j", "i", "3", "BS", "BS", "BS", "BS"],
    ])
    func sameRuleOnBothPlatforms(later: [String]) throws {
        let mac = try Keep()
        let new = try mac.pick("我")
        mac.toEnd()

        let phone = try Keep()
        try phone.pickOnPhone(at: 0, new)
        #expect(phone.text == mac.text)

        for key in later {
            for s in [mac, phone] { if key == "BS" { s.press(.backspace) } else { s.type(key) } }
            #expect(mac.text == phone.text, "\(later) at \(key)")
            #expect(mac.session.key2TextInput == phone.session.key2TextInput, "\(later) at \(key)")
            #expect(mac.text.hasPrefix(new + "沒"), "\(mac.text)")
        }
    }

    @Test("CE54: with the list closed a digit on the picked segment is swallowed; at the end it is a key again")
    func digitOnTheSegmentAfterAClick() throws {
        let s = try Keep("ji3ul", model: ["我要"])
        let new = try s.pick("我")
        #expect(!s.session.isSelecting && s.session.segmentCursor == 0)
        for digit in 1...9 {
            #expect(s.session.handle(Key.typed(String(digit))) == Response(consumed: true, commit: nil), "\(digit)")
            #expect(s.text == new + "要" && s.session.buffer == "ji3ul", "\(digit)")
            #expect(s.session.segmentCursor == 0 && !s.session.isSelecting, "\(digit)")
        }
        #expect(s.learned.isEmpty && s.memory.isEmpty)
        s.toEnd()
        s.type("4")
        #expect(s.session.buffer == "ji3ul4" && s.text == new + "要")
    }

    @Test("CE55: iPhone segment lock fixes only the locked part; the rest is still decoded with the new keys")
    func phoneSegmentLock() throws {
        let s = try Keep("ji3q/6u.3cp3cjo45j3", model: ["我朋友很會煮", "我朋友很會主"])
        let prefix = try #require(s.session.segmentPrefixCandidates().first { $0.text == "我朋友" })
        #expect(s.session.lockSegment(prefix))
        s.type("ji3")
        #expect(s.session.key2TextInput == "cp3cjo45j3ji3")
        #expect(s.text.hasPrefix("我朋友"), "\(s.text)")
    }

    @Test("CE55: after an iPhone undo nothing is fixed: typing and Backspace decode the whole buffer again")
    func phoneUndo() throws {
        for (key, asked) in [("3", sentenceKeys + "3"), ("BS", String(sentenceKeys.dropLast()))] {
            let s = try Keep()
            try s.pickOnPhone(at: 0, "握")
            #expect(s.text == "握沒辦法")
            #expect(s.session.undoInlineEdit() != nil)
            #expect(s.text == "我沒辦法")
            if key == "BS" { s.press(.backspace) } else { s.type(key) }
            #expect(s.session.key2TextInput == asked, "\(key)")
        }
    }

    @Test("CE55: an iPhone pick fixes an unfinished English word at once: the next letters are new text")
    func phoneUnfinishedEnglish() throws {
        let s = try Keep("ji3ul4meet", model: ["我要 meet"])
        try s.pickOnPhone(at: 0, "握")
        s.type("ing")
        #expect(s.session.key2TextInput == "ing")
        #expect(s.text.hasPrefix("握要 meet"), "\(s.text)")
    }
}

/// The rule engine reads every one of these keys as other words than the model's sentence.
/// `segments`: what the first `←` splits it into; `own`: the keys of each segment, without Spaces around them.
private let readDifferently: [(keys: String, shown: String, segments: [String], own: [String])] = [
    ("ji3ul42026", "我要2026", ["我", "要", "2026"], ["ji3", "ul4", "2026"]),
    ("ji3ul4 2026", "我要 2026", ["我", "要", "2026"], ["ji3", "ul4", "2026"]),
    // Four parts between tone keys and four characters: counting puts 2 on the Space.
    ("ji3ul4 23", "我要23", ["我", "要", "23"], ["ji3", "ul4", "23"]),
    ("meeting 32u03", "meeting 3點", ["meeting", "3", "點"], ["meeting", "3", "2u03"]),
    ("283eo30912345678", "打給0912345678", ["打", "給", "0912345678"], ["283", "eo3", "0912345678"]),
    ("iphone16cp3ejo4", "iPhone16很貴", ["iPhone16", "很", "貴"], ["iphone16", "cp3", "ejo4"]),
    ("eo3ji320ek7", "給我20個", ["給", "我", "20", "個"], ["eo3", "ji3", "20", "ek7"]),
    ("ji3ul4mp3", "我要 mp3", ["我", "要", "mp3"], ["ji3", "ul4", "mp3"]),
    ("nj/4tj npm c.4s/6m/4", "送出 npm 後能用", ["送", "出", "npm", "後", "能", "用"], ["nj/4", "tj", "npm", "c.4", "s/6", "m/4"]),
    ("nj/4tj npm c.4yml s/6m/4", "送出 npm 後 yml 能用", ["送", "出", "npm", "後", "yml", "能", "用"],
     ["nj/4", "tj", "npm", "c.4", "yml", "s/6", "m/4"]),
    ("vu0 ql3npm 0 5j; ", "先跑生育安裝", ["先", "跑", "生育", "安", "裝"], ["vu0", "ql3", "npm", "0", "5j;"]),
]

private func trimmed(_ keys: String) -> String { keys.trimmingCharacters(in: .whitespaces) }

/// Keys that move or open a list, and never step to another row: `T` is Tab, `B` Shift+Tab, `E` Esc.
private let walks = [
    "←←←←←←←→→→→→→→", "←→←←→", "T", "T←←←→→→→", "T→→←←←", "TE←←→→→", "TBB",
    "↓←←←→→→→", "↓→→←←←", "←↓", "←↓←←→→→", "←←↓E→→→",
]

private func walkKey(_ name: Character) -> Key {
    switch name {
    case "←": .left
    case "→": .right
    case "↓": .down
    case "T": .tab
    case "B": .shiftTab
    default: .escape
    }
}

// Spec 036 Behavior 2: moving the cursor never changes the text on screen.
@Suite struct MovingKeepsTheTextTests {
    @Test("CE56: no order of ←, →, Tab and ↓ changes a sentence that the rule engine reads differently", arguments: readDifferently.indices)
    func movingKeepsTheText(index: Int) throws {
        let (keys, shown, segments, own) = readDifferently[index]
        for vim in [false, true] {
            for walk in walks {
                let s = try Keep(keys, model: [shown], vim: vim)
                for (step, name) in walk.enumerated() {
                    s.press(walkKey(name))
                    #expect(s.text == shown && s.session.buffer == keys, "\(walk) step \(step) vim \(vim): \(s.text)")
                }
                #expect(s.committed.isEmpty && s.learned.isEmpty, "\(walk)")
            }
        }
        let s = try Keep(keys, model: [shown])
        s.press(.left)
        #expect(s.session.segmentTexts == segments)
        #expect(s.session.segmentKeys.joined() == keys, "every key belongs to one segment")
        #expect(s.session.segmentKeys.map(trimmed) == own, "every segment has its own keys")
        s.press(.right)
        for _ in segments { s.press(.left) }
        s.toEnd()
        s.press(.enter)
        #expect(s.committed == shown)
        #expect(s.learned.isEmpty && s.memory.isEmpty)

        let mark = try Keep(keys, model: [shown])
        mark.type("<")
        #expect(mark.text.dropLast() == shown, "a comma splits the sentence too: \(mark.text)")
        #expect(mark.session.segmentKeys.joined() == keys + "<")
        for (text, keys) in zip(mark.session.segmentTexts, mark.session.segmentKeys) {
            if let i = segments.firstIndex(of: text) { #expect(trimmed(keys) == own[i], "\(text) after a comma") }
        }
    }

    @Test("CE60: digits keep their own keys when the tone keys give as many parts as there are characters")
    func digitsAreNoSyllables() throws {
        let s = try Keep("ji3ul4 23", model: ["我要23"])
        try s.focus("要")
        #expect(s.session.segmentTexts == ["我", "要", "23"] && s.session.segmentKeys == ["ji3", "ul4 ", "23"])
        let phone = try Keep("ji3ul4 23", model: ["我要23"])
        let grains = try #require(phone.session.inlineDraft()).grains
        #expect(grains.map(\.text) == ["我", "要", "23"] && grains.map(\.keys) == ["ji3", "ul4 ", "23"])
        // A change of 要 and one Backspace: only the digits lose a key.
        try phone.pickOnPhone(at: 1, "耀")
        #expect(phone.text == "我耀23")
        phone.press(.backspace)
        #expect(phone.session.key2TextInput == "2" && phone.text.hasPrefix("我耀"), "\(phone.text)")
    }

    @Test("CE56: a sentence that cannot be split with the same text stays one segment")
    func unsplittableStaysWhole() throws {
        // `-` has no keys of its own, and the rule engine reads 2026 as ㄉ玵.
        let keys = "ji3ul4 2026", text = "我要-2026"
        let s = try Keep(keys, model: [text])
        for key in [Key.left, .right, .tab, .left, .right] {
            s.press(key)
            #expect(s.text == text)
            #expect(s.session.segmentTexts == [text] && s.session.segmentKeys == [keys], "\(s.session.segmentTexts)")
        }
        s.type("<")
        #expect(s.text.hasPrefix(text) && s.session.segmentTexts.first == text && s.session.segmentKeys.first == keys)
    }

    @Test("CE60: Chinese that its keys do not spell is one segment next to a word, unless the word's keys stand at two places")
    func wholeRunNextToAWord() throws {
        let s = try Keep("npm a ji3", model: ["生育 a 我"])
        s.press(.left)
        #expect(s.text == "生育 a 我")
        #expect(s.session.segmentTexts == ["生育", "a", "我"] && s.session.segmentKeys == ["npm ", "a ", "ji3"], "\(s.session.segmentTexts) \(s.session.segmentKeys)")
        // The `a` of `a87` (嗎) is not the word.
        let two = try Keep("ji3a87npm a ji3", model: ["我嗎生育 a 我"])
        two.press(.left)
        #expect(two.text == "我嗎生育 a 我" && !two.session.segmentKeys.contains { $0.hasPrefix("87") }, "\(two.session.segmentKeys)")
    }

    @Test("CE56: 有 v1.2 splits into 有 on `u.3` and v1.2 on its own keys; the space between them stays")
    func versionNumberSplits() throws {
        let s = try Keep("u.3v1.2", model: ["有 v1.2"])
        for key in [Key.left, .right, .tab, .left, .right] {
            s.press(key)
            #expect(s.text == "有 v1.2")
            #expect(s.session.segmentTexts == ["有", "v1.2"] && s.session.segmentKeys == ["u.3", "v1.2"])
        }
        s.type("<")
        #expect(s.text == "有 v1.2,")
        #expect(s.session.segmentTexts == ["有", "v1.2", ","] && s.session.segmentKeys == ["u.3", "v1.2", "<"])
    }

    @Test("CE56: the segments around 2026 and npm can still be changed, and nothing else changes")
    func editAroundTheOtherReading() throws {
        let year = try Keep("ji3ul42026", model: ["我要2026"])
        let a = try year.pick("要")
        #expect(year.text == "我" + a + "2026", "no space appears before the digits")
        year.type("ji3")
        #expect(year.text.hasPrefix("我" + a + "2026"), "\(year.text)")

        let npm = try Keep("nj/4tj npm c.4s/6m/4", model: ["送出 npm 後能用"])
        let b = try npm.pick("後")
        #expect(npm.text == "送出 npm " + b + "能用")
        npm.press(.enter)
        #expect(npm.memory == [["c.4", b]])
    }

    @Test("CE57: iPhone: opening a character by tap or space slide, and the segment panel, keep the text too", arguments: readDifferently.indices)
    func phoneKeepsTheText(index: Int) throws {
        let (keys, shown, segments, own) = readDifferently[index]
        let s = try Keep(keys, model: [shown])
        let draft = try #require(s.session.inlineDraft())
        #expect(draft.text == shown && draft.grains.map { $0.text + $0.separatorAfter }.joined() == shown)
        for grain in draft.grains {
            // 生 and 育 share the keys of one segment that cannot be split: neither claims them.
            let i = segments.firstIndex(of: grain.text)
            #expect(trimmed(grain.keys) == (i.map { own[$0] } ?? ""), "\(grain.text)")
        }
        let panel = try #require(s.session.segmentEditSnapshot())
        #expect(panel.text == shown && panel.pieces.map(\.keys).joined() == keys)
        #expect(s.text == shown && s.session.buffer == keys, "reading changes nothing")

        let target = try #require(draft.grains.firstIndex { $0.language == .zh && $0.isEditable })
        let grain = draft.grains[target]
        try s.pickOnPhone(at: target, "握")
        let before = draft.grains[..<target].map { $0.text + $0.separatorAfter }.joined()
        let after = draft.grains[(target + 1)...].map { $0.text + $0.separatorAfter }.joined()
        #expect(s.text == before + "握" + grain.separatorAfter + after, "\(s.text)")
    }
}
