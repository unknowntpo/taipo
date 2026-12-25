import Foundation
import TaipoCore
import TaipoKey2Text

// Spec 068: readings close to the keys of one character of the draft, for a character that came out wrong
// because of a slip: `92 ` typed for ㄅㄢ stayed "92", or ㄎㄜˇ came out as ㄋㄜˇ. One rule for both:
// how well a legal syllable explains the typed keys, plus how well its characters fit the sentence.

/// One reading the user can pick for a character of the draft.
public struct NearReading: Equatable, Sendable {
    /// Dachen keys with the tone key; they replace the character's typed keys (`NearReadingKeySwap`).
    public let keys: String
    /// For the screen: ㄅㄢ, ㄎㄜˇ.
    public let zhuyin: String
    /// All characters with this reading, most frequent first. Order them again with the model after
    /// the keys are replaced.
    public let characters: [Character]
    public let score: Double
}

/// One cell of the character grid.
public struct NearCharacter: Equatable, Sendable {
    public let text: String
    /// The reading's keys that replace the typed ones when this is picked; nil: the typed keys stay
    /// (the text on screen, a word, or a character the typed keys already spell, tone aside).
    public let keys: String?

    public init(text: String, keys: String?) {
        self.text = text
        self.keys = keys
    }
}

/// What the picker shows for one character: readings on the left, characters on the right.
public struct NearReadingChoices: Equatable, Sendable {
    public let readings: [NearReading]
    /// The first is always the text on screen.
    public let characters: [NearCharacter]
}

/// What one pass of the model reads: `keys` (with the touch of each), and the text that comes first.
public struct NearReadingModelInput: Equatable, Sendable {
    public let keys: String
    /// 1:1 with `keys`; nil when the touches are not known.
    public let softKeys: [Key2TextSoftKey]?
    /// The shown text before the character; empty at the start of the sentence.
    public let prefix: String
}

/// Spec 068 NR2: one character of the draft the user opened, at one revision. Asking changes nothing.
public struct NearReadingRequest: Equatable, Sendable {
    /// Nil when the sentence is too long for the model: then only the touch orders the readings.
    public let model: NearReadingModelInput?
    /// This character's own keys, as they are in the draft.
    public let typedKeys: String
    /// The touch of each of `typedKeys`, for the ranking only: the most likely key of a touch on the edge
    /// of two keys can be the other one.
    public let typed: [Key2TextSoftKey]
    public let shown: String
    /// False when another split of the keys is nearly as good. The readings are offered all the same.
    public let keysAreCertain: Bool
    let target: InlineEditTarget
    /// This character's keys in the session's `buffer`, and in `model.keys`.
    let range: Range<Int>
    let modelRange: Range<Int>
    /// The touch of every key of `buffer`; nil when not known.
    let touches: [Key2TextSoftKey]?

    /// What the model reads to order the characters of `reading`: the same sentence with that reading typed.
    public func model(with reading: NearReading) -> NearReadingModelInput? {
        guard let model, let swap = NearReadingKeySwap(keys: model.keys, softKeys: model.softKeys, range: modelRange,
                                                       reading: reading.keys),
              swap.keys.utf8.count <= SegmentForcedDecodeRequest.maxKeys else { return nil }
        return NearReadingModelInput(keys: swap.keys, softKeys: model.softKeys == nil ? nil : swap.softKeys, prefix: model.prefix)
    }
}

public struct NearReadingRanker: Sendable {
    /// Log costs. Frozen on the development sentences of the #288 measurement.
    public struct Weights: Equatable, Sendable {
        /// A neighbour of the typed key; also the lowest cost of a key in the Top-3.
        public var near = -5.0
        /// Any other key.
        public var far = -8.0
        /// Two keys in the wrong order.
        public var swap = -2.0
        /// A tone key (or space) missing, or a space too many.
        public var tone = -4.0
        /// Another key missing.
        public var missing = -5.0
        /// A key too many.
        public var extra = -5.0
        /// The weight of the sentence next to the touch.
        public var sentence = 1.0
        public init() {}
    }

    /// Readings that go on to the sentence score, by touch alone: the model cannot bring back one further down.
    static let poolSize = 60
    /// The sentence score of a reading none of whose characters the model can write.
    static let noCharacter = -25.0

