import Foundation
import Testing
@testable import TaipoKey2Text

// Spec 062: prefix-forced decoding with Beam=1 and Beam=2 (mock network, no CoreML), moved from the
// Item #231 prototype. The space token after the prefix now stays (SP7).

private let keyTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1, eos: 2)
/// Ids 0–4 special, 5 `a`, 6 `Ġb` (" b"), 7–9 the bytes of 你, 10 你, 11 the first two bytes of 你.
private let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "Ġb", "ä", "½", "ł", "ä½ł", "ä½"]
private let tinyEncoder = ByteLevelBPEEncoder(
    vocab: ["a": 5, "Ġb": 6, "ä": 7, "½": 8, "ł": 9, "ä½ł": 10, "ä½": 11, "Ġ": 12],
    merges: [("ä", "½"), ("ä½", "ł"), ("Ġ", "b")])

/// Decoder whose answer depends only on the tokens this branch was fed (a value-type history, like
/// the CoreML KV cache). Records every `(token, position)` across all branches.
private final class BranchScript: Key2TextNetwork, @unchecked Sendable {
    let config = Key2TextConfig(encLen: 160, cacheLen: 16, decLayers: 1, nHeads: 1, dModel: 4,
                                outVocabSize: 300, variant: "test")
    /// Fed history (after `<bos>`, excluding it) → ranked `(id, logProb)`. Missing → `<eos>`.
    let table: [[Int]: [(Int, Double)]]
    var fed: [(token: Int, position: Int)] = []
    var starts = 0

    init(_ table: [[Int]: [(Int, Double)]]) { self.table = table }

    struct Pass: Key2TextDecoding {
        let script: BranchScript
        var history: [Int] = []
        var nextPosition = 0

        private mutating func feed(_ token: Int, _ position: Int) throws -> [(Int, Double)] {
            guard position == nextPosition else { throw Key2TextError.inferenceFailed }
            script.fed.append((token, position))
            if position > 0 { history.append(token) }
            nextPosition += 1
            return script.table[history] ?? [(Key2TextTokens.eos, -0.01)]
        }

        mutating func next(token: Int, position: Int) throws -> Int {
            try feed(token, position)[0].0
        }

        mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            try feed(token, position).prefix(topK).map { Key2TextTokenScore(id: $0.0, logProb: $0.1) }
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        starts += 1
        return Pass(script: self)
    }
}

private func converter(_ script: BranchScript) -> Key2TextConverter {
    Key2TextConverter(network: script, tokenizer: keyTokenizer, decoder: ByteLevelDecoder(tokens: tokens),
                      outputEncoder: tinyEncoder)
}

/// After the forced prefix 你a ([10, 5]) the model prefers ` b` then `a`; both end right after.
private let twoWays: [[Int]: [(Int, Double)]] = [
    [10, 5]: [(6, -0.1), (5, -0.5)],
]

@Suite struct Key2TextForcedPrefixBeamTests {
    @Test("SP6: PF1 Beam=1 follows the Spec 051 greedy continuation; the text starts with the prefix and the time is measured")
    func beamOneMatchesGreedy() throws {
        let k2t = converter(BranchScript(twoWays))
        let result = try #require(try k2t.decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "你a", beamSize: 1))
        let greedy = try converter(BranchScript(twoWays)).convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你a")
        // The greedy Spec 051 path trims the space token; Spec 062 keeps it (SP7).
        #expect(result.suffixes.map { $0.trimmingCharacters(in: .whitespaces) } == [greedy?.suffix].compactMap { $0 })
        #expect(result.prefixTokenIDs == [10, 5])
        #expect(result.text == "你a b")
        #expect(result.text.hasPrefix("你a"))
        #expect(result.elapsedMs >= 0)
    }

    @Test("SP6: PF2 Beam=2 feeds <bos> and the prefix ids at consecutive positions, then branches; every text starts with the prefix")
    func beamTwoFeedsPrefixThenBranches() throws {
        let script = BranchScript(twoWays)
        let k2t = converter(script)
        let result = try #require(try k2t.decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "你a", beamSize: 2))
        // Forced part: <bos>@0, 你@1, a@2 (a's answer is the first free choice). Then one step per branch.
        #expect(Array(script.fed.prefix(3).map(\.token)) == [Key2TextTokens.bos, 10, 5])
        #expect(Array(script.fed.prefix(3).map(\.position)) == [0, 1, 2])
        #expect(Set(script.fed.dropFirst(3).map(\.token)) == [6, 5])
        #expect(script.fed.dropFirst(3).allSatisfy { $0.position == 3 })
        #expect(result.suffixes == [" b", "a"])
        #expect(result.texts == ["你a b", "你aa"])
        #expect(result.texts.allSatisfy { $0.hasPrefix("你a") })
        #expect(script.starts == 1)
    }

