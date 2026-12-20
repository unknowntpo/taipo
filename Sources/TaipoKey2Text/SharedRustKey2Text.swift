import Foundation

/// Spec 070: one default-off switch. The host installs a Rust provider and turns the switch on; until both happen,
/// `active` is `nil` and the Swift code runs. Taipo targets never link Rust themselves.
public final class SharedRustSwitch<Provider: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var provider: Provider?
    private var enabled = false
    /// Counts `install` calls, so an object made by an earlier provider can tell that it is stale.
    private var generation: UInt64 = 0

    init() {}

    /// Replaces or (`nil`) removes the provider. Objects that the previous provider made are never called again.
    public func install(_ provider: Provider?) {
        lock.withLock {
            self.provider = provider
            generation &+= 1
        }
    }

    /// Has no effect until a provider is installed.
    public var isEnabled: Bool {
        get { lock.withLock { enabled } }
        set { lock.withLock { enabled = newValue } }
    }

    var active: Provider? {
        lock.withLock { enabled ? provider : nil }
    }

    /// An object that the active provider makes, tied to this installation. `nil` while the switch has no active
    /// provider, or when the provider makes none.
    func bind<Object: Sendable>(_ make: (Provider) -> Object?) -> SharedRustBinding<Object>? {
        let (provider, generation) = lock.withLock { (enabled ? self.provider : nil, self.generation) }
        guard let provider, let object = make(provider) else { return nil }
        return SharedRustBinding(object: object, generation: generation)
    }

    /// The bound object while the switch is on and its provider is still the installed one, else `nil`.
    func active<Object>(_ binding: SharedRustBinding<Object>?) -> Object? {
        guard let binding else { return nil }
        return lock.withLock { enabled && generation == binding.generation } ? binding.object : nil
    }
}

struct SharedRustBinding<Object: Sendable>: Sendable {
    fileprivate let object: Object
    fileprivate let generation: UInt64
}

public enum SharedRustKey2Text {
    /// `KeyTokenizer`, `ByteLevelDecoder` and `ByteLevelBPEEncoder`. The last two copy their tables to Rust when they
    /// are created, so turn the switch on before the model loads. Turning it off, or installing another provider or
    /// `nil`, works at once: existing objects then use Swift, and only new objects use the new provider.
    public static let codec = SharedRustSwitch<any SharedRustKeyCodec>()
    /// Top-k / greedy choice over logits, and the `Key2TextScoring` text functions. The length penalty and the Beam
    /// ranking in `Key2TextConverter` are not behind this switch.
    public static let scoring = SharedRustSwitch<any SharedRustScoring>()
}

/// Every `nil` below means that Rust gave no answer and the Swift code decides, including which error to throw.
public protocol SharedRustKeyCodec: Sendable {
    /// `asciiIDs[b]` is the encoder id of ASCII key `b`; `nil` = unknown key.
    func encodeKeys(_ keys: String, asciiIDs: [Int32?], bos: Int32, eos: Int32, domainID: Int32?, encLen: Int) -> [Int32]?
    /// `candidates` in rank order; `id` is `nil` for a key the tokenizer does not know.
    func encodeSoftKey(_ candidates: [(id: Int32?, probability: Float)], fallbackID: Int32, padID: Int32) -> Key2TextEncodedSoftKey?
    func makeDecoder(tokens: [String?]) -> (any SharedRustDecoder)?
    func makeBPEEncoder(vocab: [String: Int], merges: [(String, String)]) -> (any SharedRustBPEEncoder)?
}

public protocol SharedRustDecoder: Sendable {
    func decode(_ ids: [Int]) -> String?
}

public protocol SharedRustBPEEncoder: Sendable {
    /// `.some(nil)` = the text has no encoding.
    func encode(_ text: String) -> [Int]??
}

public protocol SharedRustScoring: Sendable {
    func topK(_ logits: [Float], k: Int) -> [Key2TextTokenScore]?
    func best(_ logits: [Float]) -> Int?
    func looseCompact(_ text: String) -> String?
    /// `nfc` is already in Unicode NFC.
    func strictNormalize(nfc: String, caseSensitive: Bool) -> String?
    /// `english` holds the NFC text of each English segment; `gotNFC` is the NFC output.
    func countEnglishIntact(english: [String], gotNFC: String, caseSensitive: Bool) -> (intact: Int, total: Int)?
}

/// Spec 070: the logit scoring a Key2Text network calls. Rust when `SharedRustKey2Text.scoring` is on, else
/// `Key2TextArgmax`. Rust reads `Float`, so a wider `T` such as `Double` always stays on Swift.
/// Inlinable, so the network still calls `Key2TextArgmax` with a concrete `T` while the switch is off.
public enum Key2TextLogitScoring {
    @inlinable
    public static func best<T: BinaryFloatingPoint>(_ logits: UnsafeBufferPointer<T>) -> Int {
        if fitsFloat(T.self), SharedRustKey2Text.scoring.isEnabled, let id = rustBest(logits.map { Float($0) }) { return id }
        return Key2TextArgmax.best(logits)
    }

    @inlinable
    public static func topK<T: BinaryFloatingPoint>(_ logits: UnsafeBufferPointer<T>, k: Int) -> [Key2TextTokenScore] {
        if fitsFloat(T.self), SharedRustKey2Text.scoring.isEnabled, let top = rustTopK(logits.map { Float($0) }, k: k) { return top }
        return Key2TextArgmax.topK(logits, k: k)
    }

    /// True for `Float16` and `Float`, whose values all convert to `Float` exactly. Compares the widths because
    /// `Float16` does not exist on Intel Macs.
    @inlinable
    static func fitsFloat<T: BinaryFloatingPoint>(_: T.Type) -> Bool {
        T.significandBitCount <= Float.significandBitCount && T.exponentBitCount <= Float.exponentBitCount
    }

    @usableFromInline
    static func rustBest(_ logits: [Float]) -> Int? { SharedRustKey2Text.scoring.active?.best(logits) }

    @usableFromInline
    static func rustTopK(_ logits: [Float], k: Int) -> [Key2TextTokenScore]? { SharedRustKey2Text.scoring.active?.topK(logits, k: k) }
}
