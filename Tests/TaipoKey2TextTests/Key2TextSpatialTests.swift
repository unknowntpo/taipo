import Foundation
import Testing
@testable import TaipoKey2Text

private final class SoftKeyCapturingNetwork: Key2TextNetwork, @unchecked Sendable {
    let config: Key2TextConfig
    let supportsSoftKeyMix: Bool
    var capturedKeyIDs: [[Int32]] = []
    var capturedSoftKeys: [[Key2TextEncodedSoftKey]?] = []
    var batchedCalls = 0
    var useBatched: Bool
    let outputTokens: [Int]

    init(
        encLen: Int = 32,
        supportsSoftKeyMix: Bool = true,
        useBatched: Bool = false,
        outputTokens: [Int] = [5, Key2TextTokens.eos]
    ) {
        self.config = Key2TextConfig(
            encLen: encLen,
            cacheLen: 16,
            decLayers: 1,
            nHeads: 1,
            dModel: 4,
            outVocabSize: 16,
            variant: "test",
            softKeyInput: supportsSoftKeyMix,
            softKeyK: 3
        )
        self.supportsSoftKeyMix = supportsSoftKeyMix
        self.useBatched = useBatched
        self.outputTokens = outputTokens
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        try start(keyIDs: keyIDs, softKeys: nil)
    }

    func start(keyIDs: [Int32], softKeys: [Key2TextEncodedSoftKey]?) throws -> any Key2TextDecoding {
        capturedKeyIDs.append(keyIDs)
        capturedSoftKeys.append(softKeys)
        return FixedDecoding(tokens: outputTokens)
    }

    func startBatched(
        keyIDs: [Int32],
        softKeys: [Key2TextEncodedSoftKey]?
    ) throws -> (any Key2TextBatchedDecoding)? {
        guard useBatched else { return nil }
        batchedCalls += 1
        capturedKeyIDs.append(keyIDs)
        capturedSoftKeys.append(softKeys)
        return FixedBatchedDecoding(tokens: outputTokens)
    }

    private struct FixedDecoding: Key2TextDecoding {
        let tokens: [Int]
        var index = 0

        mutating func next(token: Int, position: Int) throws -> Int {
            defer { index += 1 }
            return index < tokens.count ? tokens[index] : Key2TextTokens.eos
        }

        mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            let id = try next(token: token, position: position)
            return [Key2TextTokenScore(id: id, logProb: -0.1)]
        }
    }

    private struct FixedBatchedDecoding: Key2TextBatchedDecoding {
        let batchSize = 4
        let tokens: [Int]

        mutating func stepBatch(
            tokens inputTokens: [Int],
            parentIndices: [Int],
            position: Int,
            topK: Int
        ) throws -> [[Key2TextTokenScore]] {
            let nextID = position < tokens.count ? tokens[position] : Key2TextTokens.eos
            return inputTokens.map { _ in [Key2TextTokenScore(id: nextID, logProb: -0.1)] }
        }
    }
}

/// Legacy conformer implementing ONLY the pre-soft-key `Key2TextNetwork` requirements.
private final class LegacyDiscreteNetwork: Key2TextNetwork {
    let config = Key2TextConfig(
        encLen: 32,
        cacheLen: 16,
        decLayers: 1,
        nHeads: 1,
        dModel: 4,
        outVocabSize: 16,
        variant: "v2"
    )
    var calls = 0

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        calls += 1
        return SingleTokenDecoding()
    }

    private struct SingleTokenDecoding: Key2TextDecoding {
        var emitted = false
        mutating func next(token: Int, position: Int) throws -> Int {
            if emitted { return Key2TextTokens.eos }
            emitted = true
            return 5
        }
    }
}

private func makeTestTokenizer() -> KeyTokenizer {
    var map: [Character: Int32] = [:]
    for code in 32 ... 126 {
        map[Character(UnicodeScalar(code)!)] = Int32(4 + (code - 32))
    }
    return KeyTokenizer(charToID: map, bos: 1, eos: 2, pad: 0, unk: 3)
}

private func makeTestDecoder() -> ByteLevelDecoder {
    var tokens = Array(repeating: "", count: 16)
    tokens[5] = "ok"
    return ByteLevelDecoder(tokens: tokens)
}

