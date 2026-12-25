import Foundation
import TaipoCore
@testable import TaipoIME
import Testing

@Suite struct RustZhuyinProviderTests {
    @Test("RZ3: a provider supplies decoder candidates, readings, near readings and syllable cuts")
    func RZ3ProviderAndSwiftFallback() throws {
        let lexicon = try Lexicon.bundled()
        let dictionary = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("empty.json")
        let keys = "ji3"
        let character: Character = "龘"
        let provider = ZhuyinLexiconProvider(
            readings: { $0 == character ? [keys] : [] },
            homophones: { $0 == keys ? [(String(character), Float(-1))] : [] },
            syllableWeights: { [(keys, -1)] },
            syllableCharacters: { $0 == keys ? [character] : [] },
            syllableEnds: { $0 == "ji6g7hk" ? [2, 5, 7] : [] }
        )
        let swift = try Decoder(lexicon: lexicon, userDictionaryURL: dictionary, zhuyinLexicon: nil)
        let provided = try Decoder(lexicon: lexicon, userDictionaryURL: dictionary, zhuyinLexicon: provider)

        #expect(swift.zhuyinLexicon == nil)
        #expect(!swift.exactChineseEntries(forKeys: keys).isEmpty)
        #expect(!swift.exactChineseEntries(forKeys: keys, limit: .max).map(\.text).contains(String(character)))
        #expect(provided.exactChineseEntries(forKeys: keys).map(\.text) == [String(character)])
        #expect(!swift.zhuyinReadings(of: character).contains(keys))
        #expect(provided.zhuyinReadings(of: character) == [keys])

        let swiftRanker = NearReadingRanker(syllables: swift.singleCharacterSyllables(), lexicon: nil)
        let providedRanker = NearReadingRanker(lexicon: provider)
        func grain(_ shown: Character) -> InlineDraftGrain {
            InlineDraftGrain(text: String(shown), separatorAfter: "", keys: keys, lookupKeys: keys,
                             language: .zh, isPunctuation: false, isEditable: true, isEdited: false,
                             isChosen: false, beamAlternatives: [], pieceIndex: 0, characterOffset: 0,
                             keyRange: 0..<keys.utf8.count)
        }
        let swiftCandidate = try #require(swift.exactChineseEntries(forKeys: keys).first?.text.first)
        #expect(swiftRanker.shownReading(of: grain(swiftCandidate))?.keys == keys)
        #expect(swiftRanker.shownReading(of: grain(character))?.keys != keys)
        #expect(providedRanker.shownReading(of: grain(character))?.keys == keys)
        #expect(providedRanker.shownReading(of: grain(character))?.characters == [character])

        let floor: Float = -17.2471
        let rareProvider = ZhuyinLexiconProvider(
            readings: { ch in
                switch ch {
                case "回", "迴", "恛": ["cjo6"]
                case "會": ["cjo4"]
                case "活": ["cjk6"]
                default: []
                }
            },
            homophones: { key in
                switch key {
                case "cjo6": [("回", -7.0), ("迴", -10.0), ("恛", floor)]
                case "cjo4": [("會", -5.0)]
                case "cjk6": [("活", -8.0)]
                default: []
                }
            },
            syllableWeights: { [("cjo6", -7.0), ("cjo4", -5.0), ("cjk6", -8.0)] },
            syllableCharacters: { key in
                switch key {
                case "cjo6": ["回", "迴", "恛"]
                case "cjo4": ["會"]
                case "cjk6": ["活"]
                default: []
                }
            },
            syllableEnds: { _ in [] }
        )
        let rustRanker = NearReadingRanker(lexicon: rareProvider, zeroFrequencyLogp: floor)
        let rustChoices = rustRanker.choices(typed: "cjo6".map { .oneHot($0) }, keys: "cjo6", shown: "回", others: ["原"]) { ch in
            ["活": -0.1, "恛": -0.05, "會": -2.0, "迴": -3.0][ch]
        }
        #expect(rustChoices.characters.map(\.text) == ["回", "會", "迴", "活", "恛", "原"])

        let swiftPieces = try #require(CompositionSession(decoder: swift)
            .splitByZhuyinSyllables(text: "甲乙丙", keys: "ji6g7hk", baseOffset: 10))
        let providedPieces = try #require(CompositionSession(decoder: provided)
            .splitByZhuyinSyllables(text: "甲乙丙", keys: "ji6g7hk", baseOffset: 10))
        #expect(swiftPieces.map(\.end) == [13, 15, 17])
        #expect(providedPieces.map(\.end) == [12, 15, 17])
        #expect(providedPieces.map(\.start) == [10, 12, 15])
        #expect(providedPieces.map(\.text) == ["甲", "乙", "丙"])
    }

    @Test("RZ1: the Rust path leaves Swift hierarchical learning idle and preserves two-zone learning")
    func RZ1HierarchicalObservationRouting() {
        let frame = PanelRect(x: 0, y: 0, width: 40, height: 40)
        let layout = HSBKeyLayout(keys: [KeyGeometry(char: "a", frame: frame)], gridWidth: 40)
        let tap = TouchOffsetCalibrator.PendingTap(rawX: 24, rawY: 24, keyCenterX: 20, keyCenterY: 20,
                                                 keyboardWidth: 40, unitKeyWidth: 40, keyHeight: 40)
        var swift = SwitchableSpatialCalibrator(variant: .hierarchical, isSecureInput: false)
        var rust = swift
        swift.recordTap(tap, layout: layout)
        rust.recordTap(tap, layout: layout, includesHierarchical: false)
        #expect(swift.hierarchical.pendingTap != nil)
        #expect(rust.hierarchical.pendingTap == nil)
        var withPendingSwiftObservation = swift
        #expect(!withPendingSwiftObservation.confirmPendingTap(includesHierarchical: false).hierarchical)
        #expect(withPendingSwiftObservation.hierarchical.pendingTap == swift.hierarchical.pendingTap)
        #expect(swift.confirmPendingTap().hierarchical)
        #expect(!rust.confirmPendingTap(includesHierarchical: false).hierarchical)
        #expect(rust.hierarchical.snapshot == .empty)
        #expect(swift.twoZone.snapshot == rust.twoZone.snapshot)
        #expect(rust.twoZone.snapshot.rightCount == 1)
    }
}
