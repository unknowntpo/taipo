import Foundation
import TaipoKey2Text

/// Spec 054 Behavior 7–10: whole-sentence composition for the EN 26-key board when Key2Text v4
/// fixes touch slips. Holds the typed keys (case preserved) and their 1:1 Top-3 soft keys, plus
/// the latest validated model output for exactly those keys. Pure value type: the keyboard owns
/// the engine calls and writes to the host.
public struct EnglishKey2TextComposition: Equatable, Sendable {
    /// Behavior 10: commit and start over at this many keys (encoder length is 160).
    public static let maxKeys = 120

    public private(set) var keys = ""
    public private(set) var softKeys: [Key2TextSoftKey] = []
    /// Case-adjusted model output for `keys`; `nil` until a valid output for the current keys arrives.
    public private(set) var converted: String?

    public init() {}

    public var isEmpty: Bool { keys.isEmpty }
    public var isFull: Bool { keys.count >= Self.maxKeys }

    /// Behavior 7: the marked text is always what the user typed (no flicker while v4 runs).
    public var markedText: String { keys }

    /// Behavior 8: the model output when there is one, otherwise the typed text.
    public var commitText: String { converted ?? keys }

    /// Behavior 7: `[model, typed]`, or `[typed]` when they are equal or there is no output yet.
    public var candidates: [String] {
        guard !keys.isEmpty else { return [] }
        if let converted, converted != keys { return [converted, keys] }
        return [keys]
    }

    /// Appends one printable ASCII character. Uppercase letters get uppercase soft-key candidates
    /// (Stage 2B eval convention). Returns `false` (and changes nothing) for non-ASCII input.
    @discardableResult
    public mutating func append(_ ch: Character, softKey: Key2TextSoftKey?) -> Bool {
        guard ch.isASCII, let scalar = ch.unicodeScalars.first, scalar.value >= 0x21, scalar.value < 0x7F else {
            return false
        }
        let base = softKey ?? .oneHot(ch)
        let aligned: Key2TextSoftKey
        if ch.isLetter, ch.isUppercase {
            aligned = Key2TextSoftKey(
                keys: base.keys.map { $0.isLetter ? Character($0.uppercased()) : $0 },
                probabilities: base.probabilities,
                fallbackKey: ch
            )
        } else {
            aligned = base
        }
        keys.append(ch)
        softKeys.append(aligned)
        converted = nil
        return true
    }

    /// Behavior 7: Space stays inside the composition so v4 sees the whole sentence.
    public mutating func appendSpace() {
        keys.append(" ")
        softKeys.append(.oneHot(" "))
        converted = nil
    }

    public mutating func deleteBackward() {
        guard !keys.isEmpty else { return }
        keys.removeLast()
        softKeys.removeLast()
        converted = nil
    }

    public mutating func clear() {
        keys = ""
        softKeys = []
        converted = nil
    }

    /// Behavior 8–10: stores `output` only when it belongs to the current keys and is clean ASCII.
    @discardableResult
    public mutating func applyConversion(_ output: String, forKeys forKeysValue: String) -> Bool {
        guard forKeysValue == keys, !keys.isEmpty, let clean = Self.sanitized(output, typed: keys) else {
            return false
        }
        converted = clean
        return true
    }

    /// Behavior 10: rejects Chinese (any non-ASCII), control characters, and empty output; then
    /// applies typed case (Behavior 9) and restores a trailing space the user typed.
    static func sanitized(_ output: String, typed: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7F }) else {
            return nil
        }
        var text = applyTypedCase(trimmed, typed: typed.trimmingCharacters(in: .whitespaces))
        if typed.hasSuffix(" ") { text.append(" ") }
        return text
    }

    /// Behavior 9: keeps the user's explicit Shift/CapsLock letters on the model output.
    /// Same word count: per word, an all-caps typed word (2+ letters) is uppercased, a typed word
    /// starting uppercase gets an uppercase first letter, other words keep the model's casing.
    /// Different word count: only the first letter of the sentence follows the typed first letter.
    public static func applyTypedCase(_ output: String, typed: String) -> String {
        let outWords = output.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let typedWords = typed.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard !output.isEmpty else { return output }
        if outWords.count == typedWords.count {
            return zip(outWords, typedWords).map { out, typedWord in
                let letters = typedWord.filter(\.isLetter)
                if letters.count >= 2, letters.allSatisfy(\.isUppercase) { return out.uppercased() }
                if let first = typedWord.first, first.isLetter, first.isUppercase { return capitalizeFirst(out) }
                return out
            }.joined(separator: " ")
        }
        if let first = typed.first, first.isLetter, first.isUppercase { return capitalizeFirst(output) }
        return output
    }

    private static func capitalizeFirst(_ word: String) -> String {
        guard let first = word.first else { return word }
        return first.uppercased() + word.dropFirst()
    }
}
