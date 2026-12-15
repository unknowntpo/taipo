import Foundation
import Testing
@testable import TaipoKey2Text

/// Key2Text v4.2: the `<mac>` / `<ios>` platform token after `<bos>`.
private let charMap: [Character: Int32] = Dictionary(
    uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }
)
private let macID: Int32 = 100
private let iosID: Int32 = 101
private let v42Tokenizer = KeyTokenizer(charToID: charMap, bos: 1, eos: 2, macID: macID, iosID: iosID)
private let legacyTokenizer = KeyTokenizer(charToID: charMap, bos: 1, eos: 2)

private final class DomainCapturingNetwork: Key2TextNetwork, @unchecked Sendable {
    let config = Key2TextConfig(
        encLen: 32, cacheLen: 16, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 16,
        variant: "test", softKeyInput: true, softKeyK: 3
    )
    let supportsSoftKeyMix = true
    let useBatched: Bool
    var capturedKeyIDs: [[Int32]] = []
    var capturedSoftKeys: [[Key2TextEncodedSoftKey]?] = []

    init(useBatched: Bool = false) { self.useBatched = useBatched }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { try start(keyIDs: keyIDs, softKeys: nil) }

    func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        capturedKeyIDs.append(keyIDs)
        capturedSoftKeys.append(softKeys)
        return OneToken()
    }

    func startBatched(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> (any Key2TextBatchedDecoding)? {
        guard useBatched else { return nil }
        capturedKeyIDs.append(keyIDs)
        capturedSoftKeys.append(softKeys)
        return OneTokenBatched()
    }

    private struct OneToken: Key2TextDecoding {
        var emitted = false
        mutating func next(token: Int, position: Int) throws -> Int {
            defer { emitted = true }
            return emitted ? Key2TextTokens.eos : 5
        }
        mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            [Key2TextTokenScore(id: try next(token: token, position: position), logProb: -0.1)]
        }
    }

    private struct OneTokenBatched: Key2TextBatchedDecoding {
        let batchSize = 4
        mutating func stepBatch(tokens: [Int], parentIndices: [Int], position: Int, topK: Int) throws -> [[Key2TextTokenScore]] {
            let id = position == 0 ? 5 : Key2TextTokens.eos
            return tokens.map { _ in [Key2TextTokenScore(id: id, logProb: -0.1)] }
        }
    }
}

private func decoder() -> ByteLevelDecoder {
    var tokens = Array(repeating: "", count: 16)
    tokens[5] = "ok"
    return ByteLevelDecoder(tokens: tokens)
}

private func softKeys(for keys: String) -> [Key2TextSoftKey] {
    keys.map { ch in
        ch == " " ? .oneHot(" ") : Key2TextSoftKey(keys: [ch, "q"], probabilities: [0.75, 0.25], fallbackKey: ch)
    }
}

@Suite struct Key2TextDomainPrefixTests {
    @Test("KeyTokenizer.load reads optional mac/ios special ids; legacy files have none")
    func tokenizerLoadsDomainIDs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("k2t-domain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let v42 = dir.appendingPathComponent("v42.json")
        let legacy = dir.appendingPathComponent("legacy.json")
        try #"{"special_ids":{"pad":0,"bos":1,"eos":2,"unk":3,"en":99,"mac":100,"ios":101},"char_to_id":{"a":69}}"#
            .write(to: v42, atomically: true, encoding: .utf8)
        try #"{"special_ids":{"pad":0,"bos":1,"eos":2,"unk":3,"en":99},"char_to_id":{"a":69}}"#
            .write(to: legacy, atomically: true, encoding: .utf8)

        let t42 = try KeyTokenizer.load(v42)
        #expect(t42.domainID(for: .mac) == 100)
        #expect(t42.domainID(for: .ios) == 101)
        #expect(t42.domainID(for: .none) == nil)
        let tOld = try KeyTokenizer.load(legacy)
        #expect(tOld.macID == nil && tOld.iosID == nil)
        #expect(tOld.domainID(for: .mac) == nil && tOld.domainID(for: .ios) == nil)
    }

