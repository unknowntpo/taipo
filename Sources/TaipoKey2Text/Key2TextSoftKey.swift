import Foundation

/// Layout-agnostic Top-K (`K <= 3`) soft key probability distribution for a single keystroke.
///
/// Represents the top candidate characters near a touch point with normalized probabilities
/// summing to `1.0`, sorted in descending probability order. Physical keyboards, Spacebar,
/// and non-touch fallback inputs use `.oneHot(key)`.
public struct Key2TextSoftKey: Equatable, Hashable, Sendable {
    public static let maxCandidates = 3

    public struct Candidate: Equatable, Hashable, Sendable {
        public let key: Character
        public let probability: Float

        public init(key: Character, probability: Float) {
            self.key = key
            self.probability = probability
        }
    }

    /// 1...`maxCandidates` sanitized candidates sorted descending by probability, summing to `1.0`.
    public let candidates: [Candidate]

    public var primaryKey: Character { candidates[0].key }
    public var keys: [Character] { candidates.map(\.key) }
    public var probabilities: [Float] { candidates.map(\.probability) }

    /// Exact one-hot distribution (`[key]` with probability `1.0`) for hardware keys, Spacebar,
    /// special tokens, and non-touch fallback.
    public static func oneHot(_ key: Character) -> Key2TextSoftKey {
        Key2TextSoftKey(validatedCandidates: [Candidate(key: key, probability: 1.0)])
    }

    /// Sanitizes candidate `(keys, probabilities)`:
    /// - Drops non-finite or non-positive (`<= 0`) probabilities.
    /// - Merges duplicate keys by summing their probabilities.
    /// - Sorts descending by probability (breaking ties deterministically by first appearance).
    /// - Truncates to `maxCandidates` (`3`) and normalizes probabilities to sum to `1.0`.
    /// - Falls back to `.oneHot(fallbackKey)` if no valid candidate remains.
    public init(keys: [Character], probabilities: [Float], fallbackKey: Character) {
        let count = min(keys.count, probabilities.count)
        var merged: [(key: Character, prob: Double, firstIndex: Int)] = []
        merged.reserveCapacity(count)
        var indexByKey: [Character: Int] = [:]

        for i in 0 ..< count {
            let p = Double(probabilities[i])
            guard p.isFinite, p > 0 else { continue }
            let ch = keys[i]
            if let existing = indexByKey[ch] {
                merged[existing].prob += p
            } else {
                indexByKey[ch] = merged.count
                merged.append((key: ch, prob: p, firstIndex: i))
            }
        }

        guard !merged.isEmpty else {
            self.candidates = [Candidate(key: fallbackKey, probability: 1.0)]
            return
        }

        merged.sort { lhs, rhs in
            if lhs.prob != rhs.prob { return lhs.prob > rhs.prob }
            return lhs.firstIndex < rhs.firstIndex
        }

        let top = merged.prefix(Self.maxCandidates)
        let denom = top.reduce(0.0) { $0 + $1.prob }
        guard denom.isFinite, denom > 0 else {
            self.candidates = [Candidate(key: fallbackKey, probability: 1.0)]
            return
        }

        var normalized: [Candidate] = []
        normalized.reserveCapacity(top.count)
        for item in top {
            let p = Float(item.prob / denom)
            if p.isFinite, p > 0 {
                normalized.append(Candidate(key: item.key, probability: p))
            }
        }

        if normalized.isEmpty {
            self.candidates = [Candidate(key: fallbackKey, probability: 1.0)]
        } else {
            self.candidates = normalized
        }
    }

    /// Convenience failable initializer using `keys.first` as fallback when non-empty.
    public init?(keys: [Character], probabilities: [Float]) {
        guard let first = keys.first else { return nil }
        self.init(keys: keys, probabilities: probabilities, fallbackKey: first)
    }

    /// Returns a copy with alphabetic candidate keys uppercased (e.g. Shift active on English board).
    public func uppercasedLetters() -> Key2TextSoftKey {
        let mapped = candidates.map { cand -> Character in
            cand.key.isLetter ? Character(String(cand.key).uppercased()) : cand.key
        }
        return Key2TextSoftKey(
            keys: mapped,
            probabilities: candidates.map(\.probability),
            fallbackKey: mapped[0]
        )
    }

    private init(validatedCandidates: [Candidate]) {
        self.candidates = validatedCandidates
    }
}

/// Tokenized fixed-width Top-3 soft key entry (`[id0, id1, id2]` and `[prob0, prob1, prob2]`)
/// aligned 1:1 with a single encoder position (`<bos>`, keystroke, or `<eos>`).
///
/// Unused slots hold `padID` (`0`) with probability `0.0` so zero probability mass leaks to `<pad>` or `<unk>`.
public struct Key2TextEncodedSoftKey: Equatable, Hashable, Sendable {
    public static let slots = Key2TextSoftKey.maxCandidates

    public let id0: Int32
    public let id1: Int32
    public let id2: Int32
    public let prob0: Float
    public let prob1: Float
    public let prob2: Float

    public init(
        id0: Int32,
        id1: Int32,
        id2: Int32,
        prob0: Float,
        prob1: Float,
        prob2: Float
    ) {
        self.id0 = id0
        self.id1 = id1
        self.id2 = id2
        self.prob0 = prob0
        self.prob1 = prob1
        self.prob2 = prob2
    }

    public static func oneHot(id: Int32, padID: Int32 = 0) -> Key2TextEncodedSoftKey {
        Key2TextEncodedSoftKey(
            id0: id,
            id1: padID,
            id2: padID,
            prob0: 1.0,
            prob1: 0.0,
            prob2: 0.0
        )
    }
}
