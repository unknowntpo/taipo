import Foundation

public enum Language: String, Codable, Sendable {
    case zh, en
}

public struct Candidate: Sendable, Equatable {
    /// `mixed`: Chinese and English segments (Spec 003); `partial`: ends in an unfinished tail;
    /// `generated`: the Key2Text model's text for the whole buffer (Spec 043 Behavior 10);
    /// `zhuyin`: the keys as literal Zhuyin symbols (注音文, Spec 052), never learned.
    public enum Source: String, Sendable { case lexicon, user, learned, literal, mixed, partial, generated, zhuyin }

    public struct Segment: Sendable, Equatable {
        public let text: String
        public let language: Language
        public let isTail: Bool
        /// Key offset (UTF-8) in the input where this segment ends (Spec 005 auto-commit).
        public let end: Int

        public init(text: String, language: Language, isTail: Bool, end: Int) {
            self.text = text
            self.language = language
            self.isTail = isTail
            self.end = end
        }

        /// Joins segments as displayed: a space wherever an English segment meets another one.
        public static func join(_ segments: some Sequence<Segment>) -> String {
            var text = ""
            var previous: Segment?
            for segment in segments {
                if let previous, !segment.isTail, segment.language == .en || previous.language == .en { text += " " }
                text += segment.text
                previous = segment
            }
            return text
        }
    }

    public let text: String
    public let language: Language
    public let edits: [Edit]
    public let score: Double
    public let source: Source
    /// Segments with their key spans (Chinese sentences, mixed and partial candidates).
    public var segments: [Segment] = []

    /// Spec 036: the composition builds the candidate for text the user already sees.
    public init(text: String, language: Language, edits: [Edit], score: Double, source: Source, segments: [Segment] = []) {
        self.text = text
        self.language = language
        self.edits = edits
        self.score = score
        self.source = source
        self.segments = segments
    }
}

public struct DecodeResult: Sendable {
    public let candidates: [Candidate]
    public let fuzzyEnabled: Bool
    public let maxEdits: Int
}

/// Turns one buffer of typed keys into ranked candidates, reading it both as
/// Dachen Zhuyin and as English, with adjacent-key fuzzy correction.
public final class Decoder {
    static let maxKeys = 32
    public static let editPenalty = 6.0
    static let userWordLogp = Float(log(0.001))
    static let candidateLimit = 20
    /// Spec 006: alternative paths kept per DP cell (position, edits used).
    static let pathsPerCell = 2
    /// Spec 006: the adaptive retry never goes beyond this budget…
    static let maxRetryBudget = 3
    /// …and only runs on inputs of this many keys: short ones (`123`, `JI3`) turn into guesses
    /// when half their keys are edited; long ones auto-commit (Spec 005).
    static let retryMinKeys = 6
    static let retryMaxKeys = 24
    /// Spec 003: switching language costs as much as one edit, so rare short English
    /// words (vi, cu, sue) cannot turn a one-key Zhuyin typo into a mixed sentence.
    static let switchPenalty = editPenalty
    /// Spec 003: an unfinished tail costs less than one edit so fuzzy fixes do not swallow it.
    static func tailPenalty(keys: Int) -> Double { 2.0 + Double(keys) }
    /// Spec 005: smallest input that may fall back to "parsed prefix + remaining keys".
    static let remainderMinKeys = 12

    /// Transposition is the most common fast-typing slip, so it costs a bit less;
    /// this also breaks ties left by SCOWL's coarse frequency tiers (the / ten).
    public static func penalty(_ edits: [Edit]) -> Double {
        edits.reduce(0) { sum, edit in
            if case .transpose = edit { return sum + editPenalty * 0.8 }
            return sum + editPenalty
        }
    }

    private let lexicon: Lexicon
    private var user: any PersonalMemoryStore
    private let personalMemory: PersonalMemoryProvider
    private let userDictionaryURL: URL
    private let now: () -> Date
    /// Spec 062: the Rust store holds personal memory (`false` = `UserDictionary`, the default).
    public private(set) var usesRustPersonalMemory: Bool
    private var userZh = Trie()
    private var userEn = Trie()

    fileprivate struct RankingKey: Hashable {
        let input: String
        let language: Language
        let budget: Int
        let maxMissing: Int
    }

    /// Lets independent test fixtures share pure rule work over the same immutable lexicon.
    final class FixtureRankings: @unchecked Sendable {
        let lexicon: Lexicon
        private let lock = NSLock()
        private var entries: [RankingKey: [Candidate]] = [:]

        init(lexicon: Lexicon) { self.lexicon = lexicon }

        fileprivate func candidates(for key: RankingKey, compute: () -> [Candidate]) -> [Candidate] {
            if let hit = lock.withLock({ entries[key] }) { return hit }
            let result = compute()
            lock.withLock {
                if entries.count == 4_096 { entries.removeAll(keepingCapacity: true) }
                entries[key] = result
            }
            return result
        }
    }

    var fixtureRankings: FixtureRankings?
    fileprivate final class RankingVersion {}
    private var rankingVersion = RankingVersion()

