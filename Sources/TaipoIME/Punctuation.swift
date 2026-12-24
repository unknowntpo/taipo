import Foundation

/// Spec 040: punctuation typed in Chinese mode. Dachen uses `,` `.` `;` `/` `-` as Zhuyin keys,
/// so punctuation comes from the Shift layer (and the non-Zhuyin `[` `]` `'`).
public enum Punctuation {
    /// One row of the Spec 040 table: the character AppKit reports for the key, and what is sent.
    public struct Row: Equatable, Sendable {
        public let key: Character
        public let full: String
        public let half: String
    }

    /// Spec 040 Behavior 1 table (McBopomofo Standard layout convention).
    public static let rows: [Row] = [
        Row(key: "<", full: "，", half: ","),
        Row(key: ">", full: "。", half: "."),
        Row(key: "?", full: "？", half: "?"),
        Row(key: ":", full: "：", half: ":"),
        Row(key: "\"", full: "；", half: ";"),
        Row(key: "!", full: "！", half: "!"),
        Row(key: "(", full: "（", half: "("),
        Row(key: ")", full: "）", half: ")"),
        Row(key: "[", full: "「", half: "["),
        Row(key: "]", full: "」", half: "]"),
        Row(key: "{", full: "『", half: "{"),
        Row(key: "}", full: "』", half: "}"),
        Row(key: "'", full: "、", half: "'"),
    ]
    private static let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.key, $0) })

    /// Spec 040 Behavior 1: true when `c` is a key in the table.
    public static func isKey(_ c: Character) -> Bool { byKey[c] != nil }

    /// Spec 040 Behavior 2, 5, 6: what one punctuation key sends in Chinese mode.
    /// `previous` is the character just before the insertion point (nil when unknown).
    public static func output(for key: Character, style: PunctuationStyle, previous: Character?) -> String {
        guard let row = byKey[key] else { return String(key) }
        return style.halfWidth || (style.halfWidthAfterASCII && isASCIIAlphanumeric(previous)) ? row.half : row.full
    }

    /// Spec 071 Behavior 2: what a kept mark is in the draft's keys, always one byte: the key itself, the key of a
    /// full-width mark (the iPhone sends `，`, not `<`), or `~` for a mark with no key (`…`, `～`).
    public static func storedKey(for c: Character) -> Character {
        c.isASCII ? c : rows.first { $0.full == String(c) }?.key ?? "~"
    }

    /// Spec 040 Behavior 6: an ASCII letter or digit before the key makes it half-width.
    public static func isASCIIAlphanumeric(_ c: Character?) -> Bool {
        guard let c, c.isASCII else { return false }
        return c.isLetter || c.isNumber
    }
}

/// Spec 040 Behavior 5–7: the two switches, read on every punctuation key.
public struct PunctuationStyle: Equatable, Sendable {
    /// 「中文模式標點用半形」: every row sends its half-width form.
    public var halfWidth: Bool
    /// 試驗：前一個字元是 ASCII 英文字母或數字時送半形（Spec 040 OD1）。
    public var halfWidthAfterASCII: Bool

    public init(halfWidth: Bool, halfWidthAfterASCII: Bool) {
        self.halfWidth = halfWidth
        self.halfWidthAfterASCII = halfWidthAfterASCII
    }

    /// The values used when nothing is stored.
    public static let defaults = PunctuationStyle(halfWidth: false, halfWidthAfterASCII: true)
}

/// Spec 040 Behavior 7: stored in the input method's shared preferences domain, like Spec 008.
public enum PunctuationSettings {
    public static let halfWidthKey = "punctuationHalfWidth"
    public static let halfWidthAfterASCIIKey = "punctuationHalfWidthAfterASCII"

    public static func current(in defaults: UserDefaults? = DecisionSettings.sharedDefaults) -> PunctuationStyle {
        PunctuationStyle(
            halfWidth: defaults?.object(forKey: halfWidthKey) as? Bool ?? PunctuationStyle.defaults.halfWidth,
            halfWidthAfterASCII: defaults?.object(forKey: halfWidthAfterASCIIKey) as? Bool
                ?? PunctuationStyle.defaults.halfWidthAfterASCII)
    }

    public static func setHalfWidth(_ value: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(value, forKey: halfWidthKey)
    }

    public static func setHalfWidthAfterASCII(_ value: Bool, in defaults: UserDefaults? = DecisionSettings.sharedDefaults) {
        defaults?.set(value, forKey: halfWidthAfterASCIIKey)
    }
}