    @Test("SC9: forced-prefix margins cover only the suffix and reuse the existing decoder steps")
    func forcedSuffixMargins() throws {
        for beam in [1, 2] {
            let ordinary = BranchScript(twoWays)
            let scored = BranchScript(twoWays)
            let result = try #require(try converter(ordinary).decodeWithForcedPrefix(
                keys: "su3", forcedPrefixText: "你a", beamSize: beam))
            let withScores = try #require(try converter(scored).decodeWithForcedPrefix(
                keys: "su3", forcedPrefixText: "你a", beamSize: beam, collectsCharacterMargins: true))
            #expect(result.texts == withScores.texts)
            #expect(scored.starts == ordinary.starts)
            #expect(scored.fed.count == ordinary.fed.count)
            #expect(withScores.scoredSuffixes.map(\.text) == result.suffixes)
            #expect(withScores.scoredSuffixes.allSatisfy { $0.characterMargins == [0.4] })
        }
    }

    @Test("SP6: PF3 an out-of-vocabulary or empty prefix returns nil for Beam=1 and Beam=2 without running the encoder")
    func unencodablePrefixFallsBack() throws {
        for beam in [1, 2] {
            let script = BranchScript(twoWays)
            let k2t = converter(script)
            #expect(try k2t.decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "z", beamSize: beam) == nil)
            #expect(try k2t.decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "", beamSize: beam) == nil)
            #expect(try k2t.decodeWithForcedPrefix(keys: "", forcedPrefixText: "你", beamSize: beam) == nil)
            #expect(script.starts == 0)
        }
    }

    @Test("SP6: PF4 the forced steps advance the KV cache one position at a time, a suffix-less result is nil, and cancellation stops the decode")
    func cacheAdvanceAndCancel() throws {
        // <eos> right after the prefix: nothing to add, so nil (no fake suffix).
        let empty = converter(BranchScript([:]))
        #expect(try empty.decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "你a", beamSize: 2) == nil)
        // A three-id prefix (你 a 你): positions 0, 1, 2 forced, the beam starts at 3 with 你 as input.
        let script = BranchScript([[10, 5, 10]: [(6, -0.2)]])
        let result = try #require(try converter(script).decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "你a你", beamSize: 2))
        #expect(script.fed.map(\.position) == Array(0 ..< script.fed.count))
        #expect(Array(script.fed.map(\.token).prefix(4)) == [Key2TextTokens.bos, 10, 5, 10])
        #expect(result.text == "你a你 b")
        #expect(throws: Key2TextError.cancelled) {
            try converter(BranchScript(twoWays)).decodeWithForcedPrefix(keys: "su3", forcedPrefixText: "你a", beamSize: 2,
                                                                         shouldCancel: { true })
        }
    }

    @Test("SP7: the space between the forced prefix and the continuation stays (taipo 一下); a space between two CJK characters does not")
    func spaceAfterPrefixStays() {
        #expect(Key2TextConverter.forcedSuffix(prefix: "taipo", raw: " 一下", keys: "taipo u vu84") == " 一下")
        #expect(Key2TextConverter.forcedSuffix(prefix: "taipo", raw: "一下", keys: "taipo u vu84") == "一下")
        #expect(Key2TextConverter.forcedSuffix(prefix: "我朋友黃志", raw: " 偉", keys: "ji3q/6u.3cj;654jo3") == "偉")
        #expect(Key2TextConverter.forcedSuffix(prefix: "taipo ", raw: " 一下", keys: "taipo u vu84") == "一下")
        #expect(Key2TextConverter.forcedSuffix(prefix: "我", raw: "吃 lunch ", keys: "ji3t lunch") == "吃 lunch")
        #expect(Key2TextConverter.forcedSuffix(prefix: "我", raw: "  ", keys: "ji3t") == "")
    }
}