    /// Characters the grid takes from the ranking; `others` follow.
    public static let characterLimit = 18
    /// Frequent homophones (unified same-tone + cross-tone, model score first) placed right after the shown
    /// character before the leading slipped-key characters.
    public static let leadingHomophoneLimit = 6
    /// Leading slipped-key characters inserted after `leadingHomophoneLimit` homophones so slipped-key
    /// typos stay reachable on page 1.
    public static let leadingSlippedLimit = 5

    private struct Row { let top: [(key: UInt8, cost: Double)]; let near: Set<UInt8>; let isSpace: Bool }

    private let syllables: [(value: LexiconSyllable, keys: [UInt8])]
    private let rustLexicon: ZhuyinLexiconProvider?
    private let rustZeroFrequencyLogp: Float?
    private let neighbours: [UInt8: Set<UInt8>]
    private let weights: Weights

    /// `syllables`: `Lexicon.singleCharacterSyllables()`.
    public init(syllables: [LexiconSyllable], neighbours: [Character: Set<Character>] = Self.keyboardNeighbours,
                weights: Weights = Weights(), lexicon: ZhuyinLexiconProvider? = nil, zeroFrequencyLogp: Float? = nil) {
        rustLexicon = lexicon
        rustZeroFrequencyLogp = zeroFrequencyLogp
        self.syllables = syllables.map { ($0, Array($0.keys.utf8)) }
        self.neighbours = Dictionary(uniqueKeysWithValues: neighbours.compactMap { key, near in
            key.asciiValue.map { ($0, Set(near.compactMap(\.asciiValue))) }
        })
        self.weights = weights
    }

    public init(lexicon: ZhuyinLexiconProvider, zeroFrequencyLogp: Float? = nil) {
        self.init(syllables: lexicon.syllableWeights().map {
            LexiconSyllable(keys: $0.keys, characters: [], logWeight: $0.logWeight)
        }, lexicon: lexicon, zeroFrequencyLogp: zeroFrequencyLogp)
    }

    private struct ScoredCharacter {
        let character: Character
        let logp: Float
        let isRare: Bool
    }

    private func characters(in syllable: LexiconSyllable) -> [Character] {
        rustLexicon?.syllableCharacters(syllable.keys) ?? syllable.characters
    }

    private func scoredCharacters(in syllable: LexiconSyllable) -> [ScoredCharacter] {
        if let rustLexicon {
            let entries = rustLexicon.homophones(syllable.keys).compactMap { entry -> (Character, Float)? in
                guard entry.text.unicodeScalars.count == 1, let scalar = entry.text.unicodeScalars.first,
                      (0x4E00 ... 0x9FFF).contains(scalar.value), let ch = entry.text.first else { return nil }
                return (ch, entry.logp)
            }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            if !entries.isEmpty {
                let floor = rustZeroFrequencyLogp.map { $0 + 1e-4 }
                return entries.map { ch, logp in
                    ScoredCharacter(character: ch, logp: logp, isRare: floor.map { logp <= $0 } ?? false)
                }
            }
            return rustLexicon.syllableCharacters(syllable.keys).enumerated().map { index, ch in
                ScoredCharacter(character: ch, logp: -Float(index), isRare: false)
            }
        }
        let hasLogps = syllable.characterLogps.count == syllable.characters.count
        return syllable.characters.enumerated().map { index, ch in
            ScoredCharacter(
                character: ch,
                logp: hasLogps ? syllable.characterLogps[index] : -Float(index),
                isRare: index >= syllable.frequentCount
            )
        }
    }

    private func syllables(for character: Character) -> [(value: LexiconSyllable, keys: [UInt8])] {
        if let rustLexicon {
            let keys = Set(rustLexicon.readings(character))
            return syllables.filter { keys.contains($0.value.keys) && characters(in: $0.value).contains(character) }
        }
        return syllables.filter { $0.value.characters.contains(character) }
    }

    /// Keys whose centres are within 1.25 key sizes on the iPhone Zhuyin grid.
    public static let keyboardNeighbours = neighbours(in: GboardZhuyinGeometry.makeKeys())

    static func neighbours(in grid: [KeyGeometry]) -> [Character: Set<Character>] {
        Dictionary(uniqueKeysWithValues: grid.map { key in
            let radius = InvisibleTouchConfig.default.neighborRadiusFactor * max(key.frame.width, key.frame.height)
            return (key.char, Set(grid.filter {
                $0.char != key.char && hypot($0.frame.midX - key.frame.midX, $0.frame.midY - key.frame.midY) <= radius
            }.map(\.char)))
        })
    }

