import CoreGraphics
import TaipoIME

/// Exact Gboard Taiwan Zhuyin & 26-Key English QWERTY proportions for iOS (Item #136 v4).
/// Kept separate from `TaipoIME.KeyboardMetrics` so Spec 037's `IV36` height test stays intact.
public enum GboardKeyboardMetrics {
    /// Compact total keyboard height above the iOS globe/mic chin (`40 + 5×38 + 4×7 + 5 + 7 = 270 pt`).
    public static let height: CGFloat = 270
    /// Spec 057 Behavior 7: the single top rail (draft, punctuation, candidates, retype slot), the
    /// same height in every state.
    public static let candidateBarHeight: CGFloat = 40
    /// The 5-row key area under the top rail (`5×38 + 4×7 + 5 + 7 = 230 pt`); the homophone grid
    /// and the emoji panel replace it at the same height.
    public static var keyAreaHeight: CGFloat { height - candidateBarHeight }
    /// Spec 057 DR8: the whole keyboard in every state. iOS 27.3 Spotlight gives a keyboard only
    /// ~270–280 pt at priority 1000 (Build 202612160637 on device), so this must stay <= 270.
    public static var totalHeight: CGFloat { height }
    /// Near-square Zhuyin / Symbols / Bottom-row key height.
    public static let keyHeight: CGFloat = CGFloat(GboardZhuyinGeometry.keyHeight)
    /// Five key rows on the Zhuyin & Symbols boards.
    public static let keyRows: Int = 5
    /// Vertical gap between key rows.
    public static let rowSpacing: CGFloat = CGFloat(GboardZhuyinGeometry.rowSpacing)
    /// Horizontal gap between adjacent keys in Rows 1–4 (bound to `GboardZhuyinGeometry` so the
    /// drawn layout and touch hit-testing can never diverge).
    public static let keySpacing: CGFloat = CGFloat(GboardZhuyinGeometry.keySpacing)
    /// Outer horizontal margin on the left and right edges (shared across Zhuyin & English so Row 5 aligns pixel-for-pixel).
    public static let horizontalPadding: CGFloat = CGFloat(GboardZhuyinGeometry.horizontalPadding)
    /// Top and bottom padding around the 5-row key area.
    public static let topPadding: CGFloat = 5
    public static let bottomPadding: CGFloat = 7

    /// Row 2 (10 keys) inset fractions of one column pitch (`unitKeyWidth + keySpacing`).
    public static let row2LeadingPitchFraction: CGFloat = CGFloat(GboardZhuyinGeometry.row2LeadingPitchFraction)
    public static let row2TrailingPitchFraction: CGFloat = 1 - row2LeadingPitchFraction

    /// Row 3 (10 keys) QWERTY-staggered inset fractions of one column pitch.
    public static let row3LeadingPitchFraction: CGFloat = CGFloat(GboardZhuyinGeometry.row3LeadingPitchFraction)
    public static let row3TrailingPitchFraction: CGFloat = 1 - row3LeadingPitchFraction

    /// 4-row Gboard iOS giant-keycap English board metrics (3 letter rows + utility row); total height
    /// equals the 5-row Zhuyin board (`ΔY = 0 pt`).
    public static let englishKeyHeight: CGFloat = CGFloat(GboardEnglishGeometry.keyHeight)
    public static let englishRowSpacing: CGFloat = CGFloat(GboardEnglishGeometry.rowSpacing)
    public static let englishKeySpacing: CGFloat = CGFloat(GboardEnglishGeometry.keySpacing)
    public static let englishHorizontalPadding: CGFloat = CGFloat(GboardEnglishGeometry.horizontalPadding)
    public static let englishModifierGap: CGFloat = CGFloat(GboardEnglishGeometry.modifierGap)
    public static let englishTopPadding: CGFloat = topPadding
    public static let englishBottomPadding: CGFloat = bottomPadding

