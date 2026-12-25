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

    @Test("NR4: non-Chinese grains match the Python reference; single Chinese characters put leading N homophones before leading M slipped keys and rare homophones last, none twice")
    func charactersMatchThePythonReference() throws {
        let reference = try ReferenceCases.load()
        let table = try syllables.get()
        let ranker = try ranker(Dictionary(uniqueKeysWithValues: reference.neighbours.map { ($0.key.first!, Set($0.value)) }))
        var nonChineseCount = 0
        var chineseCount = 0
        for item in reference.cases {
            let got = ranker.choices(typed: item.soft, keys: item.span, shown: item.shown, others: [item.shown, item.direct[0], "原"]) { item.next[String($0)] }
            #expect(got.readings.map(\.keys) == item.top)
            #expect(got.characters.first == NearCharacter(text: item.shown, keys: nil))
            #expect(got.characters.contains { $0.text == "原" })
            #expect(Set(got.characters.map(\.text)).count == got.characters.count)
            if let current = ranker.shownReading(of: InlineDraftGrain(text: item.shown, separatorAfter: "", keys: item.span, lookupKeys: item.span,
                                                                      language: .zh, isPunctuation: false, isEditable: true, isEdited: false,
                                                                      isChosen: false, beamAlternatives: [], pieceIndex: 0, characterOffset: 0,
                                                                      keyRange: 0 ..< item.span.utf8.count)) {
                chineseCount += 1
                let core = SegmentCorrectionModel.toneless(current.keys)
                let sameToneFrequent = Set(table.first { $0.keys == current.keys }.map { Array($0.characters.prefix($0.frequentCount)) } ?? [])
                let crossToneFrequent = Set(table.filter { $0.keys != current.keys && SegmentCorrectionModel.toneless($0.keys) == core }
                    .flatMap { Array($0.characters.prefix($0.frequentCount)) })
                    .subtracting(sameToneFrequent)
                let shownChar = item.shown.first!
                let expectedSame = sameToneFrequent.subtracting([shownChar])
                let expectedCross = crossToneFrequent.subtracting([shownChar])
                let allFrequentHomophones = expectedSame.union(expectedCross)
                let afterShown = Array(got.characters.dropFirst().map(\.text))
                let leadingCount = min(NearReadingRanker.leadingHomophoneLimit, allFrequentHomophones.count)
                #expect(afterShown.prefix(leadingCount).allSatisfy { allFrequentHomophones.contains($0.first!) }, "\(item.text): leading homophones")
            } else {
                nonChineseCount += 1
                #expect(got.characters.dropFirst().prefix(item.direct.count).map(\.text) == item.direct, "\(item.text): \(item.span)")
            }
        }
        #expect(nonChineseCount > 0 && chineseCount > 0)
    }

    @Test("NR4: 回 and 今 put leading N homophones (unified by model score) before leading M slipped characters and keep 金 near the front of 今")
    func huiAndJinPutHomophonesBeforeSlippedCharacters() throws {
        let ranker = try ranker()
        let table = try syllables.get()
        let n = NearReadingRanker.leadingHomophoneLimit
        let m = NearReadingRanker.leadingSlippedLimit
        #expect(n == 6 && m == 5)

        // 回 (cjo6): slipped-key readings 活(cji6), 魂(cjp6), 違(jo6) are 1-edit neighbors (touch -5),
        // beating cross-tone cjo /cjo3/cjo4 (touch -8) under the old mixed order.
        // With unified homophones, higher model-scored cross-tone 會/灰/揮 rank ahead of lower-scored same-tone 迴/洄.
        let huiHomophones = Set(table.filter { SegmentCorrectionModel.toneless($0.keys) == "cjo" }.flatMap(\.characters).map(String.init))
        let huiScores: [Character: Double] = [
            "活": -0.05, "魂": -0.06, "違": -0.07,
            "回": -0.2, "會": -1.0, "灰": -2.0, "揮": -2.5, "迴": -3.0, "洄": -4.0,
        ]
        let hui = ranker.choices(typed: oneHot("cjo6"), keys: "cjo6", shown: "回", others: ["回", "迴", "會", "恛", "痐"]) { huiScores[$0] }
        let huiTexts = hui.characters.map(\.text)
        #expect(huiTexts.first == "回")
        // Shown + leading N (6) homophones: 5 model-scored (會, 灰, 揮, 迴, 洄) + 1st unscored same-tone frequent (蛔).
        #expect(Array(huiTexts[0 ... n]) == ["回", "會", "灰", "揮", "迴", "洄", "蛔"])
        #expect(huiTexts.prefix(1 + n).allSatisfy { huiHomophones.contains($0) }, "回 leading homophones: \(huiTexts.prefix(1 + n))")
        // Leading slipped-key characters come right after the N leading homophones, before remaining homophones (茴, 慧...).
        #expect(Array(huiTexts[(1 + n) ..< (1 + n + 3)]) == ["活", "魂", "違"])
        let remainingStart = 1 + n + 3
        #expect(huiTexts[remainingStart] == "茴")

        // 今 (rup, toneless with p/0 softkey like fast iOS typing): slipped-key readings 剪/簡/檢(ru03), 見/間(ru04),
        // 京(ru; ) have high model scores that would jump ahead of 金 under the old mixed order.
        let jinTyped = oneHot("ru") + [Key2TextSoftKey(keys: ["p", "0"], probabilities: [0.6, 0.4], fallbackKey: "p")]
        let jinHomophones = Set(table.filter { SegmentCorrectionModel.toneless($0.keys) == "rup" }.flatMap(\.characters).map(String.init))
        let jinScores: [Character: Double] = [
            "剪": -0.02, "簡": -0.03, "見": -0.04, "檢": -0.05, "間": -0.06, "京": -0.07,
            "今": -0.2, "金": -1.5, "近": -1.8, "禁": -2.5, "津": -3.0,
        ]
        let jin = ranker.choices(typed: jinTyped, keys: "rup", shown: "今", others: ["今", "金", "進", "埐"]) { jinScores[$0] }
        let jinTexts = jin.characters.map(\.text)
        #expect(jinTexts.first == "今")
        #expect(jinTexts.prefix(1 + n).allSatisfy { jinHomophones.contains($0) }, "今 leading homophones: \(jinTexts.prefix(1 + n))")
        let goldIndex = try #require(jinTexts.firstIndex(of: "金"))
        #expect(goldIndex <= 3, "金 should be near the front of 今, got index \(goldIndex): \(jinTexts.prefix(10))")
        // Cross-tone 近 (-1.8) outranks same-tone 禁 (-2.5) by model score.
        #expect(Array(jinTexts[1 ... 4]) == ["金", "近", "禁", "津"])
        // Leading M=5 slipped characters (剪, 簡, 見, 檢, 間) follow the N=6 leading homophones;
        // the 6th slipped (京) waits until after the remaining frequent homophones.
        let leadingSlipped = Array(jinTexts[(1 + n) ..< (1 + n + m)])
        #expect(leadingSlipped == ["剪", "簡", "見", "檢", "間"], "leading slipped: \(leadingSlipped)")
        let jingIndex = try #require(jinTexts.firstIndex(of: "京"))
        let jin4Index = try #require(jinTexts.firstIndex(of: "進"))
        #expect(jin4Index > 1 + n + m - 1 && jin4Index < jingIndex, "remaining homophones before remaining slipped")
    }

    @Test("NR4: frequency-0 rare homophones (恛, 痐) come after frequent homophones and after all slipped-key characters")
    func rareHomophonesComeAfterSlippedCharacters() throws {
        // Also verify TSV and mmap bundled lexicons agree on frequentCount for cjo6.
        let mmapTable = try syllables.get()
        let tsvTable = try Lexicon.bundledFromTSV().singleCharacterSyllables()
        let mmapCjo6 = try #require(mmapTable.first { $0.keys == "cjo6" })
        let tsvCjo6 = try #require(tsvTable.first { $0.keys == "cjo6" })
        #expect(mmapCjo6.frequentCount == 5 && tsvCjo6.frequentCount == 5)
        #expect(mmapCjo6.characters.dropFirst(mmapCjo6.frequentCount).contains("恛"))
        #expect(mmapCjo6.characters.dropFirst(mmapCjo6.frequentCount).contains("痐"))

        let ranker = try ranker()
        let scores: [Character: Double] = [
            "回": -0.1, "活": -0.2, "魂": -0.3, "違": -0.4, "環": -0.5, "懷": -0.6, "火": -0.7,
            "恛": -0.05, "痐": -0.06, // even if scored by model, count-0 rare homophones stay last
            "會": -2.0, "灰": -2.5, "揮": -3.0,
        ]
        let got = ranker.choices(typed: oneHot("cjo6"), keys: "cjo6", shown: "回", others: ["恛", "痐", "原"]) { scores[$0] }
        let texts = got.characters.map(\.text)
        let hui4Index = try #require(texts.firstIndex(of: "會"))
        let greyIndex = try #require(texts.firstIndex(of: "灰"))
        let waveIndex = try #require(texts.firstIndex(of: "揮"))
        let huoIndex = try #require(texts.firstIndex(of: "活"))
        let hunIndex = try #require(texts.firstIndex(of: "魂"))
        let rare1Index = try #require(texts.firstIndex(of: "恛"))
        let rare2Index = try #require(texts.firstIndex(of: "痐"))
        let otherIndex = try #require(texts.firstIndex(of: "原"))
        // Leading homophones (會, 灰, 揮) before leading slipped (活, 魂);
        // rare homophones (恛, 痐) strictly after ALL frequent homophones and ALL slipped characters.
        #expect(max(hui4Index, greyIndex, waveIndex) < min(huoIndex, hunIndex), "leading homophones before leading slipped")
        for slipped in ["活", "魂", "違", "環", "懷", "火"] {
            if let idx = texts.firstIndex(of: slipped) {
                #expect(idx < min(rare1Index, rare2Index), "slipped \(slipped) before rare homophones")
            }
        }
        #expect(max(rare1Index, rare2Index) < otherIndex, "rare homophones before trailing others")
    }

    @Test("NR4: non-Chinese grain 92 keeps the exact old touch+model order")
    func nonChinese92KeepsOldOrder() throws {
        let ranker = try ranker()
        let typed = [
            Key2TextSoftKey(keys: ["9", "1"], probabilities: [0.6, 0.4], fallbackKey: "9"),
            Key2TextSoftKey(keys: ["2", "0"], probabilities: [0.6, 0.4], fallbackKey: "2"),
            .oneHot(" "),
        ]
        let scores: [Character: Double] = ["班": -0.1, "搬": -0.8, "般": -1.2, "單": -1.5, "斑": -2.0]
        let got = ranker.choices(typed: typed, keys: "92 ", shown: "92", others: ["92", "玖"]) { scores[$0] }
        // 班/搬/般/斑 all share reading 10  (touch = 2*log(0.4) = -1.83), ahead of 單 (20 , touch = -8 + log(0.4) = -8.92).
        #expect(got.characters.map(\.text) == ["92", "班", "搬", "般", "斑", "單", "玖"])
        #expect(got.characters.first == NearCharacter(text: "92", keys: nil))
        #expect(got.characters[1] == NearCharacter(text: "班", keys: "10 "))
    }

    @Test("NR4 NR10: without a model answer, single Chinese characters still follow shown -> same-tone -> cross-tone -> rare homophones + others")
    func withoutModelFollowsFiveGroupOrder() throws {
        let ranker = try ranker()
        let hui = ranker.choices(typed: oneHot("cjo6"), keys: "cjo6", shown: "回", others: ["恛", "痐", "迴", "會", "原"], nextLogProbability: nil)
        let huiTexts = hui.characters.map(\.text)
        #expect(Array(huiTexts.prefix(5)) == ["回", "迴", "洄", "蛔", "茴"])
        // Cross-tone frequent sorted by lexicon frequency: 會 (96739) is first, followed by 慧/揮/惠/輝/匯/灰...
        #expect(huiTexts[5] == "會")
        let greyIndex = try #require(huiTexts.firstIndex(of: "灰"))
        let waveIndex = try #require(huiTexts.firstIndex(of: "揮"))
        let rare1Index = try #require(huiTexts.firstIndex(of: "恛"))
        let rare2Index = try #require(huiTexts.firstIndex(of: "痐"))
        let otherIndex = try #require(huiTexts.firstIndex(of: "原"))
        #expect(max(greyIndex, waveIndex) < min(rare1Index, rare2Index))
        #expect(max(rare1Index, rare2Index) < otherIndex)
        #expect(Set(huiTexts).count == huiTexts.count)

        let jin = ranker.choices(typed: oneHot("rup "), keys: "rup ", shown: "今", others: ["埐", "金"], nextLogProbability: nil)
        let jinTexts = jin.characters.map(\.text)
        #expect(Array(jinTexts.prefix(2)) == ["今", "金"])
        let jinCrossIndex = try #require(jinTexts.firstIndex(of: "進"))
        let jinRareIndex = try #require(jinTexts.firstIndex(of: "埐"))
        #expect(jinCrossIndex < jinRareIndex)
    }

    @Test("NR4 NR5: every character keeps its exact NearCharacter.keys regardless of new ordering")
    func nearCharacterKeysUnchangedByOrdering() throws {
        let ranker = try ranker()
        // Case 1: 回 typed as cjo6 — homophones keep keys == nil; slipped-key chars carry their reading's keys.
        let huiScores: [Character: Double] = ["活": -0.1, "魂": -0.2, "會": -1.0, "迴": -1.5]
        let hui = ranker.choices(typed: oneHot("cjo6"), keys: "cjo6", shown: "回", others: ["恛"]) { huiScores[$0] }
        let huiByText = Dictionary(uniqueKeysWithValues: hui.characters.map { ($0.text, $0.keys) })
        #expect(huiByText["回"] == .some(nil))
        #expect(huiByText["迴"] == .some(nil))
        #expect(huiByText["會"] == .some(nil))
        #expect(huiByText["恛"] == .some(nil))
        #expect(huiByText["活"] == .some("cji6"))
        #expect(huiByText["魂"] == .some("cjp6"))

        // Case 2: 惹 typed as bk3 (slipped from 可 dk3) — 可 still carries "dk3", homophones of bk keep nil.
        let reScores: [Character: Double] = ["可": -0.1, "熱": -1.0]
        let re = ranker.choices(typed: oneHot("bk3"), keys: "bk3", shown: "惹", others: []) { reScores[$0] }
        let reByText = Dictionary(uniqueKeysWithValues: re.characters.map { ($0.text, $0.keys) })
        #expect(reByText["惹"] == .some(nil))
        #expect(reByText["熱"] == .some(nil))
        #expect(reByText["可"] == .some("dk3"))

        // Case 3: 今 typed as rup with p/0 softkey — 金 and 進 keep nil, slipped 剪 carries its reading's keys (ru03).
        let jinTyped = oneHot("ru") + [Key2TextSoftKey(keys: ["p", "0"], probabilities: [0.6, 0.4], fallbackKey: "p")]
        let jinScores: [Character: Double] = ["剪": -0.1, "金": -1.0, "進": -2.0]
        let jin = ranker.choices(typed: jinTyped, keys: "rup", shown: "今", others: []) { jinScores[$0] }
        let jinByText = Dictionary(uniqueKeysWithValues: jin.characters.map { ($0.text, $0.keys) })
        #expect(jinByText["今"] == .some(nil))
        #expect(jinByText["金"] == .some(nil))
        #expect(jinByText["進"] == .some(nil))
        #expect(jinByText["剪"] == .some("ru03"))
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
