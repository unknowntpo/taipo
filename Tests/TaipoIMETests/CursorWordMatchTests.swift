import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

private final class CwmBoolFlag {
    var value: Bool
    init(_ value: Bool) { self.value = value }
}

private let cwmMinimalLexicon: Result<Lexicon, Error> = Result {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-cwm-min-lex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let zhEntries: [(String, String, Int)] = [
        ("g4", "是", 2000), ("g4", "事", 900), ("g4", "市", 700), ("g4", "試", 200),
        ("283", "打", 1500),
        ("g4283", "試打", 10),
        ("m ", "淤", 400),
        ("t;3", "場", 1000),
        ("g4t;3", "市場", 1800),
        ("hk4", "測", 900),
        ("hk4g4", "測試", 1200),
        ("dl3", "考", 900),
        ("dl3g4", "考試", 1200),
        ("ji3", "我", 2000),
        ("u3", "以", 1000), ("u3", "已", 500),
        ("ek/ ", "經", 1000), ("ek/ ", "京", 500),
    ]
    let grouped = Dictionary(grouping: zhEntries, by: \.0)
    let zhLines = grouped.keys.sorted().flatMap { key in
        (grouped[key] ?? []).map { "\($0.0)\t\($0.1)\t\($0.2)" }
    }
    let zhURL = dir.appendingPathComponent("zh.tsv")
    let enURL = dir.appendingPathComponent("en.tsv")
    try Data((zhLines.joined(separator: "\n") + "\n").utf8).write(to: zhURL)
    try Data("give\t35\nme\t35\nfile\t35\n".utf8).write(to: enURL)
    return try Lexicon(zhURL: zhURL, enURL: enURL)
}

private func makeCwmSession(
    wholeSentence: Bool = true,
    learning: Bool = true,
    secure: CwmBoolFlag = CwmBoolFlag(false),
    lexicon: Lexicon? = nil
) throws -> (CompositionSession, Decoder, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-cwm-\(UUID().uuidString)")
    let url = dir.appendingPathComponent("user.json")
    let lex = try lexicon ?? sharedLexicon.get()
    let decoder = try Decoder(lexicon: lex, userDictionaryURL: url)
    let session = CompositionSession(
        decoder: decoder,
        isLearningEnabled: { learning },
        punctuationStyle: { .defaults },
        wholeSentenceKey2Text: { wholeSentence },
        isSecureInput: { secure.value }
    )
    return (session, decoder, dir)
}

@Suite("Cursor Word-Match: Beam-Diff Bleed Fix, 以詞定字, Suffix Overlap, & Multi-Segment Cursor Phrases")
struct CursorWordMatchTests {

    // MARK: - Bugfix 0: beamSegmentDiffs index-shift bleed & single-syllable phonetic guard

