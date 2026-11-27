import Foundation

/// Exp 3 (evaluation only): builds whisper.cpp `initial_prompt` strings from vocabulary lists.
/// Pure logic; the token counter is injected so tests do not need a model.
public enum PromptBuilder {
    /// whisper.cpp b5454 keeps at most `min(n_max_text_ctx, n_text_ctx/2) - 1` prompt tokens
    /// (one slot goes to the `<|startofprev|>` marker); Breeze-ASR-25 has n_text_ctx = 448.
    public static func maxPromptTokens(nTextCtx: Int, nMaxTextCtx: Int = 16384) -> Int {
        max(0, min(nMaxTextCtx, nTextCtx / 2) - 1)
    }

    /// ASCII words in `text` (letters first, then letters, digits, `'`, `+`, `.`, `-`), trailing `.'-` trimmed,
    /// de-duplicated case-insensitively, first spelling and order kept.
    public static func englishTerms(in text: String) -> [String] {
        var terms: [String] = []
        var seen = Set<String>()
        var current = ""
        func flush() {
            while let last = current.last, ".'-".contains(last) { current.removeLast() }
            if !current.isEmpty, seen.insert(current.lowercased()).inserted { terms.append(current) }
            current = ""
        }
        for ch in text {
            if ch.isASCII, ch.isLetter {
                current.append(ch)
            } else if !current.isEmpty, ch.isASCII, ch.isNumber || "'+.-".contains(ch) {
                current.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return terms
    }

    /// Words from a sherpa-style hotwords file (`WORD [WORD...] :score` per line); the score is dropped.
    public static func hotwordTerms(fileContents: String) -> [String] {
        fileContents.split(whereSeparator: \.isNewline).compactMap { line in
            let words = line.split(separator: " ").filter { !$0.hasPrefix(":") }
            return words.isEmpty ? nil : words.joined(separator: " ")
        }
    }

    /// The prompt text for a word list; one fixed format for every condition.
    public static func render(_ words: [String]) -> String {
        words.isEmpty ? "" : " " + words.joined(separator: ", ")
    }

    public struct Built: Equatable, Sendable {
        public let prompt: String
        public let words: [String]
        public let tokens: Int
        public let goldKept: Int
        public let distractorsKept: Int
    }

    /// Takes `gold` words first, then `distractors` (at most `maxDistractors`), stopping before the
    /// rendered prompt exceeds `maxTokens`. With `rng`, the kept words are shuffled; if the shuffle pushes
    /// the count over the cap, trailing distractors are dropped until it fits.
    public static func build<R: RandomNumberGenerator>(
        gold: [String],
        distractors: [String],
        maxDistractors: Int = .max,
        maxTokens: Int,
        tokenCount: (String) -> Int,
        rng: inout R,
        shuffle: Bool = true
    ) -> Built {
        var kept: [String] = []
        var goldKept = 0
        for word in gold where tokenCount(render(kept + [word])) <= maxTokens {
            kept.append(word)
            goldKept += 1
        }
        var extra: [String] = []
        for word in distractors where extra.count < maxDistractors {
            if tokenCount(render(kept + extra + [word])) <= maxTokens { extra.append(word) } else { break }
        }
        var words = kept + extra
        if shuffle { words.shuffle(using: &rng) }
        let goldSet = Set(kept)
        while tokenCount(render(words)) > maxTokens, let idx = words.lastIndex(where: { !goldSet.contains($0) }) {
            words.remove(at: idx)
            extra.removeLast()
        }
        let prompt = render(words)
        return Built(prompt: prompt, words: words, tokens: tokenCount(prompt), goldKept: goldKept, distractorsKept: extra.count)
    }

    /// Distractor pool for one sentence: every term from the other sentences, minus the sentence's own
    /// terms (case-insensitive), shuffled with `rng`.
    public static func distractorPool<R: RandomNumberGenerator>(
        allTerms: [String],
        excluding gold: [String],
        rng: inout R
    ) -> [String] {
        let goldLower = Set(gold.map { $0.lowercased() })
        var seen = Set<String>()
        var pool = allTerms.filter { !goldLower.contains($0.lowercased()) && seen.insert($0.lowercased()).inserted }
        pool.shuffle(using: &rng)
        return pool
    }

    /// Per-sentence seed: FNV-1a 64 of the id mixed with `base`, so a sentence gets the same prompt
    /// whatever `--limit` or order is used.
    public static func stableSeed(base: UInt64, id: String) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in id.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01b3
        }
        return hash ^ (base &* 0x9e37_79b9_7f4a_7c15)
    }
}

/// SplitMix64; deterministic across runs and platforms.
public struct SplitMix64: RandomNumberGenerator {
    private var state: UInt64
    public init(seed: UInt64) { state = seed }
    public mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