@Suite struct Key2TextSpatialTests {
    @Test("Key2TextSoftKey sanitizes NaN/Inf/negatives, merges duplicates, sorts descending, caps at Top-3, normalizes to 1.0, and supports oneHot")
    func softKeySanitization() {
        let oneHot = Key2TextSoftKey.oneHot("j")
        #expect(oneHot.keys == ["j"])
        #expect(oneHot.probabilities == [1.0])
        #expect(oneHot.primaryKey == "j")

        // Unsorted + duplicate + 4 candidates + invalid entries -> Top-3 descending summing to 1.0
        let mixed = Key2TextSoftKey(
            keys: ["a", "b", "c", "b", "d", "e", "f", "g"],
            probabilities: [0.1, 0.25, 0.4, 0.15, 0.05, .nan, .infinity, -0.5],
            fallbackKey: "z"
        )
        // 'b' merges to 0.40 (firstIndex=1), 'c' is 0.40 (firstIndex=2), 'a' is 0.10, 'd' is 0.05 (truncated)
        #expect(mixed.keys == ["b", "c", "a"])
        let sum = mixed.probabilities.reduce(0, +)
        #expect(abs(sum - 1.0) < 1e-6)
        #expect(abs(mixed.probabilities[0] - Float(0.4 / 0.9)) < 1e-6)
        #expect(abs(mixed.probabilities[1] - Float(0.4 / 0.9)) < 1e-6)
        #expect(abs(mixed.probabilities[2] - Float(0.1 / 0.9)) < 1e-6)

        // All degenerate probabilities fall back cleanly to oneHot(fallbackKey)
        let degenerate = Key2TextSoftKey(
            keys: ["a", "b", "c"],
            probabilities: [.nan, -.infinity, 0.0],
            fallbackKey: "x"
        )
        #expect(degenerate == .oneHot("x"))

        // Uppercasing preserves digits/punctuation and uppercases ASCII letters
        let upper = Key2TextSoftKey(keys: ["f", "c", "1"], probabilities: [0.6, 0.3, 0.1], fallbackKey: "f").uppercasedLetters()
        #expect(upper.keys == ["F", "C", "1"])
        #expect(abs(upper.probabilities.reduce(0, +) - 1.0) < 1e-6)
    }

    @Test("KeyTokenizer.encodeSoftKey maps valid ASCII keys, drops unmapped secondary keys without leaking mass to pad/unk, and falls back to primary ID")
    func tokenizerEncodeSoftKey() throws {
        let tok = makeTestTokenizer()
        let eID = try #require(tok.charToID["e"])
        let rID = try #require(tok.charToID["r"])
        let dID = try #require(tok.charToID["d"])

        let sk = Key2TextSoftKey(keys: ["e", "r", "d"], probabilities: [0.6, 0.3, 0.1], fallbackKey: "e")
        let enc = tok.encodeSoftKey(sk, fallbackID: eID)
        #expect(enc.id0 == eID && enc.id1 == rID && enc.id2 == dID)
        #expect(abs((enc.prob0 + enc.prob1 + enc.prob2) - 1.0) < 1e-6)

        // Secondary unmapped character is dropped and remaining probabilities renormalize (zero mass to pad/unk)
        let partial = Key2TextSoftKey(keys: ["e", "注", "r"], probabilities: [0.5, 0.25, 0.25], fallbackKey: "e")
        let encPartial = tok.encodeSoftKey(partial, fallbackID: eID)
        #expect(encPartial.id0 == eID && encPartial.id1 == rID && encPartial.id2 == tok.pad)
        #expect(abs(encPartial.prob0 - Float(2.0 / 3.0)) < 1e-6)
        #expect(abs(encPartial.prob1 - Float(1.0 / 3.0)) < 1e-6)
        #expect(encPartial.prob2 == 0.0)

        // Completely unmapped soft key falls back to one-hot fallbackID
        let unmapped = Key2TextSoftKey(keys: ["注"], probabilities: [1.0], fallbackKey: "注")
        #expect(tok.encodeSoftKey(unmapped, fallbackID: eID) == .oneHot(id: eID, padID: tok.pad))
    }

    @Test("Legacy Key2TextNetwork conformers default to supportsSoftKeyMix == false and forward soft-key calls unchanged")
    func legacyNetworkBackwardCompatibility() throws {
        let legacy = LegacyDiscreteNetwork()
        #expect(!legacy.supportsSoftKeyMix)
        let converter = Key2TextConverter(
            network: legacy,
            tokenizer: makeTestTokenizer(),
            decoder: makeTestDecoder()
        )
        #expect(!converter.supportsSoftKeyMix)

        let plain = try converter.convert("ab")
        #expect(plain == "ok")

        let softKeys = [
            Key2TextSoftKey(keys: ["a", "s"], probabilities: [0.7, 0.3], fallbackKey: "a"),
            Key2TextSoftKey(keys: ["b", "v"], probabilities: [0.8, 0.2], fallbackKey: "b"),
        ]
        let withSoft = try converter.convert("ab", softKeys: softKeys)
        #expect(withSoft == "ok")
        #expect(legacy.calls == 2)
    }

