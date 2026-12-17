import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private let reviewRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private final class ReviewFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

/// Minimal synthetic lexicon for Spec 049 tests where Key2Text candidates are mocked.
/// Keeps debug-mode `swift test` from spending ~130 CPU-s running full-lexicon Viterbi
/// on 22–37 key sentences across parallel cooperative threads (same pattern as commit 488a5fb).
let spec049MinimalLexicon: Result<Lexicon, Error> = Result {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-spec049-min-lex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Rows are grouped by key (required by Lexicon's single-pass trie loader).
    let zhEntries: [(String, String, Int)] = [
        // 先讓設定業能及時更新好 / 你好
        ("vu0 ", "先", 500), ("vu0 ", "鮮", 200),
        ("b;4", "讓", 500),
        ("gk4", "設", 300),
        ("2u/4", "定", 300),
        ("gk42u/4", "設定", 800),
        ("u,4", "夜", 800), ("u,4", "業", 500), ("u,4", "頁", 300),
        ("s/6", "能", 500),
        ("ru6", "及", 400), ("ru6", "即", 300),
        ("g6", "時", 500),
        ("ru6g6", "及時", 800), ("ru6g6", "即時", 600),
        ("e/4", "更", 300),
        ("vup ", "新", 300),
        ("e/4vup ", "更新", 800),
        ("cl3", "好", 500),
        ("su3", "你", 500), ("su3", "泥", 100),
        ("su3cl3", "你好", 900),
        // 我以經祭出信件 / 我已經寄出信件 (default rule candidate differs so insertGenerated is monolithic .generated)
        ("ji3", "我", 800),
        ("u3", "椅", 600), ("u3", "以", 400), ("u3", "已", 300),
        ("ek/ ", "經", 500),
        ("ru4", "記", 600), ("ru4", "祭", 400), ("ru4", "寄", 300),
        ("tj ", "出", 500),
        ("vup4", "信", 300),
        ("ru04", "件", 300),
        ("vup4ru04", "信件", 800),
        // 蟑握政治權利 + in-place retype 5;3 (長/掌) and 5;  (張/蟑)
        ("5; ", "張", 600), ("5; ", "蟑", 200),
        ("5;3", "長", 600), ("5;3", "掌", 300),
        ("ji4", "握", 500),
        ("5/4", "政", 300),
        ("54", "治", 300),
        ("5/454", "政治", 800),
        ("fm06", "權", 300),
        ("x4", "利", 300),
        ("fm06x4", "權利", 800),
        // 我跟李宰城一起吃飯
        ("ekp ", "跟", 500),
        ("x3", "李", 500),
        ("y94", "在", 500), ("y94", "宰", 300), ("y94", "載", 200),
        ("t/6", "成", 500), ("t/6", "城", 400),
        ("u ", "一", 500),
        ("f3", "起", 500),
        ("u f3", "一起", 800),
        ("t ", "吃", 500),
        ("z04", "飯", 500),
        ("t z04", "吃飯", 800),
        // 長句子裡眼睛1aul3nji3定游標
        ("t;6", "長", 500),
        ("5 ", "子", 300),
        ("ru45 ", "句子", 800),
        ("x;3", "裡", 500),
        ("u03", "眼", 300),
        ("l/ ", "睛", 300),
        ("u03l/ ", "眼睛", 800),
        ("u6", "游", 300),
        ("1j8 ", "標", 300),
        ("u61j8 ", "游標", 800),
        // 他在公園三不 (for TB12 part 4 sharing s1)
        ("w8 y94", "他在", 800),
        ("ej/ m06", "公園", 800),
        ("n04", "三", 500),
        ("1j4", "不", 600), ("1j4", "步", 300),
    ]
    let grouped = Dictionary(grouping: zhEntries, by: \.0)
    let zhLines = grouped.keys.sorted().flatMap { key in
        (grouped[key] ?? []).map { "\($0.0)\t\($0.1)\t\($0.2)" }
    }
    let zhURL = dir.appendingPathComponent("zh.tsv")
    let enURL = dir.appendingPathComponent("en.tsv")
    try Data((zhLines.joined(separator: "\n") + "\n").utf8).write(to: zhURL)
    try Data("hello\t35\nthe\t35\n".utf8).write(to: enURL)
    return try Lexicon(zhURL: zhURL, enURL: enURL)
}

private func makeReviewSession(
    wholeSentence: Bool = false,
    twoStageEnter: Bool = false,
    learning: Bool = true,
    lexicon: Lexicon? = nil
) throws -> (CompositionSession, Decoder, URL, ReviewFlag) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-review-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let lex = try lexicon ?? sharedLexicon.get()
    let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
    let reviewFlag = ReviewFlag(twoStageEnter)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { false },
        twoStageEnterReview: { reviewFlag.value }
    )
    return (session, decoder, dir, reviewFlag)
}