    @Test("<mac>/<ios> go right after <bos> in keyIDs and get a one-hot soft-key row (no soft-key drop)",
          arguments: [(Key2TextDomainPrefix.mac, macID), (.ios, iosID)])
    func domainInsertedIntoKeyIDsAndSoftKeys(domain: Key2TextDomainPrefix, expectedID: Int32) throws {
        for batched in [false, true] {
            let net = DomainCapturingNetwork(useBatched: batched)
            let converter = Key2TextConverter(network: net, tokenizer: v42Tokenizer, decoder: decoder(), domainPrefix: domain)
            #expect(converter.domainTokenID == expectedID)
            // "ru8 g;4 rate" -> tone-space stripping removes index 7: "ru8 g;4rate" (11 keys).
            let keys = "ru8 g;4 rate"
            let soft = softKeys(for: keys)
            _ = try converter.convertTopK(keys, softKeys: soft, beamSize: batched ? 2 : 1)

            let ids = try #require(net.capturedKeyIDs.last)
            let aligned = try #require(net.capturedSoftKeys.last ?? nil, "soft keys were dropped")
            let stripped = "ru8 g;4rate"
            #expect(ids == [1, expectedID] + stripped.map { charMap[$0]! } + [2])
            #expect(aligned.count == ids.count)
            #expect(aligned[0] == .oneHot(id: 1, padID: 0))
            #expect(aligned[1] == .oneHot(id: expectedID, padID: 0))
            #expect(aligned[1].id0 == expectedID && aligned[1].prob0 == 1.0 && aligned[1].prob1 == 0 && aligned[1].prob2 == 0)
            #expect(aligned[2] == v42Tokenizer.encodeSoftKey(soft[0], fallbackID: ids[2]))
            // Raw index 8 ('r' of "rate") lands at stripped index 7 -> token slot 7 + 2.
            #expect(aligned[9] == v42Tokenizer.encodeSoftKey(soft[8], fallbackID: ids[9]))
            #expect(aligned.last == .oneHot(id: 2, padID: 0))
        }
    }

    @Test("Domain prefix is a clean no-op for legacy tokenizers and for .none")
    func legacyTokenizerUnchanged() throws {
        let keys = "ji3rm,62k6"
        let soft = softKeys(for: keys)
        var captured: [([Int32], [Key2TextEncodedSoftKey]?)] = []
        for (tok, domain) in [(legacyTokenizer, Key2TextDomainPrefix.none), (legacyTokenizer, .mac),
                              (legacyTokenizer, .ios), (v42Tokenizer, .none)] {
            let net = DomainCapturingNetwork()
            let converter = Key2TextConverter(network: net, tokenizer: tok, decoder: decoder(), domainPrefix: domain)
            #expect(try converter.convert(keys, softKeys: soft) == "ok")
            captured.append((try #require(net.capturedKeyIDs.last), net.capturedSoftKeys.last ?? nil))
        }
        let baseline = captured[0]
        #expect(baseline.0 == [1] + keys.map { charMap[$0]! } + [2])
        #expect(baseline.1?.count == baseline.0.count)
        for other in captured.dropFirst() {
            #expect(other.0 == baseline.0)
            #expect(other.1 == baseline.1)
        }
        // The default initializer sends no prefix.
        let net = DomainCapturingNetwork()
        let plain = Key2TextConverter(network: net, tokenizer: v42Tokenizer, decoder: decoder())
        #expect(plain.domainPrefix == .none && plain.domainTokenID == nil)
        #expect(plain.withDomainPrefix(.ios).domainTokenID == iosID)
    }

    @Test("The domain token uses one encoder slot: the key limit shrinks by one")
    func domainTakesOneEncoderSlot() throws {
        let keys = String(repeating: "a", count: 30)  // encLen 32 -> 30 keys fit without a prefix
        #expect(try v42Tokenizer.encode(keys, encLen: 32).count == 32)
        #expect(throws: Key2TextError.self) { try v42Tokenizer.encode(keys, encLen: 32, domainID: macID) }
        #expect(try v42Tokenizer.encode(String(keys.dropLast()), encLen: 32, domainID: macID).count == 32)
    }

    @Test("stripRedundantToneSpaces keeps decimal, version, phone and year digit boundaries")
    func toneSpaceStripKeepsNumbers() {
        let unchanged = [
            "6.3", "0.1.2", "0912345678", "2026", "02-2345-6789", "482910",
            "ji32k7g.3ru g40912345678283eo3ji3",      // 我的手機是0912345678打給我
            "xu06xji42u04cj8402-2345-6789",            // 聯絡電話02-2345-6789
            "u045/4a83482910e; ru4tj ",                // 驗證碼482910剛寄出
            "m4ru42026su06g;4vu04",                    // 預計2026年上線
            "ji3ap62k71031p3g46.3a87",                 // 我們的版本是6.3嗎
            "v 6.3", "2026 100", "6.3 0.1.2",
        ]
        for keys in unchanged {
            #expect(Key2TextInputNormalizer.stripRedundantToneSpaces(keys) == keys)
        }
        // A real tone space before a number is still removed, and the digits stay whole.
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("su06 2026") == "su062026")
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("g4 0912345678") == "g40912345678")
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("1p3 6.3") == "1p36.3")
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("ej/4 0.1.2") == "ej/40.1.2")
    }
}