    @Test("Key2TextConverter aligns softKeys 1:1 with BOS/EOS one-hot and preserves indices across tone-space stripping")
    func converterSoftKeyAlignment() throws {
        let tok = makeTestTokenizer()
        let net = SoftKeyCapturingNetwork(supportsSoftKeyMix: true)
        let converter = Key2TextConverter(
            network: net,
            tokenizer: tok,
            decoder: makeTestDecoder()
        )
        #expect(converter.supportsSoftKeyMix)

        // 1. Direct alignment on "ji3": [BOS one-hot, s0, s1, s2, EOS one-hot]
        let s0 = Key2TextSoftKey(keys: ["j", "k", "u"], probabilities: [0.7, 0.2, 0.1], fallbackKey: "j")
        let s1 = Key2TextSoftKey(keys: ["i", "o", "k"], probabilities: [0.6, 0.3, 0.1], fallbackKey: "i")
        let s2 = Key2TextSoftKey(keys: ["3", "2", "4"], probabilities: [0.8, 0.15, 0.05], fallbackKey: "3")
        _ = try converter.decodeIDs("ji3", softKeys: [s0, s1, s2])

        let ids0 = try #require(net.capturedKeyIDs.last)
        let aligned0 = try #require(net.capturedSoftKeys.last ?? nil)
        #expect(ids0.count == 5)
        #expect(aligned0.count == 5)
        #expect(aligned0[0] == .oneHot(id: tok.bos, padID: tok.pad))
        #expect(aligned0[1] == tok.encodeSoftKey(s0, fallbackID: ids0[1]))
        #expect(aligned0[2] == tok.encodeSoftKey(s1, fallbackID: ids0[2]))
        #expect(aligned0[3] == tok.encodeSoftKey(s2, fallbackID: ids0[3]))
        #expect(aligned0[4] == .oneHot(id: tok.eos, padID: tok.pad))

        // 2. Tone-space stripping ("ru8 g;4 rate" -> "ru8 g;4rate"): drops index 7 space softKey cleanly.
        let mixedKeys = "ru8 g;4 rate"
        let mixedSoft: [Key2TextSoftKey] = mixedKeys.enumerated().map { idx, ch in
            if ch == " " {
                return .oneHot(" ")
            }
            let alt: Character = idx == 8 ? "t" : "e"
            return Key2TextSoftKey(keys: [ch, alt], probabilities: [0.75, 0.25], fallbackKey: ch)
        }
        _ = try converter.convertTopK(mixedKeys, softKeys: mixedSoft, beamSize: 2)

        let ids1 = try #require(net.capturedKeyIDs.last)
        let aligned1 = try #require(net.capturedSoftKeys.last ?? nil)
        // "ru8 g;4rate" has 11 chars -> 13 tokens with BOS + EOS
        #expect(ids1.count == 13)
        #expect(aligned1.count == 13)
        #expect(aligned1.first == .oneHot(id: tok.bos, padID: tok.pad))
        #expect(aligned1.last == .oneHot(id: tok.eos, padID: tok.pad))
        // Index 7 (' ') was stripped, so index 8 ('r' in "rate" with alt 't') shifts to token slot 8!
        #expect(aligned1[4] == .oneHot(id: try #require(tok.charToID[" "]), padID: tok.pad))
        #expect(aligned1[8] == tok.encodeSoftKey(mixedSoft[8], fallbackID: ids1[8]))
        #expect(aligned1[8].id1 == tok.charToID["t"])
        #expect(aligned1[11] == tok.encodeSoftKey(mixedSoft[11], fallbackID: ids1[11]))
    }

    @Test("Key2TextConverter falls back to nil cleanly when softKeys length mismatches raw keys, and forwards aligned softKeys to batched beam")
    func converterMismatchFallbackAndBatchedForwarding() throws {
        let tok = makeTestTokenizer()
        let net = SoftKeyCapturingNetwork(supportsSoftKeyMix: true, useBatched: true)
        let converter = Key2TextConverter(
            network: net,
            tokenizer: tok,
            decoder: makeTestDecoder()
        )

        let oneSoft = [Key2TextSoftKey(keys: ["a", "s"], probabilities: [0.7, 0.3], fallbackKey: "a")]
        _ = try converter.convert("abc", softKeys: oneSoft)
        #expect(net.capturedSoftKeys.last! == nil)

        _ = try converter.convert("ab", softKeys: [oneSoft[0], oneSoft[0], oneSoft[0]])
        #expect(net.capturedSoftKeys.last! == nil)

        let matching = [oneSoft[0], .oneHot(" ")]
        let topK = try converter.convertTopK("a ", softKeys: matching, beamSize: 2)
        #expect(net.batchedCalls == 1)
        #expect(!topK.isEmpty)
        let batchedAligned = try #require(net.capturedSoftKeys.last ?? nil)
        let spaceID = try #require(tok.charToID[" "])
        #expect(batchedAligned.count == 4)
        #expect(batchedAligned[0] == .oneHot(id: tok.bos, padID: tok.pad))
        #expect(batchedAligned[1] == tok.encodeSoftKey(oneSoft[0], fallbackID: try #require(tok.charToID["a"])))
        #expect(batchedAligned[2] == .oneHot(id: spaceID, padID: tok.pad))
        #expect(batchedAligned[3] == .oneHot(id: tok.eos, padID: tok.pad))
    }

