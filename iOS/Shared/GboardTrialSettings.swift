import Foundation
import UIKit

// EXP-TRIAL-1P1 — Spec 057 Behavior 9–13: five Gboard-style trial features for the iOS 1.1
// TestFlight. Every switch defaults on and lives in the App Group, so the host app's 「試用功能（實驗）」
// section and the keyboard read the same value. To graduate or remove a feature, search for
// `EXP-TRIAL-1P1`.

/// One trial feature.
public enum GboardTrialFeature: String, CaseIterable, Sendable, Identifiable {
    /// Idle top rail: common Chinese punctuation, one tap each, plus the emoji entry.
    case idlePunctuationBar = "idlePunctuationBar"
    /// The lightweight categorized emoji panel.
    case emojiPanel = "emojiPanel"
    /// `?123` returns to Zhuyin after a common punctuation; long-press popups tick while sliding.
    case symbolsAutoReturn = "symbolsAutoReturn"
    /// Return shows the field's `returnKeyType` (搜尋 / 前往 / 傳送 …) when nothing is composing.
    case dynamicReturnKey = "dynamicReturnKey"
    /// Hold Backspace and slide left to delete whole words.
    case backspaceSwipeDelete = "backspaceSwipeDelete"
    /// Spec 062 TG1: prefix words on the candidate rail; a tap locks that part inside the draft (nothing is
    /// sent) and the rest of the keys is decoded again with it fixed. On by default since 2026-12-22;
    /// an explicit stored `false` stays off.
    case segmentPrefixCommit = "segmentPrefixCommit"
    /// Spec 071: a punctuation mark stays in the sentence being typed; Return sends all of it once. Off by default.
    case punctuationStays = "punctuationStays"

    // Retired 2026-12-22: `ios.trial1p1.spacebarCorrection` (Spec 072) is no longer read; stale stored values are ignored.

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .idlePunctuationBar: return "頂部常用標點列"
        case .emojiPanel: return "表情符號面板"
        case .symbolsAutoReturn: return "符號頁點標點自動回注音"
        case .dynamicReturnKey: return "Enter 鍵顯示搜尋／前往／傳送"
        case .backspaceSwipeDelete: return "刪除鍵往左滑整詞刪除"
        case .segmentPrefixCommit: return "分段上字"
        case .punctuationStays: return "打標點先不送出"
        }
    }

    public var defaultEnabled: Bool {
        switch self {
        case .punctuationStays: false
        default: true
        }
    }

    public var defaultsKey: String { "ios.trial1p1.\(rawValue)" }
}

/// EXP-TRIAL-1P1 + Specs 062, 071: the switches, stored in the App Group. A missing key reads as the
/// feature's `defaultEnabled`.
public final class GboardTrialSettings {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = IOSAppGroup.defaults) {
        self.defaults = defaults
    }

    public func isEnabled(_ feature: GboardTrialFeature) -> Bool {
        defaults.object(forKey: feature.defaultsKey) as? Bool ?? feature.defaultEnabled
    }

    public func setEnabled(_ feature: GboardTrialFeature, _ enabled: Bool) {
        defaults.set(enabled, forKey: feature.defaultsKey)
    }

    /// A value snapshot, read once per settings reload in the keyboard.
    public var snapshot: Set<GboardTrialFeature> {
        Set(GboardTrialFeature.allCases.filter(isEnabled))
    }
}

/// EXP-TRIAL-1P1 Behavior 9: the punctuation the idle rail offers, one tap each.
public enum IdlePunctuation {
    public static let symbols: [String] = ["，", "。", "？", "！", "…", "～", "「", "」", "（", "）"]
}

/// EXP-TRIAL-1P1 Behavior 11: `?123` symbols after which the keyboard returns to the letter page:
/// common Chinese punctuation, single or paired. Digits and ASCII symbols keep the page.
public enum SymbolsAutoReturn {
    public static let symbols: Set<String> = [
        "，", "。", "？", "！", "、", "：", "；", "…", "～", "—", "·",
        "「", "」", "『", "』", "（", "）", "《", "》", "【", "】",
    ]

    public static func returns(after symbol: String) -> Bool { symbols.contains(symbol) }
}

/// EXP-TRIAL-1P1 Behavior 11: the Return key title when nothing is composing.
public enum TrialReturnKeyTitle {
    /// Nil means the system return glyph (`↵`).
    public static func title(for type: UIReturnKeyType?) -> String? {
        switch type ?? .default {
        case .search, .google, .yahoo: return "搜尋"
        case .go, .route: return "前往"
        case .send: return "傳送"
        case .done: return "完成"
        case .next: return "下一欄"
        case .join: return "加入"
        case .continue: return "繼續"
        case .emergencyCall: return "緊急"
        default: return nil
        }
    }
}

/// EXP-TRIAL-1P1 Behavior 12: hold Backspace and slide left. Every `stepPoints` of leftward travel
/// selects one more word; release deletes them. A short drag (under one step) deletes nothing extra.
public enum BackspaceSwipeDelete {
    public static let stepPoints: CGFloat = 28
    /// Travel before the swipe takes over from the repeat timer.
    public static let activationPoints: CGFloat = 14

    /// Words selected by `dx` points of travel (negative is left).
    public static func words(forTranslation dx: CGFloat) -> Int {
        guard dx < -activationPoints else { return 0 }
        return max(1, Int((-dx - activationPoints) / stepPoints) + 1)
    }

    /// Characters to delete before the cursor to remove `words` words from `context` (text before
    /// the cursor). A word is a run of ASCII letters/digits, or one CJK character, together with
    /// the whitespace and punctuation right before the cursor side of it.
    public static func characterCount(toDelete words: Int, before context: String) -> Int {
        guard words > 0 else { return 0 }
        let chars = Array(context)
        var i = chars.count
        var removed = 0
        while removed < words, i > 0 {
            // Trailing spaces and punctuation go with the word before them.
            while i > 0, chars[i - 1].isWhitespace || (chars[i - 1].isPunctuation && !isWordCharacter(chars[i - 1])) {
                i -= 1
            }
            guard i > 0 else { break }
            if chars[i - 1].isASCII {
                while i > 0, chars[i - 1].isASCII, isWordCharacter(chars[i - 1]) { i -= 1 }
            } else {
                i -= 1
            }
            removed += 1
        }
        return chars.count - i
    }

    private static func isWordCharacter(_ ch: Character) -> Bool {
        ch.isLetter || ch.isNumber
    }
}
