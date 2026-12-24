import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 071: a punctuation mark stays in the sentence being typed on the iPhone. The Key2Text sentences are the
// shipped v4.2 model's answers (`taipo trace … --domain ios`, 2026-12-19), fed with `insertGenerated`.

/// A host field: what it shows as marked text, and every text it got for good.
private final class Host: TextTarget {
    private(set) var marked = ""
    private(set) var sent: [String] = []
    /// Every write, in order.
    var writes: [String] = []

    func insert(_ string: String) { marked = ""; writes.append("insert \(string)"); sent.append(string) }
    func setMarked(_ string: String) { writes.append("mark \(string)"); marked = string }
    func unmark() {
        writes.append("unmark")
        if !marked.isEmpty { sent.append(marked) }
        marked = ""
    }
    func deleteBackward() { writes.append("delete") }
    func moveCursor(by offset: Int) { writes.append("cursor \(offset)") }
}

/// Session, bridge and outlet, wired as in `KeyboardModel` (iOS/Keyboard/KeyboardViewController.swift).
private final class Phone {
    let host = Host()
    var modelRuns = true, isTrialOn: Bool, isSecure = false
    private static let smallRankings = Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-071-lexicon-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        return try Decoder.FixtureRankings(lexicon: smallLexicon(in: dir))
    }
    private let dir: URL
    private(set) var bridge: KeyboardBridge!
    /// Keys and text of everything the personal dictionary was given.
    private(set) var learned: [[String]] = []
    var session: CompositionSession { bridge.session }

    /// The keyboard never learns; `learning` shows what would be learned if it did.
    init(trial: Bool = true, small: Bool = false, learning: Bool = false) throws {
        isTrialOn = trial
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-071-\(UUID().uuidString)")
        let rankings = try (small ? Self.smallRankings : compositionFixtureRankings).get()
        let decoder = try Decoder(lexicon: rankings.lexicon, userDictionaryURL: dir.appendingPathComponent("user.json"))
        decoder.fixtureRankings = rankings
        let session = CompositionSession(
            decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { [unowned self] in
                modelRuns || (isTrialOn && !isSecure && bridge?.session.isWholeSentenceDraft == true)
            },
            isSecureInput: { [unowned self] in isSecure },
            keepPunctuationInComposition: { [unowned self] in isTrialOn })
        session.onLearn = { [unowned self] in learned.append([$0, $1]) }
        bridge = KeyboardBridge(session: session, target: HostOutlet(host: host) { [unowned self] in isSecure ? nil : 0 })
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    /// The bundled rows of a few characters: a draft of hundreds of keys decodes quickly.
    private static func smallLexicon(in dir: URL) throws -> Lexicon {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let en = dir.appendingPathComponent("en.tsv")
        try "the\t100\n".write(to: en, atomically: true, encoding: .utf8)
        let zh = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/segment-prefix-slips-zh.tsv")
        return try Lexicon(zhURL: zh, enURL: en)
    }

    func type(_ keys: String) { for ch in keys { bridge.press(ch == " " ? .space : .char(ch)) } }

    /// The iPhone sends the mark itself, not the key of a Mac.
    func mark(_ marks: String) { for ch in marks { bridge.press(.punctuation(ch)) } }

    /// The model answers for the clause being typed.
    func answer(_ text: String) throws {
        _ = bridge.insertGenerated([text], ifBuffer: session.key2TextInput)  // false when the draft already shows it
        try #require(host.marked.hasSuffix(text), "the draft shows \(host.marked)")
    }

    func clause(_ keys: String, _ text: String) throws {
        type(keys)
        try answer(text)
    }

    /// A tap on character `index` of the draft and on `text` in its list: the calls of
    /// `InlineDraftCoordinator.pick` (iOS/Keyboard). `keys`: the keys of another reading.
    func change(_ index: Int, to text: String, keys: String? = nil) throws {
        let target = try #require(session.inlineDraft()?.target(at: index))
        let request = try #require(session.nearReadingRequest(for: target), "the keyboard opens the list with its readings")
        guard case .applied = session.applyNearReading(NearCharacter(text: text, keys: keys), for: request) else {
            Issue.record("not applied: \(index) \(text)")
            return
        }
        bridge.syncMarkedText()
    }

    /// 「復原」, as `InlineDraftCoordinator.undo`.
    func undo() throws {
        try #require(session.undoInlineEdit() != nil)
        bridge.syncMarkedText()
    }
}

