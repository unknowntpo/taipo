import Foundation
import Testing
@testable import TaipoKey2Text

// Spec 051 Behavior 12: output text encoder and prefix-constrained greedy re-decoding.

private let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
/// The output tokenizer shipped in the iOS app (same sha256 as the v3.1 model folder). Neither is
/// in git, so the golden test runs only where one of them exists.
private let shippedOutputTokenizer: URL = {
    let vendored = repoRoot.appendingPathComponent("iOS/Vendor/key2text-v2/output_tokenizer.json")
    if FileManager.default.fileExists(atPath: vendored.path) { return vendored }
    return Key2TextModelFiles.defaultDirectory().deletingLastPathComponent()
        .appendingPathComponent("key2text-v3p1-softkey-int4/output_tokenizer.json")
}()

private let keyTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1, eos: 2)

/// Ids 0–4 special, 5 `a`, 6 `Ġb` (" b"), 7–9 the bytes of 你, 10 你, 11 the first two bytes of 你.
private let tokens: [String?] = [nil, nil, nil, nil, nil, "a", "Ġb", "ä", "½", "ł", "ä½ł", "ä½"]
private let tinyEncoder = ByteLevelBPEEncoder(
    vocab: ["a": 5, "Ġb": 6, "ä": 7, "½": 8, "ł": 9, "ä½ł": 10, "ä½": 11, "Ġ": 12],
    merges: [("ä", "½"), ("ä½", "ł"), ("Ġ", "b")])

/// Scripted decoder that records every fed token and counts encoder passes.
private final class PrefixScript: Key2TextNetwork, @unchecked Sendable {
    let config: Key2TextConfig
    let ids: [Int]
    var fed: [(token: Int, position: Int)] = []
    var starts = 0

    init(_ ids: [Int], cacheLen: Int = 16) {
        self.ids = ids
        config = Key2TextConfig(encLen: 160, cacheLen: cacheLen, decLayers: 1, nHeads: 1, dModel: 4,
                                outVocabSize: 300, variant: "test")
    }

    struct Pass: Key2TextDecoding {
        let script: PrefixScript
        var step = 0
        mutating func next(token: Int, position: Int) throws -> Int {
            script.fed.append((token, position))
            defer { step += 1 }
            return step < script.ids.count ? script.ids[step] : Key2TextTokens.eos
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        starts += 1
        return Pass(script: self)
    }
}

private func converter(_ script: PrefixScript, encoder: ByteLevelBPEEncoder? = tinyEncoder) -> Key2TextConverter {
    Key2TextConverter(network: script, tokenizer: keyTokenizer, decoder: ByteLevelDecoder(tokens: tokens),
                      outputEncoder: encoder)
}

@Suite struct Key2TextPrefixTests {
    @Test("SE26: the output encoder matches Hugging Face tokenizers ids for output_tokenizer.json (CJK isolated, GPT-2 regex, BPE ranks)",
          .enabled(if: FileManager.default.fileExists(atPath: shippedOutputTokenizer.path)))
    func goldenIDs() throws {
        let encoder = try ByteLevelBPEEncoder.load(shippedOutputTokenizer)
        // Golden ids: `tokenizers` 0.13.3 `Tokenizer.from_str` on the same file (2026-12-12).
        let golden: [(String, [Int])] = [
            ("離", [962]),
            ("離線", [962, 765]),
            ("離線語音", [962, 765, 1114, 944]),
            ("我要meeting", [323, 341, 3723, 6218]),
            ("我要 meeting", [323, 341, 6853, 6218]),
            ("OK，好的", [3647, 984, 239, 423, 263]),
            ("𠮷野家", [177, 259, 111, 120, 1579, 391]),
            ("Hello world 你好", [44, 8249, 8132, 8286, 225, 487, 423]),
            ("打code吧!", [723, 8284, 1244, 5]),
            ("2026年", [10800, 381]),
            ("it's  ok", [1920, 9778, 225, 3017, 79]),
        ]
        let decoder = try ByteLevelDecoder.load(shippedOutputTokenizer, vocabSize: 12288)
        for (text, ids) in golden {
            #expect(encoder.encode(text) == ids, "\(text)")
            #expect(decoder.decode(ids) == text)
        }
        #expect(encoder.encode("") == nil)
    }

    @Test("SE26: the model-native prefix drops spaces next to CJK and refuses spaces between ASCII words")
    func modelNativePrefix() {
        #expect(Key2TextConverter.modelNativePrefix("我要 meeting") == "我要meeting")
        #expect(Key2TextConverter.modelNativePrefix("meeting 我要") == "meeting我要")
        #expect(Key2TextConverter.modelNativePrefix(" 離 ") == "離")
        #expect(Key2TextConverter.modelNativePrefix("我要 check the PR") == nil)
        #expect(Key2TextConverter.modelNativePrefix("   ") == nil)
        #expect(Key2TextConverter.modelNativePrefix("") == nil)
    }

    @Test("SE27: forced prefix ids are fed after <bos> at consecutive positions; only the generated ids come back")
    func forcedPrefixFeeding() throws {
        // Steps 0–2 consume <bos>, 你, a; step 2's answer (Ġb) is the first free token.
        let script = PrefixScript([99, 99, 6, 5, Key2TextTokens.eos])
        let k2t = converter(script)
        #expect(k2t.encodeForcedPrefix("你a") == [10, 5])
        let result = try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你a")
        #expect(script.fed.map(\.token) == [Key2TextTokens.bos, 10, 5, 6, 5])
        #expect(script.fed.map(\.position) == [0, 1, 2, 3, 4])
        #expect(result == Key2TextPrefixedSentence(prefix: "你a", suffix: "ba"))
    }

    @Test("SE27: no-op (nil) for an empty or unencodable prefix, no encoder, empty keys, or <eos> right after the prefix")
    func forcedPrefixNoOps() throws {
        let script = PrefixScript([99, Key2TextTokens.eos])
        let k2t = converter(script)
        #expect(try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "") == nil)
        #expect(try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "z") == nil)
        #expect(try k2t.convertWithForcedPrefix(keys: "", forcedPrefixText: "你") == nil)
        #expect(try converter(PrefixScript([6]), encoder: nil).convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你") == nil)
        #expect(script.starts == 0)
        #expect(try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你") == nil)
        // A prefix that fills the cache leaves no room to generate.
        let short = converter(PrefixScript([6], cacheLen: 3))
        #expect(short.encodeForcedPrefix("你a") == nil)
    }

    @Test("SE27: the encoder pass is reused while keys and soft keys match, and rebuilt when they change")
    func encoderPassReuse() throws {
        let script = PrefixScript([99, 6, Key2TextTokens.eos])
        let k2t = converter(script)
        _ = try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你")
        _ = try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "a")
        #expect(script.starts == 1)
        _ = try k2t.convertWithForcedPrefix(keys: "su4", forcedPrefixText: "你")
        #expect(script.starts == 2)
        // Releasing drops the cached pass; an encoder passed to init stays usable.
        k2t.releaseForcedPrefixResources()
        _ = try k2t.convertWithForcedPrefix(keys: "su4", forcedPrefixText: "你")
        #expect(script.starts == 3)
    }

    @Test("SE27: cancellation before a step throws cancelled")
    func cancellation() {
        let k2t = converter(PrefixScript([99, 6, Key2TextTokens.eos]))
        #expect(throws: Key2TextError.cancelled) {
            try k2t.convertWithForcedPrefix(keys: "su3", forcedPrefixText: "你", shouldCancel: { true })
        }
    }
}
