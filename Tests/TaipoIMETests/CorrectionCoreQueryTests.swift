import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 056: the correction core split into full query, ranking, and page slicing.

private func realDecoder() throws -> Decoder {
    try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-056-\(UUID().uuidString)/user.json"))
}

private func model(_ text: String, _ keys: String, _ language: Language = .zh,
                   decoder: Decoder) -> SegmentCorrectionModel {
    SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
        text: text, pieces: [SegmentEditPiece(text: text, keys: keys, language: language)],
        sentenceAlternatives: [text]), lexicon: decoder)
}

/// Every distinct single character the bundled `zh.tsv` lists for `keys`, parsed from the source file.
private func bundledSingleCharacters(forKeys keys: String) throws -> Set<String> {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/TaipoCore/Resources/zh.tsv")
    var out: Set<String> = []
    for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count >= 2, fields[0] == keys, fields[1].count == 1 else { continue }
        out.insert(String(fields[1]))
    }
    return out
}

/// `replacements(at:)` captured on origin/main 6c0fd6c before the Spec 056 split (text:source per cell).
private let legacyGolden = """
立現語音|xuvu0mup|0|理:homophone,力:homophone,裡:homophone,利:homophone,例:homophone,李:homophone,歷:homophone,離:homophone,禮:homophone,里:homophone,麗:homophone,勵:homophone,厲:homophone,莉:homophone,璃:homophone,粒:homophone,曆:homophone,黎:homophone,罹:homophone,栗:homophone,哩:homophone,釐:homophone,梨:homophone,xu:rawKeys
立現語音|xuvu0mup|1|先:homophone,見:homophone,線:homophone,縣:homophone,顯:homophone,限:homophone,險:homophone,獻:homophone,洗:homophone,閒:homophone,鮮:homophone,憲:homophone,嫌:homophone,陷:homophone,賢:homophone,仙:homophone,纖:homophone,弦:homophone,銜:homophone,掀:homophone,鹹:homophone,腺:homophone,羨:homophone,vu0:rawKeys
立現語音|xuvu0mup|2|於:homophone,與:homophone,育:homophone,預:homophone,域:homophone,魚:homophone,餘:homophone,雨:homophone,遇:homophone,予:homophone,愈:homophone,玉:homophone,漁:homophone,欲:homophone,宇:homophone,谷:homophone,籲:homophone,慾:homophone,譽:homophone,裕:homophone,獄:homophone,于:homophone,余:homophone,m:rawKeys
立現語音|xuvu0mup|3|因:homophone,引:homophone,印:homophone,銀:homophone,隱:homophone,飲:homophone,吟:homophone,陰:homophone,姻:homophone,殷:homophone,癮:homophone,淫:homophone,茵:homophone,尹:homophone,蔭:homophone,蚓:homophone,湮:homophone,垠:homophone,寅:homophone,胤:homophone,檐:homophone,齦:homophone,誾:homophone,up:rawKeys
立現語音||0|力:homophone,利:homophone,例:homophone,歷:homophone,麗:homophone,勵:homophone,厲:homophone,莉:homophone,理:homophone,裡:homophone,李:homophone,離:homophone,禮:homophone,里:homophone,璃:homophone,黎:homophone,罹:homophone,哩:homophone,釐:homophone,梨:homophone,籬:homophone,狸:homophone,厘:homophone,鯉:homophone
立現語音||1|見:homophone,線:homophone,縣:homophone,限:homophone,獻:homophone,憲:homophone,陷:homophone,腺:homophone,先:homophone,顯:homophone,險:homophone,洗:homophone,閒:homophone,鮮:homophone,嫌:homophone,賢:homophone,仙:homophone,纖:homophone,弦:homophone,銜:homophone,掀:homophone,鹹:homophone,閑:homophone,咸:homophone
立現語音||2|與:homophone,育:homophone,預:homophone,域:homophone,雨:homophone,遇:homophone,予:homophone,愈:homophone,於:homophone,魚:homophone,餘:homophone,漁:homophone,于:homophone,余:homophone,愉:homophone,娛:homophone,瑜:homophone,逾:homophone,愚:homophone,輿:homophone,虞:homophone,隅:homophone,淤:homophone,渝:homophone
立現語音||3|因:homophone,陰:homophone,姻:homophone,殷:homophone,茵:homophone,湮:homophone,氤:homophone,慇:homophone,引:homophone,印:homophone,銀:homophone,隱:homophone,飲:homophone,吟:homophone,癮:homophone,淫:homophone,尹:homophone,蔭:homophone,蚓:homophone,垠:homophone,寅:homophone,胤:homophone,檐:homophone,齦:homophone
一|u4|0|意:homophone,議:homophone,義:homophone,易:homophone,藝:homophone,益:homophone,異:homophone,億:homophone,以:homophone,已:homophone,醫:homophone,依:homophone,移:homophone,疑:homophone,宜:homophone,遺:homophone,伊:homophone,尾:homophone,儀:homophone,怡:homophone,蛇:homophone,椅:homophone,矣:homophone,u4:rawKeys
記|ru4|0|計:homophone,際:homophone,紀:homophone,濟:homophone,技:homophone,繼:homophone,季:homophone,既:homophone,其:homophone,及:homophone,機:homophone,期:homophone,己:homophone,給:homophone,基:homophone,幾:homophone,即:homophone,吃:homophone,集:homophone,級:homophone,極:homophone,居:homophone,積:homophone,ru4:rawKeys
已經|u3ru/ |0|液晶:homophone,意境:homophone,易經:homophone,一經:homophone,譯經:homophone,一逕:homophone,義警:homophone,亦經:homophone,u3ru/:rawKeys
寫信|gjo3vup4|0|謝神:homophone,gjo3vup4:rawKeys
npm|npm|0|
我要 meeting|ji3ul4meeting|0|婐:homophone,捰:homophone,握:homophone,窩:homophone,臥:homophone,沃:homophone,渦:homophone,渥:homophone,萵:homophone,倭:homophone,斡:homophone,幄:homophone,齷:homophone,猧:homophone,踒:homophone,偓:homophone,涴:homophone,濣:homophone,焥:homophone
我要 meeting|ji3ul4meeting|1|樂:homophone,藥:homophone,邀:homophone,耀:homophone,腰:homophone,鑰:homophone,妖:homophone,曜:homophone,搖:homophone,遙:homophone,咬:homophone,謠:homophone,姚:homophone,瑤:homophone,窯:homophone,淆:homophone,堯:homophone,餚:homophone,僥:homophone,窈:homophone,爻:homophone,肴:homophone,舀:homophone,殽:homophone
我要 meeting|ji3ul4meeting|2|
語|m3|0|與:homophone,雨:homophone,予:homophone,宇:homophone,羽:homophone,嶼:homophone,禹:homophone,噢:homophone,於:homophone,育:homophone,預:homophone,域:homophone,魚:homophone,餘:homophone,遇:homophone,愈:homophone,玉:homophone,漁:homophone,欲:homophone,谷:homophone,籲:homophone,慾:homophone,譽:homophone,m3:rawKeys
張大偉|5; 284jo3|0|5; 284jo3:rawKeys
"""

