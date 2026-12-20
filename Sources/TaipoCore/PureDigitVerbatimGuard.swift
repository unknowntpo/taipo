/// Standalone whole-buffer pure-digit verbatim guard (independent of `Lexicon`).
///
/// Uses a fixed constant table of the 35 toned pure-digit Dachen Zhuyin syllables so unpartitionable
/// numeric buffers (phone numbers, years, OTPs, hyphenated phones) bypass the AI model in 0 ms and
/// never write to `user.json`, while valid pure-digit Zhuyin Chinese (`184184` 爸爸, `28604` 答案,
/// `284` 大, `56` 直) still routes to the model with zero false skips.
public enum PureDigitVerbatimGuard {
    /// Complete set of 35 toned Dachen Zhuyin syllables spelled exclusively with ASCII digits (`0–9`).
    public static let pureDigitZhuyinSyllables: Set<String> = [
        // 0 = ㄢ (tones 3, 4, 6)
        "03", "04", "06",
        // 1 = ㄅ + 0/8/9 (ㄢ/ㄚ/ㄞ)
        "103", "104",
        "183", "184", "186", "187",
        "193", "194", "196",
        // 2 = ㄉ + 0/8/9 (ㄢ/ㄚ/ㄞ)
        "203", "204",
        "283", "284", "286",
        "293", "294",
        // 5 = ㄓ (tones 3, 4, 6) + 0/8/9 (ㄢ/ㄚ/ㄞ)
        "53", "54", "56",
        "503", "504",
        "583", "584", "586",
        "593", "594", "596",
        // 8 = ㄚ (tones 4, 7), 9 = ㄞ (tones 3, 4, 6)
        "84", "87",
        "93", "94", "96",
    ]

    /// Includes toned `ㄦ` (`-3`, `-4`, `-6`) so valid hyphen-containing Zhuyin sequences
    /// (e.g. `284-4` 大二, `193-4` 百二, `56-6` 姪兒) are never misclassified as phone numbers.
    private static let pureDigitOrErZhuyinSyllables: Set<String> =
        pureDigitZhuyinSyllables.union(["-3", "-4", "-6"])

    /// True when the whole buffer is strictly a protected pure-digit or phone-hyphenated number
    /// that cannot be partitioned into toned pure-digit Zhuyin syllables.
    public static func isProtected(_ keys: String) -> Bool {
        if let answer = SharedRustDigitGuard.active?(keys) { return answer }
        let bytes = Array(keys.utf8)
        guard !bytes.isEmpty else { return false }

        var hasHyphen = false
        for b in bytes {
            if b == 45 /* '-' */ {
                hasHyphen = true
            } else if !(48...57).contains(b) {
                return false
            }
        }

        if !hasHyphen {
            // Length 1–2 may be a single Zhuyin key or unfinished syllable (e.g. `2`, `18`, `11`).
            guard bytes.count >= 3 else { return false }
            return !canPartition(bytes, using: pureDigitZhuyinSyllables)
        }

        // Phone-hyphenated format: no leading/trailing `-`, no `--`, >= 2 groups, each group >= 2 digits, total >= 4 digits.
        guard bytes.first != 45, bytes.last != 45 else { return false }
        var groupCount = 1
        var currentGroupLen = 0
        var totalDigits = 0
        for b in bytes {
            if b == 45 {
                if currentGroupLen < 2 { return false }
                groupCount += 1
                currentGroupLen = 0
            } else {
                currentGroupLen += 1
                totalDigits += 1
            }
        }
        guard currentGroupLen >= 2, groupCount >= 2, totalDigits >= 4 else { return false }
        return !canPartition(bytes, using: pureDigitOrErZhuyinSyllables)
    }

    private static func canPartition(_ bytes: [UInt8], using vocab: Set<String>) -> Bool {
        let n = bytes.count
        var dp = [Bool](repeating: false, count: n + 1)
        dp[0] = true
        for i in 0..<n where dp[i] {
            for len in 2...3 where i + len <= n {
                let slice = String(decoding: bytes[i..<(i + len)], as: UTF8.self)
                if vocab.contains(slice) {
                    dp[i + len] = true
                }
            }
        }
        return dp[n]
    }
}