    /// Bounded rule results owned by one composition, even when sessions share the decoder.
    public final class DraftRankings {
        private var version: RankingVersion?
        private var entries: [RankingKey: [Candidate]] = [:]
        private var order: [RankingKey] = []

        public init() {}

        public func clear() {
            version = nil
            entries.removeAll()
            order.removeAll()
        }

        fileprivate func candidates(for key: RankingKey, version: RankingVersion,
                                    compute: () -> [Candidate]) -> [Candidate] {
            if self.version !== version {
                clear()
                self.version = version
            }
            if let hit = entries[key] { return hit }
            let result = compute()
            // Evict the oldest ranking without discarding unchanged chunks.
            if order.count == 96 { entries.removeValue(forKey: order.removeFirst()) }
            order.append(key)
            entries[key] = result
            return result
        }
    }

    public var diagnostics: [String] { user.diagnostics }

    public let zhuyinLexicon: ZhuyinLexiconProvider?
    public let sharedUserDictionary: Bool

    public init(lexicon: Lexicon, userDictionaryURL: URL, sharedUserDictionary: Bool = false,
                now: @escaping () -> Date = Date.init,
                personalMemory: PersonalMemoryProvider = .swift,
                zhuyinLexicon: ZhuyinLexiconProvider? = nil) throws {
        self.zhuyinLexicon = zhuyinLexicon
        self.sharedUserDictionary = sharedUserDictionary
        self.lexicon = lexicon
        self.userDictionaryURL = userDictionaryURL
        self.now = now
        self.personalMemory = personalMemory
        usesRustPersonalMemory = personalMemory.isRustEnabled()
        user = personalMemory.open(url: userDictionaryURL, now: now)
        rebuildUserTries()
    }

    /// Spec 062: follows the developer switch before every write. Every change is already on disk, so the
    /// other store opens the same file.
    private func followPersonalMemorySwitch() {
        guard personalMemory.isRustEnabled() != usesRustPersonalMemory else { return }
        usesRustPersonalMemory.toggle()
        user = personalMemory.open(url: userDictionaryURL, now: now)
        rebuildUserTries()
    }

    static func editBudget(keyCount n: Int) -> Int {
        switch n {
        case ...2: 0
        case ...5: 1
        default: 2
        }
    }

    /// Whether a deep pass could change the result for this input (Spec 006).
    public static func canDeepen(_ input: String) -> Bool {
        (retryMinKeys...retryMaxKeys).contains(input.utf8.count)
    }

    public func candidates(for input: String, previousLanguage: Language?, precedingText: String = "") -> [Candidate] {
        decode(input, previousLanguage: previousLanguage, precedingText: precedingText).candidates
    }

    /// `deep: true` (Spec 006) may retry with one more edit; it is meant for a pause in typing,
    /// not for every keystroke (a 6–24-key retry costs tens of milliseconds).
    public func decode(_ input: String, previousLanguage: Language?, precedingText: String = "", deep: Bool = false) -> DecodeResult {
        decode(input, previousLanguage: previousLanguage, precedingText: precedingText, deep: deep, draftRankings: nil)
    }

    /// Reuses rule work for repeated key slices in the active draft. Personal context still runs on each call.
    public func decodeInDraft(_ input: String, previousLanguage: Language?, precedingText: String = "",
                              deep: Bool = false, rankings: DraftRankings) -> DecodeResult {
        decode(input, previousLanguage: previousLanguage, precedingText: precedingText, deep: deep, draftRankings: rankings)
    }

    private func decode(_ input: String, previousLanguage: Language?, precedingText: String, deep: Bool,
                        draftRankings: DraftRankings?) -> DecodeResult {
        if input.isEmpty { return DecodeResult(candidates: [], fuzzyEnabled: false, maxEdits: 0) }
        let literal = Candidate(text: input, language: .en, edits: [], score: -.infinity, source: .literal)
        guard input.count <= Decoder.maxKeys else {
            return DecodeResult(candidates: [literal], fuzzyEnabled: false, maxEdits: 0)
        }
        if PureDigitVerbatimGuard.isProtected(input) {
            return DecodeResult(candidates: [literal], fuzzyEnabled: false, maxEdits: 0)
        }
        // Spec 006: if every real candidate used up the whole budget (or there is none), the typing
        // was messier than the budget allows — a deep pass retries once with one more edit.
        var budget = Decoder.editBudget(keyCount: input.count)
        func rank(maxMissing: Int) -> [Candidate] {
            func compute() -> [Candidate] {
                ranked(input, previousLanguage: previousLanguage, budget: budget, maxMissing: maxMissing)
            }
            guard (draftRankings != nil || fixtureRankings != nil), input.utf8.allSatisfy({ $0 < 128 }) else {
                return compute()
            }
            let key = RankingKey(input: input, language: previousLanguage ?? .zh, budget: budget, maxMissing: maxMissing)
            if let fixtureRankings, fixtureRankings.lexicon === lexicon, user.words.isEmpty {
                return fixtureRankings.candidates(for: key, compute: compute)
            }
            return draftRankings?.candidates(for: key, version: rankingVersion, compute: compute) ?? compute()
        }
        var ordered = rank(maxMissing: budget)
        let real = ordered.filter { $0.source != .literal && $0.source != .partial }
        if deep, Decoder.canDeepen(input), budget < Decoder.maxRetryBudget,
           real.allSatisfy({ $0.edits.count >= budget }) {
            budget += 1
            ordered = rank(maxMissing: 1)
        }
        appendRemainingExactSingleSyllableHomophones(for: input, into: &ordered)
        if Self.shouldPreserveShortPureASCIILiteral(input, candidates: ordered) {
            ordered.insert(literal, at: 0)
        }
        if let learned = user.bestMatch(keys: input, precedingText: precedingText) {
            ordered.removeAll { $0.text == learned.text }
            ordered.insert(Candidate(text: learned.text, language: learned.language, edits: [], score: 0, source: .learned), at: 0)
        }
        var seen = Set<String>()
        ordered = ordered.filter { seen.insert($0.text).inserted }
        if !seen.contains(input) { ordered.append(literal) }
        return DecodeResult(candidates: ordered, fuzzyEnabled: budget > 0, maxEdits: budget)
    }

