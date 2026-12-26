import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private let tabRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private final class TabBoolFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private func makeTabSession(
    wholeSentence: Bool = true,
    twoStageEnter: Bool = false,
    learning: Bool = true,
    secure: TabBoolFlag = TabBoolFlag(false),
    vimNav: TabBoolFlag = TabBoolFlag(false),
    lexicon: Lexicon? = nil
) throws -> (CompositionSession, Decoder, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-tab-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let lex = try lexicon ?? sharedLexicon.get()
    let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { secure.value },
        twoStageEnterReview: { twoStageEnter },
        vimEditNavigation: { vimNav.value }
    )
    return (session, decoder, dir)
}

@Suite("AI-Native Tab Auto-Suggestion & Beam-Diff Jump")
struct TabAutoSuggestionTests {

    @Test("TB1: 1st Tab focuses earliest uncertain segment WITHOUT mutating (WYSIWYG), 2nd Tab swaps 業→頁, Space hops to 及時 without mutating, Tab swaps to 即時, Enter learns ONLY modified short segments")
    func beamDiffTabSpaceTabEnterFlow() throws {
        let (session, decoder, dir) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        var learnedCalls: [(String, String)] = []
        session.onLearn = { learnedCalls.append(($0, $1)) }

        // 先(vu0 ) 讓(b;4) 設(gk4) 定(2u/4) 業(u,4) 能(s/6) 及(ru6) 時(g6) 更(e/4) 新(vup )
        let sentenceKeys = "vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}"
        for key in parseKeys(sentenceKeys) { _ = session.handle(key) }

        // Beam=4 returns B_0 (active), B_1 (業→頁), B_2 (及時→即時), B_3 (both).
        #expect(session.insertGenerated([
            "先讓設定業能及時更新",
            "先讓設定頁能及時更新",
            "先讓設定業能即時更新",
            "先讓設定頁能即時更新",
        ], ifBuffer: session.buffer))
        #expect(!session.showsCandidateWindow)

        // 1st Tab: splits monolithic sentence, detects uncertain segments, focuses 業 WITHOUT mutating!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        let firstCursor = try #require(session.segmentCursor)
        #expect(session.uncertainSegmentIndices.count == 2, "uncertain segments: \(session.uncertainSegmentIndices), texts: \(session.segmentTexts)")
        #expect(firstCursor == session.uncertainSegmentIndices[0])
        #expect(session.markedText == "先讓設定業能及時更新", "1st Tab must focus WITHOUT mutating (100% WYSIWYG)")
        #expect(session.isSelecting && session.isReviewing && session.showsCandidateWindow)
        #expect(session.currentList.prefix(2).map(\.text) == ["業", "頁"])
        #expect(session.currentIndex == 0)
        #expect(session.lockedSegments.isEmpty)

        // 2nd Tab: immediately swaps inline to row 2 (頁)!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor == firstCursor)
        #expect(session.markedText == "先讓設定頁能及時更新")
        #expect(session.currentIndex == 1)

        // Space while cursor != nil: keeps 頁 locked and hops to the next uncertain segment (及時/及)
        // WITHOUT auto-mutating it!
        #expect(session.handle(.space) == Response(consumed: true, commit: nil))
        let secondCursor = try #require(session.segmentCursor)
        #expect(secondCursor == session.uncertainSegmentIndices[1])
        #expect(secondCursor > firstCursor)
        #expect(session.markedText == "先讓設定頁能及時更新", "Space must NOT auto-mutate the next uncertain segment")
        #expect(session.isSelecting && session.showsCandidateWindow)
        #expect(session.currentIndex == 0)
        let secondAlt = try #require(session.currentList.dropFirst().first?.text)
        #expect(secondAlt == "即時" || secondAlt == "即", "Beam alternative must be promoted at index 1: \(session.currentList.map(\.text))")

        // Tab on the second uncertain segment: swaps 及時 → 即時 inline!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor == secondCursor)
        #expect(session.markedText == "先讓設定頁能即時更新")
        #expect(session.currentIndex == 1)

        // Enter commits immediately and learns ONLY the 2 short edited segments (never the 10-char sentence).
        #expect(session.handle(.enter) == Response(consumed: true, commit: "先讓設定頁能即時更新"))
        #expect(session.buffer.isEmpty)
        #expect(learnedCalls.count == 2, "expected only 2 modified segments learned, got: \(learnedCalls)")
        #expect(learnedCalls[0] == ("u,4", "頁"))
        #expect(learnedCalls[1].1 == secondAlt)

        let entries = decoder.listPersonalEntries()
        #expect(entries.count == 2)
        #expect(entries.allSatisfy { $0.text.count <= 2 && $0.keys.utf8.count <= 8 },
                "personal memory must never store the 10-char whole sentence: \(entries)")
        #expect(entries.contains { $0.keys == "u,4" && $0.text == "頁" && $0.contextPrefix == "設定" })
    }

    @Test("TB2: Minor length differences in Beam candidates align cleanly via shared prefix/suffix trimming")
    func minorLengthDifferenceBeamDiff() throws {
        // Synthetic piece alignment unit test for minor length differences (insertion & deletion).
        let pieces: [CompositionSession.Piece] = [
            .init(start: 0, end: 6, text: "打開", language: .zh, isTail: false),
            .init(start: 6, end: 9, text: "App", language: .en, isTail: false),
            .init(start: 9, end: 12, text: "了", language: .zh, isTail: false),
        ]
        // "打開 App 了" vs "打開 Apps 了" (1-char insertion on "App") and "打開 Ap 了" (1-char deletion on "App")
        let diffs = CompositionSession.beamSegmentDiffs(
            for: pieces,
            beamTexts: ["打開 App 了", "打開 Apps 了", "打開 Ap 了", "打不開 App 了"]
        )
        #expect(diffs[0].alternatives == ["打不開"])
        #expect(diffs[0].minRank == 4)
        #expect(diffs[1].alternatives == ["Apps", "Ap"])
        #expect(diffs[1].minRank == 2)
        #expect(diffs[2].alternatives.isEmpty && diffs[2].minRank == nil)

        // Pure CJK insertion at segment boundary: "我想吃蘋果" vs "我想吃青蘋果"
        let cjkPieces: [CompositionSession.Piece] = [
            .init(start: 0, end: 3, text: "我", language: .zh, isTail: false),
            .init(start: 3, end: 6, text: "想", language: .zh, isTail: false),
            .init(start: 6, end: 9, text: "吃", language: .zh, isTail: false),
            .init(start: 9, end: 15, text: "蘋果", language: .zh, isTail: false),
        ]
        let cjkAlts = CompositionSession.beamSegmentAlternatives(
            for: cjkPieces,
            beamTexts: ["我想吃青蘋果"]
        )
        #expect(cjkAlts[3] == ["青蘋果"])
    }

    @Test("TB3: Tab wraps forward through candidates, and Shift+Tab jumps back via editJumpHistory then steps left with wrap-around")
    func tabForwardWrapAndShiftTabJumpBack() throws {
        // 1. Tab focuses without mutating on 1st press, then cycles forward with full wrap-around.
        let (s1, decoder1, dir1) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir1) }

        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") { _ = s1.handle(key) }
        #expect(s1.insertGenerated([
            "先讓設定業能及時更新",
            "先讓設定頁能及時更新",
            "先讓設定業能即時更新",
        ], ifBuffer: s1.buffer))

        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        let firstIdx = try #require(s1.segmentCursor)
        let choices = s1.currentList.map(\.text)
        try #require(choices.count >= 3)
        #expect(choices[0] == "業" && choices[1] == "頁")
        #expect(s1.currentIndex == 0)

        // 2nd Tab swaps to index 1 (頁), then step forward through the entire list until wrapping to 0 and 1.
        for expected in 1 ..< choices.count {
            #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
            #expect(s1.currentIndex == expected)
            #expect(s1.segmentCursor == firstIdx)
        }
        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s1.currentIndex == 0)
        #expect(s1.markedText == "先讓設定業能及時更新")
        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s1.currentIndex == 1)
        #expect(s1.markedText == "先讓設定頁能及時更新")

        // Space jumps to the next uncertain segment (及時), Tab swaps to 即時.
        #expect(s1.handle(.space) == Response(consumed: true, commit: nil))
        let secondIdx = try #require(s1.segmentCursor)
        #expect(secondIdx > firstIdx)
        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s1.markedText == "先讓設定頁能即時更新")

        // Shift+Tab pops editJumpHistory -> jumps straight BACK to 頁 (firstIdx), preserving BOTH edits without auto-mutating!
        #expect(s1.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == firstIdx)
        #expect(s1.markedText == "先讓設定頁能即時更新", "Shift+Tab must keep both edits intact without mutating")
        #expect(s1.isSelecting && s1.showsCandidateWindow)
        #expect(s1.currentIndex == 1)

        // Shift+Tab again (history now empty!) falls back to stepping left to the previous editable segment without mutating.
        #expect(s1.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == firstIdx - 1)
        #expect(s1.markedText == "先讓設定頁能即時更新")

        // Enter commits and learns both short modified segments.
        #expect(s1.handle(.enter) == Response(consumed: true, commit: "先讓設定頁能即時更新"))
        #expect(decoder1.listPersonalEntries().count == 2)

        // 2. After ←-jump: Beam alternatives are promoted, Tab cycles forward, and Shift+Tab wraps left at segment 0.
        let (s2, _, dir2) = try makeTabSession(wholeSentence: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }

        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") { _ = s2.handle(key) }
        #expect(s2.insertGenerated(["先讓設定業能及時更新", "先讓設定頁能及時更新"], ifBuffer: s2.buffer))

        _ = s2.handle(.left)
        let lastSeg = try #require(s2.segmentCursor)
        #expect(lastSeg == s2.segmentTexts.indices.last)
        // With empty history at lastSeg, Shift+Tab steps left to lastSeg - 1 without mutating.
        #expect(s2.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s2.segmentCursor == lastSeg - 1)
        #expect(s2.markedText == "先讓設定業能及時更新")

        // Walk to segment 0 via Shift+Tab and wrap around to lastSeg!
        while s2.segmentCursor != 0 {
            #expect(s2.handle(.shiftTab) == Response(consumed: true, commit: nil))
        }
        #expect(s2.segmentCursor == 0)
        #expect(s2.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s2.segmentCursor == lastSeg, "Shift+Tab at segment 0 must wrap around to last segment")

        // Move to 業 via ← and verify Beam promotion + Tab forward cycling. Item #179: Shift+Tab
        // opened the list, where ← pages, so Esc closes it first.
        _ = s2.handle(.escape)
        for _ in 0 ..< s2.segmentTexts.count {
            if let c = s2.segmentCursor, s2.segmentTexts[c] == "業" { break }
            _ = s2.handle(.left)
        }
        let yeIdx = try #require(s2.segmentCursor)
        #expect(s2.segmentTexts[yeIdx] == "業")
        #expect(s2.currentList.prefix(2).map(\.text) == ["業", "頁"], "Beam suggestion must also be promoted on ←")
        #expect(s2.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s2.markedText == "先讓設定頁能及時更新")
        #expect(s2.isSelecting)
    }

    @Test("TB4: Esc after Tab-focus or Tab-swap reverts the segment and exits cursor/selection without clearing the buffer")
    func escRevertsTabSwapWithoutClearingBuffer() throws {
        let (session, _, dir) = try makeTabSession(wholeSentence: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        let keys = "vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}"
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated([
            "先讓設定業能及時更新",
            "先讓設定頁能及時更新",
            "先讓設定業能即時更新",
        ], ifBuffer: session.buffer))

        // 1. 1st Tab focuses 業 without mutating; Esc exits cleanly without wiping buffer.
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業能及時更新")
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業能及時更新")
        #expect(!session.buffer.isEmpty)
        #expect(session.segmentCursor == nil && !session.isSelecting && !session.showsCandidateWindow)

        // 2. Tab (focus) + Tab (swaps 業->頁); 1st Esc reverts back to 業 and exits cursor cleanly without wiping buffer.
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁能及時更新")
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業能及時更新")
        #expect(!session.buffer.isEmpty)
        #expect(session.segmentCursor == nil && !session.isSelecting && !session.showsCandidateWindow)
        #expect(session.lockedSegments.isEmpty)

        // 3. Tab+Tab swaps 業->頁, Space hops to 及時, Tab swaps 及時->即時, then Esc reverts ONLY 及時 while preserving 頁!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁能及時更新")
        #expect(session.handle(.space) == Response(consumed: true, commit: nil))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁能即時更新")
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁能及時更新")
        #expect(!session.buffer.isEmpty)
        #expect(session.segmentCursor == nil && !session.isSelecting)
    }

    @Test("TB5: Space while cursor != nil NEVER commits; after uncertain segments it steps right with wrap-around, preserves locked edits, and Enter commits + learns")
    func fallbackAndSpaceNeverCommitsWhileEditingSegment() throws {
        // 1. Beam returned only 1 candidate (0 disagreements): 1st Tab focuses last segment WITHOUT mutating,
        //    2nd Tab cycles to #2; Space NEVER commits, wraps to segment 0, preserves locked edit, Enter commits + learns!
        let (s1, decoder1, dir1) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir1) }

        for key in parseKeys("vu0{Space}b;4gk42u/4u,4") { _ = s1.handle(key) }
        #expect(s1.insertGenerated(["先讓設定頁"], ifBuffer: s1.buffer))
        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s1.uncertainSegmentIndices.isEmpty)
        let lastIdx = try #require(s1.segmentCursor)
        #expect(lastIdx == s1.segmentTexts.indices.last)
        #expect(s1.isSelecting && s1.showsCandidateWindow)
        #expect(s1.currentIndex == 0 && s1.markedText == "先讓設定頁", "1st Tab fallback must focus without mutating")
        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s1.currentIndex == 1, "2nd Tab cycles last segment to choices[1]")
        let editedAfterTab = s1.markedText
        #expect(editedAfterTab != "先讓設定頁")

        // Space at last segment with 0 uncertain segments must NOT commit — wraps to segment 0!
        #expect(s1.handle(.space) == Response(consumed: true, commit: nil))
        #expect(!s1.buffer.isEmpty, "Space while cursor != nil must NEVER commit")
        #expect(s1.segmentCursor == 0)
        #expect(s1.markedText == editedAfterTab, "Space must preserve locked edit and not auto-mutate segment 0")
        #expect(s1.isSelecting && s1.showsCandidateWindow)

        // Another Space steps right to segment 1; Shift+Tab pops back to 0 -> then back to lastIdx!
        #expect(s1.handle(.space) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == 1)
        #expect(s1.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == 0)
        #expect(s1.handle(.shiftTab) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == lastIdx)

        // Enter commits and learns the locked short segment.
        #expect(s1.handle(.enter) == Response(consumed: true, commit: editedAfterTab))
        #expect(s1.buffer.isEmpty)
        #expect(decoder1.listPersonalEntries().count == 1)

        // 2. Multi-uncertain sentence: after visiting ALL uncertain segments, Space steps right (wrapping) without committing!
        let (s2, decoder2, dir2) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }

        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") { _ = s2.handle(key) }
        #expect(s2.insertGenerated([
            "先讓設定業能及時更新",
            "先讓設定頁能及時更新",
            "先讓設定業能即時更新",
        ], ifBuffer: s2.buffer))

        #expect(s2.handle(.tab) == Response(consumed: true, commit: nil))   // focuses 業 without mutating
        #expect(s2.handle(.tab) == Response(consumed: true, commit: nil))   // swaps 業 -> 頁
        #expect(s2.handle(.space) == Response(consumed: true, commit: nil)) // jumps to 及時
        let secondUncertain = try #require(s2.segmentCursor)
        #expect(s2.handle(.tab) == Response(consumed: true, commit: nil))   // swaps 及時 -> 即時
        #expect(s2.markedText == "先讓設定頁能即時更新")

        // All uncertain segments visited: Space steps right to next segment (never commits!), then wraps around!
        let expectedNext = secondUncertain + 1 < s2.segmentTexts.count ? secondUncertain + 1 : 0
        #expect(s2.handle(.space) == Response(consumed: true, commit: nil))
        #expect(s2.segmentCursor == expectedNext)
        #expect(!s2.buffer.isEmpty)
        #expect(s2.markedText == "先讓設定頁能即時更新")

        // Commit via Enter learns both locked short segments.
        #expect(s2.handle(.enter) == Response(consumed: true, commit: "先讓設定頁能即時更新"))
        #expect(decoder2.listPersonalEntries().count == 2)

        // 3. Rule-engine only (wholeSentence: false): 1st Tab focuses last editable segment, 2nd Tab cycles to #2;
        //    Space wraps to segment 0 without committing.
        let (s3, _, dir3) = try makeTabSession(wholeSentence: false)
        defer { try? FileManager.default.removeItem(at: dir3) }

        for key in parseKeys("w8{Space}y94ej/{Space}m06n041j4") { _ = s3.handle(key) }
        #expect(s3.segmentTexts == ["他在", "公園", "三", "不"])
        #expect(s3.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s3.segmentCursor == 3 && s3.currentIndex == 0 && s3.markedText == "他在公園三不")
        #expect(s3.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(s3.currentIndex == 1 && s3.segmentTexts[3] == s3.currentList[1].text)
        #expect(s3.handle(.space) == Response(consumed: true, commit: nil))
        #expect(s3.segmentCursor == 0 && !s3.buffer.isEmpty)
    }

    @Test("TB6: Pure ASCII single word + Tab passes through (consumed: false) and enforces Red Line B; empty buffer passes through")
    func pureASCIITabPassThroughAndRedLineB() throws {
        let (session, decoder, dir) = try makeTabSession(wholeSentence: true, learning: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Empty buffer: Tab and Shift+Tab pass through untouched.
        #expect(session.handle(.tab) == Response(consumed: false, commit: nil))
        #expect(session.handle(.shiftTab) == Response(consumed: false, commit: nil))

        // Bare ASCII word: Tab commits and passes through so IDE/form Tab works normally.
        for key in parseKeys("hello") { _ = session.handle(key) }
        #expect(session.shouldPassThroughTab)
        let resp = session.handle(.tab)
        #expect(!resp.consumed, "pure ASCII + Tab must pass through to host app")
        #expect(resp.commit == "hello")
        #expect(session.buffer.isEmpty)
        #expect(decoder.listPersonalEntries().isEmpty)

        // Red Line B: bare single-token ASCII ("teh") selected at non-#1 + Tab must NEVER learn!
        for key in parseKeys("teh") { _ = session.handle(key) }
        let idx = try #require(session.candidates.firstIndex { $0.text == "teh" })
        try #require(idx > 0)
        for _ in 0 ... idx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(session.shouldPassThroughTab)
        let tehResp = session.handle(.tab)
        #expect(!tehResp.consumed)
        #expect(tehResp.commit == "teh")
        #expect(decoder.listPersonalEntries().isEmpty, "Red Line B must block bare ASCII learning on Tab")

        // Positive control: Chinese buffer + Tab is consumed (does NOT pass through) and learns edited short word on Enter.
        for key in parseKeys("g4cl3") { _ = session.handle(key) }
        #expect(!session.shouldPassThroughTab)
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        let chosen = session.markedText
        #expect(chosen != "是好")
        #expect(session.handle(.enter) == Response(consumed: true, commit: chosen))
        #expect(decoder.listPersonalEntries().contains { $0.keys == "g4cl3" && $0.text == chosen })
    }

    @Test("TB7: Secure input guard blocks learning on Tab-swapped segments committed via Enter")
    func secureInputBlocksTabLearning() throws {
        let secure = TabBoolFlag(true)
        let (session, decoder, dir) = try makeTabSession(wholeSentence: true, learning: true, secure: secure, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        // Item #232 PD-04 owner ruling: under Secure Input every key passes through to the app, so
        // nothing composes, Tab has nothing to swap, and nothing can be learned.
        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") {
            #expect(session.handle(key) == Response(consumed: false, commit: nil))
        }
        #expect(session.buffer.isEmpty && session.markedText.isEmpty)
        #expect(session.handle(.tab) == Response(consumed: false, commit: nil))
        #expect(session.handle(.enter) == Response(consumed: false, commit: nil))
        secure.value = false
        #expect(decoder.listPersonalEntries().isEmpty, "Red Line A must block all learning under Secure Input")

        // Positive control: fresh buffer with Secure Input OFF on the exact same input path learns "頁".
        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") { _ = session.handle(key) }
        #expect(session.insertGenerated(["先讓設定業能及時更新", "先讓設定頁能及時更新"], ifBuffer: session.buffer))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.handle(.enter) == Response(consumed: true, commit: "先讓設定頁能及時更新"))
        #expect(decoder.listPersonalEntries().contains { $0.keys == "u,4" && $0.text == "頁" })
    }

    @Test("TB8: Pending async Key2Text decode flushes on Tab (up to 200ms) for Chinese buffers, skips pure ASCII, and wiring/iOS portability stay clean")
    func tabFlushesPendingKey2TextAndWiring() throws {
        // 1. Chinese buffer without generated result yet: finishBeforeCommit waits up to 200ms and inserts Beam=4!
        let (zhSession, _, dir1) = try makeTabSession(wholeSentence: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir1) }
        for key in parseKeys("vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}") { _ = zhSession.handle(key) }
        var cancelled = 0
        var seenTimeout: TimeInterval = 0
        let outcome = Key2TextPolicy.finishBeforeCommit(for: .tab, session: zhSession, cancelPause: { cancelled += 1 }) { _, timeout in
            seenTimeout = timeout
            return .success(Key2TextResult(
                candidates: [
                    .init(text: "先讓設定業能及時更新", score: -0.1),
                    .init(text: "先讓設定頁能及時更新", score: -0.2),
                    .init(text: "先讓設定業能即時更新", score: -0.3),
                ],
                helperMs: 18,
                roundTripMs: 22
            ))
        }
        guard case .inserted = outcome else {
            Issue.record("expected .inserted on Tab commit-wait, got \(outcome)")
            return
        }
        #expect(cancelled == 1)
        #expect(seenTimeout == Key2TextPolicy.commitWaitTimeout)
        // Immediately pressing Tab focuses 業 with freshly flushed Beam alternative 頁 at index 1, then 2nd Tab swaps!
        #expect(zhSession.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(zhSession.markedText == "先讓設定業能及時更新")
        #expect(zhSession.currentList.prefix(2).map(\.text) == ["業", "頁"])
        #expect(zhSession.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(zhSession.markedText == "先讓設定頁能及時更新")

        // 2. Pure ASCII buffer + Tab: finishBeforeCommit returns .skipped with ZERO helper calls!
        let (enSession, _, dir2) = try makeTabSession(wholeSentence: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }
        for key in parseKeys("hello") { _ = enSession.handle(key) }
        var helperCalls = 0
        let asciiOutcome = Key2TextPolicy.finishBeforeCommit(for: .tab, session: enSession, cancelPause: { cancelled += 1 }) { _, _ in
            helperCalls += 1
            return .success(.init(text: "hello", helperMs: 1, roundTripMs: 1))
        }
        #expect(asciiOutcome == .skipped)
        #expect(helperCalls == 0)

        // 3. IME & Settings wiring + iOS portability checks.
        let main = try String(contentsOf: tabRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(main.contains("case 48: return event.modifierFlags.contains(.shift) ? .shiftTab : .tab"))
        #expect(main.contains("key == .tab || (key == .enter && session.willEnterReviewOnEnter)"))
        #expect(main.contains("maxCandidates: Key2TextPolicy.pauseMaxCandidates"))
        // The app builds its session in the shared function.
        #expect(main.contains("CompositionSession.macOS("))
        let shared = try String(contentsOf: tabRepoRoot.appendingPathComponent("Sources/TaipoIME/CompositionSession+Mac.swift"), encoding: .utf8)
        #expect(shared.contains("vimEditNavigation: { ReviewSettings.isVimEditNavigationEnabled(in: settings()) }"))

        let settings = try String(contentsOf: tabRepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        #expect(settings.contains(#"FullRowDisclosureGroup("Vim 鍵位")"#))
        #expect(settings.contains(#"Toggle("改字時使用 Vim 鍵位", isOn: $model.vimEditNavigation)"#))
        #expect(settings.contains("ReviewSettings.isVimEditNavigationEnabled(in: preferences)"))
        #expect(settings.contains("ReviewSettings.setVimEditNavigation(vimEditNavigation, in: preferences)"))

        for relPath in ["Sources/TaipoIME/CompositionSession.swift", "Sources/TaipoIME/KeyboardBridge.swift", "Sources/TaipoIME/ReviewSettings.swift"] {
            let source = try String(contentsOf: tabRepoRoot.appendingPathComponent(relPath), encoding: .utf8)
            for forbidden in ["import AppKit", "import Carbon", "import InputMethodKit"] {
                #expect(!source.contains(forbidden), "\(relPath) must stay iOS-portable (no \(forbidden))")
            }
        }
    }

    @Test("TB9: Regression — selecting 已 on 我以經祭出信件 via Tab, digit 2, ↓, or click select(1) then Space keeps 已 locked and never reverts to 以")
    func selectedSegmentNeverRevertsAfterSpace() throws {
        // 我(ji3) 以(u3) 經(ek/ ) 祭(ru4) 出(tj ) 信(vup4) 件(ru04)
        let keys = "ji3u3ek/{Space}ru4tj{Space}vup4ru04"
        let beams = [
            "我以經祭出信件",
            "我已經祭出信件",
            "我以經寄出信件",
            "我已經寄出信件",
        ]

        for method in ["tab", "digit2", "down", "click"] {
            let (session, decoder, dir) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
            defer { try? FileManager.default.removeItem(at: dir) }

            for key in parseKeys(keys) { _ = session.handle(key) }
            #expect(session.insertGenerated(beams, ifBuffer: session.buffer))

            if method == "tab" {
                #expect(session.handle(.tab) == Response(consumed: true, commit: nil)) // focus 以 (Beam #2 diff)
                #expect(session.markedText == "我以經祭出信件")
                #expect(session.handle(.tab) == Response(consumed: true, commit: nil)) // swap 以 -> 已
            } else {
                // Enter segment review via ← and move to segment "以" (index 1).
                _ = session.handle(.left)
                for _ in 0 ..< session.segmentTexts.count {
                    if let c = session.segmentCursor, session.segmentTexts[c] == "以" { break }
                    _ = session.handle(.left)
                }
                let yiCursor = try #require(session.segmentCursor)
                #expect(session.segmentTexts[yiCursor] == "以", "method=\(method) segments=\(session.segmentTexts)")
                #expect(session.currentList.prefix(2).map(\.text) == ["以", "已"])
                switch method {
                // Item #232 PD-08/PD-09: the focused segment's list is closed after ←; the first ↓
                // opens it on the current text, then a digit or the next ↓ changes the segment.
                case "digit2":
                    #expect(session.handle(.down) == Response(consumed: true, commit: nil))
                    #expect(session.markedText == "我以經祭出信件")
                    #expect(session.handle(.char("2")) == Response(consumed: true, commit: nil))
                case "down":
                    #expect(session.handle(.down) == Response(consumed: true, commit: nil))
                    #expect(session.handle(.down) == Response(consumed: true, commit: nil))
                case "click":
                    #expect(session.select(1) == nil)
                default:
                    break
                }
            }

            let firstCursor = try #require(session.segmentCursor)
            #expect(session.markedText == "我已經祭出信件", "method=\(method) must show 已 before Space")
            #expect(session.lockedSegments == [firstCursor], "method=\(method) must lock segment 已")

            // Press Space: cursor jumps to the next uncertain segment (經祭 / 祭), while 已 STAYS 已!
            #expect(session.handle(.space) == Response(consumed: true, commit: nil))
            let secondCursor = try #require(session.segmentCursor)
            #expect(secondCursor > firstCursor, "method=\(method) Space must jump to next uncertain segment")
            #expect(session.markedText == "我已經祭出信件", "method=\(method) Space must NEVER revert 已 back to 以!")
            #expect(session.lockedSegments == [firstCursor], "method=\(method) 已 must stay locked after Space")

            // Press Tab on the second uncertain segment: swaps 經祭 -> 經寄 (or 祭 -> 寄), keeping 已 intact!
            #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
            #expect(session.markedText == "我已經寄出信件", "method=\(method) must show 我已經寄出信件")
            #expect(session.lockedSegments == [firstCursor, secondCursor])

            // Enter commits "我已經寄出信件" and learns ONLY the 2 short modified segments (never the 7-char sentence).
            #expect(session.handle(.enter) == Response(consumed: true, commit: "我已經寄出信件"))
            let entries = decoder.listPersonalEntries()
            #expect(entries.count == 2, "method=\(method) expected 2 short entries, got: \(entries)")
            #expect(entries.allSatisfy { $0.text.count <= 2 && $0.keys.utf8.count <= 10 },
                    "method=\(method) must never learn full 7-char sentence: \(entries)")
        }
    }

    @Test("TB10: Regression — native CandidatePanel replaces IMKCandidates with zero XPC bounce-back, synchronous highlight sync, and mouse click selection")
    func candidateSelectionChangedAndReloadCache() throws {
        let appDir = tabRepoRoot.appendingPathComponent("Sources/TaipoIMEApp")
        let appFiles = try FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(appFiles.count >= 2, "TaipoIMEApp should contain main.swift and CandidatePanel.swift")
        for file in appFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("IMKCandidates"),
                    "\(file.lastPathComponent) must have zero IMKCandidates references")
        }
        let main = try String(contentsOf: appDir.appendingPathComponent("main.swift"), encoding: .utf8)
        #expect(!main.contains("session.highlight("),
                "TaipoIMEApp must NOT call session.highlight from external callbacks (CompositionSession is single source of truth)")
        #expect(main.contains("AppState.candidatePanel.show("))
        #expect(main.contains("session.currentIndex - session.pageStart"))
        #expect(main.contains("AppState.candidatePanel.hide()"))
        #expect(main.contains("let commit = session.selectInCandidateWindow(index)"),
                "mouse click via CandidatePanel onSelect must still select (only rows of the shown window, Item #232 PD-06)")
        #expect(main.contains("how: \"mouse\""), "mouse click selection must keep typing trace mouse attribution")
    }

    @Test("TB11: Beam-rank priority visits earliest Beam disagreement (Beam #2 經祭→經寄) BEFORE later disagreement (Beam #3 已→以)")
    func beamRankPriorityOrdersEarliestDisagreementFirst() throws {
        let (session, decoder, dir) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        // Exact scenario from owner's 2nd screenshot:
        // Beam #1: 我已經祭出信件 (已 is ALREADY right; 祭 is wrong!)
        // Beam #2: 我已經寄出信件 (disagrees on 經祭/祭 -> rank 2, HIGHER priority!)
        // Beam #3: 我以經祭出信件 (disagrees on 已 -> rank 3, LOWER priority even though further left!)
        let keys = "ji3u3ek/{Space}ru4tj{Space}vup4ru04"
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated([
            "我已經祭出信件",
            "我已經寄出信件",
            "我以經祭出信件",
        ], ifBuffer: session.buffer))

        // 1st Tab: focuses the Beam #2 diff (經祭/祭) FIRST, NOT the earlier-in-sentence Beam #3 diff (已)!
        // And does NOT mutate it yet!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        let uncertain = session.uncertainSegmentIndices
        try #require(uncertain.count == 2)
        #expect(uncertain[0] > uncertain[1], "Beam #2 diff (further right) must outrank Beam #3 diff (further left): \(uncertain) texts=\(session.segmentTexts)")
        #expect(session.segmentCursor == uncertain[0])
        #expect(session.markedText == "我已經祭出信件")
        #expect(session.currentIndex == 0)
        let suggested = try #require(session.currentList.dropFirst().first?.text)
        #expect(["經寄", "寄", "寄出"].contains(suggested), "unexpected suggested: \(suggested) in \(session.segmentTexts)")

        // 2nd Tab: swaps 經祭 -> 經寄 (or 祭 -> 寄)!
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "我已經寄出信件")
        #expect(session.currentIndex == 1)

        // Space: moves to the Beam #3 uncertain segment (已) WITHOUT mutating it!
        #expect(session.handle(.space) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor == uncertain[1])
        #expect(session.markedText == "我已經寄出信件")
        #expect(session.currentIndex == 0)

        // Enter: commits 我已經寄出信件 and learns ONLY the 1 modified short segment!
        #expect(session.handle(.enter) == Response(consumed: true, commit: "我已經寄出信件"))
        let entries = decoder.listPersonalEntries()
        #expect(entries.count == 1)
        #expect(entries[0].text == suggested)
    }

    @Test("TB12: Live-toggled two-layer Vim edit mode (Normal h/l segment; Popup j/k candidate, -/= page) works ONLY when enabled")
    func vimEditNavigationSettingsAndBehavior() throws {
        // 1. ReviewSettings persistence (defaults false).
        #expect(!ReviewSettings.isVimEditNavigationEnabled(in: nil))
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(!ReviewSettings.isVimEditNavigationEnabled(in: defaults))
        ReviewSettings.setVimEditNavigation(true, in: defaults)
        #expect(ReviewSettings.isVimEditNavigationEnabled(in: defaults))
        ReviewSettings.setVimEditNavigation(false, in: defaults)
        #expect(!ReviewSettings.isVimEditNavigationEnabled(in: defaults))

        // 2. Vim mode ON: h/j/k/l compose normally when cursor == nil!
        let vimFlag = TabBoolFlag(true)
        let (s1, decoder1, dir1) = try makeTabSession(wholeSentence: true, learning: true, vimNav: vimFlag, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir1) }

        for key in parseKeys("hjkl") { _ = s1.handle(key) }
        #expect(s1.buffer == "hjkl", "h/j/k/l must compose normally when cursor == nil even with Vim mode ON")
        _ = s1.handle(.escape)
        #expect(s1.buffer.isEmpty)

        // 3. Vim mode ON (Item #179 two-layer): Tab opens Popup (window open) on 業; j/k step clamped;
        //    -/= page instead of switching segments; Enter confirms 頁 into Normal (window closed);
        //    Normal h/l move clamped without opening the popup; Normal j opens Popup without stepping;
        //    Popup Esc reverts back to Normal; Normal Esc exits the cursor; Enter commits + learns!
        let sentenceKeys = "vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}"
        for key in parseKeys(sentenceKeys) { _ = s1.handle(key) }
        #expect(s1.insertGenerated([
            "先讓設定業能及時更新",
            "先讓設定頁能及時更新",
            "先讓設定業能即時更新",
        ], ifBuffer: s1.buffer))

        #expect(s1.handle(.tab) == Response(consumed: true, commit: nil)) // focus 業
        let yeIdx = try #require(s1.segmentCursor)
        #expect(s1.markedText == "先讓設定業能及時更新")
        #expect(s1.isSelecting && s1.showsCandidateWindow, "Tab opens Popup mode")

        // j steps down to 頁 (index 1); k steps back up to 業 (index 0, clamped at 0); j again to 頁!
        #expect(s1.handle(.char("j")) == Response(consumed: true, commit: nil))
        #expect(s1.markedText == "先讓設定頁能及時更新" && s1.currentIndex == 1)
        #expect(s1.handle(.char("k")) == Response(consumed: true, commit: nil))
        #expect(s1.markedText == "先讓設定業能及時更新" && s1.currentIndex == 0)
        #expect(s1.handle(.char("k")) == Response(consumed: true, commit: nil))
        #expect(s1.currentIndex == 0, "k must clamp at 0")
        #expect(s1.handle(.char("j")) == Response(consumed: true, commit: nil))
        #expect(s1.markedText == "先讓設定頁能及時更新" && s1.currentIndex == 1)

        // Popup -/= flip pages (a one-page list stays put) and never switch segments.
        #expect(s1.handle(.equals) == Response(consumed: true, commit: nil))
        #expect(s1.handle(.char("-")) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == yeIdx && s1.isSelecting)
        #expect(s1.markedText == "先讓設定頁能及時更新")

        // Enter confirms 頁 and lands in Normal mode (cursor kept, window closed), without committing.
        #expect(s1.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == yeIdx && !s1.isSelecting && !s1.showsCandidateWindow)
        #expect(s1.markedText == "先讓設定頁能及時更新")

        // Normal l stops cleanly at the right edge; h at the left edge; the popup stays closed.
        let lastStop = s1.segmentTexts.indices.last!
        for _ in 0 ..< s1.segmentTexts.count + 2 {
            #expect(s1.handle(.char("l")) == Response(consumed: true, commit: nil))
        }
        #expect(s1.segmentCursor == lastStop, "l must stop cleanly at right edge without exiting edit mode")
        #expect(!s1.isSelecting && !s1.showsCandidateWindow)
        for _ in 0 ..< s1.segmentTexts.count + 2 {
            #expect(s1.handle(.char("h")) == Response(consumed: true, commit: nil))
        }
        #expect(s1.segmentCursor == 0, "h must stop cleanly at left edge without wrapping")
        #expect(!s1.isSelecting && !s1.showsCandidateWindow)

        // Normal j opens Popup on segment 0 without stepping; Popup j swaps it; Esc reverts ONLY
        // segment 0 and returns to Normal; Normal Esc exits the cursor while keeping 頁!
        #expect(s1.handle(.char("j")) == Response(consumed: true, commit: nil))
        #expect(s1.isSelecting && s1.showsCandidateWindow && s1.segmentTexts[0] == "先")
        #expect(s1.handle(.char("j")) == Response(consumed: true, commit: nil))
        #expect(s1.segmentTexts[0] != "先")
        #expect(s1.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == 0 && !s1.isSelecting && !s1.showsCandidateWindow)
        #expect(s1.markedText == "先讓設定頁能及時更新")
        #expect(s1.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == nil && !s1.isSelecting)
        #expect(s1.markedText == "先讓設定頁能及時更新")

        // Enter commits and learns 頁!
        #expect(s1.handle(.enter) == Response(consumed: true, commit: "先讓設定頁能及時更新"))
        #expect(decoder1.listPersonalEntries().count == 1)
        #expect(decoder1.listPersonalEntries()[0].text == "頁")

        // 4. Live toggle OFF: h/l while cursor != nil resume normal Zhuyin composition!
        vimFlag.value = false
        for key in parseKeys("w8{Space}y94ej/{Space}m06n041j4") { _ = s1.handle(key) }
        #expect(s1.handle(.left) == Response(consumed: true, commit: nil))
        #expect(s1.segmentCursor == 3)
        let beforeLen = s1.buffer.count
        #expect(s1.handle(.char("h")) == Response(consumed: true, commit: nil))
        #expect(s1.buffer.count == beforeLen + 1 && s1.buffer.hasSuffix("h"),
                "with Vim mode OFF, h while cursor != nil must compose Zhuyin normally")
        #expect(s1.segmentCursor == nil)
    }

    @Test("TB13: Digit 2 selection on a segment updates currentIndex == 1 while keeping isReviewing; the pick closes the list and ↓ reopens it (Item #232 PD-08)")
    func digitSelectionOnSegmentTracksCurrentIndexAndCandidateWindow() throws {
        let (session, _, dir) = try makeTabSession(wholeSentence: true, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        let keys = "ji3u3ek/{Space}ru4tj{Space}vup4ru04"
        for key in parseKeys(keys) { _ = session.handle(key) }
        #expect(session.insertGenerated([
            "我已經祭出信件",
            "我已經寄出信件",
            "我以經祭出信件",
        ], ifBuffer: session.buffer))

        // Tab focuses the Beam #2 uncertain segment (經祭 / 祭) with candidate #2 = 經寄 / 寄.
        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        let targetCursor = try #require(session.segmentCursor)
        #expect(session.currentIndex == 0)
        #expect(session.pageStart == 0)
        #expect(session.isReviewing && session.showsCandidateWindow)
        let secondCandidate = try #require(session.visibleCandidates.dropFirst().first)
        #expect(["經寄", "寄", "寄出"].contains(secondCandidate))

        // Pressing digit '2' updates marked text, moves currentIndex to 1, and keeps review on the
        // segment. Item #232 PD-08: the pick closes the list (the window hides, like the Rust core).
        #expect(session.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "我已經寄出信件")
        #expect(session.segmentCursor == targetCursor)
        #expect(session.currentIndex == 1)
        #expect(session.pageStart == 0)
        #expect(session.currentIndex - session.pageStart == 1)
        #expect(session.isReviewing)
        #expect(!session.showsCandidateWindow)
        // ↓ reopens the segment list on the current text (row 2).
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.showsCandidateWindow && session.currentIndex == 1)
        #expect(session.visibleCandidates[1] == secondCandidate)

        // Pressing digit '1' returns currentIndex to 0 while staying on the same segment.
        #expect(session.handle(.char("1")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "我已經祭出信件")
        #expect(session.segmentCursor == targetCursor)
        #expect(session.currentIndex == 0)
        #expect(session.isReviewing)
        #expect(!session.showsCandidateWindow)
    }
}
