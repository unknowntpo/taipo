import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
@testable import TaipoKey2Text

// Spec 068: picking a near reading in the draft. The model's answers are fixed here.

private let owner = (keys: "vu8492 56ru, fm4ck4d8 zo ", text: "下92直接去喝咖啡", fixed: "vu8410 56ru, fm4ck4d8 zo ")
private let ranker = Result { NearReadingRanker(syllables: try sharedLexicon.get().singleCharacterSyllables()) }

private struct Missing: Error {}

private func type(_ s: CompositionSession, _ keys: String) {
    for ch in keys { _ = s.handle(ch == " " ? .space : .char(ch)) }
}

/// A session that typed `keys` and shows `text` for them. No personal dictionary.
private func session(_ keys: String, _ text: String, secure: @escaping () -> Bool = { false }, whole: @escaping () -> Bool = { true }) throws -> CompositionSession {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-068-\(UUID().uuidString)/user.json")
    let s = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: file),
                               isLearningEnabled: { false }, punctuationStyle: { .defaults },
                               wholeSentenceKey2Text: whole, isSecureInput: secure, keepPunctuationInComposition: { true },
                               keepsShownTextWhileEditing: true)
    type(s, keys)
    _ = s.insertGenerated([text], ifBuffer: s.key2TextInput)
    guard s.markedText == text else { throw Missing() }
    return s
}

/// The touches of `keys`: every key is a little unsure, each in its own way.
private func touches(_ keys: String) -> [Key2TextSoftKey] {
    keys.enumerated().map { i, ch in
        ch == " " ? .oneHot(ch) : Key2TextSoftKey(keys: [ch, "-"], probabilities: [0.9 - Float(i) / 100, 0.1 + Float(i) / 100], fallbackKey: ch)
    }
}

/// `touches` with certain `keys` in the place of `range`. Built step by step: Swift 6.2 is slow on one chain of `+`.
private func replacing(_ range: Range<Int>, of touches: [Key2TextSoftKey], with keys: String) -> [Key2TextSoftKey] {
    var all: [Key2TextSoftKey] = Array(touches[..<range.lowerBound])
    for key in keys { all.append(.oneHot(key)) }
    all.append(contentsOf: touches[range.upperBound...])
    return all
}

private func request(_ s: CompositionSession, _ text: String, touches: [Key2TextSoftKey]? = nil) throws -> NearReadingRequest {
    let draft = try #require(s.inlineDraft())
    let index = try #require(draft.grains.firstIndex { $0.text == text }, "\(draft.grains.map { "\($0.text)|\($0.keys)|\($0.isEditable)" })")
    let target = try #require(draft.target(at: index))
    return try #require(s.nearReadingRequest(for: target, touches: touches))
}

/// The model's answer: `likely` first, every other character far behind.
private func next(_ likely: String) -> Key2TextNextCharacters {
    let all = Set((try? syllables.get())?.flatMap(\.characters) ?? [])
    let ids = Dictionary(uniqueKeysWithValues: all.enumerated().map { ($1, $0) })
    var row = [Float](repeating: -16, count: all.count)
    for (i, ch) in likely.enumerated() { row[ids[ch]!] = -0.5 - Float(i) }
    return Key2TextNextCharacters(logProbabilities: row, ids: ids)
}
private let syllables = Result { try sharedLexicon.get().singleCharacterSyllables() }

@discardableResult
private func pick(_ s: CompositionSession, _ old: String, _ new: String, touches: [Key2TextSoftKey]? = nil) throws -> InlineDraft {
    let r = try request(s, old, touches: touches)
    let cells = try ranker.get().choices(for: r, next: next(new)).characters
    let cell = try #require(cells.first { $0.text == new })
    guard case let .applied(draft) = s.applyNearReading(cell, for: r) else { throw Missing() }
    return draft
}

private func describe(_ draft: InlineDraft) -> [String] { draft.grains.map { "\($0.text)|\($0.keys)|\($0.separatorAfter)" } }

