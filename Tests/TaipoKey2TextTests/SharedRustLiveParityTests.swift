import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoKey2Text

// Spec 070: the Swift code against the compiled Rust library, on fixed and seeded random inputs.
// Build the library first: scripts/shared-primitives-rust.sh (the tests are skipped without it).

/// SplitMix64: the same inputs on every run.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func string(_ pool: [String], _ length: ClosedRange<Int>) -> String {
        (0 ..< Int.random(in: length, using: &self)).map { _ in pool.randomElement(using: &self)! }.joined()
    }
}

/// Other suites may run at the same time and ask Rust too, so the tests check `answers` as a lower bound.
/// Runs `body` with every switch off, then with all of them on, and returns both answers.
private func both<T>(_ body: () throws -> T) throws -> (swift: T, rust: T, answers: RustAnswers) {
    resetSharedRust()
    let swift = try body()
    let providers = try RustProviders.enableAll()
    defer { resetSharedRust() }
    return (swift, try body(), providers.answers)
}

/// Byte-equal: Swift `==` on strings would hide a different normalization.
private func expectSame(_ swift: [String], _ rust: [String], _ inputs: [String]) {
    #expect(swift.count == rust.count)
    for (input, (a, b)) in zip(inputs, zip(swift, rust)) where Array(a.utf8) != Array(b.utf8) {
        let (a, b) = (Array(a.unicodeScalars), Array(b.unicodeScalars))
        let at = zip(a, b).enumerated().first { $1.0 != $1.1 }?.offset ?? min(a.count, b.count)
        Issue.record("scalar \(at): swift \(a.dropFirst(at).prefix(4)) rust \(b.dropFirst(at).prefix(4)), input \(input.prefix(20).debugDescription)")
    }
}

/// Every scalar of the planes that hold characters, in strings of 2,048.
private func scalarChunks(where included: (Unicode.Scalar) -> Bool = { _ in true }, _ around: (Character) -> String) -> [String] {
    let scalars = (Array(UInt32(0) ..< 0x40000) + Array(UInt32(0xE0000) ..< 0xE1000)).compactMap(Unicode.Scalar.init).filter(included)
    return stride(from: 0, to: scalars.count, by: 2048).map { start in
        scalars[start ..< min(start + 2048, scalars.count)].map { around(Character($0)) }.joined()
    }
}

private let mixedPool = ["a", "B", "ß", "İ", "Σ", " ", " ", "  ", "\t", "\n", "\r\n", "\u{3000}", "\u{A0}", "\u{85}", "\u{B}", "\u{200B}", "\u{FEFF}", "\0",
                         "'", "'s", "'ll", "'re", "，", "！", "Ａ", "ｚ", ".", "-", "_", "1", "2024", "Ⅷ", "½", "\u{301}", "é", "e\u{301}", "\u{903}",
                         "你", "好", "我要", "meeting", "Kafka", " the", "ㄅ", "ˇ", "😀", "👩‍👩‍👧", "𠀀", "\u{9FFF}", "\u{A000}", "\u{212A}", "v1.2"]

extension SharedPrimitives {
    @Suite(.enabled(if: SharedRustDylib.shouldRun, "run scripts/shared-primitives-rust.sh first"))
    struct LiveRust {
        @Test("SH5: the golden files pass with every switch on")
        func goldenThroughRust() throws {
            let rust = try RustProviders.enableAll()
            defer { resetSharedRust() }
            #expect(try SharedPrimitivesGolden.replayAll() > 800)
            for name in ["digits", "encodeKeys", "encodeSoftKey", "decode", "bpe", "topK", "best", "loose", "strict", "english"] {
                #expect(rust.answers[name] > 30, "\(name) \(rust.answers[name])")
            }
        }

        @Test("SH6: digit guard, every string of up to 4 keys over 0-9 and '-', and 20,000 random ones")
        func digits() throws {
            var inputs = [""], last = [""]
            for _ in 0 ..< 4 {
                last = last.flatMap { s in "0123456789-".map { s + String($0) } }
                inputs += last
            }
            var rng = Seeded(state: 70)
            let digits = "0123456789".map(String.init), hyphenated = digits + ["-"]
            let syllables = PureDigitVerbatimGuard.pureDigitZhuyinSyllables.sorted() + ["-3", "-4", "-6"]
            for i in 0 ..< 20_000 {
                let next = switch i % 4 {
                case 0: rng.string(digits, 5 ... 24)
                case 1: rng.string(hyphenated, 5 ... 24)
                case 2: rng.string(syllables, 1 ... 8) + rng.string(hyphenated, 0 ... 2)
                default: rng.string(hyphenated + ["a", " ", "\0", "٣", "１", "ㄅ", "é", "\r\n"], 1 ... 12)
                }
                inputs.append(next)
            }
            let r = try both { inputs.map { PureDigitVerbatimGuard.isProtected($0) } }
            #expect(zip(inputs, zip(r.swift, r.rust)).filter { $1.0 != $1.1 }.map(\.0) == [])
            #expect(r.answers["digits"] >= inputs.count)
            #expect(r.swift.filter { $0 }.count > 5_000 && r.swift.filter { !$0 }.count > 5_000)
        }

