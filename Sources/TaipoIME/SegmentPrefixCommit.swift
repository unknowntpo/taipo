import Foundation

// Spec 062: lock a left part of the draft (a "prefix word") and decode the rest of the keys with
// that part fixed as the start of the sentence. `CompositionSession` owns the state; these are the
// read-only values the keyboard sees.

/// Spec 062 SP1: one prefix word the candidate rail can offer: the draft after the locked text, up to
/// a boundary whose keys are known exactly.
public struct SegmentPrefixCandidate: Equatable, Sendable {
    /// The chip text, without the space after it.
    public let text: String
    /// The shown draft after the boundary (leading spaces dropped): it stays on screen after the lock.
    public let tailText: String
    /// The UTF-8 length of `buffer` up to the boundary (a typed space after the prefix included).
    public let keyCount: Int
    /// SP14: a homophone: `text` replaces the first character.
    public let replacesFirstCharacter: Bool
    /// SP1: the first character alone, where the first word is longer.
    public let isInsideWord: Bool
    let revision: Int
}

/// Spec 062 SP2: one forced-prefix Key2Text decode the session asks for: the encoder sees
/// all the draft's `keys`; the decoder is forced to start with
/// `prefix`. Valid only for the draft `revision` it was made for (SP10).
public struct SegmentForcedDecodeRequest: Equatable, Sendable {
    /// SP11: the most keys one forced decode takes: the model's 160 encoder slots minus `<bos>`,
    /// the v4.2 domain token and `<eos>`.
    public static let maxKeys = 157
    public let keys: String
    public let prefix: String
    public let tailKeys: String
    let revision: Int
}

/// Spec 072: a commit-time decode that may only replace the last unconverted syllable.
public struct DraftCompletionRequest: Equatable, Sendable {
    public let keys: String
    public let prefix: String
    let revision: Int
}

/// Spec 062 SP12/SP13: which keys each shown character or English word owns. A least-cost
/// alignment of the tokens' readings with the typed keys, so a slipped, missing or extra key does
/// not need the rule engine to understand the sentence.
enum SegmentKeyAligner {
    struct Token {
        /// The key sequences that type this token: a character's readings, or the word itself.
        let spellings: [[UInt8]]
        let isEnglish: Bool
    }

    struct Span: Equatable {
        var range: Range<Int>
        /// The spelling that fits the typed keys best.
        var spelling: [UInt8]
        /// True when no other place for the end of this token is nearly as good and the token and
        /// the next one each match at least one typed key. Only then the keys may be cut here.
        var endIsCertain: Bool
    }

    // Costs. A wrong or missing tone is cheap: the model text already tells the character.
    private static let wrongTone = 1, missingTone = 1, extraSpace = 1
    private static let sameSlot = 2, otherSlot = 3, missingKey = 3, extraKey = 3
    /// Another end costing less than this above the best makes the end uncertain.
    private static let margin = 2
    /// Paths this much worse than the best at the same token are dropped.
    private static let beam = 12

    private struct Edge { let from: Int, to: Int, cost: Int, spelling: Int, matches: Int }

    /// One span per token, in order, covering all `keys`; nil when they cannot be aligned.
    static func align(_ tokens: [Token], keys: [UInt8]) -> [Span]? {
        guard !tokens.isEmpty, !keys.isEmpty, tokens.allSatisfy({ !$0.spellings.isEmpty }) else { return nil }
        let far = Int.max / 4
        let end = keys.count
        var forward = [[Int]](repeating: [Int](repeating: far, count: end + 1), count: tokens.count + 1)
        var edges: [[Edge]] = []
        forward[0][0] = 0
        for (i, token) in tokens.enumerated() {
            let best = forward[i].min() ?? far
            guard best < far else { return nil }
            var list: [Edge] = []
            for from in 0 ..< end where forward[i][from] <= best + beam {
                // Spaces belong to the token before them.
                if i > 0, keys[from] == 0x20 { continue }
                for edge in self.edges(token, keys: keys, from: from, isFirst: i == 0) {
                    list.append(edge)
                    forward[i + 1][edge.to] = min(forward[i + 1][edge.to], forward[i][from] + edge.cost)
                }
            }
            edges.append(list)
        }
        let total = forward[tokens.count][end]
        guard total < far else { return nil }

        var backward = [[Int]](repeating: [Int](repeating: far, count: end + 1), count: tokens.count + 1)
        backward[tokens.count][end] = 0
        for i in tokens.indices.reversed() {
            for edge in edges[i] { backward[i][edge.from] = min(backward[i][edge.from], backward[i + 1][edge.to] + edge.cost) }
        }

        var spans: [Span] = []
        var matches: [Int] = []
        var at = 0
        for i in tokens.indices {
            guard let edge = edges[i].first(where: {
                $0.from == at && forward[i][at] + $0.cost + backward[i + 1][$0.to] == total
            }) else { return nil }
            let rivals = (0 ... end).contains { p in
                p != edge.to && forward[i + 1][p] < far && backward[i + 1][p] < far
                    && forward[i + 1][p] + backward[i + 1][p] < total + margin
            }
            spans.append(Span(range: at ..< edge.to, spelling: tokens[i].spellings[edge.spelling], endIsCertain: !rivals))
            matches.append(edge.matches)
            at = edge.to
        }
        for i in spans.indices where matches[i] == 0 {
            spans[i].endIsCertain = false
            if i > 0 { spans[i - 1].endIsCertain = false }
        }
        return spans
    }