    /// Unlocks all exact single-syllable homophones (reusing `exactChineseEntries` without altering
    /// `zhCandidates` / Viterbi truncation), placing them immediately after the existing 0-edit
    /// Chinese candidates and ahead of fuzzy candidates.
    private func appendRemainingExactSingleSyllableHomophones(for input: String, into ordered: inout [Candidate]) {
        guard isSingleZhuyinSyllable(input),
              let lastExactZhIndex = ordered.lastIndex(where: {
                  $0.language == .zh && $0.edits.isEmpty && $0.source != .literal && $0.source != .learned
              }) else { return }
        let existing = Set(ordered[...lastExactZhIndex].map(\.text))
        let missing = exactChineseEntries(forKeys: input, limit: .max).filter { !existing.contains($0.text) }
        if !missing.isEmpty {
            ordered.insert(contentsOf: missing, at: lastExactZhIndex + 1)
        }
    }

    /// Prevents 3–4 key pure-ASCII strings with no exact dictionary match (`rex`, `env`, `npm`, `zsh`)
    /// from being mangled by non-transpose 1-edit fuzzy matches (`re`, `envy`, `bpm`, `ash`), while
    /// preserving real adjacent transpositions (`teh` → `the`).
    private static func shouldPreserveShortPureASCIILiteral(_ input: String, candidates: [Candidate]) -> Bool {
        let bytes = Array(input.utf8)
        guard (3...4).contains(bytes.count), bytes.allSatisfy(Decoder.isLetter) else { return false }
        if candidates.contains(where: { $0.edits.isEmpty && $0.source != .literal }) { return false }
        let hasTranspose = candidates.contains { candidate in
            guard candidate.edits.count == 1 else { return false }
            if case .transpose = candidate.edits[0] { return true }
            return false
        }
        return !hasTranspose
    }

    /// One decoding pass at a fixed edit budget, ordered per Spec 001 B6 / Spec 003.
    private func ranked(_ input: String, previousLanguage: Language?, budget: Int, maxMissing: Int) -> [Candidate] {
        let zhMatches = ZhMatches(stores: [lexicon.zh, .trie(userZh)], keys: Array(input.utf8), budget: budget, maxMissing: maxMissing)
        let protected = trailingEnglishWord(input)
        let keepsWord: (Candidate) -> Bool = { c in
            !c.edits.contains { protected.contains($0.position) }
        }
        let zh = zhCandidates(input, budget: budget, matches: zhMatches).filter(keepsWord)
        let en = enCandidates(input, budget: budget, maxMissing: maxMissing)

        let ordered: [Candidate]
        let zhExact = zh.contains { $0.edits.isEmpty }
        let enExact = en.contains { $0.edits.isEmpty }
        if zhExact != enExact {
            ordered = zhExact ? zh + en : en + zh
        } else if zhExact {
            ordered = (previousLanguage ?? .zh) == .zh ? zh + en : en + zh
        } else {
            let mixed = mixedCandidates(input, budget: budget, maxMissing: maxMissing, matches: zhMatches).filter(keepsWord)
            ordered = (zh + en + mixed).sorted { ($0.score, $1.text) > ($1.score, $0.text) }
        }
        return ordered
    }

    /// Spec 017: whether typing `key` after `buffer` still reads as Zhuyin. True when the keys after the
    /// buffer's last tone key, plus `key`, start some Chinese reading (`a` + `8` = ㄇㄚ), or when
    /// `buffer + key` decodes, without edits, to Chinese first (`hellosu` + `3` = hello 你).
    public func continuesChinese(_ buffer: String, with key: Character, previousLanguage: Language? = nil) -> Bool {
        let keys = Array(buffer.utf8)
        let start = keys.lastIndex(where: Decoder.toneKeys.contains).map { $0 + 1 } ?? 0
        let syllable = keys[start...] + Array(String(key).utf8)
        if isReadingStart(syllable) { return true }
        guard let top = decode(buffer + String(key), previousLanguage: previousLanguage).candidates.first else { return false }
        return top.language == .zh && top.edits.isEmpty && top.source != .literal
    }

