import Foundation

/// Spec 043 Behavior 2: turns output ids into text, like the Hugging Face `ByteLevel` decoder with
/// `skip_special_tokens`. Only decoding is needed: the model never reads output tokens from the IME.
public struct ByteLevelDecoder: Sendable {
    /// Byte sequence of each id; `nil` for special tokens, which are skipped.
    let bytesByID: [[UInt8]?]
    /// Spec 070: set when `SharedRustKey2Text.codec` was on at creation; used only while that provider stays installed.
    private let rust: SharedRustBinding<any SharedRustDecoder>?

    public init(tokens: [String?]) {
        rust = SharedRustKey2Text.codec.bind { $0.makeDecoder(tokens: tokens) }
        let table = Self.unicodeToByte
        bytesByID = tokens.map { token in
            token.map { text in
                var bytes: [UInt8] = []
                for scalar in text.unicodeScalars {
                    if let byte = table[scalar] {
                        bytes.append(byte)
                    } else {
                        bytes.append(contentsOf: Array(String(scalar).utf8))
                    }
                }
                return bytes
            }
        }
    }

    struct File: Decodable {
        struct Added: Decodable {
            let id: Int
            let special: Bool
        }
        struct Model: Decodable {
            let vocab: [String: Int]
        }
        let added_tokens: [Added]
        let model: Model
    }

    public static func load(_ url: URL, vocabSize: Int) throws -> ByteLevelDecoder {
        guard let file = try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)) else {
            throw Key2TextError.badModelFiles
        }
        var tokens = [String?](repeating: nil, count: vocabSize)
        for (token, id) in file.model.vocab where id >= 0 && id < vocabSize {
            tokens[id] = token
        }
        for added in file.added_tokens where added.special && added.id < vocabSize {
            tokens[added.id] = nil
        }
        return ByteLevelDecoder(tokens: tokens)
    }

    /// Invalid UTF-8 becomes U+FFFD, as in the Hugging Face decoder (`errors="replace"`).
    public func decode(_ ids: [Int]) -> String {
        if let rust = SharedRustKey2Text.codec.active(rust), let text = rust.decode(ids) { return text }
        var bytes: [UInt8] = []
        for id in ids where id >= 0 && id < bytesByID.count {
            if let piece = bytesByID[id] { bytes.append(contentsOf: piece) }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Merge step scores across UTF-8 pieces and retain them through whitespace-only output repairs.
    func characterMargins(for ids: [Int], margins: [Float], raw: String, shown: String) -> [Float] {
        guard !margins.isEmpty, ids.count == margins.count, !raw.contains("\u{FFFD}"),
              raw.filter({ !$0.isWhitespace }) == shown.filter({ !$0.isWhitespace }) else { return [] }

        var bytes: [Float] = []
        for (id, margin) in zip(ids, margins) where bytesByID.indices.contains(id) {
            if let piece = bytesByID[id] { bytes.append(contentsOf: repeatElement(margin, count: piece.count)) }
        }
        var offset = 0
        return raw.compactMap { character in
            let end = offset + String(character).utf8.count
            defer { offset = end }
            guard !character.isWhitespace else { return nil }
            return bytes[offset..<end].min()
        }
    }

    /// GPT-2 `bytes_to_unicode`, inverted: printable bytes map to themselves, the other 68 bytes
    /// map to U+0100 and up.
    static let unicodeToByte: [Unicode.Scalar: UInt8] = {
        var printable = Array(UInt32(0x21) ... 0x7E) + Array(UInt32(0xA1) ... 0xAC) + Array(UInt32(0xAE) ... 0xFF)
        let kept = Set(printable)
        var scalars = printable
        var next: UInt32 = 0
        for byte in UInt32(0) ... 255 where !kept.contains(byte) {
            printable.append(byte)
            scalars.append(256 + next)
            next += 1
        }
        var table: [Unicode.Scalar: UInt8] = [:]
        for (byte, scalar) in zip(printable, scalars) {
            table[Unicode.Scalar(scalar)!] = UInt8(byte)
        }
        return table
    }()
}
