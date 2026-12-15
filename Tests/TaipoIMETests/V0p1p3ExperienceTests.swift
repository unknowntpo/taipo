import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

/// Item #188 (macOS v0.1.3 candidate):
/// - A personal entry (`yml → 準`) never locks out the `yml` verbatim escape.
/// - Key2Text texts never show (or learn) a bogus ASCII space between two CJK characters.
/// - `↓` and `Tab` show the same list for a single-segment composition, and `Tab` on a segment
///   inside a sentence keeps the verbatim fallback.
@Suite struct V0p1p3ExperienceTests {
    private func makeSession(
        learn: [(keys: String, text: String)] = [],
        vim: Bool = false,
        macProfile: Bool = false
    ) throws -> (session: CompositionSession, decoder: Decoder, dir: URL, learned: () -> [(String, String)]) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-v0p1p3-\(UUID().uuidString)")
        let url = dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
        for entry in learn { _ = try decoder.learn(input: entry.keys, chosen: entry.text) }
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true },
            isSecureInput: { false },
            vimEditNavigation: { vim },
            preferMacPhysicalKeyboardPriors: { macProfile }
        )
        var records: [(String, String)] = []
        session.onLearn = { records.append(($0, $1)) }
        return (session, decoder, dir, { records })
    }

    private func typeRaw(_ text: String, into session: CompositionSession) {
        for ch in text {
            _ = ch == " " ? session.handle(.space) : session.handle(.char(ch))
        }
    }

    /// Moves the segment cursor with `←` until a segment's list contains `text`; returns that list.
    private func segmentList(containing text: String, in session: CompositionSession) -> [String]? {
        _ = session.handle(.left)
        for _ in 0 ..< max(1, session.segmentTexts.count) {
            if session.currentDisplayCandidates.contains(text) { return session.currentDisplayCandidates }
            _ = session.handle(.left)
        }
        return nil
    }

    /// The `↓` list without the two rows `Tab` leaves out by design: the Spec 052 Zhuyin literal
    /// (never shown under a segment cursor) and the raw-keys literal row.
    private func comparableDownList(_ session: CompositionSession) -> [String] {
        session.candidates
            .filter { $0.source != .zhuyin && !($0.source == .literal && $0.text == session.buffer && $0.text.contains(where: \.isNumber)) }
            .map(\.text)
    }

    private static let ymlBeams = ["準", "尊", "樽"]
    private static let npmBeams = ["生育", "身宇", "身語", "身于"]
    // 送(nj/4) 出(tj ) yml 後(c.4) 能(s/6) 用(m/4)
    private static let ymlSentence = "nj/4tj yml c.4s/6m/4"
    private static let npmSentence = "nj/4tj npm c.4s/6m/4"

    // MARK: - Personal learning never blocks the verbatim escape

    @Test("TB20: a learned yml → 準 keeps yml in ↓ #1–#4 (with and without Key2Text beams)", arguments: [false, true])
    func learnedEntryKeepsYmlVerbatim(macProfile: Bool) throws {
        for beams in [Self.ymlBeams, []] {
            let (session, _, dir, _) = try makeSession(learn: [("yml", "準")], macProfile: macProfile)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw("yml", into: session)
            if !beams.isEmpty { _ = session.insertGenerated(beams, ifBuffer: "yml") }
            #expect(session.displayCandidates.first == "準", "learned 準 stays #1: \(session.displayCandidates.prefix(6))")
            #expect(session.displayCandidates.prefix(4).contains("yml"), "beams=\(beams) ↓: \(session.displayCandidates.prefix(6))")
            #expect(session.displayCandidates.filter { $0 == "yml" }.count == 1)
        }
    }

    @Test("TB20: a learned yml → 準 keeps yml on the yml segment of 送出 yml 後能用 (Tab / ←)", arguments: [false, true])
    func learnedEntryKeepsYmlInSentence(macProfile: Bool) throws {
        let (session, _, dir, _) = try makeSession(learn: [("yml", "準")], macProfile: macProfile)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.ymlSentence, into: session)
        _ = session.insertGenerated(["送出準後能用"], ifBuffer: session.buffer)
        let list = try #require(segmentList(containing: "yml", in: session),
                                "a segment typed as yml must offer yml: \(session.segmentTexts)")
        let index = try #require(list.firstIndex(of: "yml"))
        #expect(index > 0 && index <= 3, "yml in #2–#4: \(list.prefix(6))")
    }

    @Test("TB20: the lexicon still blocks the fallback: su3 (exact lexicon reading) gets no su3 row")
    func lexiconHitStillBlocksFallback() throws {
        let (session, _, dir, _) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("su3cl3", into: session)
        _ = session.insertGenerated(["你好", "妳好", "擬好"], ifBuffer: "su3cl3")
        #expect(!session.displayCandidates.prefix(4).contains("su3cl3"))
    }

    // MARK: - Bogus inter-CJK spaces from Key2Text

    @Test("KB20: 我 覺得 collapses into #1 我覺得 (one row), never shown or learned with the space", arguments: [false, true])
    func interCJKSpaceCollapsesAndDedupes(macProfile: Bool) throws {
        let (session, _, dir, learned) = try makeSession(macProfile: macProfile)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("ji3rm,62k6", into: session)  // 我覺得
        #expect(session.insertGenerated(["我覺得", "我 覺得", "我 覺 得", "我決得"], ifBuffer: session.buffer))
        let shown = session.displayCandidates
        #expect(Array(shown.prefix(2)) == ["我覺得", "我決得"], "↓: \(shown.prefix(6))")
        #expect(!shown.contains { $0.contains(" ") && $0.unicodeScalars.contains { (0x4E00 ... 0x9FFF).contains($0.value) } },
                "no CJK row keeps a space: \(shown.prefix(8))")
        #expect(shown.filter { $0 == "我覺得" }.count == 1)

        // A bogus-space text at #1 is cleaned before it can be committed or learned.
        typeRaw("ji3rm,62k6", into: session)
        #expect(session.insertGenerated(["我 覺得", "我覺得"], ifBuffer: session.buffer))
        #expect(session.displayCandidates.first == "我覺得")
        _ = session.handle(.down)
        #expect(session.handle(.char("1")).commit == "我覺得")
        #expect(!learned().contains { $0.1.contains(" ") }, "learned: \(learned())")
    }

    @Test("KB20: Key2Text spaces next to ASCII, digits or punctuation stay untouched")
    func asciiAdjacentSpacesStay() throws {
        for text in ["我用 npm 裝套件", "送出 yml 後能用", "- 測試", "2. 測試", "我覺得", "hello world", "你好， 世界"] {
            #expect(Key2TextOutputFilter.collapseInterCJKSpaces(text) == text, "\(text)")
        }
        #expect(Key2TextOutputFilter.collapseInterCJKSpaces("我 覺得") == "我覺得")
        #expect(Key2TextOutputFilter.collapseInterCJKSpaces("我 覺 得") == "我覺得")
        #expect(Key2TextOutputFilter.collapseInterCJKSpaces("我  覺得 npm 好 用") == "我覺得 npm 好用")
        #expect(Key2TextOutputFilter.apply("我 覺得", keys: "ji3rm,62k6") == "我覺得")
        #expect(Key2TextOutputFilter.apply("我用 npm 裝套件", keys: "ji3m/4 npm 5j;") == "我用 npm 裝套件")

        let (session, _, dir, _) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.npmSentence, into: session)
        #expect(session.insertGenerated(["送出 npm 後能用"], ifBuffer: session.buffer))
        #expect(session.displayCandidates.first == "送出 npm 後能用")
    }

    // MARK: - ↓ and Tab agree

    @Test("TB21: single segment npm / yml / 你好: Tab shows the same list as ↓ (Zhuyin literal aside)", arguments: [false, true])
    func singleSegmentDownAndTabAgree(macProfile: Bool) throws {
        let cases: [(keys: String, beams: [String], learn: [(keys: String, text: String)], must: String?)] = [
            ("npm", Self.npmBeams, [], "npm"),
            ("yml", Self.ymlBeams, [], "yml"),
            ("yml", Self.ymlBeams, [("yml", "準")], "yml"),
            ("su3cl3", ["你好", "妳好", "擬好"], [], nil),
        ]
        for c in cases {
            let (session, _, dir, _) = try makeSession(learn: c.learn, macProfile: macProfile)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw(c.keys, into: session)
            _ = session.insertGenerated(c.beams, ifBuffer: c.keys)
            let down = comparableDownList(session)
            #expect(!session.shouldPassThroughTab)
            #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
            let tab = session.currentList.map(\.text)
            let n = min(8, down.count)
            #expect(Array(tab.prefix(n)) == Array(down.prefix(n)), "\(c.keys) learn=\(c.learn.count)\n↓  \(down.prefix(n))\nTab \(tab.prefix(n))")
            if let must = c.must {
                #expect(tab.prefix(4).contains(must), "\(c.keys) Tab: \(tab.prefix(6))")
            }
        }
    }

    @Test("TB21: npm / yml inside 送出 … 後能用: ↓ shows whole sentences, Tab / ← on the segment offers the verbatim", arguments: [false, true])
    func sentenceDownAndTab(macProfile: Bool) throws {
        for (keys, primary, word) in [(Self.npmSentence, "送出生育後能用", "npm"), (Self.ymlSentence, "送出準後能用", "yml")] {
            let (session, _, dir, _) = try makeSession(macProfile: macProfile)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw(keys, into: session)
            _ = session.insertGenerated([primary], ifBuffer: session.buffer)
            // ↓ is the whole-clause list: every row is a whole sentence, never the bare word.
            _ = session.handle(.down)
            #expect(session.isSelecting && session.segmentCursor == nil)
            #expect(session.currentDisplayCandidates.first == primary)
            #expect(!session.currentDisplayCandidates.contains(word))
            _ = session.handle(.escape)

            // Tab enters segment review; the word's segment offers the verbatim in #2–#4.
            let (tabbed, _, tabDir, _) = try makeSession(macProfile: macProfile)
            defer { try? FileManager.default.removeItem(at: tabDir) }
            typeRaw(keys, into: tabbed)
            _ = tabbed.insertGenerated([primary], ifBuffer: tabbed.buffer)
            #expect(!tabbed.shouldPassThroughTab)
            #expect(tabbed.handle(.tab) == Response(consumed: true, commit: nil))
            var found: [String]?
            for _ in 0 ..< max(1, tabbed.segmentTexts.count) {
                if tabbed.currentDisplayCandidates.prefix(4).contains(word) { found = tabbed.currentDisplayCandidates; break }
                _ = tabbed.handle(.shiftTab)
            }
            if found == nil { found = segmentList(containing: word, in: tabbed) }
            let list = try #require(found, "\(word): no segment offers it: \(tabbed.segmentTexts)")
            #expect(list.prefix(4).contains(word), "\(word) segment list: \(list.prefix(6))")
            #expect(list.filter { $0 == word }.count == 1)
        }
    }

    @Test("TB22: red lines: bare yml / npm Tab passes through; 2. g4 offers no 2. 是 on any segment", arguments: [false, true])
    func redLinesHold(macProfile: Bool) throws {
        for word in ["yml", "npm", "ls"] {
            let (session, _, dir, learned) = try makeSession(macProfile: macProfile)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw(word, into: session)
            #expect(session.shouldPassThroughTab, "\(word) with no Chinese beam must pass Tab through")
            let response = session.handle(.tab)
            #expect(response.consumed == false && response.commit == word)
            #expect(learned().isEmpty, "Red Line B: bare ASCII never learns")
        }

        let (du, _, duDir, _) = try makeSession(macProfile: macProfile)
        defer { try? FileManager.default.removeItem(at: duDir) }
        typeRaw("ji32. g4u4", into: du)
        _ = du.handle(.tab)
        for _ in 0 ..< max(1, du.segmentTexts.count) {
            #expect(!du.currentDisplayCandidates.contains { $0.hasPrefix("2.") }, "\(du.currentDisplayCandidates.prefix(6))")
            _ = du.handle(.shiftTab)
        }
    }
}
