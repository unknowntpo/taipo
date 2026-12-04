import Foundation
import TaipoVoiceHelperProtocol

/// Spec 045 (OD1=A, OD3=A): pure-Swift personal hotwords formatting and local storage for Qwen3-ASR
/// `context` prompting. Foundation-only (no AppKit / InputMethodKit / SwiftUI), so it compiles
/// directly into both macOS and iOS targets.
public enum VoiceHotwords {
    /// Default UTF-8 byte cap for the formatted `context` string (OD3=A).
    public static let maxContextBytes = 2_048
    /// Plain comma-space separator between formatted hotword terms (OD3=A).
    public static let separator = ", "
    /// Local storage file name under `VoiceSettings.supportDirectory` (OD1=A).
    public static let fileName = "voice-hotwords.txt"

    public struct Formatted: Equatable, Sendable {
        /// Normalized, sanitized, deduplicated terms included within the byte cap.
        public let terms: [String]
        /// Total valid sanitized unique terms parsed from the raw input (before capping).
        public let totalTerms: Int
        /// Comma-separated context string (`""` when `terms` is empty).
        public let context: String
        /// UTF-8 byte count of `context`.
        public let utf8Bytes: Int
        /// True when one or more valid terms were omitted to stay within `maxBytes`.
        public let truncated: Bool

        public init(terms: [String], totalTerms: Int, context: String) {
            self.terms = terms
            self.totalTerms = totalTerms
            self.context = context
            self.utf8Bytes = context.utf8.count
            self.truncated = terms.count < totalTerms
        }
    }

    /// Parses raw hotwords text (one term per line or separated by `,`, `，`, `、`; `#` comment lines
    /// and blank lines ignored), strips Qwen special tokens and control characters, and deduplicates
    /// case-insensitively while preserving first-seen spelling and order.
    public static func parseTerms(_ raw: String) -> [String] {
        var terms: [String] = []
        var seen = Set<String>()
        for line in raw.split(whereSeparator: \.isNewline) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedLine.isEmpty || trimmedLine.hasPrefix("#") { continue }
            for piece in trimmedLine.split(whereSeparator: { $0 == "," || $0 == "，" || $0 == "、" }) {
                let cleaned = VoiceHelperFrame.sanitizeQwenContext(String(piece))
                guard !cleaned.isEmpty else { continue }
                if seen.insert(cleaned.lowercased()).inserted {
                    terms.append(cleaned)
                }
            }
        }
        return terms
    }

    /// Formats raw hotwords into a sanitized, deduplicated, comma-separated `context` string bounded
    /// strictly to `maxBytes` UTF-8 bytes on whole-term boundaries.
    public static func format(_ raw: String, maxBytes: Int = maxContextBytes) -> Formatted {
        let allTerms = parseTerms(raw)
        let cap = max(0, min(maxBytes, VoiceHelperFrame.maxQwenContextBytes))
        let sepBytes = separator.utf8.count
        var kept: [String] = []
        var usedBytes = 0
        for term in allTerms {
            let termBytes = term.utf8.count
            let needed = kept.isEmpty ? termBytes : sepBytes + termBytes
            guard usedBytes + needed <= cap else { break }
            kept.append(term)
            usedBytes += needed
        }
        let context = kept.joined(separator: separator)
        return Formatted(terms: kept, totalTerms: allTerms.count, context: context)
    }
}

/// Spec 045 (OD1=A): local-only file persistence for personal voice hotwords (`voice-hotwords.txt`).
/// Same privacy tier as `user.json`: never logged, never uploaded, never bundled.
public enum VoiceHotwordsStore {
    public static var defaultURL: URL {
        VoiceSettings.supportDirectory.appendingPathComponent(VoiceHotwords.fileName)
    }

    /// Reads the raw UTF-8 hotwords file; returns `""` when missing or unreadable.
    public static func loadRaw(at url: URL = defaultURL) -> String {
        guard let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    public static func loadFormatted(at url: URL = defaultURL,
                                     maxBytes: Int = VoiceHotwords.maxContextBytes) -> VoiceHotwords.Formatted {
        VoiceHotwords.format(loadRaw(at: url), maxBytes: maxBytes)
    }

    public static func loadContext(at url: URL = defaultURL,
                                   maxBytes: Int = VoiceHotwords.maxContextBytes) -> String {
        loadFormatted(at: url, maxBytes: maxBytes).context
    }

    /// Atomically persists the raw UTF-8 hotwords text, creating parent directories as needed, then
    /// posts `notify` (default: `VoiceSettings.postVoiceSettingsChanged`) only after the write succeeds.
    public static func save(
        raw: String,
        at url: URL = defaultURL,
        notify: () -> Void = VoiceSettings.postVoiceSettingsChanged
    ) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(raw.utf8).write(to: url, options: .atomic)
        notify()
    }

    /// Concise status line for Settings UI (numbers only, never echoes raw terms).
    public static func summaryText(for formatted: VoiceHotwords.Formatted,
                                   maxBytes: Int = VoiceHotwords.maxContextBytes) -> String {
        if formatted.terms.isEmpty {
            return formatted.totalTerms > 0
                ? "已套用 0／\(formatted.totalTerms) 個詞（超過 \(maxBytes) bytes 上限）"
                : "尚未設定熱詞（0 / \(maxBytes) bytes）"
        }
        if formatted.truncated {
            return "已套用 \(formatted.terms.count)／\(formatted.totalTerms) 個詞（\(formatted.utf8Bytes) / \(maxBytes) bytes，其餘已略過）"
        }
        return "已套用 \(formatted.terms.count) 個詞（\(formatted.utf8Bytes) / \(maxBytes) bytes）"
    }
}