        private static let tokenizer = KeyTokenizer(
            charToID: Dictionary(uniqueKeysWithValues: (32 ..< 127).map { (Character(Unicode.Scalar($0)), Int32($0) - 28) }),
            bos: 1, eos: 2, macID: 100, iosID: 101)

        @Test("SH7: key encoding and soft keys, 6,000 random inputs, same ids or same error")
        func keys() throws {
            var rng = Seeded(state: 71)
            let ascii = (32 ..< 127).map { String(Character(Unicode.Scalar($0))) }
            let odd = ascii + ["\r\n", "\r", "\n", "\0", "\u{7F}", "é", "e\u{301}", "ㄅ", "👩‍👩‍👧"]
            let inputs = (0 ..< 4_000).map { i in
                (keys: rng.string(i % 4 == 0 ? odd : ascii, 0 ... 40), encLen: i % 3 == 0 ? Int.random(in: -2 ... 40, using: &rng) : 160,
                 domain: Key2TextDomainPrefix.allCases.randomElement(using: &rng)!)
            }
            let encoded = try both {
                inputs.map { c in
                    Result { try Self.tokenizer.encode(c.keys, encLen: c.encLen, domainID: Self.tokenizer.domainID(for: c.domain)) }
                        .mapError { $0 as! Key2TextError }
                }
            }
            #expect(encoded.swift == encoded.rust)
            let accepted = encoded.swift.filter { (try? $0.get()) != nil }.count
            #expect(encoded.answers["encodeKeys"] >= accepted && accepted > 2_000)

            let letters = Array("asdfqwerㄅㄆ")
            let soft = (0 ..< 2_000).map { _ in
                Key2TextSoftKey(keys: (0 ..< 4).map { _ in letters.randomElement(using: &rng)! },
                                probabilities: (0 ..< 4).map { _ in [Float.nan, 0, -1, .random(in: 0 ... 1, using: &rng), .random(in: 0 ... 1e-30, using: &rng)].randomElement(using: &rng)! },
                                fallbackKey: "z")
            }
            let mixed = try both { soft.map { Self.tokenizer.encodeSoftKey($0, fallbackID: 9) } }
            #expect(mixed.swift == mixed.rust)
            #expect(mixed.answers["encodeSoftKey"] >= soft.count)
        }

        /// The 256 byte symbols, a few merges that cross character borders, and an output token outside the byte alphabet.
        private static let vocabulary: (tokens: [String?], merges: [(String, String)]) = {
            let byte = ByteLevelBPEEncoder.byteToUnicode.map(String.init)
            let words = ["meeting", " the", "Kafka", "你", "好", "我", "'ll", "  ", "é", "2024"]
            var merges: [(String, String)] = [], tokens: [String?] = [nil, nil, nil, nil, nil] + byte.filter { $0 != byte[0] } + ["中"]
            for word in words {
                var left = byte[Int(Array(word.utf8)[0])]
                for b in word.utf8.dropFirst() {
                    merges.append((left, byte[Int(b)]))
                    left += byte[Int(b)]
                    tokens.append(left)
                }
            }
            return (tokens, merges)
        }()

        private static func tables() -> (ByteLevelDecoder, ByteLevelBPEEncoder) {
            let (tokens, merges) = vocabulary
            let ids = tokens.enumerated().compactMap { i, t in t.map { ($0, i) } }
            return (ByteLevelDecoder(tokens: tokens), ByteLevelBPEEncoder(vocab: Dictionary(ids, uniquingKeysWith: { a, _ in a }), merges: merges))
        }

        @Test("SH8: byte-level decoding of 6,000 random byte strings, valid and broken UTF-8")
        func decode() throws {
            var rng = Seeded(state: 72)
            let edge: [UInt8] = [0x00, 0x41, 0x7F, 0x80, 0x8F, 0x90, 0x9F, 0xA0, 0xAD, 0xBF, 0xC0, 0xC1, 0xC2, 0xDF, 0xE0, 0xE4, 0xED, 0xEF, 0xF0, 0xF4, 0xF5, 0xFF]
            let byte = ByteLevelBPEEncoder.byteToUnicode.map { String($0) }
            // Token id = byte, so a list of ids is any byte string.
            let inputs = (0 ..< 6_000).map { i in
                (0 ..< Int.random(in: 0 ... 10, using: &rng)).map { _ in
                    i % 3 == 0 ? Int.random(in: -2 ... 258, using: &rng) : Int(edge.randomElement(using: &rng)!)
                }
            }
            let r = try both {
                let decoder = ByteLevelDecoder(tokens: byte)
                return inputs.map { decoder.decode($0) }
            }
            expectSame(r.swift, r.rust, inputs.map { "\($0)" })
            #expect(r.answers["decode"] >= inputs.count)
            #expect(r.swift.filter { $0.contains("\u{FFFD}") }.count > 1_000)
        }