    /// Both columns for `request`. `next`: the model's answer to `request.model`; nil when it has none,
    /// then the touch alone orders the readings and the grid is the text on screen and `others`.
    /// `others`: what the grid offered before (homophones, spellings), added after the ranked characters.
    public func choices(for request: NearReadingRequest, next: Key2TextNextCharacters?, others: [String] = []) -> NearReadingChoices {
        choices(typed: request.typed, keys: request.typedKeys, shown: request.shown, others: others,
                nextLogProbability: next.map { next in { next.logProbability(of: $0) } })
    }

    /// The reading the shown character has in the draft: the one its keys spell, else the closest one. Nil for anything
    /// but one Chinese character.
    public func shownReading(of request: NearReadingRequest) -> NearReading? {
        shownReading(of: request.shown, keys: request.typedKeys, typed: request.typed)
    }

    /// Uses the visible character and its dictionary reading when the draft's key split is unknown.
    public func shownReading(of grain: InlineDraftGrain) -> NearReading? {
        shownReading(of: grain.text, keys: grain.lookupKeys, typed: grain.lookupKeys.map { .oneHot($0) })
    }

    private func shownReading(of shown: String, keys: String, typed: [Key2TextSoftKey]) -> NearReading? {
        guard shown.count == 1, let ch = shown.first else { return nil }
        let rows = typed.map(row), core = SegmentCorrectionModel.toneless(keys)
        func fit(_ syllable: LexiconSyllable) -> Int {
            syllable.keys == keys ? 2 : SegmentCorrectionModel.toneless(syllable.keys) == core ? 1 : 0
        }
        let own = syllables(for: ch).map { (fit: fit($0.value), score: touchScore($0.keys, rows), syllable: $0.value) }
        guard let best = own.max(by: { ($0.fit, $0.score, $0.syllable.logWeight) < ($1.fit, $1.score, $1.syllable.logWeight) }) else { return nil }
        return NearReading(keys: best.syllable.keys, zhuyin: Layout.bopomofoLiteral(forKeys: best.syllable.keys) ?? "",
                           characters: characters(in: best.syllable), score: best.score)
    }

    /// The characters of a picked reading, best first. `next`: the answer to `request.model(with: reading)`;
    /// nil: most frequent first.
    public static func characters(of reading: NearReading, next: Key2TextNextCharacters?) -> [NearCharacter] {
        characters(of: reading, nextLogProbability: next.map { next in { next.logProbability(of: $0) } })
    }

    static func characters(of reading: NearReading, nextLogProbability: ((Character) -> Double?)?) -> [NearCharacter] {
        let scored = reading.characters.enumerated().map { (order: $0, text: $1, score: nextLogProbability?($1) ?? -.infinity) }
        return scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
            .map { NearCharacter(text: String($0.text), keys: reading.keys) }
    }

    func choices(typed: [Key2TextSoftKey], keys: String, shown: String, others: [String] = [],
                 leadingHomophoneLimit: Int = Self.leadingHomophoneLimit,
                 leadingSlippedLimit: Int = Self.leadingSlippedLimit,
                 nextLogProbability: ((Character) -> Double?)?) -> NearReadingChoices {
        let pool = pool(typed)
        let orderedTexts: [String]
        if let current = shownReading(of: shown, keys: keys, typed: typed) {
            orderedTexts = chineseCharacterOrder(
                shown: shown,
                current: current,
                pool: pool,
                others: others,
                leadingHomophoneLimit: leadingHomophoneLimit,
                leadingSlippedLimit: leadingSlippedLimit,
                nextLogProbability: nextLogProbability
            )
        } else {
            orderedTexts = nonChineseCharacterOrder(
                shown: shown,
                pool: pool,
                others: others,
                nextLogProbability: nextLogProbability
            )
        }
        // Most of `others` are homophones: look them up once, not per text.
        let core = SegmentCorrectionModel.toneless(keys)
        let spelled = Set(syllables.filter { SegmentCorrectionModel.toneless($0.value.keys) == core }.flatMap { self.characters(in: $0.value) })
        var seen: Set<String> = []
        let characters = orderedTexts.filter { !$0.isEmpty && seen.insert($0).inserted }.map { text in
            NearCharacter(text: text, keys: text == shown ? nil : keysToWrite(for: text, typed: typed, spelled: spelled))
        }
        return NearReadingChoices(readings: readings(from: pool, shown: shown, limit: 5, nextLogProbability: nextLogProbability ?? { _ in nil }),
                                  characters: characters)
    }

