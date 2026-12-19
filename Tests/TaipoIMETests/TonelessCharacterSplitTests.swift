import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 056 Behavior 12 (Owner macOS report 2026-12-16): a toneless or partly toned Chinese word
// (`urul4` shown as 以教) splits into single-character stops, so `↓` then `←` lands on 以.

private func makeSession() throws -> (CompositionSession, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("taipo-056s-\(UUID().uuidString)")
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("user.json"))
    let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                     wholeSentenceKey2Text: { true }, isSecureInput: { false },
                                     preferMacPhysicalKeyboardPriors: { true })
    return (session, dir)
}

@Suite struct TonelessCharacterSplitTests {
    @Test("CC11: ↓ then ← on a toneless/partly toned Key2Text word lands on its first character, each on its own reading's keys", arguments: [
        ("urul4", "以教", ["以", "教"], ["u", "rul4"]),
        ("1urul", "比較", ["比", "較"], ["1u", "rul"]),
        ("urul4ru.4", "以教舊", ["以", "教", "舊"], ["u", "rul4", "ru.4"]),
    ])
    func downLeftSplits(keys: String, shown: String, characters: [String], spans: [String]) throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ch in keys { _ = s.handle(.char(ch)) }
        #expect(s.insertGenerated([shown], ifBuffer: keys))
        #expect(s.markedText == shown)
        _ = s.handle(.down)
        _ = s.handle(.left)
        #expect(s.segmentTexts == characters, "\(keys): \(s.segmentTexts)")
        #expect(s.segmentKeys == spans, "\(keys): \(s.segmentKeys)")
        #expect(s.markedText == shown && s.buffer == keys, "nothing committed or changed")
        let last = characters.count - 2
        #expect(s.segmentCursor == last, "← lands on the character before the last one")
        // Each stop owns its own key span, so its candidates are that character's homophones.
        while s.segmentCursor ?? 0 > 0 { _ = s.handle(.left) }
        #expect(s.segmentCursor == 0)
        #expect(s.currentCandidates.first?.text == characters[0])
        #expect(s.segmentRanges.count == characters.count)
        // 教 sits on `rul4`/`rul`: its stop lists 教's homophones, not 要's (`ul4`).
        _ = s.handle(.right)
        #expect(s.segmentCursor == 1)
        let second = s.currentCandidates.map(\.text)
        // Misaligned `ul4` led with 要、樂、藥. Now 教's homophones (`rul` keys) come first; the
        // decoder's later dropped-key guesses (要 for `rul4`) may follow, never on the first page.
        #expect(second.first == characters[1])
        let firstPage = Set(second.prefix(CompositionSession.pageSize))
        #expect(["覺", "較", "校"].allSatisfy(firstPage.contains), "\(keys): \(second)")
        #expect(firstPage.isDisjoint(with: ["要", "藥", "樂"]), "\(keys): \(second)")
        if spans[1] == "rul4" {
            let lexicon = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: dir.appendingPathComponent("probe.json"))
            let rulHomophones = Set(lexicon.exactChineseEntries(forKeys: "rul4", limit: .max).map(\.text))
            #expect(rulHomophones.count == 21)
            #expect(Set(second.prefix(rulHomophones.count)) == rulHomophones, "\(keys): \(second)")
        }
    }

    @Test("CC11: Tab on 以教 (`urul4`) gives each character its reading's keys, so the segment panel lists 教's homophones")
    func tabSpans() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ch in "urul4" { _ = s.handle(.char(ch)) }
        #expect(s.insertGenerated(["以教"], ifBuffer: "urul4"))
        let snapshot = try #require(s.segmentEditSnapshot())
        #expect(snapshot.pieces.map(\.keys) == ["u", "rul4"], "\(snapshot.pieces.map(\.keys))")
        #expect(s.markedText == "以教")
    }
}

@Suite struct TonelessCharacterSplitGuardTests {
    @Test("CC11: a toned sentence whose model output corrected one character (您 on su3) keeps word segments on Tab")
    func tonedCorrectionStaysWordLevel() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ch in "ji3ul4su3cl3" { _ = s.handle(.char(ch)) }
        #expect(s.insertGenerated(["我要您好"], ifBuffer: "ji3ul4su3cl3"))
        _ = s.handle(.tab)
        #expect(s.segmentTexts == ["我要", "您好"], "\(s.segmentTexts)")
        #expect(s.segmentKeys == ["ji3ul4", "su3cl3"])
        #expect(s.markedText == "我要您好")
    }

    // The reading guard also keeps 先跑生育安裝 (`vu0 ql3npm 0 5j; `) from splitting 生育 into `np`|`m`;
    // V0p1p2VimPopupTests TB14 checks that its npm segment still offers npm.
    @Test("CC11: keys that are not the characters' readings (npm → 生育) keep the word whole on Tab")
    func letterOnlyKeysStayWhole() throws {
        let (s, dir) = try makeSession()
        defer { try? FileManager.default.removeItem(at: dir) }
        for ch in "npm" { _ = s.handle(.char(ch)) }
        #expect(s.insertGenerated(["生育", "身宇", "身語", "身于"], ifBuffer: "npm"))
        _ = s.handle(.tab)
        #expect(s.segmentTexts == ["生育"])
    }
}
