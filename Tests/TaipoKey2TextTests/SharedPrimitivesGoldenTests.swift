import Foundation
import Testing
@testable import TaipoCore
@testable import TaipoKey2Text

// Spec 070: the Swift runner of `contracts/shared-primitives-golden/*.json`. The Rust runner
// (`linux/rust/taipo-core/tests/shared_primitives_golden.rs`) reads the same files.
// TAIPO_GOLDEN_REGEN=1 writes the expectations again from the Swift code.

/// The switches are process-wide, so every test that depends on them runs inside this one serialized suite.
@Suite(.serialized) struct SharedPrimitives {}

let sharedPrimitivesRepoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

typealias GoldenCase = [String: Any]

/// Scores and log-probabilities may differ in the last bits between math libraries (`pow`, `exp`, `log`).
/// An infinity matches only itself, and NaN matches nothing.
func scoresMatch(_ a: Double, _ b: Double) -> Bool {
    if a == b { return true }
    guard a.isFinite, b.isFinite else { return false }
    return abs(a - b) <= 1e-12 * max(1, abs(a), abs(b))
}

/// Strings compare as UTF-8: Swift `==` would accept a composed and a decomposed `é` as equal.
private func goldenMatch(_ a: Any?, _ b: Any?) -> Bool {
    switch (a, b) {
    case let (a as String, b as String): return Array(a.utf8) == Array(b.utf8)
    case let (a as NSNumber, b as NSNumber): return scoresMatch(a.doubleValue, b.doubleValue)
    case let (a as [Any], b as [Any]): return a.count == b.count && zip(a, b).allSatisfy { goldenMatch($0, $1) }
    case let (a as GoldenCase, b as GoldenCase):
        return a.count == b.count && a.allSatisfy { goldenMatch($0.value, b[$0.key]) }
    default: return a is NSNull && b is NSNull
    }
}

func goldenFloat(_ v: Any) -> Float {
    (v as? NSNumber)?.floatValue ?? ["nan": Float.nan, "inf": .infinity, "-inf": -.infinity][v as! String]!
}

/// JSON has no infinity or NaN.
private func goldenNumber(_ v: Double) -> Any {
    v.isFinite ? v : v.isNaN ? "nan" : v < 0 ? "-inf" : "inf"
}

/// A network whose logits depend only on the position and the last token: `logits[position][last token][next token]`.
struct TableNetwork: Key2TextNetwork {
    let logits: [Float], steps: Int, vocab: Int, beam: Int, batched: Bool

    var config: Key2TextConfig {
        Key2TextConfig(encLen: 160, cacheLen: steps, decLayers: 1, nHeads: 1, dModel: 1, outVocabSize: vocab, variant: "table")
    }

    func row(_ token: Int, _ position: Int) -> ArraySlice<Float> {
        let start = (position * vocab + token) * vocab
        return logits[start ..< start + vocab]
    }

    struct Pass: Key2TextDecoding {
        let net: TableNetwork
        func next(token: Int, position: Int) throws -> Int {
            net.row(token, position).withUnsafeBufferPointer { Key2TextLogitScoring.best($0) }
        }
        func nextTopK(token: Int, position: Int, topK: Int) throws -> [Key2TextTokenScore] {
            net.row(token, position).withUnsafeBufferPointer { Key2TextLogitScoring.topK($0, k: topK) }
        }
    }

    struct BatchedPass: Key2TextBatchedDecoding {
        let net: TableNetwork
        var batchSize: Int { net.beam }
        func stepBatch(tokens: [Int], parentIndices: [Int], position: Int, topK: Int) throws -> [[Key2TextTokenScore]] {
            try tokens.map { try Pass(net: net).nextTopK(token: $0, position: position, topK: topK) }
        }
    }

    func start(keyIDs: [Int32]) throws -> any Key2TextDecoding { Pass(net: self) }
    func startBatched(keyIDs: [Int32]) throws -> (any Key2TextBatchedDecoding)? { batched ? BatchedPass(net: self) : nil }

    /// The production Beam loop of `Key2TextConverter` over this table.
    func beams(alpha: Double) throws -> [(ids: [Int], score: Double)] {
        let converter = Key2TextConverter(network: self, tokenizer: KeyTokenizer(charToID: [:], bos: 1, eos: 2),
                                          decoder: ByteLevelDecoder(tokens: []))
        return try converter.decodeBeamIDs("", options: .init(beamSize: beam, lengthPenaltyAlpha: alpha))
    }
}

struct SharedPrimitivesGolden {
    let file: String
    private let root: GoldenCase
    private var url: URL { sharedPrimitivesRepoRoot.appendingPathComponent("contracts/shared-primitives-golden/\(file).json") }

