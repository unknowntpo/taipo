import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoKey2Text

// Spec 070: the switches with a provider that lies, so every answer shows which side produced it. The switches are
// process-wide and other suites run at the same time, so the provider lies only about the marked inputs of this file.

private let mark = "\u{E000}rust"
private let markID: Int32 = 90_210
private let markedPhone = "0912345678090210"

private struct LyingCodec: SharedRustKeyCodec {
    struct Decoder: SharedRustDecoder { func decode(_ ids: [Int]) -> String? { "rust" } }
    struct Encoder: SharedRustBPEEncoder { func encode(_ text: String) -> [Int]?? { [777] } }
    func encodeKeys(_ keys: String, asciiIDs: [Int32?], bos: Int32, eos: Int32, domainID: Int32?, encLen: Int) -> [Int32]? {
        bos == markID ? [777] : nil
    }
    func encodeSoftKey(_ candidates: [(id: Int32?, probability: Float)], fallbackID: Int32, padID: Int32) -> Key2TextEncodedSoftKey? {
        fallbackID == markID ? .oneHot(id: 777) : nil
    }
    func makeDecoder(tokens: [String?]) -> (any SharedRustDecoder)? { tokens.contains(mark) ? Decoder() : nil }
    func makeBPEEncoder(vocab: [String: Int], merges: [(String, String)]) -> (any SharedRustBPEEncoder)? { vocab[mark] == nil ? nil : Encoder() }
}

private struct LyingScoring: SharedRustScoring {
    func topK(_ logits: [Float], k: Int) -> [Key2TextTokenScore]? { logits.first == Float(markID) ? [.init(id: 777, logProb: 0)] : nil }
    func best(_ logits: [Float]) -> Int? { logits.first == Float(markID) ? 777 : nil }
    func looseCompact(_ text: String) -> String? { text.contains(mark) ? "lie" : nil }
    func strictNormalize(nfc: String, caseSensitive: Bool) -> String? { nfc.contains(mark) ? "lie" : nil }
    func countEnglishIntact(english: [String], gotNFC: String, caseSensitive: Bool) -> (intact: Int, total: Int)? {
        gotNFC.contains(mark) ? (777, 777) : nil
    }
}

/// Answers only for one row, which is also the `Float` rounding of `[0, 0, 1, 0, 0, 1.00000001]`.
private struct RoundedRowScoring: SharedRustScoring {
    static let row: [Float] = [0, 0, 1, 0, 0, 1]
    func topK(_ logits: [Float], k: Int) -> [Key2TextTokenScore]? { logits == Self.row ? [.init(id: 777, logProb: 0)] : nil }
    func best(_ logits: [Float]) -> Int? { logits == Self.row ? 777 : nil }
    func looseCompact(_ text: String) -> String? { nil }
    func strictNormalize(nfc: String, caseSensitive: Bool) -> String? { nil }
    func countEnglishIntact(english: [String], gotNFC: String, caseSensitive: Bool) -> (intact: Int, total: Int)? { nil }
}

/// Answers nothing: every call must fall back to Swift.
private struct SilentCodec: SharedRustKeyCodec {
    func encodeKeys(_ keys: String, asciiIDs: [Int32?], bos: Int32, eos: Int32, domainID: Int32?, encLen: Int) -> [Int32]? { nil }
    func encodeSoftKey(_ candidates: [(id: Int32?, probability: Float)], fallbackID: Int32, padID: Int32) -> Key2TextEncodedSoftKey? { nil }
    func makeDecoder(tokens: [String?]) -> (any SharedRustDecoder)? { nil }
    func makeBPEEncoder(vocab: [String: Int], merges: [(String, String)]) -> (any SharedRustBPEEncoder)? { nil }
}

func resetSharedRust() {
    SharedRustDigitGuard.isEnabled = false
    SharedRustDigitGuard.install(nil)
    SharedRustKey2Text.codec.isEnabled = false
    SharedRustKey2Text.codec.install(nil)
    SharedRustKey2Text.scoring.isEnabled = false
    SharedRustKey2Text.scoring.install(nil)
}

extension SharedPrimitives {
    @Test("SH4: a digit-guard provider answers only while its switch is on")
    func digitSwitch() {
        defer { resetSharedRust() }
        SharedRustDigitGuard.isEnabled = true
        #expect(PureDigitVerbatimGuard.isProtected(markedPhone)) // on without a provider = Swift
        SharedRustDigitGuard.isEnabled = false
        SharedRustDigitGuard.install { $0 == markedPhone ? false : nil }
        #expect(PureDigitVerbatimGuard.isProtected(markedPhone))
        SharedRustDigitGuard.isEnabled = true
        #expect(!PureDigitVerbatimGuard.isProtected(markedPhone))
        SharedRustDigitGuard.install { _ in nil }
        #expect(PureDigitVerbatimGuard.isProtected(markedPhone))
    }