@Suite struct CorrectionCoreQueryTests {
    @Test("CC1: u4 full query returns all 132 distinct zh.tsv single characters as exact-tone, untruncated, no duplicates")
    func fullQueryU4() throws {
        let expected = try bundledSingleCharacters(forKeys: "u4")
        #expect(expected.count == 132)
        let hits = SegmentCorrectionModel.queryHomophones(of: "一", keys: "u4", lexicon: try realDecoder())
        let texts = hits.map(\.text)
        #expect(texts.count == Set(texts).count, "no duplicates")
        let exact = hits.filter { $0.toneMatch == .exact }.map(\.text)
        #expect(exact.count == 132)
        #expect(Set(exact) == expected, "missing: \(expected.subtracting(exact)) extra: \(Set(exact).subtracting(expected))")
        // Other tones of the syllable (以 u3, 移 u6, 衣 u ) follow, tagged cross, never as exact.
        #expect(hits.filter { $0.toneMatch == .cross }.allSatisfy { !expected.contains($0.text) })
        #expect(hits.contains { $0.text == "以" && $0.toneMatch == .cross })
        #expect(hits.map(\.queryIndex) == Array(0..<hits.count))
    }

    @Test("CC2: allReplacements for 一/u4 lists the other 131 exact-tone homophones plus the raw keys once, with contiguous fullIndex")
    func allReplacementsU4() throws {
        let m = model("一", "u4", decoder: try realDecoder())
        let all = m.allReplacements(at: 0)
        let homophones = all.filter { $0.source == .homophone }
        let exact = homophones.filter { $0.toneMatch == .exact }
        #expect(exact.count == 131)
        #expect(Set(exact.map(\.text)).union(["一"]) == (try bundledSingleCharacters(forKeys: "u4")))
        #expect(!homophones.contains { $0.text == "一" }, "the shown character is not a replacement")
        #expect(all.filter { $0.source == .rawKeys }.map(\.text) == ["u4"], "raw keys at most once")
        #expect(all.last?.source == .rawKeys)
        #expect(all.map(\.fullIndex) == Array(0..<all.count))
        #expect(Set(all.map(\.text)).count == all.count)
        #expect(m.replacements(at: 0).count == SegmentCorrectionModel.maxReplacements, "legacy view still 24 cells")
    }

