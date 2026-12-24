import Foundation
import Testing
@testable import TaipoKey2Text

// Spec 068 NR3: the next character after a fixed prefix (mock network, no CoreML).

private let keyTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1, eos: 2)
/// 5 `a`, 6–8 the bytes of 你, 9 你.
private let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "ä", "½", "ł", "ä½ł"]
private let encoder = ByteLevelBPEEncoder(vocab: ["a": 5, "ä": 6, "½": 7, "ł": 8, "ä½ł": 9, "ä½": 10],
                                          merges: [("ä", "½"), ("ä½", "ł")])

private final class Network: Key2TextNetwork, @unchecked Sendable {
    let config = Key2TextConfig(encLen: 160, cacheLen: 16, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 10, variant: "test")
    var fed: [(token: Int, position: Int)] = []
    var guesses = 0
    var refusesOutput = false
    var starts = 0
    var softStarts: [[Key2TextEncodedSoftKey]?] = []

    struct Pass: Key2TextDecoding {
        let network: Network
        mutating func next(token: Int, position: Int) throws -> Int {
            network.fed.append((token, position))
            network.guesses += 1
            return 5
        }
        mutating func feed(token: Int, position: Int) throws {
            if network.refusesOutput { throw Key2TextError.inferenceFailed }
            network.fed.append((token, position))
        }
        mutating func nextLogProbabilities(token: Int, position: Int) throws -> [Float] {
            network.fed.append((token, position))
            let logits: [Float] = [9, 9, 0, 9, 9, 1, 0, 0, 0, 2]
            return logits.withUnsafeBufferPointer { Key2TextArgmax.logSoftmax($0) }
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        starts += 1
        return Pass(network: self)
    }

    func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        softStarts.append(softKeys)
        return try start(keyIDs: keyIDs)
    }
}

@Suite struct Key2TextNextCharactersTests {
    private func make() -> (Key2TextConverter, Network) {
        let network = Network()
        return (Key2TextConverter(network: network, tokenizer: keyTokenizer, decoder: ByteLevelDecoder(tokens: tokens), outputEncoder: encoder), network)
    }

    @Test("NR3: the prefix is fed step by step, then one step gives every character; the same keys run the encoder once")
    func fixedPrefix() throws {
        let (converter, network) = make()
        let next = try #require(try converter.nextCharacters(keys: "su3", forcedPrefixText: "你a"))
        #expect(network.fed.map(\.token) == [Key2TextTokens.bos, 9, 5])
        #expect(network.fed.map(\.position) == [0, 1, 2])
        // Ids 2 and 5...9 are allowed: 1 + e + 3 + e².
        let expected = 2 - log(4 + exp(1.0) + exp(2.0))
        #expect(abs(try #require(next.logProbability(of: "你")) - expected) < 1e-5)
        #expect(next.logProbability(of: "a") == nil, "only Chinese characters")
        #expect(next.logProbability(of: "好") == nil, "no output id")
        _ = try converter.nextCharacters(keys: "su3", forcedPrefixText: "你")
        #expect(network.starts == 1)
        _ = try converter.nextCharacters(keys: "su4", forcedPrefixText: "你")
        #expect(network.starts == 2)
    }

    @Test("DF10: forgetLastKeys drops the encoder pass of the last keys: the same keys are read again")
    func forgetsTheLastKeys() throws {
        let (converter, network) = make()
        for _ in 0 ..< 2 { _ = try converter.nextCharacters(keys: "su3", forcedPrefixText: "你") }
        #expect(network.starts == 1, "control")
        converter.forgetLastKeys()
        _ = try converter.nextCharacters(keys: "su3", forcedPrefixText: "你")
        #expect(network.starts == 2)
    }

    @Test("NR3: the steps of the prefix read no guess, and an output of another format stops at the first one")
    func prefixStepsReadNoGuess() throws {
        let (converter, network) = make()
        _ = try converter.nextCharacters(keys: "su3", forcedPrefixText: "你a")
        #expect(network.guesses == 0 && network.fed.count == 3)
        network.refusesOutput = true
        #expect(throws: Key2TextError.self) { try converter.nextCharacters(keys: "su3", forcedPrefixText: "你a") }
        #expect(network.fed.count == 3)
    }

    @Test("NR3: the same keys with other touches run the encoder again")
    func otherTouches() throws {
        let (converter, network) = make()
        func touches(_ p: Float) -> [Key2TextSoftKey] {
            [Key2TextSoftKey(keys: ["s", "d"], probabilities: [p, 1 - p], fallbackKey: "s"), .oneHot("u"), .oneHot("3")]
        }
        _ = try converter.nextCharacters(keys: "su3", softKeys: touches(0.9), forcedPrefixText: "你")
        _ = try converter.nextCharacters(keys: "su3", softKeys: touches(0.9), forcedPrefixText: "你")
        #expect(network.starts == 1)
        _ = try converter.nextCharacters(keys: "su3", softKeys: touches(0.6), forcedPrefixText: "你")
        #expect(network.starts == 2)
        #expect(network.softStarts.count == 2 && network.softStarts[0] != network.softStarts[1])
    }

    @Test("NR3: an empty prefix asks for the first character; a prefix the model cannot write gives nil; a cancelled pass throws")
    func edges() throws {
        let (converter, network) = make()
        #expect(try converter.nextCharacters(keys: "su3", forcedPrefixText: "")?.logProbability(of: "你") != nil)
        #expect(network.fed.map(\.token) == [Key2TextTokens.bos])
        #expect(try converter.nextCharacters(keys: "su3", forcedPrefixText: "好") == nil)
        #expect(try converter.nextCharacters(keys: "", forcedPrefixText: "你") == nil)
        #expect(throws: Key2TextError.self) { try converter.nextCharacters(keys: "su3", forcedPrefixText: "你", shouldCancel: { true }) }
    }

    @Test("NR16: a question that is replaced on its way stops at that step; the next one is answered")
    func replacedOnItsWay() throws {
        let (converter, network) = make()
        #expect(throws: Key2TextError.self) {
            try converter.nextCharacters(keys: "su3", forcedPrefixText: "你a", shouldCancel: { network.fed.count >= 1 })
        }
        #expect(network.fed.map(\.token) == [Key2TextTokens.bos], "the rest of the prefix is not fed")
        network.fed = []
        #expect(try converter.nextCharacters(keys: "su3", forcedPrefixText: "你")?.logProbability(of: "你") != nil)
        #expect(network.fed.map(\.token) == [Key2TextTokens.bos, 9], "from the start again")
    }

    @Test("NR3: the log probabilities of the allowed ids add up to 1; banned ids are out")
    func logSoftmax() {
        let logits: [Float] = [50, 50, 1, 50, 50, 2, 3, -4]
        let row = logits.withUnsafeBufferPointer { Key2TextArgmax.logSoftmax($0) }
        #expect(abs(row.filter(\.isFinite).reduce(0.0) { $0 + exp(Double($1)) } - 1) < 1e-6)
        for id in Key2TextTokens.banned { #expect(row[id] == -.infinity) }
    }
}
