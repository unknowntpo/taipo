import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

/// Shared core invariants retained after withdrawing Spec 072 spacebar flick (2026-12-22):
/// first-chip complete unconfirmed draft, model-margin segmented cut, commit-time tail completion,
/// and confirmed prefix reopen.
@Suite struct ConfirmedDraftRailTests {
    private func compose(_ keys: String, _ text: String, secure: @escaping () -> Bool = { false }, learning: Bool = false) throws -> CompositionSession {
        let dictionary = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-rail-\(UUID())/user.json")
        let session = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dictionary),
                                         isLearningEnabled: { learning }, wholeSentenceKey2Text: { true }, isSecureInput: secure,
                                         keepsShownTextWhileEditing: true)
        for key in keys { _ = session.handle(key == " " ? .space : .char(key)) }
        _ = session.insertGenerated([text], ifBuffer: session.key2TextInput)
        #expect(session.markedText == text)
        return session
    }

    @Test("First ordinary chip follows the marked draft on every key without a duplicate")
    func currentDraftUpdatesWithEveryKey() throws {
        let session = try compose("rup ", "今")
        for key in "wu0 wu0 fu4c;3" {
            _ = session.handle(key == " " ? .space : .char(key))
            let candidates = RailCandidate.list(sentences: session.currentDisplayCandidates,
                                                shown: session.displayedRailCandidate, prefixes: [], isTrialOn: true)
            let row = RailCandidate.withCurrentDraft(session.markedText, before: candidates)
            #expect(row.first?.action == .currentDraft)
            #expect(row.first?.text == session.markedText)
            #expect(row.filter { $0.text == session.markedText }.count == 1)
        }
    }

    @Test("Long draft keeps complete current text before prefixes and reveals its ending")
    func showsTheEntireUnconfirmedDraft() {
        let draft = "今天天氣很好我們下午要不要一起去公園走走"
        let row = RailCandidate.withCurrentDraft(draft, before: RailCandidate.list(
            sentences: [draft, "今天天氣很好"], shown: nil, prefixes: [], isTrialOn: true))
        #expect(row.map(\.text) == [draft, "今天天氣很好"])
        #expect(row[0].action == .currentDraft)
        #expect(DraftRailReveal.offset(endOfDraft: 380, viewport: 250, content: 700) == 230)
        #expect(DraftRailReveal.offset(endOfDraft: 380, viewport: 250, content: 420) == 170)
        #expect(DraftRailReveal.offset(endOfDraft: 120, viewport: 250, content: 500) == 0)
    }

    @Test("Keep only candidates that still match during typing, with current tap indices")
    func keepsOnlyMatchingCandidatesDuringTyping() {
        let before = RailCandidate.list(sentences: ["剛在", "巷口", "雨傘"], shown: nil, prefixes: [], isTrialOn: false)
        let after = RailCandidate.list(sentences: ["雨傘", "新句", "剛在"], shown: nil, prefixes: [], isTrialOn: false)
        let kept = RailCandidate.retainingMatches(from: before, in: after)
        #expect(kept.map(\.text) == ["剛在", "雨傘"])
        #expect(kept.map(\.action) == [.sentence(2), .sentence(0)])
        #expect(RailCandidate.withCurrentDraft("剛在路上", before: kept).first?.text == "剛在路上")
    }

    @Test("Commit-time completion resolves an unconverted tail syllable without re-ranking displayed Chinese")
    func completesOnlyTheUnconvertedTail() throws {
        let session = try compose("e; y94 xj4", "剛在陸")
        session.usesConfirmedDraftRail = true
        #expect(session.draftCompletionRequest == nil)
        _ = session.handle(.char("q"))
        let request = try #require(session.draftCompletionRequest)
        #expect(!request.prefix.isEmpty)
        #expect(!session.completeDraftTail("剛在路上", for: request))
        _ = session.handle(.char("u"))
        #expect(!session.completeDraftTail("旁", for: request))
        let next = try #require(session.draftCompletionRequest)
        #expect(session.completeDraftTail("批", for: next))
        #expect(session.handle(.enter).commit == next.prefix + "批")
    }

    private static let longDraftKeys = "rup wu0 wu0 fu4cp3cl3ji3ap7vu84j3ul41j6ul4u fu3fm4ej/ m06y.3y.3"
    private static let longDraft = "今天天氣很好我們下午要不要一起去公園走走"

    @Test("Current model result replaces unconverted Dachen keys and unchosen Chinese, keeping verbatim English/digits")
    func modelUpdatesConfirmedDraftRail() throws {
        let raw = "今天天氣很好我們下j3ul41j6ul4u  fu3fm4ej/  m06y.3y.3"
        let s1 = try compose(Self.longDraftKeys, raw)
        s1.usesConfirmedDraftRail = true
        #expect(s1.insertGenerated([Self.longDraft], ifBuffer: s1.key2TextInput))
        #expect(s1.markedText == Self.longDraft)
        #expect(s1.handle(.enter).commit == Self.longDraft)

        let s2 = try compose(Self.longDraftKeys, "今天天氣很好我們下五要不要一起去公園走走")
        s2.usesConfirmedDraftRail = true
        #expect(s2.insertGenerated([Self.longDraft], ifBuffer: s2.key2TextInput))
        #expect(s2.markedText == Self.longDraft)
        #expect(s2.handle(.enter).commit == Self.longDraft)

        for (keys, modelText) in [("git", "吉特"), ("2026", "二零二六")] {
            let s = try compose(keys, keys)
            s.usesConfirmedDraftRail = true
            _ = s.insertGenerated([modelText], ifBuffer: s.key2TextInput)
            #expect(s.markedText == keys)
            #expect(s.handle(.enter).commit == keys)
        }
    }

    @Test("KX64: letters stay first for an English word of the dictionary, or when the model's answer does not read as those keys",
          arguments: [
              ("sucl", ["你好", "妳好"], "你好"), ("dku", ["可以"], "可以"), ("vup", ["新"], "新"), ("jogkak", ["為什麼"], "為什麼"),
              ("git", ["吉特"], "git"), ("go", ["誰"], "go"), ("up", ["因"], "up"),  // English words; 誰 and 因 do read as the keys
              ("pdf", ["/doctor"], "pdf"), ("ppt", ["/tldr"], "ppt"), ("csv", ["好sv"], "csv"),  // no Chinese answer
              ("cli", ["好餓喔"], "cli"), ("yml", ["自用"], "yml"), ("vue", ["系"], "vue"),  // Chinese with other readings
              ("jpg", ["問世"], "問世"),  // a real reading of the same keys: the letters stay in the first 4
              ("jpg", ["㐂世"], "jpg"), ("jpg", ["問㐂"], "jpg"),  // 㐂 has no reading in the lexicon: that is not a match
              ("-g", ["兒是"], "-g"), ("-gp", ["兒身"], "-gp"),  // a symbol: an option of a command, not toneless Zhuyin
          ])
    func lettersOrChineseFirst(keys: String, answers: [String], first: String) throws {
        let session = try compose(keys, keys)
        session.usesConfirmedDraftRail = true
        _ = session.insertGenerated(answers, ifBuffer: session.key2TextInput)
        #expect(session.markedText == first, "KX64-FIRST[\(keys)|\(answers[0])]")
        #expect(session.displayCandidates.prefix(4).contains(keys))
        #expect(session.displayCandidates.contains(answers[0]))
        #expect(session.handle(.enter).commit == first)
    }

    @Test("KX64: a character without a reading is what the test above needs")
    func rareCharacterHasNoReading() throws {
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-rail-\(UUID())/user.json"))
        #expect(decoder.zhuyinReadings(of: "㐂").isEmpty)
        #expect(!decoder.zhuyinReadings(of: "兒").isEmpty)
    }

    /// The rail of the iPhone with 「分段上字」 on, the default (`KeyboardModel.refreshSegmentPrefixes`, `offeredTailRail`).
    /// `IOSSegmentPrefixKeyboardTests` looks at the same places on the real keyboard.
    private func defaultRail(_ session: CompositionSession, isTrialOn: Bool = true) throws -> [RailCandidate] {
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-rail-\(UUID())/user.json"))
        var prefixes: [SegmentPrefixCandidate] = []
        if isTrialOn {
            let homophones = session.firstSegmentCharacter.map { grain in
                SegmentCorrectionModel.queryHomophones(of: grain.text, keys: grain.lookupKeys, lexicon: decoder)
                    .map(\.text).filter { $0 != grain.text }
            } ?? []
            prefixes = session.caretSegmentPrefixes(before: nil) + session.segmentHomophoneCandidates(Array(homophones.prefix(3)))
        }
        let chips = RailCandidate.list(sentences: session.currentDisplayCandidates, shown: session.displayedRailCandidate,
                                       prefixes: prefixes, typedLetters: session.typedLettersBehindChinese, isTrialOn: isTrialOn)
        return RailCandidate.withCurrentDraft(session.unconfirmedDraftText, before: chips)
    }

    @Test("KX64: when Chinese is first, the typed letters are in the first 4 places of the rail, and that chip sends them", arguments: [
        ("dj", ["哭", "苦"]), ("cp", ["很"]), ("dl", ["考", "烤"]), ("jpy", ["文字"]),
        ("gpu", ["審議"]), ("gcp", ["是很", "是恨"]), ("jpg", ["問世", "問是"]), ("sucl", ["你好", "妳好"]), ("jogkak", ["為什麼"]),
    ])
    func typedLettersStayInTheFirstFourPlaces(keys: String, answers: [String]) throws {
        for isTrialOn in [true, false] {
            let session = try compose(keys, keys)
            session.usesConfirmedDraftRail = true
            _ = session.insertGenerated(answers, ifBuffer: session.key2TextInput)
            let rail = try defaultRail(session, isTrialOn: isTrialOn), texts = rail.map(\.text)
            #expect(texts.first == answers[0])
            #expect(Set(texts).count == texts.count)
            let prefixes = rail.filter { chip in
                if case .prefix = chip.action { return true }
                return false
            }
            #expect(prefixes.isEmpty == !isTrialOn, "homophones are in the rail: \(texts)")
            let place = try #require(texts.firstIndex(of: keys), "\(texts)")
            #expect(place < 4, "KX64-PLACE[\(keys)] 分段上字 \(isTrialOn): \(texts)")
            guard case let .sentence(index) = rail[place].action else { Issue.record("\(rail[place])"); return }
            #expect(session.select(index) == keys)  // the tap itself sends, no Enter
            #expect(session.buffer.isEmpty)
        }
    }

    @Test("KX64: only letters that Chinese went ahead of get that place")
    func otherCandidatesKeepTheirPlace() throws {
        // English is first, a tone was typed, the Chinese has other readings, or it is one key: nothing to protect.
        for (keys, shown) in [("git", "git"), ("g", "是"), ("su3cl3", "你好"), ("cli", "好餓喔"), ("dj", "㐂")] {
            let session = try compose(keys, shown)
            session.usesConfirmedDraftRail = true
            #expect(session.typedLettersBehindChinese == nil, "\(keys)")
        }
        let mac = try compose("dj", "哭")
        #expect(mac.typedLettersBehindChinese == nil, "the Mac has no such rail")
        // The list itself: later than the 4th place goes up to it, an earlier one stays, no other order changes.
        func row(_ sentences: [String], _ letters: String?) -> [String] {
            RailCandidate.withCurrentDraft("哭", before: RailCandidate.list(
                sentences: sentences, shown: "哭", prefixes: [], typedLetters: letters, isTrialOn: true)).map(\.text)
        }
        #expect(row(["哭", "苦", "酷", "庫", "褲", "dj", "枯"], "dj") == ["哭", "苦", "酷", "dj", "庫", "褲", "枯"])
        #expect(row(["哭", "dj", "苦", "酷", "庫"], "dj") == ["哭", "dj", "苦", "酷", "庫"])
        #expect(row(["哭", "苦", "酷", "庫", "褲", "dj"], nil) == ["哭", "苦", "酷", "庫", "褲", "dj"])
        #expect(row(["哭", "苦", "酷", "庫"], "dj") == ["哭", "苦", "酷", "庫"])
    }

    @Test("KX64: an English word that the user added stays first although a Chinese answer reads as its keys")
    func wordOfTheUserStaysFirst() throws {
        let dictionary = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-rail-\(UUID())/user.json")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dictionary)
        _ = try decoder.addManualEntry(keys: "jpg", text: "jpg", language: .en)
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, wholeSentenceKey2Text: { true },
                                         keepsShownTextWhileEditing: true)
        session.usesConfirmedDraftRail = true
        for key in "jpg" { _ = session.handle(.char(key)) }
        _ = session.insertGenerated(["問世", "問是"], ifBuffer: session.key2TextInput)
        #expect(session.markedText == "jpg")
        #expect(session.displayCandidates.contains("問世"))
    }

    @Test("Forced reply updates only the part after a confirmed prefix and rejects stale keys/revisions")
    func modelKeepsConfirmedPrefixAndRejectsStale() throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        session.usesConfirmedDraftRail = true
        let oldKeys = session.key2TextInput
        let oldRevision = session.draftRevision
        let prefix = try #require(session.allSegmentPrefixes.first { $0.text == "之前的" })
        #expect(session.lockSegment(prefix))
        #expect(!session.insertGenerated(["她說冬西在那沒有上限"], ifBuffer: oldKeys, ifRevision: oldRevision))
        let request = try #require(session.segmentForcedDecodeRequest)
        #expect(session.insertForcedContinuations(["冬西在那沒有上限"], for: request))
        #expect(session.markedText == "之前的冬西在那沒有上限")
        #expect(session.confirmedDraftText == "之前的")
        #expect(session.unconfirmedDraftText == "冬西在那沒有上限")

        let s2 = try compose("e; y94 xj4 g;4", "剛在路上")
        s2.usesConfirmedDraftRail = true
        let keys = s2.key2TextInput
        _ = s2.handle(.char("u"))
        let draft = s2.markedText
        #expect(!s2.insertGenerated(["剛在陸上"], ifBuffer: keys))
        #expect(s2.markedText == draft)
    }

    @Test("CR7: a commit-time model reply cannot overwrite the picked grain")
    func commitKeepsChosenGrain() throws {
        let keys = "e; y94 xj4 g;4"
        let session = try compose(keys, "剛在陸上")
        session.usesConfirmedDraftRail = true
        let revision = session.draftRevision
        let pendingKeys = session.key2TextInput
        let target = try #require(session.inlineDraft()?.target(at: 2))
        guard case .applied = session.applyInlineEdit(target, .replace("路"), staysWhole: true) else {
            Issue.record("Expected inline pick to succeed")
            return
        }
        #expect(session.buffer == pendingKeys)
        #expect(!session.insertGenerated(["剛在陸上"], ifBuffer: pendingKeys, ifRevision: revision))
        #expect(session.handle(.enter).commit == "剛在路上")
    }

    @Test("Segmented commit safe cut uses confidence margins and offers homophones for the last grain")
    func safeCutAndLastHomophone() throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        session.usesConfirmedDraftRail = true
        let cut = try #require(session.caretSegmentPrefixes(before: 3).first)
        #expect(cut.text == "之前的")
        #expect(session.lockSegment(cut))
        #expect(session.confirmedDraftPrefixCount == 3)
        #expect(session.unconfirmedDraftText == "東西在那沒有上限")
        #expect(session.justConfirmedDraftPrefix)
        _ = session.handle(.backspace)
        #expect(session.confirmedDraftPrefixCount == 0 && session.markedText == "之前的東西在那沒有上限")

        let single = try compose("cj;6", "黃")
        single.usesConfirmedDraftRail = true
        #expect(single.caretSegmentPrefixes(before: nil).isEmpty)
        let homophone = try #require(single.segmentHomophoneCandidates(["王"]).first)
        #expect(homophone.tailText.isEmpty)
        #expect(single.lockSegment(homophone))
        #expect(single.handle(.enter).commit == "王")
        #expect(single.handle(.enter).commit == nil)
    }

    @Test("Model confidence ranks grains by lowest margin, handles English words, and skips chosen grains")
    func confidenceRankingAndBoundaries() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在陸上")
        session.usesConfirmedDraftRail = true
        let scores = [Float(3), 2, 0.05, 1]
        let competing = Key2TextCandidate(text: "剛在路上", score: 0, characterMargins: scores)
        let unrelated = Key2TextCandidate(text: "今天公車", score: 0, characterMargins: scores)
        #expect(session.spacebarGrainScores(from: [competing], forKeys: session.key2TextInput).first?.index == 2)
        #expect(session.spacebarGrainScores(from: [unrelated], forKeys: session.key2TextInput).isEmpty)

        let mixed = try compose("rup wu0 cj86threads d042l4u ek4wu, jp6vul4n3", "今天華 threads 看到一個貼文笑死")
        let draft = try #require(mixed.inlineDraft())
        var margins = Array(repeating: Float(3), count: draft.text.count(where: { !$0.isWhitespace }))
        margins[2] = 0.3
        margins[6] = 0.2
        #expect(SpacebarConfidence.rankedGrains(in: draft, tailMargins: margins).prefix(2).map(\.index) == [3, 2])
        let target = try #require(draft.target(at: 2))
        _ = mixed.applyInlineEdit(target, .replace("滑"), staysWhole: true)
        let picked = try #require(mixed.inlineDraft())
        #expect(!SpacebarConfidence.rankedGrains(in: picked, tailMargins: margins).contains { $0.index == 2 })
    }

    @Test("First-tone space remains convertible")
    func firstToneRemainsConvertible() throws {
        let session = try compose("u ", "一")
        #expect(Key2TextPolicy.shouldConvert(session))
        #expect(session.key2TextInput == "u ")
        #expect(session.insertGenerated(["衣", "一"], ifBuffer: "u "))
        #expect(session.handle(.enter).commit == "衣")
    }
}
