// Spec 045 HW18: pure-Swift deterministic verbatim-context-echo guard and retry helper for
// Qwen3-ASR 1.7B. Zero external imports (pure Swift stdlib) so it compiles cleanly into
// `TaipoQwenHelper`, `TaipoVoice`, `TaipoIME`, and iOS targets without changing protocol v2 frames.

public enum QwenContextEchoGuard {
    public enum MatchKind: Equatable, Sendable {
        /// The entire decoded chunk consists solely of an ordered slice of context hotwords.
        case fullChunk
        /// The final sentence (after sentence-ending punctuation) consists solely of an ordered
        /// slice of context hotwords, preceded by non-empty speech.
        case trailingSentence
    }

    /// Parses ordered, non-empty hotword terms from a sanitized comma-separated `context` string.
    public static func parseContextTerms(_ context: String) -> [String] {
        guard !context.isEmpty else { return [] }
        var terms: [String] = []
        var current = String.UnicodeScalarView()
        for scalar in context.unicodeScalars {
            if scalar == "," {
                let trimmed = trimWhitespace(current)
                if !trimmed.isEmpty { terms.append(trimmed) }
                current.removeAll(keepingCapacity: true)
            } else {
                current.append(scalar)
            }
        }
        let trimmed = trimWhitespace(current)
        if !trimmed.isEmpty { terms.append(trimmed) }
        return terms
    }

    /// Detects whether `text` is a verbatim ordered echo of `context` hotwords, either across the
    /// entire chunk (`.fullChunk`) or as a trailing sentence after sentence-ending punctuation
    /// (`.trailingSentence`).
    public static func detect(text: String, context: String) -> MatchKind? {
        let terms = parseContextTerms(context)
        guard terms.count >= 2 else { return nil }
        if isVerbatimHotwordList(text, terms: terms) {
            return .fullChunk
        }
        let scalars = Array(text.unicodeScalars)
        var end = scalars.count
        while end > 0, isEdgePunctuationOrWhitespace(scalars[end - 1]) {
            end -= 1
        }
        guard end > 0 else { return nil }
        var boundary: Int?
        var i = end - 1
        while i >= 0 {
            if isSentenceBoundary(scalars[i]) {
                boundary = i
                break
            }
            i -= 1
        }
        guard let boundary else { return nil }
        let hasPrefixContent = scalars[0 ..< boundary].contains { !isEdgePunctuationOrWhitespace($0) }
        guard hasPrefixContent else { return nil }
        let tail = String(String.UnicodeScalarView(scalars[(boundary + 1)...]))
        return isVerbatimHotwordList(tail, terms: terms) ? .trailingSentence : nil
    }

