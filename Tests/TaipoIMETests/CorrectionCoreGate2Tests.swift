import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoIME

// Spec 056 Gate-2 review (2026-12-16): tone tags on a real session snapshot, picker-opening
// identity, page arithmetic at extremes, and the legacy view when sources overlap.

private func realDecoder() throws -> Decoder {
    try Decoder(lexicon: sharedLexicon.get(), userDictionaryURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("taipo-056r-\(UUID().uuidString)/user.json"))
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

private func ownerSession(_ decoder: Decoder) throws -> InlineCorrectionSession {
    let snapshot = SegmentEditSnapshot(text: "立顯語音", pieces: [SegmentEditPiece(text: "立顯語音", keys: "xuvu0mup", language: .zh)],
                                       sentenceAlternatives: ["立顯語音"])
    let session = try #require(InlineCorrectionSession(snapshot: snapshot, isSecureInput: false, lexicon: decoder))
    #expect(session.segments.map(\.text) == ["立", "顯", "語", "音"])
    return session
}

@Suite struct CorrectionCoreGate2Tests {
    @Test("CC2: a real u4 session snapshot keeps every homophone's tone tag on every page, whichever source lists it", arguments: [
        (["亦", "意", "藝", "譯"], "亦"),
        (["一", "意", "以"], "一"),
    ])
    func realSnapshotToneTags(generated: [String], shown: String) throws {
        let decoder = try realDecoder()
        let s = CompositionSession(decoder: decoder, isLearningEnabled: { false }, punctuationStyle: { .defaults },
                                   wholeSentenceKey2Text: { true }, isSecureInput: { false })
        for ch in "u4" { _ = s.handle(.char(ch)) }
        #expect(s.insertGenerated(generated, ifBuffer: s.buffer))
        let snapshot = try #require(s.segmentEditSnapshot())
        #expect(snapshot.text == shown)
        #expect(snapshot.sentenceAlternatives.count > 1, "the real snapshot carries sentence alternatives")
        let model = SegmentCorrectionModel(snapshot: snapshot, lexicon: decoder)
        #expect(model.segments.map(\.text) == [shown])
        var paged: [SegmentCorrectionModel.Replacement] = []
        var index = 0
        while case let page = model.page(at: 0, index: index, size: 24), !page.items.isEmpty {
            paged += page.items
            index += 1
        }
        let all = model.allReplacements(at: 0)
        #expect(paged == all)
        #expect(Set(all.map(\.text)).count == all.count, "no duplicates")
        let sameTone = try bundledSingleCharacters(forKeys: "u4").subtracting([shown])
        #expect(sameTone.count == 131)
        #expect(Set(all.filter { $0.toneMatch == .exact }.map(\.text)) == sameTone)
        let hits = SegmentCorrectionModel.queryHomophones(of: shown, keys: "u4", lexicon: decoder)
        let crossTone = Set(hits.filter { $0.toneMatch == .cross }.map(\.text))
        #expect(crossTone.contains("以"))
        #expect(Set(all.filter { $0.toneMatch == .cross }.map(\.text)) == crossTone)
        #expect(all.first { $0.text == "以" }?.toneMatch == .cross)
        #expect(all.filter { $0.text == "u4" }.count == 1)
        #expect(all.last?.source == .rawKeys && all.last?.toneMatch == .notApplicable)
    }

    @Test("CC8: opening another segment revokes the first target")
    func switchingRevokes() throws {
        let session = try ownerSession(try realDecoder())
        let first = try #require(session.openPicker(at: 0))
        let second = try #require(session.openPicker(at: 1))
        #expect(session.candidates(for: first).isEmpty)
        #expect(session.page(for: first, index: 0, size: 24).items.isEmpty)
        #expect(session.apply("離", to: first) == .stale)
        #expect(session.text == "立顯語音")
        #expect(session.openTarget == second, "the open picker stays on 顯")
        #expect(session.apply("線", to: second) == .applied(text: "立線語音", range: 1..<2))
        let third = try #require(session.openPicker(at: 2))
        #expect(session.openPicker(at: 99) == nil)
        #expect(session.openTarget == nil, "a failed open still closes the earlier picker")
        #expect(session.apply("與", to: third) == .stale)
    }

    @Test("CC8: closing the picker revokes its target")
    func closingRevokes() throws {
        let session = try ownerSession(try realDecoder())
        let target = try #require(session.openPicker(at: 0))
        session.closePicker()
        #expect(session.candidates(for: target).isEmpty)
        #expect(session.apply("離", to: target) == .stale)
        #expect(session.text == "立顯語音")
    }

    @Test("CC8: closing and reopening the same segment still revokes the first opening's target")
    func reopeningRevokes() throws {
        let session = try ownerSession(try realDecoder())
        let first = try #require(session.openPicker(at: 0))
        session.closePicker()
        let again = try #require(session.openPicker(at: 0))
        #expect(first != again)
        #expect(session.candidates(for: first).isEmpty)
        #expect(session.apply("離", to: first) == .stale)
        #expect(session.text == "立顯語音")
        #expect(!session.candidates(for: again).isEmpty)
        #expect(session.apply("離", to: again) == .applied(text: "離顯語音", range: 0..<1))
    }

    @Test("CC8: a target from another session is stale even when both opened segment 0 first")
    func crossSessionTargetIsStale() throws {
        let decoder = try realDecoder()
        let a = try ownerSession(decoder)
        let b = try ownerSession(decoder)
        let fromA = try #require(a.openPicker(at: 0))
        a.closePicker()
        let fromB = try #require(b.openPicker(at: 0))
        #expect(fromA != fromB)
        #expect(b.candidates(for: fromA).isEmpty)
        #expect(b.page(for: fromA, index: 0, size: 24).items.isEmpty)
        #expect(b.apply("離", to: fromA) == .stale)
        #expect(b.text == "立顯語音" && b.openTarget == fromB, "B is unchanged and its picker stays open")
        #expect(!b.candidates(for: fromB).isEmpty)
    }

    @Test("CC3: page arithmetic does not overflow with Int.max sizes or indices")
    func pageExtremes() {
        let list = (0..<3).map { SegmentCorrectionModel.Replacement(text: "\($0)", source: .homophone, fullIndex: $0) }
        let whole = CorrectionPage.slice(list, index: 0, size: .max)
        #expect(whole.items == list && whole.pageCount == 1 && whole.totalCount == 3)
        #expect(CorrectionPage.slice(list, index: 1, size: .max).items.isEmpty)
        #expect(CorrectionPage.slice(list, index: .max, size: 2).items.isEmpty)
        #expect(CorrectionPage.slice(list, index: 1, size: 2).items.map(\.text) == ["2"])
        #expect(CorrectionPage.slice([], index: 0, size: .max).pageCount == 0)
    }

    @Test("CC4: an English segment's legacy view keeps the Chinese words of the first 8 query results only (ok + u4 + Beam 一)")
    func legacyChineseCutAtQueryPosition() throws {
        let decoder = try realDecoder()
        let snapshot = SegmentEditSnapshot(text: "ok", pieces: [
            SegmentEditPiece(text: "ok", keys: "u4", language: .en, beamAlternatives: ["一"]),
        ], sentenceAlternatives: ["ok"])
        let model = SegmentCorrectionModel(snapshot: snapshot, lexicon: decoder)
        let head = decoder.exactChineseEntries(forKeys: "u4", limit: 8).map(\.text)
        #expect(head.contains("一"), "Beam 一 is one of the first 8")
        let expected = ["一"] + head.filter { $0 != "一" } + ["u4"]
        #expect(model.replacements(at: 0).map(\.text) == expected)
        #expect(model.replacements(at: 0).map(\.text) == ["一", "意", "議", "義", "易", "藝", "益", "異", "u4"],
                "the pre-Spec 056 output on 6c0fd6c")
    }
}