    @Test("SH4: a codec provider answers only while its switch is on; tables are copied at creation")
    func codecSwitch() throws {
        defer { resetSharedRust() }
        let tokenizer = KeyTokenizer(charToID: ["a": 5], bos: markID, eos: 2)
        let soft = Key2TextSoftKey.oneHot("a")
        func decoder() -> ByteLevelDecoder { ByteLevelDecoder(tokens: ["a", mark]) }
        func encoder() -> ByteLevelBPEEncoder { ByteLevelBPEEncoder(vocab: ["a": 0, mark: 1], merges: []) }
        func expectSwift(_ d: ByteLevelDecoder, _ e: ByteLevelBPEEncoder) throws {
            #expect(try tokenizer.encode("a", encLen: 9) == [markID, 5, 2])
            #expect(tokenizer.encodeSoftKey(soft, fallbackID: markID) == .oneHot(id: 5))
            #expect(d.decode([0]) == "a" && e.encode("a") == [0])
        }
        SharedRustKey2Text.codec.install(LyingCodec())
        try expectSwift(decoder(), encoder())
        let (oldDecoder, oldEncoder) = (decoder(), encoder())

        SharedRustKey2Text.codec.isEnabled = true
        #expect(try tokenizer.encode("a", encLen: 9) == [777])
        #expect(tokenizer.encodeSoftKey(soft, fallbackID: markID) == .oneHot(id: 777))
        let (d, e) = (decoder(), encoder())
        #expect(d.decode([0]) == "rust" && e.encode("a") == [777])
        #expect(oldDecoder.decode([0]) == "a" && oldEncoder.encode("a") == [0]) // created while off

        SharedRustKey2Text.codec.isEnabled = false
        try expectSwift(d, e)

        // The switch stays on from here: an object never calls a provider that is no longer installed.
        SharedRustKey2Text.codec.isEnabled = true
        #expect(d.decode([0]) == "rust" && e.encode("a") == [777])
        SharedRustKey2Text.codec.install(nil)
        try expectSwift(d, e)
        SharedRustKey2Text.codec.install(LyingCodec())
        #expect(d.decode([0]) == "a" && e.encode("a") == [0]) // made by the earlier installation
        #expect(decoder().decode([0]) == "rust" && encoder().encode("a") == [777])

        SharedRustKey2Text.codec.install(SilentCodec())
        try expectSwift(decoder(), encoder())
        #expect(throws: Key2TextError.unsupportedKey) { try tokenizer.encode("ㄅ", encLen: 9) }
    }

    @Test("SH4: a scoring provider answers only while its switch is on")
    func scoringSwitch() {
        defer { resetSharedRust() }
        func answers() -> [String] {
            let logits: [Float] = [Float(markID), 0, 0, 0, 0, 1]
            let english = Key2TextScoring.countEnglishIntact(segments: [.init(text: "a", lang: "en", keys: "a")], got: "a " + mark)
            return logits.withUnsafeBufferPointer { p in
                ["\(Key2TextLogitScoring.best(p))", "\(Key2TextLogitScoring.topK(p, k: 1).map(\.id))",
                 Key2TextScoring.looseCompact("A" + mark), Key2TextScoring.strictNormalize("A" + mark), "\(english.intact)"]
            }
        }
        let swift = ["5", "[5]", "a" + mark, "A" + mark, "1"]
        SharedRustKey2Text.scoring.install(LyingScoring())
        #expect(answers() == swift)
        SharedRustKey2Text.scoring.isEnabled = true
        #expect(answers() == ["777", "[777]", "lie", "lie", "777"])
        SharedRustKey2Text.scoring.isEnabled = false
        #expect(answers() == swift)
    }

    @Test("SH4: only logits that fit Float go to the provider; Double stays on Swift")
    func doubleLogitsStayOnSwift() {
        defer { resetSharedRust() }
        func answers<T: BinaryFloatingPoint>(_ logits: [T]) -> [Int] {
            logits.withUnsafeBufferPointer { [Key2TextLogitScoring.best($0)] + Key2TextLogitScoring.topK($0, k: 1).map(\.id) }
        }
        SharedRustKey2Text.scoring.install(RoundedRowScoring())
        SharedRustKey2Text.scoring.isEnabled = true
        #expect(answers([0, 0, 1, 0, 0, 1.00000001] as [Double]) == [5, 5]) // as Float the two best are equal
        #expect(answers(RoundedRowScoring.row) == [777, 777])
        #expect(answers(RoundedRowScoring.row.map { Float16($0) }) == [777, 777])
    }

    @Test("SH12: an infinite score matches only itself, and NaN matches nothing")
    func nonFiniteScores() {
        let inf = Double.infinity
        #expect(scoresMatch(-inf, -inf) && scoresMatch(inf, inf))
        #expect(!scoresMatch(-inf, -2) && !scoresMatch(-2, -inf) && !scoresMatch(inf, 2))
        #expect(!scoresMatch(-inf, inf) && !scoresMatch(inf, -inf))
        #expect(!scoresMatch(.nan, .nan) && !scoresMatch(.nan, 0) && !scoresMatch(-inf, .nan))
        #expect(scoresMatch(-2, -2 - 1e-13) && !scoresMatch(-2, -2.001))
    }

    @Test("SH12: the test loader reports a wrong library and malformed Beam rows as errors")
    func loaderErrors() throws {
        #expect(throws: SharedRustDylib.Missing.self) { try SharedRustDylib(url: URL(fileURLWithPath: "/usr/lib/libSystem.B.dylib")) }
        #expect(throws: SharedRustDylib.Missing.self) { try SharedRustDylib(url: URL(fileURLWithPath: "/nonexistent.dylib")) }
        for json in ["", "[[]]", "[[[5]]]", #"[[[5], "x"]]"#, #"[["5", "0"]]"#] {
            #expect(throws: (any Error).self, "\(json)") { try RustProviders.beamRows(Data(json.utf8)) }
        }
        let rows = try RustProviders.beamRows(Data(#"[[[5, 6], "\#((-Double.infinity).bitPattern)"]]"#.utf8))
        #expect(rows.map(\.ids) == [[5, 6]] && rows.map(\.score) == [-.infinity])
    }
}