    init(_ file: String) throws {
        self.file = file
        let url = sharedPrimitivesRepoRoot.appendingPathComponent("contracts/shared-primitives-golden/\(file).json")
        root = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! GoldenCase
    }

    /// Runs every section of the file; a section without a runner fails. Returns the number of cases.
    @discardableResult
    func check(_ sections: [String: (GoldenCase) throws -> Any]) throws -> Int {
        let stored = root.filter { ($0.value as? [GoldenCase]) != nil }
        #expect(Set(stored.keys) == Set(sections.keys))
        var count = 0
        for (name, run) in sections {
            for (i, c) in (stored[name] as! [GoldenCase]).enumerated() {
                let got = try run(c)
                #expect(goldenMatch(got, c["expect"]), "\(file) \(name)[\(i)] got \(got) want \(c["expect"] ?? "nothing")")
                count += 1
            }
        }
        return count
    }

    func regenerate(_ sections: [String: (GoldenCase) throws -> Any]) throws {
        func json(_ v: Any) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
            // Control characters and characters newer than Unicode 13 stay escaped, so that scripts/public_leak_gate.py
            // reads the files as plain text with any supported Python.
            return String(decoding: data, as: UTF8.self).unicodeScalars.map { c in
                let plain = c.properties.generalCategory != .control && (c.properties.age?.major ?? .max) <= 13
                return plain || c == "\n" ? String(c) : c.utf16.map { String(format: "\\u%04x", $0) }.joined()
            }.joined()
        }
        var members: [String] = []
        for key in root.keys.sorted() {
            if let run = sections[key] {
                let rows = try (root[key] as! [GoldenCase]).map { c -> String in
                    var c = c
                    c["expect"] = try run(c)
                    return try json(c)
                }
                members.append("\(try json(key)): [\n\(rows.joined(separator: ",\n"))\n]")
            } else {
                members.append("\(try json(key)): \(try json(root[key]!))")
            }
        }
        try Data("{\n\(members.joined(separator: ",\n"))\n}\n".utf8).write(to: url)
    }

    // MARK: - Runners (the production entry points)

    static var digitGuard: [String: (GoldenCase) throws -> Any] { [
        "protected": { PureDigitVerbatimGuard.isProtected($0["keys"] as! String) },
    ] }

    /// Creates the tokenizer, decoder and encoder, so a caller that tests Rust turns the switch on first.
    func codec() -> [String: (GoldenCase) throws -> Any] {
        let special = root["special_ids"] as! [String: Int]
        let chars = root["char_to_id"] as! [String: Int]
        let tokenizer = KeyTokenizer(
            charToID: Dictionary(uniqueKeysWithValues: chars.map { (Character($0.key), Int32($0.value)) }),
            bos: Int32(special["bos"]!), eos: Int32(special["eos"]!), pad: Int32(special["pad"]!), unk: Int32(special["unk"]!),
            macID: special["mac"].map { Int32($0) }, iosID: special["ios"].map { Int32($0) }
        )
        let tokens = (root["tokens"] as! [Any]).map { $0 as? String }
        let decoder = ByteLevelDecoder(tokens: tokens)
        let encoder = ByteLevelBPEEncoder(
            vocab: Dictionary(uniqueKeysWithValues: tokens.enumerated().compactMap { i, t in t.map { ($0, i) } }),
            merges: (root["merges"] as! [[String]]).map { ($0[0], $0[1]) }
        )
        let encodeKeys: (GoldenCase) throws -> Any = { c in
            do {
                let domain = tokenizer.domainID(for: Key2TextDomainPrefix(rawValue: c["domain"] as! String)!)
                return try tokenizer.encode(c["keys"] as! String, encLen: c["enc_len"] as! Int, domainID: domain).map { Int($0) }
            } catch let Key2TextError.tooManyKeys(n) {
                return "tooManyKeys(\(n))"
            } catch Key2TextError.unsupportedKey {
                return "unsupportedKey"
            }
        }
        return [
            "encode_keys": encodeKeys,
            "encode_keys_swift_only": encodeKeys,
            "soft_keys": { c in
                let soft = Key2TextSoftKey(keys: Array(c["keys"] as! String), probabilities: (c["probs"] as! [Any]).map(goldenFloat), fallbackKey: "~")
                let e = tokenizer.encodeSoftKey(soft, fallbackID: Int32(c["fallback_id"] as! Int))
                return ["candidates": soft.candidates.map { [String($0.key), Double($0.probability)] as [Any] },
                        "ids": [e.id0, e.id1, e.id2].map { Int($0) }, "probs": [e.prob0, e.prob1, e.prob2].map { Double($0) }] as GoldenCase
            },
            "decode": { decoder.decode($0["ids"] as! [Int]) },
            "pretokenize": { ByteLevelBPEEncoder.pretokenize($0["text"] as! String) },
            "bpe_encode": { encoder.encode($0["text"] as! String) ?? NSNull() as Any },
        ]
    }

    static var scoring: [String: (GoldenCase) throws -> Any] { [
        "topk": { c in
            let logits = (c["logits"] as! [Any]).map(goldenFloat)
            return logits.withUnsafeBufferPointer { p in
                ["best": Key2TextLogitScoring.best(p),
                 "top": Key2TextLogitScoring.topK(p, k: c["k"] as! Int).map { [$0.id, goldenNumber($0.logProb)] }] as GoldenCase
            }
        },
        "beam": { c in
            func run(_ batched: Bool) throws -> [Any] {
                let net = TableNetwork(logits: (c["logits"] as! [Any]).map(goldenFloat), steps: c["steps"] as! Int,
                                       vocab: c["vocab"] as! Int, beam: c["beam"] as! Int, batched: batched)
                return try net.beams(alpha: (c["alpha"] as! NSNumber).doubleValue).map { [$0.ids, goldenNumber($0.score)] }
            }
            let sequential = try run(false)
            #expect(goldenMatch(sequential, try run(true)))
            return sequential
        },
        "loose": { Key2TextScoring.looseCompact($0["text"] as! String) },
        "strict": { c in
            let text = c["text"] as! String
            return ["nfc": text.precomposedStringWithCanonicalMapping, "cased": Key2TextScoring.strictNormalize(text),
                    "uncased": Key2TextScoring.strictNormalize(text, caseSensitive: false)]
        },
        "english": { c in
            let english = c["english"] as! [String], got = c["got"] as! String
            func count(_ caseSensitive: Bool) -> [Int] {
                // A segment in another language never counts.
                let segments = [Key2TextEvalSegment(text: "API", lang: "zh", keys: "")] + english.map { Key2TextEvalSegment(text: $0, lang: "en", keys: "") }
                let r = Key2TextScoring.countEnglishIntact(segments: segments, got: got, caseSensitive: caseSensitive)
                return [r.intact, r.total]
            }
            return ["english_nfc": english.map(\.precomposedStringWithCanonicalMapping), "got_nfc": got.precomposedStringWithCanonicalMapping,
                    "cased": count(true), "uncased": count(false)] as GoldenCase
        },
        "clauses": { c in clausesJSON((c["segments"] as! [[String]]).map { Key2TextEvalSegment(text: $0[0], lang: $0[1], keys: $0[2]) }) },
    ] }

    static func clausesJSON(_ segments: [Key2TextEvalSegment]) -> GoldenCase {
        ["direct": Key2TextScoring.directKeys(segments), "pieces": Key2TextScoring.clausePieces(segments).map {
            switch $0 {
            case let .model(keys): ["model", keys]
            case let .verbatim(text): ["verbatim", text]
            }
        }]
    }

    /// Replays all three files. Returns the number of cases.
    static func replayAll() throws -> Int {
        let codec = try SharedPrimitivesGolden("key-codec")
        return try SharedPrimitivesGolden("digit-guard").check(digitGuard) + codec.check(codec.codec())
            + SharedPrimitivesGolden("scoring").check(scoring)
    }
}