@Suite("Whole-Sentence Review Stage (Scheme B / Scheme A prototype)")
struct WholeSentenceReviewTests {

    @Test("WR1: CompositionSession twoStageEnterReview closure toggles cleanly and ReviewSettings persists active preferences")
    func reviewSettingsPersistenceAndLiveToggle() throws {
        let (defaults, suite) = try TestDefaults.make()
        defer { TestDefaults.remove(suite) }
        #expect(!ReviewSettings.isVimEditNavigationEnabled(in: defaults))
        ReviewSettings.setVimEditNavigation(true, in: defaults)
        #expect(ReviewSettings.isVimEditNavigationEnabled(in: defaults))
        ReviewSettings.setVimEditNavigation(false, in: defaults)
        #expect(!ReviewSettings.isVimEditNavigationEnabled(in: defaults))

        #expect(ReviewSettings.isKeepPunctuationInCompositionEnabled(in: defaults))
        ReviewSettings.setKeepPunctuationInComposition(false, in: defaults)
        #expect(!ReviewSettings.isKeepPunctuationInCompositionEnabled(in: defaults))
        ReviewSettings.setKeepPunctuationInComposition(true, in: defaults)
        #expect(ReviewSettings.isKeepPunctuationInCompositionEnabled(in: defaults))

        // Live toggle on an existing session takes effect immediately on Enter.
        let (session, _, dir, flag) = try makeReviewSession(twoStageEnter: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.enter).commit == "我", "Scheme B commits on 1st Enter")