    /// Spec 068 NR4 for non-Chinese grains (e.g. "92" typed for 班): shown text, then up to `characterLimit`
    /// characters ranked by touch score + model score, then `others`.
    private func nonChineseCharacterOrder(
        shown: String,
        pool: ArraySlice<Item>,
        others: [String],
        nextLogProbability: ((Character) -> Double?)?
    ) -> [String] {
        var texts = [shown]
        if let nextLogProbability {
            var best: [Character: (score: Double, order: Int)] = [:]
            for item in pool {
                for ch in characters(in: item.syllable) {
                    guard let next = nextLogProbability(ch) else { continue }
                    let score = item.score + next
                    if best[ch].map({ score > $0.score }) ?? true { best[ch] = (score, best[ch]?.order ?? best.count) }
                }
            }
            let ranked = best.sorted { $0.value.score != $1.value.score ? $0.value.score > $1.value.score : $0.value.order < $1.value.order }
            texts += ranked.lazy.map { String($0.key) }.filter { $0 != shown }.prefix(Self.characterLimit)
        }
        return texts + others
    }

    /// Spec 068 NR4 for a single Chinese character:
    /// 1. shown, 2. leading N frequent homophones (unified same-tone + cross-tone: model score first, then same-tone,
    ///    then lexicon frequency), 3. leading M slipped-key characters, 4. remaining frequent homophones,
    /// 5. remaining slipped-key characters, 6. freq-0 rare homophones + others.
    private func chineseCharacterOrder(
        shown: String,
        current: NearReading,
        pool: ArraySlice<Item>,
        others: [String],
        leadingHomophoneLimit: Int,
        leadingSlippedLimit: Int,
        nextLogProbability: ((Character) -> Double?)?
    ) -> [String] {
        let shownChar = shown.first
        let currentCore = SegmentCorrectionModel.toneless(current.keys)

        var homophoneBest: [Character: (entry: ScoredCharacter, isSameTone: Bool)] = [:]
        var sameToneRare: [Character] = []
        var sameToneRareSet: Set<Character> = []
        if let exactSyllable = syllables.first(where: { $0.value.keys == current.keys })?.value {
            for entry in scoredCharacters(in: exactSyllable) where entry.character != shownChar {
                if entry.isRare {
                    if sameToneRareSet.insert(entry.character).inserted { sameToneRare.append(entry.character) }
                } else if homophoneBest[entry.character] == nil {
                    homophoneBest[entry.character] = (entry, true)
                }
            }
        }

        var crossToneRareSet: Set<Character> = []
        for item in syllables where item.value.keys != current.keys && SegmentCorrectionModel.toneless(item.value.keys) == currentCore {
            for entry in scoredCharacters(in: item.value) where entry.character != shownChar {
                if entry.isRare {
                    if homophoneBest[entry.character] == nil && !sameToneRareSet.contains(entry.character) {
                        crossToneRareSet.insert(entry.character)
                    }
                } else if let existing = homophoneBest[entry.character] {
                    if entry.logp > existing.entry.logp {
                        homophoneBest[entry.character] = (entry, existing.isSameTone)
                    }
                } else {
                    homophoneBest[entry.character] = (entry, false)
                }
            }
        }
        let crossToneRare = crossToneRareSet
            .filter { homophoneBest[$0] == nil && !sameToneRareSet.contains($0) }
            .sorted()

        let homophones = homophoneBest.values
            .map { (entry: $0.entry, isSameTone: $0.isSameTone, model: nextLogProbability?($0.entry.character) ?? -.infinity) }
            .sorted { a, b in
                if a.model != b.model { return a.model > b.model }
                if a.isSameTone != b.isSameTone { return a.isSameTone }
                if a.entry.logp != b.entry.logp { return a.entry.logp > b.entry.logp }
                return a.entry.character < b.entry.character
            }
            .map { String($0.entry.character) }

        var group4: [String] = []
        if let nextLogProbability {
            var excluded = Set(homophoneBest.keys)
            if let shownChar { excluded.insert(shownChar) }
            excluded.formUnion(sameToneRareSet)
            excluded.formUnion(crossToneRare)

            var best: [Character: (score: Double, order: Int)] = [:]
            for item in pool where SegmentCorrectionModel.toneless(item.syllable.keys) != currentCore {
                for ch in characters(in: item.syllable) where !excluded.contains(ch) {
                    guard let next = nextLogProbability(ch) else { continue }
                    let score = item.score + next
                    if best[ch].map({ score > $0.score }) ?? true {
                        best[ch] = (score, best[ch]?.order ?? best.count)
                    }
                }
            }
            let ranked = best.sorted { $0.value.score != $1.value.score ? $0.value.score > $1.value.score : $0.value.order < $1.value.order }
            group4 = Array(ranked.lazy.map { String($0.key) }.prefix(Self.characterLimit))
        }

        let leadingHomophones = homophones.prefix(max(leadingHomophoneLimit, 0))
        let remainingHomophones = homophones.dropFirst(max(leadingHomophoneLimit, 0))
        let leadingSlipped = group4.prefix(max(leadingSlippedLimit, 0))
        let remainingSlipped = group4.dropFirst(max(leadingSlippedLimit, 0))
        let group5 = sameToneRare.map(String.init) + crossToneRare.map(String.init) + others
        return [shown] + leadingHomophones + leadingSlipped + remainingHomophones + remainingSlipped + group5
    }