extension SharedPrimitives {
    /// The Swift code against one file, with every switch off.
    private func golden(_ file: String, atLeast: Int, _ sections: (SharedPrimitivesGolden) -> [String: (GoldenCase) throws -> Any]) throws {
        #expect(!SharedRustDigitGuard.isEnabled && !SharedRustKey2Text.codec.isEnabled && !SharedRustKey2Text.scoring.isEnabled)
        var golden = try SharedPrimitivesGolden(file)
        if ProcessInfo.processInfo.environment["TAIPO_GOLDEN_REGEN"] == "1" {
            try golden.regenerate(sections(golden))
            golden = try SharedPrimitivesGolden(file)
        }
        #expect(try golden.check(sections(golden)) >= atLeast)
    }

    @Test("SH1: the Swift digit guard matches digit-guard.json")
    func digitGuardGolden() throws {
        try golden("digit-guard", atLeast: 280) { _ in SharedPrimitivesGolden.digitGuard }
    }

    @Test("SH2: the Swift key tokenizer, byte-level decoder and BPE encoder match key-codec.json")
    func codecGolden() throws {
        try golden("key-codec", atLeast: 570) { $0.codec() }
    }

    @Test("SH3: the Swift top-k, Beam loop and text scoring match scoring.json")
    func scoringGolden() throws {
        try golden("scoring", atLeast: 410) { _ in SharedPrimitivesGolden.scoring }
    }
}
