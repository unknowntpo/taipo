import Darwin
import Foundation
@testable import TaipoCore
@testable import TaipoKey2Text

// Spec 070: the providers behind the shared Rust switches, over the compiled library of
// `rust/taipo-shared-primitives-ffi`. Tests load it with `dlopen`, so building and testing Taipo never needs Rust.

fileprivate typealias Bytes = UnsafePointer<UInt8>?
fileprivate typealias Owned = UnsafeMutablePointer<UInt8>?
fileprivate typealias OutLen = UnsafeMutablePointer<Int>

final class SharedRustDylib: @unchecked Sendable {
    static let url = ProcessInfo.processInfo.environment["TAIPO_SHARED_RUST_DYLIB"].map { URL(fileURLWithPath: $0) }
        ?? sharedPrimitivesRepoRoot.appendingPathComponent(
            "rust/taipo-shared-primitives-ffi/target/release/libtaipo_shared_primitives_ffi.dylib")

    /// `TAIPO_SHARED_RUST_REQUIRED=1` turns a missing library into a failure instead of skipped tests.
    static var shouldRun: Bool {
        ProcessInfo.processInfo.environment["TAIPO_SHARED_RUST_REQUIRED"] == "1" || FileManager.default.fileExists(atPath: url.path)
    }

    struct Missing: Error { let what: String }

    /// Every C function the tests call.
    enum Symbol: String, CaseIterable {
        case tsp_bytes_free, tsp_is_protected_digits, tsp_encode_keys, tsp_encode_soft_key
        case tsp_decoder_new, tsp_decoder_decode, tsp_decoder_free, tsp_bpe_new, tsp_bpe_encode, tsp_bpe_free, tsp_pretokenize
        case tsp_topk, tsp_argmax, tsp_beam_table, tsp_loose_compact, tsp_strict_normalize, tsp_count_english, tsp_clauses
    }

    private let handle: UnsafeMutableRawPointer
    private let symbols: [Symbol: UnsafeMutableRawPointer]
    private let freeBytes: @convention(c) (Owned, Int) -> Void

    /// Throws unless the library has every `Symbol`, so a later call cannot fail on a missing one.
    init(url: URL = SharedRustDylib.url) throws {
        guard let handle = dlopen(url.path, RTLD_NOW | RTLD_LOCAL) else { throw Missing(what: url.path) }
        var symbols: [Symbol: UnsafeMutableRawPointer] = [:]
        for name in Symbol.allCases {
            guard let p = dlsym(handle, name.rawValue) else {
                dlclose(handle)
                throw Missing(what: name.rawValue)
            }
            symbols[name] = p
        }
        (self.handle, self.symbols) = (handle, symbols)
        freeBytes = unsafeBitCast(symbols[.tsp_bytes_free]!, to: (@convention(c) (Owned, Int) -> Void).self)
    }

    /// Runs after the last `RustProviders.Handle` is freed, because each one keeps the library.
    deinit { dlclose(handle) }

    /// The C function `name` as `F`; the signatures are in `rust/taipo-shared-primitives-ffi/src/lib.rs`.
    func symbol<F>(_ name: Symbol, as type: F.Type = F.self) -> F {
        unsafeBitCast(symbols[name]!, to: type)
    }

    fileprivate func data(_ call: (OutLen) -> UnsafeMutablePointer<UInt8>?) -> Data? {
        var n = 0
        guard let p = call(&n) else { return nil }
        defer { freeBytes(p, n) }
        return Data(bytes: p, count: n)
    }

    fileprivate func text(_ call: (OutLen) -> UnsafeMutablePointer<UInt8>?) -> String? {
        data(call).map { String(decoding: $0, as: UTF8.self) }
    }
}

private extension String {
    func withBytes<R>(_ body: (Bytes, Int) -> R) -> R {
        var copy = self
        return copy.withUTF8 { body($0.baseAddress, $0.count) }
    }
}