    @Test("Key2TextConfig decodes optional soft-key metadata while remaining backward-compatible with v2 configs")
    func configSoftKeyMetadataDecoding() throws {
        let v2JSON = """
        {
          "enc_len": 160,
          "cache_len": 96,
          "dec_layers": 6,
          "n_heads": 6,
          "d_model": 384,
          "out_vocab_size": 12288,
          "variant": "int4_mixed"
        }
        """
        let v2 = try JSONDecoder().decode(Key2TextConfig.self, from: Data(v2JSON.utf8))
        #expect(v2.softKeyInput == nil)
        #expect(v2.softKeyK == nil)
        #expect(v2.displayName == nil)

        let softJSON = """
        {
          "enc_len": 160,
          "cache_len": 96,
          "dec_layers": 6,
          "n_heads": 6,
          "d_model": 384,
          "out_vocab_size": 12288,
          "variant": "int4_mixed",
          "soft_key_input": true,
          "soft_key_k": 3,
          "display_name": "Key2Text L2C"
        }
        """
        let soft = try JSONDecoder().decode(Key2TextConfig.self, from: Data(softJSON.utf8))
        #expect(soft.softKeyInput == true)
        #expect(soft.softKeyK == 3)
        #expect(soft.displayName == "Key2Text L2C")
    }

    @Test("Key2TextConfig.load tolerates non-string display_name values while keeping strict validation for all other fields")
    func configDisplayNameTolerantDecoding() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("k2t-config-display-name-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let invalidDisplayNameLiterals = [
            "42",
            #"["v2.4", "30k"]"#,
            "true",
            #"{"zh": "實驗版"}"#,
            "null",
        ]
        for (index, literal) in invalidDisplayNameLiterals.enumerated() {
            let json = """
            {
              "enc_len": 160,
              "cache_len": 96,
              "dec_layers": 6,
              "n_heads": 6,
              "d_model": 384,
              "out_vocab_size": 30000,
              "variant": "int4_mixed",
              "beam_batch_size": 4,
              "decoder_b4_file": "decoder_b4.mlmodelc",
              "soft_key_input": true,
              "soft_key_k": 3,
              "display_name": \(literal)
            }
            """
            let url = tempDir.appendingPathComponent("config-\(index).json")
            try Data(json.utf8).write(to: url)
            let loaded = try Key2TextConfig.load(url)
            #expect(loaded.encLen == 160)
            #expect(loaded.cacheLen == 96)
            #expect(loaded.decLayers == 6)
            #expect(loaded.nHeads == 6)
            #expect(loaded.dModel == 384)
            #expect(loaded.outVocabSize == 30_000)
            #expect(loaded.variant == "int4_mixed")
            #expect(loaded.beamBatchSize == 4)
            #expect(loaded.decoderB4File == "decoder_b4.mlmodelc")
            #expect(loaded.softKeyInput == true)
            #expect(loaded.softKeyK == 3)
            #expect(loaded.displayName == nil)
        }

        // Strict validation remains intact for existing required and optional fields.
        let badVocabURL = tempDir.appendingPathComponent("bad-vocab.json")
        try Data("""
        {
          "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
          "d_model": 384, "out_vocab_size": "30000", "variant": "int4_mixed"
        }
        """.utf8).write(to: badVocabURL)
        #expect(throws: DecodingError.self) {
            _ = try Key2TextConfig.load(badVocabURL)
        }

        let badOptionalURL = tempDir.appendingPathComponent("bad-optional.json")
        try Data("""
        {
          "enc_len": 160, "cache_len": 96, "dec_layers": 6, "n_heads": 6,
          "d_model": 384, "out_vocab_size": 30000, "variant": "int4_mixed",
          "soft_key_k": "three"
        }
        """.utf8).write(to: badOptionalURL)
        #expect(throws: DecodingError.self) {
            _ = try Key2TextConfig.load(badOptionalURL)
        }
    }
}
