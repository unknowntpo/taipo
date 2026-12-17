import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

/// TB23 (macOS v0.1.3, Option A): with the candidate list open (`↓`, `↑` or `Tab`), `←`/`→` walk
/// single characters and keep the list open. A word is split into single-syllable stops only on
/// this path, so each character shows every exact homophone next to the 2–4-character phrases.
/// `Tab` and the closed-list `←` keep word segments (TB21).
@Suite struct V0p1p3CharacterWalkTests {
    private func makeSession(vim: Bool = false, macProfile: Bool = true) throws
        -> (session: CompositionSession, decoder: Decoder, dir: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taipo-v0p1p3-walk-\(UUID().uuidString)")
        let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
        let session = CompositionSession(
            decoder: decoder,
            isLearningEnabled: { true },
            punctuationStyle: { .defaults },
            wholeSentenceKey2Text: { true },
            isSecureInput: { false },
            vimEditNavigation: { vim },
            preferMacPhysicalKeyboardPriors: { macProfile }
        )
        return (session, decoder, dir)
    }

    private func typeRaw(_ text: String, into session: CompositionSession) {
        for ch in text {
            _ = ch == " " ? session.handle(.space) : session.handle(.char(ch))
        }
    }

    private static let keys = "ji32k7"
    private static let beams = ["我的", "我得", "我的菜的"]
    private static let consumed = Response(consumed: true, commit: nil)

    private func homophones(_ keys: String, _ decoder: Decoder) -> [String] {
        decoder.exactChineseEntries(forKeys: keys, limit: .max).map(\.text)
    }

