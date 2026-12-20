import Foundation

/// Spec 051 Behavior 12: output text → output token ids, the inverse of `ByteLevelDecoder`.
///
/// Matches `output_tokenizer.json` (Hugging Face `tokenizers` BPE): the pre-tokenizer first isolates
/// every `U+4E00…U+9FFF` character, then applies the GPT-2 ByteLevel regex to the remaining runs;
/// each piece becomes GPT-2 byte symbols merged by rank. No unknown token, no byte fallback, no
/// dropout. Golden ids from `tokenizers` are pinned in `Key2TextPrefixTests` (SE26).
public struct ByteLevelBPEEncoder: Sendable {
    struct Pair: Hashable, Sendable {
        let left: String
        let right: String
    }

    let vocab: [String: Int]
    let ranks: [Pair: Int]
    /// Spec 070: set when `SharedRustKey2Text.codec` was on at creation; used only while that provider stays installed.
    private let rust: SharedRustBinding<any SharedRustBPEEncoder>?

    public init(vocab: [String: Int], merges: [(String, String)]) {
        self.vocab = vocab
        rust = SharedRustKey2Text.codec.bind { $0.makeBPEEncoder(vocab: vocab, merges: merges) }
        var ranks: [Pair: Int] = [:]
        ranks.reserveCapacity(merges.count)
        for (rank, merge) in merges.enumerated() where ranks[Pair(left: merge.0, right: merge.1)] == nil {
            ranks[Pair(left: merge.0, right: merge.1)] = rank
        }
        self.ranks = ranks
    }

    struct File: Decodable {
        struct Model: Decodable {
            let vocab: [String: Int]
            let merges: [Merge]
        }
        /// `tokenizers` ≥ 0.20 writes `["a", "b"]`; older versions write `"a b"`.
        struct Merge: Decodable {
            let pair: (String, String)
            init(from decoder: Swift.Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let parts = try? container.decode([String].self), parts.count == 2 {
                    pair = (parts[0], parts[1])
                } else {
                    let text = try container.decode(String.self)
                    let parts = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                    guard parts.count == 2 else {
                        throw DecodingError.dataCorruptedError(in: container, debugDescription: "bad merge")
                    }
                    pair = (String(parts[0]), String(parts[1]))
                }
            }
        }
        let model: Model
    }

    public static func load(_ url: URL) throws -> ByteLevelBPEEncoder {
        guard let file = try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)) else {
            throw Key2TextError.badModelFiles
        }
        return ByteLevelBPEEncoder(vocab: file.model.vocab, merges: file.model.merges.map(\.pair))
    }

    /// The token ids of `text`; `nil` when `text` is empty or a piece has no vocabulary entry.
    public func encode(_ text: String) -> [Int]? {
        if let rust = SharedRustKey2Text.codec.active(rust), let ids = rust.encode(text) { return ids }
        guard !text.isEmpty else { return nil }
        var ids: [Int] = []
        for piece in Self.pretokenize(text) {
            guard let pieceIDs = encodePiece(piece) else { return nil }
            ids.append(contentsOf: pieceIDs)
        }
        return ids.isEmpty ? nil : ids
    }

    private func encodePiece(_ piece: String) -> [Int]? {
        let table = Self.byteToUnicode
        var symbols = piece.utf8.map { String(table[Int($0)]) }
        while symbols.count > 1 {
            var best: (rank: Int, index: Int)?
            for i in 0 ..< (symbols.count - 1) {
                if let rank = ranks[Pair(left: symbols[i], right: symbols[i + 1])], best == nil || rank < best!.rank {
                    best = (rank, i)
                }
            }
            guard let best else { break }
            let left = symbols[best.index], right = symbols[best.index + 1]
            var merged: [String] = []
            merged.reserveCapacity(symbols.count)
            var i = 0
            while i < symbols.count {
                if i < symbols.count - 1, symbols[i] == left, symbols[i + 1] == right {
                    merged.append(left + right)
                    i += 2
                } else {
                    merged.append(symbols[i])
                    i += 1
                }
            }
            symbols = merged
        }
        var ids: [Int] = []
        ids.reserveCapacity(symbols.count)
        for symbol in symbols {
            guard let id = vocab[symbol] else { return nil }
            ids.append(id)
        }
        return ids
    }

    // MARK: - Pre-tokenizer

    /// GPT-2 ByteLevel split (`use_regex: true`).
    static let gpt2Pattern = try! NSRegularExpression(
        pattern: #"'s|'t|'re|'ve|'m|'ll|'d| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#
    )

    static func isIsolatedCJK(_ scalar: Unicode.Scalar) -> Bool {
        (0x4E00 ... 0x9FFF).contains(scalar.value)
    }

    static func pretokenize(_ text: String) -> [String] {
        var pieces: [String] = []
        var run = String.UnicodeScalarView()
        func flush() {
            guard !run.isEmpty else { return }
            let chunk = String(run)
            let ns = chunk as NSString
            for match in gpt2Pattern.matches(in: chunk, range: NSRange(location: 0, length: ns.length)) {
                pieces.append(ns.substring(with: match.range))
            }
            run = String.UnicodeScalarView()
        }
        for scalar in text.unicodeScalars {
            if isIsolatedCJK(scalar) {
                flush()
                pieces.append(String(scalar))
            } else {
                run.append(scalar)
            }
        }
        flush()
        return pieces
    }

    /// GPT-2 `bytes_to_unicode`: byte → symbol.
    static let byteToUnicode: [Character] = {
        var table = [Character](repeating: " ", count: 256)
        for (scalar, byte) in ByteLevelDecoder.unicodeToByte {
            table[Int(byte)] = Character(scalar)
        }
        return table
    }()
}