@Suite struct NearReadingSessionTests {
    @Test("NR2: 下92直接去喝咖啡: the request for 92 has the keys `92 `, the text 下 before it, and the whole sentence for the model")
    func requestOfTheOwnerCase() throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        let r = try request(s, "92", touches: t)
        #expect(r.typed == Array(t[4 ..< 7]))
        #expect(r.model == NearReadingModelInput(keys: owner.keys, softKeys: t, prefix: "下"))
        #expect(r.shown == "92")
        #expect(try request(s, "下").model?.prefix == "")
        let readings = try ranker.get().choices(for: r, next: next("班")).readings
        let ban = try #require(readings.first)
        #expect(ban.zhuyin == "ㄅㄢ")
        #expect(r.model(with: ban)?.keys == owner.fixed)
        #expect(r.model(with: ban)?.prefix == "下")
        let expectedTouches: [Key2TextSoftKey] = replacing(4 ..< 7, of: t, with: "10 ")
        #expect(r.model(with: ban)?.softKeys == expectedTouches)
    }

    @Test("NR2: the readings are offered also where the keys of the character are not certain")
    func uncertainKeysStillOfferReadings() throws {
        // The tone of 好 was pressed twice: the second press could belong to either character.
        var seen = 0
        for (keys, text) in [("su3cl33a87", "你好嗎"), ("vu8492 56ru, fm4ck4d8 zo ", "下92直接去喝咖啡"), ("ji3up66c;ji3", "我銀行我"), ("ji3upp6c;ji3", "我銀行我")] {
            let s = try session(keys, text)
            let draft = try #require(s.inlineDraft())
            for i in draft.grains.indices {
                guard let target = draft.target(at: i), let r = s.nearReadingRequest(for: target), !r.keysAreCertain else { continue }
                seen += 1
                let choices = try ranker.get().choices(for: r, next: next("班"))
                #expect(choices.readings.count == 5)
                #expect(choices.characters.first?.text == draft.grains[i].text)
            }
        }
        #expect(seen > 0, "no uncertain character: the cases test nothing")
    }

    @Test("NR2: with punctuation in the draft the model reads only the clause of the character")
    func onlyTheClause() throws {
        let s = try session("ji3", "我")
        _ = s.handle(.punctuation(","))
        let base = s.buffer.utf8.count
        type(s, owner.keys)
        _ = s.insertGenerated([owner.text], ifBuffer: s.key2TextInput)
        let shown = s.markedText
        let t = touches(s.buffer)
        let r = try request(s, "92", touches: t)
        #expect(r.model?.keys == owner.keys)
        #expect(r.model?.prefix == "下")
        try pick(s, "92", "班")
        #expect(s.markedText == shown.replacingOccurrences(of: "92", with: "班"))
        #expect(s.buffer.utf8.dropFirst(base).elementsEqual(owner.fixed.utf8))
    }

    @Test("NR4: the shown text is the first cell whatever the model says; picking a cell of a reading brings its keys")
    func shownTextStaysFirst() throws {
        let s = try session(owner.keys, owner.text)
        let r = try request(s, "92")
        for likely in ["班", "愛", "好"] {
            let cells = try ranker.get().choices(for: r, next: next(likely), others: ["92", "玖"]).characters
            #expect(cells.first == NearCharacter(text: "92", keys: nil))
            #expect(cells.filter { $0.text == "92" }.count == 1)
            #expect(cells.contains { $0.text == "玖" })
        }
    }

    @Test("NR5: 92 → 班 is one edit: revision + 1, the keys of 班 are `10 `, every other character keeps its own", arguments: [true, false])
    func numberBecomesChinese(byReading: Bool) throws {
        let s = try session(owner.keys, owner.text)
        let revision = s.draftRevision
        let r = try request(s, "92")
        let choices = try ranker.get().choices(for: r, next: next("班"))
        let cell = byReading
            ? NearReadingRanker.characters(of: try #require(choices.readings.first { $0.zhuyin == "ㄅㄢ" }), next: next("班"))[0]
            : try #require(choices.characters.first { $0.text == "班" })
        guard case let .applied(draft) = s.applyNearReading(cell, for: r) else { throw Missing() }
        #expect(s.draftRevision == revision + 1)
        #expect(s.markedText == "下班直接去喝咖啡")
        #expect(draft.text == s.markedText)
        #expect(s.buffer == owner.fixed)
        let ban = try #require(draft.grains.first { $0.text == "班" })
        #expect(ban.keys == "10 ")
        #expect(ban.isEdited)
        #expect(s.handle(.enter).commit == "下班直接去喝咖啡")
    }

    @Test("NR5: 惹 (a slipped ㄎㄜˇ) → 可 changes the keys; a longer and a shorter reading move the keys after it")
    func chineseBecomesAnotherReading() throws {
        // 不 可 以, with ㄎ slipped to ㄖ's neighbour: typed ㄖㄜˇ.
        for (keys, shown, old, new, fixed) in [
            ("1j4bk3u3", "不惹以", "惹", "可", "1j4dk3u3"),
            ("1j41 u3", "不1以", "1", "班", "1j410 u3"),
            ("1j4bk,3u3", "不惹以", "惹", "可", "1j4dk3u3"),
        ] {
            let s = try session(keys, shown)
            let before = try #require(s.inlineDraft()).grains.last
            let draft = try pick(s, old, new)
            #expect(s.markedText == shown.replacingOccurrences(of: old, with: new))
            #expect(s.buffer == fixed, "\(keys)")
            #expect(draft.grains.last?.text == before?.text)
            // The keys after the pick are still those of the last character.
            #expect(draft.grains.last?.keys == "u3" || draft.grains.last?.keys.isEmpty == true)
            type(s, "a87")
            #expect(s.buffer == fixed + "a87")
        }
    }

    @Test("NR5: a homophone the typed keys already spell keeps the keys")
    func homophoneKeepsTheKeys() throws {
        let s = try session(owner.fixed, "下班直接去喝咖啡")
        try pick(s, "班", "斑")
        #expect(s.markedText == "下斑直接去喝咖啡")
        #expect(s.buffer == owner.fixed)
        #expect(s.draftTouches == nil)
    }

    @Test("NR5: the key that was typed decides, not the most likely key of its touch: 呢 on `sk3` → 可 writes `dk3`; 課 on `dk4` → 可 keeps `dk4`",
          arguments: [("sk3", "呢", "dk3"), ("dk4", "課", nil)] as [(String, String, String?)])
    func theTypedKeyDecides(typed: String, shown: String, written: String?) throws {
        let keys = "ji3" + typed + "vu84"
        let other: Character = typed.first == "s" ? "d" : "s"
        var t = touches(keys)
        t[3] = Key2TextSoftKey(keys: [typed.first!, other], probabilities: [0.45, 0.55], fallbackKey: typed.first!)
        #expect(t[3].primaryKey == other)
        let s = try session(keys, "我\(shown)下")
        let r = try request(s, shown, touches: t)
        #expect(r.typedKeys == typed)
        let cell = try #require(try ranker.get().choices(for: r, next: next("可")).characters.first { $0.text == "可" })
        #expect(cell.keys == written)
        guard case .applied = s.applyNearReading(cell, for: r) else { throw Missing() }
        #expect(s.markedText == "我可下")
        #expect(s.buffer == "ji3" + (written ?? typed) + "vu84")
        let changed = written.map { DraftTouches(keys: "ji3\($0)vu84", softKeys: replacing(3 ..< 6, of: t, with: $0)) }
        #expect(s.draftTouches == changed)
    }

    @Test("NR5: a pick on the right that takes a key away, then one on the left that adds one: ranges, chosen characters, flags and undo")
    func picksThatMoveKeysBothWays() throws {
        nonisolated(unsafe) var whole = true
        let s = try session("1j4bk,3u3", "不惹以", whole: { whole })
        guard case .applied = s.applyNearReading(NearCharacter(text: "可", keys: "dk3"), for: try request(s, "惹")) else { throw Missing() }
        #expect(s.buffer == "1j4dk3u3")
        // Keys typed with the whole-sentence switch off: their flags must move along too.
        whole = false
        type(s, "a87")
        let shown = s.markedText
        #expect(shown.hasPrefix("不可以") && shown.count == 4)
        func state() -> [String] { s.fixed.map { "\($0.text) \($0.start)..<\($0.end) \($0.chosen.sorted())" } }
        let flags = [Bool](repeating: true, count: 8) + [false, false, false]
        #expect(s.wholeSentenceKeyFlags == flags)
        let before = state(), grains = try #require(s.inlineDraft()).grains

        guard case let .applied(draft) = s.applyNearReading(NearCharacter(text: "變", keys: "1u04"), for: try request(s, "不")) else { throw Missing() }
        #expect(s.markedText == "變" + shown.dropFirst())
        #expect(s.buffer == "1u04dk3u3a87")
        #expect(s.wholeSentenceKeyFlags == [true] + flags)
        #expect(draft.grains.map(\.keyRange) == [0 ..< 4, 4 ..< 7, 7 ..< 9, 9 ..< 12])
        #expect(draft.grains.map(\.keys) == ["1u04", "dk3", "u3", "a87"])
        #expect(s.fixed.map(\.chosen) == [[0], [0], [], []])

        let undone = try #require(s.undoInlineEdit())
        #expect(undone.text == shown && undone.grains == grains)
        #expect(s.buffer == "1j4dk3u3a87")
        #expect(s.wholeSentenceKeyFlags == flags)
        #expect(state() == before)
    }

    @Test("NR6: two picks in a row change only their own characters; the recompute of the rest keeps both")
    func picksInARow() throws {
        let s = try session("ji3" + owner.keys, "我" + owner.text)
        let first = try pick(s, "92", "班")
        #expect(first.text == "我下班直接去喝咖啡")
        let second = try pick(s, "去", "區")
        #expect(second.text == "我下班直接區喝咖啡")
        #expect(second.grains.first { $0.text == "班" }?.keys == "10 ")
        let recompute = try #require(s.inlineRecomputeRequest)
        #expect(recompute.keys == s.buffer)
        #expect(recompute.prefix == "我下班直接區")
        #expect(s.applyInlineRecompute("合咖啡", for: recompute))
        #expect(s.markedText == "我下班直接區合咖啡")
        // Back to the first pick's character: a third pick on the left leaves both.
        try pick(s, "我", "窩")
        #expect(s.markedText == "窩下班直接區合咖啡")
        let left = try #require(s.inlineRecomputeRequest)
        #expect(!s.applyInlineRecompute("下辦直接區合咖啡", for: left), "a picked character never changes")
    }

    @Test("NR6: the spaces around English words stay as they were")
    func spacesStay() throws {
        let mixed = (keys: "w96wu0 5p 2k7tl chill " + owner.keys, text: "台天真的超 chill " + owner.text)
        for (keys, shown, old, new, want) in [
            (mixed.keys, mixed.text, "92", "班", "台天真的超 chill 下班直接去喝咖啡"),
            // The space is next to the picked character itself.
            (mixed.keys, mixed.text, "超", "抄", "台天真的抄 chill 下92直接去喝咖啡"),
            (mixed.keys, mixed.text, "下", "夏", "台天真的超 chill 夏92直接去喝咖啡"),
            ("ji3 chill 92 ok su3cl3", "我 chill 92 ok 你好", "92", "班", "我 chill 班 ok 你好"),
        ] {
            let s = try session(keys, shown)
            try pick(s, old, new)
            #expect(s.markedText == want)
            #expect(s.buffer == (old == "92" ? keys.replacingOccurrences(of: "92 ", with: "10 ") : keys))
        }
    }

    @Test("NR7: the touches follow the keys; one undo brings back the text, the keys and every touch")
    func undoRestoresKeysAndTouches() throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        var buffer = SpatialTouchBuffer()
        for (ch, soft) in zip(owner.keys, t) { buffer.append(key: ch, softKey: soft) }
        let before = describe(try #require(s.inlineDraft()))
        let original = buffer

        try pick(s, "92", "班", touches: buffer.softKeys)
        let changed = try #require(s.draftTouches)
        let adopted = buffer.adopt(changed)
        #expect(adopted)
        #expect(buffer.keys == s.buffer)
        let expectedTouches: [Key2TextSoftKey] = replacing(4 ..< 7, of: t, with: "10 ")
        #expect(buffer.softKeys == expectedTouches)
        let after = buffer
        buffer.sync(toBuffer: s.buffer)
        #expect(buffer == after, "the next sync keeps them")

        let undone = try #require(s.undoInlineEdit())
        #expect(describe(undone) == before)
        #expect(s.markedText == owner.text)
        #expect(s.buffer == owner.keys)
        let back = try #require(s.draftTouches)
        let restored = buffer.adopt(back)
        #expect(restored)
        #expect(buffer == original)
        #expect(s.undoInlineEdit() == nil, "one step")

        let short = buffer.adopt(DraftTouches(keys: "10 ", softKeys: []))
        #expect(!short, "one touch per key")
        #expect(buffer == original)
    }

    @Test("NR7: a reading picked after the model stopped keeps the touches of the other keys, and the undo brings every one back; the model reads none",
          arguments: [true, false])
    func touchesOutliveTheModel(modelReadsTouches: Bool) throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        var buffer = SpatialTouchBuffer()
        for (ch, soft) in zip(owner.keys, t) { buffer.append(key: ch, softKey: soft) }
        func reader(isSecureInput: Bool = false) -> DraftTouchReader {
            DraftTouchReader(buffer, modelReadsTouches: modelReadsTouches, isSecureInput: isSecureInput)
        }
        #expect(reader().forDraft(s.buffer) == t)
        #expect(reader().forModel(s.buffer) == (modelReadsTouches ? t : nil))
        #expect(reader(isSecureInput: true).forDraft(s.buffer) == nil && reader(isSecureInput: true).forModel(s.buffer) == nil)

        try pick(s, "92", "班", touches: reader().forDraft(s.buffer))
        let adopted = buffer.adopt(try #require(s.draftTouches))
        #expect(adopted)
        let expectedTouches: [Key2TextSoftKey] = replacing(4 ..< 7, of: t, with: "10 ")
        #expect(buffer.softKeys == expectedTouches)
        #expect(s.undoInlineEdit() != nil)
        let restored = buffer.adopt(try #require(s.draftTouches))
        #expect(restored && buffer.keys == owner.keys && buffer.softKeys == t)
    }

    @Test("NR7: the same keys typed again after a pick keep their new touches; a homophone picked then brings none back")
    func retypedKeysKeepTheirTouches() throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        var buffer = SpatialTouchBuffer()
        for (ch, soft) in zip(owner.keys, t) { buffer.append(key: ch, softKey: soft) }
        func press(_ key: Key, _ soft: Key2TextSoftKey? = nil) {
            let old = s.buffer
            _ = s.handle(key)
            buffer.reconcile(previousBuffer: old, currentBuffer: s.buffer, appendedSoftKey: soft)
        }
        try pick(s, "92", "班", touches: buffer.softKeys)
        let adopted = buffer.adopt(try #require(s.draftTouches))
        #expect(adopted)
        let picked = buffer.softKeys

        press(.backspace)
        press(.backspace)
        #expect(s.buffer == "vu8410 56ru, fm4ck4d8 z" && s.draftTouches == nil)
        let o = Key2TextSoftKey(keys: ["o", "p"], probabilities: [0.6, 0.4], fallbackKey: "o")
        let space = Key2TextSoftKey(keys: [" ", "m"], probabilities: [0.7, 0.3], fallbackKey: " ")
        press(.char("o"), o)
        press(.space, space)
        #expect(s.buffer == owner.fixed && s.draftTouches == nil)
        let retyped = Array(picked.dropLast(2)) + [o, space]
        #expect(buffer.softKeys == retyped)
        #expect(retyped != picked)

        try pick(s, "班", "斑", touches: buffer.softKeys)
        #expect(s.markedText.hasPrefix("下斑") && s.buffer == owner.fixed)
        #expect(s.draftTouches == nil)
        buffer.sync(toBuffer: s.buffer)
        #expect(buffer.softKeys == retyped)
        #expect(s.undoInlineEdit() != nil)
        #expect(s.markedText.hasPrefix("下班") && s.draftTouches == nil)
    }

    @Test("NR7: after a pick that changed keys, a pick that keeps them has no touches to hand over")
    func aPickThatKeepsTheKeysHasNoTouches() throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        try pick(s, "92", "班", touches: t)
        let changed = try #require(s.draftTouches)
        try pick(s, "班", "斑", touches: changed.softKeys)
        #expect(s.buffer == owner.fixed && s.draftTouches == nil)
        #expect(s.undoInlineEdit()?.text == "下班直接去喝咖啡")
        #expect(s.draftTouches == nil)
    }

    @Test("NR7: undo after the recompute of the rest still brings the touches back")
    func undoAfterRecompute() throws {
        let s = try session(owner.keys, owner.text)
        let t = touches(owner.keys)
        try pick(s, "92", "班", touches: t)
        let recompute = try #require(s.inlineRecomputeRequest)
        let changed = try #require(s.draftTouches)
        #expect(s.applyInlineRecompute("直接去合咖啡", for: recompute))
        #expect(s.draftTouches == changed && changed.keys == owner.fixed)
        _ = s.undoInlineEdit()
        #expect(s.markedText == owner.text)
        #expect(s.draftTouches == DraftTouches(keys: owner.keys, softKeys: t))
    }

    @Test("NR8: Backspace after the pick decodes the rest again after 下班; 92 never comes back")
    func backspaceKeepsThePick() throws {
        let s = try session(owner.keys, owner.text)
        try pick(s, "92", "班")
        for left in stride(from: owner.fixed.count - 1, through: 8, by: -1) {
            _ = s.handle(.backspace)
            #expect(s.buffer == String(owner.fixed.prefix(left)))
            #expect(s.markedText.hasPrefix("下班"), "\(left): \(s.markedText)")
            if left > 8, let forced = s.segmentForcedDecodeRequest {
                #expect(forced.prefix == "下班")
                #expect(forced.keys == s.buffer)
            }
        }
        _ = s.handle(.backspace)
        #expect(s.markedText == "下班")
        _ = s.handle(.backspace)
        #expect(s.buffer == "vu8410" && s.markedText.hasPrefix("下") && !s.markedText.contains("92"))
    }

    /// The model showed 去 or 趣 for the same keys; the rule engine alone gives 去.
    @Test("NR8: with the trial off a character picked further right stays after Backspace, changed or confirmed; what nobody picked is decoded again",
          arguments: [("去", [("去", "趣"), ("92", "班")], "下班直接趣"),   // changed
                      ("趣", [("趣", "趣"), ("92", "班")], "下班直接趣"),   // confirmed
                      ("趣", [("92", "班"), ("趣", "趣")], "下班直接趣"),   // confirmed last
                      ("趣", [("趣", "趣")], "下92直接趣"),                // only confirmed
                      ("趣", [("92", "班")], "下班")])                     // never picked
    func backspaceKeepsEveryPick(shown: String, picks: [(String, String)], kept: String) throws {
        let s = try session(owner.keys, "下92直接\(shown)喝咖啡")
        for (old, new) in picks {
            let cell = NearCharacter(text: new, keys: new == "班" ? "10 " : nil)
            guard case .applied = s.applyNearReading(cell, for: try request(s, old)) else { throw Missing() }
        }
        let keys = s.buffer
        #expect(keys == (kept.contains("班") ? owner.fixed : owner.keys))
        // Up to the last key of 去.
        for left in stride(from: keys.count - 1, through: 16, by: -1) {
            _ = s.handle(.backspace)
            #expect(s.buffer == String(keys.prefix(left)) && s.markedText.hasPrefix(kept), "\(left): \(s.markedText)")
            if left == keys.count - 1 { #expect(try #require(s.segmentForcedDecodeRequest).prefix == kept) }
        }
    }

    @Test("NR8: the decode after Backspace and after new keys is forced to start with the pick")
    func forcedDecodeAfterBackspace() throws {
        let s = try session(owner.keys, owner.text)
        try pick(s, "92", "班")
        _ = s.handle(.backspace)
        let forced = try #require(s.segmentForcedDecodeRequest)
        #expect(forced == SegmentForcedDecodeRequest(keys: String(owner.fixed.dropLast()), prefix: "下班",
                                                     tailKeys: "56ru, fm4ck4d8 zo", revision: s.draftRevision))
        #expect(s.insertForcedContinuations(["直接去喝咖啡"], for: forced))
        #expect(s.markedText == "下班直接去喝咖啡")

        let more = try session(owner.keys, owner.text)
        try pick(more, "92", "班")
        type(more, "a87")
        #expect(more.segmentForcedDecodeRequest?.prefix == "下班直接去喝咖啡")
        #expect(more.markedText.hasPrefix("下班直接去喝咖啡"))
    }

    @Test("NR9: opening a real number or word and asking for candidates changes nothing",
          arguments: [("53ul492 m06", "只要92元", "92"), ("iphone 15 ", "iPhone 15", "15"), ("ji3284xk7", "我284了", "284")])
    func realNumbersStay(keys: String, text: String, grain: String) throws {
        let s = try session(keys, text)
        let revision = s.draftRevision
        let r = try request(s, grain)
        let cells = try ranker.get().choices(for: r, next: next("班")).characters
        #expect(cells.first == NearCharacter(text: grain, keys: nil))
        #expect(s.markedText == text && s.buffer == keys && s.draftRevision == revision)
        // Picking the shown text keeps it, keys included.
        guard case .applied = s.applyNearReading(cells[0], for: r) else { throw Missing() }
        #expect(s.markedText == text && s.buffer == keys)
    }

    @Test("NR10: without a model answer the touch orders the readings and the grid is the shown text and what was there before")
    func withoutTheModel() throws {
        let s = try session("vu8401 56ru, ", "下01直接")
        let choices = try ranker.get().choices(for: try request(s, "01"), next: nil, others: ["一"])
        #expect(choices.readings.first?.zhuyin == "ㄅㄢ")
        #expect(choices.characters.map(\.text) == ["01", "一"])
    }

    @Test("NR10: a clause longer than 157 keys has readings but nothing for the model")
    func tooLongForTheModel() throws {
        // The part after the pick is sent at 142 keys or more, so the part before it makes the clause long.
        let s = try session(String(repeating: "ji3", count: 6) + "92 ", "我我我我我我92")
        #expect(try request(s, "92").model != nil)
        try pick(s, "92", "班")
        var presses = 0
        while s.buffer.utf8.count <= SegmentForcedDecodeRequest.maxKeys, presses < 60 { type(s, "ji3"); presses += 1 }
        guard s.buffer.utf8.count > SegmentForcedDecodeRequest.maxKeys else { throw Missing() }
        let r = try request(s, "班")
        #expect(r.model == nil)
        #expect(try ranker.get().choices(for: r, next: nil).readings.count == 5)
    }

    @Test("NR10: Secure Input after a pick: no touches and no undo, and nothing of the draft changes")
    func secureInputAfterAPick() throws {
        nonisolated(unsafe) var secure = false
        let s = try session(owner.keys, owner.text, secure: { secure })
        try pick(s, "92", "班", touches: touches(owner.keys))
        let shown = s.markedText, revision = s.draftRevision
        #expect(s.draftTouches != nil)
        secure = true
        #expect(s.draftTouches == nil)
        #expect(s.undoInlineEdit() == nil)
        #expect(s.markedText == shown && s.buffer == owner.fixed && s.draftRevision == revision)
    }

    @Test("NR10: a request from before another key is stale; under Secure Input there is none and the touches are cleared")
    func staleAndSecure() throws {
        let s = try session(owner.keys, owner.text)
        let r = try request(s, "92")
        type(s, "a")
        let shown = s.markedText, keys = s.buffer
        #expect(s.applyNearReading(NearCharacter(text: "班", keys: "10 "), for: r) == .stale)
        #expect(s.markedText == shown && s.buffer == keys && s.draftTouches == nil)

        nonisolated(unsafe) var secure = false
        let p = try session(owner.keys, owner.text, secure: { secure })
        let draft = try #require(p.inlineDraft())
        let target = try #require(draft.target(at: 1))
        secure = true
        #expect(p.nearReadingRequest(for: target) == nil)
        var buffer = SpatialTouchBuffer()
        buffer.append(key: "1", softKey: .oneHot("1"))
        let adopted = buffer.adopt(DraftTouches(keys: "1", softKeys: [.oneHot("1")]), isSecureInput: true)
        #expect(!adopted)
        #expect(buffer.isEmpty)
    }
}