        @Test("SH9: the pre-tokenizer on every character and on 4,000 random texts")
        func pretokenize() throws {
            let rust = RustProviders(lib: try SharedRustDylib())
            var rng = Seeded(state: 73)
            let texts = scalarChunks { "a\($0)\($0)1\($0)! \($0)" } + (0 ..< 4_000).map { _ in rng.string(mixedPool, 0 ... 14) }
            for text in texts {
                let (swift, port) = (ByteLevelBPEEncoder.pretokenize(text), try rust.pretokenize(text))
                #expect(swift.count == port.count, "\(text.prefix(20).debugDescription)")
                expectSame(swift, port, swift)
            }
        }

        @Test("SH10: BPE ids of 4,000 random texts; decoding them gives the text back")
        func bpe() throws {
            var rng = Seeded(state: 74)
            let texts = (0 ..< 4_000).map { _ in rng.string(mixedPool, 0 ... 14) }
            let r = try both { () -> (ids: [[Int]?], back: [String]) in
                let (decoder, encoder) = Self.tables()
                let ids = texts.map { encoder.encode($0) }
                return (ids, ids.map { decoder.decode($0 ?? []) })
            }
            #expect(r.swift.ids == r.rust.ids)
            expectSame(r.swift.back, r.rust.back, texts)
            #expect(r.answers["bpe"] >= texts.count)
            // NUL is the only byte without a token here.
            let clean = texts.indices.filter { !texts[$0].isEmpty && !texts[$0].utf8.contains(0) }
            #expect(clean.allSatisfy { Array(r.swift.back[$0].utf8) == Array(texts[$0].utf8) } && clean.count > 2_500)
        }

        @Test("SH11: top-k and greedy choice on 4,000 random logit rows, bit for bit")
        func logits() throws {
            var rng = Seeded(state: 75)
            let rows = (0 ..< 4_000).map { i -> (logits: [Float16], k: Int) in
                let odd: [Float16] = [.nan, .infinity, -.infinity, 0, -0.0]
                return ((0 ..< Int.random(in: 0 ... (i % 40 == 0 ? 12_288 : 40), using: &rng)).map { _ in
                    i % 2 == 0 && Int.random(in: 0 ..< 12, using: &rng) == 0 ? odd.randomElement(using: &rng)!
                        : Float16(Int.random(in: -400 ... 400, using: &rng)) / [1, 16, 64].randomElement(using: &rng)!
                }, Int.random(in: 0 ... 16, using: &rng))
            }
            let r = try both { rows.map { row in row.logits.withUnsafeBufferPointer { p in
                [UInt64(Key2TextLogitScoring.best(p))]
                    + Key2TextLogitScoring.topK(p, k: row.k).flatMap { [UInt64($0.id), $0.logProb.bitPattern] }
            } } }
            #expect(r.swift == r.rust)
            #expect(r.answers["topK"] >= rows.count && r.answers["best"] >= rows.count)
        }

        @Test("SH12: the Key2TextConverter Beam loop and the Rust Beam loop on 1,500 random tables")
        func beam() throws {
            let rust = RustProviders(lib: try SharedRustDylib())
            var rng = Seeded(state: 76)
            var inexact = 0, infinite = 0, stoppedEarly = 0
            for i in 0 ..< 1_500 {
                let vocab = Int.random(in: 5 ... 14, using: &rng), steps = Int.random(in: 1 ... 10, using: &rng)
                let spread = [2, 30, 300].randomElement(using: &rng)!
                let net = TableNetwork(
                    logits: (0 ..< steps * vocab * vocab).map { _ in
                        Int.random(in: 0 ..< 60, using: &rng) == 0 ? [Float.nan, -.infinity].randomElement(using: &rng)!
                            : Float(Int.random(in: -spread ... spread, using: &rng)) / 16
                    },
                    steps: steps, vocab: vocab, beam: Int.random(in: 2 ... 4, using: &rng), batched: i % 2 == 0)
                let alpha = [1.2, 1.2, 0, 0.5, 2, -1].randomElement(using: &rng)!
                let (swift, port) = (try net.beams(alpha: alpha), try rust.beams(net, alpha: alpha))
                #expect(swift.map(\.ids) == port.map(\.ids), "table \(i)")
                for (a, b) in zip(swift, port) {
                    #expect(scoresMatch(a.score, b.score), "table \(i): \(a.score) \(b.score)")
                    if a.score != b.score { inexact += 1 }
                    if a.score.isInfinite { infinite += 1 }
                }
                if swift.allSatisfy({ $0.ids.count < steps }) { stoppedEarly += 1 }
            }
            #expect(inexact == 0) // same machine, same math library
            #expect(infinite > 0)
            #expect(stoppedEarly > 100)
        }

