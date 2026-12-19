import TaipoIME
import UIKit

/// Spec 057 Behavior 8: offline English spelling suggestions for an English grain in the
/// homophone grid, from UIKit's `UITextChecker` (system dictionary: no network, no Full Access, no
/// model file). The checker is created on the first English grain tap only.
@MainActor
final class EnglishSpellingSuggester {
    struct Result: Equatable {
        var misspelled: Bool
        var guesses: [String]
        static let none = Result(misspelled: false, guesses: [])
    }

    static let shared = EnglishSpellingSuggester()
    static let language = "en_US"
    static let maxGuesses = 5
    /// Suggestions farther than this (edits, adjacent swaps count as one) are dropped.
    static let maxDistance = 3

    private lazy var checker = UITextChecker()

    /// Suggestions for one ASCII word, lowercase, best first: the checker's guesses plus
    /// dictionary completions of the word's first letters (`exampen` → `example`: the checker
    /// itself only guesses `examine`, `examen`), ordered by edit distance, then by the checker's
    /// order. The word itself, multi-word guesses (`exam pen`) and all-caps words (`API`) give none.
    func suggestions(for word: String) -> Result {
        guard word.count >= 2, word.count <= 40,
              word.unicodeScalars.allSatisfy({ ($0.isASCII && CharacterSet.letters.contains($0)) || $0 == "'" }),
              word != word.uppercased()
        else { return .none }
        let lower = word.lowercased()
        let ns = lower as NSString
        let range = NSRange(location: 0, length: ns.length)
        let miss = checker.rangeOfMisspelledWord(in: lower, range: range, startingAt: 0, wrap: false,
                                                 language: Self.language)
        var pool = checker.guesses(forWordRange: range, in: lower, language: Self.language) ?? []
        if miss.location != NSNotFound {
            // Completions of the first letters catch a wrong or swapped ending.
            for cut in stride(from: 1, through: min(3, lower.count - 3), by: 1) {
                let prefix = NSRange(location: 0, length: ns.length - cut)
                pool += (checker.completions(forPartialWordRange: prefix, in: lower, language: Self.language) ?? [])
                    .prefix(20)
            }
        }
        var seen: Set<String> = [lower]
        var ranked: [(text: String, distance: Int, order: Int)] = []
        for (order, guess) in pool.enumerated() {
            let g = guess.lowercased()
            guard !g.contains(where: { $0 == " " || $0 == "-" }), seen.insert(g).inserted else { continue }
            let d = Self.distance(Array(lower), Array(g))
            guard d <= Self.maxDistance else { continue }
            ranked.append((g, d, order))
        }
        ranked.sort { ($0.distance, $0.order) < ($1.distance, $1.order) }
        return Result(misspelled: miss.location != NSNotFound, guesses: ranked.prefix(Self.maxGuesses).map(\.text))
    }

    /// Spec 059 EW1–EW3: the 26-key English board's word chips (`[typed | fix | fix]`) from
    /// `EnglishWordChips` with this checker: completions of the word as a prefix, and, only when the word is
    /// misspelled, the checker's guesses nearest first (at most `maxDistance` edits). One or two checker calls
    /// per word (it runs on every English key). Secure Input: no lookup, no chips.
    func wordChips(for word: String, isSecureInput: Bool) -> [String] {
        EnglishWordChips.chips(
            for: word,
            isSecureInput: isSecureInput,
            completions: { [self] lower in
                let range = NSRange(location: 0, length: (lower as NSString).length)
                return checker.completions(forPartialWordRange: range, in: lower, language: Self.language) ?? []
            },
            guesses: { [self] lower in
                let range = NSRange(location: 0, length: (lower as NSString).length)
                let miss = checker.rangeOfMisspelledWord(in: lower, range: range, startingAt: 0, wrap: false,
                                                         language: Self.language)
                guard miss.location != NSNotFound else { return [] }
                let pool = checker.guesses(forWordRange: range, in: lower, language: Self.language) ?? []
                return pool.enumerated()
                    .map { (text: $0.element, d: Self.distance(Array(lower), Array($0.element.lowercased())), order: $0.offset) }
                    .filter { $0.d <= Self.maxDistance }
                    .sorted { ($0.d, $0.order) < ($1.d, $1.order) }
                    .map(\.text)
            }
        )
    }

    /// Optimal string alignment distance: insert, delete, substitute, swap two neighbors.
    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count]
    }
}