    /// The spellings of one character that fit exactly `keys` best; several when they fit equally
    /// well (`c;` is 行 `c;6` and `c;4`).
    static func bestSpellings(_ spellings: [[UInt8]], keys: [UInt8]) -> [[UInt8]] {
        let costs = spellings.map { spelling in
            edges(Token(spellings: [spelling], isEnglish: false), keys: keys, from: 0, isFirst: true)
                .first { $0.to == keys.count }?.cost ?? Int.max
        }
        guard let best = costs.min(), best < Int.max else { return [] }
        return spellings.indices.filter { costs[$0] == best }.map { spellings[$0] }
    }

    /// The cheapest way for `token` to own `keys[from..<to]`, for every `to` in reach.
    private static func edges(_ token: Token, keys: [UInt8], from: Int, isFirst: Bool) -> [Edge] {
        var best: [Int: Edge] = [:]
        var start = from
        if isFirst { while start < keys.count, keys[start] == 0x20 { start += 1 } }
        for (index, spelling) in token.spellings.enumerated() {
            // Enough room for a few extra keys.
            let width = min(keys.count - start, spelling.count + 3)
            guard width > 0 else { continue }
            // row[j]: cost (and matched keys) of the spelling read so far on `j` typed keys.
            var row: [(cost: Int, matches: Int)] = [(0, 0)]
            for j in 1 ... width { row.append((row[j - 1].cost + extra(keys[start + j - 1]), 0)) }
            for want in spelling {
                var next = [(cost: row[0].cost + missing(want, english: token.isEnglish), matches: row[0].matches)]
                for j in 1 ... width {
                    let typed = keys[start + j - 1]
                    var option = (cost: row[j].cost + missing(want, english: token.isEnglish), matches: row[j].matches)
                    let added = (cost: next[j - 1].cost + extra(typed), matches: next[j - 1].matches)
                    if added.cost < option.cost { option = added }
                    if let swap = replace(want, with: typed, english: token.isEnglish) {
                        let match = swap == 0 ? 1 : 0
                        let cost = row[j - 1].cost + swap
                        if cost <= option.cost { option = (cost, row[j - 1].matches + match) }
                    }
                    next.append(option)
                }
                row = next
            }
            for j in 1 ... width {
                var to = start + j, cost = row[j].cost
                // The spaces after a token are its own: free after a word or a tone, else tone 1.
                let closed = token.isEnglish || isTone(keys[to - 1], english: false)
                while to < keys.count, keys[to] == 0x20 {
                    if !closed { cost += extraSpace }
                    to += 1
                }
                if best[to].map({ cost < $0.cost }) ?? true {
                    best[to] = Edge(from: from, to: to, cost: cost, spelling: index, matches: row[j].matches)
                }
            }
        }
        return best.values.sorted { $0.to < $1.to }
    }

    private static func isTone(_ key: UInt8, english: Bool) -> Bool { !english && slot(key) == 3 }

    /// Dachen slot of every byte (-1: not a Zhuyin key), so the alignment compares numbers only.
    private static let slots: [Int8] = (0 ... 255).map { byte in
        byte < 128 ? Int8(SegmentCorrectionModel.dachenSlot(Character(UnicodeScalar(UInt8(byte)))) ?? -1) : -1
    }

    private static func slot(_ key: UInt8) -> Int8 { slots[Int(key)] }

    private static func extra(_ key: UInt8) -> Int { key == 0x20 ? extraSpace : extraKey }

    private static func missing(_ key: UInt8, english: Bool) -> Int { isTone(key, english: english) ? missingTone : missingKey }

    /// Nil when one cannot stand for the other (a tone key and a letter key).
    private static func replace(_ want: UInt8, with typed: UInt8, english: Bool) -> Int? {
        if want == typed { return 0 }
        if english {
            return lower(want) == lower(typed) ? 0 : typed == 0x20 ? nil : otherSlot
        }
        switch (slot(want), slot(typed)) {
        case (3, 3): return wrongTone
        case (3, _), (_, 3): return nil
        case let (a, b): return a == b ? sameSlot : otherSlot
        }
    }

    private static func lower(_ key: UInt8) -> UInt8 { (0x41 ... 0x5A).contains(key) ? key + 0x20 : key }
}