private extension Data {
    func withBytes<R>(_ body: (Bytes, Int) -> R) -> R {
        withUnsafeBytes { body($0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }
}

/// Outside the `Int32` range = "no id" for the C functions.
private func wide(_ id: Int32?) -> Int64 { id.map(Int64.init) ?? .min }

/// Counts the answers Rust gave, so a test can prove that it compared Rust and not the Swift fallback.
final class RustAnswers: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    func note<T>(_ name: String, _ answer: T?) -> T? {
        if answer != nil { lock.withLock { counts[name, default: 0] += 1 } }
        return answer
    }
    subscript(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
}

struct RustProviders: SharedRustKeyCodec, SharedRustScoring {
    let lib: SharedRustDylib
    let answers = RustAnswers()

    /// Installs all providers and turns every switch on. Pair it with `resetSharedRust()`.
    static func enableAll() throws -> RustProviders {
        let rust = RustProviders(lib: try SharedRustDylib())
        SharedRustDigitGuard.install { rust.isProtected($0) }
        SharedRustKey2Text.codec.install(rust)
        SharedRustKey2Text.scoring.install(rust)
        SharedRustDigitGuard.isEnabled = true
        SharedRustKey2Text.codec.isEnabled = true
        SharedRustKey2Text.scoring.isEnabled = true
        return rust
    }

    func isProtected(_ keys: String) -> Bool? {
        let f: @convention(c) (Bytes, Int) -> Int32 = lib.symbol(.tsp_is_protected_digits)
        let r = keys.withBytes { f($0, $1) }
        return answers.note("digits", r < 0 ? nil : r == 1)
    }

    // MARK: SharedRustKeyCodec

    func encodeKeys(_ keys: String, asciiIDs: [Int32?], bos: Int32, eos: Int32, domainID: Int32?, encLen: Int) -> [Int32]? {
        let f: @convention(c) (UnsafePointer<Int64>, Int32, Int32, Int64, Bytes, Int, Int64, UnsafeMutablePointer<Int32>, Int) -> Int64
            = lib.symbol(.tsp_encode_keys)
        var out = [Int32](repeating: 0, count: keys.utf8.count + 3)
        let cap = out.count
        let n = keys.withBytes { f(asciiIDs.map(wide), bos, eos, wide(domainID), $0, $1, Int64(encLen), &out, cap) }
        return answers.note("encodeKeys", n < 0 ? nil : Array(out.prefix(Int(n))))
    }

    func encodeSoftKey(_ candidates: [(id: Int32?, probability: Float)], fallbackID: Int32, padID: Int32) -> Key2TextEncodedSoftKey? {
        let f: @convention(c) (UnsafePointer<Int64>, UnsafePointer<Float>, Int, Int32, Int32, UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Float>) -> Int32
            = lib.symbol(.tsp_encode_soft_key)
        var ids = [Int32](repeating: 0, count: 3), probs = [Float](repeating: 0, count: 3)
        let ok = f(candidates.map { wide($0.id) }, candidates.map(\.probability), candidates.count, fallbackID, padID, &ids, &probs)
        return answers.note("encodeSoftKey", ok == 1 ? Key2TextEncodedSoftKey(
            id0: ids[0], id1: ids[1], id2: ids[2], prob0: probs[0], prob1: probs[1], prob2: probs[2]) : nil)
    }

    /// Owns a Rust object and keeps the library open until that object is freed.
    final class Handle: @unchecked Sendable {
        let raw: OpaquePointer
        private let lib: SharedRustDylib
        private let free: @convention(c) (OpaquePointer?) -> Void
        init?(_ raw: OpaquePointer?, lib: SharedRustDylib, free: SharedRustDylib.Symbol) {
            guard let raw else { return nil }
            (self.raw, self.lib, self.free) = (raw, lib, lib.symbol(free))
        }
        deinit { free(raw) }
    }

    struct Decoder: SharedRustDecoder {
        let rust: RustProviders, handle: Handle
        func decode(_ ids: [Int]) -> String? {
            let f: @convention(c) (OpaquePointer, UnsafePointer<Int>, Int, OutLen) -> Owned = rust.lib.symbol(.tsp_decoder_decode)
            return rust.answers.note("decode", rust.lib.text { f(handle.raw, ids, ids.count, $0) })
        }
    }

    func makeDecoder(tokens: [String?]) -> (any SharedRustDecoder)? {
        let f: @convention(c) (Bytes, Int) -> OpaquePointer? = lib.symbol(.tsp_decoder_new)
        guard let json = try? JSONEncoder().encode(tokens) else { return nil }
        return Handle(json.withBytes { f($0, $1) }, lib: lib, free: .tsp_decoder_free).map { Decoder(rust: self, handle: $0) }
    }

    struct Encoder: SharedRustBPEEncoder {
        let rust: RustProviders, handle: Handle
        func encode(_ text: String) -> [Int]?? {
            let f: @convention(c) (OpaquePointer, Bytes, Int, UnsafeMutablePointer<Int>, Int) -> Int64 = rust.lib.symbol(.tsp_bpe_encode)
            var out = [Int](repeating: 0, count: text.utf8.count + 1)
            let cap = out.count
            let n = text.withBytes { f(handle.raw, $0, $1, &out, cap) }
            let answer: [Int]?? = n == -1 ? nil : .some(n < 0 ? nil : Array(out.prefix(Int(n))))
            return rust.answers.note("bpe", answer)
        }
    }

    func makeBPEEncoder(vocab: [String: Int], merges: [(String, String)]) -> (any SharedRustBPEEncoder)? {
        struct File: Encodable { let vocab: [String: Int], merges: [[String]] }
        let f: @convention(c) (Bytes, Int) -> OpaquePointer? = lib.symbol(.tsp_bpe_new)
        guard let json = try? JSONEncoder().encode(File(vocab: vocab, merges: merges.map { [$0.0, $0.1] })) else { return nil }
        return Handle(json.withBytes { f($0, $1) }, lib: lib, free: .tsp_bpe_free).map { Encoder(rust: self, handle: $0) }
    }

    func pretokenize(_ text: String) throws -> [String] {
        let f: @convention(c) (Bytes, Int, OutLen) -> Owned = lib.symbol(.tsp_pretokenize)
        let json = lib.data { n in text.withBytes { f($0, $1, n) } }
        return try JSONDecoder().decode([String].self, from: json ?? Data())
    }

    // MARK: SharedRustScoring

    func topK(_ logits: [Float], k: Int) -> [Key2TextTokenScore]? {
        let f: @convention(c) (UnsafePointer<Float>, Int, Int, UnsafeMutablePointer<Int>, UnsafeMutablePointer<Double>) -> Int64 = lib.symbol(.tsp_topk)
        let k = max(0, min(k, logits.count))
        var ids = [Int](repeating: 0, count: k), lps = [Double](repeating: 0, count: k)
        let n = f(logits, logits.count, k, &ids, &lps)
        return answers.note("topK", n < 0 ? nil : (0 ..< Int(n)).map { Key2TextTokenScore(id: ids[$0], logProb: lps[$0]) })
    }

    func best(_ logits: [Float]) -> Int? {
        let f: @convention(c) (UnsafePointer<Float>, Int) -> Int64 = lib.symbol(.tsp_argmax)
        let id = f(logits, logits.count)
        return answers.note("best", id < 0 ? nil : Int(id))
    }

    func looseCompact(_ text: String) -> String? {
        let f: @convention(c) (Bytes, Int, OutLen) -> Owned = lib.symbol(.tsp_loose_compact)
        return answers.note("loose", lib.text { n in text.withBytes { f($0, $1, n) } })
    }

    func strictNormalize(nfc: String, caseSensitive: Bool) -> String? {
        let f: @convention(c) (Bytes, Int, Bool, OutLen) -> Owned = lib.symbol(.tsp_strict_normalize)
        return answers.note("strict", lib.text { n in nfc.withBytes { f($0, $1, caseSensitive, n) } })
    }

    func countEnglishIntact(english: [String], gotNFC: String, caseSensitive: Bool) -> (intact: Int, total: Int)? {
        let f: @convention(c) (Bytes, Int, Bytes, Int, Bool) -> Int64 = lib.symbol(.tsp_count_english)
        guard let json = try? JSONEncoder().encode(english) else { return nil }
        let r = json.withBytes { j, jn in gotNFC.withBytes { f(j, jn, $0, $1, caseSensitive) } }
        return answers.note("english", r < 0 ? nil : (Int(r >> 32), Int(r & 0xFFFF_FFFF)))
    }

    // MARK: Parity only (no switch)

    func beams(_ net: TableNetwork, alpha: Double) throws -> [(ids: [Int], score: Double)] {
        let f: @convention(c) (UnsafePointer<Float>, Int, Int, Int, Double, OutLen) -> Owned = lib.symbol(.tsp_beam_table)
        return try Self.beamRows(lib.data { f(net.logits, net.steps, net.vocab, net.beam, alpha, $0) } ?? Data())
    }

    /// `[[ids, score bits], …]`; throws on any other shape.
    static func beamRows(_ json: Data) throws -> [(ids: [Int], score: Double)] {
        struct Malformed: Error {}
        struct Row: Decodable {
            let ids: [Int], bits: String
            init(from decoder: Swift.Decoder) throws {
                var row = try decoder.unkeyedContainer()
                (ids, bits) = (try row.decode([Int].self), try row.decode(String.self))
            }
        }
        return try JSONDecoder().decode([Row].self, from: json).map { row in
            guard let bits = UInt64(row.bits) else { throw Malformed() }
            return (row.ids, Double(bitPattern: bits))
        }
    }

    struct Clauses: Decodable { let direct: String, pieces: [[String]] }

    /// `JSONDecoder` keeps a U+FEFF at the start of a string; `JSONSerialization` drops it.
    func clauses(_ segments: [Key2TextEvalSegment]) throws -> Clauses {
        let f: @convention(c) (Bytes, Int, OutLen) -> Owned = lib.symbol(.tsp_clauses)
        let rows = try JSONEncoder().encode(segments.map { [$0.text, $0.lang, $0.keys] })
        let json = lib.data { n in rows.withBytes { f($0, $1, n) } } ?? Data()
        return try JSONDecoder().decode(Clauses.self, from: json)
    }
}
