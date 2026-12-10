import CoreGraphics
import TaipoIME

/// Exact Gboard Taiwan Zhuyin & 26-Key English QWERTY proportions for iOS (Item #136 v4).
/// Kept separate from `TaipoIME.KeyboardMetrics` so Spec 037's `IV36` height test stays intact.
public enum GboardKeyboardMetrics {
    /// Compact total keyboard height above the iOS globe/mic chin (`40 + 5×38 + 4×7 + 5 + 7 = 270 pt`).
    public static let height: CGFloat = 270
    /// Top candidate & utility bar height.
    public static let candidateBarHeight: CGFloat = 40
    /// Near-square Zhuyin / Symbols / Bottom-row key height.
    public static let keyHeight: CGFloat = 38
    /// Five key rows on the Zhuyin & Symbols boards.
    public static let keyRows: Int = 5
    /// Vertical gap between key rows.
    public static let rowSpacing: CGFloat = 7
    /// Horizontal gap between adjacent keys in Rows 1–4.
    public static let keySpacing: CGFloat = 4.5
    /// Outer horizontal margin on the left and right edges (shared across Zhuyin & English so Row 5 aligns pixel-for-pixel).
    public static let horizontalPadding: CGFloat = 3.5
    /// Top and bottom padding around the 5-row key area.
    public static let topPadding: CGFloat = 5
    public static let bottomPadding: CGFloat = 7

    /// Row 2 (10 keys) inset fractions of one column pitch (`unitKeyWidth + keySpacing`).
    public static let row2LeadingPitchFraction: CGFloat = 0.45
    public static let row2TrailingPitchFraction: CGFloat = 0.55

    /// Row 3 (10 keys) QWERTY-staggered inset fractions of one column pitch.
    public static let row3LeadingPitchFraction: CGFloat = 0.75
    public static let row3TrailingPitchFraction: CGFloat = 0.25

    /// 5-row Number-Row English QWERTY board metrics matching Zhuyin's 5 rows pixel-for-pixel (`ΔY = 0 pt`).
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

    /// Total computed content height for the 5-row Number-Row English QWERTY board (exact 270 pt parity).
    public static var englishContentHeight: CGFloat {
        candidateBarHeight
            + 5 * englishKeyHeight
            + 4 * englishRowSpacing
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
    public static func zhuyinKeyGeometries(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardZhuyinGeometry.makeKeys(keyboardWidth: Double(width))
    }

    /// Deterministic frame of Row 4's Backspace (`⌫`) key in the 4-row Zhuyin grid coordinate space.
    public static func backspaceFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardZhuyinGeometry.backspaceFrame(forKeyboardWidth: Double(width))
    }

    // MARK: - 5-Row Number-Row English QWERTY Geometry (ΔY = 0 Parity with Zhuyin)

    /// Exact height of the 4-row English character grid (`4 × 38 + 3 × 7 = 173 pt == fourRowGridHeight`).
    public static var englishFourRowGridHeight: CGFloat {
        CGFloat(GboardEnglishGeometry.fourRowGridHeight)
    }

    /// Uniform 10-column English key width shared across `1..0`, `Q..P`, `A..L`, and `Z..M`.
    public static func englishUnitKeyWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.unitKeyWidth(forKeyboardWidth: Double(width)))
    }

    /// Leading and trailing inset of Row 3 (`A..L`) on the 5-row English board (`0.5 × pitch`).
    public static func englishRow3Inset(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.row3Inset(forKeyboardWidth: Double(width)))
    }

    /// Width of Shift (`⇧`) and Backspace (`⌫`) on Row 4 of the 5-row English board.
    public static func englishModifierWidth(forKeyboardWidth width: CGFloat) -> CGFloat {
        CGFloat(GboardEnglishGeometry.modifierWidth(forKeyboardWidth: Double(width)))
    }

    /// Deterministic frames of all 36 English + Number Row keys in the 4-row English grid coordinate space.
    public static func englishKeyGeometries(forKeyboardWidth width: CGFloat) -> [KeyGeometry] {
        GboardEnglishGeometry.makeKeys(keyboardWidth: Double(width))
    }

    /// Deterministic frame of Row 4's Shift (`⇧`) key in the 4-row English grid coordinate space.
    public static func englishShiftFrame(forKeyboardWidth width: CGFloat) -> PanelRect {
        GboardEnglishGeometry.shiftFrame(forKeyboardWidth: Double(width))
    }

    /// Deterministic frame of Row 4's Backspace (`⌫`) key in the 4-row English grid coordinate space.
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
    /// `[?123] [，] [🌐?] [        空白        ] [。] [送出/↵]`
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

        if showGlobe {
            let symbols: CGFloat = 42
            let comma: CGFloat = 32
            let globe: CGFloat = 32
            let period: CGFloat = 32
            let ret: CGFloat = 52
            let fixed = symbols + comma + globe + period + ret + spacing * 5
            return Row5Layout(
                spacing: spacing,
                symbolsWidth: symbols,
                globeWidth: globe,
                commaWidth: comma,
                periodWidth: period,
                returnWidth: ret,
                spacebarWidth: max(usable - fixed, 100)
            )
        } else {
            let symbols: CGFloat = 46
            let comma: CGFloat = 34
            let period: CGFloat = 34
            let ret: CGFloat = 58
            let fixed = symbols + comma + period + ret + spacing * 4
            return Row5Layout(
                spacing: spacing,
                symbolsWidth: symbols,
                globeWidth: 0,
                commaWidth: comma,
                periodWidth: period,
                returnWidth: ret,
                spacebarWidth: max(usable - fixed, 100)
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