    /// True when `text` is empty or contains only standalone Mandarin fillers (`嗯`/`呃`/`欸`)
    /// plus optional whitespace/punctuation. Matches `FillerFilter.fillers` so an empty-context
    /// retry of a noise-only chunk returning `"嗯。"` collapses cleanly to `""`.
    public static func isStandaloneFiller(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            if isSeparatorScalar(scalar) { continue }
            if scalar != "\u{55EF}" && scalar != "\u{5443}" && scalar != "\u{6B38}" {
                return false
            }
        }
        return true
    }

    /// Runs `initial` with `context`; if `context` is non-empty and `detect` triggers, retries with
    /// `retryEmpty` (empty context on the same in-memory audio). For `.fullChunk`, a filler-only or
    /// empty retry collapses to `""`, while real spoken speech is preserved verbatim.
    public static func transcribeWithEchoRetry(
        context: String,
        initial: () throws -> String,
        retryEmpty: () throws -> String
    ) rethrows -> String {
        let first = try initial()
        guard !context.isEmpty, let match = detect(text: first, context: context) else {
            return first
        }
        let retried = try retryEmpty()
        switch match {
        case .fullChunk:
            return isStandaloneFiller(retried) ? "" : retried
        case .trailingSentence:
            return retried
        }
    }

    // MARK: - Helpers

    private static func isVerbatimHotwordList(_ segment: String, terms: [String]) -> Bool {
        let core = trimEdgePunctuationAndWhitespace(segment)
        guard !core.isEmpty else { return false }
        let coreScalars = Array(core.lowercased().unicodeScalars)
        let termScalars = terms.map { Array($0.lowercased().unicodeScalars) }.filter { !$0.isEmpty }
        guard termScalars.count >= 2 else { return false }

        for start in 0 ..< (termScalars.count - 1) {
            let first = termScalars[start]
            guard matches(coreScalars, at: 0, term: first) else { continue }
            var pos = first.count
            var matched = 1
            var sawListSeparator = false
            var idx = start + 1

            while idx < termScalars.count, pos < coreScalars.count {
                let sepStart = pos
                while pos < coreScalars.count, isListSeparator(coreScalars[pos]) {
                    if isExplicitListPunctuation(coreScalars[pos]) {
                        sawListSeparator = true
                    }
                    pos += 1
                }
                guard pos > sepStart else { break }
                let term = termScalars[idx]
                guard matches(coreScalars, at: pos, term: term) else { break }
                pos += term.count
                matched += 1
                idx += 1
            }

            if pos == coreScalars.count {
                if matched >= 3 { return true }
                if matched == 2, sawListSeparator { return true }
            }
        }
        return false
    }

    private static func matches(_ haystack: [Unicode.Scalar], at offset: Int, term: [Unicode.Scalar]) -> Bool {
        guard offset + term.count <= haystack.count else { return false }
        for k in 0 ..< term.count {
            if haystack[offset + k] != term[k] { return false }
        }
        return true
    }

    private static func trimWhitespace(_ scalars: String.UnicodeScalarView) -> String {
        let arr = Array(scalars)
        var lo = 0
        var hi = arr.count
        while lo < hi, arr[lo].properties.isWhitespace { lo += 1 }
        while hi > lo, arr[hi - 1].properties.isWhitespace { hi -= 1 }
        return String(String.UnicodeScalarView(arr[lo ..< hi]))
    }

    private static func trimEdgePunctuationAndWhitespace(_ text: String) -> String {
        let arr = Array(text.unicodeScalars)
        var lo = 0
        var hi = arr.count
        while lo < hi, isEdgePunctuationOrWhitespace(arr[lo]) { lo += 1 }
        while hi > lo, isEdgePunctuationOrWhitespace(arr[hi - 1]) { hi -= 1 }
        return String(String.UnicodeScalarView(arr[lo ..< hi]))
    }

    private static func isSentenceBoundary(_ s: Unicode.Scalar) -> Bool {
        switch s {
        case "。", "！", "？", "!", "?", "\n": return true
        default: return false
        }
    }

    private static func isExplicitListPunctuation(_ s: Unicode.Scalar) -> Bool {
        switch s {
        case ",", "，", "、", ";", "；": return true
        default: return false
        }
    }

    private static func isListSeparator(_ s: Unicode.Scalar) -> Bool {
        s.properties.isWhitespace || isExplicitListPunctuation(s)
    }

    private static func isEdgePunctuationOrWhitespace(_ s: Unicode.Scalar) -> Bool {
        if s.properties.isWhitespace { return true }
        switch s {
        case ".", ",", "，", "、", "。", "!", "！", "?", "？", ";", "；", ":", "：",
             "\"", "'", "「", "」", "『", "』", "（", "）", "(", ")", "…", "—", "～", "·", "•":
            return true
        default:
            return false
        }
    }

    private static func isSeparatorScalar(_ s: Unicode.Scalar) -> Bool {
        if isEdgePunctuationOrWhitespace(s) { return true }
        let v = s.value
        if (v >= 0x21 && v <= 0x2F) || (v >= 0x3A && v <= 0x40) || (v >= 0x5B && v <= 0x60) || (v >= 0x7B && v <= 0x7E) {
            return true
        }
        return (v >= 0x3000 && v <= 0x303F) || (v >= 0xFF01 && v <= 0xFF0F)
            || (v >= 0xFF1A && v <= 0xFF20) || (v >= 0xFF3B && v <= 0xFF40) || (v >= 0xFF5B && v <= 0xFF65)
    }
}
