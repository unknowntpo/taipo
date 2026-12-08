import Foundation
import Testing
@testable import TaipoKey2Text

private let toneTestTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1,
    eos: 2
)

private final class CapturingNetwork: Key2TextNetwork, @unchecked Sendable {
    let config = Key2TextConfig(encLen: 160, cacheLen: 96, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 300, variant: "test")
    let outputIDs: [Int]
    var capturedKeyIDs: [[Int32]] = []

    init(outputIDs: [Int]) {
        self.outputIDs = outputIDs
    }

    struct Pass: Key2TextDecoding {
        let outputIDs: [Int]
        var step = 0
        mutating func next(token: Int, position: Int) throws -> Int {
            defer { step += 1 }
            return step < outputIDs.count ? outputIDs[step] : 2
        }
        mutating func nextTopK(token: Int, position: Int, k: Int) throws -> [(id: Int, logProb: Float)] {
            let id = try next(token: token, position: position)
            return [(id: id, logProb: -0.01)]
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        capturedKeyIDs.append(keyIDs)
        return Pass(outputIDs: outputIDs)
    }
}

@Suite("M1-1: Key2Text mixed-language tone digit leak fix")
struct Key2TextToneSpaceTests {
    @Test("TN1: strips redundant space between explicit Zhuyin tone (3/4/6/7) and following English/number token")
    func stripsRedundantToneSpaceBeforeEnglishAndDigits() {
        // Owner's 4 real mixed-language sentences:
        // 加上4 rate limit -> ru8 g;4 rate limit
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("ru8 g;4 rate limit") == "ru8 g;4rate limit")
        // 的 7 memory leak -> 2k7 memory leak
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("2k7 memory leak") == "2k7memory leak")
        // 解決完6 conflict -> ru,3rm,6j06 conflict (and dropped-medial typo r,3r,6j06 conflict)
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("ru,3rm,6j06 conflict") == "ru,3rm,6j06conflict")
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("r,3r,6j06 conflict") == "r,3r,6j06conflict")
        // 總共 4 100 元 -> yj/3ej/4 100 m06
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("yj/3ej/4 100 m06") == "yj/3ej/4100 m06")
        // Tone 3 before English word (e.g. 我 rate limit)
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("ji3 rate limit") == "ji3rate limit")
        // Multiple tone-space boundaries in one sentence
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("ji3 vu;3 g;4 rate limit 2k7 memory leak") == "ji3vu;3g;4rate limit 2k7memory leak")
        // Multiple spaces collapsed cleanly after tone
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("g;4  rate") == "g;4rate")
    }

    @Test("TN2: preserves English/number tokens, uppercase, mp3/mp4, and non-Zhuyin runs untouched")
    func preservesEnglishNumbersAndNonZhuyinTokens() {
        let unchanged = [
            "v4 test",
            "HTTP 404",
            "http 404",
            "2026 100",
            "2026 rate",
            "mp3 player",
            "mp4 video",
            "S3 bucket",
            "504 gateway",
            "283 memory",
            "gpt4 model",
            "utf8 text",
            "base64 string",
            "rate limit",
            "hello world",
            "ru8  g;4",  // tone 1 space before Chinese syllable must stay
            "vu0  rate", // tone 1 space (not 3/4/6/7) must stay
            "ji3 ",      // trailing space at end of buffer must stay
        ]
        for input in unchanged {
            #expect(Key2TextInputNormalizer.stripRedundantToneSpaces(input) == input, "must not alter '\(input)'")
        }
        // Positive control on the same function: valid Daqian explicit tone + space + English is stripped.
        #expect(Key2TextInputNormalizer.stripRedundantToneSpaces("g;4 rate") == "g;4rate")
    }

    @Test("TN3: Key2TextConverter feeds normalized keys to network while output filter still receives original spaced keys")
    func converterFeedsNormalizedInputAndRestoresOriginalASCIISpaces() throws {
        // ByteLevel tokens for "你ratelimit": UTF-8 of "你" is [0xE4, 0xBD, 0xA0] -> ["ä", "½", "ł"]
        let decoder = ByteLevelDecoder(tokens: [nil, nil, nil, nil, nil, "ä", "½", "ł", "ratelimit"])
        // Network emits "你ratelimit" + <eos> (2)
        let net = CapturingNetwork(outputIDs: [5, 6, 7, 8, 2])
        let converter = Key2TextConverter(network: net, tokenizer: toneTestTokenizer, decoder: decoder)

        let originalInput = "su3 rate limit"
        let expectedEncoded = try toneTestTokenizer.encode("su3rate limit", encLen: 160)

        let greedy = try converter.convert(originalInput)
        #expect(greedy == "你rate limit", "restoreASCIISpaces must restore English space from original keys")
        #expect(net.capturedKeyIDs.first == expectedEncoded)

        let beam = try converter.convertTopK(originalInput, beamSize: 2)
        #expect(beam.first?.text == "你rate limit")
        #expect(net.capturedKeyIDs.last == expectedEncoded)
    }
}
