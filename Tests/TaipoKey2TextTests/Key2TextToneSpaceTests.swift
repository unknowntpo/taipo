import Foundation
import Testing
@testable import TaipoKey2Text

private let toneTestTokenizer = KeyTokenizer(
    charToID: Dictionary(uniqueKeysWithValues: (32 ... 126).map { (Character(Unicode.Scalar($0)!), Int32(4 + $0 - 32)) }),
    bos: 1,
    eos: 2,
    macID: 126,
    iosID: 127
)

/// Emits one of two whole answers, `answers[0]` first, and keeps the encoder input.
private final class TwoAnswerNetwork: Key2TextNetwork, @unchecked Sendable {
    let config = Key2TextConfig(encLen: 160, cacheLen: 8, decLayers: 1, nHeads: 1, dModel: 4, outVocabSize: 16, variant: "test")
    var capturedKeyIDs: [[Int32]] = []

    struct Pass: Key2TextDecoding {
        mutating func next(token: Int, position: Int) throws -> Int { position == 0 ? 5 : Key2TextTokens.eos }
        mutating func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            position == 0 ? [.init(id: 5, logProb: -0.1), .init(id: 6, logProb: -0.3)] : [.init(id: Key2TextTokens.eos, logProb: 0)]
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding {
        capturedKeyIDs.append(keyIDs)
        return Pass()
    }
}

/// A converter whose model answers `first`, with `second` as the next beam, whatever the keys are.
private func makeConverter(_ first: String, _ second: String = "x",
                           platform: Key2TextDomainPrefix = .none) -> (Key2TextConverter, TwoAnswerNetwork) {
    let network = TwoAnswerNetwork()
    func token(_ text: String) -> String { String(text.utf8.map { ByteLevelBPEEncoder.byteToUnicode[Int($0)] }) }
    let decoder = ByteLevelDecoder(tokens: [nil, nil, nil, nil, nil, token(first), token(second)])
    return (Key2TextConverter(network: network, tokenizer: toneTestTokenizer, decoder: decoder, domainPrefix: platform), network)
}

/// The key IDs that Greedy and Beam (4) send to the model when `keys` are typed.
private func sentToTheModel(_ keys: String) throws -> [[Int32]] {
    let (converter, network) = makeConverter("ok")
    _ = try converter.convert(keys)
    _ = try converter.convertTopK(keys, beamSize: 4)
    return network.capturedKeyIDs
}

/// The same for keys that go to the model with no key changed.
private func asTyped(_ keys: String) throws -> [[Int32]] {
    let ids = try toneTestTokenizer.encode(keys, encLen: 160)
    return [ids, ids]
}

/// Keys, the answer of the v2p9a model for them as typed, and what the user gets with the removed rules or the glued keys.
struct FirstAnswerRow: Sendable, CustomTestStringConvertible {
    let id: String, keys: String, answer: String, other: String
    var testDescription: String { id }
}

/// Source: model output of 2026-12-25 for diagnostic sentences; none is from a blind test set.
private let firstAnswerRows = [
    FirstAnswerRow(id: "mp4", keys: "5j03 mp4 u/3qu04", answer: "轉 mp4 影片", other: "轉運影片"),
    FirstAnswerRow(id: "mp3", keys: "wu/ mp3 up m,4", answer: "聽mp3音樂", other: "聽 mp3 音樂"),
    FirstAnswerRow(id: "m3", keys: "5j; m3 ru/ qu04", answer: "裝m3晶片", other: "妝與晶片"),
    FirstAnswerRow(id: "m4", keys: "s86 m4 ql3", answer: "拿 m4 跑", other: "拿浴跑"),
    FirstAnswerRow(id: "i7", keys: "g/ i7 tj3xu3fu4", answer: "升 i7 處理器", other: "生喔處理器"),
    FirstAnswerRow(id: "windows", keys: "cl4fu6ji3a/7 windows 2k7", answer: "好奇我們 windows 的", other: "好奇我們windows的"),
    FirstAnswerRow(id: "w8ndows", keys: "cl4fu6ji3a/7 w8ndows 2k7", answer: "好奇我們 windows 的", other: "好奇我們她dows的"),
    FirstAnswerRow(id: "wundows", keys: "cl4fu6ji3a/7 wundows 2k7", answer: "好奇我們 windows 的", other: "好奇我們 wundows 的"),
    FirstAnswerRow(id: "guthub", keys: "cl4fu6ji3a/7 guthub 2k7", answer: "好奇我們 github 的", other: "好奇我們 guthub 的"),
    FirstAnswerRow(id: "s/ack", keys: "m/4 s/ack tj06xu06ru,6eo3ji3", answer: "用 slack 傳連結給我", other: "用 s/ack 傳連結給我"),
    FirstAnswerRow(id: "to,orrow", keys: "see you to,orrow", answer: "see you tomorrow", other: "see you to,orrow"),
]

/// TN5: the rows whose keys do not reach the model as typed, and the keys that it gets instead. The tone-key Space rule glues
/// the English to the Zhuyin; it stays until the model has learned such Spaces (TN7). Every other row must be sent as typed.
private let gluedRows = [
    "mp4": "5j03mp4u/3qu04",
    "m3": "5j; m3ru/ qu04",
    "m4": "s86m4ql3",
    "i7": "g/ i7tj3xu3fu4",
    "windows": "cl4fu6ji3a/7windows 2k7",
    "w8ndows": "cl4fu6ji3a/7w8ndows 2k7",
    "wundows": "cl4fu6ji3a/7wundows 2k7",
    "guthub": "cl4fu6ji3a/7guthub 2k7",
    "s/ack": "m/4s/ack tj06xu06ru,6eo3ji3",
]

@Suite("Key2Text gets no Space after a tone key, and its answer is not patched")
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

