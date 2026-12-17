import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// Item #179 (macOS v0.1.2): `Tab` segment choices share the `↓` `#4` verbatim fallback (TB14),
/// and the two-layer Vim mode (Normal / Popup) when `vimEditNavigation` is on (TB15–TB18).
@Suite struct V0p1p2VimPopupTests {
    private func makeSession(
        vim: Bool,
        wholeSentence: Bool = true,
        userURL: URL? = nil
    ) throws -> (session: CompositionSession, decoder: Decoder, dir: URL, learned: () -> [(String, String)]) {
        let dir = userURL?.deletingLastPathComponent() ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-v0p1p2-vim-\(UUID().uuidString)")
        let url = userURL ?? dir.appendingPathComponent("user.json")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: url)
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { wholeSentence },
            isSecureInput: { false },
            vimEditNavigation: { vim }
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

    private static let npmBeams = ["生育", "身宇", "身語", "身于"]
    private static let sentenceKeys = "ji3rup wu0 fm4w961o3t au04"
    private static let sentenceBeams = ["我今天去台北吃麵", "我今天去臺北吃麵", "我今天去台北吃面", "我金天去台北吃麵"]

    // MARK: - TB14: Tab segment choices share the ↓ #4 verbatim fallback

    @Test("TB14: Tab on standalone npm offers npm at #4, a digit pick learns it and pins it at #1 next time")
    func tabSegmentChoicesOfferNpmAndLearn() throws {
        let (session, decoder, dir, learned) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("npm", into: session)
        #expect(session.insertGenerated(Self.npmBeams, ifBuffer: "npm"))
        #expect(session.displayCandidates.prefix(4).last == "npm", "↓ list: \(session.displayCandidates.prefix(6))")

        #expect(session.handle(.tab) == Response(consumed: true, commit: nil))
        #expect(session.segmentCursor != nil)
        let choices = session.currentDisplayCandidates
        #expect(choices.first == "生育")
        #expect(choices.count >= 4 && choices[3] == "npm", "Tab list must show npm at #4: \(choices.prefix(8))")
        #expect(choices.filter { $0 == "npm" }.count == 1)

        // Digit 4 on the segment, then a click-free commit path: a non-bare-ASCII-blocked commit.
        #expect(session.handle(.char("4")) == Response(consumed: true, commit: nil))
        #expect(session.markedText == "npm")
        // Non-Vim: the segment stays in review; Enter keeps ADR-005 Red Line B (bare ASCII never learns).
        #expect(session.handle(.enter).commit == "npm")
        #expect(!learned().contains { $0 == ("npm", "npm") }, "Enter must keep Red Line B")

        // ↓ + digit 4 learns (explicit pick), then npm is #1 on both ↓ and Tab paths.
        typeRaw("npm", into: session)
        #expect(session.insertGenerated(Self.npmBeams, ifBuffer: "npm"))
        _ = session.handle(.down)
        #expect(session.handle(.char("4")).commit == "npm")
        #expect(learned().contains { $0 == ("npm", "npm") })
        #expect(decoder.listPersonalEntries().contains { $0.text == "npm" })

        typeRaw("npm", into: session)
        _ = session.insertGenerated(Self.npmBeams, ifBuffer: "npm")
        #expect(session.displayCandidates.first == "npm", "learned npm must be #1: \(session.displayCandidates.prefix(5))")
        #expect(session.markedText == "npm")
        _ = session.handle(.left)
        #expect(session.currentDisplayCandidates.first == "npm", "segment list #1 after learning: \(session.currentDisplayCandidates.prefix(5))")
    }

    @Test("TB14: Vim Tab on standalone npm, digit 4 commits npm at once and learns it")
    func vimTabNpmDigitLearns() throws {
        let (session, decoder, dir, learned) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("npm", into: session)
        #expect(session.insertGenerated(Self.npmBeams, ifBuffer: "npm"))
        _ = session.handle(.tab)
        #expect(session.showsCandidateWindow && session.currentDisplayCandidates[3] == "npm")
        #expect(session.handle(.char("4")) == Response(consumed: true, commit: "npm"))
        #expect(learned().contains { $0 == ("npm", "npm") })
        #expect(decoder.listPersonalEntries().contains { $0.text == "npm" })
    }