    @Test("CWM0: shifted same-length Beam candidate (give me試打md file / give me試打 md file) NEVER bleeds 打 into 是's choices, while legitimate homophone 試 DOES appear")
    func beamSegmentDiffsNoIndexShiftBleedAndPhoneticGuard() throws {
        // 1. Direct static LCS alignment check on exact 16-char == 16-char shifted sentence!
        let pieces: [CompositionSession.Piece] = [
            .init(start: 0, end: 5, text: "give", language: .en, isTail: false),
            .init(start: 5, end: 8, text: "me", language: .en, isTail: false),
            .init(start: 8, end: 10, text: "是", language: .zh, isTail: false),
            .init(start: 10, end: 13, text: "打", language: .zh, isTail: false),
            .init(start: 13, end: 15, text: "淤", language: .zh, isTail: false),
            .init(start: 15, end: 19, text: "file", language: .en, isTail: false),
        ]
        // Base joined = "give me 是打淤 file" (16 chars)
        // Shifted same-length = "give me試打md file" (16 chars — naive index slice grabbed "打" at index 8!)
        // Shifted 17-char = "give me試打 md file" (17 chars — space shift!)
        let diffs = CompositionSession.beamSegmentDiffs(
            for: pieces,
            beamTexts: ["give me 是打淤 file", "give me試打md file", "give me試打 md file"]
        )
        #expect(!diffs[2].alternatives.contains("打"), "打 from neighboring segment must NEVER bleed into 是: \(diffs[2].alternatives)")
        #expect(diffs[2].alternatives.contains("試"), "legitimate homophone 試 must align onto 是: \(diffs[2].alternatives)")
        #expect(diffs[3].alternatives.isEmpty, "matched segment 打 must have zero spurious diffs: \(diffs[3].alternatives)")

        // 2. End-to-end session test with real bundled zh.tsv (where 試 is #11 for g4, outside top-10 Viterbi!)
        let (session, _, dir) = try makeCwmSession(wholeSentence: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("give{Space}me{Space}g4283m{Space}file") { _ = session.handle(key) }
        #expect(session.insertGenerated([
            "give me 是打淤 file",
            "give me試打md file",
            "give me試打 md file",
        ], ifBuffer: session.buffer))

        _ = session.handle(.left)
        while let c = session.segmentCursor, session.segmentTexts[c] != "是" {
            let prev = c
            _ = session.handle(.left)
            if session.segmentCursor == prev { break }
        }
        let shiCursor = try #require(session.segmentCursor)
        #expect(session.segmentTexts[shiCursor] == "是", "segments: \(session.segmentTexts)")
        let choices = session.currentList.map(\.text)
        #expect(!choices.contains("打"), "打 must NEVER appear in 是's popup choices: \(choices)")
        #expect(choices.contains("試"), "legitimate homophone 試 from aligned Beam must appear in 是's choices: \(choices)")

        // 3. Phonetic sanity guard on single-syllable Chinese segment: even an in-place unrelated char
        //    (打 reading 283 at g4's exact slot!) must be rejected, while 試 (reading g4) is accepted.
        let (s2, _, dir2) = try makeCwmSession(wholeSentence: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }
        for key in parseKeys("give{Space}me{Space}g4m{Space}file") { _ = s2.handle(key) }
        #expect(s2.insertGenerated([
            "give me 是淤 file",
            "give me 打淤 file", // phonetically unrelated char at exact same slot!
            "give me 試淤 file", // legitimate homophone of g4 (#11 in zh.tsv)!
        ], ifBuffer: s2.buffer))
        _ = s2.handle(.left)
        while let c = s2.segmentCursor, s2.segmentTexts[c] != "是" {
            let prev = c
            _ = s2.handle(.left)
            if s2.segmentCursor == prev { break }
        }
        let s2Choices = s2.currentList.map(\.text)
        #expect(!s2Choices.contains("打"), "phonetic guard must reject unrelated 打 for g4: \(s2Choices)")
        #expect(s2Choices.prefix(2) == ["是", "試"], "legitimate homophone 試 must be accepted at #2: \(s2Choices)")
    }

    // MARK: - Feature 1A: Suffix-overlap deduplication during in-place retype

    @Test("CWM1A: retyping [是] in give me 是打 with g4283 (試打) deduplicates suffix 打 -> give me 試打, learns 試打, and respects Secure Input")
    func retypeSuffixOverlapDeduplicationAndSecureInput() throws {
        // 1. Exact scenario: give me 是打 -> cursor on 是 -> Backspace -> type g4283 (試打) -> Enter -> give me 試打 + learned!
        let (session, decoder, dir) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: cwmMinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("give{Space}me{Space}g4283") { _ = session.handle(key) }
        _ = session.insertGenerated(["give me 是打"], ifBuffer: session.buffer)
        _ = session.handle(.left)
        while let c = session.segmentCursor, session.segmentTexts[c] != "是" {
            let prev = c
            _ = session.handle(.left)
            if session.segmentCursor == prev { break }
        }
        try #require(session.segmentTexts == ["give", "me", "是", "打"])
        try #require(session.segmentCursor.map { session.segmentTexts[$0] } == "是")

        #expect(session.handle(.backspace) == Response(consumed: true, commit: nil))
        #expect(session.isRetyping)
        #expect(session.markedText == "give me 打")

        for key in parseKeys("g4283") { _ = session.handle(key) }
        #expect(session.isRetyping)
        let shidaIdx = try #require(session.displayCandidates.firstIndex(of: "試打"), "candidates: \(session.displayCandidates)")
        for _ in 0 ... shidaIdx { _ = session.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(session.markedText == "give me 試打", "live preview must deduplicate overlapping suffix 打 (never 試打打)")

        #expect(session.handle(.enter) == Response(consumed: true, commit: "give me 試打"))
        #expect(decoder.listPersonalEntries().contains { $0.keys == "g4283" && $0.text == "試打" },
                "retype overlap correction must learn g4283 -> 試打: \(decoder.listPersonalEntries())")

        // 2. Secure Input Red Line A: identical flow with Secure Input ON commits cleanly but NEVER learns!
        let secureFlag = CwmBoolFlag(true)
        let (secSession, secDecoder, secDir) = try makeCwmSession(
            wholeSentence: true,
            learning: true,
            secure: secureFlag,
            lexicon: cwmMinimalLexicon.get()
        )
        defer { try? FileManager.default.removeItem(at: secDir) }

        for key in parseKeys("give{Space}me{Space}g4283") { _ = secSession.handle(key) }
        _ = secSession.insertGenerated(["give me 是打"], ifBuffer: secSession.buffer)
        _ = secSession.handle(.left)
        while let c = secSession.segmentCursor, secSession.segmentTexts[c] != "是" {
            let prev = c
            _ = secSession.handle(.left)
            if secSession.segmentCursor == prev { break }
        }
        try #require(secSession.segmentCursor.map { secSession.segmentTexts[$0] } == "是")
        _ = secSession.handle(.backspace)
        for key in parseKeys("g4283") { _ = secSession.handle(key) }
        let secShidaIdx = try #require(secSession.displayCandidates.firstIndex(of: "試打"))
        for _ in 0 ... secShidaIdx { _ = secSession.handle(.down) }  // 1st ↓ opens the list (Spec 014 v0.1.3)
        #expect(secSession.handle(.enter) == Response(consumed: true, commit: "give me 試打"))
        #expect(secDecoder.listPersonalEntries().isEmpty, "Secure Input must block learning on retype suffix overlap")

        // 3. Real bundled zh.tsv lexicon: 是場 (g4 + t;3) -> Backspace 是 -> type g4t;3 (市場) -> 市場 (NOT 市場場)!
        //    Also verify Backspace inside retype restores 場 and Esc restores 是場.
        let (realSession, realDecoder, realDir) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: realDir) }

        for key in parseKeys("g4t;3") { _ = realSession.handle(key) }
        #expect(realSession.insertGenerated(["是場"], ifBuffer: realSession.buffer))
        _ = realSession.handle(.left) // splits to ["是", "場"], cursor on "場"
        _ = realSession.handle(.left) // cursor on "是"
        try #require(realSession.segmentTexts == ["是", "場"] && realSession.segmentCursor == 0)

        _ = realSession.handle(.backspace)
        for key in parseKeys("g4t;3") { _ = realSession.handle(key) }
        #expect(realSession.markedText == "市場", "real zh.tsv overlap must preview 市場, not 市場場")

        // Backspace removes '3' -> suffix 場 reappears cleanly.
        _ = realSession.handle(.backspace)
        #expect(realSession.markedText.hasSuffix("場"))
        _ = realSession.handle(.char("3"))
        #expect(realSession.markedText == "市場")

        #expect(realSession.handle(.enter) == Response(consumed: true, commit: "市場"))
        #expect(realDecoder.listPersonalEntries().contains { $0.keys == "g4t;3" && $0.text == "市場" })
    }

    // MARK: - Feature 1B: Pinpoint char by word (以詞定字)

    @Test("CWM1B: typing 測試 (hk4g4) or 考試 (dl3g4) while retyping 是 (g4) surfaces pinpoint 試 at #2, preserves slot key g4, and keeps #1 full-word retype intact")
    func retypePinpointCharByWord() throws {
        // 1. Real bundled zh.tsv (試 is #11 in g4): cursor on 是 in give me 是打 -> BS -> hk4g4 (測試) -> #2 is 試!
        let (session, decoder, dir) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir) }

        for key in parseKeys("give{Space}me{Space}g4283") { _ = session.handle(key) }
        _ = session.insertGenerated(["give me 是打"], ifBuffer: session.buffer)
        try #require(session.markedText == "give me 是打")
        _ = session.handle(.left)
        while let c = session.segmentCursor, session.segmentTexts[c] != "是" {
            let prev = c
            _ = session.handle(.left)
            if session.segmentCursor == prev { break }
        }
        let shiIdx = try #require(session.segmentCursor)
        #expect(session.segmentTexts[shiIdx] == "是")

        _ = session.handle(.backspace)
        for key in parseKeys("hk4g4") { _ = session.handle(key) }
        #expect(session.isRetyping)
        #expect(session.displayCandidates.count >= 2)
        #expect(session.displayCandidates[0] == "測試", "full word stays #1 for normal multi-char retype")
        #expect(session.displayCandidates[1] == "試", "pinpoint char 試 from 測試 must appear at #2: \(session.displayCandidates.prefix(5))")

        // Press ↓ to preview pinpoint 試, then digit '2' to pick #2!
        _ = session.handle(.down)  // 1st ↓ only opens the list (Spec 014 v0.1.3)
        #expect(session.handle(.down) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "give me 試打", "live preview of pinpoint #2 must show give me 試打")
        #expect(session.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(!session.isRetyping)
        #expect(session.markedText == "give me 試打")
        #expect(session.segmentTexts == ["give", "me", "試", "打"])
        #expect(session.buffer == "give me g4283", "pinpoint selection MUST preserve original key g4, NOT hk4g4!")

        // Moving cursor back onto 試 still queries g4 homophones (是/事/市...), NOT 測試!
        let retypedCursor = try #require(session.segmentCursor)
        #expect(session.segmentTexts[retypedCursor] == "試")
        let reopenedChoices = session.currentList.map(\.text)
        #expect(reopenedChoices.contains("是") && reopenedChoices.contains("事") && !reopenedChoices.contains("測試"),
                "cursor on pinpoint 試 must still use g4 readings: \(reopenedChoices)")

        // Enter commits give me 試打 and learns ("g4", "試")!
        #expect(session.handle(.enter) == Response(consumed: true, commit: "give me 試打"))
        #expect(decoder.listPersonalEntries().contains { $0.keys == "g4" && $0.text == "試" })

        // 2. Selecting #1 (測試) still inserts full 測試 (zero regression to normal multi-char retype!).
        let (s2, _, dir2) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }
        for key in parseKeys("give{Space}me{Space}g4283") { _ = s2.handle(key) }
        _ = s2.insertGenerated(["give me 是打"], ifBuffer: s2.buffer)
        try #require(s2.markedText == "give me 是打")
        _ = s2.handle(.left)
        while let c = s2.segmentCursor, s2.segmentTexts[c] != "是" {
            let prev = c
            _ = s2.handle(.left)
            if s2.segmentCursor == prev { break }
        }
        _ = s2.handle(.backspace)
        for key in parseKeys("hk4g4") { _ = s2.handle(key) }
        #expect(s2.handle(.enter) == Response(consumed: true, commit: "give me 測試打"))

        // 3. Also works with 考試 (dl3g4) -> pinpoint 試 at #2, selected via ↓ + Enter directly, and Secure Input blocks learning!
        let (s3, d3, dir3) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir3) }
        for key in parseKeys("g4283") { _ = s3.handle(key) }
        _ = s3.insertGenerated(["是打"], ifBuffer: s3.buffer)
        try #require(s3.markedText == "是打")
        _ = s3.handle(.left)
        _ = s3.handle(.left)
        _ = s3.handle(.backspace)
        for key in parseKeys("dl3g4") { _ = s3.handle(key) }
        #expect(s3.displayCandidates.prefix(2) == ["考試", "試"])
        _ = s3.handle(.down); _ = s3.handle(.down)
        #expect(s3.handle(.enter) == Response(consumed: true, commit: "試打"))
        #expect(d3.listPersonalEntries().contains { $0.keys == "g4" && $0.text == "試" })

        let secPinFlag = CwmBoolFlag(true)
        let (s4, d4, dir4) = try makeCwmSession(wholeSentence: true, learning: true, secure: secPinFlag, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir4) }
        for key in parseKeys("g4283") { _ = s4.handle(key) }
        _ = s4.handle(.left)
        _ = s4.handle(.left)
        _ = s4.handle(.backspace)
        for key in parseKeys("hk4g4") { _ = s4.handle(key) }
        #expect(s4.select(1) == nil)
        #expect(s4.markedText == "試打")
        #expect(s4.buffer == "g4283")
        #expect(s4.handle(.enter) == Response(consumed: true, commit: "試打"))
        #expect(d4.listPersonalEntries().isEmpty, "Secure Input must block learning pinpoint char")
    }

    // MARK: - Feature 2: Multi-segment phrase candidates at cursor

    @Test("CWM2: cursor on 是 offers multi-segment lexicon phrase (市場), learned phrase (試打), multi-segment Beam diff, clean ↓/↑ preview + Esc restore, and Secure Input guard")
    func cursorMultiSegmentPhraseCandidatesAndPreview() throws {
        // 1. Real bundled zh.tsv phrase: 是場 (g4 + t;3) -> cursor on 是 -> #1 是, #2 市場 -> picking #2 replaces both!
        let (s1, d1, dir1) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir1) }

        for key in parseKeys("g4t;3") { _ = s1.handle(key) }
        #expect(s1.insertGenerated(["是場"], ifBuffer: s1.buffer))
        _ = s1.handle(.left) // cursor on 場 (1)
        _ = s1.handle(.left) // cursor on 是 (0)
        try #require(s1.segmentTexts == ["是", "場"] && s1.segmentCursor == 0)

        let list1 = s1.currentList.map(\.text)
        #expect(list1.first == "是", "Spec 036 invariant: #1 must stay current segment text")
        #expect(list1.prefix(3).contains("市場"), "multi-segment lexicon phrase 市場 must appear in top choices: \(list1.prefix(6))")
        let marketIdx = try #require(list1.firstIndex(of: "市場"))
        #expect(s1.handle(.char(Character(String(marketIdx + 1)))) == Response(consumed: true, commit: nil))
        #expect(s1.markedText == "市場")
        #expect(s1.segmentTexts == ["市場"])
        #expect(s1.lockedSegments == [0])
        #expect(s1.handle(.enter) == Response(consumed: true, commit: "市場"))
        #expect(d1.listPersonalEntries().contains { $0.keys == "g4t;3" && $0.text == "市場" })

        // 2. Learned multi-segment phrase (試打 in UserDictionary for g4283) + ↓/↑ preview across span 2 and span 1 + Esc restore!
        let (s2, d2, dir2) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir2) }

        for key in parseKeys("give{Space}me{Space}g4283") { _ = s2.handle(key) }
        try #require(s2.segmentTexts == ["give", "me", "是", "打"])
        // Teach ("g4283", "試打") in UserDictionary while buffer has ["give", "me", "是", "打"].
        _ = try d2.addManualEntry(keys: "g4283", text: "試打", language: .zh)
        _ = s2.handle(.left)
        while let c = s2.segmentCursor, s2.segmentTexts[c] != "是" {
            let prev = c
            _ = s2.handle(.left)
            if s2.segmentCursor == prev { break }
        }
        let shiCursor = try #require(s2.segmentCursor)
        #expect(s2.segmentTexts == ["give", "me", "是", "打"])
        #expect(s2.segmentTexts[shiCursor] == "是")

        let list2 = s2.currentList.map(\.text)
        #expect(list2.prefix(2) == ["是", "試打"], "learned multi-segment phrase 試打 must appear right after #1 是: \(list2.prefix(5))")
        let singleAlt = try #require(list2.dropFirst(2).first)
        #expect(singleAlt.count == 1, "single-char homophones must follow multi-segment phrases: \(list2.prefix(5))")

        // ↓ previews span-2 phrase 試打; ↓ again previews span-1 singleAlt without losing 打; ↑ returns to 試打; Esc restores 是 + 打!
        #expect(s2.handle(.down) == Response(consumed: true, commit: nil))
        #expect(s2.markedText == "give me 試打")
        #expect(s2.segmentTexts == ["give", "me", "試打"])
        #expect(s2.currentIndex == 1)

        #expect(s2.handle(.down) == Response(consumed: true, commit: nil))
        #expect(s2.markedText == "give me \(singleAlt)打", "stepping from span-2 to span-1 must restore 打 intact!")
        #expect(s2.segmentTexts == ["give", "me", singleAlt, "打"])
        #expect(s2.currentIndex == 2)

        #expect(s2.handle(.up) == Response(consumed: true, commit: nil))
        #expect(s2.markedText == "give me 試打")
        #expect(s2.currentIndex == 1)

        // Esc cancels selection and restores exact original ["give", "me", "是", "打"]!
        #expect(s2.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(!s2.isSelecting)
        #expect(s2.segmentCursor == shiCursor)
        #expect(s2.markedText == "give me 是打")
        #expect(s2.segmentTexts == ["give", "me", "是", "打"])
        #expect(s2.lockedSegments.isEmpty)

        // Now confirm #2 ("試打") via digit '2' and commit!
        #expect(s2.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(s2.markedText == "give me 試打")
        #expect(s2.segmentTexts == ["give", "me", "試打"])
        #expect(s2.handle(.enter) == Response(consumed: true, commit: "give me 試打"))

        // 3. Multi-segment Beam alternative: Beam #2 differs across 2 adjacent Chinese segments (以經 -> 已京)
        //    even though u3ek/  is NOT a lexicon phrase, surfacing 已京 as a span-2 Beam candidate!
        let (s3, _, dir3) = try makeCwmSession(wholeSentence: true, learning: true, lexicon: cwmMinimalLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir3) }
        for key in parseKeys("ji3u3ek/{Space}") { _ = s3.handle(key) }
        #expect(s3.insertGenerated(["我以經", "我已京"], ifBuffer: s3.buffer))
        _ = s3.handle(.left) // splits into ["我", "以", "經"], cursor on 經 (2)
        _ = s3.handle(.left) // cursor on 以 (1)
        try #require(s3.segmentTexts == ["我", "以", "經"] && s3.segmentCursor == 1)
        let beamList = s3.currentList.map(\.text)
        #expect(beamList.prefix(2) == ["以", "已京"], "multi-segment Beam alternative 已京 must appear at #2: \(beamList)")
        #expect(s3.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(s3.markedText == "我已京")
        #expect(s3.segmentTexts == ["我", "已京"])
        #expect(s3.handle(.enter) == Response(consumed: true, commit: "我已京"))

        // 4. Secure Input Red Line A: selecting multi-segment phrase 市場 under Secure Input NEVER learns!
        let secFlag = CwmBoolFlag(true)
        let (s5, d5, dir5) = try makeCwmSession(wholeSentence: true, learning: true, secure: secFlag, lexicon: sharedLexicon.get())
        defer { try? FileManager.default.removeItem(at: dir5) }
        for key in parseKeys("g4t;3") { _ = s5.handle(key) }
        #expect(s5.insertGenerated(["是場"], ifBuffer: s5.buffer))
        _ = s5.handle(.left)
        _ = s5.handle(.left)
        let secMarketIdx = try #require(s5.currentList.firstIndex { $0.text == "市場" })
        _ = s5.handle(.char(Character(String(secMarketIdx + 1))))
        #expect(s5.handle(.enter) == Response(consumed: true, commit: "市場"))
        #expect(d5.listPersonalEntries().isEmpty, "Secure Input must block learning multi-segment cursor selection")
    }
}