        @Test("SH13: evaluation text scoring on every character and on 4,000 random texts")
        func textScoring() throws {
            var rng = Seeded(state: 77)
            // Lowercase tables follow the Unicode version of each toolchain: Rust 1.93 has 28 capital letters of Unicode 17
            // that the Swift library does not know yet. `age` is nil for a character Swift does not know.
            let known: (Unicode.Scalar) -> Bool = { $0.properties.age != nil }
            let texts = scalarChunks(where: known) { "a \($0) b\($0)" } + scalarChunks { " \($0) " }.prefix(4) + (0 ..< 4_000).map { _ in rng.string(mixedPool, 0 ... 12) }
            for run in [{ Key2TextScoring.looseCompact($0) }, { Key2TextScoring.strictNormalize($0) },
                        { Key2TextScoring.strictNormalize($0, caseSensitive: false) }] as [(String) -> String] {
                let r = try both { texts.map(run) }
                expectSame(r.swift, r.rust, texts)
                #expect(r.answers["loose"] + r.answers["strict"] >= texts.count)
            }

            let rust = RustProviders(lib: try SharedRustDylib())
            let cases = (0 ..< 2_000).map { _ in
                (segments: (0 ..< Int.random(in: 0 ... 6, using: &rng)).map { _ in
                    Key2TextEvalSegment(text: rng.string(mixedPool, 0 ... 2), lang: ["en", "zh", "punct"].randomElement(using: &rng)!, keys: rng.string(["su3", "Kafka", ","], 0 ... 2))
                }, got: rng.string(mixedPool, 0 ... 12))
            }
            let counts = try both { cases.flatMap { c in [true, false].map { cased in
                let n = Key2TextScoring.countEnglishIntact(segments: c.segments, got: c.got, caseSensitive: cased)
                return [n.intact, n.total]
            } } }
            #expect(counts.swift == counts.rust)
            #expect(counts.answers["english"] >= cases.count * 2 && counts.swift.contains { $0[0] > 0 })
            for c in cases {
                let (swift, port) = (SharedPrimitivesGolden.clausesJSON(c.segments), try rust.clauses(c.segments))
                expectSame([swift["direct"] as! String] + (swift["pieces"] as! [[String]]).flatMap { $0 },
                           [port.direct] + port.pieces.flatMap { $0 }, [port.direct] + port.pieces.flatMap { $0 })
            }
        }
    }

    /// The shipped tables are not in git, so this runs only where a model folder exists.
    private static let shipped = Key2TextModelFiles.defaultDirectory()

    @Test("SH14: the installed model's tokenizer files give the same ids and text through Rust",
          .enabled(if: SharedRustDylib.shouldRun && FileManager.default.fileExists(atPath: shipped.appendingPathComponent("output_tokenizer.json").path)))
    func shippedTables() throws {
        var rng = Seeded(state: 78)
        let words = mixedPool + ["今天", "下午", "三點", "開會", " pull", " request", "的", "嗎", "？", "broker", "壞了"]
        let texts = (0 ..< 3_000).map { _ in rng.string(words, 0 ... 12) }
        let lists = (0 ..< 3_000).map { _ in (0 ..< 8).map { _ in Int.random(in: -1 ... 12_300, using: &rng) } }
        let keys = (0 ..< 1_000).map { _ in rng.string((32 ..< 127).map { String(Character(Unicode.Scalar($0))) }, 0 ... 60) }
        let file = Self.shipped.appendingPathComponent("output_tokenizer.json")
        let r = try both { () -> (ids: [[Int]?], text: [String], keys: [[Int32]]) in
            let encoder = try ByteLevelBPEEncoder.load(file), decoder = try ByteLevelDecoder.load(file, vocabSize: 12_288)
            let tokenizer = try KeyTokenizer.load(Self.shipped.appendingPathComponent("key_tokenizer.json"))
            return (texts.map { encoder.encode($0) }, lists.map { decoder.decode($0) }, try keys.map { try tokenizer.encode($0, encLen: 160, domainID: tokenizer.macID) })
        }
        #expect(r.swift.ids == r.rust.ids)
        expectSame(r.swift.text, r.rust.text, lists.map { "\($0)" })
        #expect(r.swift.keys == r.rust.keys)
        #expect(r.answers["bpe"] >= texts.count && r.answers["decode"] >= lists.count && r.answers["encodeKeys"] >= keys.count)
    }
}