    /// Total computed content height for the 5-row Zhuyin board (270 pt).
    public static var contentHeight: CGFloat {
        candidateBarHeight
            + CGFloat(keyRows) * keyHeight
            + CGFloat(keyRows - 1) * rowSpacing
            + topPadding
            + bottomPadding
    }

    /// Total computed content height for the 4-row giant-keycap English board (exact 270 pt parity).
    public static var englishContentHeight: CGFloat {
        candidateBarHeight
            + 4 * englishKeyHeight
            + 3 * englishRowSpacing
            + englishTopPadding
            + englishBottomPadding
    }

    /// Usable inner width inside outer horizontal padding.
    public static func usableWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        max(width - horizontalPadding * 2, 200)
    }

    /// Uniform 11-column key width shared across ALL 4 Zhuyin rows (Row 1, Row 2, Row 3, and Row 4).
    public static func unitKeyWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        (usableWidth(forKeyboardWidth: width) - keySpacing * 10) / 11
    }

    /// Width of one Zhuyin column plus one inter-key gap (`unitKeyWidth + keySpacing`).
    public static func columnPitch(forKeyboardWidth width: CGFloat) -> CGFloat {
        unitKeyWidth(forKeyboardWidth: width) + keySpacing
    }

    /// Exact height of the 4-row Zhuyin character grid (`4 × 38 + 3 × 7 = 173 pt`).
    public static var fourRowGridHeight: CGFloat {
        4 * keyHeight + 3 * rowSpacing
    }

    /// Deterministic frames of all 41 character keys in the 4-row Zhuyin grid coordinate space.
    public static func zhuyinKeyGeometries(
        forKeyboardWidth width: CGFloat,
        alignment: IOSZhuyinLayoutAlignment = .standard
    ) -> [KeyGeometry] {
        GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width), rowInsetPitchFraction: alignment.rowInsetPitchFraction)
    }

    /// Deterministic frame of Row 4's Backspace (`⌫`) key in the 4-row Zhuyin grid coordinate space.
    public static func backspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardZhuyinGeometry.backspaceFrame(forKeyboardWidth: Double(width))
    }

    // MARK: - 4-Row Giant-Keycap English QWERTY Geometry (ΔY = 0 Parity with Zhuyin)

    /// Exact height of the 3 English letter rows (`3 × 46.25 + 2 × 11 = 160.75 pt`).
    public static var englishThreeRowGridHeight: CGFloat {
        CGFloat(GboardEnglishGeometry.threeRowGridHeight)
    }

    /// Uniform 10-column English key width shared across `Q..P`, `A..L`, and `Z..M`.
    public static func englishUnitKeyWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: Double(width)))
    }

    /// Leading and trailing inset of the home row (`A..L`) on the English board (`0.5 × pitch`).
    public static func englishHomeRowInset(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.homeRowInset(forKeyboardWidth: Double(width)))
    }

    /// Width of Shift (`⇧`) and Backspace (`⌫`) on the `Z..M` row of the English board.
    public static func englishModifierWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.modifierWidth(forKeyboardWidth: Double(width)))
    }

    /// Deterministic frames of all 26 English letter keys in the 3-letter-row grid coordinate space.
    public static func englishKeyGeometries(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardEnglishGeometry.makeKeys(keyboardWidth: Double(width))
    }

    /// Deterministic frame of Shift (`⇧`) in the 3-letter-row English grid coordinate space.
    public static func englishShiftFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardEnglishGeometry.shiftFrame(forKeyboardWidth: Double(width))
    }

    /// Deterministic frame of Backspace (`⌫`) in the 3-letter-row English grid coordinate space.
    public static func englishBackspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardEnglishGeometry.backspaceFrame(forKeyboardWidth: Double(width))
    }

    // MARK: - Top-Right Language Switch, Voice Button & Row 5 Bottom Utility Bar Layouts

    /// Fixed top-right corner `EN / 注` thumb button size (>= 44 pt HIG target, pinned in both idle & composing bars).
    public static let topRightLanguageSwitchWidth: CGFloat = 48
    public static let topRightLanguageSwitchHeight: CGFloat = 34
    /// Generous top-bar voice pill dimensions so `🎤 說` / `⏹ 停` is effortless to hit with a thumb.
    public static let voiceButtonMinWidth: CGFloat = 78
    public static let voiceButtonRecordingMinWidth: CGFloat = 96
    public static let voiceButtonHeight: CGFloat = 34

    /// Zhuyin Row 5 bottom utility bar widths:
    /// `[?123] [，] [🌐?] [        空白        ] [。] [確認/↵]`
    /// With `EN / 注` pinned in the top-right corner, Row 5 restores clean Gboard proportions and a generous spacebar.
    public struct Row5Layout: Equatable, Sendable {
        public let spacing: CGFloat
        public let symbolsWidth: CGFloat
        public let globeWidth: CGFloat
        public let commaWidth: CGFloat
        public let periodWidth: CGFloat
        public let returnWidth: CGFloat
        public let spacebarWidth: CGFloat
    }

    public static func row5Layout(
        forKeyboardWidth width: CGFloat,
        showGlobe: Bool
    ) -> Row5Layout {
        let usable = usableWidth(forKeyboardWidth: width)
        let spacing = keySpacing
        // The spacebar takes exactly the remaining width so Row 5 never overflows `usable`
        // (a fixed floor would overflow at 320 pt with the globe key).

        // Spec 060 SG4: the side keys give the spacebar 14 pt (globe) / 17 pt (no globe) over the
        // Spec 057 widths (42/32/32/32/52 and 46/34/34/58), for easier thumb taps and glides.
        if showGlobe {
            let symbols: CGFloat = 38
            let comma: CGFloat = 30
            let globe: CGFloat = 30
            let period: CGFloat = 30
            let ret: CGFloat = 48
            let fixed = symbols + comma + globe + period + ret + spacing * 5
            return Row5Layout(
                spacing: spacing,
                symbolsWidth: symbols,
                globeWidth: globe,
                commaWidth: comma,
                periodWidth: period,
                returnWidth: ret,
                spacebarWidth: max(usable - fixed, 0)
            )
        } else {
            let symbols: CGFloat = 39
            let comma: CGFloat = 32
            let period: CGFloat = 32
            let ret: CGFloat = 52
            let fixed = symbols + comma + period + ret + spacing * 4
            return Row5Layout(
                spacing: spacing,
                symbolsWidth: symbols,
                globeWidth: 0,
                commaWidth: comma,
                periodWidth: period,
                returnWidth: ret,
                spacebarWidth: max(usable - fixed, 0)
            )
        }
    }

    /// 26-Key English QWERTY Row 5 bottom utility bar widths:
    /// `[?123] [,] [🌐?] [        space        ] [.] [↵]`
    /// Mirrors Zhuyin Row 5 pixel-for-pixel so bottom-row muscle memory never shifts across `EN <-> 注`.
    public struct EnglishRow5Layout: Equatable, Sendable {
        public let spacing: CGFloat
        public let symbolsWidth: CGFloat
        public let globeWidth: CGFloat
        public let commaWidth: CGFloat
        public let periodWidth: CGFloat
        public let returnWidth: CGFloat
        public let spacebarWidth: CGFloat
    }

    public static func englishRow5Layout(
        forKeyboardWidth width: CGFloat,
        showGlobe: Bool
    ) -> EnglishRow5Layout {
        let zh = row5Layout(forKeyboardWidth: width, showGlobe: showGlobe)
        return EnglishRow5Layout(
            spacing: zh.spacing,
            symbolsWidth: zh.symbolsWidth,
            globeWidth: zh.globeWidth,
            commaWidth: zh.commaWidth,
            periodWidth: zh.periodWidth,
            returnWidth: zh.returnWidth,
            spacebarWidth: zh.spacebarWidth
        )
    }
}