    /// Whether `keys` is a Chinese reading in the lexicon or the personal words, or the start of one.
    /// Every reading has its tone keys, so keys without a tone only match inside one syllable.
    public func startsChineseReading(_ keys: String) -> Bool {
        isReadingStart(keys.utf8)
    }

    /// Whether `keys` is one whole syllable of the bundled lexicon that only misses its tone (`vu`, `go`), or one
    /// lowercase initial (`v`). Personal words do not count, and neither does any other start of a syllable.
    public func isTonelessSyllable(_ keys: String) -> Bool {
        if keys.utf8.count == 1, "qazwsxedcrfvtgbyhn".contains(keys) { return true }
        return !keys.isEmpty && !keys.utf8.contains(where: " 3467".utf8.contains)
            && " 3467".utf8.contains { lexicon.zh.node(for: Array(keys.utf8) + [$0]) != nil }
    }

    private func isReadingStart(_ keys: some Sequence<UInt8>) -> Bool {
        [lexicon.zh, .trie(userZh)].contains { $0.node(for: keys) != nil }
    }

    /// `isSameWord` (Spec 084 Behavior 9): a "never learn" word of these keys also blocks `chosen` when this is true
    /// for its text. Nil: only the exact text does.
    @discardableResult
    public func learn(input: String, chosen: String, precedingText: String = "",
                      isSameWord: ((String) -> Bool)? = nil) throws -> PersonalMemoryRecordResult {
        followPersonalMemorySwitch()
        defer { rebuildUserTries() }
        if let isSameWord {
            // Settings may have written the word a moment ago. When the file cannot be read, memory decides.
            if sharedUserDictionary, var dictionary = user as? UserDictionary {
                try? dictionary.refreshFromDisk()
                user = dictionary
            }
            if user.listTombstones().contains(where: { $0.keys == input && isSameWord($0.text) }) { return .blockedByTombstone }
        }
        if sharedUserDictionary, var dictionary = user as? UserDictionary {
            defer { user = dictionary }
            return try dictionary.recordOnDisk(keys: input, text: chosen, precedingText: precedingText,
                                         language: Self.language(of: chosen),
                                         newWord: newUserWord(input: input, chosen: chosen))
        }
        return try user.record(
            keys: input,
            text: chosen,
            precedingText: precedingText,
            language: Decoder.language(of: chosen),
            newWord: newUserWord(input: input, chosen: chosen),
            persist: true
        )
    }

    @discardableResult
    public func addManualEntry(keys: String, contextPrefix: String = "", text: String, language: Language) throws -> PersonalEntry {
        followPersonalMemorySwitch()
        defer { rebuildUserTries() }
        return try user.addManualEntry(
            keys: keys,
            contextPrefix: contextPrefix,
            text: text,
            language: language,
            newWord: newUserWord(input: keys, chosen: text),
            persist: true
        )
    }

    @discardableResult
    public func forget(entryID: UUID, addTombstone: Bool = false) throws -> Bool {
        followPersonalMemorySwitch()
        defer { rebuildUserTries() }
        return try user.forget(entryID: entryID, addTombstone: addTombstone, tombstoneID: nil, persist: true)
    }

    @discardableResult
    public func removeTombstone(id: UUID) throws -> Bool {
        followPersonalMemorySwitch()
        return try user.removeTombstone(id: id, persist: true)
    }

    public func listPersonalEntries() -> [PersonalEntry] {
        user.listEntries()
    }

    public func listPersonalTombstones() -> [PersonalTombstone] {
        user.listTombstones()
    }

    public var hasPreservedPersonalData: Bool {
        user.hasPreservedData
    }

    /// O(1) check whether any personal memory entries exist.
    public var hasPersonalEntries: Bool {
        user.hasEntries
    }

    /// Read-only personal memory lookup honoring Spec 048 context priority, decay, single-syllable
    /// promotion threshold, and tombstones (never mutates state or disk).
    public func learnedMatch(for keys: String, precedingText: String = "") -> PersonalEntry? {
        user.bestMatch(keys: keys, precedingText: precedingText)
    }

    /// True when `text` is an exact 0-edit Chinese entry for `keys` in either the bundled lexicon
    /// or the user word trie (checks all homophones, not just the top-10 Viterbi slice).
    public func containsExactChinese(_ text: String, forKeys keys: String) -> Bool {
        guard !text.isEmpty, !keys.isEmpty else { return false }
        if lexicon.containsChinese(text, keys: keys) { return true }
        if let node = userZh.node(for: keys.utf8),
           userZh.entries(at: node).contains(where: { $0.text == text }) {
            return true
        }
        return false
    }

    /// Spec 062 SP1: true when `text` is a word of the bundled lexicon for `keys` (the personal
    /// dictionary is not asked, so a learned phrase never moves a word boundary).
    public func isBundledChineseWord(_ text: String, forKeys keys: String) -> Bool {
        guard !text.isEmpty, !keys.isEmpty else { return false }
        return lexicon.containsChinese(text, keys: keys)
    }

