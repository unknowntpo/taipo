import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 051 Behavior 3a: toneless, slipped-tone, and key-less Chinese segments still get homophones
// (Owner TestFlight report: 離線語音 typed toneless → Key2Text 立現語音 → every character showed 沒有其他候選).

private func realDecoder() throws -> Decoder {
    try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-051t-\(UUID().uuidString)/user.json"))
}

private func ownerModel(keys: String, decoder: Decoder) -> SegmentCorrectionModel {
    SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
        text: "立現語音", pieces: [SegmentEditPiece(text: "立現語音", keys: keys, language: .zh)],
        sentenceAlternatives: ["立現語音"]), lexicon: decoder)
}

/// 現/線 are `vu04` in zh.tsv; `xuv0mup` (ㄒㄢ, no such syllable) is the spec's literal example.
private let ownerKeyVariants = ["xuvu0mup", "xuv0mup", ""]

@Suite struct SegmentTonelessTests {
    @Test("SE20: owner repro 立現語音 — every character offers cross-tone homophones, never 沒有其他候選",
          arguments: ownerKeyVariants)
    func ownerRepro(keys: String) throws {
        let decoder = try realDecoder()
        let model = ownerModel(keys: keys, decoder: decoder)
        #expect(model.segments.map(\.text) == ["立", "現", "語", "音"], "keys: \(keys)")
        let expected: [[String]] = [["離", "力", "利", "理"], ["線", "先", "顯"], ["雨", "與"], ["因", "陰", "銀"]]
        for (index, wanted) in expected.enumerated() {
            let texts = model.replacements(at: index).filter { $0.source != .rawKeys }.map(\.text)
            #expect(!texts.isEmpty, "segment \(index) keys \(keys): 沒有其他候選")
            #expect(texts.allSatisfy { $0.count == 1 }, "segment \(index): \(texts)")
            for word in wanted { #expect(texts.contains(word), "segment \(index) keys '\(keys)' missing \(word): \(texts)") }
            #expect(texts.count <= SegmentCorrectionModel.maxReplacements)
            if index == 2 { #expect(texts.contains { ["宇", "羽", "予", "嶼"].contains($0) }, "語 (m3) homophones: \(texts)") }
        }
    }

    @Test("SE20: partial tones — 語音 (m3up ) stays one word; 立 and 現 still get cross-tone homophones")
    func ownerReproPartialTones() throws {
        let model = ownerModel(keys: "xu6vu0m3up ", decoder: try realDecoder())
        #expect(model.segments.map(\.text) == ["立", "現", "語音"])
        #expect(model.segments.map(\.keys) == ["xu6", "vu0", "m3up "])
        #expect(model.replacements(at: 0).map(\.text).contains("離"))
        #expect(model.replacements(at: 1).map(\.text).contains("線"))
        #expect(model.replacements(at: 2).contains { $0.source == .homophone && $0.text.count == 2 })
    }

    @Test("SE20: a 2-character toneless piece splits so each character gets homophones")
    func shortTonelessPieceSplits() throws {
        let decoder = try realDecoder()
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "立現", pieces: [SegmentEditPiece(text: "立現", keys: "xuvu0", language: .zh)],
            sentenceAlternatives: []), lexicon: decoder)
        #expect(model.segments.map(\.text) == ["立", "現"])
        #expect(model.replacements(at: 0).map(\.text).contains("離"))
        #expect(model.replacements(at: 1).map(\.text).contains("線"))
    }

    @Test("SE21: toned keys list exact-tone homophones before cross-tone ones; cross-tone still fits the cap")
    func exactToneFirst() throws {
        let decoder = try realDecoder()
        let model = SegmentCorrectionModel(snapshot: SegmentEditSnapshot(
            text: "立", pieces: [SegmentEditPiece(text: "立", keys: "xu4", language: .zh)],
            sentenceAlternatives: []), lexicon: decoder)
        let homophones = model.replacements(at: 0).filter { $0.source == .homophone }.map(\.text)
        let exact = Set(decoder.exactChineseEntries(forKeys: "xu4", limit: 200).map(\.text))
        let firstCross = try #require(homophones.firstIndex { !exact.contains($0) })
        #expect(firstCross >= SegmentCorrectionModel.exactToneHead, "exact-tone head: \(homophones)")
        #expect(homophones.prefix(firstCross).allSatisfy(exact.contains))
        #expect(homophones.contains("離"))
        #expect(homophones.contains("理"))
    }