    /// The keys of the reading of `text` closest to the typed ones; nil when the typed keys spell it
    /// already (tone aside), and for anything but one Chinese character.
    /// `spelled`: the characters of the typed keys, tone aside.
    private func keysToWrite(for text: String, typed: [Key2TextSoftKey], spelled: Set<Character>) -> String? {
        guard text.count == 1, let ch = text.first, !spelled.contains(ch) else { return nil }
        let rows = typed.map(row)
        // Types spelled out: as one chain this took the compiler 2 seconds.
        typealias Scored = (score: Double, syllable: LexiconSyllable)
        let scored: [Scored] = syllables(for: ch).map { item -> Scored in
            (score: touchScore(item.keys, rows), syllable: item.value)
        }
        let best: Scored? = scored.max { (a: Scored, b: Scored) -> Bool in
            a.score != b.score ? a.score < b.score : a.syllable.logWeight < b.syllable.logWeight
        }
        return best?.syllable.keys
    }

    /// The closest readings, best first.
    /// - Parameters:
    ///   - typed: the soft keys of this character only (`.oneHot` where the touch is not known).
    ///   - shown: the text on screen now. Its own readings are left out: the character grid has them.
    ///   - nextLogProbability: the model's log probability that a character comes next, after the fixed
    ///     text before this one, from one pass over the keys as typed. Nil for a character it cannot
    ///     write. All readings are compared inside this one pass, so the numbers are comparable.
    public func readings(typed: [Key2TextSoftKey], shown: String, limit: Int = 5,
                         nextLogProbability: (Character) -> Double?) -> [NearReading] {
        readings(from: pool(typed), shown: shown, limit: limit, nextLogProbability: nextLogProbability)
    }

    private typealias Item = (score: Double, syllable: LexiconSyllable)

    /// The syllables that explain the typed keys best.
    private func pool(_ typed: [Key2TextSoftKey]) -> ArraySlice<Item> {
        guard !typed.isEmpty else { return [] }
        let rows = typed.map(row)
        let touched: [Item] = syllables.map { (touchScore($0.keys, rows), $0.value) }
        return touched.sorted { (a: Item, b: Item) -> Bool in
            if a.score != b.score { return a.score > b.score }
            if a.syllable.logWeight != b.syllable.logWeight { return a.syllable.logWeight > b.syllable.logWeight }
            return a.syllable.keys < b.syllable.keys
        }.prefix(Self.poolSize)
    }

    private func readings(from pool: ArraySlice<Item>, shown: String, limit: Int,
                          nextLogProbability: (Character) -> Double?) -> [NearReading] {
        let now = shown.count == 1 ? shown.first : nil
        var found: [Item] = []
        for item in pool {
            let characters = characters(in: item.syllable)
            if let now, characters.contains(now) { continue }
            let sentence = Self.logSum(characters.compactMap(nextLogProbability)) ?? Self.noCharacter
            found.append((item.score + weights.sentence * sentence, item.syllable))
        }
        found.sort { (a: Item, b: Item) -> Bool in
            a.score != b.score ? a.score > b.score : a.syllable.keys > b.syllable.keys
        }
        return found.prefix(max(limit, 0)).map { item in
            NearReading(keys: item.syllable.keys, zhuyin: Layout.bopomofoLiteral(forKeys: item.syllable.keys) ?? "",
                        characters: characters(in: item.syllable), score: item.score)
        }
    }

