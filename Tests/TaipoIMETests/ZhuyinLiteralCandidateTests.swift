import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 052: the literal Zhuyin (注音文) candidate, shared by macOS and iOS through CompositionSession.

private func session(learning: Bool = false, wholeSentence: Bool = false) throws -> CompositionSession {
    let decoder = try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-052-\(UUID().uuidString)/user.json"))
    return CompositionSession(decoder: decoder, isLearningEnabled: { learning }, punctuationStyle: { .defaults },
                              wholeSentenceKey2Text: { wholeSentence }, isSecureInput: { false })
}

private func typed(_ keys: String, _ s: CompositionSession) -> [Candidate] {
    for key in parseKeys(keys) { _ = s.handle(key) }
    return s.candidates
}

private func isBopomofo(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3105...0x312F).contains($0.value) || "ˊˇˋ˙".unicodeScalars.contains($0) }
}

@Suite struct ZhuyinLiteralCandidateTests {
    @Test("ZL1: Dachen keys map to Bopomofo symbols and tone marks; plain spaces are dropped; non-Dachen input is nil")
    func layoutMapping() {
        let cases: [(String, String)] = [
            ("2", "ㄉ"), ("i", "ㄛ"), ("k", "ㄜ"), ("cc", "ㄏㄏ"), ("dd", "ㄎㄎ"), ("11", "ㄅㄅ"),
            ("hpai", "ㄘㄣㄇㄛ"), ("su3cl3", "ㄋㄧˇㄏㄠˇ"), ("xu6", "ㄌㄧˊ"), ("ru4", "ㄐㄧˋ"), ("2k7", "ㄉㄜ˙"),
            ("up ", "ㄧㄣ"), ("ji3 u3", "ㄨㄛˇㄧˇ"), ("-", "ㄦ"), (",./;", "ㄝㄡㄥㄤ"),
        ]
        for (keys, expected) in cases { #expect(Layout.bopomofoLiteral(forKeys: keys) == expected, "\(keys)") }
        for keys in ["", "   ", "Threads", "a!", "hi?", "é"] { #expect(Layout.bopomofoLiteral(forKeys: keys) == nil, "\(keys)") }
    }

    @Test("ZL2: short buffers offer the literal: i→ㄛ, k→ㄜ, 2→ㄉ, cc→ㄏㄏ, dd→ㄎㄎ, 11→ㄅㄅ; never at #1", arguments: [
        ("i", "ㄛ"), ("k", "ㄜ"), ("2", "ㄉ"), ("cc", "ㄏㄏ"), ("dd", "ㄎㄎ"), ("11", "ㄅㄅ"),
    ])
    func shortBuffers(keys: String, literal: String) throws {
        let s = try session()
        let list = typed(keys, s).map(\.text)
        let index = try #require(list.firstIndex(of: literal), "\(keys): \(list)")
        #expect(index > 0, "never #1: \(list)")
        #expect(list.filter { $0 == literal }.count == 1)
        #expect(s.currentDisplayCandidates.prefix(12).contains(literal), "visible in the first 12 (iOS bar)")
        #expect(s.candidates.first { $0.text == literal }?.source == .zhuyin)
    }

    @Test("ZL3: a Chinese composition keeps #1 and offers the literal after the Chinese candidates")
    func chineseComposition() throws {
        let s = try session()
        let list = typed("su3cl3", s)
        #expect(list.first?.text == "你好")
        let index = try #require(list.firstIndex { $0.text == "ㄋㄧˇㄏㄠˇ" })
        #expect(index > 0)
        #expect(list[..<index].allSatisfy { $0.language == .zh }, "after the Chinese candidates: \(list.map(\.text))")
        #expect(index <= CompositionSession.zhuyinLiteralMaxPosition)
    }

    @Test("ZL4: English words longer than 2 keys get no bogus Zhuyin (Threads, meeting, chill)", arguments: ["Threads", "meeting", "chill"])
    func englishSuppressed(keys: String) throws {
        let s = try session()
        let list = typed(keys, s).map(\.text)
        #expect(!list.contains(where: isBopomofo), "\(keys): \(list)")
    }

    @Test("ZL5: choosing the literal commits it but never learns it, so it cannot take #1 later")
    func notLearned() throws {
        let s = try session(learning: true)
        let list = typed("cc", s).map(\.text)
        let index = try #require(list.firstIndex(of: "ㄏㄏ"))
        #expect(s.select(index) == "ㄏㄏ")
        let again = typed("cc", s).map(\.text)
        #expect(again.first != "ㄏㄏ", "\(again)")
    }

    @Test("ZL6: the literal survives a Key2Text result without taking #1 and stays out of the segment panel's sentence alternatives")
    func generatedPath() throws {
        let s = try session(wholeSentence: true)
        _ = typed("su3cl3", s)
        #expect(s.insertGenerated(["你好"], ifBuffer: s.buffer) || s.candidates.first?.text == "你好")
        #expect(s.candidates.first?.text == "你好")
        #expect(s.candidates.contains { $0.text == "ㄋㄧˇㄏㄠˇ" })
        let snapshot = try #require(s.segmentEditSnapshot())
        #expect(!snapshot.sentenceAlternatives.contains(where: isBopomofo), "\(snapshot.sentenceAlternatives)")
    }
}

@Suite struct ZhuyinLiteralPromoteTests {
    @Test("ZL8: promote refuses the literal and never duplicates it; single-syllable keys (ru4, ji3, xu6) keep it")
    func promote() throws {
        let s = try session()
        let list = typed("su3", s)
        let literal = try #require(list.firstIndex { $0.source == .zhuyin })
        #expect(!s.promote(literal, ifBuffer: s.buffer))
        #expect(s.candidates.map(\.text) == list.map(\.text))
        let other = literal == 1 ? 2 : 1
        #expect(s.promote(other, ifBuffer: s.buffer))
        #expect(s.candidates.filter { $0.source == .zhuyin }.count == 1)
        #expect(s.candidates.first?.source != .zhuyin)
        for (keys, text) in [("ru4", "ㄐㄧˋ"), ("ji3", "ㄨㄛˇ"), ("xu6", "ㄌㄧˊ")] {
            #expect(typed(keys, try session()).contains { $0.text == text }, "\(keys)")
        }
    }
}