    @Test("SE22: toneless and partial-tone Dachen keys split by slot order into exactly N syllables")
    func tonelessSplitter() throws {
        typealias M = SegmentCorrectionModel
        #expect(M.zhuyinSyllables("xuv0mup", count: 4) == ["xu", "v0", "m", "up"])
        #expect(M.zhuyinSyllables("xuvu0mup", count: 4) == ["xu", "vu0", "m", "up"])
        #expect(M.zhuyinSyllables("xu6vu0m3up ", count: 4) == ["xu6", "vu0", "m3", "up "])
        // Tone-key splitting still wins when it already gives the right count (SE2).
        #expect(M.zhuyinSyllables("ji3 u3", count: 2) == ["ji3 ", "u3"])
        #expect(M.zhuyinSyllables("ji3u3", count: 5) == nil)
        #expect(M.zhuyinSyllables("", count: 1) == nil)
        #expect(M.zhuyinSyllables("XYZ", count: 2) == nil)
        // Ambiguous `xu0` (ㄌㄧㄢ vs ㄌㄧ+ㄢ): the shown characters' readings choose.
        let decoder = try realDecoder()
        #expect(M.zhuyinSyllables("xu0", count: 2, text: Array("立安"), lexicon: decoder) == ["xu", "0"])
    }

    @Test("SE22: the reverse lookup maps a character to its readings, most frequent first")
    func reverseReadings() throws {
        let decoder = try realDecoder()
        #expect(decoder.zhuyinReadings(of: "立") == ["xu4"])
        #expect(decoder.zhuyinReadings(of: "現").first == "vu04")
        #expect(decoder.zhuyinReadings(of: "音") == ["up "])
        #expect(Set(decoder.zhuyinReadings(of: "語")).isSuperset(of: ["m3", "m4"]))
        #expect(decoder.zhuyinReadings(of: "A").isEmpty)
        let fresh = try realDecoder()
        let start = Date()
        _ = fresh.zhuyinReadings(of: "立")
        let ms = Date().timeIntervalSince(start) * 1000
        print("Spec 051 SE22 reverse index build: \(String(format: "%.2f", ms)) ms")
        #expect(ms < 150, "built once, on the first 改字")
    }

    @Test("SE23: end to end — toneless keys, Key2Text 立現語音, the panel gives 離 and 線")
    func endToEnd() throws {
        let decoder = try realDecoder()
        let session = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                         wholeSentenceKey2Text: { true }, isSecureInput: { false })
        for key in parseKeys("xuvu0mup") { _ = session.handle(key) }
        #expect(session.insertGenerated(["立現語音"], ifBuffer: session.buffer))
        #expect(session.markedText == "立現語音")
        let controller = SegmentEditController()
        #expect(controller.begin(snapshot: session.segmentEditSnapshot(), isSecureInput: false, lexicon: decoder))
        #expect(controller.segments.map(\.text) == ["立", "現", "語", "音"])
        for index in controller.segments.indices {
            controller.select(index)
            #expect(!controller.replacements.isEmpty, "segment \(index) 沒有其他候選")
        }
        controller.select(0)
        #expect(controller.replacements.map(\.text).contains("離"))
        controller.select(1)
        let line = try #require(controller.replacements.firstIndex { $0.text == "線" })
        #expect(controller.applyReplacement(line))
        controller.select(0)
        let away = try #require(controller.replacements.firstIndex { $0.text == "離" })
        #expect(controller.applyReplacement(away))
        #expect(controller.commit() == "離線語音")
    }
}
