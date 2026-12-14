import Foundation
import Testing
@testable import TaipoCore

@Suite struct PureDigitAndHomophoneTests {
    @Test("Pure-digit table has exactly 35 toned Zhuyin syllables and protects unpartitionable numbers/phones without false triggers")
    func pureDigitVerbatimGuard() {
        #expect(PureDigitVerbatimGuard.pureDigitZhuyinSyllables.count == 35)

        let mustProtect = [
            "0912345678",
            "0911222333",
            "0988712903",
            "0919842310",
            "0987654321",
            "0912-345-678",
            "02-2345-6789",
            "2026",
            "482910",
        ]
        for input in mustProtect {
            #expect(PureDigitVerbatimGuard.isProtected(input), "expected protected pure-digit input: \(input)")
        }

        let mustNotProtect = [
            "",
            "184184",   // 爸爸
            "28604",    // 答案
            "284",      // 大
            "184",      // 爸
            "56",       // 直
            "54",       // 至
            "g4",       // 是
            "u4",       // 意
            "ji3",      // 我
            "2",        // ㄉ (single Zhuyin key)
            "11",       // ㄅㄅ
            "18",       // ㄅㄚ (unfinished syllable)
            "-4",       // 二
            "-3",       // 耳
            "-6",       // 兒
            "284-4",    // 大二
            "193-4",    // 百二
            "56-6",     // 姪兒
            "184-4184", // 爸二爸
            "-",
            "284-",
        ]
        for input in mustNotProtect {
            #expect(!PureDigitVerbatimGuard.isProtected(input), "must NOT protect valid Zhuyin/partial input: \(input)")
        }
    }

    @Test("Decoder emits verbatim literal for protected pure-digit buffers (including 482910) and preserves pure-digit Zhuyin Chinese")
    func decoderPureDigitGuardAndAntiRegression() throws {
        let decoder = try makeDecoder()
        for protected in ["0912345678", "0911222333", "0912-345-678", "02-2345-6789", "2026", "482910"] {
            let result = decoder.decode(protected, previousLanguage: .zh)
            #expect(result.candidates.map(\.text) == [protected], "\(protected): \(result.candidates.map(\.text))")
            #expect(result.candidates.first?.source == .literal)
            #expect(!result.fuzzyEnabled)
        }

        #expect(decoder.decode("184184", previousLanguage: nil).candidates.first?.text == "爸爸")
        #expect(decoder.decode("28604", previousLanguage: nil).candidates.first?.text == "答案")
        #expect(decoder.decode("284", previousLanguage: nil).candidates.first?.text == "大")
        #expect(decoder.decode("56", previousLanguage: nil).candidates.first?.text == "直")
    }

    @Test("Decoder unlocks all 45 exact single-syllable homophones for jo3 (incl. 煒) ahead of fuzzy candidates while preserving tie-breaking")
    func exactSingleSyllableHomophonesUnlocked() throws {
        let decoder = try makeDecoder()
        let jo3 = decoder.decode("jo3", previousLanguage: nil).candidates
        let texts = jo3.map(\.text)

        // Top 10 exact homophones remain completely unchanged in order.
        #expect(Array(texts.prefix(10)) == ["委", "唯", "尾", "偉", "萎", "緯", "瑋", "鮪", "葦", "娓"])

        // 煒 is the 13th exact homophone (index 12) and appears ahead of fuzzy candidates like 我/會.
        let weiIndex = try #require(texts.firstIndex(of: "煒"), "jo3 must include 煒: \(texts)")
        #expect(weiIndex == 12)
        let woIndex = try #require(texts.firstIndex(of: "我"), "jo3 fuzzy 我 must still be present: \(texts)")
        #expect(weiIndex < woIndex, "exact homophones must precede fuzzy candidates (Option 2-A)")

        // All 45 exact entries are present before fuzzy candidates, and literal jo3 stays last.
        let exactCount = jo3.prefix { $0.language == .zh && $0.edits.isEmpty && $0.source != .literal }.count
        #expect(exactCount == 45)
        #expect(jo3.last?.text == "jo3")
        #expect(jo3.last?.source == .literal)

        // English tie-breaking on `up ` is preserved while still unlocking all 31 exact Chinese homophones.
        let upEn = decoder.decode("up ", previousLanguage: .en).candidates
        #expect(upEn.first?.text == "up")
        #expect(upEn.first?.language == .en)
        let upExactZhCount = upEn.filter { $0.language == .zh && $0.edits.isEmpty && $0.source != .literal }.count
        #expect(upExactZhCount == 31)
    }

    @Test("Rule engine preserves 3–4 key pure-ASCII strings with no exact dictionary match instead of mangling via non-transpose 1-edit fuzzy matches")
    func shortPureASCIIFallbackNotMangled() throws {
        let decoder = try makeDecoder()
        for token in ["rex", "env", "npm", "zsh", "jwt", "pnpm", "foo"] {
            let candidates = decoder.decode(token, previousLanguage: nil).candidates
            #expect(candidates.first?.text == token, "\(token) must stay #1, got \(candidates.prefix(4).map(\.text))")
            #expect(candidates.first?.source == .literal)
        }

        // Positive controls: transposition (`teh` -> `the`), exact dictionary words (`form`), and `helo` top-3 (`hello`) remain intact.
        let teh = decoder.decode("teh", previousLanguage: nil).candidates
        #expect(teh.first?.text == "the")
        #expect(teh.last?.text == "teh")
        #expect(decoder.decode("form", previousLanguage: nil).candidates.first?.text == "form")
        #expect(decoder.decode("helo", previousLanguage: nil).candidates.prefix(3).map(\.text).contains("hello"))
    }
}