    /// Both platforms, Greedy and Beam. Remove this only together with the rule, when the model reads such keys itself.
    @Test("TN7: one or two extra Spaces after every tone key give the model the same keys as none, on the Mac and the iPhone", arguments: [
        "su3cl3", "5k4ru84jo4cp3ejo4", "ji3a93hji4qul4xk7", "su3vu;3t gp6ak7", "2/3ji3j3zp 5j/",
    ], [Key2TextDomainPrefix.mac, .ios])
    func extraSpacesAfterToneKeys(keys: String, platform: Key2TextDomainPrefix) throws {
        for spaces in [" ", "  "] {
            var typed = keys
            for tone in ["3", "4", "6", "7"] { typed = typed.replacingOccurrences(of: tone, with: tone + spaces) }
            while typed.hasSuffix(" ") { typed.removeLast() }
            try #require(typed != keys)
            let (converter, network) = makeConverter("ok", platform: platform)
            _ = try converter.convert(typed)
            _ = try converter.convertTopK(typed, beamSize: 4)
            let ids = try toneTestTokenizer.encode(keys, encLen: 160, domainID: toneTestTokenizer.domainID(for: platform))
            #expect(network.capturedKeyIDs == [ids, ids], "'\(typed)'")
        }
    }

    @Test("TN3: the English spacing and the letter case of the answer are the model's, for Greedy and Beam")
    func answerKeepsTheModelText() throws {
        for answer in ["你ratelimit", "你rate limit", "你 rate limit", "你 Rate Limit"] {
            let (converter, _) = makeConverter(answer)
            #expect(try converter.convert("su3 rate limit") == answer)
            #expect(try converter.convertTopK("su3 rate limit", beamSize: 2).first?.text == answer)
        }
    }

    @Test("TN5: short names and mistyped English next to Chinese keep the model's first answer", arguments: firstAnswerRows)
    func namesAndSlipsKeepTheFirstAnswer(row: FirstAnswerRow) throws {
        // Outside the known issue: an error, or other keys than the known ones, fails the test.
        let sent = try sentToTheModel(row.keys), typed = try asTyped(row.keys)
        if let glued = gluedRows[row.id] {
            #expect(try sent == asTyped(glued), "\(row.id): not the known glued keys")
            // Fails when the keys are sent as typed again: then remove the row from `gluedRows`.
            withKnownIssue("\(row.id): the tone-key Space rule sends '\(glued)'") { #expect(sent == typed) }
        } else {
            #expect(sent == typed, "\(row.id)")
        }
        for beam in [2, 4] {
            let (converter, _) = makeConverter(row.answer, row.other)
            #expect(try converter.convertTopK(row.keys, beamSize: beam).map(\.text) == [row.answer, row.other])
        }
    }

    @Test("TN5: exactly the rows with a known issue do not reach the model as typed")
    func onlyTheKnownRowsAreGlued() throws {
        #expect(Set(firstAnswerRows.map(\.id)).count == firstAnswerRows.count)
        let changed = try firstAnswerRows.filter { try sentToTheModel($0.keys) != asTyped($0.keys) }.map(\.id)
        #expect(changed.sorted() == gluedRows.keys.sorted())
    }
}