    /// True when `keys` is a valid single-syllable Dachen Zhuyin key sequence with at least one
    /// single-character Chinese reading in the bundled lexicon or user dictionary.
    public func isSingleZhuyinSyllable(_ keys: String) -> Bool {
        isSingleZhuyinSyllable(keys, includePersonal: true)
    }

    /// Item #188: `includePersonal: false` reads the bundled lexicon only, so a mistaken personal
    /// entry (`yml → 準`) never turns letters into a "syllable" that hides the verbatim escape.
    public func isSingleZhuyinSyllable(_ keys: String, includePersonal: Bool) -> Bool {
        let bytes = Array(keys.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy(Layout.zhuyinKeys.contains) else { return false }
        var toneCount = 0
        for (i, b) in bytes.enumerated() where Decoder.toneKeys.contains(b) {
            toneCount += 1
            if i != bytes.count - 1 { return false }
        }
        guard toneCount <= 1 else { return false }
        if let node = lexicon.zh.node(for: bytes),
           lexicon.zh.containsEntry(at: node, where: { $0.text.count == 1 }) {
            return true
        }
        if includePersonal, let node = userZh.node(for: bytes),
           userZh.entries(at: node).contains(where: { $0.text.count == 1 }) {
            return true
        }
        return false
    }

    /// Item #188: true when the bundled lexicon (never `user.json`) has an exact 0-edit Chinese
    /// entry for `keys`.
    public func hasExactLexiconChinese(forKeys keys: String) -> Bool {
        let bytes = Array(keys.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy(Layout.zhuyinKeys.contains),
              let node = lexicon.zh.node(for: bytes) else { return false }
        return !lexicon.zh.entries(at: node).isEmpty
    }

    /// Returns exact 0-edit Chinese entries for `keys` directly from `userZh` and `lexicon.zh`
    /// without running Viterbi segmentation (prevents noisy unigram Cartesian combinations).
    public func exactChineseEntries(forKeys keys: String, limit: Int = 6) -> [Candidate] {
        let bytes = Array(keys.utf8)
        guard !bytes.isEmpty, bytes.allSatisfy(Layout.zhuyinKeys.contains) else { return [] }
        var out: [Candidate] = []
        var seen: Set<String> = []
        if let node = userZh.node(for: bytes) {
            for entry in userZh.entries(at: node) {
                guard seen.insert(entry.text).inserted else { continue }
                out.append(Candidate(
                    text: entry.text,
                    language: .zh,
                    edits: [],
                    score: Double(entry.logp),
                    source: .user,
                    segments: [.init(text: entry.text, language: .zh, isTail: false, end: bytes.count)]
                ))
                if out.count >= limit { return out }
            }
        }
        let entries: [Entry]
        if let homophones = zhuyinLexicon?.homophones(keys), !homophones.isEmpty {
            entries = homophones.map { Entry(text: $0.text, logp: $0.logp) }
        } else if let node = lexicon.zh.node(for: bytes) {
            entries = lexicon.zh.entries(at: node)
        } else {
            return out
        }
        for entry in entries {
            guard seen.insert(entry.text).inserted else { continue }
            out.append(Candidate(
                text: entry.text,
                language: .zh,
                edits: [],
                score: Double(entry.logp),
                source: .lexicon,
                segments: [.init(text: entry.text, language: .zh, isTail: false, end: bytes.count)]
            ))
            if out.count >= limit { return out }
        }
        return out
    }

    /// Dachen key readings of one Chinese character from the bundled lexicon, most frequent first.
    /// Spec 051 Behavior 3a: built on first use (the segment panel), not at launch; Spec 053 MF1:
    /// built once per lexicon and shared, not once per `Decoder`.
    public func zhuyinReadings(of character: Character) -> [String] {
        zhuyinLexicon?.readings(character) ?? (lexicon.sharedCharacterReadings()[character] ?? [])
    }

    public func zhuyinSyllableEnds(for keys: String) -> [Int]? { zhuyinLexicon?.syllableEnds(keys) }

    /// Spec 068 NR1: every legal syllable of the bundled lexicon with its characters. Not cached.
    public func singleCharacterSyllables() -> [LexiconSyllable] { lexicon.singleCharacterSyllables() }

    /// The `logp` assigned to count-0 entries in the bundled Zhuyin lexicon.
    public var zhZeroFrequencyLogp: Float { lexicon.zhZeroFrequencyLogp }

    /// Spec 010 / Spec 048 OD-3: clears auto-learned choices and words in memory while preserving manual entries and tombstones.
    public func clearUserDictionary() {
        followPersonalMemorySwitch()
        try? user.clearAutoEntries(persist: false)
        rebuildUserTries()
    }

    /// Spec 048 OD-3 secondary reset: clears all personal entries (auto + manual), words, and tombstones in memory.
    public func resetAllUserDictionary() {
        followPersonalMemorySwitch()
        try? user.resetAll(persist: false)
        rebuildUserTries()
    }

    /// Spec 048 SL12: applies an ID/opcode-only cross-process sync event to memory and rewrites disk atomically.
    public func applySyncEvent(_ event: PersonalMemorySyncEvent, persist: Bool = true) throws {
        followPersonalMemorySwitch()
        defer { rebuildUserTries() }
        if sharedUserDictionary, var dictionary = user as? UserDictionary {
            defer { user = dictionary }
            try dictionary.refreshFromDisk(discardingPending: event.opcode == .clearAuto || event.opcode == .resetAll)
        } else {
            try user.applySyncEvent(event, persist: persist)
        }
    }

    public func explain(_ input: String, previousLanguage: Language?) -> String {
        let result = decode(input, previousLanguage: previousLanguage)
        var lines = ["input: \"\(input)\" (\(input.count) keys)",
                     "fuzzy: \(result.fuzzyEnabled ? "on" : "off") (max edits \(result.maxEdits))"]
        for (i, c) in result.candidates.enumerated() {
            let edits = c.edits.isEmpty ? "none" : c.edits.map(\.description).joined(separator: ", ")
            let penalty = Decoder.penalty(c.edits)
            let parts = c.source == .literal || c.source == .learned || !c.segments.isEmpty ? "" :
                String(format: " = logp %.2f − penalty %.2f", c.score + penalty, penalty)
            let segments = c.source != .mixed && c.source != .partial ? "" : " segments: " + c.segments
                .map { "\($0.text)[\($0.isTail ? "tail" : $0.language.rawValue)]" }.joined(separator: " | ")
            lines.append("\(i + 1). \(c.text) [\(c.language.rawValue)] source=\(c.source.rawValue) score=\(String(format: "%.2f", c.score))\(parts) edits: \(edits)\(segments)")
        }
        return lines.joined(separator: "\n")
    }

    /// Per-decode memo of Zhuyin walks, shared by the Chinese and mixed DPs.
    private final class ZhMatches {
        private var memo: [Int: [(store: Int, match: Match)]] = [:]
        private let stores: [LexiconStore]
        private let keys: [UInt8]
        private let budget: Int
        private let maxMissing: Int

        init(stores: [LexiconStore], keys: [UInt8], budget: Int, maxMissing: Int) {
            self.stores = stores
            self.keys = keys
            self.budget = budget
            self.maxMissing = maxMissing
        }

        func from(_ start: Int) -> [(store: Int, match: Match)] {
            if let hit = memo[start] { return hit }
            let found = stores.indices.flatMap { t in
                fuzzyMatches(in: stores[t], input: keys, start: start, maxEdits: budget, requireEnd: false,
                             maxMissing: maxMissing).map { (t, $0) }
            }
            memo[start] = found
            return found
        }

        func store(_ t: Int) -> LexiconStore { stores[t] }
    }

    // MARK: - Zhuyin

    private struct Path {
        var score: Double
        var texts: [String]
        var ends: [Int] = []
        var edits: [Edit]
    }

    private func zhCandidates(_ input: String, budget: Int, matches: ZhMatches) -> [Candidate] {
        let keys = Array(input.utf8)
        guard keys.allSatisfy(Layout.zhuyinKeys.contains) else { return [] }
        let n = keys.count
        // Spec 006: keep the best `pathsPerCell` paths per (position, edits), not just one, so a
        // multi-phrase input still offers the runner-up segmentations.
        var best = [[[Path]]](repeating: [[Path]](repeating: [], count: budget + 1), count: n + 1)
        best[0][0] = [Path(score: 0, texts: [], edits: [])]
        var singles: [Candidate] = []

        func keep(_ path: Path, at end: Int, edits e: Int) {
            var cell = best[end][e]
            if let same = cell.firstIndex(where: { $0.texts == path.texts }) {
                guard cell[same].score < path.score else { return }
                cell.remove(at: same)
            }
            let slot = cell.firstIndex { $0.score < path.score } ?? cell.endIndex
            guard slot < Decoder.pathsPerCell else { return }
            cell.insert(path, at: slot)
            if cell.count > Decoder.pathsPerCell { cell.removeLast() }
            best[end][e] = cell
        }

        for i in 0..<n where best[i].contains(where: { !$0.isEmpty }) {
            for (t, m) in matches.from(i) {
                let store = matches.store(t)
                let source: Candidate.Source = t == 0 ? .lexicon : .user
                do {
                    let cost = Decoder.penalty(m.edits)
                    let top: Entry
                    if i == 0, m.end == n {
                        let entries = store.entries(at: m.node)
                        for entry in entries.prefix(10) {
                            singles.append(Candidate(text: entry.text, language: .zh, edits: m.edits,
                                                     score: Double(entry.logp) - cost, source: source,
                                                     segments: [.init(text: entry.text, language: .zh, isTail: false, end: n)]))
                        }
                        guard let first = entries.first else { continue }
                        top = first
                    } else {
                        guard let first = store.firstEntry(at: m.node) else { continue }
                        top = first
                    }
                    for e in 0...budget - m.edits.count {
                        for path in best[i][e] {
                            keep(Path(score: path.score + Double(top.logp) - cost,
                                      texts: path.texts + [top.text], ends: path.ends + [m.end], edits: path.edits + m.edits),
                                 at: m.end, edits: e + m.edits.count)
                        }
                    }
                }
            }
        }
        let sentences = best[n].flatMap { $0 }.filter { $0.texts.count > 1 }.map {
            Candidate(text: $0.texts.joined(), language: .zh, edits: $0.edits, score: $0.score, source: .lexicon,
                      segments: zip($0.texts, $0.ends).map { .init(text: $0, language: .zh, isTail: false, end: $1) })
        }
        return Decoder.rank(singles + sentences)
    }

    // MARK: - Mixed (Spec 003)

    /// Key range of an English word typed right after a completed syllable at the
    /// end of the input. No edit may touch those keys (Spec 003 Behavior 7): otherwise `這個`
    /// (two deletions) or `這個於` (y→6) beat `這個 is` / `這個 my`, since SCOWL scores short words low.
    private func trailingEnglishWord(_ input: String) -> Range<Int> {
        let keys = Array(input.utf8)
        var start = keys.count
        while start > 0, Decoder.isLetter(keys[start - 1]) { start -= 1 }
        guard start > 0, start < keys.count, Decoder.toneKeys.contains(keys[start - 1]),
              lexicon.containsEnglish(String(decoding: keys[start...], as: UTF8.self).lowercased())
        else { return 0..<0 }
        return start..<keys.count
    }

    private struct MixedPath {
        var score: Double
        var segments: [Candidate.Segment]
        var edits: [Edit]
    }

    private static func isLetter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
    private static let toneKeys = Set(" 6347".utf8)

    /// Splits the keys into Chinese phrases and English words (≥ 2 letters: every single
    /// letter is a lexicon word and would turn Zhuyin typos into "r 惡"), with an
    /// optional unfinished tail after a Chinese segment.
    private func mixedCandidates(_ input: String, budget: Int, maxMissing: Int, matches: ZhMatches) -> [Candidate] {
        let keys = Array(input.utf8)
        // Every mixed candidate has a Chinese segment, which ends in a typed tone key.
        guard keys.contains(where: Decoder.toneKeys.contains),
              keys.allSatisfy({ Layout.zhuyinKeys.contains($0) || Decoder.isLetter($0) }) else { return [] }
        let lower = Array(input.lowercased().utf8)
        let n = keys.count
        var best = [[MixedPath?]](repeating: [MixedPath?](repeating: nil, count: budget + 1), count: n + 1)
        best[0][0] = MixedPath(score: 0, segments: [], edits: [])
        var bestTail: MixedPath?

        func extend(_ i: Int, to end: Int, _ segment: Candidate.Segment, logp: Double, edits: [Edit]) {
            for e in 0...(budget - edits.count) {
                guard let path = best[i][e] else { continue }
                let switching = path.segments.last.map { $0.language != segment.language } ?? false
                let next = MixedPath(score: path.score + logp - Decoder.penalty(edits) - (switching ? Decoder.switchPenalty : 0),
                                     segments: path.segments + [segment], edits: path.edits + edits)
                let ne = e + edits.count
                if best[end][ne].map({ $0.score < next.score }) ?? true { best[end][ne] = next }
            }
        }

        for i in 0..<n where best[i].contains(where: { $0 != nil }) {
            for (t, m) in matches.from(i) {
                guard let top = matches.store(t).firstEntry(at: m.node) else { continue }
                extend(i, to: m.end, .init(text: top.text, language: .zh, isTail: false, end: m.end), logp: Double(top.logp), edits: m.edits)
            }
            // English words start the input or follow a completed syllable (a tone key).
            if Decoder.isLetter(keys[i]), i == 0 || Decoder.toneKeys.contains(keys[i - 1]) {
                for store in [lexicon.en, .trie(userEn)] {
                    for m in fuzzyMatches(in: store, input: lower, start: i, maxEdits: budget, requireEnd: false, maxMissing: maxMissing)
                    where (i..<m.end).allSatisfy({ Decoder.isLetter(keys[$0]) }) {
                        guard let top = store.firstEntry(at: m.node), top.text.count >= 2 else { continue }
                        let segment = Candidate.Segment(text: top.text, language: .en, isTail: false, end: m.end)
                        extend(i, to: m.end, segment, logp: Double(top.logp), edits: m.edits)
                        if m.end < n, keys[m.end] == 32 {
                            let spaced = Candidate.Segment(text: top.text, language: .en, isTail: false, end: m.end + 1)
                            extend(i, to: m.end + 1, spaced, logp: Double(top.logp), edits: m.edits)
                        }
                    }
                }
            }
            let tail = n - i
            // A tail must be how some syllable starts (ㄨ yes, ㄜㄧ no); otherwise it is a typo for fuzzy fixing.
            // Toneless syllable starts are at most 3 keys (ㄒㄧㄤ), so no explicit length cap is needed.
            if tail > 0, !keys[i...].contains(where: Decoder.toneKeys.contains),
               lexicon.zh.node(for: keys[i...]) != nil {
                let text = String(decoding: keys[i...], as: UTF8.self)
                // Any prefix may carry edits: garbage tails (zxv) are already excluded by the
                // syllable-start rule above (Spec 005 relaxed Spec 003 X7).
                for case let path? in best[i] where path.segments.last?.language == .zh {
                    // After an edited prefix the tail costs one more edit, so dropping a real key to
                    // leave a tail (理e, −g) never beats a one-key fix of a full parse (理事).
                    let extra = path.edits.isEmpty ? 0 : Decoder.editPenalty
                    let next = MixedPath(score: path.score - Decoder.tailPenalty(keys: tail) - extra,
                                         segments: path.segments + [.init(text: text, language: .zh, isTail: true, end: n)], edits: path.edits)
                    if bestTail.map({ $0.score < next.score }) ?? true { bestTail = next }
                }
            }
        }

        // Spec 005: nothing parses the whole input → longest parsed prefix + the remaining keys
        // as typed, ranked below every real parse (but above the bare literal).
        var remainder: MixedPath?
        // Only for long inputs where most keys parsed; short garbage (`123`, `JI3`) stays literal.
        if n >= Decoder.remainderMinKeys, best[n].allSatisfy({ $0 == nil }), bestTail == nil,
           let i = (1..<n).last(where: { i in best[i].contains { $0?.segments.isEmpty == false } }), i * 2 >= n,
           let path = best[i].compactMap({ $0 }).max(by: { $0.score < $1.score }) {
            let rest = String(decoding: keys[i...], as: UTF8.self)
            remainder = MixedPath(score: path.score - Decoder.editPenalty * Double(n - i),
                                  segments: path.segments + [.init(text: rest, language: .zh, isTail: true, end: n)],
                                  edits: path.edits)
        }

        // Tails live apart from full parses so a 0-edit parse is never displaced by one.
        return (best[n].compactMap { $0 } + [bestTail, remainder].compactMap { $0 }).filter { path in
            path.segments.contains(where: \.isTail) || Set(path.segments.map(\.language)).count > 1
        }.map { path in
            let text = Candidate.Segment.join(path.segments)
            let hasTail = path.segments.contains(where: \.isTail)
            let language = path.segments.last(where: { !$0.isTail })?.language ?? .zh
            return Candidate(text: text, language: language, edits: path.edits, score: path.score,
                             source: hasTail ? .partial : .mixed, segments: path.segments)
        }
    }

    // MARK: - English

    private func enCandidates(_ input: String, budget: Int, maxMissing: Int) -> [Candidate] {
        var word = input.lowercased()
        while word.hasSuffix(" ") { word.removeLast() }
        let keys = Array(word.utf8)
        guard !keys.isEmpty, keys.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return [] }
        var out: [Candidate] = []
        for (store, source) in [(lexicon.en, Candidate.Source.lexicon), (.trie(userEn), .user)] {
            for m in fuzzyMatches(in: store, input: keys, start: 0, maxEdits: budget, requireEnd: true, maxMissing: maxMissing) {
                for entry in store.entries(at: m.node) {
                    out.append(Candidate(text: entry.text, language: .en, edits: m.edits,
                                         score: Double(entry.logp) - Decoder.penalty(m.edits), source: source))
                }
            }
        }
        return Decoder.rank(out)
    }

    /// Exact (0-edit) candidates first, then by score; one row per text.
    private static func rank(_ candidates: [Candidate]) -> [Candidate] {
        var seen = Set<String>()
        return candidates
            .sorted { ($0.edits.isEmpty ? 0 : 1, -$0.score, $0.text) < ($1.edits.isEmpty ? 0 : 1, -$1.score, $1.text) }
            .filter { seen.insert($0.text).inserted }
            .prefix(candidateLimit)
            .map { $0 }
    }

    // MARK: - User dictionary

    private static func language(of text: String) -> Language {
        text.unicodeScalars.allSatisfy(\.isASCII) ? .en : .zh
    }

    private func newUserWord(input: String, chosen: String) -> UserDictionary.Word? {
        if Decoder.language(of: chosen) == .en {
            let keys = chosen.lowercased()
            guard !lexicon.containsEnglish(keys), keys.utf8.allSatisfy({ (97...122).contains($0) || $0 == 39 }) else { return nil }
            return .init(text: chosen, language: .en, keys: keys)
        }
        guard !lexicon.containsChinese(chosen, keys: input), input.utf8.allSatisfy(Layout.zhuyinKeys.contains) else { return nil }
        return .init(text: chosen, language: .zh, keys: input)
    }

    private func rebuildUserTries() {
        rankingVersion = RankingVersion()
        func trie(_ language: Language) -> Trie {
            Trie(rows: user.words.filter { $0.language == language }
                .map { (Array($0.keys.utf8), Entry(text: $0.text, logp: Decoder.userWordLogp)) })
        }
        userZh = trie(.zh)
        userEn = trie(.en)
    }
}
