import TaipoCore

/// Visual hierarchy mode for keycaps on the iOS Zhuyin mixed-input board (Scheme A+B).
/// Switching visual lead only changes keycap typography/prominence; it never interrupts
/// or commits Key2Text v2.0 mixed composition.
public enum KeycapVisualLead: Equatable, Sendable {
    case zhuyin
    case english
}

/// Pure-Swift detector for Scheme B auto-swapping keycap visuals during continuous English
/// typing inside Taiwan Daqian (大千) Zhuyin mixed composition.
public enum KeycapVisualLeadDetector {
    /// Complete set of valid 2- and 3-letter ASCII-only prefixes of real Taiwan Daqian Zhuyin
    /// single-character syllables (extracted from Taipo's Mandarin lexicon `zh.tsv`).
    /// No real Daqian Zhuyin syllable has 4+ contiguous ASCII letters before a tone/digit/punctuation.
    public static let validDaqianAlphaPrefixes: Set<String> = [
        // 2-letter prefixes (89)
        "ai", "aj", "ak", "al", "ao", "ap", "au",
        "bj", "bk", "bl", "bp",
        "cj", "ck", "cl", "co", "cp",
        "dj", "dk", "dl", "dp",
        "ej", "ek", "el", "eo", "ep",
        "fm", "fu",
        "gj", "gk", "gl", "go", "gp",
        "hj", "hk", "hl", "hp",
        "ji", "jo", "jp",
        "mp",
        "nj", "nk", "nl", "np",
        "qi", "qj", "ql", "qo", "qp", "qu",
        "rm", "ru",
        "sj", "sk", "sl", "sm", "so", "sp", "su",
        "tj", "tk", "tl", "tp",
        "ui", "uk", "ul", "up",
        "vm", "vu",
        "wj", "wk", "wl", "wu",
        "xj", "xk", "xl", "xm", "xo", "xu",
        "yj", "yk", "yl", "yo", "yp",
        "zi", "zj", "zo", "zp", "zu",
        // 3-letter prefixes (52)
        "aul", "aup",
        "bji", "bjo", "bjp",
        "cji", "cjo", "cjp",
        "dji", "djo", "djp",
        "eji", "ejo", "ejp",
        "fmp", "ful", "fup",
        "gji", "gjo", "gjp",
        "hji", "hjo", "hjp",
        "nji", "njo", "njp",
        "qul", "qup",
        "rmp", "rul", "rup",
        "sji", "sul", "sup",
        "tji", "tjo", "tjp",
        "vmp", "vul", "vup",
        "wji", "wjo", "wjp", "wul",
        "xji", "xjp", "xul", "xup",
        "yji", "yjo", "yjp",
        "zul",
    ]

    /// Extracts the trailing contiguous run of ASCII letters (`a`–`z`, `A`–`Z`) since the last
    /// space, Zhuyin tone key (`3`, `4`, `6`, `7`), digit, or punctuation character.
    public static func trailingAlpha(in buffer: String) -> String {
        guard !buffer.isEmpty else { return "" }
        var start = buffer.endIndex
        while start > buffer.startIndex {
            let prev = buffer.index(before: start)
            let ch = buffer[prev]
            if ch.isASCII && ch.isLetter {
                start = prev
            } else {
                break
            }
        }
        return String(buffer[start...]).lowercased()
    }

    /// True if `alphaRun` (non-empty ASCII letters) can be a valid partial or complete
    /// Taiwan Daqian Zhuyin syllable before its tone key.
    public static func isValidPartialDaqianZhuyin(_ alphaRun: String) -> Bool {
        let lower = alphaRun.lowercased()
        guard !lower.isEmpty, lower.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return false
        }
        if lower.count == 1 {
            return true
        }
        return validDaqianAlphaPrefixes.contains(lower)
    }

    /// True when the active tail candidate/segment in `session` is decoded as English (`.en`),
    /// excluding raw `.literal` fallbacks (such as long whole-sentence buffers over 32 keys).
    public static func isTailCandidateEnglish(in session: CompositionSession) -> Bool {
        guard !session.buffer.isEmpty,
              session.candidates.indices.contains(session.selectedIndex) else {
            return false
        }
        let candidate = session.candidates[session.selectedIndex]
        guard candidate.source != .literal else {
            return false
        }
        if let lastSegment = candidate.segments.last {
            return lastSegment.language == .en
        }
        return candidate.language == .en
    }

    /// Determines the keycap visual lead for the current composing buffer and manual lock state.
    public static func visualLead(
        buffer: String,
        tailIsEnglish: Bool = false,
        isManualEnglishLead: Bool = false
    ) -> KeycapVisualLead {
        if isManualEnglishLead {
            return .english
        }
        let trailing = trailingAlpha(in: buffer)
        guard trailing.count >= 2 else {
            return .zhuyin
        }
        if !isValidPartialDaqianZhuyin(trailing) || tailIsEnglish {
            return .english
        }
        return .zhuyin
    }

    /// Convenience overload reading directly from a live `CompositionSession`.
    public static func visualLead(
        for session: CompositionSession,
        isManualEnglishLead: Bool = false
    ) -> KeycapVisualLead {
        visualLead(
            buffer: session.buffer,
            tailIsEnglish: isTailCandidateEnglish(in: session),
            isManualEnglishLead: isManualEnglishLead
        )
    }
}