    /// Checks the open list on the current character: every exact homophone, including the rarest.
    private func expectAllHomophones(_ keys: String, in s: CompositionSession, _ decoder: Decoder) {
        let list = s.currentCandidates.map(\.text)
        let all = homophones(keys, decoder)
        #expect(all.count >= 2, "\(keys): \(all)")
        let missing = all.filter { !list.contains($0) }
        #expect(missing.isEmpty, "\(keys) missing \(missing) from \(list)")
        if let rarest = all.last { #expect(list.contains(rarest)) }
    }

    @Test("TB23: 我的 + ↓ + ← lands on 我 with every exact ji3 homophone and → moves to 的", arguments: [false, true])
    func downThenLeftLandsOnFirstCharacter(vim: Bool) throws {
        let (s, decoder, dir) = try makeSession(vim: vim)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.down)
        #expect(s.isSelecting && s.segmentCursor == nil)
        // Spec 014 (v0.1.3): the first `↓` opens the list on #1 and changes nothing, like `Tab`.
        let shown = s.markedText
        #expect(shown == "我的" && s.selectedIndex == 0, "\(shown)")
        let second = "的"

        #expect(s.handle(.left) == Self.consumed)
        #expect(s.segmentTexts == ["我", second], "\(s.segmentTexts)")
        #expect(s.segmentCursor == 0 && s.isSelecting && s.showsCandidateWindow)
        #expect(s.markedText == shown && s.buffer == Self.keys)
        #expect(s.currentCandidates.first?.text == "我")
        expectAllHomophones("ji3", in: s, decoder)

        #expect(s.handle(.right) == Self.consumed)
        #expect(s.segmentCursor == 1 && s.isSelecting && s.showsCandidateWindow)
        #expect(s.currentCandidates.first?.text == second)
        expectAllHomophones("2k7", in: s, decoder)

        // Clamped at both ends; the list stays open.
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.segmentCursor == 1 && s.isSelecting)
        _ = s.handle(.left)
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.segmentCursor == 0 && s.isSelecting && s.markedText == shown)

        if vim {
            // Vim: Esc closes the popup into Normal mode on the same character.
            _ = s.handle(.escape)
            #expect(s.segmentCursor == 0 && !s.isSelecting && s.markedText == shown)
        } else {
            // Esc returns to the sentence; the next Esc clears it.
            _ = s.handle(.escape)
            #expect(s.segmentCursor == nil && !s.isSelecting && s.markedText == shown)
            _ = s.handle(.escape)
            #expect(s.buffer.isEmpty)
        }
    }

    @Test("TB23: on a character the open list also offers 2–4-character phrases that start there (公 → 公元)")
    func characterListOffersPhrases() throws {
        let (s, decoder, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw("w8 y94ej/ m06n041j4", into: s)
        _ = s.handle(.tab)
        while let c = s.segmentCursor, c > 0, s.segmentTexts[c] != "公" { _ = s.handle(.left) }
        #expect(s.segmentCursor.map { s.segmentTexts[$0] } == "公", "\(s.segmentTexts)")
        #expect(s.isSelecting)
        let list = s.currentCandidates.map(\.text)
        #expect(list.first == "公")
        #expect(list.contains("公元"), "\(list)")
        expectAllHomophones("ej/ ", in: s, decoder)
    }

    @Test("TB23: 我的 + Tab keeps one word segment (TB21); ← splits it into 我/的 and ←/→ walk with the list open")
    func tabThenArrowsWalkCharacters() throws {
        let (s, decoder, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.tab)
        #expect(s.segmentTexts == ["我的"] && s.segmentCursor == 0 && s.isSelecting)

        #expect(s.handle(.left) == Self.consumed)
        #expect(s.segmentTexts == ["我", "的"], "\(s.segmentTexts)")
        #expect(s.segmentCursor == 0 && s.isSelecting && s.markedText == "我的")
        expectAllHomophones("ji3", in: s, decoder)
        #expect(s.handle(.right) == Self.consumed)
        #expect(s.segmentCursor == 1 && s.isSelecting)
        expectAllHomophones("2k7", in: s, decoder)
        #expect(s.handle(.left) == Self.consumed)
        #expect(s.segmentCursor == 0 && s.isSelecting && s.markedText == "我的")

        // → from the word segment lands on its last character.
        let (t, _, tdir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: tdir) }
        typeRaw(Self.keys, into: t)
        #expect(t.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = t.handle(.tab)
        #expect(t.handle(.right) == Self.consumed)
        #expect(t.segmentTexts == ["我", "的"] && t.segmentCursor == 1 && t.isSelecting)
    }

    @Test("TB23: Vim 我的 + Tab + h lands on 我; l moves to 的; the popup stays open (h/l == ←/→)")
    func vimTabThenHLWalkCharacters() throws {
        let (s, decoder, dir) = try makeSession(vim: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.tab)
        #expect(s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.char("h")) == Self.consumed)
        #expect(s.segmentTexts == ["我", "的"] && s.segmentCursor == 0 && s.isSelecting && s.showsCandidateWindow)
        expectAllHomophones("ji3", in: s, decoder)
        #expect(s.handle(.char("l")) == Self.consumed)
        #expect(s.segmentCursor == 1 && s.isSelecting && s.showsCandidateWindow)
        #expect(s.handle(.char("h")) == Self.consumed)
        #expect(s.segmentCursor == 0 && s.isSelecting && s.markedText == "我的" && s.buffer == Self.keys)
    }

    @Test("TB24: single segment 5.3: ↓ and Tab both list 5.3 at #2 (same source); Tab + 5.3 + Enter sends 5.3", arguments: [false, true])
    func singleSegmentTabSharesDownSource(macProfile: Bool) throws {
        let beams = ["5.3", "走", "5/3", "肘"]
        let (d, _, ddir) = try makeSession(macProfile: macProfile)
        defer { try? FileManager.default.removeItem(at: ddir) }
        typeRaw("5.3", into: d)
        #expect(d.insertGenerated(beams, ifBuffer: "5.3"))
        _ = d.handle(.down)
        let down = d.currentCandidates.filter { $0.source != .zhuyin }.map(\.text)
        #expect(down.contains("5.3"), "↓: \(down)")

        let (t, _, tdir) = try makeSession(macProfile: macProfile)
        defer { try? FileManager.default.removeItem(at: tdir) }
        typeRaw("5.3", into: t)
        #expect(t.insertGenerated(beams, ifBuffer: "5.3"))
        _ = t.handle(.tab)
        #expect(t.segmentCursor == 0 && t.isSelecting)
        let tab = t.currentCandidates.map(\.text)
        #expect(tab.contains("5.3"), "Tab: \(tab)")
        #expect(Array(tab.prefix(8)) == Array(down.prefix(8)), "Tab \(tab) vs ↓ \(down)")
        if macProfile { #expect(down.firstIndex(of: "5.3") == 1 && tab.firstIndex(of: "5.3") == 1) }
        let index = try #require(tab.firstIndex(of: "5.3"))
        #expect(t.handle(.char(Character(String(index + 1)))) == Self.consumed || t.buffer.isEmpty)
        if !t.buffer.isEmpty { #expect(t.handle(.enter).commit == "5.3") }
    }

    @Test("TB23 / Item #232 PD-08: on a model sentence the closed-list ← focuses the last character with the list closed; a rule-engine reading keeps word segments")
    func closedListLeftKeepsWords() throws {
        let (s, _, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.left)
        #expect(s.segmentTexts == ["我", "的"] && s.segmentCursor == 1 && !s.isSelecting && !s.showsCandidateWindow)

        // Without a model reply (rule engine only) the word stays one segment (Spec 036, TB21).
        let (r, _, rDir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: rDir) }
        typeRaw(Self.keys, into: r)
        _ = r.handle(.left)
        #expect(r.segmentTexts == ["我的"] && r.segmentCursor == 0 && !r.isSelecting && !r.showsCandidateWindow)
    }

    @Test("TB23: -/=/PageUp/PageDown page the open list (Vim: h/l); - during plain typing stays a key (ㄦ)", arguments: [false, true])
    func pagingKeysOnlyWithListOpen(vim: Bool) throws {
        let (s, _, dir) = try makeSession(vim: vim)
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.down)
        _ = s.handle(.left)
        #expect(s.segmentCursor == 0 && s.currentCount > CompositionSession.pageSize * 2)
        #expect(s.pageStart == 0)
        #expect(s.handle(.equals) == Self.consumed)
        #expect(s.pageStart == CompositionSession.pageSize && s.isSelecting && s.segmentCursor == 0)
        #expect(s.handle(.char("-")) == Self.consumed)
        #expect(s.pageStart == 0 && s.isSelecting)
        #expect(s.handle(.pageDown) == Self.consumed)
        #expect(s.pageStart == CompositionSession.pageSize)
        #expect(s.handle(.pageUp) == Self.consumed)
        #expect(s.pageStart == 0)
        if vim {
            // Vim: h/l in the popup walk characters like ←/→ (no paging).
            _ = s.handle(.char("l"))
            #expect(s.segmentCursor == 1 && s.isSelecting && s.showsCandidateWindow)
            _ = s.handle(.char("h"))
            #expect(s.segmentCursor == 0 && s.isSelecting && s.showsCandidateWindow)
        }
        #expect(s.buffer == Self.keys, "paging never adds a key: \(s.buffer)")

        // Plain typing: `-` is the ㄦ key and goes into the buffer.
        let (t, _, tdir) = try makeSession(vim: vim)
        defer { try? FileManager.default.removeItem(at: tdir) }
        typeRaw("ji3", into: t)
        #expect(!t.isSelecting)
        #expect(t.handle(.char("-")) == Self.consumed)
        #expect(t.buffer == "ji3-" && !t.isSelecting)
        let (u, _, udir) = try makeSession(vim: vim)
        defer { try? FileManager.default.removeItem(at: udir) }
        #expect(u.handle(.char("-")) == Self.consumed)
        #expect(u.buffer == "-")
    }

    @Test("TB23: choosing 握 on 我 replaces only 我 and keeps 的; Enter sends 握的")
    func homophoneOnFirstCharacterKeepsSecond() throws {
        let (s, _, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        typeRaw(Self.keys, into: s)
        #expect(s.insertGenerated(Self.beams, ifBuffer: Self.keys))
        _ = s.handle(.tab)
        _ = s.handle(.left)
        #expect(s.segmentCursor == 0)
        let index = try #require(s.currentCandidates.firstIndex { $0.text == "握" })
        while s.pageStart + CompositionSession.pageSize <= index { _ = s.handle(.equals) }
        let digit = index - s.pageStart + 1
        #expect(s.handle(.char(Character(String(digit)))) == Self.consumed)
        #expect(s.markedText == "握的", "\(s.markedText)")
        #expect(s.segmentTexts == ["握", "的"], "\(s.segmentTexts)")
        #expect(s.segmentCursor == 0)
        #expect(s.handle(.enter).commit == "握的")
    }
}
