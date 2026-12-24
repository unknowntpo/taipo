import Foundation
import Testing
import TaipoCore
@testable import TaipoIME
import TaipoKey2Text

private let syllables = Result { try Lexicon.bundled().singleCharacterSyllables() }

private func oneHot(_ keys: String) -> [Key2TextSoftKey] { keys.map { .oneHot($0) } }

private func ranker(_ neighbours: [Character: Set<Character>] = NearReadingRanker.keyboardNeighbours) throws -> NearReadingRanker {
    NearReadingRanker(syllables: try syllables.get(), neighbours: neighbours)
}

/// A sentence that says nothing: only the touch counts.
private func flat(_: Character) -> Double? { -8 }

/// Cases measured with the real model: the soft keys of one character, the model's next-character log
/// probabilities, and the first five readings of the Python reference.
private struct ReferenceCases: Decodable {
    struct Case: Decodable {
        let text: String, shown: String, want: String, span: String
        let rows: [[String]], probabilities: [[Float]]
        let next: [String: Double]
        let top: [String], direct: [String]
        var soft: [Key2TextSoftKey] {
            zip(rows, probabilities).map { Key2TextSoftKey(keys: $0.map { $0.first! }, probabilities: $1, fallbackKey: $0[0].first!) }
        }
    }
    let neighbours: [String: String]
    let cases: [Case]

    static func load() throws -> ReferenceCases {
        let url = try #require(Bundle.module.url(forResource: "near-readings", withExtension: "json", subdirectory: "Cases"))
        return try JSONDecoder().decode(ReferenceCases.self, from: Data(contentsOf: url))
    }
}

@Suite struct NearReadingsTests {
    @Test("NR1: the table has the 1,344 syllables that were measured")
    func syllableTableHasTheMeasuredSyllables() throws {
        let table = try syllables.get()
        #expect(table.count == 1_344)
        let ban = try #require(table.first { $0.keys == "10 " })
        #expect(ban.characters.contains("班"))
        #expect(Set(table.map(\.keys)).count == table.count)
    }

    @Test("NR1: the first five readings are those of the Python reference")
    func rankingMatchesThePythonReference() throws {
        let reference = try ReferenceCases.load()
        let near = Dictionary(uniqueKeysWithValues: reference.neighbours.map { ($0.key.first!, Set($0.value)) })
        let ranker = try ranker(near)
        #expect(reference.cases.count >= 20)
        for item in reference.cases {
            let got = ranker.readings(typed: item.soft, shown: item.shown) { item.next[String($0)] }
            #expect(got.map(\.keys) == item.top, "\(item.text): \(item.span)")
        }
    }

    @Test("NR1 NR4: the model ranks the 60 readings the touch explains best; it cannot bring back the 61st")
    func onlySixtyReadingsReachTheModel() throws {
        // Same touch score for all; the frequency orders them: 一 + 0 is the first, 一 + 60 the last.
        func character(_ i: Int) -> Character { Character(Unicode.Scalar(0x4E00 + UInt32(i))!) }
        let finals = Array("bjm,k.l/;p-"), initials = Array("qaz2wsx")
        let syllables = (0 ..< 61).map { i in
            LexiconSyllable(keys: "\(initials[i / 11])\(finals[i % 11]) ", characters: [character(i)], logWeight: -Double(i))
        }
        let ranker = NearReadingRanker(syllables: syllables, neighbours: [:])
        for (favourite, isOffered) in [(59, true), (60, false)] {
            let choices = ranker.choices(typed: oneHot("888"), keys: "888", shown: "8") { $0 == character(favourite) ? -0.1 : -20 }
            #expect((choices.readings.first?.characters == [character(favourite)]) == isOffered, "\(favourite + 1)")
            #expect((choices.characters.dropFirst().first?.text == String(character(favourite))) == isOffered, "\(favourite + 1)")
            #expect(choices.characters.contains { $0.text == String(character(favourite)) } == isOffered)
        }
    }

    @Test("NR4: the shown text comes first, then the characters in the order of the Python reference, none twice")
    func charactersMatchThePythonReference() throws {
        let reference = try ReferenceCases.load()
        let ranker = try ranker(Dictionary(uniqueKeysWithValues: reference.neighbours.map { ($0.key.first!, Set($0.value)) }))
        for item in reference.cases {
            let got = ranker.choices(typed: item.soft, keys: item.span, shown: item.shown, others: [item.shown, item.direct[0], "原"]) { item.next[String($0)] }
            #expect(got.readings.map(\.keys) == item.top)
            #expect(got.characters.first == NearCharacter(text: item.shown, keys: nil))
            #expect(got.characters.dropFirst().prefix(item.direct.count).map(\.text) == item.direct, "\(item.text): \(item.span)")
            #expect(got.characters.contains { $0.text == "原" })
            #expect(Set(got.characters.map(\.text)).count == got.characters.count)
        }
    }