private let keys1 = "ji3ao6204z83", text1 = "我沒辦法"
private let friendKeys = "ji3q/6u.3cp3cjo45j3", friendText = "我朋友很會煮"

@Suite("Spec 071: a punctuation mark stays in the sentence")
struct PunctuationStaysTests {
    @Test("ST1: 我沒辦法 ， 我: nothing is sent while typing, and Enter sends the whole sentence once")
    func theWholeSentenceIsSentOnce() throws {
        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        #expect(phone.host.marked == "我沒辦法，")
        try phone.clause("ji3", "我")
        #expect(phone.host.marked == "我沒辦法，我")
        #expect(phone.host.sent == [])
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我沒辦法，我"])
        #expect(phone.session.buffer.isEmpty && phone.host.marked.isEmpty)
        // Nothing is left: the next one is the line break of the key itself.
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我沒辦法，我", "\n"])
    }

    @Test("ST2: every mark of the keyboard stays and adds one byte to the keys; marks in a row go one by one")
    func everyMark() throws {
        for c in "，。？！、：；…～「」" {
            let phone = try Phone()
            try phone.clause("ji3", "我")
            phone.mark(String(c))
            #expect(phone.host.marked == "我\(c)" && phone.host.sent == [], "\(c)")
            #expect(phone.session.buffer.utf8.count == 4, "\(c)")
            #expect(phone.session.key2TextInput == "", "\(c) is no key for the model")
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == "我" && phone.session.buffer == "ji3", "\(c)")
        }
        let phone = try Phone()
        try phone.clause("ji3", "我")
        phone.mark("，，。")
        #expect(phone.host.marked == "我，，。" && phone.session.buffer == "ji3<<>")
        for left in ["我，，", "我，", "我"] {
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == left)
        }
        #expect(phone.host.sent == [] && phone.session.buffer == "ji3")
    }

    @Test("ST2: the stored key is one byte for every mark; a key of a Mac stays itself")
    func storedKeys() {
        for row in Punctuation.rows {
            #expect(Punctuation.storedKey(for: row.key) == row.key)
            #expect(Punctuation.storedKey(for: Character(row.full)) == row.key, "\(row.full)")
        }
        #expect(Punctuation.storedKey(for: "…") == "~" && Punctuation.storedKey(for: "～") == "~")
    }

    @Test("ST3: a mark with no draft is sent at once")
    func noDraft() throws {
        let phone = try Phone()
        phone.mark("，「")
        #expect(phone.host.sent == ["，", "「"])
        #expect(phone.session.buffer.isEmpty && phone.host.marked.isEmpty)
    }

    @Test("ST4: a mark never changes the text before it, with the mark of the iPhone and with the key of a Mac")
    func theTextBeforeStays() throws {
        for c: Character in ["，", "<"] {
            let phone = try Phone()
            // The rule engine reads other words here: 我 美 法.
            try phone.clause("ji3ao20z83", text1)
            phone.bridge.press(.punctuation(c))
            #expect(phone.host.marked == "我沒辦法，", "\(c)")
            phone.bridge.press(.enter)
            #expect(phone.host.sent == ["我沒辦法，"], "\(c)")
        }
    }

    @Test("ST5: Backspace takes away only the mark, also while the model is stopped; the next one takes a key")
    func backspaceAfterTheMark() throws {
        for stops in [false, true] {
            let phone = try Phone()
            try phone.clause(keys1, text1)
            phone.mark("，")
            if stops { phone.modelRuns = false }
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == text1 && phone.session.buffer == keys1, "stops \(stops)")
            phone.mark("。")
            #expect(phone.host.marked == "我沒辦法。", "stops \(stops)")
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == text1, "stops \(stops)")
            phone.bridge.press(.backspace)
            #expect(phone.session.buffer == String(keys1.dropLast()), "stops \(stops)")
            #expect(phone.host.sent == [], "stops \(stops)")
        }
        // After another clause: the clause before the first mark stays too.
        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        try phone.clause("su3cl3", "你好")
        phone.mark("！")
        phone.bridge.press(.backspace)
        #expect(phone.host.marked == "我沒辦法，你好" && phone.session.key2TextInput == "su3cl3")
        // After more typing the clause stays fixed, and the model is asked for the new keys only.
        phone.mark("！")
        phone.type("ji3")
        for _ in 0 ..< 4 { phone.bridge.press(.backspace) }
        #expect(phone.host.marked == "我沒辦法，你好" && phone.session.key2TextInput == "")
        try phone.clause("ji3", "我")
        #expect(phone.host.marked == "我沒辦法，你好我" && phone.session.key2TextInput == "ji3")
    }

    @Test("ST5: a mark typed by mistake and deleted brings the whole-sentence candidates back, also while the model is stopped")
    func candidatesAfterADeletedMark() throws {
        for stops in [false, true] {
            let phone = try Phone()
            phone.type(keys1)
            #expect(phone.bridge.insertGenerated([text1, "我沒但法", "我煤辦法", "我沒半法"], ifBuffer: phone.session.key2TextInput))
            let before = phone.session.displayCandidates
            try #require(before.count >= 4)
            phone.mark("，")
            if stops { phone.modelRuns = false }
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == text1 && phone.session.displayCandidates == before, "stops \(stops)")
            #expect(phone.session.hasGeneratedForCurrentBuffer, "stops \(stops): not asked again")
        }
    }

    @Test("ST6: a character before the mark can be changed, only that one changes, and typing goes on")
    func changeACharacterBeforeTheMark() throws {
        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        try phone.clause("su3cl3", "你好")
        let draft = try #require(phone.session.inlineDraft())
        #expect(draft.text == "我沒辦法，你好")
        #expect(draft.grains.map(\.text) == ["我", "沒", "辦", "法", "，", "你", "好"])
        #expect(draft.target(at: 4) == nil, "the mark itself cannot be changed")
        try phone.change(0, to: "窩")
        #expect(phone.host.marked == "窩沒辦法，你好")
        phone.type("ji3")
        #expect(phone.session.key2TextInput == "ji3")
        try phone.answer("我")
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["窩沒辦法，你好我"])
    }

    @Test("ST6: digits with no space before them are one grain with their own keys; a mark, its deletion and a change add no space")
    func digitsBeforeTheMark() throws {
        let phone = try Phone()
        try phone.clause("ji3ul42026", "我要2026")
        phone.mark("，")
        #expect(phone.host.marked == "我要2026，")
        phone.bridge.press(.backspace)
        #expect(phone.host.marked == "我要2026")
        phone.mark("，")
        let grains = try #require(phone.session.inlineDraft()).grains
        #expect(grains.map(\.text) == ["我", "要", "2026", "，"])
        #expect(grains.prefix(3).map(\.keys) == ["ji3", "ul4", "2026"])
        try phone.change(1, to: "耀")
        #expect(phone.host.marked == "我耀2026，")
        try phone.clause("cl3", "好")
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我耀2026，好"])
    }

    @Test("ST6: the character next to digits: change, undo, change again, confirm and another reading add no space, before and after a mark", arguments: [false, true])
    func changeNextToDigits(hasMark: Bool) throws {
        let phone = try Phone(), end = hasMark ? "，" : ""
        try phone.clause("ji3ul42026", "我要2026")
        if hasMark { phone.mark("，") }
        let keys = phone.session.buffer
        func shows(_ text: String, keys: String, _ step: String) throws {
            #expect(phone.host.marked == text + end && phone.session.buffer == keys, "\(step)")
            let grains = try #require(phone.session.inlineDraft()).grains
            #expect(grains.map { $0.text + $0.separatorAfter }.joined() == text + end, "\(step)")
            #expect(grains.prefix(3).map(\.keys).joined() == keys.prefix(10), "\(step)")
            #expect(grains[2].text == "2026" && grains[2].keys == "2026", "\(step)")
        }
        try phone.change(1, to: "耀")
        try shows("我耀2026", keys: keys, "change")
        try phone.undo()
        try shows("我要2026", keys: keys, "undo")
        try phone.change(1, to: "耀")
        try phone.change(1, to: "要")
        try shows("我要2026", keys: keys, "change back")
        try phone.change(1, to: "耀")
        try phone.change(1, to: "耀")
        try shows("我耀2026", keys: keys, "confirm")
        let other = keys.replacingOccurrences(of: "ul4", with: "ul6")
        try phone.change(1, to: "搖", keys: "ul6")
        try shows("我搖2026", keys: other, "another reading")
        try phone.undo()
        try shows("我耀2026", keys: keys, "undo of another reading")
        try phone.change(0, to: "握")
        try shows("握耀2026", keys: keys, "the character before it")
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["握耀2026" + end])
    }

    @Test("ST14: change a character, type a mark, type on, change a character before the mark: both changes stay, sent once")
    func changesOnBothSidesOfTheMark() throws {
        for learning in [false, true] {
            let phone = try Phone(learning: learning)
            try phone.clause(keys1, text1)
            try phone.change(0, to: "窩")
            phone.mark("，")
            #expect(phone.host.marked == "窩沒辦法，")
            try phone.clause("ji3", "我")
            try phone.change(2, to: "但")
            #expect(phone.host.marked == "窩沒但法，我")
            try phone.clause("cl3", "好")
            #expect(phone.session.key2TextInput == "cl3")
            #expect(phone.host.sent == [] && phone.learned.isEmpty)
            phone.bridge.press(.enter)
            #expect(phone.host.sent == ["窩沒但法，我好"])
            // Only the two characters the user picked, never the ones a mark only kept.
            #expect(phone.learned == (learning ? [["ji3", "窩"], ["204", "但"]] : []))
        }
    }

    @Test("ST14: marks typed and deleted without a pick teach nothing")
    func marksAloneTeachNothing() throws {
        let phone = try Phone(learning: true)
        try phone.clause(keys1, text1)
        phone.mark("，")
        phone.bridge.press(.backspace)
        phone.mark("。")
        try phone.clause("ji3", "我")
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我沒辦法。我"] && phone.learned.isEmpty)
    }

    @Test("ST7: with the switch off every send is as before; switched off while composing, the next mark sends all of it once")
    func switchedOff() throws {
        let off = try Phone(trial: false)
        try off.clause(keys1, text1)
        off.mark("，")
        #expect(off.host.sent == ["我沒辦法，"] && off.session.buffer.isEmpty)
        try off.clause("ji3", "我")
        off.bridge.press(.enter)
        #expect(off.host.sent == ["我沒辦法，", "我"])

        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        try phone.clause("ji3", "我")
        phone.isTrialOn = false
        #expect(phone.session.markedText == "我沒辦法，我")
        phone.mark("。")
        #expect(phone.host.sent == ["我沒辦法，我。"] && phone.session.buffer.isEmpty)
    }

    @Test("ST8: the model stops inside a draft: no key sends a part of it, Enter sends all of it once, the next draft is an ordinary one")
    func theModelStops() throws {
        for hasMark in [true, false] {
            let phone = try Phone()
            try phone.clause(keys1, text1)
            if hasMark { phone.mark("，") }
            phone.modelRuns = false
            phone.type("ji3 su3cl3 ji3su3cl3ji3su3cl3 ")
            #expect(phone.host.sent == [], "mark \(hasMark)")
            #expect(phone.session.buffer.utf8.count > CompositionSession.autoCommitAbove, "mark \(hasMark)")
            if hasMark { #expect(phone.host.marked.hasPrefix("我沒辦法，")) }
            let shown = phone.host.marked
            phone.bridge.press(.enter)
            #expect(phone.host.sent == [shown], "mark \(hasMark)")
            // Without the model the next draft follows the old rule again: long ones go out in parts.
            phone.type(String(repeating: "ji3", count: 12))
            #expect(phone.host.sent.count > 1, "mark \(hasMark)")
        }
    }

    @Test("ST9: the field becomes a password field inside a draft: nothing of the draft is written, only the keys just pressed")
    func passwordField() throws {
        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        phone.isSecure = true
        phone.host.writes = []
        phone.type("x")
        phone.mark("，")
        #expect(phone.host.writes == ["insert x", "insert ，"])
        #expect(phone.session.buffer.isEmpty && !phone.session.isWholeSentenceDraft)
    }

    @Test("ST10: a full clause, and a full draft, is sent once after a finished word or mark and nothing is lost; the model reads only the clause")
    func lengthLimits() throws {
        func zh(_ count: Int) -> String { String(repeating: "義", count: count) }
        func grow(_ phone: Phone, _ count: Int) throws { try phone.clause(String(repeating: "u4", count: count), zh(count)) }

        let one = try Phone(small: true)
        try grow(one, 10)
        one.mark("，")
        try grow(one, 71)
        #expect(one.session.key2TextInput.utf8.count == 142 && one.host.sent == [])
        one.type("u")
        #expect(one.host.sent == [zh(10) + "，" + zh(71)])
        #expect(one.session.buffer == "u")

        /// 615 keys: four clauses with their marks, and a fifth clause of 21 characters and a mark.
        let text = String(repeating: zh(71) + "，", count: 4) + zh(21) + "，"
        func nearlyFull() throws -> Phone {
            let phone = try Phone(small: true)
            for count in [71, 71, 71, 71, 21] {
                try grow(phone, count)
                #expect(phone.session.key2TextInput.utf8.count == count * 2, "never the clauses before")
                phone.mark("，")
            }
            #expect(phone.session.buffer.utf8.count == 615 && phone.host.sent == [])
            return phone
        }

        // 616 keys: the next character key sends the draft, mark included, and begins a new one.
        let word = try nearlyFull()
        word.mark("。")
        #expect(word.session.buffer.utf8.count == 616 && word.host.sent == [])
        word.type("u")
        #expect(word.host.sent == [text + "。"])
        #expect(word.session.buffer == "u")

        // 632 keys: the next mark goes out with the draft.
        let marks = try nearlyFull()
        marks.mark(String(repeating: "。", count: 17))
        #expect(marks.session.buffer.utf8.count == 632 && marks.host.sent == [])
        marks.mark("。")
        #expect(marks.host.sent == [text + String(repeating: "。", count: 18)])
        #expect(marks.session.buffer.isEmpty && marks.host.marked.isEmpty)

        // 632 keys that end in text: 21 characters, then `你好` typed without tones, so no word end is seen after 616.
        let ending = zh(21) + String(repeating: "你好", count: 4) + "你"
        let clauses = String(repeating: zh(71) + "，", count: 4)
        func fullOfText() throws -> Phone {
            let phone = try Phone(small: true)
            for _ in 0 ..< 4 {
                try grow(phone, 71)
                phone.mark("，")
            }
            try phone.clause(String(repeating: "u4", count: 21) + String(repeating: "sucl", count: 4) + "su", ending)
            #expect(phone.session.buffer.utf8.count == 632 && phone.host.sent == [])
            return phone
        }
        let thenMark = try fullOfText()
        thenMark.mark("。")
        #expect(thenMark.host.sent == [clauses + ending + "。"])
        #expect(thenMark.session.buffer.isEmpty && thenMark.host.marked.isEmpty)
        let thenKey = try fullOfText()
        thenKey.type("u")
        #expect(thenKey.host.sent == [clauses + ending])
        #expect(thenKey.session.buffer == "u")
        let thenSpace = try fullOfText()
        thenSpace.type(" ")
        #expect(thenSpace.host.sent == [clauses + ending], "the Space is the first tone of the last word")
        #expect(thenSpace.session.buffer.isEmpty && thenSpace.host.marked.isEmpty)
    }

    /// Spec 036 Behavior 17 and Spec 043 Behavior 10 at once: the change still waits to be fixed, the mark can still be
    /// undone, and the next key sends the nearly full draft.
    @Test("ST10: a change, a mark and its undo right before the draft is sent at a word end: what is shown goes out once, and nothing of it comes back",
          arguments: ["mark", "mark, change", "change, mark", "change, mark, undo", "change, mark, undo, mark", "change, mark, mark, undo, mark"])
    func aChangeAndAMarkWhenTheDraftIsNearlyFull(_ steps: String) throws {
        func zh(_ count: Int) -> String { String(repeating: "義", count: count) }
        for wholeDraft in [true, false] {
            let phone = try Phone(small: true)
            // 615 keys in all, or a clause of 142 keys.
            for count in wholeDraft ? [71, 71, 71, 71, 20] : [71] {
                if !phone.session.buffer.isEmpty { phone.mark("，") }
                try phone.clause(String(repeating: "u4", count: count), zh(count))
            }
            if wholeDraft { phone.mark("，。") }
            var expected = phone.host.marked
            #expect(phone.session.buffer.utf8.count == (wholeDraft ? 614 : 142) && phone.host.sent == [])
            for step in steps.components(separatedBy: ", ") {
                switch step {
                case "mark": phone.mark("！"); expected += "！"
                case "undo": phone.bridge.press(.backspace); expected.removeLast()
                default:
                    let first = try #require(phone.session.inlineDraft()?.target(at: 0))
                    guard case .applied = phone.session.applyInlineEdit(first, .replace("意")) else { Issue.record("not applied"); return }
                    phone.bridge.syncMarkedText()
                    expected = "意" + expected.dropFirst()
                }
                #expect(phone.host.marked == expected && phone.host.sent == [], "\(wholeDraft), \(step)")
            }
            // Every key until the draft goes out: a tone is missing first, so no word is cut.
            var keys = "", sent = 0
            for key in String(repeating: "u4", count: 90) {
                let shown = phone.host.marked
                phone.type(String(key))
                if phone.host.sent.count > sent {
                    sent = phone.host.sent.count
                    #expect(phone.host.sent == [shown] && shown.hasPrefix(expected), "\(wholeDraft)")
                    #expect(phone.session.buffer == "u", "\(wholeDraft): the key begins the new draft")
                    break
                }
                keys.append(key)
            }
            #expect(sent == 1 && keys.count.isMultiple(of: 2), "\(wholeDraft): after \(keys.count) keys")
            #expect(phone.host.sent.first?.count == expected.count + keys.count / 2, "\(wholeDraft): no character is lost")
            // The old draft is gone: Backspace has nothing to undo there.
            phone.bridge.press(.backspace)
            #expect(phone.session.buffer.isEmpty && phone.host.marked.isEmpty && phone.host.sent.count == 1, "\(wholeDraft)")
        }
    }

    private func lock(_ text: String, in phone: Phone) throws {
        let prefix = try #require(phone.session.allSegmentPrefixes.first { $0.text == text },
                                  "\(phone.session.allSegmentPrefixes.map(\.text))")
        #expect(phone.bridge.lockSegment(prefix))
    }

    @Test("ST11: with 「分段上字」: a lock after the mark leaves the text before it alone, and the sentence is sent once")
    func lockAfterTheMark() throws {
        let phone = try Phone()
        try phone.clause(keys1, text1)
        phone.mark("，")
        try phone.clause(friendKeys, friendText)
        #expect(phone.session.allSegmentPrefixes.allSatisfy { friendText.hasPrefix($0.text) }, "no prefix word across the mark")
        try lock("我朋友很會", in: phone)
        #expect(phone.host.marked == "我沒辦法，我朋友很會煮" && phone.session.key2TextInput == "5j3")
        #expect(phone.session.segmentForcedDecodeRequest == nil, "the model reads one clause, so it is not asked with the text before")
        phone.session.endSegmentLocks()
        #expect(phone.session.markedText == "我沒辦法，我朋友很會煮" && phone.session.key2TextInput == friendKeys)
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我沒辦法，我朋友很會煮"])
    }

    @Test("ST11: a mark after the lock: Backspace goes back through it, and switching 「分段上字」 off keeps mark and text")
    func markAfterTheLock() throws {
        let phone = try Phone()
        try phone.clause(friendKeys, friendText)
        try lock("我朋友很會", in: phone)
        phone.mark("，")
        phone.bridge.press(.backspace)
        #expect(phone.host.marked == friendText && phone.session.segmentLockCount == 1)
        phone.mark("，")
        try phone.clause("su3cl3", "你好")
        phone.session.endSegmentLocks()
        #expect(phone.session.markedText == "我朋友很會煮，你好")
        #expect(phone.session.key2TextInput == "su3cl3", "the mark is no key of the clause")
        #expect(!phone.session.hasSegmentLock)
        phone.bridge.press(.enter)
        #expect(phone.host.sent == ["我朋友很會煮，你好"])
    }

    @Test("ST16: after a lock the model changes the rest: a mark, more typing and Backspace over both keep the new text; unlocking brings back the text from before the lock")
    func theRestChangesAfterTheLock() throws {
        for marks in ["，", "，。"] {
            let phone = try Phone()
            try phone.clause(keys1, text1)
            phone.mark("，")
            try phone.clause(friendKeys, friendText)
            try lock("我朋友很會", in: phone)
            try phone.answer("主")
            let keys = phone.session.buffer, changed = "我沒辦法，我朋友很會主"
            #expect(phone.host.marked == changed)
            phone.mark(marks)
            phone.type("ji3")
            for _ in 0 ..< 3 + marks.count { phone.bridge.press(.backspace) }
            #expect(phone.host.marked == changed && phone.session.buffer == keys, "\(marks)")
            #expect(phone.session.segmentLockCount == 1, "\(marks): the lock can still be taken back")
            phone.bridge.press(.backspace)
            let before = "我沒辦法，我朋友很會煮"
            #expect(phone.host.marked == before && phone.session.buffer == keys, "\(marks)")
            #expect(phone.session.segmentLockCount == 0 && phone.session.key2TextInput == friendKeys, "\(marks)")
            phone.bridge.press(.enter)
            #expect(phone.host.sent == [before], "\(marks)")
        }
    }

    @Test("ST16: a character the user changed, before or after the lock, is never lost to Backspace")
    func unlockingKeepsTheChangedCharacters() throws {
        // After the lock: the change drops the lock, so Backspace takes a key, not the change.
        let after = try Phone()
        try after.clause(keys1, text1)
        after.mark("，")
        try after.clause(friendKeys, friendText)
        try lock("我朋友很會", in: after)
        try after.answer("主")
        let keys = after.session.buffer
        try after.change(8, to: "狠")
        #expect(after.host.marked == "我沒辦法，我朋友狠會主" && after.session.segmentLockCount == 0)
        after.bridge.press(.backspace)
        #expect(after.session.buffer == String(keys.dropLast()))
        #expect(after.host.marked.hasPrefix("我沒辦法，我朋友狠會"), "\(after.host.marked)")

        // Before the lock: unlocking takes back only the model's new rest.
        let before = try Phone()
        try before.clause(friendKeys, friendText)
        try before.change(3, to: "狠")
        try before.clause("u,3cp3", "也很")
        let picked = "我朋友狠會煮也很", all = before.session.buffer
        try #require(before.host.marked == picked)
        try lock("也", in: before)
        try before.answer("狠")
        #expect(before.host.marked == "我朋友狠會煮也狠")
        before.bridge.press(.backspace)
        #expect(before.host.marked == picked && before.session.buffer == all && before.session.segmentLockCount == 0)
    }

    @Test("ST16: a homophone lock taken back shows the old character again, with the mark switch on and off")
    func unlockingAHomophone() throws {
        for trial in [true, false] {
            let phone = try Phone(trial: trial)
            try phone.clause(friendKeys, friendText)
            try lock("我朋友", in: phone)
            let homophone = try #require(phone.session.segmentHomophoneCandidates(["狠"]).first)
            #expect(phone.bridge.lockSegment(homophone))
            #expect(phone.host.marked == "我朋友狠會煮", "\(trial)")
            phone.bridge.press(.backspace)
            #expect(phone.host.marked == friendText && phone.session.buffer == friendKeys, "\(trial)")
            #expect(phone.session.segmentLockCount == 1, "\(trial): the first lock is still there")
            phone.bridge.press(.enter)
            #expect(phone.host.sent == [friendText], "\(trial)")
        }
    }
}
