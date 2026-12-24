import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

@Suite struct SpacebarCorrectionTests {
    private func compose(_ keys: String, _ text: String, secure: @escaping () -> Bool = { false }, learning: Bool = false) throws -> CompositionSession {
        let dictionary = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-072-\(UUID())/user.json")
        let session = CompositionSession(decoder: try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dictionary),
                                         isLearningEnabled: { learning }, wholeSentenceKey2Text: { true }, isSecureInput: secure)
        for key in keys { _ = session.handle(key == " " ? .space : .char(key)) }
        _ = session.insertGenerated([text], ifBuffer: session.key2TextInput)
        #expect(session.markedText == text)
        return session
    }

    @Test("SC18: only an unfinished syllable with the caret inside the draft gets the separate phonetic preview")
    func SC18KeepsOrdinaryTailCandidates() {
        var caret = DraftCaret(atEndOf: 5)
        #expect(!DraftCaret.showsPhonetics(at: nil, grainCount: 5, unfinished: true))
        caret.slide(by: 0, grainCount: 5)
        #expect(!DraftCaret.showsPhonetics(at: caret, grainCount: 5, unfinished: true))
        caret.slide(by: -2, grainCount: 5)
        #expect(!DraftCaret.showsPhonetics(at: caret, grainCount: 5, unfinished: false))
        #expect(DraftCaret.showsPhonetics(at: caret, grainCount: 5, unfinished: true))
    }

    @Test("SC18: the first ordinary chip follows the marked draft on every key without a duplicate")
    func SC18CurrentDraftUpdatesWithEveryKey() throws {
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

    @Test("SC19: keep the complete current text before the prefixes and reveal its ending")
    func SC19ShowsTheEntireUnconfirmedDraft() {
        let draft = "今天天氣很好我們下午要不要一起去公園走走"
        let row = RailCandidate.withCurrentDraft(draft, before: RailCandidate.list(
            sentences: [draft, "今天天氣很好"], shown: nil, prefixes: [], isTrialOn: true))
        #expect(row.map(\.text) == [draft, "今天天氣很好"])
        #expect(row[0].action == .currentDraft)
        #expect(DraftRailReveal.offset(endOfDraft: 380, viewport: 250, content: 700) == 230)
        #expect(DraftRailReveal.offset(endOfDraft: 380, viewport: 250, content: 420) == 170)
        #expect(DraftRailReveal.offset(endOfDraft: 120, viewport: 250, content: 500) == 0)
    }

    @Test("SC20: flick and hold stop at the confirmed boundary, excluding doubtful cells to its left")
    func SC20CaretCannotEnterConfirmedText() {
        var caret = DraftCaret(atEndOf: 7, lowerBound: 3)
        caret.flick(.left, grainCount: 7, ranked: [0, 1, 2, 3])
        #expect(caret.position == 4)
        #expect(caret.leftIndex == 3)
        caret.flick(.left, grainCount: 7, ranked: [0, 1, 2, 3])
        #expect(caret.position == 3 && caret.leftIndex == nil && !caret.isFramed)
        caret.flick(.down, grainCount: 7, ranked: [0])
        #expect(caret.position == 3 && caret.leftIndex == nil)
        caret.slide(by: -15, grainCount: 7)
        #expect(caret.position == 3)
        var held = SpacebarFlick()
        let began = held.beginSlide(after: 0.3)
        #expect(began)
        let stopped = held.slide(x: -72, position: 3, grainCount: 7, lowerBound: 3)
        #expect(stopped == 0)
        let reverse = held.slide(x: -60, position: 3, grainCount: 7, lowerBound: 3)
        #expect(reverse == 1)
        var mixed = DraftCaret(atEndOf: 2, lowerBound: 1)
        mixed.slide(by: -1, grainCount: 2)
        #expect(mixed.utf16Offset(in: InlineDraftToken.tokens(of: "chill 好")) == 6)
    }

    @Test("SC20: confirming, editing, and taking back the newest confirmation share one draft")
    func SC20ReopenKeepsTheEditedSuffix() throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        session.usesConfirmedDraftRail = true
        let first = try #require(session.allSegmentPrefixes.first { $0.text == "之前的" })
        #expect(session.lockSegment(first))
        #expect(session.confirmedDraftPrefixCount == 3)
        #expect(session.lockedText == "之前的")
        #expect(session.unconfirmedDraftText == "東西在那沒有上限")
        #expect(session.inlineDraft()?.target(at: 2) == nil)
        #expect(session.inlineDraft()?.placeToPick == 3)
        #expect(session.justConfirmedDraftPrefix)
        _ = session.handle(.backspace)
        #expect(session.confirmedDraftPrefixCount == 0 && session.markedText == "之前的東西在那沒有上限")
        let again = try #require(session.allSegmentPrefixes.first { $0.text == "之前的" })
        #expect(session.lockSegment(again))
        session.movedDraftCaret()
        #expect(session.deleteCaretGrain(at: 2, touches: nil, staysWhole: true) == .invalid)
        #expect(!session.beginDraftRetype(at: 2, replacing: true))
        #expect(session.beginDraftRetype(at: 3, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        #expect(session.chooseLiveDraftRetype("雨") == 4)
        #expect(session.lockedText == "之前的")
        #expect(session.unconfirmedDraftText == "雨西在那沒有上限")
        #expect(session.segmentPrefixCandidates().contains { $0.text.hasPrefix("雨") })
        #expect(session.reopenConfirmedDraftPrefix())
        #expect(session.confirmedDraftPrefixCount == 0)
        #expect(session.markedText == "之前的雨西在那沒有上限")
        #expect(session.handle(.enter).commit == "之前的雨西在那沒有上限")
        #expect(session.handle(.enter).commit == nil)
    }

    @Test("SC21: keep only candidates that still match, in their old order, with the current tap indices")
    func SC21KeepsOnlyMatchingCandidatesDuringTyping() {
        let before = RailCandidate.list(sentences: ["剛在", "巷口", "雨傘"], shown: nil, prefixes: [], isTrialOn: false)
        let after = RailCandidate.list(sentences: ["雨傘", "新句", "剛在"], shown: nil, prefixes: [], isTrialOn: false)
        let kept = RailCandidate.retainingMatches(from: before, in: after)
        #expect(kept.map(\.text) == ["剛在", "雨傘"])
        #expect(kept.map(\.action) == [.sentence(2), .sentence(0)])
        #expect(RailCandidate.withCurrentDraft("剛在路上", before: kept).first?.text == "剛在路上")
    }

    @Test("SC22: a typing flick behaves as Space only at an unframed sentence end, before 0.4 seconds")
    func SC22TypingFlickGrace() {
        #expect(SpacebarFlick.isTypingTap(atHome: true, sinceLastCharacter: 0.399))
        #expect(!SpacebarFlick.isTypingTap(atHome: true, sinceLastCharacter: 0.4))
        #expect(!SpacebarFlick.isTypingTap(atHome: false, sinceLastCharacter: 0.1))
        #expect(!SpacebarFlick.isTypingTap(atHome: true, sinceLastCharacter: nil))
    }

    @Test("SC7: a commit answer can complete a literal tail but cannot re-rank displayed Chinese or survive a new key")
    func SC7CompletesOnlyTheUnconvertedTail() throws {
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

    @Test("SC21: a current model result replaces unconverted Dachen keys in the visible draft")
    func SC21ModelCompletesLongRawDraft() throws {
        let raw = "今天天氣很好我們下j3ul41j6ul4u  fu3fm4ej/  m06y.3y.3"
        let session = try compose(Self.longDraftKeys, raw)
        session.usesConfirmedDraftRail = true

        #expect(session.insertGenerated([Self.longDraft], ifBuffer: session.key2TextInput))
        #expect(session.markedText == Self.longDraft)
        #expect(session.handle(.enter).commit == Self.longDraft)
    }

    @Test("SC21: a current model result corrects unchosen Chinese in the visible draft")
    func SC21ModelUpdatesUnchosenChinese() throws {
        let session = try compose(Self.longDraftKeys, "今天天氣很好我們下五要不要一起去公園走走")
        session.usesConfirmedDraftRail = true

        #expect(session.insertGenerated([Self.longDraft], ifBuffer: session.key2TextInput))
        #expect(session.markedText == Self.longDraft)
        #expect(session.handle(.enter).commit == Self.longDraft)
    }

    @Test("SC21: the model does not rewrite intentional English or protected digits")
    func SC21ModelKeepsVerbatimEnglishAndDigits() throws {
        for (keys, modelText) in [("git", "吉特"), ("2026", "二零二六")] {
            let session = try compose(keys, keys)
            session.usesConfirmedDraftRail = true

            _ = session.insertGenerated([modelText], ifBuffer: session.key2TextInput)
            #expect(session.markedText == keys)
            #expect(session.handle(.enter).commit == keys)
        }
    }

    @Test("SC21: a forced reply updates only the part after a confirmed prefix")
    func SC21ModelKeepsConfirmedPrefix() throws {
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
    }

    @Test("SC21: an answer for the same keys before a manual pick cannot overwrite the pick")
    func SC21ModelRejectsAnOlderRevisionAfterAPick() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在陸上")
        session.usesConfirmedDraftRail = true
        let keys = session.key2TextInput
        let revision = session.draftRevision
        let draft = try #require(session.inlineDraft())
        let target = try #require(draft.target(at: 2))
        guard case .applied = session.applySpacebarChoice(NearCharacter(text: "路", keys: nil), at: target, reading: nil) else {
            Issue.record("The manual pick must change the shown draft")
            return
        }
        #expect(session.buffer == keys)
        #expect(!session.insertGenerated(["剛在陸上"], ifBuffer: keys, ifRevision: revision))
        #expect(session.markedText == "剛在路上")
    }

    @Test("SC21: a reply for different keys cannot update a newer sentence")
    func SC21ModelRejectsDifferentKeys() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在路上")
        session.usesConfirmedDraftRail = true
        let keys = session.key2TextInput
        _ = session.handle(.char("u"))
        let draft = session.markedText
        #expect(!session.insertGenerated(["剛在陸上"], ifBuffer: keys))
        #expect(session.markedText == draft)
    }

    @Test("SC24: a safe cut uses the visible text, and taking back a homophone restores its original even after a right edit")
    func SC24SafeCutAndHomophoneRestoration() throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        session.usesConfirmedDraftRail = true
        let cut = try #require(session.caretSegmentPrefixes(before: 3).first)
        #expect(cut.text == "之前的")
        #expect(session.lockSegment(cut))
        #expect(session.markedText == "之前的東西在那沒有上限")
        let homophone = try #require(session.segmentHomophoneCandidates(["冬"]).first)
        #expect(session.lockSegment(homophone))
        #expect(session.confirmedDraftText == "之前的冬")
        let draft = try #require(session.inlineDraft())
        let target = try #require(draft.target(at: 4))
        guard case .applied = session.applySpacebarChoice(NearCharacter(text: "溪", keys: nil), at: target, reading: nil) else {
            Issue.record("The editable suffix fixture must be editable")
            return
        }
        #expect(session.reopenConfirmedDraftPrefix())
        #expect(session.confirmedDraftText == "之前的")
        #expect(session.markedText == "之前的東溪在那沒有上限")
    }

    @Test("SC24: the last homophone can be selected even when no ordinary prefix remains")
    func SC24OffersHomophonesForTheLastGrain() throws {
        let session = try compose("cj;6", "黃")
        session.usesConfirmedDraftRail = true
        #expect(session.caretSegmentPrefixes(before: nil).isEmpty)
        let homophone = try #require(session.segmentHomophoneCandidates(["王"]).first)
        #expect(homophone.tailText.isEmpty)
        #expect(session.lockSegment(homophone))
        #expect(session.handle(.enter).commit == "王")
        #expect(session.handle(.enter).commit == nil)
    }

    @Test("SC9: model confidence can follow an alternative only when the typed spans match")
    func SC9ConfidenceUsesMatchingKeyBoundaries() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在陸上")
        session.usesConfirmedDraftRail = true
        let scores = [Float(3), 2, 0.05, 1]
        let competing = Key2TextCandidate(text: "剛在路上", score: 0, characterMargins: scores)
        let unrelated = Key2TextCandidate(text: "今天公車", score: 0, characterMargins: scores)
        #expect(session.spacebarGrainScores(from: [competing], forKeys: session.key2TextInput).first?.index == 2)
        #expect(session.spacebarGrainScores(from: [unrelated], forKeys: session.key2TextInput).isEmpty)
    }

    @Test("SC23: fixed-seed edits keep the confirmed text, untouched neighbours, exact commit, and all typed keys")
    func SC23DraftStateInvariants() throws {
        var random: UInt64 = 7
        func next(_ count: Int) -> Int {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Int((random >> 32) % UInt64(count))
        }
        for run in 0..<16 {
            let session = try compose("e; y94 xj4 g;4", "剛在陸上")
            session.usesConfirmedDraftRail = true
            if run.isMultiple(of: 2) {
                #expect(session.lockSegment(try #require(session.caretSegmentPrefixes(before: nil).first)))
            }
            let target = RecordingTarget()
            let bridge = KeyboardBridge(session: session, target: target)
            var caret = DraftCaret(atEndOf: 4, lowerBound: session.confirmedDraftPrefixCount)
            for _ in 0..<16 {
                guard let draft = session.inlineDraft(), !draft.grains.isEmpty else { break }
                let count = draft.grains.count, confirmed = session.confirmedDraftPrefixCount
                let confirmedText = session.confirmedDraftText
                let keys = session.buffer
                if caret.lowerBound != confirmed || caret.position > count {
                    caret = DraftCaret(atEndOf: count, lowerBound: confirmed)
                }
                let action = next(8)
                switch action {
                case 0, 1:
                    caret.flick(action == 0 ? .left : .right, grainCount: count, ranked: [next(count), next(count)])
                    #expect(session.markedText == draft.text && session.buffer == keys)
                case 2:
                    caret.slide(by: next(7) - 3, grainCount: count)
                    #expect(session.markedText == draft.text && session.buffer == keys)
                case 3:
                    caret = DraftCaret(atEndOf: count, lowerBound: confirmed)
                    #expect(caret.isAtHome(grainCount: count) && session.buffer == keys)
                case 4:
                    if let first = session.caretSegmentPrefixes(before: nil).first, session.lockSegment(first) {
                        #expect(session.markedText == draft.text && session.buffer == keys)
                        #expect(session.reopenConfirmedDraftPrefix())
                        #expect(session.markedText == draft.text && session.confirmedDraftText == confirmedText)
                    }
                case 5:
                    let direction: SpacebarFlickDirection = next(2) == 0 ? .up : .down
                    if caret.flick(direction, grainCount: count, ranked: [next(count)]),
                       let index = caret.leftIndex, let edit = draft.target(at: index),
                       let next = SpacebarCandidateLine(shown: edit.grain.text, ranked: [NearCharacter(text: "雨", keys: nil)])
                           .neighboring(direction, from: edit.grain.text),
                       case let .applied(updated) = session.applySpacebarChoice(next, at: edit, reading: nil) {
                        #expect(updated.grains.count == count)
                        #expect(zip(updated.grains, draft.grains).enumerated().allSatisfy { $0.offset == index || $0.element.0.text == $0.element.1.text })
                    }
                case 6:
                    if let index = caret.leftIndex, session.beginDraftRetype(at: index, replacing: true) {
                        session.typeDraftRetype("m")
                        #expect(session.cancelDraftRetype() == caret.position)
                        #expect(session.markedText == draft.text && session.buffer == keys)
                    }
                default:
                    var unfinished = SpacebarFlick(unfinished: true)
                    let rejected = unfinished.update(x: 20, y: 40)
                    #expect(rejected == nil)
                    #expect(unfinished.insertsSpaceOnRelease)
                    bridge.press(.space)
                    #expect(session.buffer == keys + " ")
                }
                #expect(session.confirmedDraftText == confirmedText)
                #expect(caret.position >= caret.lowerBound && (!caret.isFramed || caret.leftIndex != nil))
            }
            let shown = session.markedText
            bridge.syncMarkedText()
            bridge.press(.enter)
            #expect(target.committed == shown)
            #expect(session.buffer.isEmpty && session.confirmedDraftPrefixCount == 0)
        }
    }

    @Test("SC13: only navigation frames the grain; vertical picks otherwise preserve the frame")
    func SC13FrameFollowsMovement() {
        var caret = DraftCaret(atEndOf: 3)
        let advanceAtHome = caret.flick(.up, grainCount: 3, ranked: [0])
        #expect(advanceAtHome && caret.isFramed && caret.position == 1)
        caret.afterEditing(at: 1)
        caret.flick(.down, grainCount: 3, ranked: [0])
        #expect(!caret.isFramed)
        caret.slide(by: 0, grainCount: 3)
        #expect(caret.isFramed)
        caret.flick(.up, grainCount: 3, ranked: [])
        #expect(caret.isFramed)
        caret.deletedLeftGrain()
        #expect(!caret.isFramed)
        var first = DraftCaret(atEndOf: 3)
        let retreatAtHome = first.flick(.down, grainCount: 3, ranked: [0])
        #expect(!retreatAtHome && first.position == 1 && first.isFramed)
    }

    @Test("SC13: replacement starts at the original byte range, including first, last, and only grain",
          arguments: [("e; y94 xj4", "剛在陸", 0, "在陸", "雨在陸"),
                      ("e; y94 xj4", "剛在陸", 2, "剛在", "剛在雨"),
                      ("xj4", "陸", 0, "", "雨")])
    func SC13ReplacesAtBoundaries(keys: String, original: String, index: Int, without: String, expected: String) throws {
        let session = try compose(keys, original)
        #expect(session.beginDraftRetype(at: index, replacing: true))
        #expect(session.markedText == without)
        session.typeDraftRetype("m")
        session.typeDraftRetype("3")
        #expect(session.draftRetypeToneFinished)
        #expect(session.chooseLiveDraftRetype("雨") == index + 1)
        #expect(session.markedText == expected)
    }

    @Test("SC13: a whole English word can replace Chinese, and Chinese can replace the whole word")
    func SC13ChineseAndEnglish() throws {
        let session = try compose("e; xj4 g;4", "剛陸上")
        #expect(session.beginDraftRetype(at: 1, replacing: true))
        for key in "chill" { session.typeDraftRetype(key) }
        #expect(session.isDraftRetyping)
        #expect(session.chooseLiveDraftRetype("chill") == 2)
        #expect(session.markedText == "剛 chill 上")
        #expect(session.inlineDraft()?.grains.map(\.keys) == ["e; ", "chill", "g;4"])
        #expect(session.beginDraftRetype(at: 1, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        #expect(session.chooseLiveDraftRetype("雨") == 2)
        #expect(session.markedText == "剛雨上")
    }

    @Test("SC27: a caret points at an entire editable English grain and offers no target at the boundary")
    func SC27PrecisePickerUsesTheCaretGrain() throws {
        let session = try compose("taipo u vu84", "taipo 一下")
        let draft = try #require(session.inlineDraft())
        var caret = DraftCaret(atEndOf: draft.grains.count)
        caret.slide(by: -2, grainCount: draft.grains.count)
        let index = try #require(caret.leftIndex)
        #expect(draft.target(at: index)?.grain.text == "taipo")
        caret.slide(by: 2, grainCount: draft.grains.count)
        let last = try #require(caret.leftIndex)
        #expect(draft.target(at: last)?.grain.text == "下")
        caret.slide(by: -3, grainCount: draft.grains.count)
        #expect(caret.leftIndex == nil)
    }

    @Test("SC13: retyping an English word keeps the exact later Chinese replacement span")
    func SC13RetypesChineseAfterReplacingEnglish() throws {
        let shown = "請告訴我根據 uix 的品味我一困了思考這種設定也收納的問題"
        let keys = "fu/3el4nj4ji3ep rm4uix 2k7qup3jo4ji3u djp4xk7n dl35k45j/3gk42u/4u,3g. s842k7jp4wu6"
        let session = try compose(keys, shown)
        session.usesConfirmedDraftRail = true
        let original = try #require(session.inlineDraft())
        let english = try #require(original.grains.firstIndex { $0.text == "uix" })
        let chinese = try #require(original.grains.firstIndex { $0.text == "一" })
        let originalTarget = try #require(original.target(at: chinese))
        #expect(session.spacebarReading(for: originalTarget)?.typedKeys == "u ")
        try #require(session.beginDraftRetype(at: english, replacing: true))
        for key in "uiux" { session.typeDraftRetype(key) }
        let afterEnglish = shown.replacingOccurrences(of: "uix", with: "uiux")
        try #require(session.finishDraftRetype(useContext: true, contextualAnswer: afterEnglish) == english + 1)
        #expect(session.markedText == afterEnglish)
        session.closeDraftRetypeReview()
        let edited = try #require(session.inlineDraft())
        let target = try #require(edited.target(at: chinese))
        #expect(session.spacebarReading(for: target)?.typedKeys == "u ")
        try #require(session.beginDraftRetype(at: chinese, replacing: true))
        for key in "ul4" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype() == chinese + 1)
        #expect(session.markedText == afterEnglish.replacingOccurrences(of: "我一困", with: "我要困"))
    }

    @Test("SC13: replacing English preserves a proven Chinese span through contextual rewriting")
    func SC13PreservesProvenSuffixBoundaryThroughContext() throws {
        let session = try compose("uix ji3udj04xk7", "uix 我一困了")
        session.usesConfirmedDraftRail = true
        let draft = try #require(session.inlineDraft())
        let target = try #require(draft.target(at: 2))
        #expect(target.grain.keys.isEmpty, "The right-hand text shares a piece before the edit")
        #expect(session.spacebarReading(for: target)?.typedKeys == "u")
        try #require(session.beginDraftRetype(at: 0, replacing: true))
        for key in "uiux" { session.typeDraftRetype(key) }
        try #require(session.finishDraftRetype(useContext: true, contextualAnswer: "uiux 我一只了") == 1)
        #expect(session.markedText == "uiux 我一只了")
        session.closeDraftRetypeReview()
        let afterEnglish = try #require(session.inlineDraft())
        let afterTarget = try #require(afterEnglish.target(at: 2))
        #expect(session.spacebarReading(for: afterTarget)?.typedKeys == "u")
        try #require(session.beginDraftRetype(at: 2, replacing: true))
        for key in "ul4" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype() == 3)
        #expect(session.markedText == "uiux 我要只了")
        #expect(session.buffer == "uiuxji3ul4dj04xk7")
    }

    @Test("SC28: a separator after retype does not become a model-generated tone digit")
    func SC28SpaceAfterMixedReplacementDoesNotBecomeADigit() throws {
        let session = try compose("taipo u vu84", "taipo 一下")
        session.usesConfirmedDraftRail = true
        let draft = try #require(session.inlineDraft())
        let english = try #require(draft.target(at: 0))
        guard case .applied = session.applySpacebarChoice(NearCharacter(text: "tail", keys: nil), at: english,
                                                        reading: nil, staysWhole: true) else {
            Issue.record("The whole English word must be changed before retyping Chinese")
            return
        }
        #expect(session.markedText == "tail 一下")
        #expect(session.beginDraftRetype(at: 2, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype(allowContinuation: true, useContext: true,
                                        contextualAnswer: "tail 一與") == 3)
        #expect(session.markedText == "tail 一與")
        session.closeDraftRetypeReview()
        _ = session.handle(.space)
        let afterSpace = session.markedText
        let keys = session.key2TextInput
        #expect(keys == " ")
        #expect(afterSpace.trimmingCharacters(in: .whitespaces) == "tail 一與")
        #expect(!Key2TextPolicy.shouldConvert(session))
        #expect(session.draftCompletionRequest == nil)
        #expect(!session.insertGenerated("3", ifBuffer: keys))
        #expect(session.markedText == afterSpace)
        #expect(session.handle(.enter).commit?.trimmingCharacters(in: .whitespaces) == "tail 一與")
    }

    @Test("SC28: the same Space key can still complete a first-tone syllable")
    func SC28FirstToneRemainsConvertible() throws {
        let session = try compose("u ", "一")
        #expect(Key2TextPolicy.shouldConvert(session))
        #expect(session.key2TextInput == "u ")
        #expect(session.insertGenerated(["衣", "一"], ifBuffer: "u "))
        #expect(session.handle(.enter).commit == "衣")
    }

    @Test("SC13: a completed tone can resume the native slot for a longer mixed replacement")
    func SC13ContinuesWithEnglishAfterATone() throws {
        let session = try compose("e; xj4 g;4", "剛陸上")
        #expect(session.beginDraftRetype(at: 1, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype(allowContinuation: true) == 2)
        #expect(session.resumeDraftRetype())
        for key in "chill" { session.typeDraftRetype(key) }
        #expect(session.chooseLiveDraftRetype("與 chill") == 3)
        #expect(session.markedText == "剛與 chill 上")
    }

    @Test("SC15: button and Backspace restore exact keys, selected prefix and the earlier replacement",
          arguments: [true, false])
    func SC15SecondReplacementCancellation(button: Bool) throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        let prefix = try #require(session.allSegmentPrefixes.first { $0.text == "之前的" })
        #expect(session.lockSegment(prefix))
        let originalKeys = session.buffer
        let originalLockCount = session.segmentLockCount
        #expect(session.beginDraftRetype(at: 10, replacing: true))
        session.typeDraftRetype("m")
        #expect(session.markedText != "之前的東西在那沒有上限")
        let position = button ? session.cancelDraftRetype() : session.backspaceInDraftRetype()
        #expect(position == 11)
        #expect(session.buffer == originalKeys)
        #expect(session.lockedText == "之前的")
        #expect(session.segmentLockCount == originalLockCount)
        #expect(session.markedText == "之前的東西在那沒有上限")
        #expect(session.beginDraftRetype(at: 10, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        session.finishDraftRetype()
        let priorKeys = session.buffer
        let prior = session.markedText
        #expect(session.beginDraftRetype(at: 9, replacing: true))
        session.typeDraftRetype("m")
        if button { session.cancelDraftRetype() } else { session.backspaceInDraftRetype() }
        #expect(session.markedText == prior)
        #expect(session.buffer == priorKeys)
    }

    @Test("SC16: original plus new text inserts exactly the new keys and protects the original word")
    func SC16KeepsOriginalAndInserts() throws {
        let keys = "au/6wu0 ru42k6294n03"
        let session = try compose(keys, "明天記得帶傘")
        #expect(session.beginDraftRetype(at: 4, replacing: true))
        for key in "m3" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype(useContext: true, contextualAnswer: "明天記得雨傘") == 5)
        #expect(Array(session.draftRetypeChoices.prefix(3)) == ["帶", "雨", "帶雨"])
        #expect(session.markedText == "明天記得雨傘")
        #expect(session.selectDraftRetypeChoice(2) == 6)
        #expect(session.markedText == "明天記得帶雨傘")
        #expect(session.buffer == keys.replacingOccurrences(of: "294n03", with: "294m3n03"))
        #expect(session.inlineDraft()?.grains[4].keys == "294")
    }

    @Test("SC15 SC16: original and new candidates restore the matching right-side text and key touches")
    func SC15SC16RestoresContextAndTouches() throws {
        let keys = "su3gp6ak7g6c.4cjo6ru8 "
        let session = try compose(keys, "你神了時候回家")
        let before = keys.map { Key2TextSoftKey.oneHot($0) }
        #expect(session.beginDraftRetype(at: 1, replacing: true, touches: before))
        for key in "gk6" { session.typeDraftRetype(key) }
        #expect(session.finishDraftRetype(useContext: true, contextualAnswer: "妳什麼時候回家") == 2)
        #expect(session.markedText == "你什麼時候回家")
        #expect(session.selectDraftRetypeChoice(0) == 2)
        #expect(session.markedText == "你神了時候回家")
        #expect(session.buffer == keys)
        #expect(session.draftTouches?.softKeys == before)
        #expect(session.selectDraftRetypeChoice(1) == 2)
        #expect(session.markedText == "你什麼時候回家")
    }

    @Test("SC16: a past pick on the right and a length-mismatched model result are protected",
          arguments: ["你什麼時候回家", "你什麼"])
    func SC16RejectsIncompatibleContext(answer: String) throws {
        let session = try compose("su3gp6xk7g6c.4cjo6ru8 ", "你神了時候回家")
        let target = try #require(session.inlineDraft()?.target(at: 2))
        _ = session.applySpacebarChoice(NearCharacter(text: "樂", keys: nil), at: target,
                                        reading: session.spacebarReading(for: target), staysWhole: true)
        #expect(session.beginDraftRetype(at: 1, replacing: true))
        for key in "gk6" { session.typeDraftRetype(key) }
        session.finishDraftRetype(useContext: true, contextualAnswer: answer)
        #expect(session.markedText.hasSuffix("樂時候回家"))
    }

    @Test("SC17: confirmation during replacement sends the displayed content once and does not learn")
    func SC17ConfirmsVisibleSlotWithoutLearning() throws {
        let session = try compose("e; y94 xj4", "剛在陸", learning: true)
        var learned: [String] = []
        session.onLearn = { _, text in learned.append(text) }
        #expect(session.beginDraftRetype(at: 1, replacing: true))
        session.typeDraftRetype("2")
        let visible = session.markedText
        #expect(visible != "剛在陸")
        #expect(session.handle(.enter).commit == visible)
        #expect(session.handle(.enter).commit == nil)
        #expect(session.draftRetypeChoices.isEmpty)
        #expect(learned.isEmpty)
    }

    @Test("SC17: first tone completes a syllable, and the slot can insert after deleting")
    func SC17DeleteThenInsertWithFirstTone() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在陸上")
        _ = session.deleteCaretGrain(at: 2, touches: nil)
        #expect(session.markedText == "剛在上")
        #expect(session.beginDraftRetype(at: 2, replacing: false))
        for key in "2ji" { session.typeDraftRetype(key) }
        #expect(session.draftRetypeAcceptsFirstTone)
        session.typeDraftRetype(" ")
        #expect(session.draftRetypeToneFinished)
        #expect(session.finishDraftRetype() == 3)
        #expect(session.markedText == "剛在多上")
    }

    @Test("SC17: secure input cannot open the native retype slot")
    func SC17SecureGuard() throws {
        var secure = false
        let session = try compose("xj4", "陸", secure: { secure })
        secure = true
        #expect(!session.beginDraftRetype(at: 0, replacing: true))
        #expect(!session.isDraftRetyping)
    }

    @Test("SC1: a secure draft cannot be used to obtain or change grains")
    func secureCaret() throws {
        var secure = false
        let session = try compose("e; y94 xj4", "剛在陸", secure: { secure })
        let target = try #require(session.inlineDraft()?.target(at: 2))
        secure = true
        #expect(session.inlineDraft() == nil)
        #expect(session.applySpacebarChoice(NearCharacter(text: "路", keys: nil), at: target, reading: nil) == .invalid)
        #expect(session.markedText == "剛在陸")
    }

    @Test("SC2: caret boundaries include punctuation and one position after a whole English word")
    func movesAcrossMixedDraft() {
        let tokens = InlineDraftToken.tokens(of: "帶，chill 傘")
        #expect(tokens.map(\.text) == ["帶", "，", "chill", "傘"])
        var caret = DraftCaret(atEndOf: tokens.count)
        caret.flick(.left, grainCount: tokens.count, ranked: [2])
        #expect(caret.position == 3)
        #expect(caret.accessibilityLabel(in: tokens) == "游標在「chill」後面")
        for expected in [2, 1, 0, 0] {
            caret.flick(.left, grainCount: tokens.count, ranked: [2])
            #expect(caret.position == expected)
        }
        #expect(caret.leftIndex == nil)
        caret.flick(.right, grainCount: tokens.count, ranked: [2])
        #expect(caret.position == 3)
    }

    @Test("SC3: moving up follows the order, moving down restores the original, and both ends stop")
    func candidateOrderIsStable() {
        let keys = ["帶", "袋", "帶", "再", "貸"].map { NearCharacter(text: $0, keys: nil) }
        let line = SpacebarCandidateLine(shown: "戴", ranked: keys)
        #expect(line.choices.map(\.text) == ["戴", "帶", "袋", "再"])
        #expect(line.neighboring(.down, from: "戴") == nil)
        #expect(line.neighboring(.up, from: "戴")?.text == "帶")
        #expect(line.neighboring(.up, from: "帶")?.text == "袋")
        #expect(line.neighboring(.up, from: "再") == nil)
        #expect(line.neighboring(.down, from: "帶")?.text == "戴")
        #expect(SpacebarCandidateLine(shown: "戴", ranked: []).neighboring(.up, from: "戴") == nil)
    }

    @Test("SC4: a caret pick preserves the actual prefix lock and only replaces the target")
    func keepsPrefixLock() throws {
        let session = try compose("5 fu062k72j/ vu y94s84ao6u.3g;4vu04", "之前的東西在那沒有上限")
        let prefix = try #require(session.allSegmentPrefixes.first { $0.text == "之前的" })
        #expect(session.lockSegment(prefix))
        let target = try #require(session.inlineDraft()?.target(at: 10))
        _ = session.applySpacebarChoice(NearCharacter(text: "線", keys: nil), at: target,
                                        reading: session.spacebarReading(for: target), staysWhole: true)
        #expect(session.lockedText == "之前的")
        #expect(session.markedText == "之前的東西在那沒有上線")
        #expect(session.undoInlineEdit() == nil)
    }

    @Test("CR7: a commit-time model reply cannot overwrite the picked grain")
    func commitKeepsChosenGrain() throws {
        let keys = "e; y94 xj4 g;4"
        let session = try compose(keys, "剛在陸上")
        let revision = session.draftRevision
        let pendingKeys = session.key2TextInput
        let target = try #require(session.inlineDraft()?.target(at: 2))
        _ = session.applySpacebarChoice(NearCharacter(text: "路", keys: nil), at: target, reading: nil, staysWhole: true)
        #expect(!session.insertGenerated(["剛在陸上"], ifBuffer: pendingKeys, ifRevision: revision))
        #expect(session.handle(.enter).commit == "剛在路上")
    }

    @Test("SC5: reaching 14 pt fires once, short movement taps, and an unfinished syllable always receives first tone")
    func flickThresholdAndFirstTone() {
        var flick = SpacebarFlick()
        let under = flick.update(x: 13.9, y: 0)
        #expect(under == nil && flick.insertsSpaceOnRelease)
        let crossing = flick.update(x: 14, y: 0)
        #expect(crossing == .right && !flick.insertsSpaceOnRelease)
        let next = flick.update(x: -100, y: 100)
        #expect(next == nil)
        var unfinished = SpacebarFlick(unfinished: true)
        let tone = unfinished.update(x: 40, y: 40)
        #expect(tone == nil && unfinished.insertsSpaceOnRelease)
    }

    @Test("SC5: the vertical angle boundary includes equality in both directions",
          arguments: [(20.0, 14.0, SpacebarFlickDirection.down), (-20.0, -14.0, .up),
                      (20.0, 13.9, .right), (-20.0, 13.9, .left)])
    func flickAxis(x: Double, y: Double, expected: SpacebarFlickDirection) {
        var flick = SpacebarFlick()
        let result = flick.update(x: x, y: y)
        #expect(result == expected)
    }

    @Test("SC6: the first flick uses the weakest grain and reversing still jumps to the next doubtful grain")
    func firstFlickAndReversal() {
        for direction: SpacebarFlickDirection in [.left, .down, .up] {
            var caret = DraftCaret(atEndOf: 10)
            caret.flick(direction, grainCount: 10, ranked: [6, 1, 9, 4])
            #expect(caret.position == 7)
        }
        var caret = DraftCaret(atEndOf: 10)
        caret.flick(.right, grainCount: 10, ranked: [6, 1, 9, 4])
        #expect(caret.isAtHome(grainCount: 10))
        caret.flick(.left, grainCount: 10, ranked: [6, 1, 9, 4])
        caret.flick(.left, grainCount: 10, ranked: [6, 1, 9, 4])
        #expect(caret.position == 2)
        caret.flick(.right, grainCount: 10, ranked: [6, 1, 9, 4])
        #expect(caret.position == 7)
        caret.flick(.right, grainCount: 10, ranked: [6, 1, 9, 4])
        #expect(caret.position == 10)
        var unscored = DraftCaret(atEndOf: 3)
        unscored.flick(.down, grainCount: 3, ranked: [])
        #expect(unscored.leftIndex == 2)
    }

    @Test("SC7: confirm and keyboard close replace the marked draft once with the caret at the end",
          arguments: [true, false])
    func commitsRegardlessOfCaret(confirm: Bool) throws {
        let session = try compose("e; y94 xj4", "剛在陸")
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        bridge.draftCaretUTF16Offset = 1
        bridge.syncMarkedText()
        #expect(target.markedCaret == 1)
        if confirm { bridge.press(.enter) } else { bridge.commitComposition() }
        #expect(target.committed == "剛在陸")
        #expect(target.marked.isEmpty)
        #expect(target.commitOffsets == [3])
        #expect(bridge.draftCaretUTF16Offset == nil)
        bridge.commitComposition()
        #expect(target.committed == "剛在陸")
        #expect(target.commitOffsets == [3])
    }

    @Test("SC7: a field switch cannot send the old draft into the new field")
    func changingFieldsDiscardsTheCaretWithoutWriting() throws {
        let session = try compose("e; y94 xj4", "剛在陸")
        let target = RecordingTarget()
        let bridge = KeyboardBridge(session: session, target: target)
        bridge.draftCaretUTF16Offset = 1
        bridge.syncMarkedText()
        bridge.discardComposition()
        bridge.commitComposition()
        #expect(bridge.draftCaretUTF16Offset == nil)
        #expect(target.committed.isEmpty)
        #expect(target.commitOffsets.isEmpty)
    }

    @Test("SC8: deleting a middle or only grain touches no other word")
    func deletionKeepsNeighbors() throws {
        let session = try compose("e; y94 xj4 g;4", "剛在陸上")
        let keys = session.buffer
        let before = try #require(session.inlineDraft())
        let owned = before.grains[2].keyRange
        var remaining = Array(keys.utf8)
        remaining.removeSubrange(owned)
        _ = session.deleteCaretGrain(at: 2, touches: keys.map { .oneHot($0) }, staysWhole: true)
        #expect(session.markedText == "剛在上")
        #expect(session.buffer == String(decoding: remaining, as: UTF8.self))
        let kept = try #require(session.inlineDraft())
        #expect(kept.grains.map { $0.keys.trimmingCharacters(in: .whitespaces) } == ["e;", "y94", "g;4"])
        #expect(session.draftTouches?.softKeys.count == session.buffer.utf8.count)
        let one = try compose("284", "大")
        _ = one.deleteCaretGrain(at: 0, touches: nil)
        #expect(one.markedText.isEmpty)
        #expect(!one.canUndoInlineEdit)
    }

    @Test("SC9: the strongest doubt can come from any letter in an English word")
    func scoreChoosesTheWholeWord() throws {
        let session = try compose("rup wu0 cj86threads d042l4u ek4wu, jp6vul4n3", "今天華 threads 看到一個貼文笑死")
        let draft = try #require(session.inlineDraft())
        var margins = Array(repeating: Float(3), count: draft.text.count(where: { !$0.isWhitespace }))
        margins[2] = 0.3
        margins[6] = 0.2
        #expect(SpacebarConfidence.rankedGrains(in: draft, tailMargins: margins).prefix(2).map(\.index) == [3, 2])
        let target = try #require(draft.target(at: 2))
        _ = session.applySpacebarChoice(NearCharacter(text: "滑", keys: nil), at: target, reading: nil)
        let picked = try #require(session.inlineDraft())
        #expect(!SpacebarConfidence.rankedGrains(in: picked, tailMargins: margins).contains { $0.index == 2 })
    }

    @Test("SC10: flick distance uses even steps from 10 to 24 pt and defaults to 14 pt")
    func flickDistanceRange() {
        #expect(SpacebarFlickDistance.defaultDistance.rawValue == 14)
        #expect(SpacebarFlickDistance(rawValue: 10)?.rawValue == 10)
        #expect(SpacebarFlickDistance(rawValue: 24)?.rawValue == 24)
        #expect(SpacebarFlickDistance(rawValue: 9) == nil)
        #expect(SpacebarFlickDistance(rawValue: 13) == nil)
        #expect(SpacebarFlickDistance(rawValue: 26) == nil)
    }

    @Test("SC11: changing only the UTF-16 selection rewrites the mark once")
    func marksAtCaretAndDoesNotRepeat() throws {
        let tokens = InlineDraftToken.tokens(of: "𠀀 chill 雨")
        var caret = DraftCaret(atEndOf: tokens.count)
        caret.flick(.left, grainCount: tokens.count, ranked: [0])
        #expect(caret.utf16Offset(in: tokens) == 2)
        #expect(caret.utf16Selection(in: tokens) == NSRange(location: 0, length: 2))
        caret.slide(by: 1, grainCount: tokens.count)
        #expect(caret.utf16Selection(in: tokens) == NSRange(location: 3, length: 5))
        caret.afterEditing(at: 2)
        #expect(caret.utf16Selection(in: tokens) == NSRange(location: 8, length: 0))

        let session = try compose("e; y94 xj4", "剛在陸")
        let target = RecordingTarget()
        let outlet = HostOutlet(host: target, ordinaryField: { 1 })
        let bridge = KeyboardBridge(session: session, target: outlet)
        bridge.draftCaretUTF16Offset = 2
        bridge.syncMarkedText()
        bridge.draftSelection = NSRange(location: 1, length: 1)
        bridge.syncMarkedText()
        bridge.syncMarkedText()
        bridge.draftCaretUTF16Offset = 2
        bridge.syncMarkedText()
        #expect(target.selections == [NSRange(location: 2, length: 0), NSRange(location: 1, length: 1),
                                      NSRange(location: 2, length: 0)])
        #expect(target.marked == "剛在陸")
    }

    @Test("SC14: held sliding starts after 0.3 seconds at the current position, even after a horizontal short flick")
    func horizontalShortFlickContinuesAsASlide() {
        var gesture = SpacebarFlick()
        let flick = gesture.update(x: -20, y: 0)
        #expect(flick == .left)
        let early = gesture.beginSlide(after: 0.299)
        #expect(!early)
        let hold = gesture.beginSlide(after: 0.3)
        #expect(hold && !gesture.insertsSpaceOnRelease)
        let under = gesture.slide(x: -31.9, position: 2, grainCount: 5)
        let step = gesture.slide(x: -32, position: 2, grainCount: 5)
        #expect(under == 0 && step == -1)
    }

    @Test("SC14: the slide resets at both ends and moves back at exactly 12 pt")
    func slideResetsAtTheBoundaries() {
        var left = SpacebarFlick()
        left.beginSlide(after: 0.3)
        let hitStart = left.slide(x: -24, position: 1, grainCount: 5)
        let pastStart = left.slide(x: -100, position: 0, grainCount: 5)
        let under = left.slide(x: -89, position: 0, grainCount: 5)
        let back = left.slide(x: -88, position: 0, grainCount: 5)
        #expect(hitStart == -1 && pastStart == 0 && under == 0 && back == 1)
        var right = SpacebarFlick()
        right.beginSlide(after: 0.3)
        let hitEnd = right.slide(x: 24, position: 4, grainCount: 5)
        let pastEnd = right.slide(x: 100, position: 5, grainCount: 5)
        let backLeft = right.slide(x: 88, position: 5, grainCount: 5)
        #expect(hitEnd == 1 && pastEnd == 0 && backLeft == -1)
    }

    @Test("SC14: a stationary hold adds no space; vertical flicks and unfinished tones cannot hold-slide")
    func holdDoesNotOverrideToneOrVerticalFlick() {
        var still = SpacebarFlick()
        still.beginSlide(after: 0.3)
        #expect(!still.insertsSpaceOnRelease)
        var vertical = SpacebarFlick()
        _ = vertical.update(x: 0, y: 15)
        let verticalHold = vertical.beginSlide(after: 0.3)
        #expect(!verticalHold && !vertical.insertsSpaceOnRelease)
        var unfinished = SpacebarFlick(unfinished: true)
        _ = unfinished.update(x: 30, y: 0)
        let toneHold = unfinished.beginSlide(after: 1)
        #expect(!toneHold && unfinished.insertsSpaceOnRelease)
    }

    @Test("SC14: holding frames the tail and flicks after sliding still jump to doubtful grains")
    func slideSelectsAndKeepsTheTail() {
        var caret = DraftCaret(atEndOf: 8)
        caret.slide(by: 0, grainCount: 8)
        #expect(caret.isFramed && caret.leftIndex == 7)
        caret.flick(.left, grainCount: 8, ranked: [3, 1])
        #expect(caret.position == 4)
        caret.slide(by: -4, grainCount: 8)
        caret.flick(.right, grainCount: 8, ranked: [6, 1])
        #expect(caret.position == 2)
        caret.slide(by: 6, grainCount: 8)
        #expect(caret.position == 8 && caret.isFramed)
        caret.flick(.left, grainCount: 8, ranked: [3, 1])
        #expect(caret.position == 4)
    }

    private final class RecordingTarget: TextTarget {
        var marked = ""
        var committed = ""
        var offsets: [Int] = []
        var selections: [NSRange] = []
        var markedCaret = 0
        var commitOffsets: [Int] = []
        func insert(_ string: String) {
            committed += string
            marked = ""
            commitOffsets.append(committed.utf16.count)
        }
        func setMarked(_ string: String) { marked = string; markedCaret = string.utf16.count }
        func setMarked(_ string: String, caretUTF16Offset: Int) {
            offsets.append(caretUTF16Offset)
            setMarked(string, selectedRange: NSRange(location: caretUTF16Offset, length: 0))
        }
        func setMarked(_ string: String, selectedRange: NSRange) {
            selections.append(selectedRange)
            markedCaret = NSMaxRange(selectedRange)
            marked = string
        }
        func unmark() { commitOffsets.append(markedCaret); committed += marked; marked = "" }
        func deleteBackward() {}
        func moveCursor(by offset: Int) {}
    }
}