        flag.value = true
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.enter) == Response(consumed: true, commit: nil), "Scheme A enters Stage 2 on 1st Enter")
        #expect(session.isSelecting && session.showsCandidateWindow)
        #expect(session.handle(.enter).commit == "我", "Scheme A commits on 2nd Enter")
    }

    @Test("WR2: Scheme B hides candidate window while composing, shows on ↓ (← focuses with the list closed), and commits immediately on 1st Enter")
    func schemeBBehavior() throws {
        let (session, _, dir, _) = try makeReviewSession(twoStageEnter: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("w8{Space}y94ej/{Space}m06n041j4") { _ = session.handle(key) }
        #expect(session.currentCount > 1)
        #expect(!session.isReviewing)
        #expect(!session.showsCandidateWindow, "Stage 1 composing must hide candidate window")
        #expect(!session.willEnterReviewOnEnter)

        // Pressing ↓ enters Stage 2 on #1 (Spec 014 v0.1.3: the first ↓ changes nothing) and opens the window.
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.isSelecting && session.isReviewing && session.showsCandidateWindow)
        #expect(session.selectedIndex == 0)

        // Esc exits Stage 2 back to Stage 1 without clearing buffer and reverts highlight.
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(!session.isSelecting && !session.isReviewing && !session.showsCandidateWindow)
        #expect(session.selectedIndex == 0)
        #expect(session.markedText == "他在公園三不")

        // Pressing ← enters Stage 2 directly (no ↓ needed) on a segment; Item #232 PD-08: the list
        // stays closed until ↓.
        #expect(session.handle(.left) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor != nil && session.isReviewing && !session.showsCandidateWindow)
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.showsCandidateWindow)
        #expect(session.markedText == "他在公園三不", "the first ↓ only opens the list")

        // In Stage 1 (after stepping back out: Esc closes the list, Esc leaves the segment), 1st Enter commits immediately.
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor == nil && !session.showsCandidateWindow)
        #expect(session.handle(.enter).commit == "他在公園三不")
    }

    @Test("WR3: Scheme A enters Stage 2 on 1st Enter, commits on 2nd Enter or 1-9, steps out on Esc, and skips double-Enter on unambiguous bare ASCII")
    func schemeABehaviorAndErgonomicsSafeguard() throws {
        let (session, _, dir, _) = try makeReviewSession(wholeSentence: true, twoStageEnter: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Multi-candidate Chinese: 1st Enter opens Stage 2 at #1, 2nd Enter commits.
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(!session.showsCandidateWindow)
        #expect(session.willEnterReviewOnEnter)
        #expect(session.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(session.isSelecting && session.isReviewing && session.showsCandidateWindow)
        #expect(session.selectedIndex == 0)
        #expect(session.markedText == "我")
        #expect(session.handle(.enter).commit == "我")
        #expect(session.buffer.isEmpty && !session.showsCandidateWindow)

        // 2. 1st Enter + digit 2 commits #2 immediately without needing a 2nd Enter.
        for key in parseKeys("ji3") { _ = session.handle(key) }
        let second = try #require(session.displayCandidates.dropFirst().first)
        #expect(session.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(session.handle(.char("2")) == Response(consumed: true, commit: second))
        #expect(session.buffer.isEmpty)

        // 3. 1st Enter + Esc exits Stage 2 back to Stage 1 without clearing buffer.
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(session.isReviewing)
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(!session.isReviewing && !session.showsCandidateWindow)
        #expect(session.buffer == "ji3" && session.markedText == "我")
        // Clear for next case.
        #expect(session.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(session.buffer.isEmpty)

        // 4. Key2Text finishBeforeCommit runs BEFORE 1st Enter enters Stage 2, populating Top-4.
        for key in parseKeys("su3") { _ = session.handle(key) }
        let outcome = Key2TextPolicy.finishBeforeCommit(for: .enter, session: session, cancelPause: {}) { _, _ in
            .success(Key2TextResult(
                candidates: [
                    .init(text: "生成一", score: -0.1),
                    .init(text: "生成二", score: -0.2),
                    .init(text: "生成三", score: -0.3),
                    .init(text: "生成四", score: -0.4),
                ],
                helperMs: 12,
                roundTripMs: 14
            ))
        }
        guard case .inserted = outcome else {
            Issue.record("expected .inserted before Scheme A 1st Enter, got \(outcome)")
            return
        }
        #expect(session.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(session.showsCandidateWindow)
        #expect(session.visibleCandidates.prefix(4) == ["生成一", "生成二", "生成三", "生成四"])
        #expect(session.handle(.char("3")).commit == "生成三")

        // 5. Unambiguous bare single-token ASCII (e.g. username/CLI command with 1 candidate) commits on 1st Enter.
        for token in ["myuser123", "zzxq"] {
            for key in parseKeys(token) { _ = session.handle(key) }
            try #require(session.candidates.count == 1)
            #expect(!session.willEnterReviewOnEnter, "\(token) should skip double-Enter tax")
            #expect(session.handle(.enter).commit == token)
            #expect(session.buffer.isEmpty)
        }
    }

    @Test("WR4: Key2Text monolithic .generated sentence splits on ← into characters with the list closed, ↓ opens the focused character's list, a 1-9 fix (業→頁) changes only it, and learns ONLY the edited segment with CJK context")
    func key2TextGeneratedSentenceLeftSplitAndCleanLearn() throws {
        let (session, decoder, dir, _) = try makeReviewSession(wholeSentence: true, twoStageEnter: false, learning: true, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        var learnedCalls: [(String, String)] = []
        session.onLearn = { learnedCalls.append(($0, $1)) }

        // 先(vu0 ) 讓(b;4) 設(gk4) 定(2u/4) 業(u,4) 能(s/6) 及(ru6) 時(g6) 更(e/4) 新(vup )
        let sentenceKeys = "vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}"
        for key in parseKeys(sentenceKeys) { _ = session.handle(key) }
        #expect(session.insertGenerated(["先讓設定業能及時更新", "先讓設定業能即時更新"], ifBuffer: session.buffer))
        #expect(session.candidates[0].source == .generated)
        #expect(session.segmentTexts == ["先讓設定業能及時更新"], "precondition: monolithic single segment before ←")
        #expect(!session.showsCandidateWindow)

        // Pressing ← splits into multiple editable segments preserving every Key2Text character.
        #expect(session.handle(.left) == Response(consumed: true, commit: nil))
        #expect(session.segmentTexts.count > 1, "monolithic .generated sentence must split on ←: \(session.segmentTexts)")
        #expect(session.markedText == "先讓設定業能及時更新")
        #expect(session.segmentCursor == session.segmentTexts.indices.last)
        // Item #232 PD-08 owner ruling: ← focuses the last character and keeps the list closed.
        #expect(session.segmentTexts.last == "新")
        #expect(session.isReviewing && !session.showsCandidateWindow)

        // Segment ranges cover markedText contiguously.
        let ranges = session.segmentRanges
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == session.markedText.utf16.count)
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })

        // Walk ← until cursor lands on "業".
        for _ in 0 ..< session.segmentTexts.count {
            if let c = session.segmentCursor, session.segmentTexts[c] == "業" { break }
            _ = session.handle(.left)
        }
        let yeCursor = try #require(session.segmentCursor)
        #expect(session.segmentTexts[yeCursor] == "業", "segments: \(session.segmentTexts)")
        #expect(session.isReviewing && !session.showsCandidateWindow)
        // A digit with the list closed picks nothing (no rows are shown).
        #expect(session.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業能及時更新")

        // The first ↓ opens the focused character's list without changing it (PD-09).
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定業能及時更新")
        #expect(session.showsCandidateWindow)

        // Select "頁" with main-keyboard 1-9.
        let pageIdx = try #require(session.currentList.firstIndex { $0.text == "頁" }, "candidates for 業: \(session.currentList.map(\.text))")
        while pageIdx >= session.pageStart + CompositionSession.pageSize {
            _ = session.handle(.pageDown)
        }
        let digit = Character(String(pageIdx - session.pageStart + 1))
        #expect(session.handle(.char(digit)) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "先讓設定頁能及時更新")
        #expect(session.segmentCursor == yeCursor)
        #expect(session.lockedSegments == [yeCursor])
        #expect(session.isReviewing && !session.showsCandidateWindow)

        // Commit via Enter: sends fixed sentence and learns ONLY ("u,4", "頁") with preceding context "設定".
        #expect(session.handle(.enter).commit == "先讓設定頁能及時更新")
        try #require(learnedCalls.count == 1)
        #expect(learnedCalls[0] == ("u,4", "頁"))
        let entries = decoder.listPersonalEntries()
        try #require(entries.count == 1)
        #expect(entries[0].keys == "u,4")
        #expect(entries[0].text == "頁")
        #expect(entries[0].contextPrefix == "設定")
    }

    @Test("WR5: Key2Text >32-key monolithic sentence and 2-char single-word .generated both split cleanly on ←")
    func longOver32KeyAndSyllableFallbackSplits() throws {
        let (session, _, dir, _) = try makeReviewSession(wholeSentence: true, twoStageEnter: false, lexicon: spec049MinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. >32 keys: 先讓設定業能及時更新好 (35 keys > Decoder.maxKeys = 32)
        let longKeys = "vu0{Space}b;4gk42u/4u,4s/6ru6g6e/4vup{Space}cl3"
        for key in parseKeys(longKeys) { _ = session.handle(key) }
        try #require(session.buffer.utf8.count > 32)
        #expect(session.insertGenerated(["先讓設定業能及時更新好"], ifBuffer: session.buffer))
        #expect(session.segmentTexts == ["先讓設定業能及時更新好"])

        #expect(session.handle(.left) == Response(consumed: true, commit: nil))
        #expect(session.segmentTexts.count > 1, "expected >32-key generated sentence to split: \(session.segmentTexts)")
        #expect(session.markedText == "先讓設定業能及時更新好")
        #expect(session.segmentTexts.contains("業"))
        _ = session.handle(.escape)
        _ = session.handle(.escape)

        // 2. 2-char single dictionary word whose .generated has a typo ("泥好" for su3cl3) falls back to syllable split.
        for key in parseKeys("su3cl3") { _ = session.handle(key) }
        #expect(session.insertGenerated(["泥好"], ifBuffer: session.buffer))
        #expect(session.handle(.left) == Response(consumed: true, commit: nil))
        #expect(session.segmentTexts == ["泥", "好"])
        #expect(session.segmentCursor == 1)
        _ = session.handle(.left)
        #expect(session.segmentCursor == 0)
        _ = session.handle(.down) // Item #232 PD-08/PD-09: open the closed list first
        let niIdx = try #require(session.currentList.firstIndex { $0.text == "你" })
        #expect(session.handle(.char(Character(String(niIdx + 1)))) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "你好")
    }

    @Test("WR6: Numpad 1-9 and PageUp/PageDown/=/ - work inside Stage 2 and preserve Stage 1 / empty-buffer pass-through")
    func numpadAndPagingKeys() throws {
        let (session, _, dir, _) = try makeReviewSession(twoStageEnter: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Empty buffer: numpad, equals, pageUp/Down pass through untouched.
        for key in [Key.keypadDigit(1), .equals, .pageUp, .pageDown] {
            #expect(session.handle(key) == Response(consumed: false, commit: nil))
        }

        // Stage 1: keypadDigit / equals / pageDown commit and pass through; '-' composes (Zhuyin ㄦ).
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.keypadDigit(2)) == Response(consumed: false, commit: "我"))
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.equals) == Response(consumed: false, commit: "我"))
        for key in parseKeys("ji3") { _ = session.handle(key) }
        #expect(session.handle(.char("-")) == Response(consumed: true, commit: nil))
        #expect(session.buffer == "ji3-")
        _ = session.handle(.escape)

        // Stage 2 (whole-sentence review): PageDown / '=' jump by pageSize (9), PageUp / '-' jump back, keypadDigit commits!
        for key in parseKeys("ji3{Down}") { _ = session.handle(key) }
        try #require(session.candidates.count > 10)
        #expect(session.pageStart == 0)

        #expect(session.handle(.pageDown) == Response(consumed: true, commit: nil))
        #expect(session.pageStart == 9)
        #expect(session.selectedIndex == 9)

        #expect(session.handle(.pageUp) == Response(consumed: true, commit: nil))
        #expect(session.pageStart == 0)
        #expect(session.selectedIndex == 0)

        #expect(session.handle(.equals) == Response(consumed: true, commit: nil))
        #expect(session.pageStart == 9)
        let tenth = session.displayCandidates[9]
        #expect(session.handle(.keypadDigit(1)) == Response(consumed: true, commit: tenth))
        #expect(session.buffer.isEmpty)

        // '-' pages up inside Stage 2 instead of composing.
        for key in parseKeys("ji3{Down}") { _ = session.handle(key) }
        _ = session.handle(.equals)
        #expect(session.pageStart == 9)
        #expect(session.handle(.char("-")) == Response(consumed: true, commit: nil))
        #expect(session.pageStart == 0)
        let third = session.displayCandidates[2]
        #expect(session.handle(.keypadDigit(3)) == Response(consumed: true, commit: third))

        // Stage 2 (segment editing via ←): Item #232 PD-08: with the list closed a keypad digit
        // picks nothing; after ↓ opens the segment list, keypadDigit selects a segment candidate.
        for key in parseKeys("w8{Space}y94ej/{Space}m06n041j4{Left}{Left}{Left}{Left}") { _ = session.handle(key) }
        #expect(session.segmentCursor == 0 && session.isReviewing)
        #expect(session.handle(.keypadDigit(2)) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "他在公園三不")
        _ = session.handle(.down)
        #expect(session.handle(.keypadDigit(2)) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "她在公園三不")
        #expect(session.lockedSegments == [0])
    }

    @Test("WR7: Long whole-sentence (>6 CJK chars / >20 keys) non-#1 selection never dumps whole sentence into user.json")
    func longWholeSentenceDoesNotPollutePersonalMemory() throws {
        // Predicate unit checks.
        #expect(CompositionSession.isShortAutoLearnableTail(keys: "g4cl3", text: "示好"))
        #expect(CompositionSession.isShortAutoLearnableTail(keys: "hello world", text: "hello world"))
        #expect(CompositionSession.isShortAutoLearnableTail(keys: "g4cl3hello", text: "是好 hello"))
        #expect(!CompositionSession.isShortAutoLearnableTail(keys: "5k4ek7tj{Space}vu04y942u4u{Space}ju454", text: "這個出現在第一位置"))
        #expect(!CompositionSession.isShortAutoLearnableTail(keys: "53d4fu06jp6cj/41j4cj/4", text: "只看前文會不會"))

        // 1. Real bundled lexicon: picking a non-#1 rule candidate on a 9-char / >20-key sentence
        //    ("這個出現在第一位置", 25 keys) must NEVER dump the full sentence into user.json!
        let (s1, d1, dir1, _) = try makeReviewSession(wholeSentence: true, twoStageEnter: false, learning: true)
        defer { try? FileManager.default.removeItem(at: dir1) }
        for key in parseKeys("5k4ek7tj{Space}vu04y942u4u{Space}ju454") { _ = s1.handle(key) }
        try #require(s1.buffer.utf8.count > 20)
        let nonGenIdx = try #require(
            s1.candidates.dropFirst().firstIndex { $0.source != .generated && $0.source != .literal && $0.text.count > 6 },
            "expected a >6-char rule-engine candidate at index > 0: \(s1.displayCandidates.prefix(6))"
        )
        for _ in 0 ..< nonGenIdx { _ = s1.handle(.down) }
        let committed1 = try #require(s1.handle(.enter).commit)
        #expect(committed1.count > 6)
        let entries1 = d1.listPersonalEntries()
        #expect(entries1.allSatisfy { $0.text.count <= 4 && $0.keys.utf8.count <= 20 },
                "must NEVER store long whole sentence in user.json: \(entries1)")

        // 2. Real bundled lexicon: 7-char / >20-key sentence ("只看前文會不會", 23 keys) must NEVER
        //    write a 7-char entry into user.json when picking #2.
        let (s2, d2, dir2, _) = try makeReviewSession(wholeSentence: true, twoStageEnter: false, learning: true)
        defer { try? FileManager.default.removeItem(at: dir2) }
        for key in parseKeys("53d4fu06jp6cj/41j4cj/4") { _ = s2.handle(key) }
        try #require(s2.buffer.utf8.count > 20)
        let idx2 = try #require(
            s2.candidates.dropFirst().firstIndex { $0.source != .generated && $0.source != .literal },
            "expected rule candidate at index > 0: \(s2.displayCandidates.prefix(6))"
        )
        for _ in 0 ..< idx2 { _ = s2.handle(.down) }
        _ = s2.handle(.enter)
        let entries2 = d2.listPersonalEntries()
        #expect(entries2.allSatisfy { $0.text.count <= 4 && $0.keys.utf8.count <= 20 },
                "must NEVER store 7-char whole sentence in user.json: \(entries2)")

        // 3. Positive control: short phrase (<=6 CJK chars, <=20 keys) still learns normally.
        let (s3, d3, dir3, _) = try makeReviewSession(wholeSentence: false, twoStageEnter: false, learning: true)
        defer { try? FileManager.default.removeItem(at: dir3) }
        for key in parseKeys("g4cl3{Down}{Down}{Enter}") { _ = s3.handle(key) }
        #expect(d3.listPersonalEntries().count == 1)
        #expect(d3.listPersonalEntries().first?.text == "示好")
    }

    @Test("WR8: IME wiring, deferred Two-Stage Enter removal, and iOS portability stay clean")
    func wiringAndPortability() throws {
        let main = try String(contentsOf: reviewRepoRoot.appendingPathComponent("Sources/TaipoIMEApp/main.swift"), encoding: .utf8)
        #expect(!main.contains("isTwoStageEnterReviewEnabled"))
        #expect(main.contains("session.showsCandidateWindow"))
        #expect(main.contains("case 116: return .pageUp"))
        #expect(main.contains("case 121: return .pageDown"))
        #expect(main.contains("case 83: return .keypadDigit(1)"))
        #expect(main.contains("return .equals"))

        let settings = try String(contentsOf: reviewRepoRoot.appendingPathComponent("Sources/TaipoSettingsApp/TaipoSettingsApp.swift"), encoding: .utf8)
        #expect(!settings.contains("兩段 Enter 整句審閱模式"))
        #expect(!settings.contains("isTwoStageEnterReviewEnabled"))
        #expect(!settings.contains("setTwoStageEnterReview"))

        for relPath in ["Sources/TaipoIME/ReviewSettings.swift", "Sources/TaipoIME/CompositionSession.swift"] {
            let source = try String(contentsOf: reviewRepoRoot.appendingPathComponent(relPath), encoding: .utf8)
            for forbidden in ["import Carbon", "import AppKit", "import InputMethodKit", "import CoreML", "import MLX"] {
                #expect(!source.contains(forbidden), "\(relPath) must stay iOS-portable (no \(forbidden))")
            }
        }
    }
}