    @Test("NR4: the characters of a reading follow the model, or their frequency without it; all bring the reading's keys")
    func charactersOfAReading() throws {
        let ranker = try ranker()
        let ban = try #require(ranker.readings(typed: oneHot("01 "), shown: "01", nextLogProbability: flat).first)
        let byModel = NearReadingRanker.characters(of: ban) { $0 == "斑" ? -0.1 : -9 }
        #expect(byModel.first == NearCharacter(text: "斑", keys: "10 "))
        #expect(byModel.count == ban.characters.count && byModel.allSatisfy { $0.keys == "10 " })
        #expect(NearReadingRanker.characters(of: ban, next: nil).map(\.text) == ban.characters.map(String.init))
    }

    @Test("NR1: ㄎㄜˇ typed as ㄋㄜˇ offers ㄎㄜˇ")
    func slippedKeyOffersTheReadingNextToIt() throws {
        // ㄎㄜˇ with ㄎ slipped to ㄋ.
        let typed = [Key2TextSoftKey(keys: ["s", "d"], probabilities: [0.6, 0.4], fallbackKey: "s")] + oneHot("k3")
        let got = try ranker().readings(typed: typed, shown: "惹") { $0 == "可" ? -0.5 : -12 }
        #expect(got.first?.keys == "dk3")
        #expect(got.first?.zhuyin == "ㄎㄜˇ")
    }

    @Test("NR1: two keys in the wrong order offer the reading in order")
    func swappedKeysOfferTheReadingInOrder() throws {
        let got = try ranker().readings(typed: oneHot("01 "), shown: "01", nextLogProbability: flat)
        #expect(got.first?.keys == "10 ")
    }

    @Test("NR1: a missing tone offers the tones")
    func missingToneOffersTheTones() throws {
        let got = try ranker().readings(typed: oneHot("10"), shown: "10", nextLogProbability: flat)
        // ㄅㄢ has three tones in the lexicon.
        #expect(Set(got.prefix(3).map(\.keys)) == ["10 ", "103", "104"])
    }

    @Test("NR1: the sentence orders readings the touch cannot tell apart")
    func sentenceOrdersReadingsTheTouchCannotTellApart() throws {
        let ranker = try ranker()
        let ban = ranker.readings(typed: oneHot("92 "), shown: "92", limit: 60) { $0 == "班" ? -0.5 : -15 }
        #expect(ban.first?.keys == "10 ")
        let other = ranker.readings(typed: oneHot("92 "), shown: "92", limit: 60) { $0 == "班" ? -15 : -8 }
        #expect(other.first?.keys != "10 ")
    }

    @Test("NR1: the readings of the shown character are left out")
    func readingsOfTheShownCharacterAreLeftOut() throws {
        let got = try ranker().readings(typed: oneHot("10 "), shown: "班", limit: 60, nextLogProbability: flat)
        #expect(!got.isEmpty && got.allSatisfy { !$0.characters.contains("班") })
    }

    @Test("NR1: nothing typed offers nothing")
    func nothingTypedOffersNothing() throws {
        #expect(try ranker().readings(typed: [], shown: "92", nextLogProbability: flat).isEmpty)
        #expect(try ranker().readings(typed: oneHot("92 "), shown: "92", limit: 0, nextLogProbability: flat).isEmpty)
    }

    @Test("NR5: the key swap replaces only the keys of the character")
    func keySwapReplacesOnlyTheKeysOfTheCharacter() throws {
        let keys = "vu8492 56ru, "
        var soft = oneHot(keys)
        soft[0] = Key2TextSoftKey(keys: ["v", "c"], probabilities: [0.7, 0.3], fallbackKey: "v")
        soft[7] = Key2TextSoftKey(keys: ["5", "4"], probabilities: [0.8, 0.2], fallbackKey: "5")
        let swap = try #require(NearReadingKeySwap(keys: keys, softKeys: soft, range: 4 ..< 7, reading: "10 "))
        #expect(swap.keys == "vu8410 56ru, ")
        #expect(swap.softKeys == Array(soft[..<4]) + oneHot("10 ") + Array(soft[7...]))
        #expect(swap.range == 4 ..< 7)
        #expect(swap.shift == 0)
    }

    @Test("NR5: the key swap shifts the keys after it")
    func keySwapShiftsTheKeysAfterIt() throws {
        let swap = try #require(NearReadingKeySwap(keys: "vu8492 56", softKeys: nil, range: 4 ..< 7, reading: "1u04"))
        #expect(swap.keys == "vu841u0456")
        #expect(swap.softKeys.map(\.primaryKey) == Array(swap.keys))
        #expect(swap.range == 4 ..< 8)
        #expect(swap.shift == 1)
    }

    @Test("NR5: the key swap refuses a range outside the keys")
    func keySwapRefusesARangeOutsideTheKeys() {
        #expect(NearReadingKeySwap(keys: "92 ", softKeys: nil, range: 1 ..< 4, reading: "10 ") == nil)
        #expect(NearReadingKeySwap(keys: "92 ", softKeys: nil, range: 1 ..< 1, reading: "10 ") == nil)
        #expect(NearReadingKeySwap(keys: "92 ", softKeys: nil, range: 0 ..< 3, reading: "") == nil)
    }
}
