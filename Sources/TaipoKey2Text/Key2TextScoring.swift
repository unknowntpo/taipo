import Foundation

/// One labeled segment of a Kafka-style typing evaluation case (Spec 043 KX38 / Spec 046).
public struct Key2TextEvalSegment: Decodable, Equatable, Sendable {
    public let text: String
    public let lang: String
    public let keys: String

    public init(text: String, lang: String, keys: String) {
        self.text = text
        self.lang = lang
        self.keys = keys
    }
}

/// One evaluation input step produced by clause or piece splitting.
public enum Key2TextEvalPiece: Equatable, Sendable {
    case model(keys: String)
    case verbatim(String)
}

/// Unified strict/loose scoring, clause splitting (`eval-clauses`), and English token retention
/// for `taipo-key2text`. Pure Foundation (no AppKit/CoreML).
public enum Key2TextScoring {
    /// Legacy loose normalization (`MER.normalize` full-width to half-width, lowercase, all whitespace
    /// removed). Kept strictly as a parallel reference alongside `strictEqual`, never as a gate.
    public static func looseCompact(_ text: String) -> String {
        if let compact = SharedRustKey2Text.scoring.active?.looseCompact(text) { return compact }
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0xFF01 ... 0xFF5E).contains(v) {
                scalars.append(Unicode.Scalar(v - 0xFEE0)!)
            } else if !scalar.properties.isWhitespace {
                scalars.append(scalar)
            }
        }
        return String(scalars).lowercased().filter { !$0.isWhitespace }
    }

    public static func looseEqual(_ lhs: String, _ rhs: String) -> Bool {
        looseCompact(lhs) == looseCompact(rhs)
    }

    /// Unified strict normalization:
    /// 1. Inter-ASCII-word spaces preserved (whitespace collapsed to single space, kept iff both neighbors <= 0x7F).
    /// 2. Case preserved when `caseSensitive == true` (primary gate); lowercased when `false` (`strict_ci`).
    /// 3. NFC only (never NFKC), so full-width punctuation never collapses into half-width ASCII.
    /// 4. CJK/non-ASCII boundary spaces ignored (spaces adjacent to any scalar > 0x7F are removed).
    public static func strictNormalize(_ text: String, caseSensitive: Bool = true) -> String {
        if let rust = SharedRustKey2Text.scoring.active,
           let normalized = rust.strictNormalize(nfc: text.precomposedStringWithCanonicalMapping, caseSensitive: caseSensitive) {
            return normalized
        }
        var normalized = text.precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !caseSensitive { normalized = normalized.lowercased() }

        var collapsed: [UnicodeScalar] = []
        collapsed.reserveCapacity(normalized.unicodeScalars.count)
        var prevSpace = false
        for scalar in normalized.unicodeScalars {
            if scalar.properties.isWhitespace {
                if !prevSpace {
                    collapsed.append(UnicodeScalar(0x20))
                    prevSpace = true
                }
            } else {
                collapsed.append(scalar)
                prevSpace = false
            }
        }

        var out = String.UnicodeScalarView()
        out.reserveCapacity(collapsed.count)
        for index in collapsed.indices {
            let scalar = collapsed[index]
            if scalar.value == 0x20 {
                let prevASCII = index > 0 && collapsed[index - 1].value <= 0x7F
                let nextASCII = index + 1 < collapsed.count && collapsed[index + 1].value <= 0x7F
                if prevASCII && nextASCII { out.append(scalar) }
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    public static func strictEqual(_ lhs: String, _ rhs: String, caseSensitive: Bool = true) -> Bool {
        strictNormalize(lhs, caseSensitive: caseSensitive) == strictNormalize(rhs, caseSensitive: caseSensitive)
    }

    /// Whole-sentence direct keys: inserts `" "` after an English segment unless followed by punctuation.
    public static func directKeys(_ segments: [Key2TextEvalSegment]) -> String {
        var out = ""
        for (index, segment) in segments.enumerated() {
            out += segment.keys
            if segment.lang == "en", index + 1 < segments.count, segments[index + 1].lang != "punct" {
                out += " "
            }
        }
        return out
    }

    /// Clause-level whole-sentence splitting (`eval-clauses`): keeps all consecutive Chinese and
    /// English segments in one buffer, splitting only at punctuation segments emitted verbatim.
    public static func clausePieces(_ segments: [Key2TextEvalSegment]) -> [Key2TextEvalPiece] {
        var pieces: [Key2TextEvalPiece] = []
        var clause: [Key2TextEvalSegment] = []
        for segment in segments {
            if segment.lang == "punct" {
                if !clause.isEmpty {
                    pieces.append(.model(keys: directKeys(clause)))
                    clause.removeAll(keepingCapacity: true)
                }
                pieces.append(.verbatim(segment.text))
            } else {
                clause.append(segment)
            }
        }
        if !clause.isEmpty {
            pieces.append(.model(keys: directKeys(clause)))
        }
        return pieces
    }

    /// Multiset-accurate English token retention count (`[A-Za-z0-9]+(?:[-._][A-Za-z0-9]+)*`).
    public static func countEnglishIntact(
        segments: [Key2TextEvalSegment],
        got: String,
        caseSensitive: Bool = true
    ) -> (intact: Int, total: Int) {
        if let rust = SharedRustKey2Text.scoring.active,
           let counts = rust.countEnglishIntact(
               english: segments.filter { $0.lang == "en" }.map(\.text.precomposedStringWithCanonicalMapping),
               gotNFC: got.precomposedStringWithCanonicalMapping, caseSensitive: caseSensitive) {
            return counts
        }
        let haystack = caseSensitive
            ? got.precomposedStringWithCanonicalMapping
            : got.precomposedStringWithCanonicalMapping.lowercased()
        var counts: [String: Int] = [:]
        for token in extractEnglishTokens(haystack) {
            counts[token, default: 0] += 1
        }
        var intact = 0
        var total = 0
        for segment in segments where segment.lang == "en" {
            let trimmed = segment.text.precomposedStringWithCanonicalMapping
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            total += 1
            let target = caseSensitive ? trimmed : trimmed.lowercased()
            if let remaining = counts[target], remaining > 0 {
                counts[target] = remaining - 1
                intact += 1
            }
        }
        return (intact, total)
    }

    static func extractEnglishTokens(_ text: String) -> [String] {
        func isAlnum(_ s: UnicodeScalar) -> Bool {
            (0x30 ... 0x39).contains(s.value)
                || (0x41 ... 0x5A).contains(s.value)
                || (0x61 ... 0x7A).contains(s.value)
        }
        func isJoiner(_ s: UnicodeScalar) -> Bool {
            s.value == 0x2D || s.value == 0x2E || s.value == 0x5F
        }
        let scalars = Array(text.unicodeScalars)
        var tokens: [String] = []
        var i = 0
        while i < scalars.count {
            guard isAlnum(scalars[i]) else { i += 1; continue }
            var end = i + 1
            while end < scalars.count {
                if isAlnum(scalars[end]) {
                    end += 1
                } else if isJoiner(scalars[end]), end + 1 < scalars.count, isAlnum(scalars[end + 1]) {
                    end += 2
                } else {
                    break
                }
            }
            tokens.append(String(String.UnicodeScalarView(scalars[i ..< end])))
            i = end
        }
        return tokens
    }
}