    @Test("TB14: npm inside a Chinese sentence offers npm on its segment; jo3 keeps exact homophones without a jo3 literal")
    func sentenceSegmentOffersNpmAndJo3StaysClean() throws {
        let (session, _, dir, learned) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 先(vu0 ) 跑(ql3) npm 安(0 ) 裝(5j; ): the segment typed as `npm ` offers `npm` in #1–#4.
        typeRaw("vu0 ql3npm 0 5j; ", into: session)
        #expect(session.insertGenerated(["先跑生育安裝"], ifBuffer: session.buffer))
        _ = session.handle(.left)
        var found = false
        for _ in 0 ..< session.segmentTexts.count {
            if session.currentDisplayCandidates.prefix(4).contains("npm") { found = true; break }
            _ = session.handle(.left)
        }
        #expect(found, "a segment typed as npm must offer npm in its choices: \(session.segmentTexts)")
        let npmIndex = try #require(session.currentDisplayCandidates.firstIndex(of: "npm"))
        #expect(npmIndex > 0 && npmIndex <= 3)
        #expect(session.select(npmIndex) == nil)
        #expect(session.markedText.contains("npm"))
        let committed = session.markedText
        #expect(session.handle(.enter).commit == committed)
        #expect(learned().contains { $0.1 == "npm" }, "a locked npm segment in a Chinese sentence learns on Enter")

        // Anti-pollution: 都是 (`2. g4`) inside a sentence never offers a `2. 是` list-prefix literal.
        let (du, _, duDir, _) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: duDir) }
        typeRaw("ji32. g4u4", into: du)
        _ = du.handle(.left)
        for _ in 0 ..< du.segmentTexts.count {
            #expect(!du.currentDisplayCandidates.contains { $0.hasPrefix("2.") },
                    "segment \(String(describing: du.segmentCursor)) must not offer a list prefix: \(du.currentDisplayCandidates.prefix(6))")
            _ = du.handle(.left)
        }

        let (jo, _, joDir, _) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: joDir) }
        typeRaw("5; 284jo3", into: jo)
        _ = jo.insertGenerated(["張大偉"], ifBuffer: jo.buffer)
        _ = jo.handle(.left)
        let choices = jo.currentDisplayCandidates
        #expect(choices.contains("煒"))
        #expect(!choices.contains("jo3"))
    }

    // MARK: - TB15: Vim single-segment Popup

    @Test("TB15: Vim single segment: ↓ and Tab open the popup, -/= page, h/l walk characters, j/k step, Enter/Space/digit commit at once")
    func vimSingleSegmentPopup() throws {
        // ↓ on jo3: popup open, l pages forward, h back, j/k step, Space commits and learns.
        do {
            let (s, _, dir, learned) = try makeSession(vim: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw("jo3", into: s)
            #expect(s.insertGenerated(["尾", "唯", "偉", "我"], ifBuffer: "jo3"))
            #expect(!s.showsCandidateWindow)
            _ = s.handle(.down)
            #expect(s.isSelecting && s.showsCandidateWindow && s.segmentCursor == nil)
            #expect(s.pageStart == 0)
            _ = s.handle(.equals)
            #expect(s.pageStart == CompositionSession.pageSize && s.buffer == "jo3")
            _ = s.handle(.char("-"))
            #expect(s.pageStart == 0)
            let before = s.currentIndex
            _ = s.handle(.char("j"))
            #expect(s.currentIndex == before + 1)
            _ = s.handle(.char("k"))
            #expect(s.currentIndex == before)
            _ = s.handle(.char("j"))
            let picked = s.markedText
            #expect(s.handle(.space) == Response(consumed: true, commit: picked))
            #expect(learned().contains { $0.1 == picked })
        }
        // Tab on jo3: segment popup, l pages, Enter commits at once.
        do {
            let (s, _, dir, _) = try makeSession(vim: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw("jo3", into: s)
            #expect(s.insertGenerated(["尾", "唯", "偉", "我"], ifBuffer: "jo3"))
            _ = s.handle(.tab)
            #expect(s.segmentCursor != nil && s.isSelecting && s.showsCandidateWindow)
            #expect(s.currentCount > CompositionSession.pageSize)
            _ = s.handle(.equals)
            #expect(s.pageStart == CompositionSession.pageSize && s.segmentCursor != nil)
            _ = s.handle(.char("-"))
            #expect(s.pageStart == 0)
            _ = s.handle(.char("j"))
            let picked = s.markedText
            #expect(s.handle(.enter) == Response(consumed: true, commit: picked))
            #expect(s.buffer.isEmpty)
        }
        // ↓ on npm: digit 4 commits npm and learns; ↓ + Enter on npm keeps Red Line B.
        do {
            let (s, _, dir, learned) = try makeSession(vim: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw("npm", into: s)
            #expect(s.insertGenerated(Self.npmBeams, ifBuffer: "npm"))
            _ = s.handle(.down)
            _ = s.handle(.char("j"))  // 1st ↓ opens on #1 (Spec 014 v0.1.3)
            _ = s.handle(.char("j"))
            _ = s.handle(.char("j"))
            #expect(s.markedText == "npm")
            #expect(s.handle(.enter) == Response(consumed: true, commit: "npm"))
            #expect(learned().isEmpty, "Popup Enter on bare ASCII keeps ADR-005 Red Line B")

            typeRaw("npm", into: s)
            #expect(s.insertGenerated(Self.npmBeams, ifBuffer: "npm"))
            _ = s.handle(.down)
            #expect(s.handle(.char("4")) == Response(consumed: true, commit: "npm"))
            #expect(learned().contains { $0 == ("npm", "npm") })
        }
        // Click (select) in a single-segment popup commits at once.
        do {
            let (s, _, dir, _) = try makeSession(vim: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw("jo3", into: s)
            _ = s.insertGenerated(["尾", "唯", "偉", "我"], ifBuffer: "jo3")
            _ = s.handle(.tab)
            #expect(s.select(1) != nil)
            #expect(s.buffer.isEmpty)
        }
    }

    // MARK: - TB16: Vim multi-segment two-layer flow

    @Test("TB16: Vim multi segment: ← Normal, h/l switch with window closed, j/↓/Tab open popup, -/= page, confirm returns to Normal, Enter commits")
    func vimMultiSegmentTwoLayers() throws {
        let (s, _, dir, _) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.sentenceKeys, into: s)
        #expect(s.insertGenerated(Self.sentenceBeams, ifBuffer: s.buffer))
        #expect(s.markedText == "我今天去台北吃麵")

        // ← lands in Normal on the last stop, window closed.
        #expect(s.handle(.left) == Response(consumed: true, commit: nil))
        let last = try #require(s.segmentCursor)
        #expect(s.segmentTexts.count >= 2)
        #expect(!s.isSelecting && !s.showsCandidateWindow)

        // h/l switch segments, window stays closed; l clamps at the last stop.
        _ = s.handle(.char("h"))
        #expect(s.segmentCursor == last - 1 && !s.showsCandidateWindow)
        _ = s.handle(.char("l"))
        _ = s.handle(.char("l"))
        #expect(s.segmentCursor == last && !s.showsCandidateWindow, "Normal l clamps at the last stop")
        #expect(s.buffer == Self.sentenceKeys)

        // Go to segment 0 (我, many homophones) and open the popup with j without changing text.
        for _ in 0 ..< s.segmentTexts.count { _ = s.handle(.char("h")) }
        #expect(s.segmentCursor == 0)
        _ = s.handle(.char("j"))
        #expect(s.isSelecting && s.showsCandidateWindow && s.markedText == "我今天去台北吃麵")
        #expect(s.currentCount > CompositionSession.pageSize)

        // Popup -/= page without changing segmentCursor.
        _ = s.handle(.equals)
        #expect(s.pageStart == CompositionSession.pageSize && s.segmentCursor == 0)
        _ = s.handle(.char("-"))
        #expect(s.pageStart == 0 && s.segmentCursor == 0)

        // Space confirms the highlighted pick and returns to Normal (no commit).
        _ = s.handle(.char("j"))
        let afterJ = s.segmentTexts[0]
        #expect(afterJ != "我")
        #expect(s.handle(.space) == Response(consumed: true, commit: nil))
        #expect(s.segmentCursor == 0 && !s.isSelecting && !s.showsCandidateWindow)
        #expect(s.segmentTexts[0] == afterJ)

        // h/l switch segments again; ↓ opens the popup; digit 1 confirms and returns to Normal.
        _ = s.handle(.char("l"))
        #expect(s.segmentCursor == 1 && !s.showsCandidateWindow)
        _ = s.handle(.down)
        #expect(s.isSelecting && s.showsCandidateWindow && s.segmentCursor == 1)
        let seg1 = s.segmentTexts[1]
        #expect(s.handle(.char("1")) == Response(consumed: true, commit: nil))
        #expect(s.segmentCursor == 1 && !s.isSelecting && !s.showsCandidateWindow)
        #expect(s.segmentTexts[1] == seg1)

        // Tab opens the popup; Enter confirms and returns to Normal.
        _ = s.handle(.tab)
        #expect(s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.enter) == Response(consumed: true, commit: nil))
        #expect(s.segmentCursor == 1 && !s.showsCandidateWindow)

        // Normal digits are swallowed (no visible list); Normal Enter commits the full sentence.
        let shown = s.markedText
        #expect(s.handle(.char("2")) == Response(consumed: true, commit: nil))
        #expect(s.markedText == shown)
        #expect(s.handle(.enter) == Response(consumed: true, commit: shown))
        #expect(s.buffer.isEmpty)
    }

    // MARK: - TB17: Vim multi-segment ↓ whole-sentence popup

    @Test("TB17: Vim ↓ on a multi-segment sentence: -/= page, Enter/Space close the popup into Normal without committing")
    func vimDownOnMultiSegmentGoesToNormal() throws {
        for confirm in [Key.enter, Key.space, Key.char("1")] {
            let (s, _, dir, _) = try makeSession(vim: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            typeRaw(Self.sentenceKeys, into: s)
            #expect(s.insertGenerated(Self.sentenceBeams, ifBuffer: s.buffer))
            _ = s.handle(.down)
            #expect(s.isSelecting && s.showsCandidateWindow && s.segmentCursor == nil)
            let picked = s.markedText
            if s.currentCount > CompositionSession.pageSize {
                _ = s.handle(.equals)
                #expect(s.pageStart == CompositionSession.pageSize)
                _ = s.handle(.char("-"))
            } else {
                _ = s.handle(.equals)
                #expect(s.pageStart == 0 && s.buffer == Self.sentenceKeys, "a one-page list stays put")
            }
            #expect(s.pageStart == 0)
            let index = s.currentIndex
            let expected = confirm == .char("1") ? s.displayCandidates[0] : s.displayCandidates[index]
            #expect(s.handle(confirm) == Response(consumed: true, commit: nil), "\(confirm) must not commit")
            #expect(s.segmentCursor != nil && !s.isSelecting && !s.showsCandidateWindow)
            #expect(s.markedText == expected || s.markedText == picked)
            let shown = s.markedText
            #expect(s.handle(.enter) == Response(consumed: true, commit: shown))
        }
    }

    // MARK: - TB18: Popup Esc, and the non-Vim default stays unchanged

    @Test("TB18: Vim Popup Esc reverts and returns to Normal without clearing; non-Vim keeps h/l typing and the old window rule")
    func vimPopupEscAndNonVimUnchanged() throws {
        let (s, _, dir, _) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.sentenceKeys, into: s)
        #expect(s.insertGenerated(Self.sentenceBeams, ifBuffer: s.buffer))
        _ = s.handle(.tab)
        let cursor = try #require(s.segmentCursor)
        #expect(s.isSelecting && s.showsCandidateWindow)
        let before = s.markedText
        _ = s.handle(.char("j"))
        #expect(s.markedText != before)
        #expect(s.handle(.escape) == Response(consumed: true, commit: nil))
        #expect(s.segmentCursor == cursor && !s.isSelecting && !s.showsCandidateWindow)
        #expect(s.markedText == before && s.buffer == Self.sentenceKeys)
        _ = s.handle(.escape)
        #expect(s.segmentCursor == nil && s.markedText == before)

        // Single segment: Esc reverts and exits the segment cursor, keeping the buffer.
        let (one, _, oneDir, _) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: oneDir) }
        typeRaw("jo3", into: one)
        _ = one.insertGenerated(["尾", "唯", "偉", "我"], ifBuffer: "jo3")
        _ = one.handle(.tab)
        _ = one.handle(.char("j"))
        _ = one.handle(.escape)
        #expect(one.segmentCursor == nil && !one.isSelecting && one.markedText == "尾" && one.buffer == "jo3")

        // Non-Vim default: ← focuses a segment with the window closed (Item #232 PD-08, the same
        // window rule as Vim Normal mode), h types, Esc behaviour is the old one.
        let (n, _, nDir, _) = try makeSession(vim: false)
        defer { try? FileManager.default.removeItem(at: nDir) }
        typeRaw(Self.sentenceKeys, into: n)
        #expect(n.insertGenerated(Self.sentenceBeams, ifBuffer: n.buffer))
        _ = n.handle(.left)
        #expect(n.segmentCursor != nil && !n.isSelecting && !n.showsCandidateWindow)
        _ = n.handle(.tab)
        #expect(n.isSelecting && n.showsCandidateWindow)
        _ = n.handle(.char("h"))
        #expect(n.buffer.hasSuffix("h") && n.segmentCursor == nil, "non-Vim h composes Zhuyin")
    }
}