    @Test("CC3: page slices union back to the full list without overlap; with 一 they cover all 132 u4 characters",
          arguments: [1, 7, 24, 40, 200])
    func pagesUnion(size: Int) throws {
        let m = model("一", "u4", decoder: try realDecoder())
        let all = m.allReplacements(at: 0)
        let first = m.page(at: 0, index: 0, size: size)
        #expect(first.totalCount == all.count)
        #expect(first.pageCount == (all.count + size - 1) / size)
        var union: [SegmentCorrectionModel.Replacement] = []
        for index in 0..<first.pageCount {
            let page = m.page(at: 0, index: index, size: size)
            #expect(page.items.count <= size && !page.items.isEmpty)
            union += page.items
        }
        #expect(union == all, "pages concatenate to the full list in order")
        #expect(m.page(at: 0, index: first.pageCount, size: size).items.isEmpty)
        #expect(m.page(at: 0, index: -1, size: size).items.isEmpty)
        #expect(m.page(at: 0, index: 0, size: 0).items.isEmpty)
        let chars = Set(union.filter { $0.toneMatch == .exact }.map(\.text)).union(["一"])
        #expect(chars == (try bundledSingleCharacters(forKeys: "u4")))
    }

    @Test("CC4: replacements(at:) is unchanged from the pre-split output for 10 fixtures")
    func legacyViewUnchanged() throws {
        let decoder = try realDecoder()
        let fixtures: [(String, String, Language)] = [
            ("立現語音", "xuvu0mup", .zh), ("立現語音", "", .zh), ("一", "u4", .zh), ("記", "ru4", .zh),
            ("已經", "u3ru/ ", .zh), ("寫信", "gjo3vup4", .zh), ("npm", "npm", .en), ("我要 meeting", "ji3ul4meeting", .zh),
            ("語", "m3", .zh), ("張大偉", "5; 284jo3", .zh),
        ]
        var out: [String] = []
        for (text, keys, language) in fixtures {
            let m = model(text, keys, language, decoder: decoder)
            for i in m.segments.indices {
                out.append("\(text)|\(keys)|\(i)|" + m.replacements(at: i).map { "\($0.text):\($0.source.rawValue)" }
                    .joined(separator: ","))
            }
        }
        let golden = legacyGolden.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        #expect(out.count == golden.count)
        for (got, want) in zip(out, golden) { #expect(got == want) }
    }

    @Test("CC4: the legacy view keeps at most 8 Chinese words for an English segment; the full list has all")
    func legacyChineseCap() throws {
        let m = model("ok", "u4", .en, decoder: try realDecoder())
        let legacy = m.replacements(at: 0).filter { $0.source == .chinese }
        let all = m.allReplacements(at: 0).filter { $0.source == .chinese }
        #expect(legacy.count == 8)
        #expect(all.count > 8)
        #expect(legacy == Array(all.prefix(8)))
        #expect(m.replacements(at: 0).last?.source == .rawKeys)
    }

    @Test("CC4: cross-tone words still enter after the 8-word exact-tone head (語 m3)")
    func rankingHead() throws {
        let m = model("語", "m3", decoder: try realDecoder())
        let homophones = m.allReplacements(at: 0).filter { $0.source == .homophone }
        let firstCross = try #require(homophones.firstIndex { $0.toneMatch == .cross })
        #expect(firstCross == SegmentCorrectionModel.exactToneHead)
        #expect(homophones.prefix(firstCross).allSatisfy { $0.toneMatch == .exact })
    }
}