    private func row(_ soft: Key2TextSoftKey) -> Row {
        let first = soft.primaryKey.asciiValue ?? 0
        return Row(top: soft.candidates.compactMap { candidate in
            candidate.key.asciiValue.map { ($0, max(log(max(Double(candidate.probability), 1e-9)), weights.near)) }
        }, near: neighbours[first] ?? [], isSpace: first == 0x20)
    }

    /// Log score of "meant `reading`, typed `rows`": keys as typed or slipped, two neighbouring keys in
    /// the wrong order, a key missing, a key too many.
    private func touchScore(_ reading: [UInt8], _ rows: [Row]) -> Double {
        func emit(_ row: Row, _ key: UInt8) -> Double {
            if let hit = row.top.first(where: { $0.key == key }) { return hit.cost }
            return row.near.contains(key) ? weights.near : weights.far
        }
        func isTone(_ key: UInt8) -> Bool { key == 0x20 || key == 0x33 || key == 0x34 || key == 0x36 || key == 0x37 }
        let n = rows.count, m = reading.count
        var best = [[Double]](repeating: [Double](repeating: -.infinity, count: m + 1), count: n + 1)
        best[0][0] = 0
        for i in 0 ... n {
            for j in 0 ... m {
                var value = best[i][j]
                if i > 0, j > 0 { value = max(value, best[i - 1][j - 1] + emit(rows[i - 1], reading[j - 1])) }
                if i > 1, j > 1, reading[j - 1] != reading[j - 2] {
                    value = max(value, best[i - 2][j - 2] + weights.swap + emit(rows[i - 1], reading[j - 2])
                        + emit(rows[i - 2], reading[j - 1]))
                }
                if i > 0 { value = max(value, best[i - 1][j] + (rows[i - 1].isSpace ? weights.tone : weights.extra)) }
                if j > 0 { value = max(value, best[i][j - 1] + (isTone(reading[j - 1]) ? weights.tone : weights.missing)) }
                best[i][j] = value
            }
        }
        return best[n][m]
    }

    private static func logSum(_ values: [Double]) -> Double? {
        guard let top = values.max() else { return nil }
        return top + log(values.reduce(0.0) { $0 + exp($1 - top) })
    }
}

/// The draft's keys after the user picked a reading: the keys of that character are the reading's keys,
/// so no later decode can bring the slip back. Every other key and its touch stays as typed.
public struct NearReadingKeySwap: Equatable, Sendable {
    public let keys: String
    /// 1:1 with `keys`; the reading's own keys are certain (`.oneHot`).
    public let softKeys: [Key2TextSoftKey]
    /// The new place of the character's keys.
    public let range: Range<Int>
    /// Add to the start and end of every piece after the character.
    public let shift: Int

    /// Nil when `range` is not inside `keys` or a key is not ASCII. `softKeys` that do not belong to
    /// `keys` one by one count as unknown touches.
    public init?(keys: String, softKeys: [Key2TextSoftKey]?, range: Range<Int>, reading: String) {
        let typed = Array(keys), picked = Array(reading)
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= typed.count, !picked.isEmpty,
              typed.allSatisfy(\.isASCII), picked.allSatisfy(\.isASCII) else { return nil }
        let soft = softKeys.flatMap { $0.count == typed.count ? $0 : nil } ?? typed.map { .oneHot($0) }
        // Built step by step: Swift 6.2 cannot type-check slices and arrays in one chain of `+`.
        var newKeys: [Character] = Array(typed[..<range.lowerBound])
        newKeys.append(contentsOf: picked)
        newKeys.append(contentsOf: typed[range.upperBound...])
        self.keys = String(newKeys)
        var newSoftKeys: [Key2TextSoftKey] = Array(soft[..<range.lowerBound])
        for key in picked { newSoftKeys.append(.oneHot(key)) }
        newSoftKeys.append(contentsOf: soft[range.upperBound...])
        self.softKeys = newSoftKeys
        self.range = range.lowerBound ..< range.lowerBound + picked.count
        shift = picked.count - range.count
    }
}
